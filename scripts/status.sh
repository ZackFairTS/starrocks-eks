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
echo "== components (on / off, and how to switch)"
comp() { printf '  %-14s %-4s %s\n' "$1" "$2" "$3"; }
yes() { "$@" >/dev/null 2>&1 && echo on || echo off; }
ls_on="$( [[ "${LOG_SHIPPING:-false}" == true ]] && kc get sts "${SR_NAME}-fe" -o jsonpath='{.spec.template.spec.containers[*].name}' | grep -qw log-shipper && echo on || echo off)"
comp logging    "$ls_on"  "Fluent Bit -> /starrocks/$CLUSTER_NAME/*   on: srctl logging + LOG_SHIPPING=true + deploy   off: LOG_SHIPPING=false + deploy, srctl logging off"
comp alarms     "$(yes kc get deploy sr-monitor)"   "sr-monitor + $(cluster_alarms | grep -c .) CloudWatch alarms   srctl alarms [on|off]"
comp prometheus "$(yes kc get sa prometheus-reader)" "scrape access for an external Prometheus   PROM_SOURCE=... srctl monitoring | srctl monitoring off"
comp autoheal   "$(yes kc get deploy sr-autoheal)"  "srctl autoheal [on|off]"
comp backup     "$(yes kc get cronjob sr-fe-meta-backup)" "FE metadata to S3 every few hours   srctl backup-cron [on|off]"
comp access     "$(yes kc get svc "${CLUSTER_NAME}-fe")" "internal NLBs   srctl access [on|off [--uninstall]]"
comp fe-proxy   "$(yes kc get deploy "${SR_NAME}-fe-proxy")" "Stream Load from outside   FE_PROXY_REPLICAS + deploy"
comp tls        "$( [[ "${ACCESS_TLS:-false}" == true ]] && echo on || echo off)" "NLB 8443 TLS   srctl tls + ACCESS_TLS=true + srctl access on"
comp endpoints  "$( [[ -n "$(aws ec2 describe-vpc-endpoints --filters Name=tag:project,Values="${CLUSTER_NAME}-endpoints" --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null | grep -v None)" ]] && echo on || echo off)" "VPC interface endpoints   srctl endpoints [on|off]"
comp images     "$IMAGE_SOURCE" "IMAGE_SOURCE=ecr|public + deploy"
