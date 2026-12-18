#!/bin/sh
# 集群内的基础监控（常驻，每 INTERVAL 秒一次），把指标写进 CloudWatch（命名空间 StarRocks/<集群>），
# 告警由 CloudWatch Alarm 发到 SNS。不依赖集群外的 Prometheus：Prometheus 挂了或没接，这些告警照样有。
#   Heartbeat            本程序活着（告警：缺数据 = 告警）
#   HasLeader            有 FE 报告自己是 Leader
#   FEAlive / FETotal    FE 登记数 / 存活数（Leader 的 /metrics）
#   CNAlive / CNTotal
#   FEHeapUsedPct        Leader 的堆使用率
#   MaxCompactionScore   Leader 看到的最大 compaction 分数（超过 100 导入限速，超过 2000 拒绝导入）
#   QueryTotal / QueryErrPct   本周期所有 FE 的查询数、失败率（%，没有查询时不发）
#   LoadTxnFailed        本周期失败的导入事务数（所有 FE 合计）
#   SlowQueries          本周期的慢查询数（超过 FE 的 qe_slow_log_ms，默认 5 秒）
#   MetaLogCount         Leader 上次 checkpoint 之后的元数据日志条数（checkpoint 卡住会一直涨）
#   FollowerJournalLag   Leader 的 journal 号减去最慢 Follower 的（回放落后）
#   RoutineLoadPaused    暂停的 Routine Load 作业数
#   PodRestarts          本周期内 StarRocks 命名空间里容器重启次数
#   PodsNotReady         命名空间里未就绪的 Pod 数（Running/Pending 但没 Ready）
#   NodeDiskUsedPct      每个角色（fe/cn）节点根盘的最高使用率（CN 本地缓存也在这块盘）
#   FEMetaVolUsedPct / FELogVolUsedPct   FE 元数据卷 / 日志卷的最高使用率
set -u
NS="${NAMESPACE:-starrocks}"; CLUSTER="${CLUSTER_NAME}"; INTERVAL="${INTERVAL:-60}"
CWNS="StarRocks/${CLUSTER}"; SR="${SR_NAME:-kube-starrocks}"
log() { echo "$(date -u +%FT%TZ) $*"; }
prev_restarts=""; prev_counters=""
while true; do
  data=""
  add() { data="$data MetricName=$1,Value=$2${3:+,Dimensions=[$3]}"; }
  add Heartbeat 1
  # ---- FE / CN 状态：找 Leader ----
  leader=""; fes=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=fe -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' 2>/dev/null)
  # 所有 FE 的计数器求和（查询、导入事务、慢查询），journal 号取最小（最慢的 FE）
  sums=""; minj=""
  for ip in $fes; do
    m=$(curl -s --max-time 3 "http://$ip:8030/metrics" 2>/dev/null) || continue
    [ -n "$m" ] || continue
    if echo "$m" | grep -q '^node_info{type="is_master"} 1'; then leader="$m"; fi
    sums="$sums
$(echo "$m" | awk '/^starrocks_fe_(query_total|query_err|txn_failed|slow_query) /{print $1, $2}')"
    j=$(echo "$m" | awk '/^starrocks_fe_max_journal_id /{print $2}')
    [ -n "$j" ] && { [ -z "$minj" ] || [ "$j" -lt "$minj" ]; } && minj=$j
  done
  cur=$(echo "$sums" | awk 'NF==2{s[$1]+=$2} END{printf "%d %d %d %d", s["starrocks_fe_query_total"], s["starrocks_fe_query_err"], s["starrocks_fe_txn_failed"], s["starrocks_fe_slow_query"]}')
  if [ -n "$prev_counters" ]; then
    # 有 FE 重启时计数器归零，差值为负：这个周期不发
    set -- $cur $prev_counters
    dq=$(( $1 - $5 )); de=$(( $2 - $6 )); dt=$(( $3 - $7 )); ds=$(( $4 - $8 ))
    if [ $dq -ge 0 ] && [ $de -ge 0 ] && [ $dt -ge 0 ] && [ $ds -ge 0 ]; then
      add QueryTotal $dq; add LoadTxnFailed $dt; add SlowQueries $ds
      [ $dq -gt 0 ] && add QueryErrPct "$(awk -v e=$de -v q=$dq 'BEGIN{printf "%.1f", e*100/q}')"
    fi
  fi
  prev_counters="$cur"
  if [ -n "$leader" ]; then
    add HasLeader 1
    g() { echo "$leader" | awk -v k="$1" -v s="$2" 'index($0,"node_info{type=\""k"\", state=\""s"\"}")==1 {print $NF}'; }
    add FEAlive "$(g fe_node_num alive)"; add FETotal "$(g fe_node_num total)"
    add CNAlive "$(g cn_node_num alive)"; add CNTotal "$(g cn_node_num total)"
    hu=$(echo "$leader" | awk '/^jvm_heap_size_bytes\{type="used"\}/{u=$2} /^jvm_heap_size_bytes\{type="max"\}/{m=$2} END{if(m>0) printf "%.1f", u*100/m}')
    [ -n "$hu" ] && add FEHeapUsedPct "$hu"
    cs=$(echo "$leader" | awk '/^starrocks_fe_max_tablet_compaction_score /{print $2}')
    [ -n "$cs" ] && add MaxCompactionScore "$cs"
    ml=$(echo "$leader" | awk '/^starrocks_fe_meta_log_count /{print $2}')
    [ -n "$ml" ] && add MetaLogCount "$ml"
    lj=$(echo "$leader" | awk '/^starrocks_fe_max_journal_id /{print $2}')
    [ -n "$lj" ] && [ -n "$minj" ] && add FollowerJournalLag $(( lj - minj ))
    rp=$(echo "$leader" | awk 'index($0,"starrocks_fe_routine_load_jobs{state=\"PAUSED\"} ")==1 {print $2}')
    [ -n "$rp" ] && add RoutineLoadPaused "$rp"
  else
    add HasLeader 0
  fi
  # ---- Pod 重启 / 未就绪 ----
  pods=$(kubectl -n "$NS" get pods -o json 2>/dev/null)
  if [ -n "$pods" ]; then
    r=$(echo "$pods" | jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
    [ -n "$prev_restarts" ] && add PodRestarts "$(( r > prev_restarts ? r - prev_restarts : 0 ))"
    prev_restarts=$r
    nr=$(echo "$pods" | jq '[.items[] | select(.status.phase=="Running" or .status.phase=="Pending")
          | select([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length == 0)] | length')
    add PodsNotReady "$nr"
  fi
  # ---- 磁盘：kubelet stats/summary ----
  for role in fe cn; do
    maxp=""; metap=""; logp=""
    for n in $(kubectl get nodes -l starrocks/role=$role -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
      s=$(kubectl get --raw "/api/v1/nodes/$n/proxy/stats/summary" 2>/dev/null) || continue
      p=$(echo "$s" | jq '.node.fs | if .capacityBytes > 0 then (.usedBytes*100/.capacityBytes) else 0 end')
      maxp=$(echo "$maxp $p" | awk '{m=0; for(i=1;i<=NF;i++) if($i>m) m=$i; printf "%.1f", m}')
      if [ $role = fe ]; then
        v=$(echo "$s" | jq -r --arg ns "$NS" '.pods[] | select(.podRef.namespace==$ns) | .volume[]? | select(.pvcRef != null)
              | "\(.pvcRef.name) \(if .capacityBytes>0 then .usedBytes*100/.capacityBytes else 0 end)"')
        metap=$(echo "$metap $(echo "$v" | awk '$1 ~ /^fe-meta-/ {print $2}')" | awk '{m=0; for(i=1;i<=NF;i++) if($i>m) m=$i; printf "%.1f", m}')
        logp=$(echo "$logp $(echo "$v" | awk '$1 ~ /^fe-log-/ {print $2}')" | awk '{m=0; for(i=1;i<=NF;i++) if($i>m) m=$i; printf "%.1f", m}')
      fi
    done
    [ -n "$maxp" ] && add NodeDiskUsedPct "$maxp" "{Name=Role,Value=$role}"
    [ $role = fe ] && [ -n "$metap" ] && add FEMetaVolUsedPct "$metap" && add FELogVolUsedPct "$logp"
  done
  # shellcheck disable=SC2086
  if ! out=$(aws cloudwatch put-metric-data --namespace "$CWNS" --metric-data $data 2>&1); then log "put-metric-data failed: $out"; fi
  sleep "$INTERVAL"
done
