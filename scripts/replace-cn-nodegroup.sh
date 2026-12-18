#!/usr/bin/env bash
# CN 节点组蓝绿替换：replace-cn-nodegroup.sh <新节点组名>
# 用于托管节点组创建后不能改的东西：机型（含多机型 CN_INSTANCE_TYPES）、子网、根盘、标签等。
#   1. 按当前 config.env 建新节点组（CN 期望数 = 当前 CN 数，暂停 AZRebalance），等新节点 Ready
#   2. 旧节点逐台 drain：CN 的 preStop 先从 FE 摘掉自己再退出，Pod 在新节点上重建并重新注册；
#      每台都等 CN 全部 Alive 再走下一台
#   3. 把 config.env 里的 CN_NODEGROUP 改成新名字，删除旧节点组
# CN 至少 2 台时全程查询不失败；只有 1 台时迁移期间会中断约 1 分钟。
source "$(dirname "$0")/lib.sh"
new="${1:-}"
[[ "$new" =~ ^[a-z0-9-]+$ ]] || die "usage: $0 <new-nodegroup-name>"
old="$CN_NODEGROUP"
[[ "$new" != "$old" ]] || die "new name equals current CN_NODEGROUP=$old"
t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }

replicas="$(cn_replicas)"
(( replicas >= 2 )) || log "WARNING: only $replicas CN; queries fail while it moves (scale to 2 first for zero failures)"
kc get sts "${SR_NAME}-cn" -o jsonpath='{.spec.template.spec.containers[0].lifecycle.preStop.exec.command}' \
  | grep -q -e 'DROP COMPUTE NODE' -e 'hooks/prestop.sh' || die "CN preStop does not drop itself from FE: run srctl deploy first"

# ---- 1. 新节点组 ----
tmpcfg="$WORK_DIR/replace-cn.env"
{ cat "$CONFIG"; echo "CN_NODEGROUP=$new"; echo "CN_REPLICAS=$replicas"; } >"$tmpcfg"
CONFIG="$tmpcfg" RENDER_ONLY=1 "$(dirname "$0")/01-create-eks.sh" >"$WORK_DIR/eksctl-$new.yaml"
if ! aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$new" >/dev/null 2>&1; then
  mark "creating node group $new ($(sed -n "/name: $new\$/,/amiFamily/p" "$WORK_DIR/eksctl-$new.yaml" | grep -E 'instanceTypes?:' | xargs))"
  eksctl create nodegroup -f "$WORK_DIR/eksctl-$new.yaml" --include "$new"
fi
CN_NODEGROUP="$new" suspend_cn_az_rebalance
mark "node group $new active, AZRebalance suspended"
until [[ "$(kubectl get nodes -l eks.amazonaws.com/nodegroup="$new" --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l)" -ge "$replicas" ]]; do
  (( $(now) - t0 > 1200 )) && die "new nodes not Ready"
  sleep 5
done
mark "$replicas node(s) Ready in $new"

# ---- 2. 逐台迁走旧节点上的 CN ----
wait_alive() {
  local start; start=$(now)
  until [[ "$(alive_cn_count)" -ge "$replicas" ]] \
        && [[ "$(kc get sts "${SR_NAME}-cn" -o jsonpath='{.status.readyReplicas}')" -ge "$replicas" ]]; do
    (( $(now) - start > 600 )) && die "CN not all alive"
    sleep 3
  done
}
old_nodes="$(kubectl get nodes -l eks.amazonaws.com/nodegroup="$old" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
for n in $old_nodes; do kubectl cordon "$n" >/dev/null; done
mark "cordoned old nodes: $(echo $old_nodes)"
for n in $old_nodes; do
  kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=600s >/dev/null
  mark "drained $n"
  wait_alive
  mark "CN alive $(alive_cn_count)/$replicas"
done

# ---- 3. 切换配置，删除旧节点组 ----
if grep -q '^CN_NODEGROUP=' "$CONFIG"; then
  sed -i "s/^CN_NODEGROUP=[^ ]*/CN_NODEGROUP=$new/" "$CONFIG"
else
  echo "CN_NODEGROUP=$new" >>"$CONFIG"
fi
mark "CN_NODEGROUP=$new written to $CONFIG"
eksctl delete nodegroup --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name "$old" --drain=false --wait
mark "deleted old node group $old; done"
