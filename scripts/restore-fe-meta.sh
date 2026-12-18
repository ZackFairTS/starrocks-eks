#!/usr/bin/env bash
# 用备份恢复单 FE 集群的元数据（FE 元数据卷丢失或损坏时）：
#   restore-fe-meta.sh --snapshot snap-xxxx        从 EBS 快照恢复
#   restore-fe-meta.sh --s3 s3://…/meta.tgz        从 S3 上的 meta 打包恢复
# 过程：暂停 Operator → FE StatefulSet 缩到 0 → 换掉 fe-meta PVC（新卷来自快照或 S3）→ 恢复 Operator，FE 重新启动。
# 新卷带上和 EBS CSI 创建的卷相同的 pvc 标签，DLM 定时快照策略（setup-fe-backup-schedule.sh）才能继续覆盖它。
# 旧的 PV/EBS 卷不会被删除（StorageClass 是 Retain），脚本会打印出来，确认恢复正常后再手动删除。
# FE 的主机名（StatefulSet 的 Pod FQDN）不变，所以不需要 bdbje_reset_election_group。
# 只适用于 FE_REPLICAS=1；3 台 FE 时其余 FE 会从 Leader 同步，一般不需要用备份恢复。
source "$(dirname "$0")/lib.sh"

mode="${1:-}"; src="${2:-}"
[[ "$mode" == --snapshot || "$mode" == --s3 ]] && [[ -n "$src" ]] || die "usage: $0 --snapshot <snap-id> | --s3 <s3-uri>"
[[ "$FE_REPLICAS" == 1 ]] || die "this script is for FE_REPLICAS=1"
FE_STS="${SR_NAME}-fe"; PVC="fe-meta-${SR_NAME}-fe-0"; OP="${SR_NAME}-operator"
t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }

az="$(kubectl get nodes -l starrocks/role=fe -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/zone}')"
[[ -n "$az" ]] || die "no FE node"
old_pv="$(kc get pvc "$PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
old_vol="$( [[ -n "$old_pv" ]] && kubectl get pv "$old_pv" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null || true)"

kc scale deploy "$OP" --replicas=0 >/dev/null
kc rollout status deploy "$OP" --timeout=120s >/dev/null
mark "operator paused"
kc scale sts "$FE_STS" --replicas=0 >/dev/null
# 要被替换的 FE 已经坏了，不等它 120 秒的优雅退出
kc wait --for=delete "pod/${FE_STS}-0" --timeout=30s >/dev/null 2>&1 \
  || kc delete pod "${FE_STS}-0" --grace-period=0 --force >/dev/null 2>&1 || true
kc wait --for=delete "pod/${FE_STS}-0" --timeout=60s >/dev/null 2>&1 || true
mark "FE stopped"
kc delete pvc "$PVC" --wait=true --timeout=120s >/dev/null 2>&1 || true
[[ -n "$old_pv" ]] && kubectl delete pv "$old_pv" --wait=false >/dev/null 2>&1 || true
mark "old PVC removed (old volume kept: ${old_vol:-none})"

if [[ "$mode" == --snapshot ]]; then
  aws ec2 wait snapshot-completed --snapshot-ids "$src"
  vol="$(aws ec2 create-volume --snapshot-id "$src" --availability-zone "$az" --volume-type gp3 \
    --tag-specifications "ResourceType=volume,Tags=[{Key=project,Value=$CLUSTER_NAME},{Key=restored-from,Value=$src},{Key=kubernetes.io/created-for/pvc/name,Value=$PVC},{Key=kubernetes.io/created-for/pvc/namespace,Value=$NAMESPACE}]" \
    --query VolumeId --output text)"
  aws ec2 wait volume-available --volume-ids "$vol"
  mark "volume $vol created from $src in $az"
  pv="restored-${vol}"
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: { name: ${pv} }
spec:
  capacity: { storage: ${FE_META_SIZE} }
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: gp3
  claimRef: { namespace: ${NAMESPACE}, name: ${PVC} }
  csi: { driver: ebs.csi.aws.com, volumeHandle: ${vol}, fsType: ext4 }
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - { key: topology.kubernetes.io/zone, operator: In, values: [${az}] }
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: ${PVC}, namespace: ${NAMESPACE} }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: gp3
  volumeName: ${pv}
  resources: { requests: { storage: ${FE_META_SIZE} } }
EOF
  mark "PV $pv bound to $PVC"
else
  kc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: ${PVC} }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: gp3
  resources: { requests: { storage: ${FE_META_SIZE} } }
---
apiVersion: v1
kind: Pod
metadata: { name: fe-meta-restore }
spec:
  nodeSelector: { starrocks/role: fe }
  restartPolicy: Never
  containers:
    - name: r
      image: public.ecr.aws/docker/library/busybox:stable
      command: ["sleep", "3600"]
      volumeMounts: [{ name: meta, mountPath: /restore/meta }]
  volumes: [{ name: meta, persistentVolumeClaim: { claimName: ${PVC} } }]
EOF
  kc wait --for=condition=Ready pod/fe-meta-restore --timeout=300s >/dev/null
  aws s3 cp "$src" - --only-show-errors | kc exec -i fe-meta-restore -- tar xzf - -C /restore
  kc exec fe-meta-restore -- sh -c 'rm -rf /restore/meta/lost+found; ls /restore/meta; ls /restore/meta/image | head'
  kc delete pod fe-meta-restore --wait=true >/dev/null
  mark "meta extracted from $src into new PVC"
fi

# Operator 恢复后不会把被手动缩到 0 的 StatefulSet 调回来（实测），所以先自己调回 1
kc scale sts "$FE_STS" --replicas=1 >/dev/null
kc scale deploy "$OP" --replicas=1 >/dev/null
mark "FE StatefulSet back to 1, operator resumed, waiting for FE"
until sql "SELECT 1" -N >/dev/null 2>&1; do
  (( $(now) - t0 > 900 )) && die "FE not serving after restore"; sleep 5
done
mark "FE serving"
sql "SHOW FRONTENDS" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}{print $h["IP"], $h["Role"], $h["Alive"], "journal="$h["ReplayedJournalId"]}'
log "old volume to delete after verification: ${old_vol:-none}"
log "NEXT: run scripts/check-restored-tables.sh --fix BEFORE resuming writes (tables written after the backup must be rebuilt)"
