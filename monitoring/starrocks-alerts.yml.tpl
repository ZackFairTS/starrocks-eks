# StarRocks 集群 __CLUSTER__ 的告警规则：放进 Prometheus 的 rule_files。
# 每条告警带 service=starrocks、cluster、severity 标签，Alertmanager 按这些标签路由到通道；
# annotations.action 写明该执行的命令（srctl 在部署目录下）。
groups:
  - name: starrocks-__CLUSTER__
    rules:
      - alert: StarRocksNoFELeader
        # 没有任何 FE 报告自己是 Leader：FE 全挂、FE 指标抓不到、或者正在选主
        expr: absent(node_info{cluster="__CLUSTER__", type="is_master"} == 1)
        for: 30s
        labels: { service: starrocks, cluster: __CLUSTER__, severity: critical }
        annotations:
          summary: "__CLUSTER__：没有 FE Leader，读写和 DDL 都不可用"
          action: "srctl doctor；单 FE 且元数据损坏时按手册执行 srctl restore"

      - alert: StarRocksFETargetDown
        expr: up{cluster="__CLUSTER__", role="fe"} == 0
        for: 1m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: critical }
        annotations:
          summary: "__CLUSTER__：FE {{ $labels.instance }} 指标抓不到（进程或节点故障）"
          action: "srctl doctor"

      - alert: StarRocksCNAllDown
        expr: max(node_info{cluster="__CLUSTER__", type="cn_node_num", state="alive"}) == 0
        for: 30s
        labels: { service: starrocks, cluster: __CLUSTER__, severity: critical }
        annotations:
          summary: "__CLUSTER__：没有可用的 CN，查询和写入全部失败"
          action: "开启 autoheal 时会自动补回；否则执行 srctl doctor。需要承接全量负载时执行 srctl scale 8"

      - alert: StarRocksCNBelowRegistered
        # FE 里登记的 CN 有不存活的（缩容会先 DROP，所以不会误报）
        expr: |
          max(node_info{cluster="__CLUSTER__", type="cn_node_num", state="alive"})
            < max(node_info{cluster="__CLUSTER__", type="cn_node_num", state="total"})
        for: 2m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：有 CN 不可用（alive {{ $value }}）"
          action: "srctl doctor"

      - alert: StarRocksCNTargetDown
        expr: up{cluster="__CLUSTER__", role="cn"} == 0
        for: 1m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：CN {{ $labels.instance }} 指标抓不到"
          action: "srctl doctor"

      - alert: StarRocksQueryErrorRateHigh
        expr: |
          sum(rate(starrocks_fe_query_err{cluster="__CLUSTER__"}[5m]))
            / sum(rate(starrocks_fe_query_total{cluster="__CLUSTER__"}[5m])) > 0.05
          and sum(rate(starrocks_fe_query_total{cluster="__CLUSTER__"}[5m])) > 0.2
        for: 5m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：查询失败率 {{ $value | humanizePercentage }}"
          action: "看 Grafana 总览的查询面板，再查 FE 的 fe.audit.log"

      - alert: StarRocksLoadTxnFailed
        expr: sum(increase(starrocks_fe_txn_failed{cluster="__CLUSTER__"}[10m])) > 0
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：10 分钟内有 {{ $value }} 个导入事务失败"
          action: "检查写入方（MSF / Flink 作业）和 SHOW PROC '/transactions'"

      - alert: StarRocksFEHeapHigh
        expr: |
          jvm_heap_size_bytes{cluster="__CLUSTER__", type="used"}
            / ignoring(type) jvm_heap_size_bytes{cluster="__CLUSTER__", type="max"} > 0.85
        for: 10m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：FE {{ $labels.instance }} 堆内存使用 {{ $value | humanizePercentage }}"
          action: "调大 config.env 的 FE_JVM_HEAP / FE_MEM_LIMIT 后执行 srctl deploy"

      - alert: StarRocksFECheckpointStuck
        # 自上次 image 以来的元数据日志条数。默认每 5 万条做一次 checkpoint，持续偏大说明 checkpoint 失败，
        # FE 重启和元数据恢复都会变慢
        expr: max(starrocks_fe_meta_log_count{cluster="__CLUSTER__"}) > 150000
        for: 30m
        labels: { service: starrocks, cluster: __CLUSTER__, severity: warning }
        annotations:
          summary: "__CLUSTER__：FE 元数据 checkpoint 可能卡住（{{ $value }} 条未合并）"
          action: "查 FE 日志里的 checkpoint 错误；单 FE 时立即执行 srctl backup"
