#!/usr/bin/env bash
# 第 2 步：用官方 kube-starrocks Helm chart 部署 Operator + 存算分离集群（FE + CN），
# 然后创建 S3 存储卷并设为默认。可重复执行（helm upgrade --install，保留当前 CN 数量）。
source "$(dirname "$0")/lib.sh"

aws eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" >/dev/null
kubectl get ns "$NAMESPACE" >/dev/null 2>&1 || kubectl create ns "$NAMESPACE"

# ---- root 密码：只存在 K8s Secret 里，不写文件、不打印 ----
if ! kc get secret "$ROOT_SECRET" >/dev/null 2>&1; then
  log "generating root password into secret $NAMESPACE/$ROOT_SECRET"
  kc create secret generic "$ROOT_SECRET" \
    --from-file=password=<(openssl rand -hex 12 | tr -d '\n') >/dev/null
fi

# ---- 运维用户 sr_ops 的密码 Secret（CN 挂载它，要在 CN 启动前存在；用户本身在 FE 就绪后创建）----
[[ "${RENDER_ONLY:-}" == 1 ]] || SECRET_ONLY=1 "$(dirname "$0")/sr-user.sh" ensure-ops

# 已部署时沿用当前 CN 数量，避免重新部署把扩容结果覆盖掉
cur="$(cn_replicas)"
replicas="${cur:-$CN_REPLICAS}"

MARKER_KEY=_starrocks_cluster_initialized
fe_guard=""
if [[ "${FE_META_GUARD:-true}" == true ]]; then
  # 注意缩进：拼进 starrocksFESpec 下面
  fe_guard="    initContainers:
      - name: meta-guard
        image: $(image_ref tools)
        # requests = limits：FE 的 Pod 才是 Guaranteed QoS（init 容器也算在内）
        resources: { requests: { cpu: 100m, memory: 128Mi }, limits: { cpu: 100m, memory: 128Mi } }
        command: [sh, -c]
        args:
          - |
            if ls /meta/bdb/*.jdb >/dev/null 2>&1; then echo 'meta present'; exit 0; fi
            # 只有 fe-0 会在找不到 Leader 时把自己初始化成新集群；其他 FE 元数据为空时只会作为 Follower 加入
            case \$HOSTNAME in *-0) ;; *) echo 'not fe-0: empty meta joins the leader as follower'; exit 0;; esac
            out=\$(aws s3api head-object --bucket ${S3_BUCKET} --key ${MARKER_KEY} 2>&1); rc=\$?
            if [ \$rc -eq 0 ]; then
              # 多 FE：别的 FE 是 Leader 时，fe-0 会作为 Follower 重新加入并从 Leader 同步，放行
              for t in \$(seq 1 36); do
                for i in \$(seq 1 $(( FE_REPLICAS - 1 ))); do
                  if curl -s --max-time 3 http://${SR_NAME}-fe-\$i.${SR_NAME}-fe-search.${NAMESPACE}.svc.cluster.local:8030/metrics \\
                      | grep -q '^node_info{type=\"is_master\"} 1'; then
                    echo \"fe-\$i is leader: empty fe-0 rejoins as follower\"; exit 0
                  fi
                done
                [ ${FE_REPLICAS} -gt 1 ] || break
                sleep 5
              done
              echo 'REFUSING TO START: cluster was initialized (s3://${S3_BUCKET}/${MARKER_KEY}) but FE meta is empty and no other FE is leader.'
              echo 'Restore metadata with scripts/restore-fe-meta.sh. To deliberately start a NEW cluster, empty the bucket first.'
              exit 1
            fi
            if echo \"\$out\" | grep -q -e 404 -e 'Not Found'; then echo 'fresh cluster, no marker: allow init'; exit 0; fi
            echo \"REFUSING TO START: cannot check marker: \$out\"; exit 1
        volumeMounts: [{ name: fe-meta, mountPath: /meta }]
"
fi

# ---- 日志外送 sidecar（srctl logging 先建好日志组和配置）----
log_sidecar() { # <fe|cn> <日志卷名> <日志目录>
  [[ "${LOG_SHIPPING:-false}" == true ]] || return 0
  kc get configmap "sr-fluentbit-$1" >/dev/null 2>&1 || die "configmap sr-fluentbit-$1 missing: run srctl logging first"
  cat <<SC
    sidecars:
      - name: log-shipper
        image: $(image_ref fluentbit)
        command: [/bin/sh, -c, 'printf "%s" "\$FB_CONF" > /tmp/fb.conf && printf "%s" "\$FB_PARSERS" > /tmp/parsers.conf && exec /fluent-bit/bin/fluent-bit -c /tmp/fb.conf']
        env:
          - { name: FB_CONF, valueFrom: { configMapKeyRef: { name: sr-fluentbit-$1, key: fluent-bit.conf } } }
          - { name: FB_PARSERS, valueFrom: { configMapKeyRef: { name: sr-fluentbit-$1, key: parsers.conf, optional: true } } }
        resources:
          requests: { cpu: 100m, memory: 128Mi }
          limits: { cpu: 100m, memory: 128Mi }
        volumeMounts: [{ name: $2, mountPath: $3 }]
SC
}
fe_logs="$(log_sidecar fe fe-log /opt/starrocks/fe/log)"
cn_logs="$(log_sidecar cn cn-log /opt/starrocks/cn/log)"
# 命令替换在子 shell 里，哈希要在这里重新算
loghash() { kc get configmap "sr-fluentbit-$1" -o jsonpath='{.data}' 2>/dev/null | sha256sum | cut -c1-16; }
[[ -n "$fe_logs" ]] && fe_logs="    annotations: { log-config-hash: \"$(loghash fe)\" }"$'\n'"$fe_logs"$'\n'

# ---- CN preStop 脚本（hooks/cn-prestop.sh）：以 ConfigMap 挂进 CN，脚本变了注解随之改变，CN 滚动更新 ----
cn_hook="$(sed -e "s/__WAIT__/${CN_PRESTOP_WAIT_PEERS_SECONDS:-90}/" -e "s/__DRAIN__/${CN_DRAIN_SECONDS:-15}/" "$ROOT_DIR/hooks/cn-prestop.sh")"
cn_hook_hash="$(printf '%s' "$cn_hook" | sha256sum | cut -c1-16)"
if [[ "${RENDER_ONLY:-}" != 1 ]]; then
  kc create configmap sr-cn-hooks --dry-run=client -o yaml --from-literal=prestop.sh="$cn_hook" | kubectl apply -f - >/dev/null
fi
cn_annot="    annotations: { prestop-hash: \"$cn_hook_hash\"${cn_logs:+, log-config-hash: \"$(loghash cn)\"} }"

# ---- MySQL 协议 TLS（srctl tls 先生成 Secret starrocks-fe-tls）----
# srctl config 持久化的参数（config.fe.conf / config.cn.conf），追加到 fe.conf / cn.conf 末尾
conf_extra() { [[ -f "$1" ]] || return 0
  awk -F= '/^[[:space:]]*(#|$)/{next} {k=$1; v=substr($0,index($0,"=")+1); gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v);
           if (k !~ /^[a-z][a-z0-9_.]*$/) { print "bad key in " FILENAME ": " k > "/dev/stderr"; exit 1 } printf "      %s = %s\n", k, v}' "$1"; }
fe_extra="$(conf_extra "${CONFIG%.env}.fe.conf")"; [[ -n "$fe_extra" ]] && fe_extra="      # srctl config
$fe_extra
"
cn_extra="$(conf_extra "${CONFIG%.env}.cn.conf")"; [[ -n "$cn_extra" ]] && cn_extra="      # srctl config
$cn_extra
"
fe_tls_conf=""; fe_tls_mount=""
if [[ "${FE_TLS:-false}" == true ]]; then
  tpw="$(kc get secret starrocks-fe-tls -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)" || true
  [[ -n "$tpw" ]] || die "secret starrocks-fe-tls missing: run srctl tls first"
  fe_tls_conf="      ssl_keystore_location = /opt/starrocks/fe/tls/keystore.p12
      ssl_keystore_password = ${tpw}
      ssl_key_password = ${tpw}
"
  fe_tls_mount="    secrets:
      - { name: starrocks-fe-tls, mountPath: /opt/starrocks/fe/tls }
"
fi

VALUES="$WORK_DIR/values.yaml"
cat >"$VALUES" <<EOF
operator:
  starrocksOperator:
    enabled: true
    image: { repository: $(image_repo operator), tag: "$(image_tag operator)" }
    resources:
      requests: { cpu: 200m, memory: 256Mi }
      limits: { cpu: 1, memory: 1Gi }
starrocks:
  initPassword:
    enabled: true
    passwordSecret: ${ROOT_SECRET}
    image: $(image_ref fe)
  timeZone: ${TIME_ZONE:-Asia/Shanghai}
  starrocksCluster:
    enabledBe: false
    enabledCn: true
  starrocksFESpec:
    replicas: ${FE_REPLICAS}
    image: { repository: $(image_repo fe), tag: "$(image_tag fe)" }
    serviceAccount: ${SA_NAME}
    nodeSelector: { starrocks/role: fe }
    # 一台节点一个 FE、一个可用区一个 FE。不用 podAntiAffinity：chart 的 initpwd Job 会继承 FE 的 affinity，
    # 运行期间会把一个 FE 挡在它所在的节点之外
    topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: topology.kubernetes.io/zone
        whenUnsatisfiable: DoNotSchedule
        labelSelector:
          matchLabels: { app.kubernetes.io/component: fe }
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: DoNotSchedule
        labelSelector:
          matchLabels: { app.kubernetes.io/component: fe }
    # 退出前先等 NLB / Service 把这个 FE 摘掉（新连接改去别的 FE），再优雅停止。
    # 不等的话，节点组升级时 NLB 还会把新连接发给正在退出的 FE（实测 1 次查询连接被重置）。
    lifecycle:
      preStop:
        exec:
          command: [/bin/bash, -c, "sleep ${FE_PRESTOP_SLEEP_SECONDS:-20}; /opt/starrocks/fe/bin/stop_fe.sh -g"]
    resources:
      requests: { cpu: ${FE_CPU_REQUEST}, memory: ${FE_MEM_REQUEST} }
      limits: { cpu: ${FE_CPU_LIMIT}, memory: ${FE_MEM_LIMIT} }
    storageSpec:
      name: fe
      storageClassName: gp3
      storageSize: ${FE_META_SIZE}
      logStorageSize: 20Gi
    config: |
      LOG_DIR = \${STARROCKS_HOME}/log
      DATE = "\$(date +%Y%m%d-%H%M%S)"
      JAVA_OPTS="-Dlog4j2.formatMsgNoLookups=true -Xmx${FE_HEAP} -XX:+UseG1GC -Xlog:gc*:\${LOG_DIR}/fe.gc.log.\$DATE:time"
      http_port = 8030
      rpc_port = 9020
      query_port = 9030
      edit_log_port = 9010
      mysql_service_nio_enabled = true
      sys_log_level = INFO
      min_graceful_exit_time_second = 25
      run_mode = shared_data
      cloud_native_meta_port = 6090
      # 存储卷在部署后用 SQL 创建（可开启分区前缀），不从配置文件加载
      enable_load_volume_from_conf = false
      lake_autovacuum_grace_period_minutes = ${LAKE_AUTOVACUUM_GRACE_MINUTES:-30}
      # compaction 超时（默认 86400 秒）。CN 所在可用区断网时，发给它的 compaction 子任务收不到回复，
      # 这个分区一直等到超时才重新 compaction；期间 compaction 分数上涨，超过 100 后导入被限速、超过 2000 被拒绝。
      # 实测断网时设 300 秒会按时 abort；生产取 1800（大分区的正常 compaction 要在这个时间内完成）
      lake_compaction_default_timeout_second = ${LAKE_COMPACTION_TIMEOUT_SECONDS:-1800}
${fe_extra}${fe_tls_conf}${fe_tls_mount}${fe_guard}${fe_logs}  starrocksCnSpec:
    replicas: ${replicas}
    image: { repository: $(image_repo cn), tag: "$(image_tag cn)" }
    serviceAccount: ${SA_NAME}
    nodeSelector: { starrocks/role: cn }
    tolerations:
      - { key: starrocks/role, operator: Equal, value: cn, effect: NoSchedule }
    affinity:
      podAntiAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          - topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels: { app.kubernetes.io/component: cn }
    resources:
      requests: { cpu: ${CN_CPU_REQUEST}, memory: ${CN_MEM_REQUEST} }
      limits: { cpu: ${CN_CPU_LIMIT}, memory: ${CN_MEM_LIMIT} }
    # 本地数据缓存放在节点盘上（hostPath），不用 EBS PVC：
    # CN 不绑定可用区、扩容不用等挂盘；缓存丢了只会变冷，数据在 S3 上
    hostPaths:
      - name: cn-storage
        mountPath: /opt/starrocks/cn/storage
        hostPath: { path: ${CN_CACHE_HOST_PATH}, type: DirectoryOrCreate }
      # 日志也放节点盘上：Pod 重建后还在，日志外送从上次的位置继续
      - name: cn-log
        mountPath: /opt/starrocks/cn/log
        hostPath: { path: ${CN_LOG_HOST_PATH:-/var/lib/starrocks/cn-log}, type: DirectoryOrCreate }
    # root 密码以文件挂载（Secret 更新后约 1 分钟内同步），preStop 用它而不是启动时的 MYSQL_PWD 环境变量，
    # 这样轮换 root 密码（srctl rotate-root-password）后不用重启 CN，CN 退出时也能从 FE 摘掉自己
    secrets:
      - { name: ${ROOT_SECRET}, mountPath: /opt/starrocks/cn/root-pw }
      # 运维用户 sr_ops 的密码（preStop 优先用它，见 hooks/cn-prestop.sh、scripts/sr-user.sh）
      - { name: sr-user-sr-ops, mountPath: /opt/starrocks/cn/ops-pw }
    terminationGracePeriodSeconds: 180
    configMaps:
      - { name: sr-cn-hooks, mountPath: /opt/starrocks/cn/hooks }
    # CN 退出前先从 FE 摘掉自己（等其他 CN 在每台 FE 上都存活），等在途查询结束再停，见 hooks/cn-prestop.sh。
    # 节点 drain、节点组升级、删除 Pod、滚动更新都会走这里；Pod 重新启动时 cn_entrypoint.sh 会自己重新注册。
    lifecycle:
      preStop:
        exec:
          command: [/bin/bash, /opt/starrocks/cn/hooks/prestop.sh]
    config: |
      sys_log_level = INFO
      thrift_port = 9060
      webserver_port = 8040
      heartbeat_service_port = 9050
      brpc_port = 8060
${cn_extra}${cn_annot}
${cn_logs}
EOF
# FE Proxy（nginx）：集群外 Stream Load 的入口，跟随 FE 的 307 重定向去 CN（见 setup-access.sh）
if (( ${FE_PROXY_REPLICAS:-0} > 0 )); then
  cat >>"$VALUES" <<EOF
  starrocksFeProxySpec:
    enabled: true
    replicas: ${FE_PROXY_REPLICAS}
    image: { repository: $(image_repo nginx), tag: "$(image_tag nginx)" }
    resources:
      requests: { cpu: 200m, memory: 256Mi }
      limits: { cpu: 1, memory: 512Mi }
    nodeSelector: { starrocks/role: fe }
EOF
fi

# RENDER_ONLY=1：只生成 values.yaml 并打印
[[ "${RENDER_ONLY:-}" == 1 ]] && { cat "$VALUES"; exit 0; }

log "helm upgrade --install $HELM_RELEASE (chart $OPERATOR_CHART_VERSION, StarRocks $STARROCKS_VERSION, CN=$replicas)"
helm repo add starrocks https://starrocks.github.io/starrocks-kubernetes-operator >/dev/null 2>&1 || true
helm repo update starrocks >/dev/null
helm upgrade --install "$HELM_RELEASE" starrocks/kube-starrocks \
  --version "$OPERATOR_CHART_VERSION" -n "$NAMESPACE" -f "$VALUES" --wait --timeout 10m

# ---- PodDisruptionBudget ----
# FE：节点组升级 / drain 时一次只驱逐一台，3 台 FE 始终保持多数派。
kc apply -f - >/dev/null <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: ${SR_NAME}-fe }
spec:
  maxUnavailable: 1
  selector: { matchLabels: { app.kubernetes.io/component: fe } }
---
# CN：drain 多台节点时也一次只走一台 CN（每台退出前会先从 FE 摘掉自己，见 preStop）。
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: ${SR_NAME}-cn }
spec:
  maxUnavailable: 1
  selector: { matchLabels: { app.kubernetes.io/component: cn } }
---
# FE Proxy：drain 时不让两个 nginx 同时走（chart 不支持给它加 preStop，NLB 摘除前的几秒内新连接仍可能被拒，客户端要重试）
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: ${SR_NAME}-fe-proxy }
spec:
  maxUnavailable: 1
  selector: { matchLabels: { app.kubernetes.io/component: fe-proxy } }
EOF

# ---- 等集群就绪 ----
t0=$(now)
log "waiting for StarRocksCluster $SR_NAME to be running"
until [[ "$(kc get starrockscluster "$SR_NAME" -o jsonpath='{.status.phase}' 2>/dev/null)" == "running" ]]; do
  (( $(now) - t0 > 1200 )) && { kc get pods -o wide; die "cluster not running after 20 min"; }
  sleep 10
done
until [[ "$(kc get job -l app.kubernetes.io/instance="$HELM_RELEASE" -o jsonpath='{.items[*].status.succeeded}' 2>/dev/null)" == *1* ]] \
      || sql "SELECT 1" -N >/dev/null 2>&1; do
  (( $(now) - t0 > 1500 )) && die "root password init job not finished"
  sleep 5
done
until [[ "$(alive_cn_count)" -ge "$replicas" ]]; do
  (( $(now) - t0 > 1500 )) && die "CN not alive"
  sleep 5
done
log "cluster running ($(( $(now) - t0 ))s after helm)"

# ---- S3 存储卷 ----
VOL=s3_volume
if sql "DESC STORAGE VOLUME $VOL" >/dev/null 2>&1; then
  log "storage volume $VOL exists"
else
  log "creating storage volume $VOL on s3://$S3_BUCKET"
  sql "CREATE STORAGE VOLUME $VOL TYPE = S3 LOCATIONS = ('s3://${S3_BUCKET}') PROPERTIES (
        'enabled' = 'true',
        'aws.s3.region' = '${AWS_REGION}',
        'aws.s3.endpoint' = 'https://s3.${AWS_REGION}.amazonaws.com',
        'aws.s3.use_aws_sdk_default_behavior' = 'true',
        'aws.s3.enable_partitioned_prefix' = '${S3_PARTITIONED_PREFIX}',
        'aws.s3.num_partitioned_prefix' = '${S3_NUM_PARTITIONED_PREFIX}')"
  sql "SET $VOL AS DEFAULT STORAGE VOLUME"
fi

"$(dirname "$0")/sr-user.sh" ensure-ops

if [[ "${FE_META_GUARD:-true}" == true ]]; then
  echo "initialized $(date -u +%FT%TZ) cluster=$CLUSTER_NAME" | aws s3 cp - "s3://${S3_BUCKET}/${MARKER_KEY}" --only-show-errors
  log "marker s3://${S3_BUCKET}/${MARKER_KEY} written (FE will refuse to start with empty meta from now on)"
fi

"$(dirname "$0")/status.sh"
