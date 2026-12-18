#!/usr/bin/env bash
# 集群外客户端访问：setup-access.sh [on|off]
#   on ：安装 AWS Load Balancer Controller（IRSA），建两个内网 NLB：
#          <集群名>-fe     9030（MySQL 协议）、8030（FE HTTP）→ FE Pod
#          <集群名>-proxy  8080 → FE Proxy（nginx）。Stream Load 走这里：FE 返回的 307 重定向指向
#                          CN 的集群内域名，集群外解析不了；FE Proxy 在集群内跟随重定向，客户端只看到 8080。
#        NLB 只允许 ACCESS_CIDRS 访问（默认 VPC 网段），健康检查用 FE 的 /api/health。
#   off：删除两个 NLB Service（Controller 保留）；off --uninstall 再卸载 Controller、删它的 IAM 角色和策略。
# FE Proxy 由 config.env 的 FE_PROXY_REPLICAS 控制，在 srctl deploy 里部署。
source "$(dirname "$0")/lib.sh"
mode="${1:-on}"
LBC_VERSION=3.8.0
SA=aws-load-balancer-controller
POLICY_NAME="${CLUSTER_NAME}-lbc"
FE_SVC="${CLUSTER_NAME}-fe"; PROXY_SVC="${CLUSTER_NAME}-proxy"

if [[ "$mode" == off ]]; then
  kc delete svc "$FE_SVC" "$PROXY_SVC" --ignore-not-found
  log "NLB services deleted (the controller removes the NLBs in about a minute)"
  [[ "${2:-}" == --uninstall ]] || exit 0
  # 等 Controller 删掉 NLB 和它建的安全组，再卸载 Controller（先卸载的话 NLB 会留下来）
  for _ in $(seq 1 60); do
    left="$(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text 2>/dev/null | tr '\t' '\n' \
            | while read -r a; do [[ -n "$a" ]] && aws elbv2 describe-tags --resource-arns "$a" \
                --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster'].Value | [0]" --output text; done | grep -cx "$CLUSTER_NAME" || true)"
    (( left == 0 )) && break; sleep 5
  done
  (( left == 0 )) || die "NLBs of $CLUSTER_NAME still exist after 5 min; not uninstalling the controller"
  helm uninstall aws-load-balancer-controller -n kube-system --wait >/dev/null 2>&1 && log "Load Balancer Controller uninstalled"
  remove_irsa kube-system "$SA"
  pol="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
  aws iam get-policy --policy-arn "$pol" >/dev/null 2>&1 && aws iam delete-policy --policy-arn "$pol" && log "deleted IAM policy $POLICY_NAME"
  exit 0
fi
[[ "$mode" == on ]] || die "usage: $0 [on|off]"

vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)"
cidrs="${ACCESS_CIDRS:-$vpc_cidr}"
subnets="$(tr ',' '\n' <<<"$PRIVATE_SUBNETS" | cut -d: -f1 | paste -sd, -)"

# ---- Controller 的 IAM（策略来自官方 v${LBC_VERSION} 的 iam_policy.json）----
policy_arn="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
if ! aws iam get-policy --policy-arn "$policy_arn" >/dev/null 2>&1; then
  aws iam create-policy --policy-name "$POLICY_NAME" --policy-document "file://$ROOT_DIR/access/lbc-iam-policy.json" \
    --tags Key=project,Value="$CLUSTER_NAME" >/dev/null
  log "created IAM policy $POLICY_NAME"
fi
if [[ -z "$(kubectl -n kube-system get sa "$SA" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)" ]]; then
  eksctl create iamserviceaccount --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --namespace kube-system --name "$SA" \
    --role-name "${CLUSTER_NAME}-lbc" --attach-policy-arn "$policy_arn" --tags project="$CLUSTER_NAME" \
    --override-existing-serviceaccounts --approve
fi

helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
helm repo update eks >/dev/null
# 不开 Service 变更 webhook：只有显式写了 loadBalancerClass 的 Service 才由 Controller 处理
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version "$LBC_VERSION" \
  -n kube-system --set clusterName="$CLUSTER_NAME" --set region="$AWS_REGION" --set vpcId="$VPC_ID" \
  --set serviceAccount.create=false --set serviceAccount.name="$SA" \
  --set enableServiceMutatorWebhook=false --set nodeSelector."starrocks/role"=fe --wait --timeout 5m >/dev/null
log "AWS Load Balancer Controller $LBC_VERSION ready"

# NLB 健康检查到了 Pod 才算就绪，滚动重启 FE 时不会把流量打到还没起来的 Pod
kubectl label ns "$NAMESPACE" elbv2.k8s.aws/pod-readiness-gate-inject=enabled --overwrite >/dev/null

# ACCESS_TLS=true：两个 NLB 各加一个 8443 TLS 监听（证书来自 srctl tls 导入 ACM 的那张，或 TLS_ACM_CERT_ARN），
# 转发到 FE 的 8030 / FE Proxy 的 8080；ACCESS_PLAIN_HTTP=false 时去掉明文的 8030 / 8080 监听。
tls_ann=""; tls_arn=""
if [[ "${ACCESS_TLS:-false}" == true ]]; then
  tls_arn="${TLS_ACM_CERT_ARN:-$(cat "$WORK_DIR/tls/acm-arn" 2>/dev/null || true)}"
  [[ -n "$tls_arn" ]] || die "ACCESS_TLS=true but no certificate: run srctl tls first or set TLS_ACM_CERT_ARN"
  tls_ann="    service.beta.kubernetes.io/aws-load-balancer-ssl-cert: ${tls_arn}
    service.beta.kubernetes.io/aws-load-balancer-ssl-ports: \"8443\"
    service.beta.kubernetes.io/aws-load-balancer-ssl-negotiation-policy: ELBSecurityPolicy-TLS13-1-2-2021-06"
fi
plain=true; [[ "${ACCESS_PLAIN_HTTP:-true}" == false ]] && plain=false
http_ports() { # <明文端口> <目标端口>
  local p=""; $plain && p="{ name: http, port: $1, targetPort: $2 }"
  [[ -n "$tls_arn" ]] && p="${p:+$p, }{ name: https, port: 8443, targetPort: $2 }"; echo "$p"
}
nlb_svc() {  # nlb_svc <name> <selector-yaml> <ports-yaml>
  kc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $1
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
    service.beta.kubernetes.io/aws-load-balancer-subnets: ${subnets}
    service.beta.kubernetes.io/aws-load-balancer-attributes: load_balancing.cross_zone.enabled=true
    service.beta.kubernetes.io/aws-load-balancer-target-group-attributes: deregistration_delay.timeout_seconds=30
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-protocol: http
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-port: "$4"
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-path: "$5"
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-interval: "10"
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-healthy-threshold: "2"
    service.beta.kubernetes.io/aws-load-balancer-healthcheck-unhealthy-threshold: "2"
    service.beta.kubernetes.io/aws-load-balancer-additional-resource-tags: project=${CLUSTER_NAME}
${tls_ann}
spec:
  type: LoadBalancer
  loadBalancerClass: service.k8s.aws/nlb
  loadBalancerSourceRanges: [${cidrs}]
  selector: $2
  ports: $3
EOF
}
nlb_svc "$FE_SVC" "{ app.starrocks.ownerreference/name: ${SR_NAME}-fe }" \
  "[{ name: query, port: 9030, targetPort: 9030 }$( p="$(http_ports 8030 8030)"; [[ -n "$p" ]] && echo ", $p" )]" 8030 /api/health
if kc get deploy "${SR_NAME}-fe-proxy" >/dev/null 2>&1; then
  nlb_svc "$PROXY_SVC" "{ app.starrocks.ownerreference/name: ${SR_NAME}-fe-proxy }" \
    "[$(http_ports 8080 8080)]" 8080 /nginx/health
else
  log "WARNING: FE proxy not deployed (FE_PROXY_REPLICAS=0): Stream Load from outside the cluster will not work"
  kc get svc "$PROXY_SVC" >/dev/null 2>&1 && { kc delete svc "$PROXY_SVC" >/dev/null; log "deleted $PROXY_SVC (no FE proxy behind it any more)"; }
fi

for s in "$FE_SVC" "$PROXY_SVC"; do
  kc get svc "$s" >/dev/null 2>&1 || continue
  start=$(now)
  until h="$(kc get svc "$s" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')" && [[ -n "$h" ]]; do
    (( $(now) - start > 300 )) && die "$s has no NLB address"
    sleep 5
  done
  log "$s: $h (allowed from ${cidrs})"
done
log "NLBs take 2-3 minutes to become active; clients: mysql -h <${FE_SVC} address> -P 9030; Stream Load: http://<${PROXY_SVC} address>:8080/api/<db>/<table>/_stream_load"
