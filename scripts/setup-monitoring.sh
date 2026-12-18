#!/usr/bin/env bash
# 让集群外已有的 Prometheus 能抓取 StarRocks 指标，并准备告警用的 SNS 主题。可重复运行。
#   1. K8s：只读 ServiceAccount prometheus-reader（只能 list/watch 本命名空间的 Pod），以及它的长期 token
#   2. 安全组：允许 PROM_SOURCE（CIDR 或安全组 ID）访问节点上的 8030（FE）和 8040（CN）
#   3. SNS：主题 ${CLUSTER_NAME}-alerts（ALERT_SNS_TOPIC=none 时跳过）
#   4. 生成到 .work/<集群>/monitoring/：
#        token、ca.crt                  —— 复制到 Prometheus 机器上，抓取时用
#        prometheus-scrape.yml          —— 粘进 prometheus.yml 的 scrape_configs
#        starrocks-alerts.yml           —— 放进 Prometheus 的 rule_files
#        alertmanager-sns.yml           —— Alertmanager 路由和 SNS 接收方示例
#        alertmanager-sns-policy.json   —— Alertmanager 所用身份需要的最小 IAM 权限
# 用法：PROM_SOURCE=10.0.0.10/32 scripts/setup-monitoring.sh
#        off：删掉上面 1、2 和本地生成的文件（token 立即失效）；SNS 主题保留（srctl alarms 也用它，destroy 时删除）
source "$(dirname "$0")/lib.sh"

mode="${1:-on}"
if [[ "$mode" == off ]]; then
  kc delete secret prometheus-reader-token --ignore-not-found >/dev/null
  kc delete rolebinding,role,serviceaccount prometheus-reader --ignore-not-found >/dev/null
  CSG="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)"
  ids="$(aws ec2 describe-security-group-rules --filters Name=group-id,Values="$CSG" \
          --query "SecurityGroupRules[?!IsEgress && Description=='prometheus' && (FromPort==\`8030\` || FromPort==\`8040\`)].SecurityGroupRuleId" --output text)"
  [[ -n "$ids" ]] && aws ec2 revoke-security-group-ingress --group-id "$CSG" --security-group-rule-ids $ids >/dev/null && log "revoked $(wc -w <<<"$ids") Prometheus rule(s) on $CSG"
  [[ -d "$WORK_DIR/monitoring" ]] && rm -rf "${WORK_DIR:?}/monitoring" && log "deleted $WORK_DIR/monitoring (token copies on the Prometheus server no longer work)"
  log "Prometheus access removed; remove the scrape job and alert rules from your Prometheus yourself"; exit 0
fi
[[ "$mode" == on ]] || die "usage: srctl monitoring [on|off]   (on needs PROM_SOURCE=<CIDR|sg-id>)"

PROM_SOURCE="${PROM_SOURCE:-}"
[[ -n "$PROM_SOURCE" ]] || die "set PROM_SOURCE to the Prometheus server's CIDR (e.g. 10.0.0.10/32) or security group id (sg-...)"
OUT="$WORK_DIR/monitoring"; mkdir -p "$OUT"; chmod 700 "$OUT"
TPL="$ROOT_DIR/monitoring"

log "K8s: read-only ServiceAccount prometheus-reader in namespace $NAMESPACE"
kc apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: { name: prometheus-reader }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: prometheus-reader }
rules:
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: prometheus-reader }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: prometheus-reader }
subjects: [{ kind: ServiceAccount, name: prometheus-reader, namespace: $NAMESPACE }]
---
apiVersion: v1
kind: Secret
metadata:
  name: prometheus-reader-token
  annotations: { kubernetes.io/service-account.name: prometheus-reader }
type: kubernetes.io/service-account-token
YAML
for _ in $(seq 1 20); do
  tok="$(kc get secret prometheus-reader-token -o jsonpath='{.data.token}' 2>/dev/null || true)"
  [[ -n "$tok" ]] && break; sleep 1
done
[[ -n "$tok" ]] || die "token for prometheus-reader not issued"
umask 077
printf '%s' "$tok" | base64 -d > "$OUT/token"
kc get secret prometheus-reader-token -o jsonpath='{.data.ca\.crt}' | base64 -d > "$OUT/ca.crt"
API_SERVER="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.endpoint --output text)"

log "security group: allow $PROM_SOURCE to tcp 8030 (FE) and 8040 (CN)"
CSG="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)"
if [[ "$PROM_SOURCE" == sg-* ]]; then src="UserIdGroupPairs=[{GroupId=$PROM_SOURCE,Description=prometheus}]"
else src="IpRanges=[{CidrIp=$PROM_SOURCE,Description=prometheus}]"; fi
for port in 8030 8040; do
  aws ec2 authorize-security-group-ingress --group-id "$CSG" \
    --ip-permissions "IpProtocol=tcp,FromPort=$port,ToPort=$port,$src" >/dev/null 2>&1 \
    && log "  added tcp $port on $CSG" || log "  tcp $port on $CSG already allowed"
done

TOPIC_ARN=""
if [[ "${ALERT_SNS_TOPIC:-}" != none ]]; then
  topic="${ALERT_SNS_TOPIC:-${CLUSTER_NAME}-alerts}"
  TOPIC_ARN="$(aws sns create-topic --name "$topic" --tags "Key=project,Value=$CLUSTER_NAME" --query TopicArn --output text)"
  log "SNS topic $topic (no subscription is created; subscribe e-mail / chat bots yourself)"
fi

render() {
  sed -e "s|__CLUSTER__|$CLUSTER_NAME|g" -e "s|__NAMESPACE__|$NAMESPACE|g" \
      -e "s|__API_SERVER__|$API_SERVER|g" -e "s|__CRED_DIR__|${PROM_CRED_DIR:-/etc/prometheus/$CLUSTER_NAME}|g" \
      -e "s|__SNS_TOPIC_ARN__|${TOPIC_ARN:-<sns-topic-arn>}|g" -e "s|__REGION__|$AWS_REGION|g" "$1"
}
render "$TPL/prometheus-scrape.yml.tpl"  > "$OUT/prometheus-scrape.yml"
render "$TPL/starrocks-alerts.yml.tpl"   > "$OUT/starrocks-alerts.yml"
render "$TPL/alertmanager-sns.yml.tpl"   > "$OUT/alertmanager-sns.yml"
cat > "$OUT/alertmanager-sns-policy.json" <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"sns:Publish","Resource":"${TOPIC_ARN:-<sns-topic-arn>}"}]}
JSON
cp "$TPL/grafana-starrocks-overview.json" "$OUT/"
log "files in $OUT:"; ls -1 "$OUT" >&2
log "copy token + ca.crt to ${PROM_CRED_DIR:-/etc/prometheus/$CLUSTER_NAME}/ on the Prometheus server (keep them private)"
