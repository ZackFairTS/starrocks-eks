#!/usr/bin/env bash
# 改脚本之后、提交之前跑：
#   dev/check.sh            语法 + shellcheck（error 级）+ 帮助文本里的命令都存在
#   dev/check.sh --render   另外用当前 config 渲染 values.yaml、helm template，检查关键设置都在（需要 AWS 凭证和集群访问）
#   dev/check.sh --strict   shellcheck 用 warning 级
# 找不到 shellcheck 时跳过这一项（用 SHELLCHECK=/path/to/shellcheck 指定）。
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0; ok() { printf '  ok   %s\n' "$1"; }; bad() { printf '  FAIL %s\n' "$1"; fail=1; }
render=false; level=error
for a in "$@"; do case "$a" in --render) render=true ;; --strict) level=warning ;; *) echo "unknown $a"; exit 2 ;; esac; done

bash_files=(srctl scripts/*.sh hooks/*.sh dev/*.sh)
sh_files=(ops/*.sh)

echo "syntax"
for f in "${bash_files[@]}"; do bash -n "$f" 2>/dev/null || bad "bash -n $f"; done
for f in "${sh_files[@]}"; do sh -n "$f" 2>/dev/null || bad "sh -n $f"; done
(( fail == 0 )) && ok "${#bash_files[@]} bash + ${#sh_files[@]} sh files parse"
for f in srctl scripts/*.sh; do [[ "$f" == scripts/lib.sh || -x "$f" ]] || bad "$f is not executable"; done

echo "shellcheck ($level)"
SC="${SHELLCHECK:-$(command -v shellcheck || ls .work/tools/shellcheck 2>/dev/null)}"
if [[ -n "$SC" && -x "$SC" ]]; then
  # SC1090/SC1091：source 的路径是运行时算的；SC2034：变量经 ${!v} 间接引用时误报
  out="$("$SC" --shell=bash -S "$level" -e SC1090,SC1091,SC2034 "${bash_files[@]}" 2>&1)"; [[ -z "$out" ]] && ok "bash files" || { echo "$out" | head -40; bad "shellcheck bash files"; }
  out="$("$SC" --shell=sh -S "$level" -e SC1090,SC1091,SC2034 "${sh_files[@]}" 2>&1)"; [[ -z "$out" ]] && ok "sh files" || { echo "$out" | head -40; bad "shellcheck sh files"; }
else echo "  skip shellcheck not found (SHELLCHECK=...)"; fi

echo "srctl"
# help 里列出的每个命令都要在 case 里有分支，反之亦然
help_cmds="$(./srctl help | awk '/^  [a-z]/{print $1}' | sort -u)"
case_cmds="$(awk '/^case "\$cmd" in/{f=1;next} f&&/^esac/{f=0} f' srctl | grep -oE '^  [a-z][a-z|-]*\)' | tr -d ' )' | tr '|' '\n' | grep -vxE 'help|-h|--help' | sort -u)"
missing="$(comm -23 <(echo "$help_cmds") <(echo "$case_cmds"))"; extra="$(comm -13 <(echo "$help_cmds") <(echo "$case_cmds"))"
[[ -z "$missing" ]] && ok "every command in help is dispatched" || bad "in help but not dispatched: $(echo $missing)"
[[ -z "$extra" ]] && ok "every dispatched command is in help" || bad "dispatched but not in help: $(echo $extra)"
for c in $case_cmds; do s="$(awk -v c="$c" '$1==c")" {for(i=1;i<=NF;i++) if ($i ~ /\$S\//) {gsub(/"/,"",$i); sub(/\$S\//,"",$i); print $i}}' srctl)"
  [[ -z "$s" || -f "scripts/$s" ]] || bad "srctl $c -> scripts/$s missing"; done

echo "config.env.example"
# 只看带默认值的 ${VAR:-...}，并排除脚本里自己赋值的变量
used="$(grep -ohE '\$\{[A-Z][A-Z0-9_]+:-' scripts/*.sh hooks/*.sh | grep -oE '[A-Z][A-Z0-9_]+' | sort -u)"
assigned="$(grep -ohE '(^|[ ;(])(local )?[A-Z][A-Z0-9_]+=' scripts/*.sh | grep -oE '[A-Z][A-Z0-9_]+' | sort -u)"
used="$(comm -23 <(echo "$used") <(echo "$assigned"))"
internal="ROOT_DIR WORK_DIR ACCOUNT_ID SR_NAME FE_POD SA_NAME ROOT_SECRET FE_NODEGROUP_PREFIX STARROCKS_HOME LOG_DIR DATE HOSTNAME SQL_POD RENDER_ONLY SECRET_ONLY CONFIG VALUES ECR_REGISTRY ECR_PREFIX IMAGES_LOCK IMAGE_NAMES HELM_RELEASE FE_QUERY_PORT FE_SERVICE_NAME AWS_DEFAULT_REGION KUBECONFIG"
undoc=""; for v in $used; do [[ " $internal " == *" $v "* ]] && continue; grep -qE "^#? ?$v=" config.env.example || undoc="$undoc $v"; done
[[ -z "$undoc" ]] && ok "every \${VAR} used by scripts is in config.env.example" || echo "  note  not in config.env.example (defaults in code):$undoc"

if $render; then
  echo "render (current config: ${CONFIG:-config.env})"
  v="$(RENDER_ONLY=1 scripts/02-deploy-starrocks.sh 2>/dev/null)"
  if [[ -z "$v" ]]; then bad "RENDER_ONLY=1 02-deploy-starrocks.sh produced nothing"
  else
    python3 -c 'import sys,yaml; yaml.safe_load(sys.stdin)' <<<"$v" && ok "values.yaml is valid YAML" || bad "values.yaml does not parse"
    for want in 'hooks/prestop.sh' 'ops-pw' 'lake_compaction_default_timeout_second' 'prestop-hash' 'root-pw' 'passwordSecret'; do
      grep -q -- "$want" <<<"$v" && ok "values contain $want" || bad "values miss $want"
    done
    ver="$(awk -F= '/^OPERATOR_CHART_VERSION=/{split($2,a," "); print a[1]}' "${CONFIG:-config.env}")"
    if command -v helm >/dev/null; then
      m="$(helm template sr starrocks/kube-starrocks --version "$ver" -n starrocks -f <(echo "$v") 2>&1)" && ok "helm template renders (chart $ver)" || { echo "$m" | tail -5; bad "helm template failed"; }
      kubectl apply --dry-run=client -f - <<<"$m" >/dev/null 2>&1 && ok "manifests pass kubectl client dry-run" || bad "kubectl dry-run rejected the manifests"
    fi
  fi
fi
echo; (( fail == 0 )) && echo "all checks passed" || echo "CHECKS FAILED"; exit $fail
