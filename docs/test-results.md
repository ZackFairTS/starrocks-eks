# 测试结果

环境：东京区（ap-northeast-1）3 个可用区，StarRocks 3.3.20，Operator 1.11.8。除特别说明外是默认的测试规格（FE m6i.xlarge × 3，CN m6i.2xlarge）。

**探测方法**：除特别说明外，一个探测程序在集群外、同 VPC，经 NLB 持续读写：每秒约 1 次查询、每 2 秒 1 次 Stream Load。表里的「查询 / 写入失败」是「失败次数 / 总次数」。

- [扩缩容](#扩缩容)
- [节点故障和自动修复](#节点故障和自动修复)
- [节点组升级与更换](#节点组升级与更换)
- [集群外访问和 Flink 写入](#集群外访问和-flink-写入)
- [升级](#升级)
- [FE 元数据恢复](#fe-元数据恢复)
- [误删恢复](#误删恢复)
- [断开 NAT](#断开-nat)
- [可用区断网](#可用区断网)
- [StarRocks 管理](#starrocks-管理)
- [监控和告警](#监控和告警)
- [生产规格](#生产规格)
- [完整生命周期和组件开关](#完整生命周期和组件开关)

## 扩缩容

m6i.2xlarge，镜像从 Docker Hub 拉取（后来改为私有 ECR）：

| 操作 | 耗时 | 期间读 / 写 / 重查询失败数 |
|---|---|---|
| 扩容 1 → 8 | 76–91 秒（节点 Ready 37–45 秒，Pod Ready 64–81 秒） | 0 / 0 / 0 |
| 缩容 8 → 1 | 空闲时 79–85 秒，满负载时 114–128 秒 | 0 / 0 / 0 |
| 唯一的 CN 宕机后立即 `srctl scale 8` | 约 65 秒恢复查询，154 秒 8 台全部可用 | 宕机期间全部失败 |
| 唯一的 CN 宕机，不处理，等 ASG 自愈 | 约 198 秒恢复查询 | 宕机期间全部失败 |
| 2 台 CN 中宕 1 台 | 自动恢复，157 秒回到 2 台 | 读 0、写 8（集中在约 20 秒内） |
| 节点组上限压到 2，再 `scale 3` | 9 秒自动把上限调到 `CN_MAX`，97 秒 3 台全部 Alive | — |

CN 镜像拉取中位数 22 秒（40 次）。

对照实验（说明为什么要先摘除、为什么暂停 AZRebalance）：

- 不在 FE 里摘除、直接删 CN Pod 缩容：21 个查询失败 3 个。
- ASG 的 AZRebalance 在缩容中自己终止了唯一在服务的 CN，查询中断约 36 秒。

## 节点故障和自动修复

**唯一的 CN 所在主机网络完全阻断**（CN 进程和 EC2 都还在；Prometheus + Alertmanager 告警）：

| 时间点 | 事件 |
|---|---|
| 0 秒 | 主机网络阻断，查询开始失败 |
| +37 秒 | `StarRocksCNAllDown` 进入 pending；+64 秒 firing，Alertmanager 发到 SNS |
| +50 秒 | K8s 判定节点 NotReady |
| +91 秒 | autoheal 把实例标记为 Unhealthy；+111 秒替换实例 InService |
| +118 秒 | autoheal 完成终止钩子、强制删除旧节点上的 CN Pod |
| +125 秒 | 新节点 Ready |
| **+154 秒** | **查询恢复** |

不开 autoheal 时：故障 4 分钟后 ASG 仍报告实例 Healthy，不会替换；节点组的终止钩子 drain 不完，CN Pod 一直卡在旧节点上。

**FE Leader 所在主机网络完全阻断**（3 FE，查询从集群里经 FE Service 每 2 秒发一次）：

| 时间点 | 事件 |
|---|---|
| 0 秒 | 主机网络阻断 |
| +11 秒 | 查询开始失败（其余 FE 还连着旧 Leader） |
| +37 秒 | 其余 FE 判定 Leader 失联；+51 秒查询恢复 |
| +62 秒 | fe-1 当选新 Leader |
| +83 秒 | autoheal 把实例标记为 Unhealthy；+105 秒同一可用区的替换实例 InService |
| +230 秒 | 旧 Leader fe-2 在新节点上挂回原来的 EBS 卷，作为 Follower 重新加入 |

**其他 FE 故障**：强杀 Leader 的 Pod，读查询没有失败，新 Leader 约 38 秒后选出，期间写入和 DDL 不可用。Leader 所在的 EC2 被终止，约 2 秒选出新 Leader，只失败了 1 个写入。

**托管节点组 drain 新节点**：替换实例拿到和旧实例相同的私有 IP 时节点名相同，节点组对旧实例的 drain 把新节点 cordon 掉（发生过一次），所以有了 `srctl recover` 的 uncordon。

## 节点组升级与更换

2 台 CN，3 台 FE：

| 操作 | 耗时 | 期间查询 / 写入失败 |
|---|---|---|
| CN 节点组蓝绿替换（单机型 → 3 机型，2 个可用区 → 3 个） | 605 秒 | 查询 0 / 299 |
| CN 节点组滚动升级（托管节点组） | 877 秒 | 查询 0 / 888，写入 0 / 444 |
| FE 节点组 fe-1a 滚动升级（Follower） | 377 秒 | 查询 0 / 186（集群内探测） |
| FE 节点组 fe-1d 滚动升级（当时 FE 还没有 preStop 等待） | 314 秒 | 查询 1 / 316（连接被重置），写入 0 / 161 |
| 逐个删除 3 个 FE Pod（加了 preStop 等待以后） | 每台约 80 秒回到 3/3 | 查询 0 / 241，写入 4 / 121 |

写入失败都发生在 Leader 退出的那一刻：新 Leader 选出要约 2.6 秒，这段时间里开启导入事务会失败。Follower 退出时 0 失败。

**CN preStop 只问一台 FE 的问题**：FE 和 CN 同时滚动时，Leader 已经看到新 CN 存活、Follower 晚约 5 秒才回放到，期间经 Follower 的查询报 `No alive backend`（4 次失败）。改成逐台 FE 确认后，同时删除 FE（含 Leader）和 CN 三轮，查询 0 / 301 失败，写入 5 / 146 失败（都在 Leader 退出后的约 10 秒内）。

## 集群外访问和 Flink 写入

客户端在集群外、同 VPC：

| 测试 | 结果 |
|---|---|
| Stream Load 直接发给 FE NLB 的 8030 | 失败：307 到 CN 内部域名，`Could not resolve host` |
| Stream Load 发给 FE Proxy NLB 的 8080 | 成功，1000 行 258 毫秒 |
| 事务型 Stream Load 经 FE Proxy（2 台 CN） | 6 / 6 成功，行数一致：同一事务的请求都到了同一台 CN |
| NLB 8443 TLS | `curl --cacert ca.crt https://<nlb>:8443/api/health` 证书校验通过 |
| 关闭 EKS 公网端点 | 约 2.5 分钟生效，期间和之后 VPC 内的 kubectl 不受影响 |

**Flink 写入**（Amazon Managed Service for Apache Flink，Flink 1.20，Kafka → StarRocks 主键表；`jdbc-url` 指向 FE NLB 的 9030，`load-url` 指向 FE Proxy NLB 的 8080）：

- 10 分钟写入 29,980 个订单（每个订单先 created 后 paid），期间删除 FE Leader Pod 一次、删除一个 CN Pod 一次。
- 最终订单数 29,980、paid 29,940，和生成器计数完全一致。
- Leader 切换时 connector 开启事务收到 502，作业整体重启 1 次，从 checkpoint 恢复，没有丢失也没有重复。删 CN 时没有任何失败。

## 升级

经 NLB 从集群外探测：

| 升级 | 耗时 | 查询失败 | 写入失败 |
|---|---|---|---|
| StarRocks 3.3.20 → 3.3.22（改版本号 + `srctl deploy`） | 357 秒 | 0 / 358 | 5 / 173 |
| StarRocks 3.3.22 → 3.3.20（回退，同上） | 260 秒 | 0 / 255 | 3 / 126 |
| `srctl upgrade-starrocks 3.3.22`（滚动部分） | 362 秒 | 0 / 504 | 3 / 256 |
| `srctl upgrade-starrocks --rollback`（滚动部分） | 274 秒 | 0 / 434 | 1 / 219 |
| Operator 1.11.8 → 1.11.7 → 1.11.8 | 两次共 224 秒（含等待 FE/CN 就绪） | 0 / 225 | 0 / 112 |
| EKS 1.35 → 1.36（`srctl upgrade-eks`：控制面 453 秒，FE 节点组每个约 6 分钟，CN 约 15 分钟） | 2548 秒 | 0 / 2546 | 1 / 1260 |

- 写入失败都在 FE Leader 重启、或 FE Proxy 所在节点被 drain 的那几秒。EKS 升级时那 1 次是 FE Proxy 连接被拒绝，之后给 FE Proxy 加了 PDB。
- 回退后数据完整；Operator 升降级没有重启 FE / CN / FE Proxy。
- `upgrade-starrocks` 拒绝跨小版本（不加 `--allow-minor` 时）和不存在的版本。

## FE 元数据恢复

`srctl restore-cluster --latest`：3 台 FE，元数据约 70 MB，压测程序全程不停地读写（模拟没人通知到的写入方）：

| | 结果 |
|---|---|
| 开始 → fe-0 作为 Leader 提供服务 | 124 秒（停 FE 34 秒、从 S3 解包 48 秒、启动 29 秒） |
| 开始 → 修复完冲突的表、打开访问入口 | 161 秒 |
| 开始 → 三台 FE 全部 Alive | 197 秒 |
| 备份之后、关闭入口之前确认成功的写入 | 26 批全部丢失（= RPO：距上次备份的时间） |
| **打开入口之后确认成功的写入** | **75 批，0 丢失** |
| 备份之前就存在的表 | 行数与备份时一致；备份之后新建的表不存在 |

对照：第一次演练没有关入口，恢复后一分钟内确认成功的 37 批写入全部丢失（版本号撞上 S3 上的遗留文件，被静默丢弃）。

## 误删恢复

| 误操作 | 结果 |
|---|---|
| `DROP TABLE` → `RECOVER TABLE` | 10 万行恢复，行数一致 |
| 删表后又建了同名新表 | 直接 RECOVER 报 `already exists`；改名后恢复成功 |
| `DROP DATABASE` → `RECOVER DATABASE` | 3 张表全部恢复 |
| `DROP TABLE … FORCE` | RECOVER 报 `Unknown table`；删除后几秒内表的 17 个文件全部被删，开了版本控制时都留作旧版本 |

## 断开 NAT

把一个可用区的子网换成一张没有 `0.0.0.0/0` 的路由表（只保留 VPC 内、对等连接和 S3 / DynamoDB 网关端点），确认这里的 Pod 访问公网超时、访问 STS 和 ECR 正常，然后 drain 并终止这个可用区的 FE 节点：

| | 结果 |
|---|---|
| 终止 → 新节点 Ready | 69 秒 |
| 终止 → FE 重新 Alive | 140 秒（FE 镜像和 Fluent Bit 镜像都从私有 ECR 拉取） |
| 新节点上 FE 的日志 | 正常送到 CloudWatch Logs |
| 期间查询 / 写入 | 查询 0 / 141，写入 0 / 70 失败 |

## 可用区断网

用网络 ACL 把一个可用区的子网整个隔离（进出全部丢弃），这个可用区里有 1 台 FE（当时是 Leader）和 1 台 CN。期间 16 个客户端并发查询、4 个写入程序持续写，外部探测一直在跑：

| | 结果 |
|---|---|
| FE | 剩下 2 台在 40 秒内选出新 Leader，之后一直正常 |
| 查询 | 断网后第 1 分钟失败 7 次（选主、连到断网可用区的连接超时），之后 9 分钟 0 失败；NLB 的 DNS 自动去掉了断网可用区的 IP |
| 写入 | 断网期间大量失败（探测的写入 42 次失败 27 次，第 5 分钟起全部失败），恢复网络 2 分钟后才正常 |
| autoheal | 没有动作：同时 2 台节点 NotReady，判断为网络问题，只发通知 |
| 恢复网络后 | 13 秒节点 Ready、CN 重新存活；80 秒 3 台 FE 全部 Alive |

写入失败的原因是卡住的 compaction 让导入被限速（见 [production.md](production.md#可用区故障)）。`CANCEL COMPACTION` 和 `DROP` 那台 CN 都没有用。把 `LAKE_COMPACTION_TIMEOUT_SECONDS` 设为 300 秒时，卡住的 compaction 在 306 秒被 abort（`timeout by txn manager`）；方案默认取 1800 秒。超时 120 秒、会重试的写入程序在第二次断网演练中 2660 批只失败 3 批。

第二次演练（断网的不是 Leader，5 分钟，90 秒时手动 DROP 断网的 CN）：FE 判定 CN 不存活（约 45 秒）后探测写入恢复，查询不受影响。手动 DROP 的 CN 在网络恢复后没有自己重新注册，删掉它的 Pod 后才回来。

## StarRocks 管理

| 测试 | 结果 |
|---|---|
| `srctl config set` 后 `srctl deploy` 滚动重启 | 值保持不变；查询 0 / 288，写入 1 / 144 失败 |
| 在一台 FE 上手工 `ADMIN SET FRONTEND CONFIG` | 3.3 同步到所有 FE；`config check` 报出 3 台都和覆盖文件不一致 |
| `srctl rotate-root-password` 后依次删掉 2 个 CN Pod | 两次 preStop 的 `DROP COMPUTE NODE` 都用新密码成功；查询 205 次、写入 103 次全部成功 |
| CN preStop 和备份 CronJob 用 `sr_ops` | `prestop.log` 记录 `user sr_ops`；备份成功 |
| 审计日志里的 `CREATE USER ... IDENTIFIED BY` | 密码显示为 `'*XXX'`；语句执行失败时 fe.log 的 WARN 带原始语句 |
| 查询排队打开时 FE 滚动重启 | 查询 3 / 243 失败（`Failed to allocate resource to query`）；关掉后同样的操作 0 失败 |
| `srctl storage --exact` | 6.1 GB 里 6.0 GB 不在可见表里：当天 DROP 的压测库还在 1 天的回收期内 |
| sr-monitor 的指标和 21 个告警 | 指标都写进了 CloudWatch，告警全部 OK |

## 监控和告警

Prometheus 3.17、Alertmanager 0.35、Grafana 13.4 跑在集群外同 VPC 的一台机器上：

- FE、CN 目标自动发现，看板 15 个面板都有数据。
- 3 次 CN 故障，每次 `StarRocksCNAllDown` 在故障后约 64 秒 firing，恢复后自动 resolved。
- SNS 主题共收到 8 条消息（Alertmanager 7 条，autoheal 1 条），0 条失败，用 SNS 的 `NumberOfMessagesPublished` 指标核对。
- 强杀唯一的 FE Pod：约 20 秒恢复，低于 30 秒阈值，不告警。
- 让 FE 从 Prometheus 消失：72 秒后 `StarRocksNoFELeader` firing，82 秒发出 SNS。

日志：30 条 Java 异常事件里 24 条带完整堆栈，其余本来就是单行。

## 生产规格

FE r7i.8xlarge × 3（每个 FE 容器 28C / 220Gi，`FE_HEAP=64g`），CN r7i.16xlarge × 3（每个 CN 容器 60C / 470Gi，根盘 400G gp3 6000 IOPS / 500 MB/s），都是 Guaranteed QoS。压测客户端在集群外同 VPC，经 NLB 连接。

**从测试规格在线换到生产规格**：

| 步骤 | 耗时 | 查询失败 | 写入失败 |
|---|---|---|---|
| `srctl replace-fe-nodegroups r7i`（3 个可用区逐个换，Leader 最后） | 818 秒 | 1 / 807 | 1 / 396 |
| `srctl replace-cn-nodegroup cn-prod`（2 台） | 525 秒 | 0 / 526 | 0 / 263 |
| `srctl deploy`（FE、CN 换成生产资源，滚动重启）+ `srctl scale 3` | 343 秒 | 4 / 334（CN preStop 只问一台 FE 的问题，已修复） | 3 / 171 |

**TPC-H 100GB**（`bench/tpch`，数据在同区域 S3，CSV 113.8 GB）：

| | 结果 |
|---|---|
| 导入（`INSERT … FILES()`，8 张表依次） | 151 秒（lineitem 6 亿行 62.5 秒） |
| 22 条查询串行，第 1 / 2 / 3 轮 | 9.5 / 8.7 / 8.9 秒（结果和 TPC-H SF100 标准答案一致；导入时数据已写进本地缓存，第 1 轮不算真正的冷启动） |
| 并发 16 客户端，5 分钟 | 6.3 QPS，P50 2.3 秒，P99 6.2 秒，0 失败 |
| 并发 64 客户端，5 分钟 | 6.0 QPS，P50 10.4 秒，P99 25 秒，0 失败（CPU 已饱和，再加并发只增加排队） |
| 并发 32 客户端 + 8 个 Stream Load 写入（每批 5 万行）同时 5 分钟 | 查询 6.0 QPS、P99 12 秒、0 失败；写入 27.8 万行/秒，1675 批 0 失败 |
| 扩容 3 → 8 台 CN（32 客户端并发查询中） | 94 秒（8 台节点 41 秒 Ready，88 秒全部 Alive）；缩回 3 台 131 秒；15 分钟里 6030 次查询 0 失败 |

CN 的 MemLimit 按容器 limit 自动计算：limit 470Gi 时 `SHOW COMPUTE NODES` 显示 380.7GB。

**FE 元数据压力**（`bench/meta_stress.py`：200 张表 × 100 个分区 × 8 个分桶 = 16 万个 tablet，再加上 TPC-H 的表）：

| | 结果 |
|---|---|
| 建表（8 个并发） | 606 秒 |
| FE 堆使用 | 每台约 3 GB（建表前 1.3–3.2 GB） |
| 元数据镜像 / 备份 | image 11 MB；`srctl backup-cron run` 44 秒，上传 33 MB |
| 重启一台 Follower | Pod 启动后 20 秒回到 Follower |
| 删除 Leader 的 Pod | preStop 等 20 秒后退出，7.6 秒选出新 Leader；查询 0 / 159，写入 3 / 79 失败（都在选主那几秒） |

**容量预留**：在一个可用区预留 1 台 m6i.2xlarge（`open` 匹配）后，新 CN 节点组在这个可用区开出的实例自动用上了预留（`CapacityReservationId` 有值，预留剩余 0）。

## 完整生命周期和组件开关

**从零开始**：用 `config.env.example`（只填 VPC 和子网）在同一个 VPC 里建一套临时集群，走完 create（1105 秒）→ logging → deploy（182 秒）→ smoke → autoheal → alarms → backup-cron → user / config / queries / storage → doctor → `destroy --delete-bucket`（885 秒），共 46 分钟。删除后没有遗留（EKS、CloudFormation 栈、IAM 角色和策略、告警、日志组、SNS、桶、EBS 卷、证书）。

**组件开关**（另一套临时集群，共 58 分钟）：

1. 只装核心（不外送日志、没有 FE Proxy）→ 冒烟通过；
2. 把所有可选组件打开 → 冒烟和 doctor 通过；
3. 再全部关掉 → 冒烟通过；
4. 比较第 1 步和第 3 步的清单（K8s 对象、集群级 RBAC、IAM 角色和内联策略、告警、日志组、安全组规则、NLB、CloudFormation 栈、本地生成的 token）：只差 Helm 自己的两条发布记录，组件加进来的约 70 项全部删干净；
5. destroy 后没有任何遗留。
