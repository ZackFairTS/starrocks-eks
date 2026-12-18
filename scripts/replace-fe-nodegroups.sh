#!/usr/bin/env bash
# FE 节点组蓝绿替换（换机型、根盘等创建后不能改的设置）：replace-fe-nodegroups.sh <新后缀>
# 新节点组名 fe-<可用区>-<后缀>（后缀为 - 时用不带后缀的 fe-<可用区>）。一个可用区一个可用区地做，Leader 所在的放最后：
#   1. 建同一可用区、同一子网的新节点组（1 台），等节点 Ready
#   2. drain 旧节点：FE 的 PDB 保证一次只走一台；FE Pod 在新节点上重建，元数据卷（同可用区 EBS）跟过去
#   3. 等 FE 全部 Alive，再做下一个可用区；最后删除旧节点组，把 FE_NODEGROUP_SUFFIX 写回配置
# 只换机型时先改 config 里的 FE_INSTANCE_TYPE（以及 FE_HEAP、FE_*_REQUEST/LIMIT，之后 srctl deploy）。
source "$(dirname "$0")/lib.sh"
suf="${1:-}"; [[ "$suf" =~ ^([a-z0-9]+|-)$ ]] || die "usage: $0 <new suffix, e.g. r7i | - for none>"
[[ "$suf" == - ]] && suf=""
[[ "$suf" != "${FE_NODEGROUP_SUFFIX:-}" ]] || die "suffix equals current FE_NODEGROUP_SUFFIX"
t0=$(now); mark() { log "[+$(( $(now) - t0 ))s] $*"; }
alive_fe() { sql "SHOW FRONTENDS" -B 2>/dev/null | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++) if($i=="Alive") c=i; next} c && $c=="true"{n++} END{print n+0}'; }

tmpcfg="$WORK_DIR/replace-fe.env"; { cat "$CONFIG"; echo "FE_NODEGROUP_SUFFIX=$suf"; } >"$tmpcfg"
CONFIG="$tmpcfg" RENDER_ONLY=1 "$(dirname "$0")/01-create-eks.sh" >"$WORK_DIR/eksctl-fe-$suf.yaml"
leader_pod="$(sql "SHOW FRONTENDS" -B -N | awk -F'\t' '$7=="LEADER"{split($1,a,"."); print a[1]}')"
leader_az="$(kubectl get node "$(kc get pod "$leader_pod" -o jsonpath='{.spec.nodeName}')" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
azs="$(echo "$FE_SUBNETS" | tr ',' '\n' | head -"$FE_REPLICAS" | cut -d: -f2 | grep -vx "$leader_az"; echo "$leader_az")"
mark "order: $(echo $azs) (leader $leader_pod in $leader_az last); instance type $FE_INSTANCE_TYPE"
old_ngs=""
for az in $azs; do
  new="${FE_NODEGROUP_PREFIX}-${az##*-}${suf:+-$suf}"
  old_node="$(kubectl get nodes -l starrocks/role=fe,topology.kubernetes.io/zone="$az" -o jsonpath='{.items[0].metadata.name}')"
  old_ng="$(kubectl get node "$old_node" -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/nodegroup}')"
  [[ "$old_ng" != "$new" ]] || die "$az already on $new"
  if ! aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$new" >/dev/null 2>&1; then
    mark "$az: creating $new"
    eksctl create nodegroup -f "$WORK_DIR/eksctl-fe-$suf.yaml" --include "$new" >/dev/null
  fi
  until [[ "$(kubectl get nodes -l eks.amazonaws.com/nodegroup="$new" --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l)" -ge 1 ]]; do
    (( $(now) - t0 > 3600 )) && die "$new node not Ready"; sleep 5
  done
  mark "$az: $new Ready; draining $old_node ($old_ng)"
  kubectl drain "$old_node" --ignore-daemonsets --delete-emptydir-data --timeout=900s >/dev/null
  start=$(now)
  until [[ "$(alive_fe)" -ge "$FE_REPLICAS" ]] && [[ "$(kc get sts "${SR_NAME}-fe" -o jsonpath='{.status.readyReplicas}')" -ge "$FE_REPLICAS" ]]; do
    (( $(now) - start > 900 )) && die "FE not all alive after moving $az"; sleep 5
  done
  mark "$az: FE alive $(alive_fe)/$FE_REPLICAS on $new"
  old_ngs+=" $old_ng"
done
if grep -q '^FE_NODEGROUP_SUFFIX=' "$CONFIG"; then sed -i "s/^FE_NODEGROUP_SUFFIX=[^ ]*/FE_NODEGROUP_SUFFIX=$suf/" "$CONFIG"; else echo "FE_NODEGROUP_SUFFIX=$suf" >>"$CONFIG"; fi
for ng in $old_ngs; do
  mark "deleting old node group $ng"
  eksctl delete nodegroup --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name "$ng" --drain=false --wait >/dev/null 2>&1 || log "WARNING: delete $ng failed; delete it by hand"
done
mark "done"
