#!/usr/bin/env bash
# 日志外送：FE / CN Pod 里各加一个 Fluent Bit sidecar（镜像来自私有 ECR），把日志文件送到 CloudWatch Logs。
#   /starrocks/<集群>/fe      fe.log、fe.warn.log            保留 LOG_RETENTION_DAYS 天
#   /starrocks/<集群>/audit   fe.audit.log（审计日志）        保留 AUDIT_LOG_RETENTION_DAYS 天
#   /starrocks/<集群>/cn      cn.INFO、cn.WARNING             保留 LOG_RETENTION_DAYS 天
# 日志流名 = Pod 名/文件名。本脚本建日志组、给 FE/CN 的 IRSA 角色加写日志权限、生成 sidecar 配置；
# sidecar 本身由 srctl deploy 加进 FE/CN（LOG_SHIPPING=true），所以执行完要再 deploy 一次（FE/CN 会滚动重启）。
source "$(dirname "$0")/lib.sh"
LG="/starrocks/${CLUSTER_NAME}"
RET="${LOG_RETENTION_DAYS:-30}"; ARET="${AUDIT_LOG_RETENTION_DAYS:-180}"

for g in fe cn audit; do
  aws logs create-log-group --log-group-name "$LG/$g" --tags project="$CLUSTER_NAME" 2>/dev/null || true
  r=$RET; [[ $g == audit ]] && r=$ARET
  aws logs put-retention-policy --log-group-name "$LG/$g" --retention-in-days "$r"
done
log "log groups $LG/{fe,cn,audit} (retention ${RET}d, audit ${ARET}d)"

role="$(kc get sa "$SA_NAME" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}')"; role="${role##*/}"
[[ -n "$role" ]] || die "ServiceAccount $SA_NAME has no IRSA role"
aws iam put-role-policy --role-name "$role" --policy-name cloudwatch-logs --policy-document "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogStreams"],
 "Resource":["arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LG}/*","arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LG}/*:*"]}]}
JSON
)"
log "IAM: $role may write to $LG/*"

input() { # <tag> <path> <parser> <group>
  cat <<IN

[INPUT]
    Name              tail
    Tag               $1
    Path              $2
    DB                $(dirname "$2")/.flb-$1.db
    DB.locking        true
    multiline.parser  $3
    Read_from_Head    false
    Refresh_Interval  10
    Rotate_Wait       30
    Mem_Buf_Limit     20MB
    Skip_Long_Lines   On

[OUTPUT]
    Name              cloudwatch_logs
    Match             $1
    region            ${AWS_REGION}
    log_group_name    ${LG}/$4
    log_stream_name   \${HOSTNAME}/$1
    auto_create_group Off
    retry_limit       10
IN
}
fe_in="$(input fe.log /opt/starrocks/fe/log/fe.log sr_fe fe; input fe.warn.log /opt/starrocks/fe/log/fe.warn.log sr_fe fe; input fe.audit.log /opt/starrocks/fe/log/fe.audit.log sr_fe audit)"
cn_in="$(input cn.INFO '/opt/starrocks/cn/log/cn.INFO.log.*' sr_cn cn; input cn.WARNING '/opt/starrocks/cn/log/cn.WARNING.log.*' sr_cn cn)"
for r in fe cn; do
  v="${r}_in"
  python3 - "$ROOT_DIR/logging/fluent-bit.conf.tpl" "$WORK_DIR/fluent-bit-$r.conf" "${!v}" <<'PY'
import sys; t=open(sys.argv[1]).read(); open(sys.argv[2],'w').write(t.replace('__INPUTS__', sys.argv[3]))
PY
  kc create configmap "sr-fluentbit-$r" --from-file=fluent-bit.conf="$WORK_DIR/fluent-bit-$r.conf" \
    --from-file=parsers.conf="$ROOT_DIR/logging/parsers.conf" --dry-run=client -o yaml | kc apply -f - >/dev/null
done
log "configmaps sr-fluentbit-fe / sr-fluentbit-cn ready; set LOG_SHIPPING=true and run: srctl deploy"
