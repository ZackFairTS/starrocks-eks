#!/usr/bin/env bash
# 冒烟测试：建库建表、写入、查询，确认数据落在 S3 上。
# 用法：smoke-test.sh [行数，默认 1000000]
source "$(dirname "$0")/lib.sh"
rows="${1:-1000000}"

sql "CREATE DATABASE IF NOT EXISTS smoke"
sql "CREATE TABLE IF NOT EXISTS smoke.t (
       id BIGINT, k INT, v VARCHAR(64), ts DATETIME
     ) DUPLICATE KEY(id) DISTRIBUTED BY HASH(id) BUCKETS 8
     PROPERTIES ('datacache.enable' = 'true')"
sql "TRUNCATE TABLE smoke.t"
t0=$(now)
sql "INSERT INTO smoke.t SELECT g, g % 100, concat('v', g), now() FROM TABLE(generate_series(1, $rows)) AS s(g)"
log "inserted $rows rows in $(( $(now) - t0 ))s"
sql "SELECT count(*), count(DISTINCT k), sum(id) FROM smoke.t" -N
expected=$(( rows * (rows + 1) / 2 ))
got="$(sql "SELECT sum(id) FROM smoke.t" -N -B)"
[[ "$got" == "$expected" ]] && log "sum(id) OK = $got" || die "sum(id) $got != $expected"
objs="$(aws s3 ls "s3://$S3_BUCKET/" --recursive --summarize | awk '/Total Objects/{print $3}')"
log "S3 bucket $S3_BUCKET objects: $objs"
