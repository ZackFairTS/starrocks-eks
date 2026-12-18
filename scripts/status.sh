#!/usr/bin/env bash
# 查看集群状态：节点、Pod、FE / CN 在 StarRocks 里的登记情况、存储卷。
source "$(dirname "$0")/lib.sh"

echo "== nodes"
kubectl get nodes -L starrocks/role,node.kubernetes.io/instance-type,topology.kubernetes.io/zone --no-headers \
  | awk '{print $1, $2, $6, $7, $8}' | column -t
echo "== pods"
kc get pods -o wide --no-headers | awk '{print $1, $2, $3, $5, $7}' | column -t
echo "== StarRocksCluster"
kc get starrockscluster "$SR_NAME" -o jsonpath='phase={.status.phase} fe={.status.starRocksFeStatus.phase} cn={.status.starRocksCnStatus.phase} cnReplicas={.spec.starRocksCnSpec.replicas}{"\n"}'
echo "== frontends"
sql "SHOW FRONTENDS" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i} {print $h["Name"], $h["IP"], $h["Role"], $h["Alive"], $h["Version"]}' | column -t
echo "== compute nodes"
sql "SHOW COMPUTE NODES" -B | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i} {print $h["ComputeNodeId"], $h["IP"], $h["Alive"], $h["CpuCores"], $h["Version"]}' | column -t
echo "== storage volumes"
sql "SHOW STORAGE VOLUMES" -N
