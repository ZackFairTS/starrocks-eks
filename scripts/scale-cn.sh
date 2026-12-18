#!/usr/bin/env bash
# CN 快速扩缩容：scale-cn.sh <目标数量>
#
# 扩容：先把 CN 节点组的 ASG 期望数调到 N（新 EC2 开机），同时把 StarRocksCluster 的 CN 副本数改成 N，
#       Pod 在节点就绪后自动调度，CN 启动后自己向 FE 注册。等到 FE 里 N 个 CN 全部 Alive 才返回。
# 缩容：先在 FE 里 DROP 掉编号 >= N 的 CN（FE 不再给它们派新查询），等 DRAIN_SECONDS 让在途查询结束，
#       再把副本数改成 N，StatefulSet 删掉这些 Pod（preStop 执行 stop_cn.sh -g）；
#       最后只终止「上面没有 CN Pod」的节点，不会误杀在用的节点。
# 每个阶段打印耗时，完整记录写到 .work/<集群>/scale-*.log。
source "$(dirname "$0")/lib.sh"
DRAIN_SECONDS="${DRAIN_SECONDS:-15}"   # 摘除后等待在途查询结束的时间，应大于常见查询耗时
CN_HEARTBEAT_PORT=9050

target="${1:-}"
[[ "$target" =~ ^[0-9]+$ ]] || die "usage: $0 <cn-count>"
(( target >= 1 )) || die "CN count must be >= 1"
(( target <= CN_MAX )) || die "CN count $target > CN_MAX=$CN_MAX: raise CN_MAX in config.env (check the EC2 vCPU quota and free subnet IPs first), then rerun"

LOG="$WORK_DIR/scale-$(date -u +%Y%m%dT%H%M%SZ)-to-$target.log"
exec > >(tee -a "$LOG") 2>&1

cur="$(cn_replicas)"
[[ -n "$cur" ]] || die "StarRocksCluster $SR_NAME not found"
asg="$(cn_asg)"
t0=$(now)
mark() { log "[+$(( $(now) - t0 ))s] $*"; }

ready_cn_pods() {
  kc get pods -l app.kubernetes.io/component=cn \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true || true
}
cn_pod_count() { kc get pods -l app.kubernetes.io/component=cn --no-headers 2>/dev/null | wc -l | tr -d ' '; }
ready_cn_nodes() {
  kubectl get nodes -l starrocks/role=cn --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' '
}

ge() { [[ "$("$2")" -ge "$1" ]]; }   # ge <n> <函数>：函数输出 >= n
le() { [[ "$("$2")" -le "$1" ]]; }

# ASG 最近没成功的启动活动（vCPU 配额不够、机型缺货、子网没有 IP 等），超时时打印原因
asg_failures() {
  aws autoscaling describe-scaling-activities --auto-scaling-group-name "$asg" --max-items 10 \
    --query "Activities[?StartTime>=\`$(date -u -d "@$t0" +%FT%TZ)\` && StatusCode!='Successful' && StatusCode!='InProgress'].[StatusCode,StatusMessage]" \
    --output text 2>/dev/null | sort -u | cut -c1-300
}
wait_for() {  # wait_for <描述> <超时秒> <命令...>：命令返回 0 即完成
  local desc="$1" timeout="$2"; shift 2
  local start; start=$(now)
  until "$@"; do
    if (( $(now) - start > timeout )); then
      f="$(asg_failures)"; [[ -n "$f" ]] && log "ASG launch failures since this scale started:"$'\n'"$f"
      die "timeout waiting for: $desc"
    fi
    sleep 3
  done
  mark "$desc"
}
# 节点组上限小于目标数时调到 CN_MAX（ASG 的上限跟着节点组走，期望数超过上限会被拒绝）
raise_nodegroup_max() {
  local cfg max min want uid st
  cfg="$(aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$CN_NODEGROUP" --query 'nodegroup.scalingConfig.[minSize,maxSize]' --output text)"
  read -r min max <<<"$cfg"
  # 期望数用 ASG 的实际值：EKS 节点组里的 desiredSize 会落后于 ASG（本脚本直接改 ASG），用它会多开或多关节点
  want="$(asg_desired)"
  (( max >= target )) && return 0
  mark "nodegroup $CN_NODEGROUP max $max < $target: raising to CN_MAX=$CN_MAX"
  uid="$(aws eks update-nodegroup-config --cluster-name "$CLUSTER_NAME" --nodegroup-name "$CN_NODEGROUP" \
          --scaling-config "minSize=$min,maxSize=$CN_MAX,desiredSize=$want" --query 'update.id' --output text)"
  local start; start=$(now)
  until st="$(aws eks describe-update --name "$CLUSTER_NAME" --nodegroup-name "$CN_NODEGROUP" --update-id "$uid" --query 'update.status' --output text)"; [[ "$st" == Successful ]]; do
    [[ "$st" == Failed || "$st" == Cancelled ]] && die "nodegroup update $uid $st: $(aws eks describe-update --name "$CLUSTER_NAME" --nodegroup-name "$CN_NODEGROUP" --update-id "$uid" --query 'update.errors[].errorMessage' --output text)"
    (( $(now) - start > 600 )) && die "nodegroup update $uid not finished after 10 min"
    sleep 5
  done
  mark "nodegroup $CN_NODEGROUP max = $CN_MAX"
}

# 副本数由 Operator 落实到 StatefulSet；Operator 不在时改 CR 不会生效，直接报错而不是干等
[[ "$(kc get deploy "${SR_NAME}-operator" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] 2>/dev/null \
  || die "StarRocks operator (deploy/${SR_NAME}-operator) is not ready; fix it before scaling"
suspend_cn_az_rebalance
asg_desired() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" \
    --query 'AutoScalingGroups[0].DesiredCapacity' --output text
}
mark "scale CN $cur -> $target (asg=$asg, desired=$(asg_desired))"

if (( target > cur )); then
  raise_nodegroup_max
  aws autoscaling set-desired-capacity --auto-scaling-group-name "$asg" --desired-capacity "$target"
  mark "ASG desired capacity = $target"
  kc patch starrockscluster "$SR_NAME" --type merge -p "{\"spec\":{\"starRocksCnSpec\":{\"replicas\":$target}}}" >/dev/null
  mark "StarRocksCluster CN replicas = $target"

  wait_for "$target CN nodes Ready"     900 ge "$target" ready_cn_nodes
  wait_for "$target CN pods Ready"      900 ge "$target" ready_cn_pods
  wait_for "$target CN Alive in FE"     300 ge "$target" alive_cn_count

elif (( target < cur )); then
  # 先在 FE 里摘掉要下线的 CN，再删 Pod。3.3 的 FE 不感知 CN 优雅退出，
  # 直接删 Pod 时 FE 会继续把新查询发给正在退出的 CN，导致查询失败。
  # CN 只在启动时注册一次，被摘掉后不会自己加回来。
  for (( i = target; i < cur; i++ )); do
    host="${SR_NAME}-cn-${i}.${SR_NAME}-cn-search.${NAMESPACE}.svc.cluster.local"
    sql "ALTER SYSTEM DROP COMPUTE NODE \"${host}:${CN_HEARTBEAT_PORT}\"" 2>/dev/null \
      || log "  $host not registered in FE, skip"
  done
  mark "dropped CN $target..$(( cur - 1 )) from FE, draining ${DRAIN_SECONDS}s for running queries"
  sleep "$DRAIN_SECONDS"
  kc patch starrockscluster "$SR_NAME" --type merge -p "{\"spec\":{\"starRocksCnSpec\":{\"replicas\":$target}}}" >/dev/null
  mark "StarRocksCluster CN replicas = $target"
  wait_for "CN pods = $target"          600 le "$target" cn_pod_count
  wait_for "FE registered CN = $target" 600 le "$target" registered_cn_count

  # 只终止没有 CN Pod 的节点
  busy="$(kc get pods -l app.kubernetes.io/component=cn -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}')"
  for node in $(kubectl get nodes -l starrocks/role=cn -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
    grep -qx "$node" <<<"$busy" && continue
    iid="$(kubectl get node "$node" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
    kubectl cordon "$node" >/dev/null
    aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$iid" \
      --should-decrement-desired-capacity >/dev/null
    mark "terminating idle node $node ($iid)"
  done
else
  mark "CN replicas already $target"
fi

# 不在这里调小 ASG 期望数：ASG 会按自己的策略挑实例终止，可能挑中正在服务的 CN。
# 期望数只通过「终止指定的空闲实例并同步减 1」来降低。
d="$(asg_desired)"
(( d == target )) || log "WARNING: ASG desired=$d != CN replicas=$target; check for idle or missing CN nodes"

mark "done: CN alive=$(alive_cn_count) registered=$(registered_cn_count) pods=$(cn_pod_count)"
log "log: $LOG"
