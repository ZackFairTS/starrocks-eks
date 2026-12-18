#!/usr/bin/env bash
# 删除整个环境：StarRocks（Helm release）→ FE 元数据卷 → EKS 集群（含节点组、IRSA 角色）。
# S3 桶默认保留（里面是表数据）；加 --delete-bucket 才清空并删除桶，同时删除日志组（/starrocks/<集群>/）。
# 也会删：DLM 策略、SNS 主题、LBC IAM 策略、ACM 证书（project 标签）、CloudWatch 告警（命名空间 StarRocks/<集群>）。
# 共用的不删：ECR 镜像仓库、VPC 和 VPC 端点。
source "$(dirname "$0")/lib.sh"

delete_bucket=false
[[ "${1:-}" == "--delete-bucket" ]] && delete_bucket=true

read -r -p "Delete EKS cluster $CLUSTER_NAME in $AWS_REGION$($delete_bucket && echo " AND bucket $S3_BUCKET")? type the cluster name: " ans
[[ "$ans" == "$CLUSTER_NAME" ]] || die "aborted"

if aws eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" >/dev/null
  # StorageClass 是 Retain，先记下 PV 对应的 EBS 卷，删集群后再删卷
  vols="$(kubectl get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="'"$NAMESPACE"'")]}{.spec.csi.volumeHandle}{"\n"}{end}' 2>/dev/null || true)"
  # 内网 NLB 由 Load Balancer Controller 创建，必须在集群还在时删 Service，Controller 才会删掉 NLB 和它的安全组
  if kc get svc "${CLUSTER_NAME}-fe" >/dev/null 2>&1 || kc get svc "${CLUSTER_NAME}-proxy" >/dev/null 2>&1; then
    "$(dirname "$0")/setup-access.sh" off
    for i in $(seq 1 60); do
      left="$(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text 2>/dev/null | tr '\t' '\n' \
              | while read -r a; do [[ -n "$a" ]] && aws elbv2 describe-tags --resource-arns "$a" \
                  --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster'].Value | [0]" --output text; done | grep -cx "$CLUSTER_NAME")"
      (( left == 0 )) && break
      sleep 5
    done
    log "NLBs of $CLUSTER_NAME deleted"
  fi
  helm uninstall "$HELM_RELEASE" -n "$NAMESPACE" --wait 2>/dev/null || true
  kc delete pvc --all --wait=false 2>/dev/null || true
  eksctl delete cluster --name "$CLUSTER_NAME" --wait
  for v in $vols; do
    log "deleting EBS volume $v"
    aws ec2 wait volume-available --volume-ids "$v" 2>/dev/null || true
    aws ec2 delete-volume --volume-id "$v" || true
  done
fi

# setup-fe-backup-schedule.sh 建的 DLM 策略（按 project 标签识别）；它生成的快照保留，需要时手动删除
for pid in $(aws dlm get-lifecycle-policies --tags-to-add "project=${CLUSTER_NAME}" --query 'Policies[].PolicyId' --output text 2>/dev/null); do
  [[ "$(aws dlm get-lifecycle-policy --policy-id "$pid" --query "Policy.Tags.project" --output text)" == "$CLUSTER_NAME" ]] || continue
  log "deleting DLM policy $pid"
  aws dlm delete-lifecycle-policy --policy-id "$pid" || true
done
# setup-monitoring.sh 建的告警 SNS 主题（按 project 标签识别）；集群安全组上的抓取规则随集群一起删除
for arn in $(aws sns list-topics --query 'Topics[].TopicArn' --output text); do
  [[ "$(aws sns list-tags-for-resource --resource-arn "$arn" --query "Tags[?Key=='project'].Value | [0]" --output text 2>/dev/null)" == "$CLUSTER_NAME" ]] || continue
  log "deleting SNS topic ${arn##*:}"; aws sns delete-topic --topic-arn "$arn" || true
done
# setup-access.sh 建的 Load Balancer Controller IAM 策略（角色随集群的 eksctl 栈一起删除）
pol="arn:aws:iam::${ACCOUNT_ID}:policy/${CLUSTER_NAME}-lbc"
aws iam get-policy --policy-arn "$pol" >/dev/null 2>&1 && { aws iam delete-policy --policy-arn "$pol" && log "deleted IAM policy ${CLUSTER_NAME}-lbc"; }
# srctl alarms / backup-cron 建的告警：按指标命名空间 StarRocks/<集群> 识别（不按名字前缀，免得误删名字相近的集群的告警）
al="$(aws cloudwatch describe-alarms --query "MetricAlarms[?Namespace=='StarRocks/${CLUSTER_NAME}'].AlarmName" --output text | tr '\t' ' ')"
[[ -n "${al// }" ]] && { aws cloudwatch delete-alarms --alarm-names $al && log "deleted $(wc -w <<<"$al") CloudWatch alarms"; }
# srctl tls 导入 ACM 的证书（按 project 标签识别；NLB 删掉后才删得掉）
for arn in $(aws acm list-certificates --query 'CertificateSummaryList[].CertificateArn' --output text); do
  [[ "$(aws acm list-tags-for-certificate --certificate-arn "$arn" --query "Tags[?Key=='project'].Value | [0]" --output text 2>/dev/null)" == "$CLUSTER_NAME" ]] || continue
  aws acm delete-certificate --certificate-arn "$arn" && log "deleted ACM certificate ${arn##*/}"
done
log "FE meta snapshots kept: aws ec2 describe-snapshots --owner-ids self --filters Name=tag:project,Values=${CLUSTER_NAME}"

if $delete_bucket && aws s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null; then
  log "emptying and deleting bucket $S3_BUCKET"
  # 开了版本控制（S3_NONCURRENT_DAYS）时要删掉所有版本和删除标记，桶才能删除
  python3 - "$S3_BUCKET" "$AWS_REGION" <<'PY'
import sys, boto3
boto3.resource('s3', region_name=sys.argv[2]).Bucket(sys.argv[1]).object_versions.delete()
PY
  aws s3api delete-bucket --bucket "$S3_BUCKET"
fi
# 日志组 /starrocks/<集群>/*（审计日志可能要留存）：只在 --delete-bucket（整套删除）时删
lgs="$(aws logs describe-log-groups --log-group-name-prefix "/starrocks/${CLUSTER_NAME}/" --query 'logGroups[].logGroupName' --output text)"
if [[ -n "$lgs" ]]; then
  if $delete_bucket; then for g in $lgs; do aws logs delete-log-group --log-group-name "$g" && log "deleted log group $g"; done
  else log "log groups kept: $(echo $lgs)"; fi
fi
$delete_bucket || log "bucket $S3_BUCKET kept (with marker _starrocks_cluster_initialized): a new cluster on it will refuse to start until the bucket is emptied"
log "destroyed $CLUSTER_NAME"
