# 公共函数，被其他脚本 source。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${CONFIG:-$ROOT_DIR/config.env}"
# shellcheck disable=SC1090
source "$CONFIG"
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

WORK_DIR="$ROOT_DIR/.work/$CLUSTER_NAME"
mkdir -p "$WORK_DIR"
# 每个集群用自己的 kubeconfig（.work/<集群>/kubeconfig）：kubectl/helm/eksctl 不依赖 ~/.kube/config 的 current-context，
# 同时运维几套集群（或刚 create 了另一套）时不会打到别的集群。自己用 kubectl 时：export KUBECONFIG=.work/<集群>/kubeconfig
export KUBECONFIG="${SR_KUBECONFIG:-$WORK_DIR/kubeconfig}"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
if [[ ! -s "$KUBECONFIG" ]] && aws eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" >/dev/null
fi
S3_BUCKET="${S3_BUCKET:-${CLUSTER_NAME}-${ACCOUNT_ID}-${AWS_REGION}}"
SR_NAME=kube-starrocks                 # chart 的 nameOverride，决定 Pod/Service 名
FE_POD="${SR_NAME}-fe-0"
SA_NAME=starrocks-s3                    # FE/CN 共用的 ServiceAccount（IRSA）
ROOT_SECRET=starrocks-root-password    # K8s Secret，key=password
CN_NODEGROUP="${CN_NODEGROUP:-cn}"
FE_NODEGROUP_PREFIX=fe                  # FE 节点组：fe-<可用区后缀>，如 fe-1a
FE_SUBNETS="${FE_SUBNETS:-$PRIVATE_SUBNETS}"

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
now() { date +%s; }

kc() { kubectl -n "$NAMESPACE" "$@"; }

root_password() {
  kc get secret "$ROOT_SECRET" -o jsonpath='{.data.password}' | base64 -d
}

# 任意一个 Ready 的 FE Pod（3 FE 时 fe-0 可能正在重启/升级）；都不 Ready 时用 fe-0
ready_fe_pod() {
  local p
  p="$(kc get pods -l app.kubernetes.io/component=fe \
       -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.metadata.name}{"\n"}{end}' 2>/dev/null | sort | head -1)"
  echo "${p:-$FE_POD}"
}

# 在 FE Pod 里执行 SQL。用法：sql "SHOW FRONTENDS"；额外参数透传给 mysql（如 -N -B）
# 密码和 SQL 都经 stdin 传进 Pod，不出现在任何进程的命令行里（本机和 FE 节点上 ps 都看不到）。
# 不带 -B/-N 时加 -t，输出和 mysql -e 一样是表格。
sql() {
  local q="$1"; shift
  local pod="${SQL_POD:-$(ready_fe_pod)}" fmt=(-t)
  [[ " $* " == *" -B "* || " $* " == *" -N "* || " $* " == *" --batch "* ]] && fmt=()
  { root_password; printf '\n%s\n' "$q"; } | kc exec -i "$pod" -c fe -- \
    sh -c 'IFS= read -r p; MYSQL_PWD="$p"; export MYSQL_PWD; exec mysql -h 127.0.0.1 -P 9030 -uroot "$@"' sh "${fmt[@]}" "$@"
}

# 存活的 CN 数量（Alive=true）
alive_cn_count() {
  sql "SHOW COMPUTE NODES" -B 2>/dev/null | awk -F'\t' '
    NR==1 { for (i=1;i<=NF;i++) if ($i=="Alive") c=i; next }
    c && $c=="true" { n++ } END { print n+0 }'
}

# FE 里登记的 CN 总数（含不存活）
registered_cn_count() {
  sql "SHOW COMPUTE NODES" -B -N 2>/dev/null | wc -l | tr -d ' '
}

cn_replicas() {
  kc get starrockscluster "$SR_NAME" -o jsonpath='{.spec.starRocksCnSpec.replicas}' 2>/dev/null || true
}

cn_asg() {
  aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$CN_NODEGROUP" \
    --query 'nodegroup.resources.autoScalingGroups[0].name' --output text
}

# CN 节点组的 ASG 不能做可用区再平衡：再平衡会先多开一台、再按自己的策略终止一台，
# 可能终止正在服务的 CN（实测缩容时发生过）。可重复调用。
suspend_cn_az_rebalance() {
  aws autoscaling suspend-processes --auto-scaling-group-name "$(cn_asg)" --scaling-processes AZRebalance
}

# 桶的误删保护：开版本控制，被删除/覆盖的对象保留 S3_NONCURRENT_DAYS 天后才真正删除。
# DROP ... FORCE 或回收站过期后，表文件会被立即删掉；有版本控制时还能在这段时间里把文件找回来
# （配合 FE 元数据备份恢复，见 README「误删恢复」）。代价：compaction 换下来的旧文件也会多保留这么多天。
# S3_NONCURRENT_DAYS=0 时不做任何改动（不会关闭已开启的版本控制）。
apply_bucket_protection() {
  local days="${S3_NONCURRENT_DAYS:-0}"
  (( days > 0 )) || return 0
  aws s3api put-bucket-versioning --bucket "$S3_BUCKET" --versioning-configuration Status=Enabled
  aws s3api put-bucket-lifecycle-configuration --bucket "$S3_BUCKET" --lifecycle-configuration "{
    \"Rules\": [{
      \"ID\": \"starrocks-noncurrent-${days}d\", \"Status\": \"Enabled\", \"Filter\": {},
      \"NoncurrentVersionExpiration\": { \"NoncurrentDays\": ${days} },
      \"Expiration\": { \"ExpiredObjectDeleteMarker\": true },
      \"AbortIncompleteMultipartUpload\": { \"DaysAfterInitiation\": 7 }
    }, {
      \"ID\": \"fe-meta-backup-${FE_BACKUP_RETENTION_DAYS:-14}d\", \"Status\": \"Enabled\", \"Filter\": { \"Prefix\": \"_fe_meta_backup/\" },
      \"Expiration\": { \"Days\": ${FE_BACKUP_RETENTION_DAYS:-14} }
    }]}" >/dev/null
  log "bucket $S3_BUCKET: versioning on, deleted/overwritten objects kept ${days} days, FE meta backups kept ${FE_BACKUP_RETENTION_DAYS:-14} days"
}

# ---- 镜像来源 ----
# IMAGE_SOURCE=ecr：所有镜像从本账号私有 ECR 拉（srctl mirror-images 同步，images.lock 记录 digest）
# IMAGE_SOURCE=public：直接用 Docker Hub / public ECR（只适合试用）
IMAGE_SOURCE="${IMAGE_SOURCE:-public}"
ECR_PREFIX="${ECR_PREFIX:-starrocks-mirror}"
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGES_LOCK="$ROOT_DIR/images.lock"
NGINX_VERSION="${NGINX_VERSION:-1.24.0}"
LBC_VERSION="${LBC_VERSION:-3.8.0}"
TOOLS_VERSION="${TOOLS_VERSION:-1}"
FLUENT_BIT_VERSION="${FLUENT_BIT_VERSION:-3.5.13}"

# 名字 -> 公网来源（mirror-images 同步的就是这张表）
image_source() {
  case "$1" in
    fe)        echo "${FE_IMAGE}:${STARROCKS_VERSION}" ;;
    cn)        echo "${CN_IMAGE}:${STARROCKS_VERSION}" ;;
    operator)  echo "starrocks/operator:v${OPERATOR_CHART_VERSION}" ;;
    nginx)     echo "nginx:${NGINX_VERSION}" ;;
    lbc)       echo "public.ecr.aws/eks/aws-load-balancer-controller:v${LBC_VERSION}" ;;
    fluentbit) echo "public.ecr.aws/aws-observability/aws-for-fluent-bit:${FLUENT_BIT_VERSION}" ;;
    tools)     echo "build:images/sr-tools:${TOOLS_VERSION}" ;;
    *) die "unknown image $1" ;;
  esac
}
IMAGE_NAMES="fe cn operator nginx lbc fluentbit tools"

# ECR 内的仓库名和 tag（不含账号）
image_ecr_path() {
  local src; src="$(image_source "$1")"
  case "$1" in tools) echo "${ECR_PREFIX}/sr-tools:${TOOLS_VERSION}" ;;
    *) local r="${src%:*}" t="${src##*:}"; echo "${ECR_PREFIX}/${r##*/}:${t}" ;; esac
}

# 部署时用的完整镜像引用。ecr 模式：<registry>/<path>:<tag>@sha256:...（按 digest 固定）
image_ref() {
  local name="$1" path dg
  if [[ "$IMAGE_SOURCE" != ecr ]]; then
    case "$name" in tools) echo "public.ecr.aws/aws-cli/aws-cli:2.44.2" ;; *) image_source "$name" ;; esac; return
  fi
  path="$(image_ecr_path "$name")"
  dg="$(awk -v p="$path" '$2==p {print $3}' "$IMAGES_LOCK" 2>/dev/null | tail -1)"
  [[ -n "$dg" ]] || die "$path not in images.lock — run: srctl mirror-images"
  echo "${ECR_REGISTRY}/${path}@${dg}"
}
# helm 的 repository / tag 两段式写法（tag 里带 @digest，K8s 接受 repo:tag@digest）
image_repo() { local r; r="$(image_ref "$1")"; r="${r%@*}"; echo "${r%:*}"; }
image_tag()  { local r d=""; r="$(image_ref "$1")"; [[ "$r" == *@* ]] && d="@${r#*@}"; r="${r%@*}"; echo "${r##*:}${d}"; }

# 本集群的 CloudWatch 告警：指标命名空间是 StarRocks/<集群>（含指标运算的告警，它们的命名空间在 Metrics 里）。
# 不按名字前缀找：集群 sreks 的前缀 sreks- 会匹配到 sreks-test 的告警。
cluster_alarms() {
  local ns="StarRocks/${CLUSTER_NAME}"
  aws cloudwatch describe-alarms --query "MetricAlarms[?Namespace=='$ns' || length(Metrics[?MetricStat.Metric.Namespace=='$ns'] || \`[]\`) > \`0\`].AlarmName" --output text | tr '\t' '\n' | grep . || true
}
# 删除 eksctl 建的 IRSA（ServiceAccount + CloudFormation 栈 + IAM 角色）；不存在时什么都不做
remove_irsa() {   # remove_irsa <namespace> <serviceaccount>
  eksctl get iamserviceaccount --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --namespace "$1" --name "$2" -o json 2>/dev/null | grep -q '"name"' || return 0
  eksctl delete iamserviceaccount --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --namespace "$1" --name "$2" --wait >/dev/null 2>&1 \
    && log "removed IRSA $1/$2 (IAM role and its CloudFormation stack)" || log "WARNING: could not remove IRSA $1/$2"
}
