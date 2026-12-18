#!/usr/bin/env bash
# 备份 FE 元数据（3.3 存算分离没有 BACKUP/RESTORE 和集群快照，只能备份 meta_dir）：
#   1. ALTER SYSTEM CREATE IMAGE：让 Leader 生成一份最新的元数据镜像（含存算分离的 StarManager 元数据）
#   2. 给 Leader FE 的元数据 EBS 卷打快照（可以在任意可用区恢复）
#   3. 把整个 meta 目录打包上传到 S3（不依赖 EBS 的第二份副本）
# 用法：backup-fe-meta.sh [--no-snapshot] [--no-s3]
# 注意：恢复后，表会指向备份时刻 S3 上的文件版本。存算分离的 vacuum 会在 compaction 后
#       lake_autovacuum_grace_period_minutes（默认 30 分钟）删除旧版本文件，
#       所以这个参数要大于「备份间隔 + 发现故障到恢复的时间」，否则旧备份恢复后可能读不到数据。
source "$(dirname "$0")/lib.sh"

do_snap=true; do_s3=true
for a in "$@"; do
  case $a in --no-snapshot) do_snap=false ;; --no-s3) do_s3=false ;; *) die "unknown arg $a" ;; esac
done
BACKUP_S3_URI="${BACKUP_S3_URI:-s3://${S3_BUCKET}/_fe_meta_backup}"
META_DIR=/opt/starrocks/fe/meta
ts="$(date -u +%Y%m%dT%H%M%SZ)"

# Leader 所在的 Pod（多 FE 时只备份 Leader，它的元数据最新）
leader="$(sql "SHOW FRONTENDS" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $h["Role"]=="LEADER"{print $h["IP"]}' | cut -d. -f1)"
[[ -n "$leader" ]] || die "no LEADER FE found"
latest_image() { kc exec "$leader" -c fe -- sh -c "ls $META_DIR/image | grep -E '^image\.[0-9]+$' | sort -t. -k2 -n | tail -1"; }

before="$(latest_image)"
sql "ALTER SYSTEM CREATE IMAGE"
for _ in $(seq 60); do
  now_img="$(latest_image)"; [[ "$now_img" != "$before" ]] && break; sleep 5
done
[[ "$now_img" != "$before" ]] || die "new image not created within 5 min (latest: $before)"
log "checkpoint done on $leader: $now_img (was ${before:-none})"

if $do_snap; then
  pv="$(kc get pvc "fe-meta-${leader}" -o jsonpath='{.spec.volumeName}')"
  vol="$(kubectl get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}')"
  snap="$(aws ec2 create-snapshot --volume-id "$vol" --description "StarRocks FE meta $CLUSTER_NAME $leader $ts $now_img" \
    --tag-specifications "ResourceType=snapshot,Tags=[{Key=project,Value=$CLUSTER_NAME},{Key=starrocks-fe-meta,Value=$ts},{Key=image,Value=$now_img}]" \
    --query SnapshotId --output text)"
  log "EBS snapshot $snap of $vol started (completes in the background)"
fi

if $do_s3; then
  kc exec "$leader" -c fe -- tar czf - -C "$(dirname "$META_DIR")" "$(basename "$META_DIR")" \
    | aws s3 cp - "$BACKUP_S3_URI/$ts/meta.tgz" --only-show-errors
  size="$(aws s3api head-object --bucket "$(cut -d/ -f3 <<<"$BACKUP_S3_URI")" \
           --key "$(cut -d/ -f4- <<<"$BACKUP_S3_URI")/$ts/meta.tgz" --query ContentLength --output text)"
  log "uploaded $BACKUP_S3_URI/$ts/meta.tgz ($size bytes)"
fi
echo "backup=$ts image=$now_img snapshot=${snap:-none} s3=$($do_s3 && echo "$BACKUP_S3_URI/$ts/meta.tgz" || echo none)"
