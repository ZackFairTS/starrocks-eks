#!/usr/bin/env bash
# 用 AWS DLM 给 FE 元数据卷做定时 EBS 快照（不依赖任何常驻进程）。
# 实测：FE 运行中直接打的快照（不先 CREATE IMAGE）可以正常恢复，FE 会重放 BDB 日志，最后的写入也在。
# 目标卷通过 EBS CSI 打的标签 kubernetes.io/created-for/pvc/name=fe-meta-<集群>-fe-N 选中；
# restore-fe-meta.sh 恢复出来的卷也会带上同样的标签。
# 用法：setup-fe-backup-schedule.sh [间隔小时，默认 1] [保留份数，默认 48]
# 注意：第一次在账号里使用 DLM 时会创建 IAM 角色 AWSDataLifecycleManagerDefaultRole。
source "$(dirname "$0")/lib.sh"
every="${1:-1}"; keep="${2:-48}"

aws iam get-role --role-name AWSDataLifecycleManagerDefaultRole >/dev/null 2>&1 \
  || aws dlm create-default-role --resource-type snapshot >/dev/null
role="$(aws iam get-role --role-name AWSDataLifecycleManagerDefaultRole --query Role.Arn --output text)"

tags=""
for (( i = 0; i < FE_REPLICAS; i++ )); do
  tags+="{\"Key\":\"kubernetes.io/created-for/pvc/name\",\"Value\":\"fe-meta-${SR_NAME}-fe-${i}\"},"
done
details=$(cat <<JSON
{"PolicyType":"EBS_SNAPSHOT_MANAGEMENT","ResourceTypes":["VOLUME"],
 "TargetTags":[${tags%,}],
 "Schedules":[{"Name":"fe-meta-every-${every}h","CopyTags":true,
   "TagsToAdd":[{"Key":"project","Value":"${CLUSTER_NAME}"},{"Key":"starrocks-fe-meta","Value":"dlm"}],
   "CreateRule":{"Interval":${every},"IntervalUnit":"HOURS"},
   "RetainRule":{"Count":${keep}}}]}
JSON
)
id="$(aws dlm create-lifecycle-policy --execution-role-arn "$role" --state ENABLED \
  --description "StarRocks ${CLUSTER_NAME} FE meta every ${every}h keep ${keep}" \
  --policy-details "$details" --tags "project=${CLUSTER_NAME}" --query PolicyId --output text)"
log "DLM policy $id: snapshot FE meta volumes every ${every}h, keep ${keep}"
log "restore: scripts/restore-fe-meta.sh --snapshot <snap-id>  (list: aws ec2 describe-snapshots --filters Name=tag:starrocks-fe-meta,Values=dlm)"
