#!/usr/bin/env bash
# 负载管理：查询超时、查询排队、资源组（可重复执行，已存在的会 ALTER）。
#   QUERY_TIMEOUT_SECONDS           全局默认查询超时（默认 600；导入/ETL 用户可以在会话或资源组里单独放宽）
#   QUERY_QUEUE_MEM_PCT             CN 内存用到这个比例以上时新查询排队而不是 OOM（默认 0 = 不开排队）。
#                                   注意：3.3 的查询排队由 Leader 统一分配槽位（GlobalSlotProvider），开了以后每个 SELECT
#                                   都要找 Leader，Leader 切换的几秒里查询会失败（实测 FE 滚动时 3/243 失败，不开时 0 失败）。
#                                   确实需要排队（大量并发大查询把 CN 内存打满）时再开，例如 0.9。
#   QUERY_QUEUE_MAX_QUEUED          最多排队查询数，超过直接报错（默认 1000）
#   RESOURCE_GROUPS                 资源组，分号分隔：<名字>:<角色>:<属性=值,...>
#     默认 "rg_etl:etl_role:cpu_weight=<W>,mem_limit=0.5,concurrency_limit=16;rg_bi:bi_role:cpu_weight=<W>,mem_limit=0.4,concurrency_limit=128,big_query_cpu_second_limit=600"
#     cpu_weight 上限是 CN 的核数（3.3 会校验），默认 W = CN_CPU_LIMIT 的一半，两个组 CPU 忙时各分一半。
#     角色不存在会创建；把用户加进角色即生效：GRANT bi_role TO USER 'xxx'@'%'; SET DEFAULT ROLE ...
#     不属于任何资源组的查询走内置的 default_wg（不限）。
source "$(dirname "$0")/lib.sh"
TO="${QUERY_TIMEOUT_SECONDS:-600}"; QMEM="${QUERY_QUEUE_MEM_PCT:-0}"; QMAX="${QUERY_QUEUE_MAX_QUEUED:-1000}"
W=$(( ${CN_CPU_LIMIT%%.*} / 2 )); (( W >= 1 )) || W=1
RGS="${RESOURCE_GROUPS:-rg_etl:etl_role:cpu_weight=$W,mem_limit=0.5,concurrency_limit=16;rg_bi:bi_role:cpu_weight=$W,mem_limit=0.4,concurrency_limit=128,big_query_cpu_second_limit=600}"

sql "SET GLOBAL query_timeout = $TO"
if [[ "$QMEM" != 0 ]]; then
  sql "SET GLOBAL enable_query_queue_select = true; SET GLOBAL enable_query_queue_statistic = true; SET GLOBAL enable_query_queue_load = false;
       SET GLOBAL query_queue_mem_used_pct_limit = $QMEM; SET GLOBAL query_queue_max_queued_queries = $QMAX;
       SET GLOBAL query_queue_pending_timeout_second = 300"
else
  sql "SET GLOBAL enable_query_queue_select = false"
fi
log "query_timeout=${TO}s, query queue mem limit=${QMEM}, max queued=${QMAX}"

IFS=';' read -ra list <<<"$RGS"
existing="$(sql "SHOW RESOURCE GROUPS ALL" -N -B | awk -F'\t' '{print $1}' | sort -u)"
for item in "${list[@]}"; do
  IFS=':' read -r name role props <<<"$item"
  [[ -n "$name" && -n "$role" && -n "$props" ]] || die "bad RESOURCE_GROUPS item: $item"
  sql "CREATE ROLE IF NOT EXISTS $role"
  p="$(tr ',' '\n' <<<"$props" | awk -F= '{printf "%s\"%s\" = \"%s\"", (NR>1?", ":""), $1, $2}')"
  if grep -qx "$name" <<<"$existing"; then
    sql "ALTER RESOURCE GROUP $name WITH ($p)"; log "resource group $name updated ($props)"
  else
    sql "CREATE RESOURCE GROUP $name TO (role='$role') WITH ($p)"; log "resource group $name -> role $role ($props)"
  fi
done
sql "SHOW RESOURCE GROUPS ALL" -B | cut -c1-200
