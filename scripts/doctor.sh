#!/usr/bin/env bash
# 集群体检：逐项检查，告诉你哪里有问题、该执行哪条命令。只读，不改任何东西。
# 退出码：0 全部正常；1 有警告；2 有故障。
source "$(dirname "$0")/lib.sh"
set +e

worst=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      → %s\n' "$2"; (( worst < 1 )) && worst=1; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      → %s\n' "$2"; worst=2; }
sec()  { printf '\n%s\n' "$1"; }

ec2_state() { aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo unknown; }

sec "Kubernetes"
if ! kubectl version --request-timeout=10s >/dev/null 2>&1; then
  bad "cannot reach the EKS API" "aws eks update-kubeconfig --name $CLUSTER_NAME --region $AWS_REGION"; exit 2
fi
ok "EKS API reachable"
op_ready="$(kc get deploy kube-starrocks-operator -o jsonpath="{.status.readyReplicas}" 2>/dev/null)"
[[ "${op_ready:-0}" -ge 1 ]] && ok "StarRocks Operator running" \
  || bad "StarRocks Operator not running: scaling and restarts won't be reconciled" "kubectl -n $NAMESPACE get deploy; then srctl deploy"

sec "Nodes"
while read -r name pid role ready unsched; do
  [[ -z "$name" ]] && continue
  iid="${pid##*/}"
  if [[ "$ready" != True ]]; then
    st="$(ec2_state "$iid")"
    if kc get deploy sr-autoheal >/dev/null 2>&1 && [[ " ${AUTOHEAL_ROLES:-cn} " == *" $role "* ]]; then
      warn "$role node $name NotReady (EC2 $iid: $st)" "autoheal replaces it after ${AUTOHEAL_NOTREADY_SECONDS:-30}s; watch: kubectl -n $NAMESPACE logs deploy/sr-autoheal"
    else
      bad "$role node $name NotReady (EC2 $iid: $st)" "aws autoscaling set-instance-health --instance-id $iid --health-status Unhealthy  (ASG replaces it), then srctl recover"
    fi
  elif [[ "$unsched" == true ]]; then
    life="$(aws autoscaling describe-auto-scaling-instances --instance-ids "$iid" --query 'AutoScalingInstances[0].LifecycleState' --output text 2>/dev/null)"
    if [[ "$life" == InService ]]; then
      bad "$role node $name is cordoned although $iid is InService (stale drain after IP reuse?)" "srctl recover   (uncordons it; don't run during a node-group upgrade)"
    else
      warn "$role node $name cordoned ($iid: $life) — probably being drained/replaced"
    fi
  else
    ok "$role node $name Ready"
  fi
done < <(kubectl get nodes -l starrocks/role -o jsonpath='{range .items[*]}{.metadata.name} {.spec.providerID} {.metadata.labels.starrocks/role} {range .status.conditions[?(@.type=="Ready")]}{.status}{end} {.spec.unschedulable}{"\n"}{end}')

stale_va=0
while read -r va node; do
  [[ -z "$va" ]] && continue
  pid="$(kubectl get node "$node" -o jsonpath='{.spec.providerID}' 2>/dev/null)"
  [[ -z "$pid" || "$(ec2_state "${pid##*/}")" =~ ^(shutting-down|terminated|stopped|stopping)$ ]] && stale_va=$((stale_va + 1))
done < <(kubectl get volumeattachment -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}')
(( stale_va > 0 )) && bad "$stale_va EBS volume attachment(s) still held by dead instances (FE would wait ~6 min)" "srctl recover"
stuck="$(kc get pods -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}{"\n"}{end}' | grep -c .)"
(( stuck > 0 )) && warn "$stuck pod(s) stuck in Terminating" "srctl recover   (force-deletes those on dead nodes)"

sec "FE"
fe_ready="$(kc get sts "${SR_NAME}-fe" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
[[ "${fe_ready:-0}" -ge "$FE_REPLICAS" ]] && ok "FE pods ready: ${fe_ready}/${FE_REPLICAS}" \
  || bad "FE pods ready: ${fe_ready:-0}/${FE_REPLICAS}"
for p in $(kc get pods -l app.kubernetes.io/component=fe -o jsonpath='{.items[*].metadata.name}'); do
  phase="$(kc get pod "$p" -o jsonpath='{.status.phase}')"
  init="$(kc get pod "$p" -o jsonpath='{.status.initContainerStatuses[?(@.name=="meta-guard")].state.terminated.exitCode}{.status.initContainerStatuses[?(@.name=="meta-guard")].lastState.terminated.exitCode}')"
  if [[ "$init" == *1* ]] && [[ "$phase" != Running ]]; then
    bad "$p refused to start: FE metadata is empty but the cluster was initialized (startup guard)" \
        "restore metadata: srctl restore --snapshot <snap-id> | --s3 <uri>; then srctl check-tables --fix before resuming writes"
  elif [[ "$phase" == Pending ]]; then
    reason="$(kubectl -n "$NAMESPACE" get events --field-selector involvedObject.name="$p" --sort-by=.lastTimestamp -o jsonpath='{.items[-1:].message}' 2>/dev/null)"
    if [[ "$reason" == *"volume node affinity"* ]]; then
      bad "$p Pending: its EBS volume is in another AZ than every FE node" "the FE node group must have a node in the volume's AZ (one AZ per FE); see README"
    elif [[ "$reason" == *unschedulable* || "$reason" == *untolerated* ]]; then
      bad "$p Pending: $reason" "srctl recover   (if a node is wrongly cordoned)"
    else
      warn "$p Pending: ${reason:-unknown}"
    fi
  fi
done
frontends="$(sql "SHOW FRONTENDS" -B 2>/dev/null)"
if [[ -z "$frontends" ]]; then
  bad "cannot run SQL on $FE_POD (no FE serving)" "see the FE items above"
else
  leader="$(awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $h["Role"]=="LEADER"{print $h["Name"]}' <<<"$frontends")"
  dead="$(awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $h["Alive"]!="true"{print $h["Name"]}' <<<"$frontends")"
  [[ -n "$leader" ]] && ok "FE leader: ${leader%%.*}" || bad "no FE leader" "check FE logs: kubectl -n $NAMESPACE logs $FE_POD"
  [[ -z "$dead" ]] && ok "all registered FE alive" || bad "FE not alive: $(echo $dead | tr ' ' ',')"
fi

sec "CN"
want="$(cn_replicas)"; cn_ready="$(kc get sts "${SR_NAME}-cn" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
if [[ -n "$frontends" ]]; then
  alive="$(alive_cn_count)"; reg="$(registered_cn_count)"
  if [[ "${alive:-0}" -eq 0 ]]; then
    bad "no CN alive (desired $want): every query fails" "autoheal/ASG replace failed nodes; to recover faster or take full load: srctl scale 8"
  elif [[ "$alive" -lt "$want" ]]; then
    warn "CN alive $alive / desired $want (registered $reg, pods ready ${cn_ready:-0})" "usually a node being replaced; if it persists: srctl recover, or srctl scale $want"
  else
    ok "CN alive $alive / desired $want"
  fi
  (( reg > want )) && warn "FE has $reg CN registered but desired is $want (leftover registrations)" "srctl scale $want"
fi
asg="$(cn_asg)"
desired="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --query 'AutoScalingGroups[0].DesiredCapacity' --output text)"
[[ "$desired" == "$want" ]] && ok "CN ASG desired $desired matches CR replicas" \
  || warn "CN ASG desired $desired but CR replicas $want" "srctl scale $want"
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" \
  --query 'AutoScalingGroups[0].SuspendedProcesses[].ProcessName' --output text | grep -qw AZRebalance \
  && ok "AZRebalance suspended on CN ASG" \
  || bad "AZRebalance is active on CN ASG: scale-in may terminate a serving CN" "srctl scale $want   (suspends it)"

sec "StarRocks internals"
if [[ -n "$frontends" ]]; then
  lpod="${leader%%.*}"
  # 1) follower 回放落后：各存活 FE 的 ReplayedJournalId 与最大值之差
  lag="$(awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $h["Alive"]=="true"{j=$h["ReplayedJournalId"]+0; if(mx==""||j>mx)mx=j; if(mn==""||j<mn)mn=j} END{print mx-mn}' <<<"$frontends")"
  if (( ${lag:-0} > ${DOCTOR_FOLLOWER_LAG:-10000} )); then
    warn "FE follower replay lag $lag journals: queries on that FE may see stale metadata (No alive backend etc.)" "kubectl -n $NAMESPACE logs <fe-pod> -c fe | grep -i replay; restart the lagging FE if it doesn't catch up"
  else ok "FE follower replay lag ${lag:-0} journals"; fi
  m="$( [[ -n "$lpod" ]] && kc exec "$lpod" -c fe -- curl -s --max-time 5 localhost:8030/metrics 2>/dev/null)"
  if [[ -n "$m" ]]; then
    # 2) checkpoint：自上次 image 以来的 journal 数；正常每 50000 条做一次
    ml="$(awk '/^starrocks_fe_meta_log_count /{print $2}' <<<"$m")"
    if (( ${ml:-0} > ${DOCTOR_META_LOG_COUNT:-150000} )); then
      bad "leader has $ml journals since the last image: checkpoint is not running (restart/replay will be slow, BDB grows)" "kubectl -n $NAMESPACE logs $lpod -c fe | grep -i checkpoint; check FE heap (checkpoint needs a second copy of metadata)"
    else ok "checkpoint healthy (${ml:-0} journals since last image)"; fi
    # 3) compaction score：>100 导入被限速，>2000 拒绝导入
    cs="$(awk '/^starrocks_fe_max_tablet_compaction_score /{printf "%d", $2}' <<<"$m")"
    if (( ${cs:-0} > 1000 )); then
      bad "max compaction score $cs: loads are throttled and will be rejected above 2000" "srctl doctor's compaction item below; check CN health and SHOW PROC '/compactions'"
    elif (( ${cs:-0} > 100 )); then
      warn "max compaction score $cs: loads are slowed down (commit rate limited)" "usually catches up by itself; if it keeps rising check stuck compactions below"
    else ok "max compaction score ${cs:-0}"; fi
    rp="$(awk 'index($0,"starrocks_fe_routine_load_jobs{state=\"PAUSED\"} ")==1 {print $2}' <<<"$m")"
    (( ${rp:-0} > 0 )) && warn "$rp Routine Load job(s) PAUSED" "SHOW ROUTINE LOAD in each database; fix the cause, then RESUME ROUTINE LOAD FOR <job>" \
      || ok "no paused Routine Load jobs"
  else
    warn "cannot read FE leader metrics from $lpod"
  fi
  # 4) 卡住的 compaction：已开始、未结束且超过 30 分钟（AZ 故障时子任务会挂在不可达的 CN 上）
  comp="$(SQL_POD="${lpod:-$FE_POD}" sql "SHOW PROC '/compactions'" -B 2>/dev/null)"; comp_rc=$?   # 新集群没有记录时输出为空
  now="$(date -u +%s)"; tz_off="$(kc exec "${lpod:-$FE_POD}" -c fe -- date +%z 2>/dev/null)"
  stuck="$(awk -F'\t' -v now="$now" -v lim="${DOCTOR_COMPACTION_STUCK_SECONDS:-1800}" -v tz="${tz_off:-+0000}" '
    NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}
    $h["FinishTime"]=="" && $h["StartTime"]!="" {
      s=$h["StartTime"]; gsub(/[-:]/," ",s); t=mktime(s, 1); off=(substr(tz,2,2)*3600+substr(tz,4,2)*60)*(substr(tz,1,1)=="-"?-1:1)
      if (now-(t-off) > lim) printf "%s(txn %s, since %s) ", $h["Partition"], $h["TxnID"], $h["StartTime"] }' <<<"$comp")"
  if [[ -n "$stuck" ]]; then
    bad "compaction running > $(( ${DOCTOR_COMPACTION_STUCK_SECONDS:-1800} / 60 )) min: $stuck" \
        "the job aborts after lake_compaction_default_timeout_second (fe.conf, ${LAKE_COMPACTION_TIMEOUT_SECONDS:-1800}s); a dead CN in an unreachable AZ is the usual cause — check srctl doctor's CN section"
  elif (( comp_rc == 0 )); then ok "no compaction stuck > $(( ${DOCTOR_COMPACTION_STUCK_SECONDS:-1800} / 60 )) min"
  else warn "cannot read SHOW PROC '/compactions'"; fi
  # 5) 存储卷
  sv="$(sql "SHOW STORAGE VOLUMES" -N 2>/dev/null | head -1)"
  if [[ -n "$sv" ]]; then
    en="$(sql "DESC STORAGE VOLUME \`$sv\`" -B 2>/dev/null | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}{print $h["IsDefault"], $h["Enabled"], $h["Location"]}')"
    read -r isdef enabled loc <<<"$en"
    [[ "$enabled" == true && "$isdef" == true && "$loc" == "s3://$S3_BUCKET"* ]] && ok "storage volume $sv enabled, default, at $loc" \
      || bad "storage volume $sv: default=$isdef enabled=$enabled location=$loc (expected s3://$S3_BUCKET)" "DESC STORAGE VOLUME $sv; srctl deploy recreates it"
  else bad "no storage volume: tables can't be created" "srctl deploy"; fi
  # 6) 动态参数与模板一致
  if [[ -x "$ROOT_DIR/scripts/sr-config.sh" ]]; then
    drift="$("$ROOT_DIR/scripts/sr-config.sh" check --quiet 2>/dev/null)"; rc=$?
    if (( rc == 0 )); then ok "FE/CN dynamic configs match config.env"
    else warn "config drift: $(echo $drift | cut -c1-300)" "srctl config check: srctl deploy if not deployed yet, srctl config set <fe|cn> <key>=<value> if a node differs"; fi
  fi
fi

sec "Protection & backup"
# 可选组件：DOCTOR_EXPECT 里列出的（默认 autoheal backup alarms，生产建议）没开时警告，没列出的只报告状态
expect="${DOCTOR_EXPECT-autoheal backup alarms}"
optional() {   # optional <名字> <资源> <没开时的后果> <打开命令>
  local name="$1" res="$2" why="$3" how="$4" r
  if kc get $res >/dev/null 2>&1; then
    r="$(kc get $res -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
    if [[ "$res" == deploy/* && "${r:-0}" -lt 1 ]]; then bad "$name deployed but not ready" "kubectl -n $NAMESPACE describe $res"
    else ok "$name on"; fi
  elif [[ " $expect " == *" $name "* ]]; then warn "$name off: $why" "$how   (or remove $name from DOCTOR_EXPECT if this is intended)"
  else ok "$name off (not in DOCTOR_EXPECT)"; fi
}
optional autoheal deploy/sr-autoheal "failed nodes wait for manual action" "srctl autoheal on"
optional backup cronjob/sr-fe-meta-backup "no copy of FE metadata outside the cluster (3.3 has no cluster snapshot)" "srctl backup-cron on"
optional alarms deploy/sr-monitor "nobody is notified when the cluster breaks" "srctl alarms"
if kc get sts "${SR_NAME}-fe" -o jsonpath='{.spec.template.spec.containers[*].name}' 2>/dev/null | grep -qw log-shipper; then ok "logging on"
elif [[ " $expect " == *" logging "* ]]; then warn "logging off: logs stay on pods/nodes; srctl queries slow needs them" "srctl logging; LOG_SHIPPING=true; srctl deploy   (or remove logging from DOCTOR_EXPECT)"
else ok "logging off (not in DOCTOR_EXPECT)"; fi
for b in fe cn; do
  kc get pdb "${SR_NAME}-$b" >/dev/null 2>&1 && ok "PodDisruptionBudget ${SR_NAME}-$b present" \
    || warn "PodDisruptionBudget ${SR_NAME}-$b missing: a drain may evict several $b pods at once" "srctl deploy"
done
kc get sts "${SR_NAME}-cn" -o jsonpath='{.spec.template.spec.containers[0].lifecycle.preStop.exec.command}' 2>/dev/null \
  | grep -q -e 'DROP COMPUTE NODE' -e 'hooks/prestop.sh' && ok "CN preStop drops itself from FE before exiting" \
  || bad "CN preStop does not drop itself from FE: node drains/upgrades will fail queries" "srctl deploy"
if (( FE_REPLICAS > 1 )); then
  fe_zones="$(for p in $(kc get pods -l app.kubernetes.io/component=fe -o jsonpath='{.items[*].spec.nodeName}'); do
                kubectl get node "$p" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}'; done | sort)"
  nz="$(sort -u <<<"$fe_zones" | grep -c .)"
  (( nz >= FE_REPLICAS )) && ok "FE spread over $nz AZs ($(echo $fe_zones | tr ' ' ','))" \
    || warn "FE pods in only $nz AZ(s): $(echo $fe_zones | tr ' ' ',')" "one FE node group per AZ (see README)"
  multi="$(aws eks list-nodegroups --cluster-name "$CLUSTER_NAME" --query 'nodegroups[]' --output text | tr '\t' '\n' \
           | while read -r ng; do aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$ng" \
               --query 'nodegroup.[nodegroupName,labels."starrocks/role",length(subnets)]' --output text; done \
           | awk '$2=="fe" && $3>1 {print $1}')"
  [[ -z "$multi" ]] && ok "every FE node group is pinned to one AZ" \
    || warn "FE node group(s) span several AZs: $multi (a replacement node may land away from the FE volume)" "use per-AZ FE node groups (srctl create)"
fi
if [[ "${FE_META_GUARD:-true}" == true ]]; then
  aws s3api head-object --bucket "$S3_BUCKET" --key _starrocks_cluster_initialized >/dev/null 2>&1 \
    && ok "FE startup guard armed (init marker present)" || warn "init marker missing in s3://$S3_BUCKET: the startup guard can't protect an empty FE" "srctl deploy"
fi
if (( FE_REPLICAS == 1 )); then
  last_s3="$(aws s3api list-objects-v2 --bucket "$S3_BUCKET" --prefix _fe_meta_backup/ --query 'max_by(Contents,&LastModified).LastModified' --output text 2>/dev/null)"
  last_snap="$(aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:project,Values=$CLUSTER_NAME" Name=tag-key,Values=starrocks-fe-meta \
               --query 'max_by(Snapshots,&StartTime).StartTime' --output text 2>/dev/null)"
  newest=0
  for t in "$last_s3" "$last_snap"; do
    [[ -n "$t" && "$t" != None ]] && { s=$(date -d "$t" +%s); (( s > newest )) && newest=$s; }
  done
  limit=$(( ${FE_BACKUP_MAX_AGE_HOURS:-2} * 3600 ))
  if (( newest == 0 )); then
    bad "single FE and no metadata backup found" "srctl backup   (and schedule it: srctl backup-schedule)"
  elif (( $(now) - newest > limit )); then
    bad "single FE and newest metadata backup is $(( ($(now) - newest) / 3600 ))h old" "srctl backup"
  else
    ok "newest FE metadata backup $(( ($(now) - newest) / 60 )) min ago"
  fi
fi

echo
case $worst in 0) echo "doctor: all checks passed";; 1) echo "doctor: warnings";; 2) echo "doctor: PROBLEMS FOUND";; esac
exit $worst
