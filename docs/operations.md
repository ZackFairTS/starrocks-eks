# 运维手册

每条命令都可以重复执行。耗时和故障期间的失败数见 [test-results.md](test-results.md)。

- [扩缩容](#扩缩容)
- [自动修复](#自动修复)
- [节点组升级与更换](#节点组升级与更换)
- [集群外访问](#集群外访问)
- [FE 元数据备份与恢复](#fe-元数据备份与恢复)
- [误删恢复](#误删恢复)
- [升级：StarRocks、Operator、EKS](#升级starrocksoperatoreks)
- [负载管理](#负载管理查询超时排队资源组)
- [StarRocks 管理](#starrocks-管理体检参数用户查询存储)

## 扩缩容

```bash
./srctl scale 8     # 扩到 8 台，等到 8 台都 Alive 才返回
./srctl scale 2     # 缩回平时的 2 台
```

一台 CN 要跑起来，既要有机器（CN 节点组底层 ASG 的期望数），也要有 Pod（`StarRocksCluster` CR 里的 CN 副本数）。只改 CR，Pod 没有机器可放，一直 Pending；只改 ASG，开出来的是空机器。`srctl scale N`（`scripts/scale-cn.sh`）两个一起改，每一步都打印耗时，完整记录写到 `.work/<集群>/scale-*.log`。

**扩容**

1. 把 CN 节点组 ASG 的期望数调到 N，新 EC2 开始启动。
2. 同时把 CR 的 CN 副本数改成 N。新 Pod 先 Pending，节点就绪后自动调度。
3. CN 启动后自己向 FE 注册。脚本等到 `SHOW COMPUTE NODES` 里有 N 台 Alive 才返回。

**缩容**

1. 在 FE 里 `ALTER SYSTEM DROP COMPUTE NODE`，摘掉编号 ≥ N 的 CN，FE 不再给它们派新查询；再等 `DRAIN_SECONDS`（默认 15 秒）让在途查询结束。CN 的 preStop 也会摘除自己，这一步是双保险。
2. 把副本数改成 N。StatefulSet 从编号最大的 Pod 开始删，preStop 执行 `stop_cn.sh -g`，等正在执行的查询片段跑完。
3. 只终止上面已经没有 CN Pod 的节点，同时把 ASG 期望数减 1。脚本不直接调小 ASG 期望数：ASG 会按自己的策略挑实例终止，可能挑中正在服务的 CN。

CN 节点组的 ASG 暂停了 **AZRebalance**（`srctl create` 时暂停，`srctl scale` 每次再确认）：两个可用区实例数不均时，ASG 会先多开一台、再终止一台，可能终止正在服务的 CN。Operator 不在运行时 `srctl scale` 直接报错退出（改 CR 不会生效）。

**能扩到多少台。** 上限是 `config.env` 的 `CN_MAX`（默认 8）。StarRocks 和这套脚本都没有 8 台的限制：把 `CN_MAX` 改大，直接 `srctl scale N`，节点组的上限小于 N 时脚本会先把它调到 `CN_MAX`。新集群在 `srctl create` 时就按 `CN_MAX` 建节点组。真正的限制在账号和网络：

- **EC2 vCPU 配额**（On-Demand 标准实例，`L-1216C47A`，整个账号整个区域共用）：r7i.16xlarge 每台 64 vCPU，20 台 CN 就要 1280 vCPU，再加上 FE。通常最先碰到，要提前申请。
- **子网 IP**：每台节点和每个 Pod 各占一个 VPC IP，3 个子网要留够。
- **机型容量**：单个可用区一次要很多台大机型时可能缺货，用多机型（`CN_INSTANCE_TYPES`）和容量预留，见 [production.md](production.md#容量多机型与容量预留)。
- 新节点开不出来时，`srctl scale` 超时前打印 ASG 的失败原因（配额不够、机型缺货、子网没 IP）。
- FE 不用跟着改，3 台 FE 管几十台 CN 没有问题（测试做到 8 台）。

平时至少 2 台 CN：只有 1 台时，它宕机或滚动重启期间查询全部失败。

## 自动修复

```bash
./srctl autoheal on        # 部署（建议一直开着）
./srctl autoheal dry-run   # 只记录不执行
./srctl autoheal off       # 删除 Deployment、权限、IAM 角色和 autoheal-down 告警
kubectl -n starrocks logs deploy/sr-autoheal
```

autoheal 是集群里常驻的一个小 Pod（`deploy/sr-autoheal`），每 15 秒检查一次，只做安全、幂等的动作：

1. **替换坏节点。** 节点 NotReady 超过 30 秒（`AUTOHEAL_NOTREADY_SECONDS`），而 EC2 在 ASG 里还是 InService/Healthy，就把实例标记为 Unhealthy，ASG 立即终止并启动替换实例。节点数不变，不会多开机器。kubelet 卡死、主机网络隔离这类故障，EC2 状态检查发现不了，ASG 不会自己替换。
2. **不等节点组的 drain。** EKS 托管节点组给终止实例挂了一个最长 30 分钟的生命周期钩子去 drain 节点，NotReady 的节点永远 drain 不完。autoheal 直接完成生命周期动作，让实例马上终止。
3. **清理残留。** 删除挂在已死实例上的 VolumeAttachment（否则 EBS 要 6 分钟才强制分离），强制删除已死节点上的 StarRocks Pod（否则要等 5 分钟驱逐）。

保护措施：

- 同时 NotReady 超过 `AUTOHEAL_MAX_PARALLEL`（默认 1）台时只发通知、不动作：这多半是网络或控制面的问题，替换节点只会扩大事故。
- 每台实例只标记一次，每小时最多替换 `AUTOHEAL_MAX_ACTIONS_PER_HOUR`（默认 3）次。
- 不做扩缩容，不做 uncordon（会和节点组升级冲突）。
- FE 节点也替换（`AUTOHEAL_ROLES="cn fe"`），前提是每个可用区一个 FE 节点组，这样替换节点一定和元数据卷在同一个可用区。FE 节点组跨可用区的旧部署要改回 `"cn"`（`srctl doctor` 会检查）。
- 权限：IRSA 角色 `<集群>-autoheal`，只有 Describe 类权限，以及本集群 ASG 上的 `SetInstanceHealth` / `CompleteLifecycleAction`（按 `eks:cluster-name` 标签限定）；K8s 权限只到 StarRocks 命名空间的 Pod 和集群的 VolumeAttachment。
- 每次动作都发到告警 SNS 主题。

不开 autoheal 时，kubelet 卡死、主机网络隔离这类故障不会自己恢复。FE Leader 所在主机断网时查询中断约 40 秒，主要是 BDB 判定 Leader 失联的心跳超时（`bdbje_heartbeat_timeout_second`，默认 30 秒）；调小能缩短中断，但 FE 长时间 GC 时可能误切换，所以没有改。

**`srctl recover`** 做第 3 步的清理，外加 uncordon：替换实例拿到和旧实例相同的私有 IP 时节点名相同，托管节点组对旧实例的 drain 会把新节点 cordon 掉。它会 uncordon EC2 在 ASG 里处于 InService 的 StarRocks 节点，所以节点组升级期间不要运行。

## 节点组升级与更换

EKS 托管节点组升级 AMI、改启动模板、缩容、AZ 再平衡时，都会 cordon 并 drain 节点。3.3 的 FE 不感知 CN 退出，会继续把新查询发给正在退出的 CN。所以每个 Pod 自己处理好退出：

| 措施 | 作用 |
|---|---|
| CN preStop（`hooks/cn-prestop.sh`）：先确认其他 CN 在**每一台** FE 上都是 Alive（连续 2 次，最多等 `CN_PRESTOP_WAIT_PEERS_SECONDS`），再 `ALTER SYSTEM DROP COMPUTE NODE` 摘掉自己，等 `CN_DRAIN_SECONDS`（默认 15 秒），再 `stop_cn.sh -g` | 任何方式让 CN 退出（drain、节点组升级、删 Pod、滚动更新）都先摘除；Pod 重新启动时自己重新注册。逐台 FE 确认，是因为 FE 和 CN 同时滚动时 Follower 可能晚几秒才看到新 CN。每次的判断记在节点上的 `cn-log/prestop.log` |
| FE preStop：先等 `FE_PRESTOP_SLEEP_SECONDS`（默认 20 秒），再 `stop_fe.sh -g` | NLB 和 Service 先把这个 FE 摘掉，新连接改去别的 FE |
| PDB `kube-starrocks-fe` / `kube-starrocks-cn`：`maxUnavailable: 1` | drain 多台节点时 FE 和 CN 都一次只走一台，3 台 FE 始终保持多数派 |
| 每个可用区一个 FE 节点组 | FE 节点被替换时一定回到元数据卷所在的可用区 |

```bash
./srctl upgrade-nodes all                            # 升到当前 K8s 版本的最新 AMI
./srctl upgrade-nodes cn --release-version 1.35.11-20261210
./srctl upgrade-nodes all --launch-template-latest   # 改过启动模板后滚动到最新版本
./srctl replace-cn-nodegroup cn-c                    # 换机型、多机型、子网等创建后改不了的设置
./srctl replace-fe-nodegroups r7i                    # 换 FE 机型
```

- `upgrade-nodes` 一次只升级一个节点组：先逐个升级 FE 节点组，Leader 所在的放到最后（只切换一次 Leader）；每个节点组升完都等 FE 全部 Alive、Pod 全部 Ready 再继续；最后升级 CN。版本没变时 EKS 直接返回成功，不会替换节点。
- `replace-cn-nodegroup` 是蓝绿替换：按当前 `config.env` 建新节点组（期望数和现在一样，暂停 AZRebalance），等新节点 Ready 后逐台 drain 旧节点，每台都等 CN 全部 Alive 再走下一台，最后把 `CN_NODEGROUP` 写回 `config.env` 并删除旧节点组。
- `replace-fe-nodegroups` 一个可用区一个可用区地替换，Leader 所在的最后换。

## 集群外访问

```bash
./srctl access on                 # 安装 AWS Load Balancer Controller（IRSA），建两个内网 NLB
./srctl access off [--uninstall]  # 删 NLB；--uninstall 连 Controller、它的 IAM 角色和策略一起删
```

| NLB | 端口 | 后端 | 用途 |
|---|---|---|---|
| `<集群>-fe` | 9030、8030（`ACCESS_TLS=true` 时加 8443） | FE Pod（IP 模式） | MySQL 协议查询、FE HTTP |
| `<集群>-proxy` | 8080（`ACCESS_TLS=true` 时加 8443） | FE Proxy（Operator 自带的 nginx，`FE_PROXY_REPLICAS=2`） | Stream Load |

- 只允许 `ACCESS_CIDRS` 访问（默认 VPC 网段）。健康检查走 FE 的 `/api/health`；命名空间开启了 Pod readiness gate，滚动重启时等 NLB 确认新 Pod 健康才继续。
- **Stream Load 要走 FE Proxy**：FE 收到 Stream Load 后返回 307，重定向到 CN 的集群内域名（`kube-starrocks-cn-0.kube-starrocks-cn-search.starrocks.svc.cluster.local:8040`），集群外解析不了。FE Proxy 在集群里跟随重定向，客户端只和 8080 打交道。事务型 Stream Load（`/api/transaction/begin|load|commit`）同样经过它。
- Flink 等写入方：`jdbc-url` 指向 FE NLB 的 9030，`load-url` 指向 FE Proxy NLB 的 8080。

**TLS**：`srctl tls` 生成一个私有 CA 和服务器证书（SAN 包括集群内 Service 名、两个 NLB 的域名和 `TLS_EXTRA_SANS`），导入 ACM；`ACCESS_TLS=true` 后 `srctl access on` 给两个 NLB 加 8443 TLS 监听（TLS 1.3，终止在 NLB）。CA 私钥在 `.work/<集群>/tls/`（不进 git），客户端只需要 `ca.crt`：`curl --cacert ca.crt https://<nlb>:8443/api/health`。客户端都切到 8443 后，`ACCESS_PLAIN_HTTP=false` + `srctl access on` 去掉明文的 8030 / 8080。`ACCESS_TLS=true` 时没有证书 `access on` 会拒绝执行，所以 `tls` 要先跑。9030 的 TLS 和其他链路见 [production.md](production.md#传输加密)。

**EKS API 端点**：`srctl api-endpoint` 打开私有端点，并在集群安全组放行 `EKS_API_CLIENT_CIDRS`（默认 VPC 网段）的 443。`EKS_PUBLIC_ACCESS_CIDRS` 设为网段时只允许这些网段访问公网端点，设为 `none` 时关闭公网端点（生产建议，约 2.5 分钟生效）。之后 kubectl、eksctl、helm 都要在 VPC 内（或经对等连接 / VPN，并能解析 EKS 的私有 DNS）执行；要临时从外面操作，把 `EKS_PUBLIC_ACCESS_CIDRS` 设成自己的网段再跑一次。

## FE 元数据备份与恢复

3.3 存算分离没有 BACKUP/RESTORE，也没有集群快照（3.4 起才有）。**FE 元数据丢了，S3 上的数据也读不回来**：S3 里的文件只有靠元数据才能对应到表。3 台 FE 能扛住单台、单个可用区的故障，扛不住三份一起坏（误删命名空间 / PVC、误操作把元数据写坏、FE 升级出 bug），所以生产必须有一份集群外的元数据备份。

**定时备份**（`srctl backup-cron on`，生产必须开）：集群内 CronJob `sr-fe-meta-backup`，默认每 4 小时（`FE_BACKUP_CRON`，UTC），用运维用户 `sr_ops` 执行：

1. 找到 Leader，`ALTER SYSTEM CREATE IMAGE` 生成最新元数据镜像；
2. 把 Leader 的整个 meta 目录（image + BDB 日志）流式打包上传到 `s3://<桶>/_fe_meta_backup/<时间>/meta.tgz`，再写一份 `manifest.json`（镜像号、各 FE 的 journal、FE/CN 列表）；
3. 成功后发 CloudWatch 指标 `FEMetaBackupOK`；超过 2 个周期没有成功备份时，告警 `<集群>-fe-meta-backup-missing` 发到 SNS。

保留 `FE_BACKUP_RETENTION_DAYS`（默认 14）天，由桶生命周期规则删除。`srctl backup-cron run` 立即跑一次，`srctl backup-cron off` 删除 CronJob、权限、IAM 角色和告警（已有备份保留）。备份和数据在同一个桶里：生产建议给 `_fe_meta_backup/` 配跨区域复制，或把 `BACKUP_S3_URI` 指到另一个账号的桶。

**坏了一台 FE**：不要用整体恢复。删掉那台的 PVC 和 Pod，它会以 Follower 身份从 Leader 重新同步。

**恢复整个 FE 集群**（`srctl restore-cluster --latest`，也可以 `--s3 <uri>` / `--snapshot <id>`），只用在三台 FE 的元数据都没了的时候：

1. 暂停 Operator，**关闭所有访问入口**（FE Service、FE Proxy Service、两个 NLB 的 selector 改成匹配不到任何 Pod），停掉全部 FE，删除三台的元数据 PVC（旧 EBS 卷保留，最后打印出来）；
2. fe-0 的元数据卷换成备份（放在 fe-0 原来的可用区）；
3. fe.conf 临时加 `bdbje_reset_election_group = true`，只启动 fe-0：它把 BDB 复制组重置成只有自己，成为 Leader；
4. 去掉临时配置，从元数据里删掉另外两台 Follower，执行 `check-tables --fix`：**备份之后写过的表**用新 tablet 重建；
5. 打开访问入口、恢复 Operator，另外两台 FE 以空元数据作为 Follower 加入并同步。修复失败时入口保持关闭，处理完用 `srctl restore-cluster --reopen` 打开。

为什么要关入口、为什么要重建表：恢复后表的版本号回到备份时刻，但 S3 上还留着备份之后写入产生的、同样版本号的文件。新的写入会和它们撞号，**写入返回成功，数据却被静默丢弃**；而且写入把版本号推过遗留文件之后，检查就再也发现不了冲突。所以恢复期间入口必须关着，等 `check-tables --fix` 修完再开。备份之后、关入口之前写入的数据会丢失（RPO = 距上次备份的时间）。

`lake_autovacuum_grace_period_minutes` 要大于「备份间隔 + 发现故障到恢复的时间」（默认配置是 4 小时备份、600 分钟），否则恢复旧备份后，备份引用的文件可能已经被 vacuum 删掉，`check-tables` 会把这些表列为无法恢复。

**单 FE**（`FE_REPLICAS=1`，只建议测试环境）还可以用 EBS 快照：`srctl backup` / `srctl restore --snapshot <id>`，DLM 定时快照用 `srctl backup-schedule`。FE 启动时如果发现元数据为空、而桶里有本集群写过的标记，会拒绝启动（启动保护），这时 `srctl restore …` → `srctl check-tables --fix` → 再恢复写入。

## 误删恢复

| 误操作 | 怎么恢复 |
|---|---|
| `DROP TABLE t` | `RECOVER TABLE db.t`（回收站保留 `catalog_trash_expire_second`，默认 24 小时） |
| 删表后又建了同名新表 | `ALTER TABLE db.t RENAME t_new`，再 `RECOVER TABLE db.t`（直接 RECOVER 会报 `already exists`） |
| `DROP DATABASE db` | `RECOVER DATABASE db` |
| `DROP TABLE t FORCE`，或回收站已过期 | RECOVER 不了（`Unknown table`），表的文件几秒内就被删除。只能把 FE 元数据回滚到误删之前，再从 S3 找回文件（见下） |

**S3 版本控制**（`S3_NONCURRENT_DAYS=3`，`srctl create` 时开启）：被删除或被覆盖的对象保留 3 天后才真正删除，同时清理过期的删除标记和 7 天未完成的分段上传。

- 作用：`DROP … FORCE`、回收站过期、误删桶里的对象之后，文件在这 3 天里还在。
- 完整找回：先用 FE 元数据备份把集群回滚到误删之前，再删掉这些对象的删除标记，最后运行 `srctl check-tables`。这是**整个集群回滚**，备份之后的其他写入也会丢失。单 FE 演练过，3 FE 集群没有做端到端演练。
- 代价：compaction 换下来的旧文件也多保留 3 天，存储量会增加，增加多少取决于写入和 compaction 的量（`srctl storage` 能看到）。

## 升级：StarRocks、Operator、EKS

建议顺序：Operator → StarRocks 补丁版本 → EKS（一次一个小版本）。

| 升级 | 怎么做 |
|---|---|
| StarRocks | `srctl upgrade-starrocks 3.3.22`：体检 → 同步镜像 → 元数据备份（`backup-cron run`）→ 改 `config.env` 的 `STARROCKS_VERSION` → deploy（Operator 按 FE Follower → CN → FE Leader 的顺序滚动）→ 等每个 FE/CN 报告新版本 → 体检。`--rollback` 回到上一个版本，`--history` 看历史（ConfigMap `sr-upgrade-history`） |
| Operator | 改 `OPERATOR_CHART_VERSION`，`srctl deploy`。只改 Operator 自己，不重启 FE / CN / FE Proxy |
| EKS | `srctl upgrade-eks 1.37`：体检和 EKS 升级洞察（Upgrade Insights，有 ERROR 级问题时停止）→ 控制面 → 插件（coredns、kube-proxy、metrics-server 升到该版本的默认版本）→ 节点组（FE 逐个、Leader 最后，再 CN）。EKS 一次只能升一个小版本 |

- `srctl upgrade-starrocks` 拒绝跨小版本（3.3 → 3.4 要加 `--allow-minor`），拒绝运行中版本与 `config.env` 不一致的集群（上次没做完），doctor 有故障时不升级。没开定时备份时要加 `--skip-backup`。
- 补丁版本（3.3.x）之间可以直接回退，回退后数据完整。跨小版本（3.3 → 3.4/3.5）不保证能回退：先在一套用元数据备份恢复出来的演练集群上试，升级前跑一次 `srctl backup-cron run`。
- 滚动期间查询不受影响；写入在 FE Leader 重启、FE Proxy 所在节点被 drain 的那几秒会失败，**写入方必须重试**。

## 负载管理：查询超时、排队、资源组

`srctl workload`（上线前执行，改了 CN 机型后重跑）：

- 全局 `query_timeout = 600` 秒（`QUERY_TIMEOUT_SECONDS`）；ETL 用户在会话或资源组里单独放宽。
- 查询排队**默认不开**（`QUERY_QUEUE_MEM_PCT=0`）。3.3 的查询排队由 Leader 统一分配槽位（`GlobalSlotProvider`），开了以后每个 SELECT 都要先找 Leader，Leader 切换那几秒查询报 `Failed to allocate resource to query`。大量并发大查询会把 CN 内存打满时再开（例如 `QUERY_QUEUE_MEM_PCT=0.9`：内存超过 90% 时新查询排队，最多 1000 个，排 300 秒超时），代价是 Leader 切换时查询也会失败。
- 资源组：`rg_etl`（角色 `etl_role`，内存 50%，并发 16）和 `rg_bi`（角色 `bi_role`，内存 40%，并发 128，单查询 CPU 超过 600 秒即终止）。`cpu_weight` 默认取 CN 核数的一半（3.3 要求不超过 CN 核数）。把应用用户加进角色即生效：`srctl user create analyst --role bi_role`，或 `GRANT bi_role TO USER 'bi'@'%'; SET DEFAULT ROLE bi_role TO 'bi'@'%'`。不在任何资源组里的查询走内置的 `default_wg`。

## StarRocks 管理：体检、参数、用户、查询、存储

### 体检

`srctl doctor`（只读）除了节点、Pod、ASG，还检查 StarRocks 内部状态：

| 检查 | 不正常时 |
|---|---|
| Follower 回放落后（各 FE `ReplayedJournalId` 之差 > 10000，`DOCTOR_FOLLOWER_LAG`） | 经这台 FE 的查询看到旧元数据（如 `No alive backend`） |
| checkpoint（Leader 的 `meta_log_count` > 150000，正常每 50000 条做一次 image） | FE 重启回放慢、BDB 变大；常见原因是 FE 堆不够做 checkpoint |
| 最大 compaction 分数（> 100 警告，> 1000 故障） | > 100 导入被限速，> 2000 拒绝导入 |
| 卡住的 compaction（开始超过 30 分钟未结束，`DOCTOR_COMPACTION_STUCK_SECONDS`） | 可用区故障时子任务挂在不可达的 CN 上，到 `lake_compaction_default_timeout_second` 才放弃 |
| 暂停的 Routine Load、存储卷（默认、启用、指向本集群的桶） | |
| 参数漂移（`srctl config check`） | 见下 |
| 可选组件（`DOCTOR_EXPECT` 里列出的没开时警告） | |

同样的指标由 sr-monitor 写进 CloudWatch 并配了告警，见 [monitoring.md](monitoring.md#告警)。

### 参数

```bash
srctl config show                                  # 持久化的覆盖参数
srctl config get fe qe_slow_log_ms                 # 每台 FE 的当前值、能否在线修改
srctl config set fe qe_slow_log_ms=3000            # 所有 FE 在线生效，写进 config.fe.conf
srctl config set cn lake_compaction_stream_buffer_size_bytes=2097152   # 所有 CN
srctl config unset fe qe_slow_log_ms               # 去掉覆盖
srctl deploy                                       # 把持久化的参数写进 fe.conf / cn.conf（滚动重启）
srctl config check                                 # 覆盖文件、已部署的 conf、每个节点的实际值是否一致
```

- 在线修改只改内存，Pod 一重启就回到 conf 里的值。所以 `set` 同时写进和 `config.env` 放在一起的 `config.fe.conf` / `config.cn.conf`（不进 git），`srctl deploy` 把它们追加到 conf。没 deploy 之前 `check` 和 `doctor` 会提示。
- 不要直接用 `ADMIN SET FRONTEND CONFIG`：重启就丢，doctor 会报漂移。
- 不能在线修改的参数只写文件，deploy 后生效。由 `config.env` 变量决定的参数（如 `LAKE_COMPACTION_TIMEOUT_SECONDS`）在 `config.env` 里改。

### 用户

密码随机生成，只存在 K8s Secret `sr-user-<用户名>` 里，命令不打印密码。

```bash
srctl user create bi_reader --read sales,dim        # 库里所有表（含以后新建的）SELECT
srctl user create flink_sink --write sales          # SELECT/INSERT/UPDATE/DELETE
srctl user create analyst --role bi_role            # 授角色并设为默认角色（资源组按角色生效）
srctl user list                                     # 所有用户、授权、密码是否由 srctl 管理
srctl user password flink_sink                      # 给出取密码的 kubectl 命令
srctl user passwd flink_sink                        # 换密码；客户端要重新读 Secret
srctl user drop analyst --yes
```

- 运维用户 `sr_ops`（内置角色 `cluster_admin`：能管节点、做 `CREATE IMAGE`，读不到业务数据、不能管用户）由 deploy 自动创建。CN 的 preStop 和元数据备份 CronJob 用它；sr_ops 不可用时 preStop 退回 root（`prestop.log` 记录用的是哪个用户）。root 仍用于 Operator 初始化、CN 启动时自注册和 srctl 本身。
- `srctl rotate-root-password` 同时轮换 root 和 sr_ops（`--root-only` 只换 root）：生成新密码，`ALTER USER`，更新 Secret，再等每个 CN 挂载的密码文件刷新（kubelet 同步约 1 分钟）。CN preStop 读的是这个文件，不是启动时的环境变量，所以不用重启 Pod。sr-monitor 和 autoheal 只读 FE 的 HTTP 指标和 K8s API，不用密码。
- 审计日志里 `CREATE/ALTER USER ... IDENTIFIED BY` 的密码被替换成 `'*XXX'`；但**语句执行失败时 fe.log 的 WARN 会带原始语句**，所以不要手工试错密码相关的语句，用 `srctl user`。

### 查询

```bash
srctl queries                                   # 所有 FE 上正在执行的查询（按运行时间排序）；--all 含空闲连接
srctl queries kill fe-1/513                     # KILL QUERY；--connection 断开连接
srctl queries kill-user etl --min-seconds 600   # 某用户运行超过 10 分钟的查询，加 --yes 才执行
srctl queries slow --hours 24 --min-ms 10000    # 慢查询（Logs Insights 查审计日志）
srctl queries top --hours 24                    # 按语句汇总：次数、总耗时、P99、平均扫描量
srctl queries errors --hours 24                 # 失败查询按用户和错误码汇总
```

连接属于某一台 FE，`SHOW PROCESSLIST` 和 `KILL` 只对连到这台 FE 的连接有效，所以逐台 FE 执行。`slow` / `top` / `errors` 要求开了日志外送。

处理一条拖垮集群的查询：`srctl queries` 找到它 → `kill` → `srctl queries top` 看是不是同一类语句反复出现 → 把那个用户放进有 `big_query_cpu_second_limit` 的资源组（`srctl workload`），或给用户设 `query_timeout`。

### 存储

`srctl storage [--top N] [--exact]`：每个库、表的数据量（`information_schema.partitions_meta`，当前可见版本）、S3 桶的 CloudWatch 用量（每天更新一次，含历史版本）、非数据前缀（元数据备份等），以及决定两者差值的设置（vacuum 宽限期、回收站保留时间、桶的历史版本过期天数）。

`--exact` 直接列数据前缀下的对象，算出「不在任何可见表里」的数据量，对象多时要几分钟。差值大的常见原因：刚 DROP 的表和库还在回收期内（`catalog_trash_expire_second`），compaction 换下来的旧文件还在 vacuum 宽限期或 S3 历史版本里。
