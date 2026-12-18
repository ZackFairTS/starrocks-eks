#!/usr/bin/env bash
# 用备份恢复 FE 元数据之后、恢复写入之前必须运行。
#
# 问题：恢复后 FE 的分区版本号回到备份时刻，但 S3 上还留着「备份之后写入」产生的、同样版本号的
# tablet 元数据文件。之后的写入会和这些文件撞号，结果被静默丢弃，查询读到的是丢失的旧写入
# （3.3.20 实测：恢复后 upsert 成 ver=100，查出来却是 ver=5）。
#
# 检测：分区的 S3 meta 目录里如果有版本号大于 FE 可见版本（VISIBLE_VERSION）的文件，就说明有冲突。
# 修复（--fix）：建一张结构相同的新表，把恢复后的数据拷进去，再用 ALTER TABLE SWAP 换掉原表。
#   新表的 tablet ID 是新的，不会和遗留文件撞号。
#   如果连读都失败（备份引用的文件已经被 vacuum 删除），说明这张表没法从这份备份恢复，会单独列出来。
# 用法：check-restored-tables.sh [--fix] [db ...]（默认检查所有用户库）
source "$(dirname "$0")/lib.sh"
set +e

fix=false; dbs=()
for a in "$@"; do [[ "$a" == --fix ]] && fix=true || dbs+=("$a"); done
where="DB_NAME NOT IN ('information_schema','_statistics_','sys')"
(( ${#dbs[@]} )) && where="DB_NAME IN ($(printf "'%s'," "${dbs[@]}" | sed 's/,$//'))"

conflicts=(); unreadable=()
while IFS=$'\t' read -r db tbl pid ver path; do
  [[ -z "$db" ]] && continue
  maxv="$(aws s3 ls "${path}/meta/" 2>/dev/null | awk '{print $4}' \
          | sed -n 's/^[0-9A-F]\{16\}_\([0-9A-F]\{16\}\)\.meta$/\1/p' | sort -u | tail -1)"
  [[ -z "$maxv" ]] && continue
  maxv=$((16#$maxv))
  if (( maxv > ver )); then
    log "CONFLICT $db.$tbl partition $pid: FE visible version $ver, S3 has version $maxv"
    conflicts+=("$db.$tbl")
  fi
done < <(sql "SELECT DB_NAME, TABLE_NAME, PARTITION_ID, VISIBLE_VERSION, STORAGE_PATH FROM information_schema.partitions_meta WHERE $where" -N -B)

mapfile -t conflicts < <(printf '%s\n' "${conflicts[@]}" | sort -u | sed '/^$/d')
(( ${#conflicts[@]} )) || { log "no version conflicts found"; exit 0; }
log "${#conflicts[@]} table(s) were written after the backup: ${conflicts[*]}"
$fix || { log "run with --fix BEFORE resuming writes"; exit 2; }

for t in "${conflicts[@]}"; do
  db="${t%%.*}"; tbl="${t#*.}"; tmp="${tbl}__rebuild"
  if ! sql "SELECT count(*) FROM \`$db\`.\`$tbl\`" -N -B >/dev/null 2>&1; then
    log "UNREADABLE $t: files referenced by the backup are gone (vacuumed); cannot be recovered from this backup"
    unreadable+=("$t"); continue
  fi
  sql "DROP TABLE IF EXISTS \`$db\`.\`$tmp\` FORCE" && \
  sql "CREATE TABLE \`$db\`.\`$tmp\` LIKE \`$db\`.\`$tbl\`" && \
  sql "INSERT INTO \`$db\`.\`$tmp\` SELECT * FROM \`$db\`.\`$tbl\`" && \
  a="$(sql "SELECT count(*) FROM \`$db\`.\`$tbl\`" -N -B)" && b="$(sql "SELECT count(*) FROM \`$db\`.\`$tmp\`" -N -B)" && \
  [[ "$a" == "$b" ]] && \
  sql "ALTER TABLE \`$db\`.\`$tbl\` SWAP WITH \`$tmp\`" && \
  sql "DROP TABLE \`$db\`.\`$tmp\` FORCE" && \
  log "rebuilt $t ($a rows) with new tablets" || log "FAILED to rebuild $t"
done
(( ${#unreadable[@]} )) && { log "unrecoverable from this backup: ${unreadable[*]}"; exit 3; }
exit 0
