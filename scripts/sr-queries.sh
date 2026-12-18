#!/usr/bin/env bash
# 查询管理。
#   sr-queries.sh [list] [--all]               所有 FE 上正在执行的语句（默认只列 Command=Query；--all 含空闲连接）
#   sr-queries.sh kill <fe>/<id> [--connection]  终止一条查询（默认 KILL QUERY，只停查询不断连接）；<fe> 是 list 的 FE 列，如 fe-1
#   sr-queries.sh kill-user <user> [--min-seconds N] [--yes]   终止某个用户运行超过 N 秒（默认 0）的所有查询
#   sr-queries.sh slow  [--hours H] [--min-ms MS] [--limit N] [--user U]   慢查询（CloudWatch Logs Insights 查审计日志）
#   sr-queries.sh top   [--hours H] [--limit N]        按语句汇总（相同 SQL 文本）：次数、总耗时、P99、扫描量
#   sr-queries.sh errors [--hours H] [--limit N]       失败的查询（State=ERR）按错误汇总
# 连接是 FE 本地的：SHOW PROCESSLIST / KILL 只看得到、杀得了连到这台 FE 的连接，所以逐台 FE 执行。
# 慢查询要求日志外送已开（srctl logging + LOG_SHIPPING=true），审计日志组 /starrocks/<集群>/audit。
source "$(dirname "$0")/lib.sh"
LG="/starrocks/${CLUSTER_NAME}/audit"
fe_pods() { kc get pods -l app.kubernetes.io/component=fe -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.metadata.name}{"\n"}{end}'; }
short() { echo "${1#"${SR_NAME}"-}"; }
# 所有 FE 的 processlist："fe<TAB>Id<TAB>User<TAB>Host<TAB>Db<TAB>Command<TAB>Time<TAB>State<TAB>Info"
plist() { local p
  for p in $(fe_pods); do
    SQL_POD="$p" sql "SHOW FULL PROCESSLIST" -B 2>/dev/null | awk -F'\t' -v fe="$(short "$p")" '
      NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}
      {info=$h["Info"]; gsub(/[\r\n\t]+/," ",info); print fe"\t"$h["Id"]"\t"$h["User"]"\t"$h["Host"]"\t"$h["Db"]"\t"$h["Command"]"\t"$h["Time"]"\t"$h["State"]"\t"info}'
  done; }
insights() {   # insights <hours> <query>：跑 Logs Insights，输出 TSV（第一行字段名）
  local h="$1" q="$2" id st i=0
  aws logs describe-log-groups --log-group-name-prefix "$LG" --query 'logGroups[0].logGroupName' --output text | grep -qx "$LG" \
    || die "log group $LG not found: enable log shipping (srctl logging, LOG_SHIPPING=true, srctl deploy)"
  id="$(aws logs start-query --log-group-name "$LG" --start-time $(( $(date +%s) - h*3600 )) --end-time "$(date +%s)" \
         --query-string "$q" --query queryId --output text)"
  until st="$(aws logs get-query-results --query-id "$id" --query status --output text)"; [[ "$st" == Complete || "$st" == Failed || "$st" == Cancelled ]]; do
    (( i++ > 120 )) && die "Logs Insights query timed out"; sleep 1
  done
  [[ "$st" == Complete ]] || die "Logs Insights query $st"
  aws logs get-query-results --query-id "$id" --output json | jq -r '
    (.results[0] // [] | map(.field) | map(select(. != "@ptr"))) as $f | ($f | @tsv),
    (.results[] | map(select(.field != "@ptr")) | map(.value) | @tsv)'
}
# 审计日志一行的解析（Fluent Bit 把原始行放在 log 字段里）
PARSE='parse log /\|User=(?<user>[^|]*)\|.*\|State=(?<state>[^|]*)\|ErrorCode=(?<errcode>[^|]*)\|Time=(?<ms>\d+)\|ScanBytes=(?<scanbytes>\d+)\|ScanRows=(?<scanrows>\d+)\|ReturnRows=(?<retrows>\d+).*\|QueryId=(?<qid>[^|]*)\|IsQuery=(?<isquery>[^|]*)\|feIp=(?<fe>[^.|]*)[^|]*\|Stmt=(?<stmt>.*)\|Digest=(?<digest>[^|]*)\|/'
opt() { local n="$1" d="$2"; shift 2; while [[ $# -gt 0 ]]; do [[ "$1" == "$n" ]] && { echo "$2"; return; }; shift; done; echo "$d"; }
num() { [[ "$1" =~ ^[0-9]+$ ]] || die "expected a number, got $1"; echo "$1"; }

cmd="${1:-list}"; [[ "$cmd" == --all ]] && cmd=list || shift || true
case "$cmd" in
  list)
    all=false; [[ " $* " == *" --all "* ]] && all=true
    rows="$(plist | awk -F'\t' '$9 != "SHOW FULL PROCESSLIST"')"; $all || rows="$(awk -F'\t' '$6=="Query"' <<<"$rows")"
    [[ -n "$rows" ]] || { echo "no running queries"; exit 0; }
    printf '%-6s %-8s %-12s %-10s %-8s %6s  %s\n' FE ID USER DB COMMAND SEC STATEMENT
    sort -t$'\t' -k7,7nr <<<"$rows" | awk -F'\t' '{printf "%-6s %-8s %-12s %-10s %-8s %6s  %s\n", $1, $2, $3, $5, $6, $7, substr($9,1,150)}' ;;
  kill)
    [[ "${1:-}" == */* ]] || die "usage: srctl queries kill <fe>/<id> [--connection]   (from srctl queries)"
    fe="${1%/*}"; id="$(num "${1#*/}")"; what=QUERY; [[ "${2:-}" == --connection ]] && what=CONNECTION
    pod="${SR_NAME}-${fe#"${SR_NAME}"-}"; kc get pod "$pod" >/dev/null 2>&1 || die "no FE pod $pod"
    SQL_POD="$pod" sql "KILL $what $id" >/dev/null && log "killed $what $id on $fe" ;;
  kill-user)
    [[ $# -ge 1 ]] || die "usage: srctl queries kill-user <user> [--min-seconds N] [--yes]"
    u="$1"; shift; [[ "$u" =~ ^[a-zA-Z0-9_]+$ ]] || die "bad user"; min="$(num "$(opt --min-seconds 0 "$@")")"
    victims="$(plist | awk -F'\t' -v u="$u" -v m="$min" '$6=="Query" && $3==u && $7+0>=m {print $1"/"$2"\t"$7"\t"substr($9,1,100)}')"
    [[ -n "$victims" ]] || { echo "no queries of $u running >= ${min}s"; exit 0; }
    echo "$victims"
    [[ " $* " == *" --yes "* ]] || { echo "add --yes to kill these $(grep -c . <<<"$victims") queries"; exit 0; }
    while IFS=$'\t' read -r fid _ _; do "$0" kill "$fid"; done <<<"$victims" ;;
  slow)
    h="$(num "$(opt --hours 1 "$@")")"; ms="$(num "$(opt --min-ms 5000 "$@")")"; n="$(num "$(opt --limit 20 "$@")")"
    u="$(opt --user "" "$@")"; [[ -z "$u" || "$u" =~ ^[a-zA-Z0-9_]+$ ]] || die "bad user"
    insights "$h" "fields @timestamp | $PARSE | filter isquery = 'true' and ms >= $ms ${u:+and user = '$u'}
      | display @timestamp, ms, user, fe, state, scanbytes, scanrows, qid, stmt | sort ms desc | limit $((n * 2))" \
      | awk -F'\t' -v n="$n" 'NR>1 && (seen[$8]++ || ++k > n) {next} NR==1{print "TIME\tMS\tUSER\tFE\tSTATE\tSCAN_MB\tSCAN_ROWS\tQUERY_ID\tSTATEMENT"; next}
                    {printf "%s\t%s\t%s\t%s\t%s\t%.1f\t%s\t%s\t%s\n", substr($1,1,19), $2, $3, $4, $5, $6/1048576, $7, $8, substr($9,1,200)}' | column -t -s$'\t' ;;
  top)
    h="$(num "$(opt --hours 24 "$@")")"; n="$(num "$(opt --limit 15 "$@")")"
    insights "$h" "fields @timestamp | $PARSE | filter isquery = 'true'
      | stats count(*) as runs, sum(ms) as total_ms, pct(ms, 99) as p99_ms, avg(scanbytes) as avg_scan by stmt
      | sort total_ms desc | limit $n" \
      | awk -F'\t' 'NR==1{print "RUNS\tTOTAL_S\tP99_MS\tAVG_SCAN_MB\tSTATEMENT"; next}
                    {printf "%s\t%.1f\t%.0f\t%.1f\t%s\n", $2, $3/1000, $4, $5/1048576, substr($1,1,150)}' | column -t -s$'\t' ;;
  errors)
    h="$(num "$(opt --hours 24 "$@")")"; n="$(num "$(opt --limit 20 "$@")")"
    insights "$h" "fields @timestamp | $PARSE | filter state = 'ERR'
      | stats count(*) as n, latest(@timestamp) as last, earliest(stmt) as example by user, errcode
      | sort n desc | limit $n" \
      | awk -F'\t' 'NR==1{print "COUNT\tLAST\tUSER\tERRCODE\tEXAMPLE"; next} {printf "%s\t%s\t%s\t%s\t%s\n", $3, ($4 ~ /^[0-9]+$/ ? strftime("%Y-%m-%d %H:%M:%S", int($4/1000), 1) : substr($4,1,19)), $1, ($2==""?"-":$2), substr($5,1,150)}' | column -t -s$'\t' ;;
  *) die "unknown: $cmd (list|kill|kill-user|slow|top|errors)" ;;
esac
