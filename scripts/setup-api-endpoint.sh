#!/usr/bin/env bash
# EKS API 端点收紧：setup-api-endpoint.sh
#   打开私有端点（VPC 内的 kubectl / 运维机走私网），集群安全组放行 EKS_API_CLIENT_CIDRS 的 443；
#   EKS_PUBLIC_ACCESS_CIDRS 不为空时把公网端点限制到这些网段，设为 none 时关闭公网端点。
# 关闭或限制公网端点后，VPC 外（以及不在网段里）的 kubectl 会连不上，执行前确认运维机的位置。
# EKS 更新端点约需 5–10 分钟，期间 API 可用。
source "$(dirname "$0")/lib.sh"
vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)"
clients="${EKS_API_CLIENT_CIDRS:-$vpc_cidr}"
pub="${EKS_PUBLIC_ACCESS_CIDRS:-}"
sg="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"

# 私有端点的 ENI 用集群安全组；先放行客户端，再打开私有端点，避免 VPC 内的 kubectl 中断
for c in ${clients//,/ }; do
  aws ec2 authorize-security-group-ingress --group-id "$sg" --ip-permissions \
    "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=$c,Description=eks-api-private}]" >/dev/null 2>&1 \
    && log "cluster SG $sg: allow 443 from $c" || log "cluster SG $sg: 443 from $c already allowed"
done

args=(--private-access=true)
if [[ "$pub" == none ]]; then
  args+=(--public-access=false)
elif [[ -n "$pub" ]]; then
  args+=(--public-access=true --public-access-cidrs="$pub")
fi
cur="$(aws eks describe-cluster --name "$CLUSTER_NAME" \
  --query 'cluster.resourcesVpcConfig.[endpointPrivateAccess,endpointPublicAccess,join(`,`,publicAccessCidrs)]' --output text)"
log "current: private=$(cut -f1 <<<"$cur") public=$(cut -f2 <<<"$cur") public_cidrs=$(cut -f3 <<<"$cur")"
eksctl utils update-cluster-vpc-config --cluster "$CLUSTER_NAME" --region "$AWS_REGION" "${args[@]}" --approve
log "now: $(aws eks describe-cluster --name "$CLUSTER_NAME" \
  --query 'cluster.resourcesVpcConfig.[endpointPrivateAccess,endpointPublicAccess,join(`,`,publicAccessCidrs)]' --output text | tr '\t' ' ')"
kubectl version --request-timeout=15s >/dev/null && log "kubectl from here still works"
