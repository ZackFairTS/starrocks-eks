#!/bin/sh
# FE 元数据定时备份（CronJob sr-fe-meta-backup 里运行）。3.3 存算分离没有集群快照，元数据丢了 S3 上的数据也找不回来，
# 所以这是生产必须有的一份「集群外」副本：
#   1. 找到 Leader，ALTER SYSTEM CREATE IMAGE 生成最新元数据镜像
#   2. 在 Leader 里把整个 meta 目录（image + bdb 日志）打包，直接流式上传到 S3：<前缀>/<时间>/meta.tgz
#   3. 写 manifest.json（镜像号、各 FE 的 journal、FE/CN 列表），成功后发 CloudWatch 指标 FEMetaBackupOK=1
# 桶开了版本控制；备份的保留由桶生命周期规则管理（前缀 <前缀>/，FE_BACKUP_RETENTION_DAYS 天）。
set -eu
NS="${NAMESPACE}"; SR="${SR_NAME:-kube-starrocks}"; URI="${BACKUP_S3_URI}"; META=/opt/starrocks/fe/meta
ts=$(date -u +%Y%m%dT%H%M%SZ)
log() { echo "$(date -u +%FT%TZ) $*"; }
fail() { log "FAILED: $*"; exit 1; }
q() { mysql --connect-timeout 5 -h "${SR}-fe-service.${NS}.svc.cluster.local" -P 9030 -u"${SR_USER:-root}" -N -B -e "$1"; }   # 运维用户 sr_ops，MYSQL_PWD 来自它的 Secret

leader=""
for p in $(kubectl -n "$NS" get pods -l app.kubernetes.io/component=fe -o jsonpath='{range .items[*]}{.metadata.name},{.status.podIP} {end}'); do
  if curl -s --max-time 3 "http://${p#*,}:8030/metrics" | grep -q '^node_info{type="is_master"} 1'; then leader=${p%,*}; break; fi
done
[ -n "$leader" ] || fail "no FE leader"
img() { kubectl -n "$NS" exec "$leader" -c fe -- sh -c "ls $META/image | grep -E '^image\.[0-9]+\$' | sort -t. -k2 -n | tail -1"; }
before=$(img)
q "ALTER SYSTEM CREATE IMAGE" || fail "CREATE IMAGE"
i=0; now_img=$before
while [ "$now_img" = "$before" ] && [ $i -lt 120 ]; do sleep 5; i=$((i+1)); now_img=$(img); done
[ "$now_img" != "$before" ] || fail "no new image within 10 min (latest $before)"
log "leader $leader checkpoint $now_img"

kubectl -n "$NS" exec "$leader" -c fe -- tar czf - -C "$(dirname $META)" "$(basename $META)" \
  | aws s3 cp - "$URI/$ts/meta.tgz" --only-show-errors --expected-size 50000000000 || fail "upload"
bucket=$(echo "$URI" | cut -d/ -f3); key=$(echo "$URI" | cut -d/ -f4-)/$ts/meta.tgz
size=$(aws s3api head-object --bucket "$bucket" --key "$key" --query ContentLength --output text)
[ "$size" -gt 1000 ] || fail "backup too small ($size bytes)"

fes=$(q "SHOW FRONTENDS" | awk -F'\t' '{printf "%s{\"host\":\"%s\",\"role\":\"%s\",\"alive\":\"%s\",\"journal\":\"%s\"}", (NR>1?",":""), $2, $7, $10, $11}')
cns=$(q "SHOW COMPUTE NODES" | awk -F'\t' '{printf "%s\"%s\"", (NR>1?",":""), $2}')
printf '{"time":"%s","leader":"%s","image":"%s","bytes":%s,"frontends":[%s],"compute_nodes":[%s]}\n' \
  "$ts" "$leader" "$now_img" "$size" "$fes" "$cns" | aws s3 cp - "$URI/$ts/manifest.json" --only-show-errors
aws cloudwatch put-metric-data --namespace "StarRocks/${CLUSTER_NAME}" --metric-name FEMetaBackupOK --value 1 || true
log "backup $URI/$ts/meta.tgz ($size bytes, $now_img)"
