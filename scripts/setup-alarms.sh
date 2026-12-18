#!/usr/bin/env bash
# 集群内监控 sr-monitor + CloudWatch 告警（发到 SNS 主题 <集群>-alerts）。可重复运行。
# 指标说明见 ops/sr-monitor.sh。与集群外 Prometheus（srctl monitoring）互补：这里的告警不依赖 Prometheus，
# 覆盖「没有 Leader / FE、CN 掉线 / Pod 重启 / Pod 长时间未就绪 / 磁盘满 / autoheal 或监控本身挂了」。
# 用法：setup-alarms.sh [on|off]      off：删除 sr-monitor 和全部告警（IAM 角色在 destroy 时删除）
source "$(dirname "$0")/lib.sh"
mode="${1:-on}"; SA=sr-monitor; CWNS="StarRocks/${CLUSTER_NAME}"; P="${CLUSTER_NAME}-"
if [[ "$mode" == off ]]; then
  # 删掉本脚本建的全部东西；备份告警（fe-meta-backup-missing）属于 backup-cron，SNS 主题（上面有订阅）由 destroy 删除
  kc delete deployment sr-monitor --ignore-not-found >/dev/null
  kc delete configmap sr-monitor-script --ignore-not-found >/dev/null
  kc delete role,rolebinding sr-monitor --ignore-not-found >/dev/null
  kubectl delete clusterrole,clusterrolebinding sr-monitor --ignore-not-found >/dev/null
  names="$(cluster_alarms | { grep -vx "${P}fe-meta-backup-missing" || true; } | tr '\n' ' ')"
  [[ -n "${names// }" ]] && aws cloudwatch delete-alarms --alarm-names $names
  remove_irsa "$NAMESPACE" "$SA"
  log "sr-monitor, its IAM role and $(wc -w <<<"$names") alarms removed (SNS topic kept: it has your subscriptions)"; exit 0
fi
[[ "$mode" == on ]] || die "usage: srctl alarms [on|off]"
# 告警发到哪：ALERT_SNS_TOPIC 为空 → <集群>-alerts；填名字 → 用这个主题（没有就建）；none → 只建告警不发通知
if [[ "${ALERT_SNS_TOPIC:-}" == none ]]; then
  TOPIC_ARN=""; log "ALERT_SNS_TOPIC=none: alarms are created without notifications"
else
  topic="${ALERT_SNS_TOPIC:-${CLUSTER_NAME}-alerts}"
  TOPIC_ARN="$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':${topic}')].TopicArn | [0]" --output text)"
  [[ "$TOPIC_ARN" == None || -z "$TOPIC_ARN" ]] && TOPIC_ARN="$(aws sns create-topic --name "$topic" --tags Key=project,Value="$CLUSTER_NAME" --query TopicArn --output text)"
fi
ACTIONS=(); [[ -n "$TOPIC_ARN" ]] && ACTIONS=(--alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN")

cfg="$WORK_DIR/monitor-irsa.yaml"
cat > "$cfg" <<YAML
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata: { name: ${CLUSTER_NAME}, region: ${AWS_REGION} }
iam:
  withOIDC: true
  serviceAccounts:
    - metadata: { name: ${SA}, namespace: ${NAMESPACE} }
      roleName: ${CLUSTER_NAME}-monitor
      attachPolicy:
        Version: "2012-10-17"
        Statement:
          - { Effect: Allow, Action: ["cloudwatch:PutMetricData"], Resource: "*", Condition: { StringEquals: { "cloudwatch:namespace": "${CWNS}" } } }
YAML
if [[ -z "$(kc get sa "$SA" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)" ]]; then
  eksctl create iamserviceaccount -f "$cfg" --approve >/dev/null
else
  eksctl update iamserviceaccount -f "$cfg" --approve >/dev/null
fi
kc create configmap sr-monitor-script --from-file=sr-monitor.sh="$ROOT_DIR/ops/sr-monitor.sh" --dry-run=client -o yaml | kc apply -f - >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: sr-monitor }
rules:
  - { apiGroups: [""], resources: [nodes], verbs: [get, list] }
  - { apiGroups: [""], resources: [nodes/proxy], verbs: [get] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: sr-monitor }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: sr-monitor }
subjects: [{ kind: ServiceAccount, name: ${SA}, namespace: ${NAMESPACE} }]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: sr-monitor, namespace: ${NAMESPACE} }
rules:
  - { apiGroups: [""], resources: [pods], verbs: [get, list] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: sr-monitor, namespace: ${NAMESPACE} }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: sr-monitor }
subjects: [{ kind: ServiceAccount, name: ${SA}, namespace: ${NAMESPACE} }]
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: sr-monitor, namespace: ${NAMESPACE}, labels: { app: sr-monitor } }
spec:
  replicas: 1
  strategy: { type: Recreate }
  selector: { matchLabels: { app: sr-monitor } }
  template:
    metadata:
      labels: { app: sr-monitor }
      annotations: { script-hash: "$(sha256sum "$ROOT_DIR/ops/sr-monitor.sh" | cut -c1-16)" }
    spec:
      serviceAccountName: ${SA}
      tolerations:
        - { key: starrocks/role, operator: Equal, value: cn, effect: NoSchedule }
        - { key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
        - { key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
      # 尽量不和 autoheal 在同一台节点上，一台节点坏了不会让两个心跳一起消失
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm: { topologyKey: kubernetes.io/hostname, labelSelector: { matchLabels: { app: sr-autoheal } } }
      containers:
        - name: monitor
          image: $(image_ref tools)
          command: [sh, /scripts/sr-monitor.sh]
          env:
            - { name: CLUSTER_NAME, value: "${CLUSTER_NAME}" }
            - { name: NAMESPACE, value: "${NAMESPACE}" }
            - { name: AWS_REGION, value: "${AWS_REGION}" }
          resources: { requests: { cpu: 20m, memory: 64Mi }, limits: { memory: 256Mi } }
          volumeMounts: [{ name: script, mountPath: /scripts }]
      volumes: [{ name: script, configMap: { name: sr-monitor-script } }]
YAML
kc rollout status deployment/sr-monitor --timeout=180s >/dev/null

# ---- 告警 ----
# alarm <名字> <指标> <统计> <比较> <阈值> <周期秒> <连续周期数> <缺数据处理> [维度] [说明]
alarm() {
  local dims=(); [[ -n "${9:-}" ]] && dims=(--dimensions "$9")
  aws cloudwatch put-metric-alarm --alarm-name "${P}$1" --namespace "$CWNS" --metric-name "$2" --statistic "$3" \
    --comparison-operator "$4" --threshold "$5" --period "$6" --evaluation-periods "$7" --datapoints-to-alarm "$7" \
    --treat-missing-data "$8" "${dims[@]}" --alarm-description "${10:-}" \
    "${ACTIONS[@]}" --tags Key=project,Value="$CLUSTER_NAME"
}
alarm monitor-down        Heartbeat         Sum     LessThanThreshold     1  60 5 breaching    "" "sr-monitor 5 分钟没有心跳：本组其他告警都失效了"
# autoheal 没开时不建这个告警（缺数据算告警，会一直响）；srctl autoheal on 之后再跑一次 srctl alarms
if kc get deploy sr-autoheal >/dev/null 2>&1; then
  alarm autoheal-down     AutohealHeartbeat Sum     LessThanThreshold     1  60 5 breaching    "" "autoheal 5 分钟没有心跳：坏节点不会被自动替换"
else
  aws cloudwatch delete-alarms --alarm-names "${P}autoheal-down"; log "autoheal not deployed: no autoheal-down alarm"
fi
alarm no-fe-leader        HasLeader         Maximum LessThanThreshold     1  60 2 breaching    "" "2 分钟没有 FE Leader：集群不可写"
alarm fe-not-alive        FEAlive           Minimum LessThanThreshold "${FE_REPLICAS}" 60 3 notBreaching "" "存活 FE 少于 ${FE_REPLICAS} 台超过 3 分钟（再少一台就失去多数派）"
alarm cn-all-down         CNAlive           Maximum LessThanThreshold     1  60 2 notBreaching "" "没有存活的 CN：查询和导入全部失败"
alarm pod-restarts        PodRestarts       Sum     GreaterThanOrEqualToThreshold 1 300 1 notBreaching "" "5 分钟内有容器重启（OOM、崩溃、探针失败）"
alarm pods-not-ready      PodsNotReady      Minimum GreaterThanOrEqualToThreshold 1 60 10 notBreaching "" "有 Pod 连续 10 分钟未就绪"
alarm fe-heap-high        FEHeapUsedPct     Minimum GreaterThanThreshold 90 60 10 notBreaching "" "Leader 堆使用率连续 10 分钟超过 90%"
alarm fe-node-disk-high   NodeDiskUsedPct   Maximum GreaterThanThreshold 85 300 2 notBreaching "Name=Role,Value=fe" "FE 节点根盘超过 85%"
alarm cn-node-disk-high   NodeDiskUsedPct   Maximum GreaterThanThreshold 90 300 2 notBreaching "Name=Role,Value=cn" "CN 节点根盘超过 90%（缓存上限是 ${CN_CACHE_PCT:-80}%，再高说明有缓存以外的东西在占盘）"
alarm fe-meta-vol-high    FEMetaVolUsedPct  Maximum GreaterThanThreshold 70 300 2 notBreaching "" "FE 元数据卷超过 70%：扩卷（gp3 可在线扩容）"
alarm fe-log-vol-high     FELogVolUsedPct   Maximum GreaterThanThreshold 85 300 2 notBreaching "" "FE 日志卷超过 85%"
alarm compaction-score-high MaxCompactionScore Minimum GreaterThanThreshold 100 60 5 notBreaching "" "compaction 分数连续 5 分钟超过 100：导入正在被限速（常见原因：CN 不可达导致 compaction 卡住，或写入太频繁）。SHOW PROC '/compactions' 查看"
alarm query-error-rate-high QueryErrPct   Minimum GreaterThanThreshold 5 60 5 notBreaching "" "查询失败率连续 5 分钟超过 5%（看 fe.warn.log / 审计日志里 State=ERR 的语句）"
alarm load-txn-failed     LoadTxnFailed     Sum     GreaterThanOrEqualToThreshold 5 300 1 notBreaching "" "5 分钟内导入事务失败 ≥ 5 次（看 fe.log 的 abort 原因；Leader 切换时少量失败属正常）"
alarm slow-queries        SlowQueries       Sum     GreaterThanOrEqualToThreshold 50 300 2 notBreaching "" "连续 10 分钟每 5 分钟慢查询 ≥ 50 条：srctl queries slow 找出语句"
alarm checkpoint-stuck    MetaLogCount      Minimum GreaterThanThreshold 150000 60 30 notBreaching "" "Leader 30 分钟没有 checkpoint（元数据日志超过 15 万条）：FE 重启会很慢，备份也会变大。看 Leader 的 fe.log 里 checkpoint 报错"
alarm follower-lag        FollowerJournalLag Minimum GreaterThanThreshold 10000 60 5 notBreaching "" "有 Follower 回放落后 Leader 超过 1 万条 5 分钟：读到的元数据可能过旧，srctl doctor 查看是哪一台"
alarm routine-load-paused RoutineLoadPaused Maximum GreaterThanOrEqualToThreshold 1 60 5 notBreaching "" "有 Routine Load 作业暂停超过 5 分钟：SHOW ROUTINE LOAD 看 ReasonOfStateChanged，修复后 RESUME ROUTINE LOAD"
# CN 少于登记数：用指标运算（CNTotal - CNAlive）
aws cloudwatch put-metric-alarm --alarm-name "${P}cn-not-alive" --evaluation-periods 5 --datapoints-to-alarm 5 \
  --comparison-operator GreaterThanOrEqualToThreshold --threshold 1 --treat-missing-data notBreaching \
  --alarm-description "有 CN 掉线超过 5 分钟（登记数 > 存活数）" "${ACTIONS[@]}" \
  --tags Key=project,Value="$CLUSTER_NAME" --metrics "$(cat <<JSON
[{"Id":"t","MetricStat":{"Metric":{"Namespace":"$CWNS","MetricName":"CNTotal"},"Period":60,"Stat":"Maximum"},"ReturnData":false},
 {"Id":"a","MetricStat":{"Metric":{"Namespace":"$CWNS","MetricName":"CNAlive"},"Period":60,"Stat":"Maximum"},"ReturnData":false},
 {"Id":"d","Expression":"t - a","Label":"CN not alive","ReturnData":true}]
JSON
)"
log "sr-monitor running; $(cluster_alarms | grep -c .) alarms -> ${TOPIC_ARN:-(no notifications)}"
