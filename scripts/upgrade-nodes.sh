#!/usr/bin/env bash
# 节点组滚动升级（AMI / K8s 小版本）：upgrade-nodes.sh [fe|cn|all] [--release-version <ver>] [--force]
#
# 用 EKS 托管节点组自己的滚动升级（先开新节点，再 cordon + drain 旧节点，再终止），一次只升级一个节点组：
#   FE：fe-1a、fe-1c、fe-1d 依次升级。每个节点组只有 1 台，FE PDB 保证同时最多一台 FE 不在；
#       每个节点组升完都等 FE 全部 Alive 再升下一个。
#   CN：CN 的 preStop 会先从 FE 摘掉自己、等在途查询结束再退出，所以 drain 不会让查询失败；
#       CN PDB 保证一次只走一台。只有 1 台 CN 时升级期间查询会中断，脚本会提醒。
# --release-version 不填就升到当前 K8s 版本的最新 AMI；
# --launch-template-latest：改过节点组的启动模板（用户数据、标签、盘等）后，滚动到各自启动模板的最新版本；
# --force 在 PDB 一直不放行时强制驱逐（不建议）。
# 注意：版本没有变化时 EKS 直接返回成功，不会替换节点。
source "$(dirname "$0")/lib.sh"

what="${1:-all}"; shift || true
rel=""; force=""; lt_latest=""
while (( $# )); do
  case "$1" in
    --release-version) rel="$2"; shift 2;;
    --launch-template-latest) lt_latest=1; shift;;
    --force) force="--force"; shift;;
    *) die "usage: $0 [fe|cn|all] [--release-version <ver>] [--launch-template-latest] [--force]";;
  esac
done
[[ "$what" =~ ^(fe|cn|all)$ ]] || die "usage: $0 [fe|cn|all] [--release-version <ver>] [--launch-template-latest] [--force]"

t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }
latest="$(aws ssm get-parameter --name "/aws/service/eks/optimized-ami/${K8S_VERSION}/amazon-linux-2023/x86_64/standard/recommended/release_version" \
  --query Parameter.Value --output text 2>/dev/null || true)"
target="${rel:-$latest}"

ng_release() {
  aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$1" --query nodegroup.releaseVersion --output text
}
alive_fe_count() {
  sql "SHOW FRONTENDS" -B 2>/dev/null | awk -F'\t' '
    NR==1 { for (i=1;i<=NF;i++) if ($i=="Alive") c=i; next } c && $c=="true" { n++ } END { print n+0 }'
}

# 升级一个节点组并等它完成
upgrade_ng() {
  local ng="$1" cur id st lt_id lt_cur lt_new
  local -a args=()
  cur="$(ng_release "$ng")"
  if [[ -n "$lt_latest" ]]; then
    read -r lt_id lt_cur < <(aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$ng" \
      --query 'nodegroup.launchTemplate.[id,version]' --output text)
    lt_new="$(aws ec2 describe-launch-templates --launch-template-ids "$lt_id" --query 'LaunchTemplates[0].LatestVersionNumber' --output text)"
    if [[ "$lt_new" == "$lt_cur" ]]; then mark "$ng launch template already at v$lt_cur, skip"; return 0; fi
    args=(--launch-template "id=$lt_id,version=$lt_new")
    mark "$ng: launch template v$lt_cur -> v$lt_new"
  else
    if [[ -n "$target" && "$cur" == "$target" ]]; then
      mark "$ng already at $cur, skip"; return 0
    fi
    [[ -n "$rel" ]] && args=(--release-version "$rel")
    mark "$ng: $cur -> ${target:-latest}"
  fi
  id="$(aws eks update-nodegroup-version --cluster-name "$CLUSTER_NAME" --nodegroup-name "$ng" \
        "${args[@]}" $force --query update.id --output text)"
  mark "$ng: update $id started"
  while :; do
    st="$(aws eks describe-update --name "$CLUSTER_NAME" --nodegroup-name "$ng" --update-id "$id" \
          --query update.status --output text)"
    case "$st" in
      Successful) break;;
      Failed|Cancelled)
        aws eks describe-update --name "$CLUSTER_NAME" --nodegroup-name "$ng" --update-id "$id" \
          --query 'update.errors' --output json >&2
        die "$ng update $st";;
    esac
    sleep 20
  done
  mark "$ng updated to $(ng_release "$ng")"
}

# ---- 预检查 ----
kc get pdb "${SR_NAME}-fe" "${SR_NAME}-cn" >/dev/null 2>&1 || die "PDB ${SR_NAME}-fe / ${SR_NAME}-cn missing: run srctl deploy first"
if [[ "$what" != fe ]]; then
  kc get sts "${SR_NAME}-cn" -o jsonpath='{.spec.template.spec.containers[0].lifecycle.preStop.exec.command}' \
    | grep -q -e 'DROP COMPUTE NODE' -e 'hooks/prestop.sh' || die "CN preStop does not drop itself from FE: run srctl deploy first"
  (( $(cn_replicas) >= 2 )) || log "WARNING: only $(cn_replicas) CN; queries will fail while it moves to the new node"
fi
[[ -n "$lt_latest" ]] && mark "target: latest launch template version of each node group" || mark "target release ${target:-latest}"

if [[ "$what" != cn ]]; then
  # Leader 所在的节点组放到最后：Leader 只切换一次（切换的 2–3 秒里写入会失败，查询不受影响）
  leader_pod="$(sql "SHOW FRONTENDS" -B -N 2>/dev/null | awk -F'\t' '$7=="LEADER"{split($1,a,"."); print a[1]}')"
  leader_ng="$(kubectl get node "$(kc get pod "$leader_pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null)" \
               -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/nodegroup}' 2>/dev/null || true)"
  fe_ngs="$(aws eks list-nodegroups --cluster-name "$CLUSTER_NAME" --query 'nodegroups[]' --output text | tr '\t' '\n' \
            | grep "^${FE_NODEGROUP_PREFIX}-" | sort)"
  fe_ngs="$(grep -vx "${leader_ng:-none}" <<<"$fe_ngs"; [[ -n "$leader_ng" ]] && echo "$leader_ng")"
  mark "FE node group order: $(echo $fe_ngs) (leader ${leader_pod:-?} on ${leader_ng:-?} goes last)"
  for ng in $fe_ngs; do
    upgrade_ng "$ng"
    start=$(now)
    until [[ "$(alive_fe_count)" -ge "$FE_REPLICAS" ]] \
          && [[ "$(kc get sts "${SR_NAME}-fe" -o jsonpath='{.status.readyReplicas}')" -ge "$FE_REPLICAS" ]]; do
      (( $(now) - start > 600 )) && die "FE not all alive after upgrading $ng"
      sleep 5
    done
    mark "FE alive $(alive_fe_count)/$FE_REPLICAS"
  done
fi

if [[ "$what" != fe ]]; then
  upgrade_ng "$CN_NODEGROUP"
  suspend_cn_az_rebalance
  start=$(now)
  until [[ "$(alive_cn_count)" -ge "$(cn_replicas)" ]] \
        && [[ "$(kc get sts "${SR_NAME}-cn" -o jsonpath='{.status.readyReplicas}')" -ge "$(cn_replicas)" ]]; do
    (( $(now) - start > 600 )) && die "CN not all alive after upgrade"
    sleep 5
  done
  mark "CN alive $(alive_cn_count)/$(cn_replicas)"
fi
mark "done"
