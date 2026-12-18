#!/usr/bin/env bash
# 把集群用到的所有镜像同步到本账号私有 ECR，并把 digest 写进 images.lock（提交到 git）。
#   srctl mirror-images            同步 config 里当前版本的全部镜像（已存在的 tag 跳过）
#   srctl mirror-images fe cn      只同步这几个
# ECR 仓库：<ECR_PREFIX>/<名字>，tag 不可变、推送时扫描漏洞。
# 部署时 IMAGE_SOURCE=ecr 就会用 <registry>/<path>:<tag>@sha256:... 引用，节点不再访问 Docker Hub / public ECR。
# 只同步 linux/amd64（节点都是 x86）。用 skopeo 容器在仓库间直接复制（digest 与上游 amd64 manifest 一致）；
# 需要本机有 docker 和公网。ECR 登录信息只放在临时文件里，用完删除。
source "$(dirname "$0")/lib.sh"
SKOPEO_IMAGE="${SKOPEO_IMAGE:-quay.io/skopeo/stable:v1.20.0}"
names="${*:-$IMAGE_NAMES}"
touch "$IMAGES_LOCK"
authdir="$(mktemp -d)"; trap 'rm -rf "$authdir"' EXIT; chmod 700 "$authdir"
printf '{"auths":{"%s":{"auth":"%s"}}}' "$ECR_REGISTRY" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 -w0)" > "$authdir/auth.json"

for n in $names; do
  src="$(image_source "$n")"; path="$(image_ecr_path "$n")"; repo="${path%:*}"; tag="${path##*:}"
  aws ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1 || {
    aws ecr create-repository --repository-name "$repo" --image-tag-mutability IMMUTABLE \
      --image-scanning-configuration scanOnPush=true --tags Key=project,Value=starrocks-eks >/dev/null
    log "created ECR repo $repo"; }
  dg="$(aws ecr describe-images --repository-name "$repo" --image-ids imageTag="$tag" --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true)"
  if [[ -z "$dg" || "$dg" == None ]]; then
    if [[ "$src" == build:* ]]; then
      d="${src#build:}"; d="${d%:*}"
      log "building $d -> $path"
      docker build -q --platform linux/amd64 -t "sr-mirror-build/$path" "$ROOT_DIR/$d" >/dev/null
      docker save "sr-mirror-build/$path" -o "$authdir/img.tar"
      docker run --rm -v "$authdir:/auth" "$SKOPEO_IMAGE" copy -q --dest-authfile /auth/auth.json \
        "docker-archive:/auth/img.tar" "docker://$ECR_REGISTRY/$path" || die "push $path failed"
      rm -f "$authdir/img.tar"
    else
      case "$src" in */*/*|*.*/*) ref="$src" ;; */*) ref="docker.io/$src" ;; *) ref="docker.io/library/$src" ;; esac
      log "copying $ref"
      docker run --rm -v "$authdir:/auth:ro" "$SKOPEO_IMAGE" copy -q --override-os linux --override-arch amd64 \
        --dest-authfile /auth/auth.json "docker://$ref" "docker://$ECR_REGISTRY/$path" || die "copy $src failed"
    fi
    dg="$(aws ecr describe-images --repository-name "$repo" --image-ids imageTag="$tag" --query 'imageDetails[0].imageDigest' --output text)"
    log "pushed $path $dg"
  else
    log "exists $path $dg"
  fi
  # images.lock：<名字> <ECR 路径:tag> <digest> <来源>
  grep -v -F " $path " "$IMAGES_LOCK" > "$IMAGES_LOCK.tmp" || true
  echo "$n $path $dg $src" >> "$IMAGES_LOCK.tmp"; sort -k2 "$IMAGES_LOCK.tmp" > "$IMAGES_LOCK"; rm -f "$IMAGES_LOCK.tmp"
done

# 漏洞扫描结果（只看 CRITICAL/HIGH 数量，详情在 ECR 控制台）
for n in $names; do
  path="$(image_ecr_path "$n")"
  aws ecr wait image-scan-complete --repository-name "${path%:*}" --image-id imageTag="${path##*:}" 2>/dev/null || true
  c="$(aws ecr describe-image-scan-findings --repository-name "${path%:*}" --image-id imageTag="${path##*:}" \
        --query 'imageScanFindings.findingSeverityCounts' --output json 2>/dev/null | tr -d ' \n')"
  log "scan $path ${c:-n/a}"
done
log "images.lock updated; set IMAGE_SOURCE=ecr and run srctl deploy"
