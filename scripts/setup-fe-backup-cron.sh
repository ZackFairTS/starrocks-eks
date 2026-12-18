#!/usr/bin/env bash
# FE 元数据定时备份（集群内 CronJob，逻辑见 ops/fe-meta-backup.sh），适用于 1 台或 3 台 FE。可重复运行。
#   FE_BACKUP_CRON             计划（UTC），默认每 4 小时
#   FE_BACKUP_RETENTION_DAYS   S3 上保留天数（桶生命周期规则），默认 14
#   BACKUP_S3_URI              默认 s3://<数据桶>/_fe_meta_backup；生产建议再配跨区域复制
# 同时建 CloudWatch 告警 <集群>-fe-meta-backup-missing：超过 2 个周期没有成功备份就告警。
# 注意 lake_autovacuum_grace_period_minutes 要大于「备份间隔 + 发现故障到恢复的时间」，否则恢复旧备份后可能读不到被 vacuum 的文件。
# 用法：setup-fe-backup-cron.sh [on|off|run]    run：立即跑一次并等待结果；off：删 CronJob、权限、IAM 角色、告警（已有备份保留）
source "$(dirname "$0")/lib.sh"
mode="${1:-on}"; SA=sr-backup; JOB=sr-fe-meta-backup
CRON="${FE_BACKUP_CRON:-0 */4 * * *}"; URI="${BACKUP_S3_URI:-s3://${S3_BUCKET}/_fe_meta_backup}"
if [[ "$mode" == off ]]; then
  # S3 上已有的备份和生命周期规则保留（是数据）；其余本脚本建的东西都删掉
  kc delete cronjob "$JOB" --ignore-not-found >/dev/null
  kc delete job -l app="$JOB" --ignore-not-found >/dev/null
  for j in $(kc get job -o name 2>/dev/null | grep "/$JOB-manual-" || true); do kc delete "$j" >/dev/null; done
  kc delete configmap sr-fe-meta-backup-script --ignore-not-found >/dev/null
  kc delete role,rolebinding "$SA" --ignore-not-found >/dev/null
  aws cloudwatch delete-alarms --alarm-names "${CLUSTER_NAME}-fe-meta-backup-missing"
  remove_irsa "$NAMESPACE" "$SA"
  log "backup CronJob, its IAM role and alarm removed; existing backups kept in $URI"; exit 0
fi
if [[ "$mode" == run ]]; then
  j="$JOB-manual-$(date +%s)"; kc create job "$j" --from=cronjob/"$JOB" >/dev/null
  kc wait --for=condition=complete job/"$j" --timeout=1800s >/dev/null 2>&1 || { kc logs job/"$j" --tail=20; die "backup job $j failed"; }
  kc logs job/"$j" --tail=3; exit 0
fi
bucket="$(cut -d/ -f3 <<<"$URI")"; prefix="$(cut -d/ -f4- <<<"$URI")"
apply_bucket_protection
cfg="$WORK_DIR/backup-irsa.yaml"
cat > "$cfg" <<YAML
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata: { name: ${CLUSTER_NAME}, region: ${AWS_REGION} }
iam:
  withOIDC: true
  serviceAccounts:
    - metadata: { name: ${SA}, namespace: ${NAMESPACE} }
      roleName: ${CLUSTER_NAME}-fe-backup
      attachPolicy:
        Version: "2012-10-17"
        Statement:
          - { Effect: Allow, Action: ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"], Resource: "arn:aws:s3:::${bucket}/${prefix}/*" }
          - { Effect: Allow, Action: ["s3:ListBucket"], Resource: "arn:aws:s3:::${bucket}" }
          - { Effect: Allow, Action: ["cloudwatch:PutMetricData"], Resource: "*", Condition: { StringEquals: { "cloudwatch:namespace": "StarRocks/${CLUSTER_NAME}" } } }
YAML
if [[ -z "$(kc get sa "$SA" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)" ]]; then
  eksctl create iamserviceaccount -f "$cfg" --approve >/dev/null
else
  eksctl update iamserviceaccount -f "$cfg" --approve >/dev/null
fi
"$(dirname "$0")/sr-user.sh" ensure-ops >/dev/null     # 备份用运维用户 sr_ops，不用 root
kc create configmap sr-fe-meta-backup-script --from-file=fe-meta-backup.sh="$ROOT_DIR/ops/fe-meta-backup.sh" --dry-run=client -o yaml | kc apply -f - >/dev/null
kc apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: ${SA} }
rules:
  - { apiGroups: [""], resources: [pods], verbs: [get, list] }
  - { apiGroups: [""], resources: [pods/exec], verbs: [create] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: ${SA} }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${SA} }
subjects: [{ kind: ServiceAccount, name: ${SA}, namespace: ${NAMESPACE} }]
---
apiVersion: batch/v1
kind: CronJob
metadata: { name: ${JOB} }
spec:
  schedule: "${CRON}"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 2
      activeDeadlineSeconds: 3600
      template:
        metadata:
          labels: { app: ${JOB} }
          annotations: { script-hash: "$(sha256sum "$ROOT_DIR/ops/fe-meta-backup.sh" | cut -c1-16)" }
        spec:
          serviceAccountName: ${SA}
          restartPolicy: Never
          tolerations: [{ key: starrocks/role, operator: Equal, value: cn, effect: NoSchedule }]
          containers:
            - name: backup
              image: $(image_ref tools)
              command: [sh, /scripts/fe-meta-backup.sh]
              env:
                - { name: NAMESPACE, value: "${NAMESPACE}" }
                - { name: CLUSTER_NAME, value: "${CLUSTER_NAME}" }
                - { name: AWS_REGION, value: "${AWS_REGION}" }
                - { name: BACKUP_S3_URI, value: "${URI}" }
                - { name: SR_USER, value: sr_ops }
                - { name: MYSQL_PWD, valueFrom: { secretKeyRef: { name: sr-user-sr-ops, key: password } } }
              resources: { requests: { cpu: 100m, memory: 128Mi }, limits: { memory: 512Mi } }
              volumeMounts: [{ name: script, mountPath: /scripts }]
          volumes: [{ name: script, configMap: { name: sr-fe-meta-backup-script } }]
YAML
# 告警：超过 2 个周期没有成功备份（周期按 cron 的小时间隔估算，至少 1 小时）
h=$(awk '{print $2}' <<<"$CRON" | sed -n 's|^\*/\([0-9]*\)$|\1|p'); h=${h:-24}
TOPIC_ARN=""; [[ "${ALERT_SNS_TOPIC:-}" == none ]] || TOPIC_ARN="$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':${ALERT_SNS_TOPIC:-${CLUSTER_NAME}-alerts}')].TopicArn | [0]" --output text)"
[[ "$TOPIC_ARN" == None ]] && TOPIC_ARN=""
ACTIONS=(); [[ -n "$TOPIC_ARN" ]] && ACTIONS=(--alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN")
aws cloudwatch put-metric-alarm --alarm-name "${CLUSTER_NAME}-fe-meta-backup-missing" --namespace "StarRocks/${CLUSTER_NAME}" \
  --metric-name FEMetaBackupOK --statistic Sum --period 3600 --evaluation-periods $(( h * 2 + 1 )) --datapoints-to-alarm $(( h * 2 + 1 )) \
  --comparison-operator LessThanThreshold --threshold 1 --treat-missing-data breaching \
  --alarm-description "超过 $(( h * 2 + 1 )) 小时没有成功的 FE 元数据备份（CronJob ${JOB}）" \
  "${ACTIONS[@]}" --tags Key=project,Value="$CLUSTER_NAME"
log "CronJob $JOB ($CRON UTC) -> $URI, kept ${FE_BACKUP_RETENTION_DAYS:-14} days; alarm ${CLUSTER_NAME}-fe-meta-backup-missing"
