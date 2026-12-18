#!/usr/bin/env bash
# 存储报表：StarRocks 里每个库/表的数据量 vs S3 桶实际占用，以及影响两者差值的设置。只读。
#   sr-storage.sh [--top N] [--exact]    默认列出最大的 20 张表
#     --exact  直接列数据前缀的当前版本对象，算准确的「表外数据」；对象多时要几分钟。
#              历史版本不逐个列（版本多时列一遍要很久）：用 CloudWatch 总量减当前版本估算
# 数据来源：
#   - information_schema.partitions_meta：每个分区的 DATA_SIZE / ROW_COUNT / compaction 分数（当前可见版本）
#   - CloudWatch AWS/S3 BucketSizeBytes / NumberOfObjects（S3 每天更新一次，含历史版本）
#   - _fe_meta_backup/ 等非数据前缀直接 list
# S3 比表数据大的部分通常是：compaction 之后等待 vacuum 的旧版本（lake_autovacuum_grace_period_minutes）、
# DROP 之后还在回收站里的表/分区（catalog_trash_expire_second，FORCE 删除不进回收站）、
# 桶版本控制保留的历史版本（生命周期规则 NoncurrentDays）、FE 元数据备份。
source "$(dirname "$0")/lib.sh"
TOP=20; exact=false
while [[ $# -gt 0 ]]; do case "$1" in --top) TOP="$2"; shift 2 ;; --exact) exact=true; shift ;; *) die "unknown option $1" ;; esac; done
[[ "$TOP" =~ ^[0-9]+$ ]] || die "--top needs a number"
hb() { awk -v b="${1:-0}" 'BEGIN{ split("B KB MB GB TB PB",u," "); i=1; while (b>=1024 && i<6) {b/=1024; i++} printf (i==1?"%d %s":"%.1f %s"), b, u[i] }'; }

# 3.3 的 DATA_SIZE 是带单位的字符串（如 "1.234MB"）；统一换成字节
pm="$(sql "SELECT DB_NAME, TABLE_NAME, DATA_SIZE, ROW_COUNT, MAX_CS FROM information_schema.partitions_meta WHERE DB_NAME NOT IN ('_statistics_','information_schema','sys')" -N)"
tobytes='function tb(s,  n,u){ n=s+0; u=toupper(s); sub(/^[0-9.]+ */,"",u);
  if(u=="KB")n*=1024; else if(u=="MB")n*=1024^2; else if(u=="GB")n*=1024^3; else if(u=="TB")n*=1024^4; else if(u=="PB")n*=1024^5; return n }'

echo "== StarRocks tables (partitions_meta, current visible version)"
tables="$(awk -F'\t' "$tobytes"' {k=$1"."$2; s[k]+=tb($3); r[k]+=$4; p[k]++; if($5+0>c[k])c[k]=$5+0}
  END{for(k in s) printf "%s\t%.0f\t%d\t%d\t%.1f\n", k, s[k], r[k], p[k], c[k]}' <<<"$pm" | sort -t$'\t' -k2,2nr)"
total=0
if [[ -z "$tables" ]]; then echo "  (no user tables)"; else
  printf '  %-48s %12s %15s %6s %8s\n' TABLE SIZE ROWS PARTS MAX_CS
  head -n "$TOP" <<<"$tables" | while IFS=$'\t' read -r t b r p c; do printf '  %-48s %12s %15s %6s %8s\n' "$t" "$(hb "$b")" "$r" "$p" "$c"; done
  n="$(grep -c . <<<"$tables")"; (( n > TOP )) && echo "  ... $(( n - TOP )) more"
  echo "  -- by database"
  awk -F'\t' '{split($1,a,"."); s[a[1]]+=$2; r[a[1]]+=$3; t[a[1]]++} END{for(d in s) printf "%s\t%.0f\t%d\t%d\n", d, s[d], r[d], t[d]}' <<<"$tables" | sort -t$'\t' -k2,2nr \
    | while IFS=$'\t' read -r d b r t; do printf '  %-48s %12s %15s %6s tables\n' "$d" "$(hb "$b")" "$r" "$t"; done
  total="$(awk -F'\t' '{s+=$2} END{printf "%.0f", s}' <<<"$tables")"
fi

echo; echo "== S3 bucket s3://$S3_BUCKET (CloudWatch daily metrics, includes noncurrent versions)"
s3b=0
for st in StandardStorage IntelligentTieringFAStorage StandardIAStorage; do
  v="$(aws cloudwatch get-metric-statistics --namespace AWS/S3 --metric-name BucketSizeBytes \
        --dimensions Name=BucketName,Value="$S3_BUCKET" Name=StorageType,Value="$st" \
        --start-time "$(date -u -d '-3 days' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 86400 --statistics Average \
        --query 'sort_by(Datapoints,&Timestamp)[-1].[Average,Timestamp]' --output text 2>/dev/null)"
  [[ -z "$v" || "$v" == None* ]] && continue
  printf '  %-28s %12s   (as of %s)\n' "$st" "$(hb "${v%%$'\t'*}")" "${v##*$'\t'}"
  s3b="$(awk -v a="$s3b" -v b="${v%%$'\t'*}" 'BEGIN{printf "%.0f", a+b}')"
done
objs="$(aws cloudwatch get-metric-statistics --namespace AWS/S3 --metric-name NumberOfObjects \
        --dimensions Name=BucketName,Value="$S3_BUCKET" Name=StorageType,Value=AllStorageTypes \
        --start-time "$(date -u -d '-3 days' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 86400 --statistics Average \
        --query 'sort_by(Datapoints,&Timestamp)[-1].Average' --output text 2>/dev/null)"
[[ -n "$objs" && "$objs" != None ]] && printf '  %-28s %12.0f\n' objects "$objs"
(( s3b == 0 )) && echo "  (no CloudWatch datapoint yet: S3 publishes storage metrics once a day)"
# 非数据前缀（数据在 2 位十六进制分区前缀下）
other=0
for pfx in $(aws s3 ls "s3://$S3_BUCKET/" | awk '$1=="PRE"{print $2}' | grep -vE '^[0-9a-f]{2}/$'); do
  b="$(aws s3 ls "s3://$S3_BUCKET/$pfx" --recursive --summarize | awk '/Total Size/{print $3}')"
  printf '  %-28s %12s   (current versions)\n' "$pfx" "$(hb "$b")"; other=$(( other + ${b:-0} ))
done

echo; echo "== Reconciliation"
printf '  %-44s %12s\n' "table data (StarRocks, now)" "$(hb "$total")"
if $exact; then
  # 数据在 2 位十六进制前缀下（开启分区前缀时）或 db*/ 下
  data_pfx="$(aws s3 ls "s3://$S3_BUCKET/" | awk '$1=="PRE"{print $2}' | grep -E '^[0-9a-f]{2}/$|^db[0-9]+/$' || true)"
  cur="$(xargs -r -P 16 -I{} sh -c 'aws s3 ls "s3://$0/{}" --recursive --summarize | awk "/Total Size/{print \$3}"' "$S3_BUCKET" <<<"$data_pfx" | awk '{s+=$1} END{printf "%.0f", s}')"
  printf '  %-44s %12s\n' "S3 data prefixes, current versions (now)" "$(hb "$cur")"
  gap="$(awk -v a="$cur" -v b="$total" 'BEGIN{printf "%.0f", a-b}')"
  (( gap > 0 )) && printf '  %-44s %12s  (%.0f%% of current data: old versions awaiting vacuum, recycle bin)\n' "  of which not in visible tables" "$(hb "$gap")" "$(awk -v g="$gap" -v s="$cur" 'BEGIN{print g*100/s}')"
  (( s3b > 0 )) && printf '  %-44s %12s  (CloudWatch total − current; rough, the CloudWatch number is up to a day old)\n' "S3 noncurrent versions (estimate)" \
    "$(hb "$(awk -v a="$s3b" -v b="$cur" -v c="$other" 'BEGIN{x=a-b-c; printf "%.0f", (x>0?x:0)}')")"
  printf '  %-44s %12s\n' "other prefixes (current versions)" "$(hb "$other")"
elif (( s3b > 0 )); then
  printf '  %-44s %12s\n' "S3 bucket total (CloudWatch, see date above)" "$(hb "$s3b")" "other prefixes (now)" "$(hb "$other")"
  echo "  The CloudWatch number is up to a day old and includes noncurrent versions; run with --exact for a precise split."
fi

echo; echo "== Settings that decide the gap"
for k in lake_autovacuum_grace_period_minutes lake_autovacuum_partition_naptime_seconds catalog_trash_expire_second; do
  printf '  %-44s %s\n' "$k" "$(sql "ADMIN SHOW FRONTEND CONFIG LIKE '$k'" -N | awk -F'\t' '{print $3}')"
done
nc="$(aws s3api get-bucket-lifecycle-configuration --bucket "$S3_BUCKET" \
       --query 'Rules[?Status==`Enabled` && NoncurrentVersionExpiration].NoncurrentVersionExpiration.NoncurrentDays | [0]' --output text 2>/dev/null)"
printf '  %-44s %s\n' "S3 noncurrent versions expire after (days)" "${nc:-none — deleted data is kept forever!}"
echo "  DROP TABLE/PARTITION without FORCE stays recoverable (RECOVER TABLE) for catalog_trash_expire_second; S3 space is freed after that, then after the noncurrent-version expiry."
