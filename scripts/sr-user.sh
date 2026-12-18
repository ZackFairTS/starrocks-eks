#!/usr/bin/env bash
# StarRocks 用户管理。密码随机生成，只存在 K8s Secret 里（sr-user-<用户名>，key=password），不打印、不落盘。
#   sr-user.sh list                                       所有用户、角色、授权，以及密码是否由 srctl 管理
#   sr-user.sh create <user> [--role r1,r2] [--read db1,db2] [--write db1,db2]
#        --role   授予角色（内置：db_admin、user_admin、cluster_admin、public，或自建角色）并设为默认角色
#        --read   对库里所有表（含以后新建的）SELECT
#        --write  对库里所有表 SELECT、INSERT、UPDATE、DELETE（导入用）
#   sr-user.sh passwd <user>...                           换新随机密码（root 请用 srctl rotate-root-password）
#   sr-user.sh drop <user> --yes                          删除用户和它的 Secret
#   sr-user.sh password <user>                            打印取密码的 kubectl 命令（本身不打印密码）
#   sr-user.sh ensure-ops                                 创建/同步运维用户 sr_ops（deploy 和 backup-cron 自动调用）
#
# 运维用户 sr_ops：内置角色 cluster_admin（节点、系统操作、资源组），读不到业务数据，也不能管用户。
# CN 的 preStop（DROP COMPUTE NODE）和 FE 元数据备份 CronJob（CREATE IMAGE）用它，不再用 root。
# root 仍用于：Operator 初始化密码、CN 启动时自注册（Operator 的入口脚本）、srctl 自身。
source "$(dirname "$0")/lib.sh"

OPS_USER=sr_ops
secret_of() { echo "sr-user-${1//_/-}"; }
check_user() { [[ "$1" =~ ^[a-zA-Z][a-zA-Z0-9_]{0,63}$ ]] || die "bad user name: $1 (letters, digits, _)"; }
check_db()   { [[ "$1" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die "bad database name: $1"; }
user_exists() { sql "SHOW USERS" -N | grep -qx "'$1'@'%'"; }
put_secret() {   # put_secret <user> <password>
  kc create secret generic "$(secret_of "$1")" --from-file=password=<(printf %s "$2") --dry-run=client -o yaml \
    | kc label --local -f - starrocks-eks/user="$1" -o yaml | kc apply -f - >/dev/null
}
get_secret() { kc get secret "$(secret_of "$1")" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true; }
# 等 CN 里挂载的 sr_ops 密码文件同步（Secret 更新后 kubelet 约 1 分钟内同步）
wait_cn_mount() { local h p t0; h="$(printf %s "$1" | sha256sum | cut -c1-16)"; t0=$(now)
  for p in $(kc get pods -l app.kubernetes.io/component=cn -o jsonpath='{.items[*].metadata.name}'); do
    kc exec "$p" -c cn -- test -d /opt/starrocks/cn/ops-pw 2>/dev/null || { log "$p has no ops-pw mount yet (srctl deploy); its preStop uses root"; continue; }
    until [[ "$(kc exec "$p" -c cn -- cat /opt/starrocks/cn/ops-pw/password 2>/dev/null | sha256sum | cut -c1-16)" == "$h" ]]; do
      (( $(now) - t0 > 300 )) && die "$p: mounted $OPS_USER password not updated after 5 min"
      sleep 5
    done
  done
}

cmd="${1:-list}"; shift || true
case "$cmd" in
  list)
    managed="$(kc get secret -l starrocks-eks/user -o jsonpath='{range .items[*]}{.metadata.labels.starrocks-eks/user}{"\n"}{end}')"
    sql "SHOW USERS" -N | while read -r u; do
      name="${u%%@*}"; name="${name//\'/}"
      if [[ "$name" == root ]]; then src="secret $ROOT_SECRET"
      elif grep -qx "$name" <<<"$managed"; then src="secret $(secret_of "$name")"
      else src="not managed by srctl"; fi
      echo "== $u  ($src)"
      sql "SHOW GRANTS FOR $u" -N 2>/dev/null | awk -F'\t' '{print "   " $NF}'
    done ;;
  create)
    [[ $# -ge 1 ]] || die "usage: srctl user create <user> [--role r1,r2] [--read db,...] [--write db,...]"
    u="$1"; shift; check_user "$u"; roles=""; reads=""; writes=""
    while [[ $# -gt 0 ]]; do case "$1" in
      --role) roles="$2"; shift 2 ;; --read) reads="$2"; shift 2 ;; --write) writes="$2"; shift 2 ;;
      *) die "unknown option $1" ;; esac; done
    [[ "$u" == root ]] && die "root is managed by the Operator"
    user_exists "$u" && die "user $u already exists (srctl user passwd $u to reset its password)"
    pw="$(openssl rand -hex 16)"
    put_secret "$u" "$pw"                      # 先存 Secret：CREATE 成功后密码一定能找回
    sql "CREATE USER '$u'@'%' IDENTIFIED BY '$pw'"; unset pw
    if [[ -n "$roles" ]]; then
      IFS=, read -ra rs <<<"$roles"
      for r in "${rs[@]}"; do [[ "$r" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die "bad role $r"; sql "GRANT $r TO USER '$u'@'%'"; done
      sql "SET DEFAULT ROLE $(IFS=,; echo "${rs[*]}") TO '$u'@'%'"
    fi
    IFS=, read -ra ds <<<"$reads";  for d in "${ds[@]}"; do check_db "$d"; sql "GRANT SELECT ON ALL TABLES IN DATABASE $d TO USER '$u'@'%'"; done
    IFS=, read -ra ds <<<"$writes"; for d in "${ds[@]}"; do check_db "$d"; sql "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN DATABASE $d TO USER '$u'@'%'"; done
    log "user $u created; password in secret $NAMESPACE/$(secret_of "$u") (srctl user password $u)" ;;
  passwd)
    [[ $# -ge 1 ]] || die "usage: srctl user passwd <user>..."
    for u in "$@"; do check_user "$u"
      [[ "$u" == root ]] && die "use srctl rotate-root-password for root"
      user_exists "$u" || die "no user $u"
      pw="$(openssl rand -hex 16)"
      old="$(get_secret "$u")"
      put_secret "$u" "$pw"
      if ! sql "ALTER USER '$u'@'%' IDENTIFIED BY '$pw'"; then
        [[ -n "$old" ]] && put_secret "$u" "$old"; die "ALTER USER $u failed; secret restored"
      fi
      unset old
      [[ "$u" == "$OPS_USER" ]] && wait_cn_mount "$pw"
      unset pw
      log "$u: new password in secret $NAMESPACE/$(secret_of "$u"); clients using it must re-read it"
    done ;;
  drop)
    [[ $# -ge 1 ]] || die "usage: srctl user drop <user> --yes"; u="$1"; check_user "$u"
    [[ "${2:-}" == --yes ]] || die "this drops StarRocks user $u and its secret; add --yes"
    [[ "$u" == root || "$u" == "$OPS_USER" ]] && die "$u is required by the cluster"
    sql "DROP USER IF EXISTS '$u'@'%'"
    kc delete secret "$(secret_of "$u")" --ignore-not-found >/dev/null
    log "user $u dropped" ;;
  password)
    [[ $# -eq 1 ]] || die "usage: srctl user password <user>"; check_user "$1"
    s="$(secret_of "$1")"; [[ "$1" == root ]] && s="$ROOT_SECRET"
    kc get secret "$s" >/dev/null 2>&1 || die "no secret for $1"
    echo "kubectl -n $NAMESPACE get secret $s -o jsonpath='{.data.password}' | base64 -d" ;;
  ensure-ops)
    pw="$(get_secret "$OPS_USER")"
    [[ -n "$pw" ]] || { pw="$(openssl rand -hex 16)"; put_secret "$OPS_USER" "$pw"; log "generated password for $OPS_USER"; }
    [[ "${SECRET_ONLY:-}" == 1 ]] && exit 0       # deploy 在 FE 起来之前只需要 Secret（CN 要挂载它）
    sql "CREATE USER IF NOT EXISTS '$OPS_USER'@'%' IDENTIFIED BY '$pw'"
    sql "ALTER USER '$OPS_USER'@'%' IDENTIFIED BY '$pw'"; unset pw
    sql "GRANT cluster_admin TO USER '$OPS_USER'@'%'" 2>/dev/null || true    # 已授予时报错，忽略
    sql "SET DEFAULT ROLE cluster_admin TO '$OPS_USER'@'%'"
    log "ops user $OPS_USER ready (role cluster_admin, secret $(secret_of "$OPS_USER"))" ;;
  *) die "unknown: $cmd (list|create|passwd|drop|password|ensure-ops)" ;;
esac
