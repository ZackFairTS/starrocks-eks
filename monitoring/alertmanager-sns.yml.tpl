# Alertmanager 示例：把 service=starrocks 的告警发到 SNS 主题，SNS 再分发到邮件、短信、Lambda 或聊天机器人。
# 合并进已有 alertmanager.yml 的 route.routes 和 receivers。
# Alertmanager 用 AWS 默认凭证链签名（EC2 实例角色 / IRSA / 环境变量），所需权限见 alertmanager-sns-policy.json。
route:
  receiver: default                    # 你已有的默认接收方
  routes:
    - matchers: [ 'service="starrocks"' ]
      receiver: starrocks-sns
      group_by: [cluster, alertname]
      group_wait: 10s
      group_interval: 1m
      repeat_interval: 1h
receivers:
  - name: default
  - name: starrocks-sns
    sns_configs:
      - topic_arn: __SNS_TOPIC_ARN__
        sigv4: { region: __REGION__ }
        send_resolved: true
        subject: '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.cluster }})'
        message: |
          {{ range .Alerts }}{{ .Labels.severity | toUpper }} {{ .Labels.alertname }}
          {{ .Annotations.summary }}
          处理：{{ .Annotations.action }}
          开始：{{ .StartsAt }}
          {{ end }}
