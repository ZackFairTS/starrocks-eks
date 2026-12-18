#!/usr/bin/env bash
# 轮换 StarRocks root 密码（以及运维用户 sr_ops，--root-only 只换 root）：ALTER USER → 更新 K8s Secret → 等 CN 里挂载的密码文件同步。不重启任何 Pod。
# 用到 root 密码的地方：srctl 各脚本、备份 CronJob（每次运行时读 Secret）、CN 的 preStop（读挂载文件）——都会自动用新密码。
# FE/CN 容器里的 MYSQL_PWD 环境变量仍是旧值，只在 Pod 下次启动时用于注册（那时已经是新值），不影响运行。
# 新密码只写进 Secret，不打印、不落盘。
source "$(dirname "$0")/lib.sh"
new="$(openssl rand -hex 12)"
sql "ALTER USER 'root' IDENTIFIED BY '$new'"
kc create secret generic "$ROOT_SECRET" --from-file=password=<(printf %s "$new") --dry-run=client -o yaml | kc apply -f - >/dev/null
log "root password changed in StarRocks and in secret $ROOT_SECRET"
h="$(printf %s "$new" | sha256sum | cut -c1-16)"; t0=$(now)
for p in $(kc get pods -l app.kubernetes.io/component=cn -o jsonpath='{.items[*].metadata.name}'); do
  until [[ "$(kc exec "$p" -c cn -- sh -c 'cat /opt/starrocks/cn/root-pw/password 2>/dev/null' | sha256sum | cut -c1-16)" == "$h" ]]; do
    (( $(now) - t0 > 300 )) && die "$p: mounted password not updated after 5 min (is the CN spec deployed with the secret mount? run srctl deploy)"
    sleep 5
  done
  log "$p sees the new password ($(( $(now) - t0 ))s)"
done
sql "SELECT 1" -N >/dev/null && log "verified: new password works"
# 运维用户 sr_ops 一起轮换（CN preStop、备份 CronJob 用它）；--root-only 跳过
[[ "${1:-}" == --root-only ]] || "$(dirname "$0")/sr-user.sh" passwd sr_ops
