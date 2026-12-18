#!/usr/bin/env bash
# 元数据全部丢失时（3 台 FE 的元数据卷都坏了、被误删，或整个命名空间被删后重建）用备份恢复整个 FE 集群。
# 只坏了 1 台 FE 不要用它：删掉那台的 PVC 和 Pod，它会作为 Follower 从 Leader 重新同步。
#   restore-fe-cluster.sh --s3 s3://…/<时间>/meta.tgz      （srctl backup / 定时备份 CronJob 的产物）
#   restore-fe-cluster.sh --snapshot snap-xxxx             （EBS 快照）
#   restore-fe-cluster.sh --latest                         （S3 上最新的一份定时备份）
# 过程：
#   1. 暂停 Operator，FE StatefulSet 缩到 0，删除所有 FE 的元数据 PVC（旧 EBS 卷保留，打印出来）
#   2. fe-0 的元数据卷换成备份（放在 fe-0 原来的可用区）
#   3. fe.conf 临时加 bdbje_reset_election_group = true，只启动 fe-0：它把 BDB 复制组重置成只有自己，成为 Leader
#   4. 去掉临时配置，从元数据里删掉其他 Follower；check-restored-tables.sh --fix：备份之后写过的表重建（新 tablet），
#      否则之后的写入会和 S3 上的遗留文件撞号、被静默丢弃
#   5. 恢复访问入口和 Operator，StatefulSet 调回 N，其他 FE 以空元数据作为 Follower 加入并同步
# 整个过程中所有访问入口都被关闭（FE Service、FE Proxy Service、两个 NLB 的 selector 指向不存在的标签）：
#   实测恢复后只要有写入进来，检查就会失效——写入把版本号推过遗留文件，冲突看不出来了，但其间确认成功的写入丢了（37 批）。
#   修复失败时入口保持关闭，处理完后用 --reopen 打开。
#   restore-fe-cluster.sh --reopen        只恢复访问入口和 Operator
source "$(dirname "$0")/lib.sh"
mode="${1:-}"; src="${2:-}"
FE_STS="${SR_NAME}-fe"; OP="${SR_NAME}-operator"; CM="${SR_NAME}-fe-cm"; N="$FE_REPLICAS"
SEL_FILE="$WORK_DIR/restore-blocked-selectors.json"
BLOCK_SVCS="${SR_NAME}-fe-service ${SR_NAME}-fe-proxy-service ${CLUSTER_NAME}-fe ${CLUSTER_NAME}-proxy"
block_access() {  # 记下原 selector，再改成匹配不到任何 Pod 的标签
  [[ -f "$SEL_FILE" ]] || echo '{}' > "$SEL_FILE"
  for svc in $BLOCK_SVCS; do
    sel="$(kc get svc "$svc" -o jsonpath='{.spec.selector}' 2>/dev/null)" || continue
    [[ -z "$sel" || "$sel" == *restore-block* ]] && continue
    python3 - "$SEL_FILE" "$svc" "$sel" <<'PY'
import json,sys; f,svc,sel=sys.argv[1:]; d=json.load(open(f)); d[svc]=json.loads(sel); json.dump(d,open(f,'w'))
PY
    kc patch svc "$svc" --type=json -p '[{"op":"replace","path":"/spec/selector","value":{"restore-block":"true"}}]' >/dev/null
  done
}
reopen_access() {
  [[ -f "$SEL_FILE" ]] || { log "no blocked selectors recorded"; return 0; }
  python3 - "$SEL_FILE" <<'PY' | while read -r svc sel; do kc patch svc "$svc" --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/selector\",\"value\":$sel}]" >/dev/null && log "reopened $svc"; done
import json,sys
for k,v in json.load(open(sys.argv[1])).items(): print(k, json.dumps(v, separators=(',',':')))
PY
  rm -f "$SEL_FILE"
}
if [[ "$mode" == --reopen ]]; then reopen_access; kc scale deploy "$OP" --replicas=1 >/dev/null; log "access reopened, operator resumed"; exit 0; fi
URI="${BACKUP_S3_URI:-s3://${S3_BUCKET}/_fe_meta_backup}"
if [[ "$mode" == --latest ]]; then
  b="$(cut -d/ -f3 <<<"$URI")"; p="$(cut -d/ -f4- <<<"$URI")"
  last="$(aws s3api list-objects-v2 --bucket "$b" --prefix "$p/" --query "Contents[?ends_with(Key,'meta.tgz')]|sort_by(@,&LastModified)[-1].Key" --output text)"
  [[ "$last" != None && -n "$last" ]] || die "no backup under $URI"
  mode=--s3; src="s3://$b/$last"
fi
[[ "$mode" == --snapshot || "$mode" == --s3 ]] && [[ -n "$src" ]] || die "usage: $0 --s3 <uri> | --snapshot <snap-id> | --latest | --reopen"
PVC0="fe-meta-${FE_STS}-0"
t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }
log "restoring FE metadata of $CLUSTER_NAME from $src (FE_REPLICAS=$N). All FE will be stopped."
[[ "${YES:-}" == 1 ]] || { read -r -p "type RESTORE to continue: " a; [[ "$a" == RESTORE ]] || die "aborted"; }

# fe-0 的可用区：原 PV 的 nodeAffinity；没有就用第一个 FE 子网的可用区
old_pv0="$(kc get pvc "$PVC0" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
az="$( [[ -n "$old_pv0" ]] && kubectl get pv "$old_pv0" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}' 2>/dev/null || true)"
[[ -n "$az" ]] || az="$(echo "$FE_SUBNETS" | tr ',' '\n' | head -1 | cut -d: -f2)"
mark "fe-0 will be restored in $az"

# ---- 1. 停 FE，删除元数据 PVC ----
kc scale deploy "$OP" --replicas=0 >/dev/null; kc rollout status deploy "$OP" --timeout=120s >/dev/null
block_access
mark "access blocked: $BLOCK_SVCS (selectors saved in $SEL_FILE)"
kc scale sts "$FE_STS" --replicas=0 >/dev/null
for i in $(seq 0 $((N-1))); do
  kc wait --for=delete "pod/${FE_STS}-$i" --timeout=150s >/dev/null 2>&1 || kc delete pod "${FE_STS}-$i" --grace-period=0 --force >/dev/null 2>&1 || true
done
mark "operator paused, FE stopped"
old_vols=""
for i in $(seq 0 $((N-1))); do
  pv="$(kc get pvc "fe-meta-${FE_STS}-$i" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  [[ -n "$pv" ]] && old_vols+=" $(kubectl get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null)"
  kc delete pvc "fe-meta-${FE_STS}-$i" --wait=true --timeout=120s >/dev/null 2>&1 || true
  [[ -n "$pv" ]] && kubectl delete pv "$pv" --wait=false >/dev/null 2>&1 || true
done
mark "old meta PVCs removed (EBS volumes kept:${old_vols:- none})"

# ---- 2. fe-0 的元数据卷来自备份 ----
if [[ "$mode" == --snapshot ]]; then
  aws ec2 wait snapshot-completed --snapshot-ids "$src"
  vol="$(aws ec2 create-volume --snapshot-id "$src" --availability-zone "$az" --volume-type gp3 \
    --tag-specifications "ResourceType=volume,Tags=[{Key=project,Value=$CLUSTER_NAME},{Key=restored-from,Value=$src},{Key=kubernetes.io/created-for/pvc/name,Value=$PVC0},{Key=kubernetes.io/created-for/pvc/namespace,Value=$NAMESPACE}]" \
    --query VolumeId --output text)"
  aws ec2 wait volume-available --volume-ids "$vol"
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolume
metadata: { name: restored-${vol} }
spec:
  capacity: { storage: ${FE_META_SIZE} }
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: gp3
  claimRef: { namespace: ${NAMESPACE}, name: ${PVC0} }
  csi: { driver: ebs.csi.aws.com, volumeHandle: ${vol}, fsType: ext4 }
  nodeAffinity:
    required: { nodeSelectorTerms: [{ matchExpressions: [{ key: topology.kubernetes.io/zone, operator: In, values: [${az}] }] }] }
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: ${PVC0}, namespace: ${NAMESPACE} }
spec: { accessModes: [ReadWriteOnce], storageClassName: gp3, volumeName: restored-${vol}, resources: { requests: { storage: ${FE_META_SIZE} } } }
YAML
  mark "volume $vol from $src bound to $PVC0"
else
  kc apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: ${PVC0} }
spec: { accessModes: [ReadWriteOnce], storageClassName: gp3, resources: { requests: { storage: ${FE_META_SIZE} } } }
---
apiVersion: v1
kind: Pod
metadata: { name: fe-meta-restore }
spec:
  serviceAccountName: ${SA_NAME}
  nodeSelector: { starrocks/role: fe, topology.kubernetes.io/zone: ${az} }
  restartPolicy: Never
  containers:
    - name: r
      image: $(image_ref tools)
      command: [sh, -c, 'aws s3 cp "${src}" - --only-show-errors | tar xzf - -C /restore && rm -rf /restore/meta/lost+found && ls /restore/meta/image && touch /restore/.done && sleep 3600']
      volumeMounts: [{ name: meta, mountPath: /restore/meta }]
  volumes: [{ name: meta, persistentVolumeClaim: { claimName: ${PVC0} } }]
YAML
  until kc exec fe-meta-restore -- test -f /restore/.done 2>/dev/null; do
    [[ "$(kc get pod fe-meta-restore -o jsonpath='{.status.phase}')" == Failed ]] && { kc logs fe-meta-restore; die "extract failed"; }
    (( $(now) - t0 > 1800 )) && die "extract timeout"; sleep 5
  done
  kc exec fe-meta-restore -- rm -f /restore/.done
  kc delete pod fe-meta-restore --wait=true >/dev/null
  mark "meta extracted from $src into $PVC0"
fi

# ---- 3. 只启动 fe-0，重置选举组 ----
orig="$(kc get cm "$CM" -o jsonpath='{.data.fe\.conf}')"
kc create configmap "$CM" --from-literal=fe.conf="${orig}
bdbje_reset_election_group = true" --dry-run=client -o yaml | kc apply -f - >/dev/null
kc scale sts "$FE_STS" --replicas=1 >/dev/null
mark "fe-0 starting alone with bdbje_reset_election_group = true"
until SQL_POD="${FE_STS}-0" sql "SELECT 1" -N >/dev/null 2>&1; do
  (( $(now) - t0 > 1800 )) && die "fe-0 not serving"; sleep 5
done
mark "fe-0 is serving (leader)"

# ---- 4. 只有 fe-0 时修复备份之后写过的表（访问入口仍关闭；Follower 要经 FE Service 找 Leader，所以开放前不能加入）----
kc create configmap "$CM" --from-literal=fe.conf="$orig" --dry-run=client -o yaml | kc apply -f - >/dev/null
for h in $(SQL_POD="${FE_STS}-0" sql "SHOW FRONTENDS" -N -B | awk -F'\t' '$2 !~ /-fe-0\./ {print $2":"$3}'); do
  SQL_POD="${FE_STS}-0" sql "ALTER SYSTEM DROP FOLLOWER \"$h\"" && mark "dropped stale follower $h"
done
if SQL_POD="${FE_STS}-0" "$(dirname "$0")/check-restored-tables.sh" --fix > "$WORK_DIR/restore-check-tables.log" 2>&1 \
   && SQL_POD="${FE_STS}-0" "$(dirname "$0")/check-restored-tables.sh" 2>&1 | grep -q 'no version conflicts found'; then
  grep -E 'rebuilt|CONFLICT|unrecoverable' "$WORK_DIR/restore-check-tables.log" | sed 's/^/  /' >&2 || true
  mark "tables written after the backup rebuilt"
else
  cat "$WORK_DIR/restore-check-tables.log" >&2
  log "old EBS volumes:${old_vols:- none}"
  die "check-tables --fix did not finish cleanly: ACCESS STAYS BLOCKED (fe-0 runs alone). Fix the listed tables, then: srctl restore-cluster --reopen"
fi

# ---- 5. 开放访问，其他 FE 以空元数据作为 Follower 加入 ----
reopen_access
kc scale sts "$FE_STS" --replicas="$N" >/dev/null
kc scale deploy "$OP" --replicas=1 >/dev/null
mark "access reopened, StatefulSet back to $N, operator resumed"
until [[ "$(SQL_POD="${FE_STS}-0" sql "SHOW FRONTENDS" -N -B 2>/dev/null | awk -F'\t' '$10=="true"' | wc -l)" -ge "$N" ]]; do
  (( $(now) - t0 > 2400 )) && die "not all FE alive"; sleep 5
done
mark "all $N FE alive"
SQL_POD="${FE_STS}-0" sql "SHOW FRONTENDS" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}{print $h["IP"], $h["Role"], $h["Alive"], "journal="$h["ReplayedJournalId"]}'
log "old EBS volumes (delete after verification):${old_vols:- none}"
log "NLB targets need ~1 min to pass health checks again"
