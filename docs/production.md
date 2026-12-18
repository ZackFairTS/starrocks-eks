# 生产部署

- [生产规格](#生产规格)
- [容量：多机型与容量预留](#容量多机型与容量预留)
- [可用区故障](#可用区故障)
- [镜像与网络：运行时不依赖公网](#镜像与网络运行时不依赖公网)
- [传输加密](#传输加密)
- [没有做、按需要加的](#没有做按需要加的)
- [上线检查清单](#上线检查清单)

## 生产规格

| | 测试（`config.env.example` 默认） | 生产（文件末尾的参考值） |
|---|---|---|
| FE | m6i.xlarge × 3 | r7i.8xlarge（32C/256G）× 3，每个 FE 容器 28C / 220Gi，`FE_HEAP=64g`，元数据 100G gp3 |
| CN | m6i.2xlarge × 2…8 | r7i.16xlarge（64C/512G）× 2…8，每个 CN 容器 60C / 470Gi，根盘 400G gp3 6000 IOPS / 500 MB/s |

从测试规格换到生产规格可以在线做：`srctl replace-fe-nodegroups r7i` → `srctl replace-cn-nodegroup <新名字>` → 改 `config.env` 的资源 → `srctl deploy`。

- **FE 3 台**。3.3 没有集群快照（Cluster Snapshot 从 3.4.2 开始提供，目前仍是 Beta），存算分离模式又不支持 BACKUP/RESTORE，FE 元数据一旦丢失，S3 上的数据就无法再访问。只用 1 台 FE 时，至少要定期备份元数据（`srctl backup`）。
- **每个可用区一个 FE 节点组**（`srctl create` 默认这样建：`fe-1a`、`fe-1c`、`fe-1d`）。FE 元数据卷是 EBS，绑定在可用区；节点组只含一个可用区的子网时，替换节点一定和卷在同一个可用区。一个节点组跨多个可用区时，替换节点可能落到别的可用区，FE Pod 就会一直挂不上卷。
- **CN 至少 2 台**。只有 1 台 CN 时，它一宕机查询就全部失败，立即扩容也要约 1 分钟才恢复；有 2 台时宕掉 1 台，读查询不受影响，写入约 20 秒失败。
- **FE / CN 都用 Guaranteed QoS**：requests 等于 limits（CPU、内存都一样，init 容器和日志 sidecar 也是），节点内存紧张时最后才被驱逐。CN 的内存上限按容器的 memory limit 自动计算（limit 470Gi 时 `SHOW COMPUTE NODES` 的 MemLimit 是 380.7GB），不用另配 `mem_limit`。`FE_HEAP` 留出至少 1/4 的容器内存给堆外和页缓存（16 万 tablet 时堆只用了约 3 GB，64g 绰绰有余）。
- **CN 缓存盘**：查询对缓存要求高时，可以改用带本地 NVMe 的机型（如 r6id.16xlarge），把 hostPath 指到 NVMe 上。
- **CN 镜像**压缩后约 1.9 GB，放在同区域私有 ECR（`srctl mirror-images`），新节点 1 分钟内能拉完。
- **自动扩缩（可选）**：Operator 支持 CN 的 HPA（`autoScalingPolicy`），但需要再装 Cluster Autoscaler 或 Karpenter 来补节点。故障场景用手动 `srctl scale` 更可控，原因见 [design.md](design.md#为什么不用-cluster-autoscaler--karpenter)。

## 容量：多机型与容量预留

故障时要在几分钟内扩到 8 台 CN，最怕开不出机器：同一机型在某个可用区临时没有容量，或者账号 vCPU 配额被其他业务占满。

- **多机型**：`CN_INSTANCE_TYPES=m6i.2xlarge,m6a.2xlarge,m5.2xlarge`（按优先级）。托管节点组会建 `prioritized` 策略的混合实例 ASG：优先开第一个机型，容量不足时依次尝试后面的。各机型的 CPU 和内存要一样，否则不同 CN 的处理能力不一样。生产可以用 `r7i.16xlarge,r6i.16xlarge,r7a.16xlarge`。托管节点组的机型创建后不能改，改机型用 `srctl replace-cn-nodegroup`。
- **容量预留（ODCR）**：按需容量预留建成 `open` 匹配后，同机型、同可用区新开的实例会自动用上它，节点组和启动模板都不用改（实例的 `CapacityReservationId` 有值）。预留按小时计费，不管有没有实例在用。
- **配额**：故障扩容要的是 On-Demand 标准实例的 vCPU 配额（`L-1216C47A`），整个账号整个区域共用。生产规格 3 台 FE + 8 台 CN 约需 608 vCPU，容量预留同样占用配额。其他业务占用多时故障扩容会开不出机器，要预留余量。

## 可用区故障

一个可用区断网（不是实例宕机）时：

| | 表现 |
|---|---|
| FE | 剩下 2 台在 40 秒内选出新 Leader（断网的是 Leader 时），之后正常 |
| 查询 | 第 1 分钟有少量失败（选主、连到断网可用区的连接超时），之后正常；NLB 的 DNS 自动去掉断网可用区的 IP |
| 写入 | 可能持续失败，直到卡住的 compaction 超时（见下） |
| autoheal | 不动作：同时多台节点 NotReady，判断为网络问题，只发通知（这时换节点也没用） |
| 网络恢复后 | 十几秒节点 Ready、CN 重新存活，1–2 分钟 3 台 FE 全部 Alive |

**写入为什么会失败**：断网的瞬间，FE 发给那个可用区 CN 的 compaction 子任务收不到回复（包被丢弃，连接不会被拒绝）。这个分区的 compaction 一直等着，compaction 分数不断上涨，超过 100 后 FE 对这个表的导入限速（`commit rate exceeded`），客户端超时。3.3 的 compaction 超时默认是 24 小时（`lake_compaction_default_timeout_second=86400`），`CANCEL COMPACTION` 对这种卡住的任务无效，把这台 CN `DROP` 掉也无效。

**对策**（已经做进方案）：

- `LAKE_COMPACTION_TIMEOUT_SECONDS=1800`：卡住的 compaction 30 分钟后超时（`timeout by txn manager`），重新调度。取 1800 是给大分区的正常 compaction 留时间。
- 告警 `compaction-score-high`（分数连续 5 分钟 > 100），`srctl doctor` 列出卡住的 compaction。
- 写入方要能重试，超时设到分钟级（Flink connector 默认会重试）。
- 一个可用区长时间（超过 30 分钟）回不来时：`srctl scale` 在其他可用区补足 CN。FE 剩 2 台仍是多数派，不用处理，但这时再坏一台就不能写了，尽快恢复。
- **不要手动 DROP 一台只是暂时不可达的 CN**：网络恢复后它不会自己重新注册，要删掉它的 Pod 让它重启（`kubectl -n starrocks delete pod <cn>`；`srctl doctor` 会提示 CN 存活数少于期望）。

## 镜像与网络：运行时不依赖公网

**镜像**：`srctl mirror-images` 用 skopeo 把 FE、CN、Operator、FE Proxy（nginx）、Load Balancer Controller、Fluent Bit 同步到本账号的 ECR（仓库前缀 `ECR_PREFIX`，标签不可变、推送时扫描），再构建运维工具镜像 `sr-tools`，结果写进 `images.lock`（名字、ECR 路径、digest、来源）。`srctl deploy` 和各个 `setup-*` 脚本只从 `images.lock` 取镜像，引用形式是 `仓库:标签@sha256:…`：同一个标签被人重新推送也不会拉到别的内容；`images.lock` 里没有的镜像直接报错，不会悄悄回落到公网。换版本：改 `config.env` 里的版本号 → `srctl mirror-images` → `srctl deploy`。

镜像漏洞：ECR 基础扫描显示官方镜像有大量 CRITICAL / HIGH（2026-12：fe-ubuntu 3.3.20 有 69 个 CRITICAL、474 个 HIGH，cn-ubuntu 77 / 494，3.3.22 相近；nginx 1.24.0 有 17 个 CRITICAL），大部分在基础系统包里。对安全有要求时，用官方镜像作基础镜像升级系统包后自己构建，或者等官方更新。上线前看一遍 ECR 的扫描结果。

**VPC 端点**（`srctl endpoints`）：在私有子网建 9 个接口端点（`ecr.api`、`ecr.dkr`、`sts`、`ec2`、`autoscaling`、`elasticloadbalancing`、`logs`、`monitoring`、`sns`），打开私有 DNS；ECR 的镜像层和表数据走 S3 网关端点（脚本会检查它关联了私有子网的路由表）。节点加入集群、拉镜像、IRSA 换凭证、autoheal 换实例、Load Balancer Controller 注册目标、送日志、发指标和告警都不经过 NAT。NAT 或公网出问题时，FE/CN 照样能重启、替换节点、自愈、告警、送日志。

注意 S3 网关端点不支持跨区域请求：从别的区域的桶复制数据要经过管理机。

## 传输加密

| 链路 | 现状 |
|---|---|
| 客户端 → NLB 的 HTTP（FE 8030、Stream Load 8080） | `ACCESS_TLS=true` 时 NLB 多一个 8443 TLS 监听（ACM 证书，TLS 1.3），终止在 NLB，再明文转发给 FE / FE Proxy；`ACCESS_PLAIN_HTTP=false` 去掉明文的 8030 / 8080。用法见 [operations.md](operations.md#集群外访问) |
| 客户端 → FE 9030（MySQL 协议） | **不可用**：官方 3.3.20 镜像缺 `fe/lib/starrocks-ssl-1.0.jar`，配了 `ssl_keystore_location` 后 FE 日志报 `can not found jar file at /opt/starrocks/fe/lib/starrocks-ssl-1.0.jar`，TLS 不生效，所以 `FE_TLS=false`。要加密只能走 VPC 内网 + 安全组限制来源，或自己构建带这个 jar 的镜像 |
| NLB → Pod、FE ↔ CN、CN → S3 | VPC 内网；S3 走 HTTPS |

`srctl tls` 用的是自签的私有 CA。生产建议换成 ACM Private CA 或公司内部 CA 签发的证书。

## 没有做、按需要加的

- MySQL 协议（9030）的 TLS：见上。
- FE 元数据备份跨区域 / 跨账号复制：默认备份和数据在同一个桶，`BACKUP_S3_URI` 可以指到别的桶。
- 镜像漏洞：需要自己构建或等官方更新。
- NAT 网关的高可用：集群运行时不依赖 NAT，它只影响访问公网的业务和管理机同步镜像。
- 按负载自动扩缩 CN。

## 上线检查清单

部署（按顺序，每一步都可以重复执行）：

1. `cp config.env.example config.env`，填 VPC、3 个可用区的私有子网；按上面的生产规格改 FE / CN 机型和资源；确认 vCPU 配额。
2. `srctl mirror-images` → 检查 ECR 扫描结果 → `srctl create` → `srctl endpoints` → `srctl logging` → `srctl deploy`。
3. `srctl autoheal on`、`srctl alarms`，在 SNS 主题 `<集群>-alerts` 上订阅值班邮箱或聊天机器人，**确认收到测试消息**。
4. `srctl backup-cron on`，`srctl backup-cron run` 跑一次，确认 `_fe_meta_backup/` 下有新备份；按需要配跨区域复制。
5. `srctl workload`；为每个应用建独立用户并授最小权限（`srctl user create`），加进 `bi_role` / `etl_role`。
6. `srctl tls`、`srctl access on`；客户端拿到 `ca.crt` 后切到 8443，然后 `ACCESS_PLAIN_HTTP=false` + `srctl access on` 关掉明文 HTTP。
7. `srctl api-endpoint`（`EKS_PUBLIC_ACCESS_CIDRS=none`），之后只能从 VPC 内操作集群。
8. `srctl doctor` 退出码 0，`srctl smoke` 通过。

上线前演练（生产账号里至少做一次，记下实际耗时）：

- [ ] 删除一个 CN Pod、drain 一台 CN 节点：查询 0 失败
- [ ] 删除 FE Leader Pod：查询 0 失败，写入只在选主的几秒失败，写入方能重试
- [ ] `srctl scale 8` 再 `srctl scale 2`：确认配额和机型容量够
- [ ] `srctl restore-cluster --latest` 在一套演练集群上恢复（不要在生产集群上做），确认业务表行数
- [ ] `srctl rotate-root-password`
- [ ] 告警：停掉 sr-monitor 5 分钟，确认 `monitor-down` 发到值班渠道

日常：

- 每次改 `config.env` 后 `srctl deploy`；想先看生成的 values，用 `RENDER_ONLY=1 scripts/02-deploy-starrocks.sh`。
- 改参数用 `srctl config set`，不要直接 `ADMIN SET FRONTEND CONFIG`（重启会丢）。
- 应用用户用 `srctl user create`，每个应用一个，最小权限。
- 升级顺序：Operator → StarRocks 补丁版本（`srctl upgrade-starrocks`）→ EKS（一次一个小版本）。
- 写入方（Flink、Stream Load 客户端）都要能重试，超时设到分钟级。
