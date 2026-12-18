#!/bin/sh
# StarRocks 节点自动修复（在集群里常驻运行，每 INTERVAL 秒检查一次）。只做安全、幂等的动作：
#   1. 补回坏节点：StarRocks 节点 NotReady 超过 NOTREADY_SECONDS，且它的 EC2 在 ASG 里还是 InService，
#      就把实例标记为 Unhealthy，ASG 立即终止它并启动替换实例。节点数不变，不会多开机器。
#      （EC2 状态检查发现不了 kubelet 卡死、网络隔离这类故障，ASG 自己永远不会替换。）
#   2. 不等节点组的 drain：被标记的实例进入 ASG 的 Terminating:Wait 后（EKS 节点组的终止钩子最长等 30 分钟
#      去 drain，而 NotReady 的节点永远 drain 不完），直接完成生命周期动作，让实例马上终止。
#   3. 清理残留：删除挂在已终止 EC2 上的 VolumeAttachment（否则 EBS 要 6 分钟才强制分离），
#      强制删除已死节点上的 StarRocks Pod（否则要等 5 分钟驱逐或节点对象消失，StatefulSet 才会重建）。
# 保护：同时 NotReady 的节点超过 MAX_PARALLEL 台时只告警不动作（多半是网络或控制面问题，替换会扩大事故）；
#       每台实例只标记一次；每小时最多 MAX_ACTIONS_PER_HOUR 次替换。不做扩容、缩容、uncordon。
set -u
NS="${NAMESPACE:-starrocks}"
INTERVAL="${INTERVAL:-15}"
NOTREADY_SECONDS="${NOTREADY_SECONDS:-30}"
MAX_PARALLEL="${MAX_PARALLEL:-1}"
MAX_ACTIONS_PER_HOUR="${MAX_ACTIONS_PER_HOUR:-3}"
DRY_RUN="${DRY_RUN:-false}"
# 自动替换哪些角色的节点。默认只替换 CN：FE 的 EBS 卷绑定可用区，节点组跨多个可用区时替换节点可能落到别的区，
# FE 就再也挂不上卷。每台 FE 独占一个可用区（3 FE 跨 3 区）时可以设为 "cn fe"。
HEAL_ROLES="${HEAL_ROLES:-cn}"
TOPIC="${SNS_TOPIC_ARN:-}"
CLUSTER="${CLUSTER_NAME:-}"

log() { echo "$(date -u +%FT%TZ) $*"; }
notify() {  # 主题、正文
  log "NOTIFY $1: $2"
  [ -n "$TOPIC" ] && aws sns publish --topic-arn "$TOPIC" --subject "[autoheal] $1 ($CLUSTER)" --message "$2" >/dev/null 2>&1
  return 0
}
iid_of() { echo "$1" | awk -F/ '{print $NF}'; }
ec2_state() { aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo unknown; }
asg_state() { aws autoscaling describe-auto-scaling-instances --instance-ids "$1" --query 'AutoScalingInstances[0].[LifecycleState,HealthStatus,AutoScalingGroupName]' --output text 2>/dev/null; }

MARKED=" "        # 已经标记过的实例
ACTIONS=""        # 最近替换动作的时间戳
WARNED_PARALLEL=0

heal_notready() {
  nowt=$(date +%s)
  # 节点名 providerID Ready状态 Ready最后变化时间
  list=$(kubectl get nodes -l starrocks/role -o jsonpath='{range .items[*]}{.metadata.name} {.spec.providerID} {.metadata.labels.starrocks/role} {range .status.conditions[?(@.type=="Ready")]}{.status} {.lastTransitionTime}{end}{"\n"}{end}') || return
  bad=$(echo "$list" | awk -v now="$nowt" -v lim="$NOTREADY_SECONDS" '
    $4 != "True" && $5 != "" {
      cmd = "date -d " $5 " +%s"; cmd | getline t; close(cmd)
      if (now - t >= lim) print $1, $2, $3, now - t }')
  [ -z "$bad" ] && { WARNED_PARALLEL=0; return; }
  n=$(echo "$bad" | wc -l)
  if [ "$n" -gt "$MAX_PARALLEL" ]; then
    [ "$WARNED_PARALLEL" = 0 ] && notify "NOT acting: $n nodes NotReady" "More than MAX_PARALLEL=$MAX_PARALLEL StarRocks nodes are NotReady at once; this looks like a network/control-plane problem, so autoheal will not replace nodes. Nodes: $(echo "$bad" | awk '{print $1}' | tr '\n' ' ')"
    WARNED_PARALLEL=1; return
  fi
  WARNED_PARALLEL=0
  echo "$bad" | while read -r node pid role age; do
    iid=$(iid_of "$pid")
    case " $HEAL_ROLES " in *" $role "*) ;; *)
      log "node $node ($role) NotReady ${age}s: role not in HEAL_ROLES, alert only (srctl doctor)"; continue ;; esac
    case "$MARKED" in *" $iid "*) continue ;; esac
    set -- $(asg_state "$iid")
    life="${1:-None}"; health="${2:-}"; asg="${3:-}"
    if [ "$life" != InService ] || [ "$health" != HEALTHY ]; then
      log "node $node ($iid) NotReady ${age}s, ASG state $life/$health: ASG is already replacing it"; continue
    fi
    # 每小时动作上限
    recent=$(for t in $ACTIONS; do [ $((nowt - t)) -lt 3600 ] && echo "$t"; done)
    if [ "$(echo "$recent" | grep -c .)" -ge "$MAX_ACTIONS_PER_HOUR" ]; then
      notify "rate limit reached" "node $node ($iid, $role) NotReady ${age}s but $MAX_ACTIONS_PER_HOUR replacements already happened in the last hour; not acting. Run srctl doctor."
      continue
    fi
    if [ "$DRY_RUN" = true ]; then log "DRY_RUN: would mark $iid unhealthy"; continue; fi
    if aws autoscaling set-instance-health --instance-id "$iid" --health-status Unhealthy --no-should-respect-grace-period 2>/tmp/err; then
      notify "replacing $role node $node" "Node $node ($iid, role=$role) has been NotReady for ${age}s while EC2/ASG still report it healthy. Marked it Unhealthy in $asg; ASG is terminating it and launching a replacement (node count unchanged)."
    else
      log "set-instance-health failed for $iid: $(cat /tmp/err)"
    fi
    echo "$iid" >> /tmp/marked; echo "$nowt" >> /tmp/actions
  done
  [ -f /tmp/marked ] && MARKED=" $(sort -u /tmp/marked | tr '\n' ' ') "
  [ -f /tmp/actions ] && ACTIONS=$(cat /tmp/actions)
}

dead_node() {  # 节点对象不存在；或者它的 EC2 已经不在运行；或者节点 NotReady 且实例正在被 ASG 终止
  pid=$(kubectl get node "$1" -o jsonpath='{.spec.providerID}' 2>/dev/null)
  [ -z "$pid" ] && return 0
  iid=$(iid_of "$pid")
  case "$(ec2_state "$iid")" in shutting-down|terminated|stopping|stopped) return 0 ;; esac
  ready=$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if [ "$ready" != True ]; then
    set -- $(asg_state "$iid")
    case "${1:-}" in Terminating*) return 0 ;; esac
  fi
  return 1
}

# 被 ASG 终止、但卡在 Terminating:Wait 的 NotReady 节点：完成生命周期动作，不再等 drain
finish_termination() {
  kubectl get nodes -l starrocks/role -o jsonpath='{range .items[*]}{.metadata.name} {.spec.providerID} {range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' |
  while read -r node pid ready; do
    [ "$ready" = True ] && continue
    iid=$(iid_of "$pid")
    set -- $(asg_state "$iid")
    [ "${1:-}" = "Terminating:Wait" ] || continue
    asg="${3:-}"
    hooks=$(aws autoscaling describe-lifecycle-hooks --auto-scaling-group-name "$asg" \
      --query "LifecycleHooks[?LifecycleTransition=='autoscaling:EC2_INSTANCE_TERMINATING'].LifecycleHookName" --output text 2>/dev/null)
    for h in $hooks; do
      [ "$DRY_RUN" = true ] && { log "DRY_RUN: would complete $h for $iid"; continue; }
      aws autoscaling complete-lifecycle-action --auto-scaling-group-name "$asg" --lifecycle-hook-name "$h" \
        --instance-id "$iid" --lifecycle-action-result CONTINUE >/dev/null 2>&1 \
        && log "completed lifecycle hook $h for NotReady $node ($iid): it can't be drained, terminating now"
    done
  done
}

cleanup() {
  pvs=$(kubectl -n "$NS" get pvc -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}')
  kubectl get volumeattachment -o jsonpath='{range .items[*]}{.metadata.name} {.spec.source.persistentVolumeName} {.spec.nodeName}{"\n"}{end}' |
  while read -r va pv node; do
    [ -z "$va" ] && continue
    echo "$pvs" | grep -qx "$pv" || continue
    dead_node "$node" || continue
    [ "$DRY_RUN" = true ] && { log "DRY_RUN: would delete VolumeAttachment $va"; continue; }
    kubectl delete volumeattachment "$va" --wait=false >/dev/null && notify "released volume $pv" "Deleted VolumeAttachment of $pv on dead node $node so the replacement pod can attach it without the 6-minute force-detach wait."
  done
  # 不只是 Terminating 的 Pod：节点已死时，Pod 要等 5 分钟才会被驱逐，StatefulSet 才会在新节点上重建它
  kubectl -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}' |
  while read -r pod node; do
    [ -z "$pod" ] || [ -z "$node" ] && continue
    dead_node "$node" || continue
    [ "$DRY_RUN" = true ] && { log "DRY_RUN: would force-delete $pod"; continue; }
    kubectl -n "$NS" delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1 && log "force-deleted pod $pod on dead node $node"
  done
}

log "autoheal started: interval=${INTERVAL}s notready=${NOTREADY_SECONDS}s max_parallel=$MAX_PARALLEL max_actions_per_hour=$MAX_ACTIONS_PER_HOUR heal_roles=\"$HEAL_ROLES\" dry_run=$DRY_RUN"
LAST_BEAT=0
while true; do
  heal_notready
  finish_termination
  cleanup
  # 心跳：CloudWatch 告警 AutohealHeartbeat 缺数据就告警（autoheal 挂了、卡住、权限坏了都能发现）
  t=$(date +%s)
  if [ $((t - LAST_BEAT)) -ge 60 ]; then
    aws cloudwatch put-metric-data --namespace "StarRocks/$CLUSTER" --metric-name AutohealHeartbeat --value 1 >/dev/null 2>&1 \
      || log "heartbeat put-metric-data failed"
    LAST_BEAT=$t
  fi
  sleep "$INTERVAL"
done
