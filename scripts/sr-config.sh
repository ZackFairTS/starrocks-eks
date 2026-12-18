#!/usr/bin/env bash
# FE / CN 参数管理：在线修改所有节点、持久化、检查漂移。
#   sr-config.sh show                              持久化的参数（覆盖文件）
#   sr-config.sh get  fe|cn <key>                  每个节点上的当前值
#   sr-config.sh set  fe|cn <key>=<value> ...      在所有节点上在线生效，并写进覆盖文件
#   sr-config.sh unset fe|cn <key> ...             从覆盖文件删除（节点上的值保持到下次重启）
#   sr-config.sh check [--quiet]                   覆盖文件 / 已部署的 CR / 节点实际值三者是否一致；不一致退出码 1
#
# 覆盖文件和 config.env 放在一起：config.env → config.fe.conf、config.cn.conf（每行 key = value，# 开头是注释）。
# srctl deploy 把它们追加到 fe.conf / cn.conf，所以 Pod 重启、扩容出来的新 CN 都用同样的值。
# 只改了覆盖文件、还没 deploy 时 check 会提示：这时 Pod 一重启在线修改就丢了。deploy 改 fe.conf/cn.conf 会滚动重启 FE/CN。
# 不能在线修改的参数（IsMutable=false）只写覆盖文件，deploy 后生效。
# FE：3.3 的 ADMIN SET FRONTEND CONFIG 会同步到所有 FE（实测），这里仍逐个 FE 执行并逐个核对；CN 用 be_configs 一次改所有 CN。
source "$(dirname "$0")/lib.sh"

FE_FILE="${CONFIG%.env}.fe.conf"; CN_FILE="${CONFIG%.env}.cn.conf"
# 部署模板里由 config.env 变量决定的参数，也纳入漂移检查（role key value）
managed() {
  echo "fe lake_compaction_default_timeout_second ${LAKE_COMPACTION_TIMEOUT_SECONDS:-1800}"
  echo "fe lake_autovacuum_grace_period_minutes ${LAKE_AUTOVACUUM_GRACE_MINUTES:-30}"
}
file_of() { [[ "$1" == fe ]] && echo "$FE_FILE" || echo "$CN_FILE"; }
# 覆盖文件 → "key value" 行
overrides() { local f; f="$(file_of "$1")"; [[ -f "$f" ]] || return 0
  awk -F= '/^[[:space:]]*(#|$)/{next} {k=$1; v=substr($0, index($0,"=")+1); gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); print k, v}' "$f"; }
check_role() { [[ "$1" == fe || "$1" == cn ]] || die "role must be fe or cn"; }
check_key()  { [[ "$1" =~ ^[a-z][a-z0-9_.]*$ ]] || die "bad key: $1"; }
check_val()  { [[ "$1" =~ ^[A-Za-z0-9_.,:/+@%-]*$ ]] || die "bad value for $2: only letters, digits and _ . , : / + @ % - are allowed"; }
fe_pods() { kc get pods -l app.kubernetes.io/component=fe -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.metadata.name}{"\n"}{end}'; }
same() { awk -v a="$1" -v b="$2" 'BEGIN{ n="^[-+]?[0-9]*\\.?[0-9]+([eE][-+]?[0-9]+)?$"; if (a==b || (a ~ n && b ~ n && a+0==b+0) || tolower(a)==tolower(b) && (tolower(a)=="true"||tolower(a)=="false")) exit 0; exit 1 }'; }

# 每个节点的当前值："<节点> <值> <可在线修改>"
live() { local role="$1" key="$2" p
  if [[ "$role" == fe ]]; then
    for p in $(fe_pods); do
      SQL_POD="$p" sql "ADMIN SHOW FRONTEND CONFIG LIKE '$key'" -N 2>/dev/null \
        | awk -F'\t' -v p="$p" -v k="$key" '$1==k {print p, ($3==""?"<empty>":$3), $5}'
    done
  else
    sql "SELECT c.BE_ID, c.VALUE, c.MUTABLE FROM information_schema.be_configs c WHERE c.NAME='$key'" -N 2>/dev/null \
      | awk -F'\t' '{print "cn:"$1, ($2==""?"<empty>":$2), ($3=="1"?"true":"false")}'
  fi
}

persist() { local role="$1" key="$2" val="$3" f; f="$(file_of "$role")"
  [[ -f "$f" ]] || printf '# %s 参数覆盖（srctl config 维护，srctl deploy 追加到 %s.conf）\n' "$role" "$role" >"$f"
  awk -v k="$key" -v v="$val" -F= '
    { kk=$1; gsub(/^[ \t]+|[ \t]+$/,"",kk) }
    kk==k && !/^[[:space:]]*#/ { if (!done) print k " = " v; done=1; next } { print }
    END { if (!done) print k " = " v }' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

cmd="${1:-show}"; shift || true
case "$cmd" in
  show)
    for r in fe cn; do f="$(file_of $r)"; echo "== $r ($f)"; [[ -f "$f" ]] && overrides $r | sed 's/ / = /' || echo "  (none)"; done
    echo "== set by config.env through the deploy template"; managed | sed 's/^\(..\) \([^ ]*\) /\1 \2 = /' ;;
  get)
    [[ $# -eq 2 ]] || die "usage: srctl config get fe|cn <key>"; check_role "$1"; check_key "$2"
    out="$(live "$1" "$2")"; [[ -n "$out" ]] || die "$1 has no config '$2' (or no node answered)"
    printf '%-40s %-20s %s\n' NODE VALUE MUTABLE; awk '{printf "%-40s %-20s %s\n", $1, $2, $3}' <<<"$out" ;;
  set)
    [[ $# -ge 2 ]] || die "usage: srctl config set fe|cn <key>=<value> ..."; role="$1"; shift; check_role "$role"
    for kv in "$@"; do
      [[ "$kv" == *=* ]] || die "expected key=value, got: $kv"
      key="${kv%%=*}"; val="${kv#*=}"; check_key "$key"; check_val "$val" "$key"
      managed | awk -v r="$role" -v k="$key" '$1==r && $2==k {f=1} END{exit !f}' \
        && die "$role $key is set from config.env by the deploy template: change it there and run srctl deploy"
      cur="$(live "$role" "$key")"; [[ -n "$cur" ]] || die "$role has no config '$key' (typo? see ADMIN SHOW FRONTEND CONFIG / information_schema.be_configs)"
      if awk '$3!="true"{bad=1} END{exit !bad}' <<<"$cur"; then
        persist "$role" "$key" "$val"
        log "$role $key is not mutable online: written to $(file_of "$role") only; takes effect after srctl deploy (rolling restart of $role)"
        continue
      fi
      if [[ "$role" == fe ]]; then
        for p in $(fe_pods); do SQL_POD="$p" sql "ADMIN SET FRONTEND CONFIG (\"$key\" = \"$val\")" >/dev/null || die "failed on $p"; done
      else
        sql "UPDATE information_schema.be_configs SET VALUE = '$val' WHERE NAME = '$key'" >/dev/null || die "update be_configs failed"
      fi
      after="$(live "$role" "$key")"; n=0; nbad=0
      while read -r node v _; do n=$((n+1)); same "$v" "$val" || { nbad=$((nbad+1)); log "  $node still has $v"; }; done <<<"$after"
      (( nbad == 0 )) || die "$role $key=$val applied on $((n-nbad))/$n nodes; fix the nodes above and re-run"
      persist "$role" "$key" "$val"
      log "$role $key = $val on $n node(s), persisted to $(file_of "$role")"
    done
    log "run srctl deploy to put the persisted values into fe.conf/cn.conf (rolls the pods; until then a restarted pod falls back to the old value)" ;;
  unset)
    [[ $# -ge 2 ]] || die "usage: srctl config unset fe|cn <key> ..."; role="$1"; shift; check_role "$role"; f="$(file_of "$role")"
    [[ -f "$f" ]] || die "no overrides for $role"
    for key in "$@"; do check_key "$key"
      awk -v k="$key" -F= '{ kk=$1; gsub(/^[ \t]+|[ \t]+$/,"",kk) } kk==k && !/^[[:space:]]*#/ {next} {print}' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
      log "$role $key removed from $f; nodes keep the current value until restart — set the default explicitly if it must change now"
    done ;;
  check)
    quiet=false; [[ "${1:-}" == --quiet ]] && quiet=true
    problems=()
    for role in fe cn; do
      deployed="$(kc get cm "${SR_NAME}-$role-cm" -o jsonpath="{.data.$role\.conf}" 2>/dev/null)"
      while read -r key want; do
        [[ -z "$key" ]] && continue
        dv="$(awk -F= -v k="$key" '{kk=$1; gsub(/^[ \t]+|[ \t]+$/,"",kk)} kk==k {v=substr($0,index($0,"=")+1); gsub(/^[ \t]+|[ \t]+$/,"",v)} END{print v}' <<<"$deployed")"
        same "$dv" "$want" || problems+=("$role $key: wanted $want but deployed $role.conf has ${dv:-<unset>} (srctl deploy)")
        while read -r node v _; do
          [[ -z "$node" ]] && continue
          same "$v" "$want" || problems+=("$role $key: wanted $want but $node has $v (srctl config set $role $key=$want)")
        done <<<"$(live "$role" "$key")"
      done <<<"$( { managed | awk -v r=$role '$1==r{print $2, $3}'; overrides $role; } | awk '{v[$1]=$2; if(!($1 in o)){o[$1]=++n; k[n]=$1}} END{for(i=1;i<=n;i++) print k[i], v[k[i]]}')"
    done
    if (( ${#problems[@]} == 0 )); then $quiet || log "no drift: overrides, deployed config and live values agree"; exit 0; fi
    printf '%s\n' "${problems[@]}"; exit 1 ;;
  *) die "unknown: $cmd (show|get|set|unset|check)" ;;
esac
