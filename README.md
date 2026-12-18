# StarRocks 存算分离集群：EKS + 官方 Operator 部署与 CN 快速扩缩容

在 AWS EKS 上用 StarRocks 官方 Kubernetes Operator（`kube-starrocks` Helm chart）部署存算分离（shared-data）集群：数据在 S3，计算节点 CN 无状态，故障或高峰时可以在几分钟内按需扩到 N 台，再缩回来。N 的上限由 `CN_MAX` 决定（默认 8，可以调大，见「扩缩容是怎么做的」），实际能开多少台取决于账号的 EC2 vCPU 配额、子网剩余 IP 和机型容量。

## 架构

```
                         ┌──────────────── EKS（3 个可用区的私有子网）─────────────────┐
 MySQL 客户端 ─► 内网 NLB <集群>-fe    :9030/:8030/:8443(TLS) ─► FE × 3            │
 Stream Load ─► 内网 NLB <集群>-proxy  :8080/:8443(TLS) ─► FE Proxy ─► FE ─307─► CN     │
                         │  节点组 fe-1a / fe-1c / fe-1d：每个可用区 1 台 FE            │
                         │    └─ 元数据：gp3 EBS PVC（和节点同一可用区）                │
                         │  节点组 cn-*：CN × 1…8，多机型，跨 3 个可用区                │
                         │    └─ 本地缓存和日志：节点根盘 hostPath                       │
                         │  每个 FE/CN Pod：Fluent Bit sidecar ─► CloudWatch Logs        │
                         │  sr-autoheal：坏节点自动替换    sr-monitor：指标 ─► CloudWatch 告警 ─► SNS │
                         │  CronJob sr-fe-meta-backup：每 4 小时元数据备份 ─► S3          │
                         └──────┬──────────────────────────┬──────────────────────────┘
                                │ IRSA（只能访问本集群的桶）  │ VPC 端点（不经 NAT）
                        S3 桶（表数据 + 元数据备份）     私有 ECR（全部镜像，按 digest 固定）、STS、EC2、ASG、ELB、日志、指标、SNS
```

- **存算分离**：存算分离模式下用 CN（Compute Node）代替 BE。CN 不保存数据，扩缩容不需要迁移数据。
- **CN 缓存放在节点本地盘（hostPath），不用 EBS PVC**：CN 不会被绑定在某个可用区，扩容时也不用等 EBS 挂载。缓存丢了只会让查询暂时变慢，数据本身都在 S3 上。
- **S3 权限用 IRSA**：FE 和 CN 使用 ServiceAccount `starrocks-s3`，绑定一个只能访问本集群桶的 IAM 角色。不需要 AK/SK，也不依赖节点角色。
- **S3 存储卷部署后用 SQL 创建**：这样可以打开 `aws.s3.enable_partitioned_prefix`，把对象打散到多个前缀下，避免 S3 按前缀限流。这个选项只能在创建存储卷时设置，并且要求 LOCATIONS 只写桶根，所以每个集群要用一个专用桶。
- **运行时不依赖公网**：所有镜像同步到本账号私有 ECR 并按 digest 固定（`images.lock`），AWS API 走 VPC 端点。NAT 或公网出问题时，FE/CN 照样能重启、替换节点、自愈、告警、送日志（实测见「镜像与网络」）。

## 版本

| 组件 | 默认 | 说明 |
|---|---|---|
| StarRocks | 3.3.20 | 镜像 `starrocks/fe-ubuntu`、`starrocks/cn-ubuntu`，同步到私有 ECR；3.3.20 ↔ 3.3.22 升级和回退都实测过 |
| Operator / Helm chart | 1.11.8 | 升降级 Operator 不会重启 FE/CN（实测 1.11.8 → 1.11.7 → 1.11.8） |
| Kubernetes | 1.36 | AL2023 节点 AMI；1.35 → 1.36 升级实测过（`srctl upgrade-eks`） |
| AWS Load Balancer Controller | 3.8.0 | 只在 `srctl access on` 时安装 |
| Fluent Bit | aws-for-fluent-bit 3.5.13 | 日志 sidecar（`srctl logging`） |
| 运维工具镜像 sr-tools | 1 | `images/sr-tools`：aws-cli 2.44.2 + kubectl 1.35.12 + mysql 客户端，autoheal / 监控 / 备份共用 |

## 前置条件

- 工具：`aws` CLI v2、`eksctl`、`kubectl`、`helm` 3、`docker`（同步镜像用，只在管理机上需要公网）、`openssl`
- 一个已有 VPC，**3 个可用区的私有子网**（3 台 FE 各占一个可用区），私有子网的路由表关联了 S3 网关端点。子网不需要打 Kubernetes 标签，NLB 用注解显式指定子网
- 账号的 On-Demand 标准 vCPU 配额足够：生产规格 3 台 FE + 8 台 CN 约需 608 vCPU。配额是整个账号、整个区域共用的（本测试账号是 1005），其他业务占用多时故障扩容会开不出机器，见「容量」

## 使用

第一次使用先复制配置：`cp config.env.example config.env`，填 VPC 和子网（`config.env` 不进 git）。

所有操作都通过一个入口 `./srctl` 执行，不需要记脚本名。参数都在 `config.env` 里（默认是小机型测试规格，文件末尾附有生产规格）；用别的配置文件时加 `-c`：`./srctl -c prod.env status`。

每个集群用自己的 kubeconfig（`.work/<集群>/kubeconfig`，第一次运行时自动生成），脚本不看 `~/.kube/config` 的 current-context，所以同时管几套集群不会打错。自己用 kubectl 时先 `export KUBECONFIG=.work/<集群>/kubeconfig`。

```bash
./srctl mirror-images     # 所有镜像同步到私有 ECR，写 images.lock（换版本后重跑）
./srctl create            # S3 桶 + EKS + 节点组 + IRSA + EBS CSI + metrics-server，约 20 分钟
./srctl endpoints         # VPC 接口端点：节点不经 NAT 拉镜像、调 AWS API
./srctl logging           # 日志组和权限（之后 deploy 会给 FE/CN 加日志 sidecar）
./srctl deploy            # Operator + FE/CN + 默认 S3 存储卷；改了 config.env 后重跑即升级
./srctl autoheal on       # 集群内自动修复（建议一直开着，见「自动修复」）
./srctl alarms            # 集群内监控 + CloudWatch 告警到 SNS
./srctl backup-cron on    # FE 元数据每 4 小时备份到 S3（生产必须开）
./srctl workload          # 查询超时、查询排队、资源组
./srctl tls               # 证书导入 ACM：NLB 8443 TLS（ACCESS_TLS=true 时必须在 access 之前；9030 的 TLS 见「传输加密」）
./srctl access on         # 内网 NLB：查询 9030、Stream Load 8080（见「集群外访问」）
./srctl api-endpoint      # EKS API 打开私有端点，按配置限制或关闭公网端点
./srctl smoke             # 冒烟测试

./srctl upgrade-eks 1.37            # EKS 升级：控制面 → 插件 → 节点组（见「升级」）
./srctl upgrade-nodes all           # 节点组滚动升级 AMI，查询不中断
./srctl replace-cn-nodegroup cn-c   # 换 CN 机型 / 多机型：蓝绿替换 CN 节点组
./srctl replace-fe-nodegroups r7i   # 换 FE 机型：蓝绿替换 FE 节点组，一个可用区一个可用区

./srctl doctor            # 体检：逐项检查，告诉你哪里有问题、该执行哪条命令
./srctl status            # 节点、Pod、FE/CN 登记情况
./srctl scale 8           # 扩到 8 台 CN（承接全量负载），等到 8 台都 Alive 才返回
./srctl scale 2           # 缩回平时的 2 台（1 台时滚动和节点故障会中断查询）

./srctl queries           # 正在执行的查询；slow / top / errors 查审计日志（见「StarRocks 管理」）
./srctl config set fe qe_slow_log_ms=3000   # 参数在线修改并持久化；config check 查漂移
./srctl user create bi --read sales         # 应用用户，密码只在 K8s Secret 里
./srctl storage           # 库/表数据量 vs S3 用量
./srctl upgrade-starrocks 3.3.22            # StarRocks 升级（--rollback 回退）

./srctl destroy           # 删除集群、告警、SNS、证书（桶和日志组保留；加 --delete-bucket 一起删）
./srctl help              # 全部命令
```

**出了问题先跑 `./srctl doctor`。** 它只读不改，按「Kubernetes → 节点 → FE → CN → 保护与备份」逐项检查，每个问题后面都给出该执行的命令。退出码 0 表示正常，1 表示有警告，2 表示有故障，可以接进巡检脚本。

| 现象（告警或 doctor 提示） | 自动处理 | 人要做什么 |
|---|---|---|
| CN / FE 节点 NotReady（宕机、kubelet 卡死、网络隔离） | autoheal 在 NotReady 30 秒后让 ASG 替换实例，并清理卷挂载和卡住的 Pod。FE 节点在同一可用区替换，元数据卷原样挂回 | 一般不用做；doctor 里看进度 |
| 要升级节点 AMI、改启动模板 | 不自动 | `srctl upgrade-nodes all`（CN 自己先摘除，FE 一次一台） |
| CN 全部不可用（`StarRocksCNAllDown`） | 同上，补回期望数量 | 需要承接全量负载时 `srctl scale 8` |
| 节点被误 cordon、Pod 一直 Pending | 不自动（会和节点组升级冲突） | `srctl recover` |
| FE 被启动保护拦截（元数据为空） | 不自动 | `srctl restore …` → `srctl check-tables --fix` → 恢复写入 |
| 单 FE 备份过期 | 不自动 | `srctl backup` |

连接集群（root 密码只保存在 K8s Secret 里）：

```bash
export KUBECONFIG=.work/<集群>/kubeconfig
kubectl -n starrocks get secret starrocks-root-password -o jsonpath='{.data.password}' | base64 -d
mysql -h "$(kubectl -n starrocks get svc <集群>-fe -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')" -P 9030 -uroot -p
# 没开 srctl access 时：kubectl -n starrocks port-forward svc/kube-starrocks-fe-service 9030:9030
```

应用不要用 root：用 `srctl user create <用户> --read/--write <库>` 给每个应用建只有自己库权限的用户（见「StarRocks 管理」）。

**改 root 密码用 `srctl rotate-root-password`**：生成新密码，`ALTER USER root`，更新 Secret，再等每个 CN 挂载的密码文件刷新（kubelet 同步约 1 分钟）。CN 退出前「从 FE 摘掉自己」读的是这个文件，不是启动时的环境变量，所以改密码后不用重启 Pod。实测：改完密码后依次删掉 2 个 CN Pod，两次 `DROP COMPUTE NODE` 都用新密码成功，探测 205 次查询、103 次写入全部成功。备份 CronJob 每次运行都从 Secret 读密码；sr-monitor 和 autoheal 只读 FE 的 HTTP 指标和 K8s API，不用密码。

## 组件：核心和可选

只有 `srctl create` + `srctl deploy`（EKS、FE/CN、S3 存储卷、CN preStop、PDB、运维用户）是必需的，其余组件都可以单独打开和关掉，关掉后 StarRocks 照常运行。`srctl status` 最后一段列出每个组件当前是否开启。

| 组件 | 打开 | 关掉（删掉它建的所有东西） | 关掉时保留 | 谁依赖它 |
|---|---|---|---|---|
| 日志外送（Fluent Bit → CloudWatch Logs） | `srctl logging`，`LOG_SHIPPING=true`，`srctl deploy` | `LOG_SHIPPING=false`，`srctl deploy`（去掉 sidecar，滚动重启），`srctl logging off` | 日志组（审计日志可能要留存；`--delete-logs` 才删） | `srctl queries slow / top / errors` |
| CloudWatch 告警（sr-monitor + 告警） | `srctl alarms` | `srctl alarms off`（Deployment、权限、IAM 角色、告警） | SNS 主题（上面有订阅；destroy 时删） | — |
| 接入已有 Prometheus | `PROM_SOURCE=<CIDR\|sg-id> srctl monitoring` | `srctl monitoring off`（只读账号和 token、安全组规则、本地生成的文件） | Prometheus 那边的抓取配置要自己删 | — |
| 自动修复 autoheal | `srctl autoheal on` | `srctl autoheal off`（Deployment、权限、IAM 角色、`autoheal-down` 告警） | — | — |
| 元数据定时备份 | `srctl backup-cron on` | `srctl backup-cron off`（CronJob、权限、IAM 角色、告警） | S3 上已有的备份 | `upgrade-starrocks`（不开时要 `--skip-backup`） |
| 内网 NLB | `srctl access on` | `srctl access off`；`--uninstall` 连 Load Balancer Controller、它的 IAM 角色和策略一起删 | — | 集群外客户端 |
| FE Proxy（集群外 Stream Load） | `FE_PROXY_REPLICAS=2`，`srctl deploy`，`srctl access on` | `FE_PROXY_REPLICAS=0`，`srctl deploy`，`srctl access on`（删掉它的 NLB） | — | 集群外 Stream Load |
| NLB 的 TLS | `srctl tls`，`ACCESS_TLS=true`，`srctl access on` | `ACCESS_TLS=false`，`srctl access on` | ACM 证书（destroy 时删） | — |
| VPC 接口端点 | `srctl endpoints` | `srctl endpoints off` | — | 不经 NAT 运行 |
| 私有 ECR 镜像 | `srctl mirror-images`，`IMAGE_SOURCE=ecr` | `IMAGE_SOURCE=public`，`srctl deploy` | ECR 仓库（多个集群共用） | — |
| 查询超时、资源组 | `srctl workload` | 用 SQL 改回（`DROP RESOURCE GROUP`、`SET GLOBAL query_timeout`） | — | — |

- `srctl doctor` 只对 `DOCTOR_EXPECT` 里列出的组件（默认 `autoheal backup alarms`，生产建议）在没开时警告，没列出的只报告开关状态。不要某个组件时从这里去掉，doctor 才会是退出码 0。
- 实测（12-18，临时集群，从 `config.env.example` 开始）：先只装核心（不外送日志、没有 FE Proxy）→ 冒烟通过；再把上表的组件全部打开 → 冒烟和 doctor 通过；再全部关掉 → 冒烟通过。比较「只装核心」和「全部关掉之后」的清单（K8s 对象、集群级 RBAC、IAM 角色和内联策略、告警、日志组、安全组规则、NLB、CloudFormation 栈、本地生成的 token）：只差 Helm 自己的两条发布记录，组件加进来的约 70 项全部删干净；最后 destroy 后没有任何遗留。共 58 分钟。这一轮修掉：`cn-not-alive` 是指标运算告警，按命名空间找不到它，destroy 漏删；`backup-cron off` 和 `alarms off` 在没有可删的对象时会中途退出；FE Proxy 关掉后它的 NLB 还在；autoheal 关掉后 `autoheal-down` 告警会一直响；destroy 后本地 kubeconfig 还指向已删除的集群。
- 告警发到哪里：`ALERT_SNS_TOPIC` 为空时用 `<集群>-alerts`；填名字就用那个主题（不存在就建）；`none` 只建告警不发通知。
- 日志和告警的去向是 CloudWatch Logs 和 SNS。要送到 OpenSearch、Loki 等，改 `logging/fluent-bit.conf.tpl` 的 `[OUTPUT]`；告警经 SNS 可以再转邮件、聊天机器人或 Lambda。
- 两种监控可以只用一种，也可以都用：CloudWatch 这套不依赖任何外部系统，Prometheus 这套接进已有的 Grafana / Alertmanager。

## 扩缩容是怎么做的

一台 CN 要跑起来，既要有机器，也要有 Pod，两者由不同的东西管：

- **ASG**（EC2 Auto Scaling Group）：CN 节点组（`CN_NODEGROUP`，默认 `cn`）底层的伸缩组。它的期望数决定有几台 EC2。
- **CR**（Custom Resource `StarRocksCluster`）：里面的 CN 副本数决定 Operator 把 StatefulSet 调成几个 Pod。

**能扩到多少台。** 上限是 config.env 的 `CN_MAX`（默认 8，按「平时 1–2 台、故障时扩到 8 台」的生产方案定的），StarRocks 和这套脚本都没有 8 台的限制。要扩到更多台时把 `CN_MAX` 改大，直接 `srctl scale N`：节点组的上限小于 N 时脚本会先把它调到 `CN_MAX`（实测把节点组上限压到 2 后 `scale 3`，9 秒调好上限，97 秒 3 台全部 Alive）。新集群在 `srctl create` 时就按 `CN_MAX` 建节点组。真正的限制在账号和网络：

- **EC2 vCPU 配额**（On-Demand 标准实例，`L-1216C47A`，整个账号整个区域共用）：生产机型 r7i.16xlarge 每台 64 vCPU，20 台 CN 就要 1280 vCPU，加上 FE。通常最先碰到，要提前申请。
- **子网 IP**：每台节点和每个 Pod 各占一个 VPC IP，3 个子网要留够。
- **机型容量**：单个可用区一次要很多台大机型时可能缺货，用多机型（`CN_INSTANCE_TYPES`）和容量预留（见「容量」）。
- 新节点开不出来时，`srctl scale` 超时前会打印 ASG 的失败原因（配额不够、机型缺货、子网没 IP），不用自己去翻 ASG 活动。
- FE 不用跟着改：3 台 FE 管几十台 CN 没有问题。实测只做到 8 台（生产规格 3 → 8 台 94 秒）。

只改 CR，Pod 没有机器可放，一直 Pending；只改 ASG，开出来的是空机器。所以 `srctl scale N`（`scripts/scale-cn.sh`）两个一起改，每一步都打印耗时，完整记录写到 `.work/<集群>/scale-*.log`。

**为什么不用 Cluster Autoscaler / Karpenter。** 它们的做法是只改 Pod 数，由 Autoscaler 自动补机器、回收空闲机器。扩容这样做没问题，问题在缩容：CN 必须按「先在 FE 里摘除 → 等在途查询 → 删 Pod → 关机器」的顺序下线，Autoscaler 不知道这个顺序。Autoscaler 按利用率回收节点，Karpenter 还会主动合并节点，都可能驱逐正在服务的 CN。实测不摘除直接删 Pod，21 个查询失败 3 个；ASG 自带的 AZRebalance 自己终止了唯一在服务的 CN，中断约 36 秒。本需求是故障时由人或告警触发、马上扩到 8 台，用脚本执行一条命令就有确定的结果和日志。代价是没有按负载自动扩缩。「先摘除」现在已经做进了 CN 的 preStop（见「节点组升级与更换」），所以以后要加 Karpenter 时，它驱逐 CN 也不会让查询失败（Karpenter 本身未测）。两种方式都要等 EC2 开机，扩容速度是否有差别没有实测。

**扩容**
1. 把 CN 节点组 ASG 的期望数调到 N，新 EC2 开始启动。
2. 同时把 StarRocksCluster 的 CN 副本数改成 N。新 Pod 处于 Pending 状态，等节点就绪后自动调度。
3. CN 启动后自己向 FE 注册。脚本等到 FE 的 `SHOW COMPUTE NODES` 里有 N 台 Alive 才返回。

**缩容**
1. 在 FE 里执行 `ALTER SYSTEM DROP COMPUTE NODE`，把编号 ≥ N 的 CN 摘掉，FE 不再给它们派新查询。然后等 `DRAIN_SECONDS`（默认 15 秒），让它们上面正在跑的查询结束。
   - 不能直接删 Pod：3.3 的 FE 不知道 CN 正在优雅退出，会继续往退出中的 CN 派查询。实测不摘除直接缩容，21 个查询里失败了 3 个。
   - CN 的 preStop 也会摘除自己，所以这一步是双保险；脚本显式做，是为了在删 Pod 前等完在途查询。
2. 把副本数改成 N。StatefulSet 从编号最大的 Pod 开始删，preStop 执行 `stop_cn.sh -g`，会等正在执行的查询片段跑完。
3. 只终止上面已经没有 CN Pod 的节点，并同步把 ASG 期望数减 1。脚本不会直接调小 ASG 期望数：那样 ASG 会按自己的策略挑实例终止，可能挑中正在服务的 CN。

CN 节点组的 ASG 已经暂停了 **AZRebalance**（`01-create-eks.sh` 创建时暂停，`scale-cn.sh` 每次运行也会再确认一遍）。实测缩容过程中，两个可用区的实例数一旦不均，ASG 会先多开一台、再终止一台，结果终止了唯一在服务的 CN。

Operator 不在运行时，`srctl scale` 会直接报错退出。原因是改 CR 不会生效，脚本会一直等下去。

### 实测耗时（m6i.2xlarge，东京区，Docker Hub 拉镜像）

| 操作 | 耗时 | 期间读 / 写 / 重查询失败数 |
|---|---|---|
| 扩容 1 → 8 | 76–91 秒（节点 Ready 37–45 秒，Pod Ready 64–81 秒） | 0 / 0 / 0 |
| 缩容 8 → 1 | 空闲时 79–85 秒，满负载时 114–128 秒 | 0 / 0 / 0 |
| 唯一的 CN 宕机后立即 `srctl scale 8` | 约 65 秒恢复查询，154 秒 8 台全部可用 | 宕机期间全部失败 |
| 唯一的 CN 宕机，不处理，等 ASG 自愈 | 约 198 秒恢复查询 | 宕机期间全部失败 |
| 2 台 CN 中宕 1 台 | 自动恢复，157 秒回到 2 台 | 读 0、写 8（集中在约 20 秒内） |

CN 镜像拉取中位数为 22 秒（40 次）。

## 自动修复：`srctl autoheal on`

autoheal 是集群里常驻的一个小 Pod（`deploy/sr-autoheal`，AWS CLI 镜像 + kubectl），每 15 秒检查一次，只做安全、幂等的动作：

1. **替换坏掉的 CN 节点。** 节点 NotReady 超过 30 秒（`AUTOHEAL_NOTREADY_SECONDS`），而 EC2 在 ASG 里还是 InService/Healthy，就把实例标记为 Unhealthy，ASG 立即终止它并启动替换实例。**节点数不变，不会多开机器。**
   为什么需要它：kubelet 卡死、主机网络隔离这类故障，EC2 状态检查发现不了，**ASG 永远不会自己替换**（实测故障 4 分钟后 ASG 仍报告 Healthy）。
2. **不等节点组的 drain。** EKS 托管节点组给终止实例挂了一个最长 30 分钟的钩子去 drain 节点，NotReady 的节点永远 drain 不完。autoheal 对这种节点直接完成生命周期动作，让实例马上终止（实测：不处理时 CN Pod 一直卡在旧节点上，新 CN 起不来）。
3. **清理残留。** 删除挂在已死实例上的 VolumeAttachment（否则 EBS 要 6 分钟才强制分离），强制删除已死节点上的 StarRocks Pod（否则要等 5 分钟驱逐，StatefulSet 才会在新节点上重建）。

保护措施：

- 同时 NotReady 超过 `AUTOHEAL_MAX_PARALLEL`（默认 1）台时只发通知不动作，因为这多半是网络或控制面的问题，替换节点只会扩大事故。
- 每台实例只标记一次，每小时最多替换 `AUTOHEAL_MAX_ACTIONS_PER_HOUR`（默认 3）次。
- **不做扩缩容，不做 uncordon**（会和节点组升级冲突）。
- **FE 节点也替换**（`AUTOHEAL_ROLES="cn fe"`），前提是每个可用区一个 FE 节点组：FE 的 EBS 卷绑定可用区，节点组只含一个可用区的子网时，替换节点一定在同一个可用区，卷原样挂回。FE 节点组跨可用区的旧部署要改回 `"cn"`（`srctl doctor` 会检查）。
- 权限：IRSA 角色 `<集群>-autoheal`，只有 Describe 类权限，以及本集群 ASG 上的 `SetInstanceHealth` / `CompleteLifecycleAction`（按 `eks:cluster-name` 标签限定）；K8s 权限只到 StarRocks 命名空间的 Pod 和集群的 VolumeAttachment。
- 每次动作都发到告警 SNS 主题，日志：`kubectl -n starrocks logs deploy/sr-autoheal`。`srctl autoheal dry-run` 只记录不执行，`srctl autoheal off` 关闭。

实测（唯一的 CN 所在主机网络被完全阻断，CN 进程和 EC2 都还在）：

| 时间点 | 事件 |
|---|---|
| 0 秒 | 主机网络阻断，查询开始失败 |
| +37 秒 | `StarRocksCNAllDown` 进入 pending；+64 秒 firing，Alertmanager 发到 SNS |
| +50 秒 | K8s 判定节点 NotReady |
| +91 秒 | autoheal 把实例标记为 Unhealthy；+111 秒替换实例 InService |
| +118 秒 | autoheal 完成终止钩子、强制删除旧节点上的 CN Pod |
| +125 秒 | 新节点 Ready |
| **+154 秒** | **查询恢复** |

不开 autoheal 时，这种故障不会自己恢复。

FE Leader 所在主机网络被完全阻断（3 FE，查询从集群里经 FE Service 每 2 秒发一次）：

| 时间点 | 事件 |
|---|---|
| 0 秒 | 主机网络阻断 |
| +11 秒 | 查询开始失败（其余 FE 还连着旧 Leader） |
| +37 秒 | 其余 FE 判定 Leader 失联，进入 UNKNOWN；+51 秒查询恢复 |
| +62 秒 | fe-1 当选新 Leader |
| +83 秒 | autoheal 把实例标记为 Unhealthy；+105 秒同一可用区的替换实例 InService |
| +230 秒 | 旧 Leader fe-2 在新节点上挂回原来的 EBS 卷，作为 Follower 重新加入 |

查询中断约 40 秒，主要是 BDB 判定 Leader 失联的心跳超时（`bdbje_heartbeat_timeout_second`，默认 30 秒）。调小能缩短中断，但 FE 长时间 GC 时可能误切换，没有改。

`srctl recover` 做第 3 步的清理，外加 uncordon：替换实例拿到和旧实例相同的私有 IP 时节点名相同，托管节点组对旧实例的 drain 会把新节点 cordon 掉（实测发生过）。它会 uncordon 那些 EC2 在 ASG 里处于 InService 的 StarRocks 节点，所以节点组升级期间不要运行。

## 节点组升级与更换

**问题。** EKS 托管节点组升级 AMI、改启动模板、缩容、AZ 再平衡时，都会 cordon 并 drain 节点，用 Kubernetes 的驱逐把 Pod 赶走。3.3 的 FE 不感知 CN 退出，会继续把新查询发给正在退出的 CN。实测不处理时 21 个查询失败 3 个。

**做法：让每个 Pod 自己处理好退出，而不是靠外部脚本。**

| 措施 | 作用 |
|---|---|
| CN preStop（`hooks/cn-prestop.sh`，以 ConfigMap 挂进 CN）：先确认其他 CN 在**每一台** FE 上都是 Alive（连续 2 次，最多等 `CN_PRESTOP_WAIT_PEERS_SECONDS`），再 `ALTER SYSTEM DROP COMPUTE NODE` 摘掉自己，等 `CN_DRAIN_SECONDS`（默认 15 秒）让在途查询结束，再 `stop_cn.sh -g` | 任何方式让 CN 退出都会先摘除：节点 drain、节点组升级、删 Pod、滚动更新。Pod 重新启动时会自己重新注册。只问一台 FE 不够：FE 和 CN 同时滚动时，Leader 已经看到新 CN 存活、Follower 晚 5 秒才回放到，期间经 Follower 的查询报「No alive backend」（实测 4 次失败）；改成逐台确认后，同时删除 FE（含 Leader）和 CN 三轮，查询 0 / 301 失败。每次的判断记在节点上的 `cn-log/prestop.log` |
| FE preStop：先等 `FE_PRESTOP_SLEEP_SECONDS`（默认 20 秒），再 `stop_fe.sh -g` | NLB 和 Service 先把这个 FE 摘掉，新连接改去别的 FE |
| PDB `kube-starrocks-fe` / `kube-starrocks-cn`：`maxUnavailable: 1` | drain 多台节点时，FE 和 CN 都一次只走一台，3 台 FE 始终保持多数派 |
| 每个可用区一个 FE 节点组 | FE 节点被替换时一定回到元数据卷所在的可用区 |

```bash
./srctl upgrade-nodes all                       # 升到当前 K8s 版本的最新 AMI
./srctl upgrade-nodes cn --release-version 1.35.11-20261210
./srctl upgrade-nodes all --launch-template-latest   # 改过节点组的启动模板后滚动到最新版本
./srctl replace-cn-nodegroup cn-c               # 换机型、多机型、子网等创建后改不了的设置
```

- `upgrade-nodes` 一次只升级一个节点组：先逐个升级 FE 节点组，Leader 所在的放到最后（只切换一次 Leader）；每个节点组升完，都等 FE 全部 Alive、Pod 全部 Ready 再继续；最后升级 CN。注意：版本没变时 EKS 直接返回成功，不会替换节点。
- `replace-cn-nodegroup` 是蓝绿替换：按当前 `config.env` 建新节点组（CN 期望数和现在一样，暂停 AZRebalance），等新节点 Ready 后逐台 drain 旧节点，每台都等 CN 全部 Alive 再走下一台，最后把 `CN_NODEGROUP` 写回 `config.env` 并删除旧节点组。

实测（2 台 CN，3 台 FE）：

| 操作 | 耗时 | 期间查询 / 写入失败 |
|---|---|---|
| CN 节点组蓝绿替换（单机型 → 3 机型，2 个可用区 → 3 个） | 605 秒 | 查询 0 / 299 |
| CN 节点组滚动升级（托管节点组，经 NLB 从集群外探测） | 877 秒 | 查询 0 / 888，写入 0 / 444 |
| FE 节点组 fe-1a 滚动升级（Follower） | 377 秒 | 查询 0 / 186（集群内探测） |
| FE 节点组 fe-1d 滚动升级（当时 FE 还没有 preStop 等待） | 314 秒 | 查询 1 / 316（连接被重置），写入 0 / 161 |
| 逐个删除 3 个 FE Pod（加了 preStop 等待以后） | 每台约 80 秒回到 3/3 | 查询 0 / 241，写入 4 / 121 |

最后一行的 4 次写入失败都发生在 Leader 退出的那一刻（每次 Leader 切换 2 次，Follower 退出 0 次）：新 Leader 选出要约 2.6 秒，这段时间里开启导入事务会失败。**查询不受影响，写入方必须能重试**：Flink 作业会从 checkpoint 自动恢复（见下面 MSF 复测），自己写的 Stream Load 客户端要加重试。

## 集群外访问：内网 NLB 与 Stream Load

```bash
./srctl access on     # 安装 AWS Load Balancer Controller（IRSA），建两个内网 NLB
```

| NLB | 端口 | 后端 | 用途 |
|---|---|---|---|
| `<集群>-fe` | 9030、8030 | FE Pod（IP 模式） | MySQL 协议查询、FE HTTP |
| `<集群>-proxy` | 8080 | FE Proxy（Operator 自带的 nginx，`FE_PROXY_REPLICAS=2`） | **Stream Load** |

- 只允许 `ACCESS_CIDRS` 访问（默认 VPC 网段）；健康检查走 FE 的 `/api/health`，NLB 只把流量发给真正就绪的 FE；命名空间开启了 Pod readiness gate，滚动重启时等 NLB 确认新 Pod 健康才继续。
- **为什么 Stream Load 要走 FE Proxy**：FE 收到 Stream Load 后返回 307，重定向到 CN 的集群内域名（`kube-starrocks-cn-0.kube-starrocks-cn-search.starrocks.svc.cluster.local:8040`），集群外解析不了。FE Proxy 在集群里跟随重定向，客户端只和 8080 打交道。事务型 Stream Load（`/api/transaction/begin|load|commit`）同样经过它。

实测（客户端在集群外、同 VPC）：

| 测试 | 结果 |
|---|---|
| Stream Load 直接发给 FE NLB 的 8030 | 失败：307 到 CN 内部域名，`Could not resolve host` |
| Stream Load 发给 FE Proxy NLB 的 8080 | 成功，1000 行 258 毫秒 |
| 事务型 Stream Load 经 FE Proxy（2 台 CN） | 6 / 6 成功，行数一致：同一事务的请求都到了同一台 CN |

**MSF 复测**（`msf-starrocks-launcher` 的 `flink-sql-launcher-1.20.3-1379ad01.jar`，Kafka → StarRocks 主键表，作业里 `jdbc-url` 指向 FE NLB 的 9030，`load-url` 指向 FE Proxy NLB 的 8080）：
- 10 分钟写入 29,980 个订单（每个订单先 created 后 paid），期间删除 FE Leader Pod 一次、删除一个 CN Pod 一次。
- 最终订单数 29,980、paid 29,940，和生成器计数完全一致。
- Leader 切换时 connector 开启事务收到 502，作业整体重启 1 次（`fullRestarts=1`），从 checkpoint 恢复，没有丢失也没有重复。删 CN 时没有任何失败。

**EKS API 端点**：`srctl api-endpoint` 打开私有端点，并在集群安全组放行 `EKS_API_CLIENT_CIDRS`（默认 VPC 网段）的 443。`EKS_PUBLIC_ACCESS_CIDRS` 设为网段时只允许这些网段访问公网端点，设为 `none` 时关闭公网端点（生产建议）。测试集群已关闭公网端点（约 2.5 分钟生效，期间和之后 VPC 内的 kubectl 不受影响）。之后 kubectl、eksctl、helm 都要在 VPC 内（或经对等连接 / VPN，并能解析 EKS 的私有 DNS）执行；要临时从外面操作，把 `EKS_PUBLIC_ACCESS_CIDRS` 设成自己的网段再跑一次。

## 监控：接入已有的 Prometheus / Grafana / 告警

StarRocks 自己就暴露 Prometheus 格式的指标（FE `:8030/metrics`，CN `:8040/metrics`），不需要额外的 exporter。方案不自带监控系统，而是生成一组文件，接入你已有的 Prometheus、Alertmanager 和 Grafana：

```bash
PROM_SOURCE=10.0.0.10/32 ./srctl monitoring    # Prometheus 服务器的 IP（CIDR）或安全组 ID
```

它会做三件事，可以重复运行：

1. 在 EKS 里建只读 ServiceAccount `prometheus-reader`（只能 list/watch starrocks 命名空间的 Pod），导出它的 token 和 CA。
2. 在集群安全组上放行 `PROM_SOURCE` 访问 8030、8040。
3. 建 SNS 主题 `<集群>-alerts`（不建订阅，订阅邮件、短信或聊天机器人由你决定）。

生成的文件在 `.work/<集群>/monitoring/`：

| 文件 | 放到哪里 |
|---|---|
| `token`、`ca.crt` | Prometheus 机器上的 `/etc/prometheus/<集群>/`（可用 `PROM_CRED_DIR` 改），只给 Prometheus 进程读 |
| `prometheus-scrape.yml` | 合并进 `prometheus.yml` 的 `scrape_configs`。Prometheus 通过 EKS API 发现 FE/CN Pod，再直接抓 Pod IP（EKS 的 Pod IP 就是 VPC IP，Prometheus 要和集群同 VPC 或网络打通）。每条指标带 `cluster`、`role`（fe/cn）、`instance`（Pod 名）标签 |
| `starrocks-alerts.yml` | 放进 Prometheus 的 `rule_files` |
| `alertmanager-sns.yml` | 合并进 `alertmanager.yml`：`service="starrocks"` 的告警路由到 SNS。Alertmanager 用默认凭证链签名，权限见 `alertmanager-sns-policy.json`（只有对这一个主题的 `sns:Publish`）。换成邮件、Slack、企业微信、Webhook 时只改 receiver |
| `grafana-starrocks-overview.json` | Grafana → Dashboards → Import，数据源选你的 Prometheus |

Prometheus 访问不到 Pod 网络时，可以在集群里放一个 Prometheus Agent，用 `remote_write` 推给你的 Prometheus（需要开启 `--web.enable-remote-write-receiver`）。这种方式没有实测。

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

每条告警都带 `service=starrocks`、`cluster`、`severity` 标签，`annotations.action` 写明该执行的命令。

实测（Prometheus 3.17、Alertmanager 0.35、Grafana 13.4 跑在集群外同 VPC 的一台机器上）：

- FE、CN 目标自动发现，看板 15 个面板都有数据。
- 3 次 CN 故障，每次 `StarRocksCNAllDown` 在故障后约 64 秒 firing，恢复后自动 resolved。
- SNS 主题共收到 8 条消息（Alertmanager 7 条，autoheal 1 条），0 条失败，用 SNS 的 `NumberOfMessagesPublished` 指标核对。
- 强杀唯一的 FE Pod：约 20 秒就恢复，低于 30 秒阈值，不告警（符合设计）。
- 让 FE 从 Prometheus 消失：72 秒后 `StarRocksNoFELeader` firing，82 秒发出 SNS。

## FE 元数据备份与恢复

3.3 存算分离没有 BACKUP/RESTORE，也没有集群快照（3.4.1+ 才有）。**FE 元数据丢了，S3 上的数据也读不回来**（S3 里的文件只有靠元数据才能对应到表）。3 台 FE 能扛住单台、单个可用区的故障，扛不住「三份一起坏」：误删命名空间 / PVC、误操作把元数据写坏、FE 升级出 bug。所以生产必须有一份集群外的元数据备份。

**定时备份（`srctl backup-cron on`，生产必须开）**：集群内 CronJob `sr-fe-meta-backup`，默认每 4 小时（`FE_BACKUP_CRON`，UTC）：
1. 找到 Leader，`ALTER SYSTEM CREATE IMAGE` 生成最新元数据镜像；
2. 把 Leader 的整个 meta 目录（image + BDB 日志）流式打包上传到 `s3://<桶>/_fe_meta_backup/<时间>/meta.tgz`，再写一份 `manifest.json`（镜像号、各 FE 的 journal、FE/CN 列表）；
3. 成功后发 CloudWatch 指标 `FEMetaBackupOK`；告警 `<集群>-fe-meta-backup-missing` 在超过 2 个周期没有成功备份时发到 SNS。

保留 `FE_BACKUP_RETENTION_DAYS`（默认 14）天，由桶生命周期规则删除。`srctl backup-cron run` 立即跑一次。备份和数据在同一个桶里：生产建议给 `_fe_meta_backup/` 再配跨区域复制，或把 `BACKUP_S3_URI` 指到另一个账号的桶。

**恢复整个 FE 集群（`srctl restore-cluster --latest`，也可以 `--s3 <uri>` / `--snapshot <id>`）**：只用在三台 FE 的元数据都没了的时候。坏了一台 FE 不要用它：删掉那台的 PVC 和 Pod，它会以 Follower 身份从 Leader 重新同步。

1. 暂停 Operator，**关闭所有访问入口**（FE Service、FE Proxy Service、两个 NLB 的 selector 改成匹配不到任何 Pod），停掉全部 FE，删除三台的元数据 PVC（旧 EBS 卷保留，最后打印出来）；
2. fe-0 的元数据卷换成备份（放在 fe-0 原来的可用区）；
3. fe.conf 临时加 `bdbje_reset_election_group = true`，只启动 fe-0：它把 BDB 复制组重置成只有自己，成为 Leader；
4. 去掉临时配置，从元数据里删掉另外两台 Follower，执行 `check-tables --fix`：**备份之后写过的表**用新 tablet 重建；
5. 打开访问入口、恢复 Operator，另外两台 FE 以空元数据作为 Follower 加入并同步。修复失败时入口保持关闭，处理完用 `srctl restore-cluster --reopen` 打开。

为什么要关入口、为什么要重建表：恢复后表的版本号回到备份时刻，但 S3 上还留着备份之后写入产生的、同样版本号的文件。新的写入会和它们撞号，**写入返回成功，数据却被静默丢弃**。实测（3.3.20）：第一次演练没关入口，恢复后一分钟内确认成功的 37 批写入全部丢失；而且写入把版本号推过遗留文件之后，检查就再也发现不了冲突。

实测（3 台 FE，元数据约 70 MB，压测程序全程不停地读写，模拟没人通知到的写入方）：

| | 结果 |
|---|---|
| 开始 → fe-0 作为 Leader 提供服务 | 124 秒（停 FE 34 秒、从 S3 解包 48 秒、启动 29 秒） |
| 开始 → 修复完冲突的表、打开访问入口 | 161 秒 |
| 开始 → 三台 FE 全部 Alive | 197 秒 |
| 备份之后、关闭入口之前确认成功的写入 | 26 批全部丢失（= RPO：距上次备份的时间） |
| **打开入口之后确认成功的写入** | **75 批，0 丢失** |
| 备份之前就存在的表 | 行数与备份时一致；备份之后新建的表不存在 |

注意：`lake_autovacuum_grace_period_minutes` 要大于「备份间隔 + 发现故障到恢复的时间」（默认配置是 4 小时备份、600 分钟），否则恢复旧备份后，备份引用的文件可能已经被 vacuum 删掉，`check-tables` 会把这些表列为无法恢复。

单 FE（`FE_REPLICAS=1`，只建议测试环境）还可以用 EBS 快照：`srctl backup` / `srctl restore --snapshot <id>`，DLM 定时快照见 `srctl backup-schedule`。

## 误删恢复

| 误操作 | 怎么恢复 | 实测 |
|---|---|---|
| `DROP TABLE t` | `RECOVER TABLE db.t`（回收站保留 `catalog_trash_expire_second`，默认 24 小时） | 10 万行恢复，行数一致 |
| 删表后又建了同名新表 | `ALTER TABLE db.t RENAME t_new`，再 `RECOVER TABLE db.t` | 直接 RECOVER 报 `already exists`；改名后恢复成功 |
| `DROP DATABASE db` | `RECOVER DATABASE db` | 3 张表全部恢复 |
| `DROP TABLE t FORCE`，或回收站已过期 | RECOVER 不了（`Unknown table`）。只能把 FE 元数据回滚到误删之前，再从 S3 找回文件 | 删除后几秒内，表的 17 个文件全部被删；开了版本控制时它们都留作旧版本 |

**S3 版本控制**（`S3_NONCURRENT_DAYS=3`，`srctl create` 时开启）：被删除或被覆盖的对象保留 3 天后才真正删除，同时清理过期的删除标记和 7 天未完成的分段上传。
- 作用：`DROP … FORCE`、回收站过期、误删桶里的对象之后，文件在这 3 天里还在。
- 完整找回的步骤：先用 FE 元数据备份把集群回滚到误删之前（见上一节；单 FE 演练过），再删掉这些对象的删除标记，最后运行 `srctl check-tables`。注意这是**整个集群回滚**，备份之后的其他写入也会丢失。3 FE 集群上没有做端到端演练。
- 代价：compaction 换下来的旧文件也会多保留 3 天，存储量会增加，增加多少取决于写入和 compaction 的量。

## 镜像与网络：运行时不依赖公网

**镜像**：`srctl mirror-images` 用 skopeo 把 FE、CN、Operator、FE Proxy（nginx）、Load Balancer Controller、Fluent Bit 同步到本账号的 ECR（仓库前缀 `ECR_PREFIX`，标签不可变、推送时扫描），再构建运维工具镜像 `sr-tools`，结果写进 `images.lock`（名字、ECR 路径、digest、来源）。`srctl deploy` 和各个 `setup-*` 脚本只从 `images.lock` 取镜像，引用形式是 `仓库:标签@sha256:…`：同一个标签被人重新推送也不会拉到别的内容；`images.lock` 里没有的镜像直接报错，不会悄悄回落到公网。换版本：改 `config.env` 里的版本号 → `srctl mirror-images` → `srctl deploy`。

ECR 基础扫描的结果（2026-12，供评估，不是本方案能修的）：fe-ubuntu 3.3.20 有 69 个 CRITICAL、474 个 HIGH，cn-ubuntu 77 / 494，3.3.22 基本相同（68 / 76 个 CRITICAL），nginx 1.24.0 有 17 个 CRITICAL。大部分在基础系统包里。对安全有要求时，用官方镜像作基础镜像升级系统包后自己构建，或者等官方更新。

**VPC 端点**（`srctl endpoints`）：在私有子网建 9 个接口端点，`ecr.api`、`ecr.dkr`、`sts`、`ec2`、`autoscaling`、`elasticloadbalancing`、`logs`、`monitoring`、`sns`，打开私有 DNS；ECR 的镜像层和表数据走 S3 网关端点（脚本会检查它关联了私有子网的路由表）。节点加入集群、拉镜像、IRSA 换凭证、autoheal 换实例、Load Balancer Controller 注册目标、送日志、发指标和告警都不经过 NAT。注意 S3 网关端点不支持跨区域请求：从别的区域的桶复制数据要经过管理机。

实测（断开 NAT）：把 1d 子网换成一张没有 `0.0.0.0/0` 的路由表（只保留 VPC 内、对等连接和 S3 / DynamoDB 网关端点），确认这里的 Pod 访问公网超时、访问 STS 和 ECR 正常，然后 drain 并终止 1d 的 FE 节点：

| | 结果 |
|---|---|
| 终止 → 新节点 Ready | 69 秒 |
| 终止 → fe-1 重新 Alive | 140 秒（FE 镜像和 Fluent Bit 镜像都从私有 ECR 拉取） |
| 新节点上 FE 的日志 | 正常送到 CloudWatch Logs |
| 期间查询 / 写入（集群外探测） | 查询 0 / 141，写入 0 / 70 失败 |

NAT 网关仍然只有一个（在 1a，VPC 是共用的，没有改）：它坏了不影响集群运行，只影响访问公网的业务和管理机同步镜像。

## 日志与告警（CloudWatch）

**日志**（`LOG_SHIPPING=true`，`srctl logging` 后 `srctl deploy`）：每个 FE / CN Pod 带一个 Fluent Bit sidecar（requests = limits = 100m / 128Mi），读日志目录里的文件送到 CloudWatch Logs，凭证用同一个 IRSA 角色（只多了写这三个日志组的权限）：

| 日志组 | 内容 | 保留 |
|---|---|---|
| `/starrocks/<集群>/fe` | `fe.log`、`fe.warn.log` | `LOG_RETENTION_DAYS`（30 天） |
| `/starrocks/<集群>/cn` | `cn.INFO`、`cn.WARNING` | 30 天 |
| `/starrocks/<集群>/audit` | `fe.audit.log`（每条查询的用户、来源、耗时、扫描量） | `AUDIT_LOG_RETENTION_DAYS`（180 天） |

日志流名是 `<Pod>/<文件>`。Java 异常堆栈、CN 的多行日志按时间戳开头合并成一条事件（实测 30 条异常事件里 24 条带完整堆栈，其余本来就是单行）。CN 的日志目录放在节点 hostPath（`CN_LOG_HOST_PATH`），FE 的在日志 PVC 上；读取进度存在日志目录里，Pod 重启后从上次的位置继续读（没有专门测过重复和遗漏）。改日志配置后 Pod 注解里的配置哈希会变，`srctl deploy` 会滚动重启。

**告警**（`srctl alarms`）：集群内一个 `sr-monitor` Deployment（sr-tools 镜像，IRSA 只能往 `StarRocks/<集群>` 写指标）每 60 秒读 FE 的 `/metrics` 和 K8s API，写 CloudWatch 自定义指标；20 个 CloudWatch 告警（加上备份的 1 个共 21 个）发到 SNS 主题 `<集群>-alerts`（订阅自己加）：

| 告警 | 条件 |
|---|---|
| `monitor-down` / `autoheal-down` | sr-monitor 或 autoheal 5 分钟没有心跳（缺数据算告警：监控自己挂了也能发现） |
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

已有 Prometheus / Alertmanager 时可以两套都用（见下一节）；CloudWatch 这套不依赖任何外部系统，适合作为兜底。

## 升级：StarRocks、Operator、EKS

所有升级都在压测程序不停读写（经 NLB 从集群外，每秒约 1 次查询、0.5 次写入）的情况下实测：

| 升级 | 怎么做 | 耗时 | 查询失败 | 写入失败 |
|---|---|---|---|---|
| StarRocks 3.3.20 → 3.3.22 | 改 `STARROCKS_VERSION`，`srctl mirror-images`，`srctl deploy`（Operator 按 FE Follower → CN → FE Leader 的顺序滚动） | 357 秒 | 0 / 358 | 5 / 173 |
| StarRocks 3.3.22 → 3.3.20（回退） | 同上 | 260 秒 | 0 / 255 | 3 / 126 |
| StarRocks 3.3.20 → 3.3.22 → 回退（`srctl upgrade-starrocks`，12-17） | `srctl upgrade-starrocks 3.3.22`，`srctl upgrade-starrocks --rollback`：体检 → 镜像 → S3 元数据备份 → deploy → 等每个 FE/CN 报告新版本 → 体检，历史记在 ConfigMap `sr-upgrade-history` | 362 秒 / 274 秒（滚动部分） | 0 / 504，0 / 434 | 3 / 256，1 / 219 |
| Operator 1.11.8 → 1.11.7 → 1.11.8 | 改 `OPERATOR_CHART_VERSION`，`srctl deploy` | 两次共 224 秒（含部署脚本等待 FE/CN 就绪） | 0 / 225 | 0 / 112 |
| EKS 1.35 → 1.36 | `srctl upgrade-eks 1.36`：体检和 EKS 升级洞察 → 控制面（453 秒）→ 插件（coredns、kube-proxy、metrics-server 升到该版本的默认版本）→ 节点组（FE 每个约 6 分钟，CN 约 15 分钟） | 2548 秒 | 0 / 2546 | 1 / 1260 |

- 写入失败都发生在 FE Leader 重启、或 FE Proxy 所在节点被 drain 的那几秒（EKS 升级时那 1 次是 Proxy 连接被拒绝，之后给 FE Proxy 加了 PDB）。**写入方必须重试**；查询不受影响。
- `srctl upgrade-starrocks` 拒绝跨小版本（3.3 → 3.4 要加 `--allow-minor`），拒绝运行中版本与 `config.env` 不一致的集群（上次没做完），doctor 有故障时不升级。
- 补丁版本（3.3.x）之间可以直接回退，回退后数据完整。跨小版本（3.3 → 3.4/3.5）不保证能回退：先在一套用元数据备份恢复出来的测试集群上演练，升级前跑一次 `srctl backup-cron run`。
- Operator 升降级只改 Operator 自己，不重启 FE / CN / FE Proxy。
- EKS 一次只能升一个小版本；`srctl upgrade-eks` 先检查 EKS 升级洞察（Upgrade Insights），有 ERROR 级别的问题时停止。

## 传输加密

| 链路 | 现状 |
|---|---|
| 客户端 → NLB 的 HTTP（FE 8030、Stream Load 8080） | **`ACCESS_TLS=true` 时 NLB 多一个 8443 TLS 监听**（证书在 ACM，策略 TLS 1.3），终止在 NLB，再明文转发给 FE / FE Proxy。实测 `curl --cacert ca.crt https://<nlb>:8443/api/health` 证书校验通过；`ACCESS_PLAIN_HTTP=false` 去掉明文的 8030 / 8080 |
| 客户端 → FE 9030（MySQL 协议） | **不可用**：官方 3.3.20 镜像缺 `fe/lib/starrocks-ssl-1.0.jar`，配了 `ssl_keystore_location` 后 FE 日志报 `can not found jar file at /opt/starrocks/fe/lib/starrocks-ssl-1.0.jar`，TLS 不生效。所以 `FE_TLS=false`。要加密只能走 VPC 内网 + 安全组限制来源，或自己构建带这个 jar 的镜像 |
| NLB → Pod、FE ↔ CN、CN → S3 | VPC 内网；S3 走 HTTPS |

`srctl tls` 生成一个私有 CA 和服务器证书（SAN 包括集群内 Service 名、两个 NLB 的域名和 `TLS_EXTRA_SANS`），导入 ACM。CA 私钥在 `.work/<集群>/tls/`（不进 git），客户端只需要 `ca.crt`。生产建议换成 ACM Private CA 或公司内部 CA 签发的证书。

## 负载管理：查询超时、排队、资源组

`srctl workload`（可重复执行）：

- 全局 `query_timeout = 600` 秒（`QUERY_TIMEOUT_SECONDS`）；ETL 用户在会话或资源组里单独放宽。
- 查询排队**默认不开**（`QUERY_QUEUE_MEM_PCT=0`）。3.3 的查询排队由 Leader 统一分配槽位（`GlobalSlotProvider`），开了以后每个 SELECT 都要先找 Leader，Leader 切换那几秒查询报 `Failed to allocate resource to query`（实测 FE 滚动重启时查询 3 / 243 失败；关掉后同样的操作 0 失败）。大量并发大查询会把 CN 内存打满时再开（例如 `QUERY_QUEUE_MEM_PCT=0.9`：内存超过 90% 时新查询排队，最多 1000 个，排 300 秒超时），代价是 Leader 切换时查询也会失败。
- 资源组：`rg_etl`（角色 `etl_role`，内存 50%，并发 16）和 `rg_bi`（角色 `bi_role`，内存 40%，并发 128，单查询 CPU 超过 600 秒即终止）。`cpu_weight` 默认取 CN 核数的一半（3.3 要求不超过 CN 核数）。把应用用户加进角色即生效：`GRANT bi_role TO USER 'bi'@'%'; SET DEFAULT ROLE bi_role TO 'bi'@'%'`。不在任何资源组里的查询走内置的 `default_wg`。改了 CN 机型后重跑一次。

## StarRocks 管理：体检、参数、用户、查询、存储

**体检**（`srctl doctor`，只读）除了节点、Pod、ASG，还检查 StarRocks 内部状态：

| 检查 | 不正常时 |
|---|---|
| Follower 回放落后（各 FE `ReplayedJournalId` 之差 > 10000，`DOCTOR_FOLLOWER_LAG`） | 经这台 FE 的查询看到旧元数据（如 `No alive backend`） |
| checkpoint（Leader 的 `meta_log_count` > 150000，正常每 50000 条做一次 image） | FE 重启回放慢、BDB 变大；常见原因是 FE 堆不够做 checkpoint |
| 最大 compaction 分数（> 100 警告，> 1000 故障） | > 100 导入被限速，> 2000 拒绝导入 |
| 卡住的 compaction（开始超过 30 分钟未结束，`DOCTOR_COMPACTION_STUCK_SECONDS`） | 可用区故障时子任务挂在不可达的 CN 上，到 `lake_compaction_default_timeout_second` 才放弃 |
| 暂停的 Routine Load、存储卷（默认、启用、指向本集群的桶） | |
| 参数漂移（`srctl config check`） | 见下 |

同样的指标由 sr-monitor 写进 CloudWatch，告警：`compaction-score-high`、`checkpoint-stuck`（30 分钟 > 150000）、`follower-lag`、`query-error-rate-high`（失败查询占比连续 5 分钟 > 5%）、`load-txn-failed`（5 分钟内 ≥ 5 个导入事务失败）、`slow-queries`（连续 10 分钟每 5 分钟 ≥ 50 条慢查询）、`routine-load-paused`。查询数、失败数、导入失败数是所有 FE 的计数器之和（每台 FE 只统计自己接的连接）。

**参数**（`srctl config`）：

```bash
srctl config get fe qe_slow_log_ms                 # 每台 FE 的当前值、能否在线修改
srctl config set fe qe_slow_log_ms=3000            # 所有 FE 在线生效，写进 config.fe.conf
srctl config set cn lake_compaction_stream_buffer_size_bytes=2097152   # 所有 CN（be_configs）
srctl deploy                                       # 把持久化的参数写进 fe.conf / cn.conf（会滚动重启）
srctl config check                                 # 覆盖文件、已部署的 conf、每个节点的实际值是否一致
```

- 在线修改只改内存，Pod 一重启就回到 conf 里的值；所以 `set` 同时写进和 `config.env` 放在一起的 `config.fe.conf` / `config.cn.conf`（不进 git），`srctl deploy` 追加到 conf。没 deploy 之前 `check` 和 `doctor` 会提示。
- 不能在线修改的参数只写文件，deploy 后生效。由 `config.env` 变量决定的参数（如 `LAKE_COMPACTION_TIMEOUT_SECONDS`）在 `config.env` 里改。
- 实测：3.3 的 `ADMIN SET FRONTEND CONFIG` 在一台 FE 上执行会同步到所有 FE；在一台 FE 上手工改值后 `check` 报出 3 台 FE 都不一致。改完 deploy 滚动重启后值保持不变（查询 0 / 288 失败，写入 1 / 144）。

**用户**（`srctl user`）：密码随机生成，只存在 K8s Secret `sr-user-<用户名>` 里，命令不打印密码，`srctl user password <用户>` 给出取密码的 kubectl 命令。

```bash
srctl user create bi_reader --read sales,dim        # 库里所有表（含以后新建的）SELECT
srctl user create flink_sink --write sales          # SELECT/INSERT/UPDATE/DELETE
srctl user create analyst --role bi_role            # 授角色并设为默认角色（资源组按角色生效）
srctl user list                                     # 所有用户、授权、密码是否由 srctl 管理
srctl user passwd flink_sink                        # 换密码；客户端要重新读 Secret
srctl user drop analyst --yes
```

- 运维用户 `sr_ops`（内置角色 `cluster_admin`：能管节点、做 `CREATE IMAGE`，读不到业务数据、不能管用户）由 deploy 自动创建。CN 的 preStop 和元数据备份 CronJob 用它，不再用 root；sr_ops 不可用时 preStop 退回 root（日志 `prestop.log` 记录用的是哪个用户）。root 仍用于 Operator 初始化、CN 启动时自注册（Operator 的入口脚本）和 srctl 本身。
- `srctl rotate-root-password` 同时轮换 root 和 sr_ops（`--root-only` 只换 root），都不重启 Pod。
- 审计日志里 `CREATE/ALTER USER ... IDENTIFIED BY` 的密码被替换成 `'*XXX'`；但**语句执行失败时 fe.log 的 WARN 会带原始语句**（实测），所以不要手工试错密码相关的语句，用 `srctl user`。

**查询**（`srctl queries`）：

```bash
srctl queries                                   # 所有 FE 上正在执行的查询（按运行时间排序）
srctl queries kill fe-1/513                     # KILL QUERY；--connection 断开连接
srctl queries kill-user etl --min-seconds 600   # 某用户运行超过 10 分钟的查询，加 --yes 才执行
srctl queries slow --hours 24 --min-ms 10000    # 慢查询（Logs Insights 查审计日志）
srctl queries top --hours 24                    # 按语句汇总：次数、总耗时、P99、平均扫描量
srctl queries errors --hours 24                 # 失败查询按用户和错误码汇总
```

连接属于某一台 FE，`SHOW PROCESSLIST` 和 `KILL` 只对连到这台 FE 的连接有效，所以逐台 FE 执行。慢查询要求开了日志外送。

处理一条拖垮集群的查询：`srctl queries` 找到它 → `kill` → `srctl queries top` 看是不是同一类语句反复出现 → 把那个用户放进有 `big_query_cpu_second_limit` 的资源组（`srctl workload`）或给用户设 `query_timeout`。

**存储**（`srctl storage [--exact]`）：每个库、表的数据量（`information_schema.partitions_meta`，当前可见版本）、S3 桶的 CloudWatch 用量（每天更新一次，含历史版本）、非数据前缀（元数据备份等），以及决定差值的设置（vacuum 宽限期、回收站保留时间、桶的历史版本过期天数）。`--exact` 直接列数据前缀下的对象，算出「不在任何可见表里」的数据量（实测这套集群 6.1 GB 里 6.0 GB 不在表里：当天 DROP 的压测库还在 `catalog_trash_expire_second` = 1 天的回收期内），对象多时要几分钟。

**工具自身的检查**：改了脚本先跑 `dev/check.sh`（语法、shellcheck、`srctl help` 和命令分支一一对应、`config.env.example` 覆盖情况），`dev/check.sh --render` 再用当前配置渲染 values 并 `helm template` + `kubectl --dry-run`。12-17 用 `config.env.example`（只填 VPC 和子网）在同一个 VPC 里建了一套临时集群，从头走完 create（1105 秒）→ logging → deploy（182 秒）→ smoke → autoheal → alarms → backup-cron → user / config / queries / storage → doctor → `destroy --delete-bucket`（885 秒），共 46 分钟；删除后检查没有遗留（EKS、CloudFormation 栈、IAM 角色和策略、告警、日志组、SNS、桶、EBS 卷、证书）。这一轮发现并修掉：脚本依赖 `~/.kube/config` 的 current-context（建第二套集群后会打到别的集群，改为每个集群一个 kubeconfig）；destroy 没删告警、日志组和 ACM 证书；README 里 `tls` 写在 `access` 之后（`ACCESS_TLS=true` 时 access 会因没有证书拒绝执行）；新集群没有 compaction 记录时 doctor 误报。

## 生产规格实测（2026-12-17）

规格：FE r7i.8xlarge × 3（每个 FE 容器 28C / 220Gi，Guaranteed，`FE_HEAP=64g`），CN r7i.16xlarge × 3（每个 CN 容器 60C / 470Gi，Guaranteed，根盘 400G gp3 6000 IOPS / 500 MB/s），StarRocks 3.3.20，东京区 3 个可用区。压测客户端在集群外同 VPC，经 NLB 连接。整个窗口里外部探测程序一直在读写（每秒 1 次查询、每 2 秒 1 次 Stream Load）。

**从测试规格换到生产规格**（全程在线）：

| 步骤 | 耗时 | 查询失败 | 写入失败 |
|---|---|---|---|
| `srctl replace-fe-nodegroups r7i`（3 个可用区逐个换，Leader 最后） | 818 秒 | 1 / 807 | 1 / 396 |
| `srctl replace-cn-nodegroup cn-prod`（2 台） | 525 秒 | 0 / 526 | 0 / 263 |
| `srctl deploy`（FE、CN 换成生产资源，滚动重启）+ `srctl scale 3` | 343 秒 | 4 / 334（CN preStop 只问一台 FE，已修复，见下） | 3 / 171 |

**TPC-H 100GB**（`bench/tpch`，数据在同区域 S3，CSV 113.8 GB）：

| | 结果 |
|---|---|
| 导入（`INSERT … FILES()`，8 张表依次） | 151 秒（lineitem 6 亿行 62.5 秒） |
| 22 条查询串行，第 1 轮 / 第 2 轮 / 第 3 轮 | 9.5 / 8.7 / 8.9 秒（结果和 TPC-H SF100 标准答案一致；导入时数据已写进本地缓存，第 1 轮不算真正的冷启动） |
| 并发 16 客户端，5 分钟 | 6.3 QPS，P50 2.3 秒，P99 6.2 秒，0 失败 |
| 并发 64 客户端，5 分钟 | 6.0 QPS，P50 10.4 秒，P99 25 秒，0 失败（CPU 已饱和，再加并发只增加排队） |
| 并发 32 客户端 + 8 个 Stream Load 写入（每批 5 万行）同时 5 分钟 | 查询 6.0 QPS、P99 12 秒、0 失败；写入 27.8 万行/秒，1675 批 0 失败 |
| 扩容 3 → 8 台 CN（32 客户端并发查询中） | 94 秒（8 台节点 41 秒 Ready，88 秒全部 Alive）；缩回 3 台 131 秒；15 分钟里 6030 次查询 0 失败 |

**FE 和 CN 同时重启**：Operator 滚动更新时 FE 和 CN 会同时在滚。第一次改资源规格时出现 4 次「No alive backend」，原因是 CN preStop 只问了一台 FE（见「节点组升级与更换」），修复后逐个同时删除 FE（含 Leader）和 CN 三轮，查询 0 / 301 失败，写入 5 / 146 失败（都在 Leader 退出后的约 10 秒内）。

**FE 元数据压力**（`bench/meta_stress.py`：200 张表 × 100 个分区 × 8 个分桶 = 16 万个 tablet，再加上 TPC-H 的表）：

| | 结果 |
|---|---|
| 建表（8 个并发） | 606 秒 |
| FE 堆使用 | 每台约 3 GB（建表前 1.3–3.2 GB；`FE_HEAP=64g` 绰绰有余，16 万 tablet 远没到 FE 的瓶颈） |
| 元数据镜像 / 备份 | image 11 MB；`srctl backup-cron run` 44 秒，上传 33 MB |
| 重启一台 Follower | Pod 启动后 20 秒回到 Follower |
| 删除 Leader 的 Pod | preStop 等 20 秒后退出，7.6 秒选出新 Leader；查询 0 / 159 失败，写入 3 / 79 失败（都在选主那几秒） |

## 可用区故障

用网络 ACL 把 1d 子网整个隔离（进出全部丢弃，模拟可用区断网，不是实例宕机），1d 里有 1 台 FE（当时是 **Leader**）和 1 台 CN。期间 16 个客户端并发查询、4 个写入程序持续写，外部探测一直在跑。

| | 结果 |
|---|---|
| FE | 剩下 2 台在 40 秒内选出新 Leader，之后一直正常 |
| 查询 | 断网后第 1 分钟失败 7 次（选主、连到 1d 的连接超时），之后 9 分钟 0 失败；NLB 的 DNS 自动去掉了 1d 的 IP |
| 写入 | **断网期间大量失败**（探测的写入 42 次失败 27 次，第 5 分钟起全部失败），恢复网络 2 分钟后才正常 |
| autoheal | 没有动作：同时 2 台节点 NotReady，判断为网络问题而不是节点坏了，只发通知（符合设计：这时换节点也没用） |
| 恢复网络后 | 13 秒节点 Ready、CN 重新存活；80 秒 3 台 FE 全部 Alive |

**写入为什么失败**：断网的瞬间，FE 发给 1d 那台 CN 的 compaction 子任务收不到回复（包被丢弃，连接不会被拒绝）。这个分区的 compaction 一直等着，compaction 分数不断上涨，超过 100 后 FE 对这个表的导入限速（`commit rate exceeded`），客户端超时。3.3 的 compaction 超时默认是 24 小时（`lake_compaction_default_timeout_second=86400`），`CANCEL COMPACTION` 对这种卡住的任务无效，把这台 CN `DROP` 掉也无效（实测）。

**对策**（已经做进方案）：

- `LAKE_COMPACTION_TIMEOUT_SECONDS=1800`：卡住的 compaction 30 分钟后超时，重新调度。实测设 300 秒时，断网期间卡住的 compaction 在 306 秒时被 abort（`timeout by txn manager`）。取 1800 是给大分区的正常 compaction 留时间。
- 新告警 `compaction-score-high`：compaction 分数连续 5 分钟超过 100 时发 SNS。
- 写入方要能重试，并且超时要长于几分钟（Flink connector 默认会重试；实测 120 秒超时的写入程序在第二次断网演练中 2660 批只失败 3 批）。
- 一个可用区长时间（超过 30 分钟）回不来时：`srctl scale` 在其他可用区补足 CN；FE 剩 2 台仍是多数派，不用处理，但这时再坏一台就不能写了，尽快恢复。

第二次演练（不含 Leader，断网 5 分钟，90 秒时手动 DROP 1d 的 CN）：FE 判定 CN 不存活（约 45 秒）之后探测写入恢复，查询不受影响。手动 DROP 的 CN 网络恢复后**不会自己重新注册**，要删掉它的 Pod 让它重启（`kubectl -n starrocks delete pod <cn>`；`srctl doctor` 会提示 CN 存活数少于期望）。所以不要手动 DROP 一台只是暂时不可达的 CN。

## 容量：多机型与容量预留

故障时要在几分钟内扩到 8 台 CN，最怕的是开不出机器：同一机型在某个可用区临时没有容量，或者账号 vCPU 配额被其他业务占满。

- **多机型**：`CN_INSTANCE_TYPES=m6i.2xlarge,m6a.2xlarge,m5.2xlarge`（按优先级）。托管节点组会建 `prioritized` 策略的混合实例 ASG：优先开第一个机型，容量不足时依次尝试后面的。机型的 CPU 和内存要一样，否则不同 CN 的处理能力不一样。生产可以用 `r7i.16xlarge,r6i.16xlarge,r7a.16xlarge`。托管节点组的机型创建后不能改，所以改机型要用 `srctl replace-cn-nodegroup`。
- **容量预留（ODCR）**：按需容量预留建成 `open` 匹配后，同机型、同可用区新开的实例会自动用上它，节点组和启动模板都不用改。实测：在 1d 预留 1 台 m6i.2xlarge 后，新 CN 节点组在 1d 开出的实例自动用上了预留（`CapacityReservationId` 有值，预留剩余 0）。预留按小时计费，不管有没有实例在用，测试后已取消。
- **配额**：故障扩容要的是 On-Demand 标准实例的 vCPU 配额（`L-1216C47A`），整个账号整个区域共用。生产规格 3 台 FE + 8 台 CN 约需 608 vCPU。容量预留同样占用配额。

## 生产规格建议

| | 测试（默认） | 生产 |
|---|---|---|
| FE | m6i.xlarge × 3 | r7i.8xlarge（32C/256G）× 3，元数据 100G gp3 |
| CN | m6i.2xlarge × 1…8 | r7i.16xlarge（64C/512G）× 1…8，根盘 400G gp3 |

- **FE 建议 3 台**。3.3 没有集群快照（Cluster Snapshot 从 3.4.2 开始提供，目前仍是 Beta），而存算分离模式又不支持 BACKUP/RESTORE。FE 元数据一旦丢失，S3 上的数据就无法再访问。只用 1 台 FE 时，至少要定期把 `/opt/starrocks/fe/meta` 备份到 S3。
- **FE 元数据卷是 EBS，绑定在某个可用区**。所以每台 FE 一个节点组、每个节点组只含一个可用区的子网（`srctl create` 默认这样建：`fe-1a`、`fe-1c`、`fe-1d`），替换节点一定和卷在同一个可用区。一个节点组跨多个可用区时，替换节点可能落到别的可用区，FE Pod 就会一直挂不上卷。
- **CN 至少 2 台**。实测只有 1 台 CN 时，它一宕机查询就全部失败，就算立即扩容也要约 65 秒才恢复。有 2 台时，宕掉 1 台，读查询不受影响，写入只有约 20 秒失败。
- **FE 故障**：
  - 强杀 Leader 的 Pod 时，读查询没有失败。新 Leader 约 38 秒后选出，这段时间写入和 DDL 不可用。
  - Leader 所在的 EC2 被终止时，约 2 秒就选出新 Leader，只失败了 1 个写入。
- **CN 缓存盘**：查询对缓存要求高时，可以改用带本地 NVMe 的机型（如 r6id.16xlarge），把 hostPath 指到 NVMe 上。
- **镜像拉取**：CN 镜像压缩后约 1.9 GB。镜像都在同区域私有 ECR（`srctl mirror-images`），实测扩容时新节点 41 秒 Ready、88 秒 CN 全部存活。
- **FE / CN 都用 Guaranteed QoS**：requests 等于 limits（CPU、内存都一样，init 容器和日志 sidecar 也是），节点内存紧张时最后才被驱逐。CN 的内存上限按容器的 memory limit 自动计算（实测 limit 470Gi 时 `SHOW COMPUTE NODES` 的 MemLimit 是 380.7GB），不用另配 `mem_limit`。FE 的 `FE_HEAP` 留出至少 1/4 的容器内存给堆外和页缓存（生产规格 64g / 220Gi，16 万 tablet 时堆只用了约 3 GB）。
- **没有做、按需要加的**：
  - MySQL 协议（9030）的 TLS：官方 3.3.20 镜像缺 jar，见「传输加密」。
  - FE 元数据备份跨区域 / 跨账号复制：备份现在和数据在同一个桶。
  - 镜像漏洞：官方镜像的系统包有大量 CRITICAL / HIGH（见「镜像与网络」），需要自己构建或等官方更新。
  - NAT 网关单点：VPC 是共用的，没有改；集群运行时已经不依赖它。
- **自动扩缩（可选）**：Operator 支持 CN 的 HPA（`autoScalingPolicy`），但需要再装 Cluster Autoscaler 或 Karpenter 来补节点。故障场景用手动脚本更可控。

## 上线检查清单

部署（按顺序，每一步都可以重复执行）：

1. `cp config.env.example config.env`，填 VPC、3 个可用区的私有子网；按「生产规格」改 FE / CN 机型和资源（文件末尾有参考值）；确认 vCPU 配额。
2. `srctl mirror-images` → 检查 ECR 扫描结果 → `srctl create` → `srctl endpoints` → `srctl logging` → `srctl deploy`。
3. `srctl autoheal on`、`srctl alarms`，在 SNS 主题 `<集群>-alerts` 上订阅值班邮箱或聊天机器人，**确认收到测试消息**。
4. `srctl backup-cron on`，`srctl backup-cron run` 跑一次，确认 `_fe_meta_backup/` 下有新备份；按需要配跨区域复制。
5. `srctl workload`；为每个应用建独立用户并授最小权限，加进 `bi_role` / `etl_role`。
6. `srctl tls`、`srctl access on`（`ACCESS_TLS=true` 时没有证书 access 会拒绝执行）；客户端拿到 `ca.crt` 后切到 8443，然后 `ACCESS_PLAIN_HTTP=false` + `srctl access on` 关掉明文 HTTP。
7. `srctl api-endpoint`（`EKS_PUBLIC_ACCESS_CIDRS=none`），之后只能从 VPC 内操作集群。
8. `srctl doctor` 退出码 0，`srctl smoke` 通过。

上线前演练（生产账号里至少做一次，记下实际耗时）：

- [ ] 删除一个 CN Pod、drain 一台 CN 节点：查询 0 失败
- [ ] 删除 FE Leader Pod：查询 0 失败，写入只在选主的几秒失败，写入方能重试
- [ ] `srctl restore-cluster --latest` 在一套演练集群上恢复（不要在生产集群上做），确认业务表行数
- [ ] `srctl rotate-root-password`
- [ ] 告警：停掉 sr-monitor 5 分钟，确认 `monitor-down` 发到值班渠道

日常：

- 每次改 `config.env` 后 `srctl deploy`；先 `RENDER_ONLY=1 scripts/02-deploy-starrocks.sh` 看生成的 values。改了脚本先跑 `dev/check.sh --render`。
- 改参数用 `srctl config set`，不要直接 `ADMIN SET FRONTEND CONFIG`（重启会丢）；`srctl doctor` 会报漂移。
- 应用用户用 `srctl user create`，每个应用一个，最小权限。
- 升级顺序：Operator → StarRocks 补丁版本（`srctl upgrade-starrocks`，自带体检和备份）→ EKS（一次一个小版本）。
- 写入方（Flink、Stream Load 客户端）都要能重试，超时设到分钟级：Leader 切换、可用区故障时写入会短暂失败或变慢。

## 目录

```
srctl                      运维入口
config.env.example         参数模板（复制为 config.env，后者不进 git）
scripts/lib.sh             公共函数（sql、计数等）
scripts/01-create-eks.sh   基础设施
scripts/02-deploy-starrocks.sh  StarRocks
scripts/scale-cn.sh        CN 扩缩容
scripts/recover-node.sh    节点硬故障后的恢复（EBS 卷、卡住的 Pod、误 cordon）
scripts/backup-fe-meta.sh  FE 元数据备份（EBS 快照 + S3）
scripts/setup-fe-backup-schedule.sh  DLM 定时快照
scripts/restore-fe-meta.sh 从备份恢复单 FE 的元数据
scripts/check-restored-tables.sh  恢复后检测并重建版本冲突的表
scripts/status.sh          状态
scripts/doctor.sh          体检（srctl doctor）
scripts/setup-autoheal.sh  部署 / 关闭 autoheal
scripts/setup-monitoring.sh  接入已有 Prometheus / Alertmanager 的配置和权限
scripts/upgrade-nodes.sh   节点组滚动升级（srctl upgrade-nodes）
scripts/replace-cn-nodegroup.sh  CN 节点组蓝绿替换（srctl replace-cn-nodegroup）
scripts/setup-access.sh    Load Balancer Controller + 内网 NLB（srctl access）
scripts/setup-api-endpoint.sh  EKS API 端点收紧（srctl api-endpoint）
scripts/mirror-images.sh   镜像同步到私有 ECR，写 images.lock（srctl mirror-images）
scripts/setup-endpoints.sh VPC 接口端点（srctl endpoints）
scripts/setup-logging.sh   日志组、权限、Fluent Bit 配置（srctl logging）
scripts/setup-alarms.sh    sr-monitor + CloudWatch 告警（srctl alarms）
scripts/setup-fe-backup-cron.sh  FE 元数据定时备份 CronJob（srctl backup-cron）
scripts/restore-fe-cluster.sh    3 FE 集群整体恢复（srctl restore-cluster）
scripts/upgrade-eks.sh     EKS 升级（srctl upgrade-eks）
scripts/replace-fe-nodegroups.sh FE 节点组蓝绿替换（srctl replace-fe-nodegroups）
scripts/setup-tls.sh       私有 CA、证书、ACM（srctl tls）
scripts/setup-workload.sh  查询超时、排队、资源组（srctl workload）
scripts/rotate-root-password.sh  轮换 root 和 sr_ops 密码（srctl rotate-root-password）
scripts/sr-config.sh       FE/CN 参数在线修改、持久化、漂移检查（srctl config）
scripts/sr-user.sh         用户、密码 Secret、运维用户 sr_ops（srctl user）
scripts/sr-queries.sh      当前查询、终止、慢查询/失败查询（srctl queries）
scripts/sr-storage.sh      存储报表（srctl storage）
scripts/upgrade-starrocks.sh  StarRocks 升级/回退（srctl upgrade-starrocks）
dev/check.sh               提交前检查：语法、shellcheck、help 与命令一致、渲染（--render）
hooks/cn-prestop.sh        CN 退出前从 FE 摘掉自己（以 ConfigMap 挂进 CN）
ops/sr-monitor.sh          集群内监控（指标写 CloudWatch）
ops/fe-meta-backup.sh      备份 CronJob 的逻辑
logging/                   Fluent Bit 配置模板和多行解析器
images/sr-tools/           运维工具镜像（aws-cli、kubectl、mysql 客户端）
images.lock                所有镜像的 ECR 路径和 digest
bench/                     TPC-H 导入和查询压测、写入压测、FE 元数据压力
access/lbc-iam-policy.json Load Balancer Controller v3.8.0 官方 IAM 策略
autoheal/autoheal.sh       autoheal 的逻辑（以 ConfigMap 挂进 Pod）
monitoring/                抓取配置、告警规则、Alertmanager SNS 示例模板，Grafana 看板
scripts/smoke-test.sh      冒烟测试
scripts/99-destroy.sh      删除
.work/<集群>/              生成的 eksctl / Helm 配置和日志（不要提交）
```
