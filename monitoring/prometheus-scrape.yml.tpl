# StarRocks 集群 __CLUSTER__ 的抓取配置：粘进集群外 Prometheus 的 prometheus.yml 的 scrape_configs 下。
# Prometheus 通过 EKS API 发现 FE/CN Pod（只读 token，只能 list/watch 命名空间 __NAMESPACE__ 的 Pod），
# 再直接抓 Pod IP：FE :8030/metrics，CN :8040/metrics（EKS 的 Pod IP 是 VPC IP，需要网络可达 + 安全组放行）。
scrape_configs:
  - job_name: starrocks-__CLUSTER__
    scrape_interval: 15s
    metrics_path: /metrics
    kubernetes_sd_configs:
      - role: pod
        api_server: __API_SERVER__
        namespaces: { names: [__NAMESPACE__] }
        authorization: { credentials_file: __CRED_DIR__/token }
        tls_config: { ca_file: __CRED_DIR__/ca.crt }
    relabel_configs:
      # 只保留 FE 的 8030 和 CN 的 8040（Pod 发现会为每个容器端口生成一个目标）
      - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_component, __meta_kubernetes_pod_container_port_number]
        regex: fe;8030|cn;8040
        action: keep
      - source_labels: [__meta_kubernetes_pod_phase]
        regex: Running
        action: keep
      - target_label: cluster
        replacement: __CLUSTER__
      - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_component]
        target_label: role
      - source_labels: [__meta_kubernetes_pod_name]
        target_label: instance
      - source_labels: [__meta_kubernetes_pod_node_name]
        target_label: node
