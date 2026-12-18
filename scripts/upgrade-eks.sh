#!/usr/bin/env bash
# EKS 版本升级（一次只能升一个小版本，例如 1.35 -> 1.36）：upgrade-eks.sh <目标版本> [--skip-nodes]
#   1. 预检查：doctor 通过、EKS 升级洞察（Upgrade Insights）没有 ERROR、目标版本正好比当前大一个小版本
#   2. 升级控制面（约 8–10 分钟；期间 API 短暂不可用，Pod 不受影响，StarRocks 读写照常）
#   3. 托管插件（vpc-cni、coredns、kube-proxy、EBS CSI、metrics-server）升到目标版本的默认版本
#   4. 把 config 里的 K8S_VERSION 改成目标版本，再按 upgrade-nodes 的顺序滚动升级节点组（FE 一个一个、Leader 最后，再 CN）
# 控制面不能降级：先在预发环境演练。节点组和控制面最多差 3 个小版本，所以节点组也可以之后单独升（--skip-nodes）。
source "$(dirname "$0")/lib.sh"
to="${1:-}"; skip_nodes=false; [[ "${2:-}" == --skip-nodes ]] && skip_nodes=true
[[ "$to" =~ ^1\.[0-9]+$ ]] || die "usage: $0 <target version, e.g. 1.36> [--skip-nodes]"
t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }
cur="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.version --output text)"
if [[ "$cur" != "$to" ]]; then
  [[ "${to#1.}" -eq $(( ${cur#1.} + 1 )) ]] || die "control plane is $cur; can only upgrade one minor version at a time"
  "$(dirname "$0")/doctor.sh" >/dev/null 2>&1 || die "doctor reports problems; fix them first (srctl doctor)"
  bad="$(aws eks list-insights --cluster-name "$CLUSTER_NAME" --filter "kubernetesVersions=$to,statuses=ERROR" --query 'insights[].name' --output text 2>/dev/null || true)"
  [[ -z "$bad" ]] || die "EKS upgrade insights report ERROR for $to: $bad"
  warn="$(aws eks list-insights --cluster-name "$CLUSTER_NAME" --filter "kubernetesVersions=$to,statuses=WARNING" --query 'insights[].name' --output text 2>/dev/null || true)"
  [[ -n "$warn" ]] && log "upgrade insights WARNING: $warn"
  mark "control plane $cur -> $to"
  id="$(aws eks update-cluster-version --name "$CLUSTER_NAME" --kubernetes-version "$to" --query update.id --output text)"
  while :; do
    st="$(aws eks describe-update --name "$CLUSTER_NAME" --update-id "$id" --query update.status --output text)"
    case "$st" in Successful) break;; Failed|Cancelled) die "control plane update $st";; esac
    sleep 30
  done
  mark "control plane is $to"
else
  mark "control plane already $to"
fi

for a in $(aws eks list-addons --cluster-name "$CLUSTER_NAME" --query 'addons[]' --output text); do
  want="$(aws eks describe-addon-versions --addon-name "$a" --kubernetes-version "$to" \
          --query 'addons[0].addonVersions[?compatibilities[?defaultVersion==`true`]].addonVersion | [0]' --output text)"
  have="$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name "$a" --query addon.addonVersion --output text)"
  if [[ "$want" == None || "$want" == "$have" ]]; then mark "addon $a $have (ok)"; continue; fi
  aws eks update-addon --cluster-name "$CLUSTER_NAME" --addon-name "$a" --addon-version "$want" --resolve-conflicts PRESERVE >/dev/null
  aws eks wait addon-active --cluster-name "$CLUSTER_NAME" --addon-name "$a"
  mark "addon $a $have -> $want"
done

sed -i -E "s/^K8S_VERSION=[0-9.]+/K8S_VERSION=$to/" "$CONFIG"
mark "K8S_VERSION=$to written to $CONFIG"
$skip_nodes && { mark "node groups not upgraded (--skip-nodes); later: srctl upgrade-nodes all"; exit 0; }
"$(dirname "$0")/upgrade-nodes.sh" all
mark "done"
