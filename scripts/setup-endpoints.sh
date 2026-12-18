#!/usr/bin/env bash
# VPC 接口端点：让私有子网里的节点和 Pod 不经过 NAT 就能拉镜像、调 AWS API。
# 有了这些端点（加上已有的 S3 网关端点），即使 NAT 所在可用区故障或公网不通，FE/CN 仍能启动、自愈、告警、送日志。
#   ecr.api ecr.dkr      拉私有 ECR 镜像（镜像层在 S3，走 S3 网关端点）
#   sts                  IRSA 换临时凭证（FE/CN 读写 S3、autoheal、sr-monitor、Fluent Bit、LBC 都要）
#   ec2 autoscaling      autoheal 查实例、标记 Unhealthy；LBC 查子网/安全组
#   elasticloadbalancing LBC 管理 NLB
#   logs monitoring sns  日志外送、CloudWatch 指标、告警
# 每个端点在 PRIVATE_SUBNETS 的每个可用区一个网卡，开启私有 DNS（整个 VPC 解析这些服务名都会到端点上，对其他工作负载透明）。
# 已经存在的同名服务端点会跳过（VPC 里同一服务只能有一个开私有 DNS 的端点）。
# 用法：setup-endpoints.sh [on|off]     off 只删除本脚本创建的端点（按标签 project=<集群>-endpoints）
source "$(dirname "$0")/lib.sh"
mode="${1:-on}"; TAG="${CLUSTER_NAME}-endpoints"
SERVICES="${VPC_ENDPOINT_SERVICES:-ecr.api ecr.dkr sts ec2 autoscaling elasticloadbalancing logs monitoring sns}"

if [[ "$mode" == off ]]; then
  ids=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC_ID" Name=tag:project,Values="$TAG" --query 'VpcEndpoints[].VpcEndpointId' --output text)
  [[ -n "$ids" ]] && aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $ids >/dev/null
  log "deleted endpoints: ${ids:-none} (security group ${TAG} is deleted by destroy)"; exit 0
fi

subnets=$(echo "$PRIVATE_SUBNETS" | tr ',' '\n' | cut -d: -f1 | tr '\n' ' ')
vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)"
sg=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$TAG" --query 'SecurityGroups[0].GroupId' --output text)
if [[ "$sg" == None ]]; then
  sg=$(aws ec2 create-security-group --vpc-id "$VPC_ID" --group-name "$TAG" --description "VPC interface endpoints for $CLUSTER_NAME" \
        --tag-specifications "ResourceType=security-group,Tags=[{Key=project,Value=$TAG}]" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 443 --cidr "$vpc_cidr" >/dev/null
  log "security group $sg (443 from $vpc_cidr)"
fi
# 确认 S3 网关端点覆盖了私有子网的路由表（ECR 镜像层在 S3 上）
for s in $subnets; do
  rt=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values="$s" --query 'RouteTables[0].RouteTableId' --output text)
  [[ "$rt" == None ]] && rt=$(aws ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC_ID" Name=association.main,Values=true --query 'RouteTables[0].RouteTableId' --output text)
  n=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC_ID" Name=service-name,Values="com.amazonaws.${AWS_REGION}.s3" Name=vpc-endpoint-type,Values=Gateway \
       --query "length(VpcEndpoints[?contains(RouteTableIds, '$rt')])")
  [[ "$n" -ge 1 ]] || die "route table $rt of $s has no S3 gateway endpoint (ECR layers would go through NAT)"
done

for svc in $SERVICES; do
  name="com.amazonaws.${AWS_REGION}.${svc}"
  cur=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC_ID" Name=service-name,Values="$name" \
        --query 'VpcEndpoints[?State!=`deleted` && State!=`deleting`].[VpcEndpointId,State]' --output text)
  if [[ -n "$cur" ]]; then log "exists   $svc $cur"; continue; fi
  id=$(aws ec2 create-vpc-endpoint --vpc-id "$VPC_ID" --vpc-endpoint-type Interface --service-name "$name" \
        --subnet-ids $subnets --security-group-ids "$sg" --private-dns-enabled \
        --tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=project,Value=$TAG},{Key=Name,Value=$TAG-$svc}]" \
        --query 'VpcEndpoint.VpcEndpointId' --output text)
  log "created  $svc $id"
done
log "waiting for endpoints to become available"
t0=$(now)
until [[ -z "$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC_ID" Name=tag:project,Values="$TAG" --query 'VpcEndpoints[?State!=`available`].VpcEndpointId' --output text)" ]]; do
  (( $(now) - t0 > 600 )) && die "endpoints not available after 10 min"; sleep 10
done
log "all endpoints available"
