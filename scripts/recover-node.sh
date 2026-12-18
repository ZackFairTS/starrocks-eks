#!/usr/bin/env bash
# 节点被硬终止（EC2 故障、被误删、Spot 回收等）之后的恢复，可以反复执行：
#  1. 删除挂在「已终止 EC2」上的 VolumeAttachment。否则 K8s 要等 6 分钟才强制分离 EBS，
#     FE Pod 在新节点上一直等卷（实测约 6 分钟）。删掉后约 30 秒就能挂到新节点。
#  2. 强制删除卡在 Terminating 的 StarRocks Pod（它所在的节点已经没了）。
#  3. 解除误封锁：替换实例拿到和旧实例相同的私有 IP 时节点名相同，托管节点组对旧实例的 drain
#     会把新节点 cordon 掉（实测发生过）。EC2 在 ASG 里是 InService 的 StarRocks 节点会被 uncordon。
#     注意：这也会解除你手动做的 cordon，维护期间不要运行。
source "$(dirname "$0")/lib.sh"

instance_state() {
  aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo unknown
}
node_iid() { kubectl get node "$1" -o jsonpath='{.spec.providerID}' 2>/dev/null | awk -F/ '{print $NF}'; }
# 节点名 -> 当前（最新注册的）实例 ID；节点对象不存在则为空
dead_node() {  # 节点不存在，或者它的 EC2 已经终止
  local iid; iid="$(node_iid "$1")"
  [[ -z "$iid" ]] && return 0
  [[ "$(instance_state "$iid")" =~ ^(shutting-down|terminated|unknown)$ ]]
}

pvs="$(kubectl get pvc -n "$NAMESPACE" -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}')"
n=0
while read -r va pv node; do
  [[ -z "$va" ]] || ! grep -qx "$pv" <<<"$pvs" && continue
  dead_node "$node" || continue
  kubectl delete volumeattachment "$va" --wait=false >/dev/null
  log "deleted VolumeAttachment of $pv on dead node $node"; n=$((n + 1))
done < <(kubectl get volumeattachment \
  -o jsonpath='{range .items[*]}{.metadata.name} {.spec.source.persistentVolumeName} {.spec.nodeName}{"\n"}{end}')

while read -r pod node; do
  [[ -z "$pod" || -z "$node" ]] && continue
  dead_node "$node" || continue
  kc delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1
  log "force-deleted pod $pod stuck on dead node $node"; n=$((n + 1))
done < <(kc get pods -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name} {.spec.nodeName}{"\n"}{end}')

for node in $(kubectl get nodes -l starrocks/role -o jsonpath='{range .items[?(@.spec.unschedulable==true)]}{.metadata.name}{"\n"}{end}'); do
  iid="$(node_iid "$node")"
  st="$(aws autoscaling describe-auto-scaling-instances --instance-ids "$iid" \
        --query 'AutoScalingInstances[0].LifecycleState' --output text 2>/dev/null)"
  [[ "$st" == InService ]] || continue
  kubectl uncordon "$node" >/dev/null
  log "uncordoned $node ($iid is InService)"; n=$((n + 1))
done
log "done, $n action(s)"
