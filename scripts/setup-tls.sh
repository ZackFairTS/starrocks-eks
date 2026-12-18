#!/usr/bin/env bash
# 传输加密。HTTP（8030 / FE Proxy 8080）在 3.3 没有原生 TLS，由 NLB 的 TLS 监听（8443，ACM 证书）终止，NLB 到 Pod 是 VPC 内明文。
# MySQL 协议（9030）的 TLS 只能由 FE 自己做（握手先明文再升级，NLB 终止不了）；FE 有 ssl_keystore_* 配置，
# 但实测官方 3.3.20 镜像缺 /opt/starrocks/fe/lib/starrocks-ssl-1.0.jar，FE 日志报 "can not found jar file"，SSL 不生效。
# 所以 FE_TLS 默认 false；9030 靠网络隔离（私有子网 + NLB 来源网段）保护，换用带该 jar 的镜像后再开。
#   1. 证书：给了 TLS_CERT_FILE / TLS_KEY_FILE（PEM，证书链可放在同一文件里）就用它们；
#      否则在 .work/<集群>/tls/ 下生成一个私有 CA（ca.key 只留在本机，权限 600）并签发服务端证书，
#      SAN：两个 NLB 的地址、集群内 Service 名、TLS_EXTRA_SANS（逗号分隔，例如客户自己的内网域名）
#   2. FE：PKCS12 keystore 放进 Secret starrocks-fe-tls；FE_TLS=true 时 srctl deploy 会挂载并配置 ssl_keystore_*（FE 滚动重启）
#   3. NLB：证书导入 ACM（再次运行会原地更新同一个证书），ACCESS_TLS=true 时 srctl access 给两个 NLB 加 8443 TLS 监听
# 客户端：mysql --ssl-mode=VERIFY_CA --ssl-ca=ca.crt ...；curl --cacert ca.crt https://<proxy NLB>:8443/api/...
# 用法：setup-tls.sh            生成/导入并更新 Secret
source "$(dirname "$0")/lib.sh"
D="$WORK_DIR/tls"; mkdir -p "$D"; chmod 700 "$D"
SECRET=starrocks-fe-tls
sans="DNS:${SR_NAME}-fe-service.${NAMESPACE}.svc.cluster.local,DNS:${SR_NAME}-fe-service.${NAMESPACE}.svc,DNS:${SR_NAME}-fe-proxy-service.${NAMESPACE}.svc.cluster.local"
for s in "${CLUSTER_NAME}-fe" "${CLUSTER_NAME}-proxy"; do
  h="$(kc get svc "$s" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"; [[ -n "$h" ]] && sans+=",DNS:$h"
done
for x in $(tr ',' ' ' <<<"${TLS_EXTRA_SANS:-}"); do sans+=",DNS:$x"; done

if [[ -n "${TLS_CERT_FILE:-}" ]]; then
  cp "$TLS_CERT_FILE" "$D/server.crt"; cp "$TLS_KEY_FILE" "$D/server.key"; [[ -n "${TLS_CA_FILE:-}" ]] && cp "$TLS_CA_FILE" "$D/ca.crt"
  log "using provided certificate $TLS_CERT_FILE"
else
  if [[ ! -f "$D/ca.key" ]]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=${CLUSTER_NAME} StarRocks CA" \
      -keyout "$D/ca.key" -out "$D/ca.crt" 2>/dev/null
    log "private CA created: $D/ca.crt (give this to clients); key stays in $D/ca.key"
  fi
  openssl req -newkey rsa:2048 -nodes -subj "/CN=${CLUSTER_NAME}-starrocks" -keyout "$D/server.key" -out "$D/server.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n' "$sans" > "$D/ext.cnf"
  openssl x509 -req -in "$D/server.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial -days "${TLS_DAYS:-397}" \
    -extfile "$D/ext.cnf" -out "$D/server.crt" 2>/dev/null
  log "server certificate issued (SAN: ${sans//DNS:/})"
fi
chmod 600 "$D"/*.key
pw="$(kc get secret "$SECRET" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
[[ -n "$pw" ]] || pw="$(openssl rand -hex 12)"
chain="$D/server.crt"; [[ -f "$D/ca.crt" ]] && { cat "$D/server.crt" "$D/ca.crt" > "$D/chain.pem"; chain="$D/chain.pem"; }
openssl pkcs12 -export -name starrocks -inkey "$D/server.key" -in "$chain" -out "$D/keystore.p12" -passout "pass:$pw" 2>/dev/null
kc create secret generic "$SECRET" --from-file=keystore.p12="$D/keystore.p12" --from-file=password=<(printf %s "$pw") \
  --dry-run=client -o yaml | kc apply -f - >/dev/null
rm -f "$D/keystore.p12" "$D/server.csr"
log "secret $SECRET updated (set FE_TLS=true and run srctl deploy to enable TLS on 9030)"

# ACM：NLB 的 TLS 监听用
arn="${TLS_ACM_CERT_ARN:-$(cat "$D/acm-arn" 2>/dev/null || true)}"
args=(--certificate "fileb://$D/server.crt" --private-key "fileb://$D/server.key")
[[ -f "$D/ca.crt" ]] && args+=(--certificate-chain "fileb://$D/ca.crt")
if [[ -n "$arn" ]]; then
  aws acm import-certificate --certificate-arn "$arn" "${args[@]}" >/dev/null
else
  arn="$(aws acm import-certificate "${args[@]}" --tags Key=project,Value="$CLUSTER_NAME" --query CertificateArn --output text)"
fi
echo "$arn" > "$D/acm-arn"
log "ACM certificate $arn (set ACCESS_TLS=true and run srctl access to add the 8443 TLS listeners)"
