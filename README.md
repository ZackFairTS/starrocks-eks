# StarRocks 存算分离集群：EKS + 官方 Operator

在 AWS EKS 上用 StarRocks 官方 Kubernetes Operator（`kube-starrocks` Helm chart）部署存算分离（shared-data）集群，并用一个命令行工具 `srctl` 完成日常运维：

- 数据在 S3，计算节点 CN 无状态，一条命令扩到 N 台、再缩回来，查询不中断；
- 坏节点自动替换，FE 元数据定时备份到 S3，元数据全丢时能整体恢复；
- StarRocks、Operator、EKS、节点 AMI 都能在线升级；
- 参数、用户、查询、存储用量的管理和体检（`srctl doctor`）；
- 日志、告警、Prometheus、NLB 等组件都可以单独打开和关掉。

## 架构

```
                         ┌──────────────── EKS（3 个可用区的私有子网）─────────────────┐
 MySQL 客户端 ─► 内网 NLB <集群>-fe    :9030/:8030/:8443(TLS) ─► FE × 3            │
 Stream Load ─► 内网 NLB <集群>-proxy  :8080/:8443(TLS) ─► FE Proxy ─► FE ─307─► CN     │
                         │  节点组 fe-1a / fe-1c / fe-1d：每个可用区 1 台 FE            │
                         │    └─ 元数据：gp3 EBS PVC（和节点同一可用区）                │
                         │  节点组 cn-*：CN × 1…N，多机型，跨 3 个可用区                │
                         │    └─ 本地缓存和日志：节点根盘 hostPath                       │
                         │  每个 FE/CN Pod：Fluent Bit sidecar ─► CloudWatch Logs        │
                         │  sr-autoheal：坏节点自动替换    sr-monitor：指标 ─► CloudWatch 告警 ─► SNS │
                         │  CronJob sr-fe-meta-backup：每 4 小时元数据备份 ─► S3          │
                         └──────┬──────────────────────────┬──────────────────────────┘
                                │ IRSA（只能访问本集群的桶）  │ VPC 端点（不经 NAT）
                        S3 桶（表数据 + 元数据备份）     私有 ECR（全部镜像，按 digest 固定）、STS、EC2、ASG、ELB、日志、指标、SNS
```

为什么这样设计（CN 缓存用 hostPath、S3 权限用 IRSA、每个可用区一个 FE 节点组、不用 Karpenter 等）见 [docs/design.md](docs/design.md)。

| 组件 | 默认版本 |
|---|---|
| StarRocks | 3.3.20，镜像 `starrocks/fe-ubuntu`、`starrocks/cn-ubuntu`（3.3.20 ↔ 3.3.22 升级和回退测过） |
| Operator / Helm chart | 1.11.8 |
| Kubernetes | 1.36（AL2023 节点 AMI） |
| AWS Load Balancer Controller | 3.8.0（只在 `srctl access on` 时安装） |
| Fluent Bit | aws-for-fluent-bit 3.5.13 |
| 运维工具镜像 sr-tools | aws-cli 2.44.2 + kubectl 1.35.12 + mysql 客户端（`images/sr-tools`） |

## 前置条件

- 管理机上的工具：`aws` CLI v2、`eksctl`、`kubectl`、`helm` 3、`docker`（同步镜像时需要公网）、`openssl`。
- 一个已有 VPC，**3 个可用区的私有子网**（3 台 FE 各占一个可用区），私有子网的路由表关联了 S3 网关端点。子网不需要打 Kubernetes 标签。
- 足够的 On-Demand 标准实例 vCPU 配额（`L-1216C47A`，整个账号整个区域共用）。默认的测试规格很小；生产规格 3 台 FE + 8 台 CN 约需 608 vCPU。

## 快速开始

所有操作都通过 `./srctl` 执行，参数都在 `config.env` 里。每一步都可以重复执行。

| # | 命令 | 做什么 | 耗时 | 怎么确认成功 |
|---|---|---|---|---|
| 1 | `cp config.env.example config.env` | 填 `VPC_ID`、3 个私有子网；默认是小机型测试规格，生产规格见文件末尾和 [docs/production.md](docs/production.md) | — | — |
| 2 | `./srctl mirror-images` | 所有镜像同步到本账号私有 ECR，写 `images.lock` | 取决于网络 | `images.lock` 里每个镜像都有 digest |
| 3 | `./srctl create` | S3 桶、EKS、节点组、IRSA、EBS CSI、metrics-server | 约 20 分钟 | `./srctl status` 列出 FE、CN 节点 |
| 4 | `./srctl endpoints` | VPC 接口端点：节点不经 NAT 拉镜像、调 AWS API | 几分钟 | 打印 `all endpoints available` |
| 5 | `./srctl logging` | 日志组和权限（之后 deploy 会加日志 sidecar；不需要日志可跳过） | 1 分钟内 | — |
| 6 | `./srctl deploy` | Operator、FE/CN、默认 S3 存储卷、运维用户 `sr_ops` | 约 3 分钟 | 等到集群 running、CN 全部 Alive 才返回，打印 `cluster running` |
| 7 | `./srctl smoke` | 冒烟测试：建表、写入、校验结果、确认数据写进 S3 | 1 分钟内 | 打印 `sum(id) OK`，退出码 0 |

到这里集群就能用了。生产环境再打开下面这些（顺序有关的已按顺序列出）：

```bash
./srctl autoheal on       # 坏节点自动替换
./srctl alarms            # sr-monitor + CloudWatch 告警到 SNS（自己在 SNS 主题上加订阅）
./srctl backup-cron on    # FE 元数据每 4 小时备份到 S3（生产必须开）
./srctl workload          # 查询超时、资源组
./srctl tls               # NLB 8443 TLS 证书（ACCESS_TLS=true 时必须在 access 之前）
./srctl access on         # 内网 NLB：查询 9030、Stream Load 8080
./srctl api-endpoint      # EKS API 私有端点；按配置限制或关闭公网端点
./srctl doctor            # 退出码 0 表示一切正常
```

完整的上线步骤和上线前演练清单见 [docs/production.md](docs/production.md#上线检查清单)。

**连接集群**（root 密码只保存在 K8s Secret 里）：

```bash
export KUBECONFIG=.work/<集群>/kubeconfig      # 每个集群一个 kubeconfig，srctl 不看 ~/.kube/config
kubectl -n starrocks get secret starrocks-root-password -o jsonpath='{.data.password}' | base64 -d
mysql -h "$(kubectl -n starrocks get svc <集群>-fe -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')" -P 9030 -uroot -p
# 没开 srctl access 时：kubectl -n starrocks port-forward svc/kube-starrocks-fe-service 9030:9030
```

应用不要用 root，用 `srctl user create` 给每个应用建一个只能访问自己库的用户。

## 日常运维

```bash
./srctl status                         # 节点、Pod、FE/CN 登记情况，各组件是否开启
./srctl doctor                         # 体检：逐项检查，每个问题后面给出该执行的命令
./srctl scale 8                        # CN 扩到 8 台，等到全部 Alive 才返回；scale 2 缩回（平时至少 2 台）

./srctl queries                        # 所有 FE 上正在执行的查询；kill / kill-user 终止
./srctl queries slow --hours 24        # 慢查询；top 按语句汇总，errors 看失败查询（要开日志外送）
./srctl config set fe qe_slow_log_ms=3000   # 所有 FE 在线生效并持久化；config check 查漂移
./srctl user create bi --read sales    # 应用用户，密码随机生成，只存在 K8s Secret 里
./srctl storage                        # 库/表数据量 vs S3 桶用量
./srctl rotate-root-password           # 轮换 root 和 sr_ops 密码，不重启 Pod

./srctl upgrade-starrocks 3.3.22       # StarRocks 升级：体检 → 镜像 → 元数据备份 → 滚动 → 核对版本；--rollback 回退
./srctl upgrade-eks 1.37               # EKS 升级：控制面 → 插件 → 节点组
./srctl upgrade-nodes all              # 节点组滚动升级 AMI
./srctl replace-cn-nodegroup cn-c      # 换 CN 机型：蓝绿替换
./srctl replace-fe-nodegroups r7i      # 换 FE 机型：一个可用区一个可用区替换

./srctl destroy                        # 删除集群、告警、SNS、证书；桶和日志组保留，加 --delete-bucket 一起删
./srctl help                           # 全部命令
```

用别的配置文件时加 `-c`：`./srctl -c prod.env status`。每条命令的细节见 [docs/operations.md](docs/operations.md)。改了 `config.env` 后重跑 `srctl deploy`（会滚动重启）；想先看生成的 values，用 `RENDER_ONLY=1 scripts/02-deploy-starrocks.sh`。

## 组件：核心和可选

只有 `srctl create` + `srctl deploy`（EKS、FE/CN、S3 存储卷、CN preStop、PDB、运维用户）是必需的。其余组件都可以单独打开和关掉，关掉时删除它创建的所有东西，StarRocks 照常运行。`srctl status` 最后一段列出每个组件是否开启。

| 组件 | 打开 | 关掉 | 关掉时保留 |
|---|---|---|---|
| 日志外送（Fluent Bit → CloudWatch Logs） | `srctl logging`，`LOG_SHIPPING=true`，`srctl deploy` | `LOG_SHIPPING=false`，`srctl deploy`，`srctl logging off` | 日志组（`--delete-logs` 才删） |
| CloudWatch 告警 | `srctl alarms` | `srctl alarms off` | SNS 主题（destroy 时删） |
| 接入已有 Prometheus | `PROM_SOURCE=<CIDR\|sg-id> srctl monitoring` | `srctl monitoring off` | Prometheus 那边的抓取配置 |
| 自动修复 autoheal | `srctl autoheal on` | `srctl autoheal off` | — |
| 元数据定时备份 | `srctl backup-cron on` | `srctl backup-cron off` | S3 上已有的备份 |
| 内网 NLB | `srctl access on` | `srctl access off`（`--uninstall` 连 Load Balancer Controller 一起删） | — |
| FE Proxy（集群外 Stream Load） | `FE_PROXY_REPLICAS=2`，`srctl deploy`，`srctl access on` | `FE_PROXY_REPLICAS=0`，`srctl deploy`，`srctl access on` | — |
| NLB 的 TLS | `srctl tls`，`ACCESS_TLS=true`，`srctl access on` | `ACCESS_TLS=false`，`srctl access on` | ACM 证书（destroy 时删） |
| VPC 接口端点 | `srctl endpoints` | `srctl endpoints off` | — |
| 私有 ECR 镜像 | `srctl mirror-images`，`IMAGE_SOURCE=ecr` | `IMAGE_SOURCE=public`，`srctl deploy` | ECR 仓库（多个集群共用） |
| 查询超时、资源组 | `srctl workload` | 用 SQL 改回（`DROP RESOURCE GROUP`、`SET GLOBAL query_timeout`） | — |

- 依赖关系：`srctl queries slow / top / errors` 要开日志外送；`upgrade-starrocks` 要开定时备份（不开时加 `--skip-backup`）；集群外 Stream Load 要 FE Proxy 和 NLB。
- `srctl doctor` 对 `DOCTOR_EXPECT` 里的组件（默认 `autoheal backup alarms`）没开时报警告。不需要某个组件时把它从这里去掉，doctor 才会返回 0。
- 告警发到哪里：`ALERT_SNS_TOPIC` 为空时用 `<集群>-alerts`；填名字就用那个主题（不存在就建）；`none` 只建告警、不发通知。
- 两套监控可以只用一种，也可以都用，见 [docs/monitoring.md](docs/monitoring.md)。

## 出了问题

**先跑 `./srctl doctor`。** 它只读不改，按「Kubernetes → 节点 → FE → CN → StarRocks 内部状态 → 保护与备份」逐项检查，每个问题后面给出该执行的命令。退出码 0 正常、1 有警告、2 有故障，可以接进巡检脚本。

| 现象（告警或 doctor 提示） | 自动处理 | 人要做什么 |
|---|---|---|
| CN / FE 节点 NotReady（宕机、kubelet 卡死、网络隔离） | autoheal 30 秒后让 ASG 替换实例，清理卷挂载和卡住的 Pod；FE 在同一可用区替换，元数据卷原样挂回 | 一般不用做 |
| CN 全部不可用，或要承接全量负载 | autoheal 补回期望数量 | `srctl scale 8` |
| 节点被误 cordon、Pod 一直 Pending | 不自动 | `srctl recover` |
| 一条查询拖垮集群 | 不自动 | `srctl queries` → `srctl queries kill <fe>/<id>`；`srctl queries top` 看是否反复出现 |
| compaction 分数高、导入被限速 | 卡住的 compaction 30 分钟后超时重排 | 看 doctor 的 compaction 项；可用区故障时见 [docs/production.md](docs/production.md#可用区故障) |
| 参数漂移（重启后会丢） | 不自动 | `srctl config check`，再 `srctl deploy` |
| 坏了一台 FE 的元数据 | 不自动 | 删掉那台的 PVC 和 Pod，它以 Follower 身份重新同步 |
| 三台 FE 的元数据都没了 | 不自动 | `srctl restore-cluster --latest`，见 [docs/operations.md](docs/operations.md#fe-元数据备份与恢复) |
| 误删表或库 | 不自动 | `RECOVER TABLE / DATABASE`，见 [docs/operations.md](docs/operations.md#误删恢复) |

**写入方必须能重试。** FE Leader 切换、可用区故障时写入会失败几秒到几分钟，查询不受影响（数据见 [docs/test-results.md](docs/test-results.md)）。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/operations.md](docs/operations.md) | 扩缩容、自动修复、节点组升级与更换、集群外访问、TLS、元数据备份与恢复、误删恢复、升级、负载管理、StarRocks 管理（体检、参数、用户、查询、存储） |
| [docs/monitoring.md](docs/monitoring.md) | CloudWatch 日志和告警、接入已有的 Prometheus / Grafana / Alertmanager |
| [docs/production.md](docs/production.md) | 生产规格、容量和配额、可用区故障、镜像与网络、传输加密、上线检查清单 |
| [docs/design.md](docs/design.md) | 设计取舍和原因、代码目录 |
| [docs/test-results.md](docs/test-results.md) | 所有测试的方法和结果：扩缩容、故障、升级、恢复、生产规格 TPC-H |

改了脚本先跑 `dev/check.sh`（语法、shellcheck、`srctl help` 和命令分支一致）；`dev/check.sh --render` 再用当前配置渲染 values，跑 `helm template` 和 `kubectl --dry-run`。
