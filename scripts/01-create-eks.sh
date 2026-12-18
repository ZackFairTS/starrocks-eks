#!/usr/bin/env bash
# 第 1 步：S3 桶 + EKS 集群（每个可用区一个 FE 节点组 + 一个 CN 节点组）+ IRSA + EBS CSI + metrics-server + gp3 StorageClass。
# 可重复执行：已存在的资源会跳过。
source "$(dirname "$0")/lib.sh"

# ---- S3 桶 ----
if [[ "${RENDER_ONLY:-}" == 1 ]]; then :
elif aws s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null; then
  log "bucket $S3_BUCKET exists"
else
  log "creating bucket $S3_BUCKET"
  aws s3api create-bucket --bucket "$S3_BUCKET" \
    --create-bucket-configuration LocationConstraint="$AWS_REGION" >/dev/null
  aws s3api put-public-access-block --bucket "$S3_BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket "$S3_BUCKET" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
fi

[[ "${RENDER_ONLY:-}" == 1 ]] || apply_bucket_protection

# ---- eksctl 配置 ----
subnets_yaml=""; cn_subnets=""
IFS=',' read -ra pairs <<<"$PRIVATE_SUBNETS"
for p in "${pairs[@]}"; do
  subnets_yaml+="      ${p#*:}: { id: ${p%%:*} }"$'\n'
  cn_subnets+="${cn_subnets:+, }${p%%:*}"
done

if [[ -n "${CN_INSTANCE_TYPES:-}" ]]; then
  cn_types_yaml="    instanceTypes: [${CN_INSTANCE_TYPES//,/, }]"
else
  cn_types_yaml="    instanceType: ${CN_INSTANCE_TYPE}"
fi

# FE：每台 FE 一个节点组，每个节点组只含一个可用区的子网。
# 一个节点组跨多个可用区时，节点被替换后可能落到别的可用区，FE 的 EBS 元数据卷挂不上（实测风险）。
IFS=',' read -ra fe_pairs <<<"$FE_SUBNETS"
(( ${#fe_pairs[@]} >= FE_REPLICAS )) || die "FE_REPLICAS=$FE_REPLICAS needs that many subnets in FE_SUBNETS/PRIVATE_SUBNETS"
fe_azs="$(for (( i = 0; i < FE_REPLICAS; i++ )); do echo "${fe_pairs[$i]#*:}"; done | sort -u | wc -l)"
(( fe_azs == FE_REPLICAS )) || die "FE subnets must be in $FE_REPLICAS different AZs"
fe_ng_yaml=""
for (( i = 0; i < FE_REPLICAS; i++ )); do
  p="${fe_pairs[$i]}"; az="${p#*:}"
  fe_ng_yaml+="  - name: ${FE_NODEGROUP_PREFIX}-${az##*-}${FE_NODEGROUP_SUFFIX:+-$FE_NODEGROUP_SUFFIX}
    instanceType: ${FE_INSTANCE_TYPE}
    amiFamily: AmazonLinux2023
    subnets: [${p%%:*}]
    privateNetworking: true
    minSize: 1
    maxSize: 1
    desiredCapacity: 1
    volumeSize: ${FE_ROOT_VOLUME_GB}
    volumeType: gp3
    labels: { starrocks/role: fe }
    tags: { project: ${CLUSTER_NAME} }
"
done

CFG="$WORK_DIR/eksctl.yaml"
cat >"$CFG" <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: ${CLUSTER_NAME}
  region: ${AWS_REGION}
  version: "${K8S_VERSION}"
  tags: { project: ${CLUSTER_NAME} }
vpc:
  id: ${VPC_ID}
  subnets:
    private:
${subnets_yaml}
iam:
  withOIDC: true
  serviceAccounts:
    - metadata: { name: ${SA_NAME}, namespace: ${NAMESPACE} }
      roleName: ${CLUSTER_NAME}-starrocks-s3
      attachPolicy:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Action: ["s3:ListBucket", "s3:GetBucketLocation"]
            Resource: "arn:aws:s3:::${S3_BUCKET}"
          - Effect: Allow
            Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
            Resource: "arn:aws:s3:::${S3_BUCKET}/*"
addons:
  - name: vpc-cni
  - name: coredns
  - name: kube-proxy
  - name: aws-ebs-csi-driver
    wellKnownPolicies: { ebsCSIController: true }
  - name: metrics-server
managedNodeGroups:
${fe_ng_yaml}  - name: ${CN_NODEGROUP}
${cn_types_yaml}
    amiFamily: AmazonLinux2023
    subnets: [${cn_subnets}]
    privateNetworking: true
    minSize: 0
    maxSize: ${CN_MAX}
    desiredCapacity: ${CN_REPLICAS}
    volumeSize: ${CN_ROOT_VOLUME_GB}
    volumeType: gp3
    volumeIOPS: ${CN_ROOT_VOLUME_IOPS}
    volumeThroughput: ${CN_ROOT_VOLUME_THROUGHPUT}
    labels: { starrocks/role: cn }
    taints:
      - { key: starrocks/role, value: cn, effect: NoSchedule }
    tags: { project: ${CLUSTER_NAME} }
EOF
# RENDER_ONLY=1：只生成 eksctl 配置并打印，不创建任何东西
[[ "${RENDER_ONLY:-}" == 1 ]] && { cat "$CFG"; exit 0; }

if aws eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
  log "cluster $CLUSTER_NAME exists, creating missing nodegroups / service accounts only"
  eksctl create nodegroup -f "$CFG" || true
  eksctl create iamserviceaccount -f "$CFG" --approve || true
else
  log "creating EKS cluster $CLUSTER_NAME (about 15-20 min)"
  eksctl create cluster -f "$CFG"
fi

aws eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" >/dev/null

suspend_cn_az_rebalance
log "suspended AZRebalance on CN ASG $(cn_asg)"

# ---- gp3 StorageClass（FE 元数据用）----
kubectl apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: { name: gp3 }
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Retain
parameters: { type: gp3, encrypted: "true" }
EOF

log "done: cluster=$CLUSTER_NAME bucket=$S3_BUCKET"
kubectl get nodes -L starrocks/role
