#!/usr/bin/env bash
# StarRocks 版本升级 / 回退（FE、CN 镜像）。
#   upgrade-starrocks.sh <版本> [--allow-minor] [--force] [--skip-backup]
#   upgrade-starrocks.sh --rollback [--force]       回到上一次升级之前的版本
#   upgrade-starrocks.sh --history
# 步骤：
#   1. 检查：版本号格式；跨小版本（3.3 → 3.4）必须 --allow-minor（跨小版本回退要看官方说明，元数据可能已用新格式写入）；
#      srctl doctor 退出码 0（有警告时 --force 继续）
#   2. IMAGE_SOURCE=ecr 时同步 FE/CN 镜像到私有 ECR（写 images.lock）
#   3. FE 元数据备份到 S3（backup-cron run），回退失败时用 srctl restore-cluster 恢复
#   4. 改 config.env 的 STARROCKS_VERSION，srctl deploy（Operator 按 FE Follower → CN → FE Leader 滚动，CN 退出前先摘除）
#   5. 等所有 FE / CN 报告新版本，再跑 doctor
# 历史记在 ConfigMap sr-upgrade-history（集群里，谁来运维都看得到）和 .work/<集群>/upgrade-history.log。
source "$(dirname "$0")/lib.sh"
HIST_CM=sr-upgrade-history; HIST_LOG="$WORK_DIR/upgrade-history.log"

history_add() {   # history_add <from> <to> <result> <backup>
  local line; line="$(date -u +%FT%TZ) $1 -> $2 $3 backup=${4:--}"
  echo "$line" >>"$HIST_LOG"
  local cur; cur="$(kc get cm "$HIST_CM" -o jsonpath='{.data.history}' 2>/dev/null || true)"
  kc create configmap "$HIST_CM" --from-literal=history="$(printf '%s\n%s' "$cur" "$line" | sed '/^$/d')" --dry-run=client -o yaml | kc apply -f - >/dev/null
}
live_versions() {   # 所有 FE 和 CN 报告的版本（去掉 commit 后缀），每行一个
  { sql "SHOW FRONTENDS" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}{print "fe", $h["Version"]}'
    sql "SHOW COMPUTE NODES" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}{print "cn", $h["Version"]}'; } | sed 's/-[0-9a-f]*$//'
}

case "${1:-}" in
  --history) kc get cm "$HIST_CM" -o jsonpath='{.data.history}' 2>/dev/null; echo; exit 0 ;;
  ""|-h|--help) sed -n 2,5p "$0"; exit 1 ;;
esac

force=false; allow_minor=false; skip_backup=false; target=""
for a in "$@"; do case "$a" in
  --force) force=true ;; --allow-minor) allow_minor=true ;; --skip-backup) skip_backup=true ;;
  --rollback) target="$(kc get cm "$HIST_CM" -o jsonpath='{.data.history}' 2>/dev/null | awk '$5=="ok"{f=$2} END{print f}')"
              [[ -n "$target" ]] || die "no successful upgrade in history to roll back"; log "rolling back to $target (from the last successful upgrade)" ;;
  -*) die "unknown option $a" ;;
  *) target="$a" ;;
esac; done
[[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 3.3.22, got '$target'"
from="$STARROCKS_VERSION"
[[ "$target" != "$from" ]] || die "config.env already has STARROCKS_VERSION=$from (srctl deploy to re-apply)"
if [[ "${target%.*}" != "${from%.*}" ]]; then
  $allow_minor || die "$from -> $target crosses a minor version: read the StarRocks upgrade notes (downgrade back may not be possible), then add --allow-minor"
  log "WARNING: minor-version change $from -> $target"
fi
mismatch="$(live_versions | awk -v v="$from" '$2!=v' | sort | uniq -c)"
[[ -z "$mismatch" ]] || { $force || die "running versions differ from config.env ($from): $(echo $mismatch) — finish/repair the previous change first, or --force"; }

log "1/5 doctor"
if "$(dirname "$0")/doctor.sh" >"$WORK_DIR/upgrade-doctor.out" 2>&1; then log "doctor ok"
else rc=$?
  (( rc == 1 )) && $force && log "doctor has warnings, continuing (--force); see $WORK_DIR/upgrade-doctor.out" \
    || { grep -E '✗|!' "$WORK_DIR/upgrade-doctor.out" | sed 's/\x1b\[[0-9;]*m//g' >&2; die "doctor rc=$rc: fix the items above (or --force for warnings only)"; }
fi

log "2/5 images"
if [[ "$IMAGE_SOURCE" == ecr ]]; then
  if [[ -n "$(awk -v v="$target" '$1=="fe" && $2 ~ ":"v"$"' "$ROOT_DIR/images.lock")" && -n "$(awk -v v="$target" '$1=="cn" && $2 ~ ":"v"$"' "$ROOT_DIR/images.lock")" ]]; then
    log "fe/cn $target already in images.lock"
  else
    # 脚本都从 config.env 读版本：用一份改了版本号的临时副本同步镜像
    tmpcfg="$WORK_DIR/config.mirror-$target.env"; sed -E "s/^STARROCKS_VERSION=[^[:space:]#]*/STARROCKS_VERSION=$target/" "$CONFIG" >"$tmpcfg"
    CONFIG="$tmpcfg" "$(dirname "$0")/mirror-images.sh" fe cn || { rm -f "$tmpcfg"; die "mirroring $target failed (does the tag exist?)"; }
    rm -f "$tmpcfg"
  fi
fi

log "3/5 FE metadata backup"
backup="-"
if $skip_backup; then log "skipped (--skip-backup)"
elif kc get cronjob sr-fe-meta-backup >/dev/null 2>&1; then
  out="$("$(dirname "$0")/setup-fe-backup-cron.sh" run 2>&1)" || { echo "$out" >&2; die "backup failed: not upgrading"; }
  backup="$(grep -o 's3://[^ ]*meta.tgz' <<<"$out" | tail -1)"; log "backup $backup"
else die "no backup CronJob: srctl backup-cron on (or --skip-backup)"; fi

log "4/5 deploy $from -> $target"
cp "$CONFIG" "$WORK_DIR/config.env.before-$target"
sed -i -E "s/^STARROCKS_VERSION=[^[:space:]#]*/STARROCKS_VERSION=$target/" "$CONFIG"
grep -q "^STARROCKS_VERSION=$target" "$CONFIG" || die "could not set STARROCKS_VERSION in $CONFIG"
t0=$(now)
if ! "$(dirname "$0")/02-deploy-starrocks.sh" >"$WORK_DIR/upgrade-deploy.out" 2>&1; then
  history_add "$from" "$target" failed-deploy "$backup"
  tail -20 "$WORK_DIR/upgrade-deploy.out" >&2
  die "deploy failed (config.env now says $target; srctl upgrade-starrocks $from --force to go back)"
fi

log "5/5 verify"
until [[ -z "$(live_versions | awk -v v="$target" '$2!=v')" ]] \
      && [[ "$(kc get sts "${SR_NAME}-fe" -o jsonpath='{.status.updatedReplicas}')" == "$(kc get sts "${SR_NAME}-fe" -o jsonpath='{.spec.replicas}')" ]] \
      && [[ "$(kc get sts "${SR_NAME}-cn" -o jsonpath='{.status.updatedReplicas}')" == "$(kc get sts "${SR_NAME}-cn" -o jsonpath='{.spec.replicas}')" ]]; do
  if (( $(now) - t0 > 2400 )); then
    history_add "$from" "$target" failed-verify "$backup"
    live_versions | sort | uniq -c >&2; die "not all nodes on $target after 40 min"
  fi
  sleep 10
done
log "all FE/CN on $target ($(( $(now) - t0 ))s)"
rc=0; "$(dirname "$0")/doctor.sh" >"$WORK_DIR/upgrade-doctor-after.out" 2>&1 || rc=$?
history_add "$from" "$target" ok "$backup"
(( rc == 0 )) && log "doctor ok; rollback: srctl upgrade-starrocks --rollback" \
  || { sed 's/\x1b\[[0-9;]*m//g' "$WORK_DIR/upgrade-doctor-after.out" | grep -E '✗|!' >&2; log "doctor rc=$rc after upgrade: check the items above"; }
