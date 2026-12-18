# 日志、告警、监控

两套监控可以只用一种，也可以都用：

- **CloudWatch**（`srctl logging` + `srctl alarms`）：不依赖任何外部系统，适合作为兜底。
- **接入已有的 Prometheus / Alertmanager / Grafana**（`srctl monitoring`）：方案只生成配置和权限，不自带监控系统。

日志和告警的去向是 CloudWatch Logs 和 SNS。要送到 OpenSearch、Loki 等，改 `logging/fluent-bit.conf.tpl` 的 `[OUTPUT]`；告警经 SNS 可以再转邮件、聊天机器人或 Lambda。

## 日志（CloudWatch Logs）

```bash
./srctl logging                  # 日志组和权限
# config.env 里 LOG_SHIPPING=true
./srctl deploy                   # 给 FE/CN 加 Fluent Bit sidecar（滚动重启）
```

关掉：`LOG_SHIPPING=false`，`srctl deploy`（去掉 sidecar），再 `srctl logging off`（日志组保留，`--delete-logs` 才删；sidecar 还在时 `logging off` 会拒绝执行）。

每个 FE / CN Pod 带一个 Fluent Bit sidecar（requests = limits = 100m / 128Mi），读日志目录里的文件送到 CloudWatch Logs。凭证用 FE/CN 同一个 IRSA 角色，只多了写这三个日志组的权限：

| 日志组 | 内容 | 保留 |
|---|---|---|
| `/starrocks/<集群>/fe` | `fe.log`、`fe.warn.log` | `LOG_RETENTION_DAYS`（30 天） |
| `/starrocks/<集群>/cn` | `cn.INFO`、`cn.WARNING` | 30 天 |
| `/starrocks/<集群>/audit` | `fe.audit.log`（每条查询的用户、来源、耗时、扫描量） | `AUDIT_LOG_RETENTION_DAYS`（180 天） |

- 日志流名是 `<Pod>/<文件>`。Java 异常堆栈、CN 的多行日志按时间戳开头合并成一条事件。
- CN 的日志目录在节点 hostPath（`CN_LOG_HOST_PATH`），FE 的在日志 PVC 上；读取进度存在日志目录里，Pod 重启后从上次的位置继续读（没有专门测过重复和遗漏）。
- 改日志配置后 Pod 注解里的配置哈希会变，`srctl deploy` 会滚动重启。
- 审计日志是 `srctl queries slow / top / errors` 的数据来源。

## 告警

```bash
./srctl alarms        # sr-monitor + CloudWatch 告警
./srctl alarms off    # 删除 Deployment、权限、IAM 角色和告警（SNS 主题保留）
```

集群内一个 `sr-monitor` Deployment（sr-tools 镜像，IRSA 只能往 `StarRocks/<集群>` 命名空间写指标）每 60 秒读 FE 的 `/metrics` 和 K8s API，写 CloudWatch 自定义指标。告警发到 SNS 主题 `<集群>-alerts`（订阅自己加，加完**确认收到测试消息**）；`ALERT_SNS_TOPIC` 可以换成已有主题，`none` 只建告警不发通知。

| 告警 | 条件 |
|---|---|
| `monitor-down` / `autoheal-down` | sr-monitor 或 autoheal 5 分钟没有心跳（缺数据算告警：监控自己挂了也能发现；autoheal 没部署时不建） |
| `no-fe-leader` | 2 分钟没有 FE Leader |
| `fe-not-alive` | 存活 FE 少于 `FE_REPLICAS` 超过 3 分钟 |
| `cn-all-down` / `cn-not-alive` | 没有存活的 CN 2 分钟 / 有登记的 CN 不存活 5 分钟 |
| `pod-restarts` / `pods-not-ready` | 5 分钟内有容器重启 / 有 Pod 连续 10 分钟未就绪 |
| `fe-heap-high` | Leader 堆使用率连续 10 分钟 > 90% |
| `fe-node-disk-high` / `cn-node-disk-high` | 节点根盘 > 85% / > 90% |
| `fe-meta-vol-high` / `fe-log-vol-high` | FE 元数据卷 > 70% / 日志卷 > 85% |
| `compaction-score-high` | 最大 compaction 分数连续 5 分钟 > 100（导入开始被限速） |
| `checkpoint-stuck` / `follower-lag` | Leader 30 分钟 `meta_log_count` > 150000 / Follower 回放落后 > 10000 条持续 5 分钟 |
| `query-error-rate-high` / `slow-queries` | 失败查询占比连续 5 分钟 > 5% / 连续 10 分钟每 5 分钟 ≥ 50 条慢查询 |
| `load-txn-failed` / `routine-load-paused` | 5 分钟内 ≥ 5 个导入事务失败 / 有 Routine Load 作业暂停 5 分钟 |
| `fe-meta-backup-missing` | 超过 2 个备份周期没有成功的元数据备份（`srctl backup-cron on` 时创建） |

告警名都带 `<集群>-` 前缀。查询数、失败数、导入失败数是所有 FE 的计数器之和（每台 FE 只统计自己接的连接）。autoheal 的每次动作也发到同一个 SNS 主题。

## 接入已有的 Prometheus / Grafana / Alertmanager

StarRocks 自己就暴露 Prometheus 格式的指标（FE `:8030/metrics`，CN `:8040/metrics`），不需要额外的 exporter。

```bash
PROM_SOURCE=10.0.0.10/32 ./srctl monitoring    # Prometheus 服务器的 IP（CIDR）或安全组 ID
./srctl monitoring off                         # 收回 token、ServiceAccount、安全组规则，删本地生成的文件
```

它做三件事：

1. 在 EKS 里建只读 ServiceAccount `prometheus-reader`（只能 list/watch starrocks 命名空间的 Pod），导出它的 token 和 CA。
2. 在集群安全组上放行 `PROM_SOURCE` 访问 8030、8040。
3. 建 SNS 主题 `<集群>-alerts`（不建订阅）。

生成的文件在 `.work/<集群>/monitoring/`：

| 文件 | 放到哪里 |
|---|---|
| `token`、`ca.crt` | Prometheus 机器上的 `/etc/prometheus/<集群>/`（`PROM_CRED_DIR` 可改），只给 Prometheus 进程读 |
| `prometheus-scrape.yml` | 合并进 `prometheus.yml` 的 `scrape_configs`。Prometheus 通过 EKS API 发现 FE/CN Pod，再直接抓 Pod IP（EKS 的 Pod IP 就是 VPC IP，Prometheus 要和集群同 VPC 或网络打通）。每条指标带 `cluster`、`role`（fe/cn）、`instance`（Pod 名）标签 |
| `starrocks-alerts.yml` | 放进 Prometheus 的 `rule_files` |
| `alertmanager-sns.yml` | 合并进 `alertmanager.yml`：`service="starrocks"` 的告警路由到 SNS。Alertmanager 用默认凭证链签名，权限见 `alertmanager-sns-policy.json`（只有对这一个主题的 `sns:Publish`）。换成邮件、Slack、企业微信、Webhook 时只改 receiver |
| `grafana-starrocks-overview.json` | Grafana → Dashboards → Import，数据源选你的 Prometheus |

Prometheus 访问不到 Pod 网络时，可以在集群里放一个 Prometheus Agent，用 `remote_write` 推给你的 Prometheus（需要开启 `--web.enable-remote-write-receiver`）。这种方式没有测过。

告警规则：

| 告警 | 条件 | 级别 |
|---|---|---|
| `StarRocksNoFELeader` | 没有任何 FE 报告自己是 Leader，持续 30 秒（FE 全挂或抓不到时也会触发） | critical |
| `StarRocksFETargetDown` | FE 指标抓不到 1 分钟 | critical |
| `StarRocksCNAllDown` | FE 里 Alive 的 CN 为 0，持续 30 秒 | critical |
| `StarRocksCNBelowRegistered` | 有登记的 CN 不可用，持续 2 分钟（缩容先 DROP，不会误报） | warning |
| `StarRocksCNTargetDown` | CN 指标抓不到 1 分钟 | warning |
| `StarRocksQueryErrorRateHigh` | 5 分钟查询失败率 > 5%（且 QPS > 0.2），持续 5 分钟 | warning |
| `StarRocksLoadTxnFailed` | 10 分钟内有导入事务失败 | warning |
| `StarRocksFEHeapHigh` | FE 堆内存 > 85%，持续 10 分钟 | warning |
| `StarRocksFECheckpointStuck` | 自上次 image 以来的元数据日志 > 15 万条，持续 30 分钟 | warning |

每条告警都带 `service=starrocks`、`cluster`、`severity` 标签，`annotations.action` 写明该执行的命令。FE Pod 重启约 20 秒就恢复，低于 30 秒阈值，不会告警。
