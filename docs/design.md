# 设计取舍

## 存储和权限

- **存算分离用 CN 代替 BE**。CN 不保存数据，扩缩容不需要迁移数据。
- **CN 缓存放在节点本地盘（hostPath），不用 EBS PVC**。CN 不会被绑定在某个可用区，扩容时也不用等 EBS 挂载。缓存丢了只会让查询暂时变慢，数据本身都在 S3 上。
- **S3 权限用 IRSA**。FE 和 CN 使用 ServiceAccount `starrocks-s3`，绑定一个只能访问本集群桶的 IAM 角色。不需要 AK/SK，也不依赖节点角色。autoheal、sr-monitor、备份 CronJob、Load Balancer Controller 各有自己的 IRSA 角色，只给需要的权限。
- **S3 存储卷部署后用 SQL 创建**。这样可以打开 `aws.s3.enable_partitioned_prefix`，把对象打散到多个前缀下，避免 S3 按前缀限流。这个选项只能在创建存储卷时设置，并且要求 LOCATIONS 只写桶根，所以每个集群用一个专用桶。
- **FE 元数据在 EBS 上，每个可用区一个 FE 节点组**。EBS 卷绑定可用区，节点组只含一个可用区的子网时，替换节点一定和卷在同一个可用区，autoheal 可以放心替换 FE 节点。
- **运行时不依赖公网**。所有镜像同步到本账号私有 ECR 并按 digest 固定（`images.lock`），AWS API 走 VPC 端点。

## 为什么不用 Cluster Autoscaler / Karpenter

它们的做法是只改 Pod 数，由 Autoscaler 自动补机器、回收空闲机器。扩容这样做没问题，问题在缩容：CN 必须按「先在 FE 里摘除 → 等在途查询 → 删 Pod → 关机器」的顺序下线，Autoscaler 不知道这个顺序。Cluster Autoscaler 按利用率回收节点，Karpenter 还会主动合并节点，都可能驱逐正在服务的 CN；ASG 自带的 AZRebalance 也会自己终止实例（所以 CN 节点组暂停了它）。

需求是故障时由人或告警触发、马上扩到 N 台，用脚本执行一条命令就有确定的结果和日志，代价是没有按负载自动扩缩。

「先摘除」现在已经做进了 CN 的 preStop，所以以后要加 Karpenter 时，它驱逐 CN 也不会让查询失败（Karpenter 本身没有测过）。两种方式都要等 EC2 开机，扩容速度是否有差别没有测过。

## 为什么 CN 退出靠 preStop，而不是外部脚本

EKS 托管节点组升级 AMI、改启动模板、缩容、AZ 再平衡时，都会 cordon 并 drain 节点。3.3 的 FE 不知道 CN 正在优雅退出，会继续往退出中的 CN 派查询，不处理时约 1/7 的查询失败。

外部脚本只能管住自己发起的下线；preStop 在 Pod 退出的任何路径上都会执行（drain、删 Pod、滚动更新、节点组升级），所以每个 CN 退出前先把自己从 FE 摘掉。只问一台 FE 不够：FE 和 CN 同时滚动时，Leader 已经看到新 CN 存活，Follower 可能晚几秒才回放到，经这台 Follower 的查询会报 `No alive backend`。所以 preStop 要确认其他 CN 在**每一台** FE 上都是 Alive，连续 2 次，再摘掉自己。

## 为什么整体恢复要关入口

恢复后表的版本号回到备份时刻，但 S3 上还留着备份之后写入产生的、同样版本号的文件。新的写入会和它们撞号，写入返回成功，数据却被静默丢弃；写入把版本号推过遗留文件之后，检查就再也发现不了冲突。所以 `restore-cluster` 先关掉所有访问入口，`check-tables --fix` 把备份之后写过的表用新 tablet 重建，然后才打开入口。

## 为什么查询排队默认不开

3.3 的查询排队由 Leader 统一分配槽位（`GlobalSlotProvider`）。开了以后每个 SELECT 都要先找 Leader，Leader 切换那几秒查询报 `Failed to allocate resource to query`。不开时，Leader 切换只影响写入和 DDL。

## 管理脚本的约定

- 每条命令都可以重复执行；能关掉的组件，关掉时删除它创建的所有东西（K8s 对象、IAM 角色和策略、告警、安全组规则）。
- 密码只存在 K8s Secret 里，不打印、不放在命令行参数里。
- 每个集群一个 kubeconfig（`.work/<集群>/kubeconfig`），脚本不看 `~/.kube/config` 的 current-context，同时管几套集群不会打错。
- `srctl doctor` 只读，给出该执行的命令；退出码可以接进巡检。

## 代码目录

```
srctl                      运维入口
config.env.example         参数模板（复制为 config.env，后者不进 git）
scripts/lib.sh             公共函数（sql、计数、kubeconfig 等）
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
scripts/replace-fe-nodegroups.sh FE 节点组蓝绿替换（srctl replace-fe-nodegroups）
scripts/setup-access.sh    Load Balancer Controller + 内网 NLB（srctl access）
scripts/setup-api-endpoint.sh  EKS API 端点收紧（srctl api-endpoint）
scripts/mirror-images.sh   镜像同步到私有 ECR，写 images.lock（srctl mirror-images）
scripts/setup-endpoints.sh VPC 接口端点（srctl endpoints）
scripts/setup-logging.sh   日志组、权限、Fluent Bit 配置（srctl logging）
scripts/setup-alarms.sh    sr-monitor + CloudWatch 告警（srctl alarms）
scripts/setup-fe-backup-cron.sh  FE 元数据定时备份 CronJob（srctl backup-cron）
scripts/restore-fe-cluster.sh    3 FE 集群整体恢复（srctl restore-cluster）
scripts/upgrade-eks.sh     EKS 升级（srctl upgrade-eks）
scripts/upgrade-starrocks.sh  StarRocks 升级/回退（srctl upgrade-starrocks）
scripts/setup-tls.sh       私有 CA、证书、ACM（srctl tls）
scripts/setup-workload.sh  查询超时、排队、资源组（srctl workload）
scripts/rotate-root-password.sh  轮换 root 和 sr_ops 密码（srctl rotate-root-password）
scripts/sr-config.sh       FE/CN 参数在线修改、持久化、漂移检查（srctl config）
scripts/sr-user.sh         用户、密码 Secret、运维用户 sr_ops（srctl user）
scripts/sr-queries.sh      当前查询、终止、慢查询/失败查询（srctl queries）
scripts/sr-storage.sh      存储报表（srctl storage）
scripts/smoke-test.sh      冒烟测试
scripts/99-destroy.sh      删除
dev/check.sh               提交前检查：语法、shellcheck、help 与命令一致、渲染（--render）
hooks/cn-prestop.sh        CN 退出前从 FE 摘掉自己（以 ConfigMap 挂进 CN）
ops/sr-monitor.sh          集群内监控（指标写 CloudWatch）
ops/fe-meta-backup.sh      备份 CronJob 的逻辑
autoheal/autoheal.sh       autoheal 的逻辑（以 ConfigMap 挂进 Pod）
logging/                   Fluent Bit 配置模板和多行解析器
monitoring/                抓取配置、告警规则、Alertmanager SNS 示例模板、Grafana 看板
access/lbc-iam-policy.json Load Balancer Controller v3.8.0 官方 IAM 策略
images/sr-tools/           运维工具镜像（aws-cli、kubectl、mysql 客户端）
images.lock                所有镜像的 ECR 路径和 digest
bench/                     TPC-H 导入和查询压测、写入压测、FE 元数据压力
.work/<集群>/              生成的 eksctl / Helm 配置、kubeconfig 和日志（不进 git）
```
