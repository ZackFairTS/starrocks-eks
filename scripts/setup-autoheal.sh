#!/usr/bin/env bash
# 部署 / 关闭集群内的自动修复 autoheal（逻辑见 autoheal/autoheal.sh）。可重复运行。
# 用法：setup-autoheal.sh [on|off|dry-run]
#   on       部署并启用（默认）
#   dry-run  部署，但只记录将要执行的动作，不真正执行
#   off      删除 Deployment、权限和 IAM 角色
# 需要的 AWS 权限通过 IRSA 授予：ec2:DescribeInstances、autoscaling:DescribeAutoScalingInstances、
# 本集群 ASG 上的 autoscaling:SetInstanceHealth（按 eks:cluster-name 标签限定），可选 sns:Publish 到告警主题。
source "$(dirname "$0")/lib.sh"
mode="${1:-on}"
SA=sr-autoheal

if [[ "$mode" == off ]]; then
  kc delete deployment sr-autoheal --ignore-not-found >/dev/null
  kc delete configmap sr-autoheal-script --ignore-not-found >/dev/null
  kc delete role,rolebinding sr-autoheal --ignore-not-found >/dev/null
  kubectl delete clusterrole,clusterrolebinding sr-autoheal --ignore-not-found >/dev/null
  remove_irsa "$NAMESPACE" "$SA"
  aws cloudwatch delete-alarms --alarm-names "${CLUSTER_NAME}-autoheal-down"
  log "autoheal removed (Deployment, permissions, IAM role, autoheal-down alarm)"; exit 0
fi
dry=false; [[ "$mode" == dry-run ]] && dry=true

TOPIC_ARN=""
if [[ "${ALERT_SNS_TOPIC:-}" != none ]]; then
  TOPIC_ARN="$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':${ALERT_SNS_TOPIC:-${CLUSTER_NAME}-alerts}')].TopicArn | [0]" --output text)"
  [[ "$TOPIC_ARN" == None ]] && TOPIC_ARN=""
fi

if true; then
  log "IRSA role ${CLUSTER_NAME}-autoheal (create or update)"
  sns_stmt=""
  [[ -n "$TOPIC_ARN" ]] && sns_stmt="
          - { Effect: Allow, Action: [\"sns:Publish\"], Resource: \"$TOPIC_ARN\" }"
  cfg="$WORK_DIR/autoheal-irsa.yaml"
  cat > "$cfg" <<YAML
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata: { name: ${CLUSTER_NAME}, region: ${AWS_REGION} }
iam:
  withOIDC: true
  serviceAccounts:
    - metadata: { name: ${SA}, namespace: ${NAMESPACE} }
      roleName: ${CLUSTER_NAME}-autoheal
      attachPolicy:
        Version: "2012-10-17"
        Statement:
          - { Effect: Allow, Action: ["ec2:DescribeInstances", "autoscaling:DescribeAutoScalingInstances", "autoscaling:DescribeLifecycleHooks"], Resource: "*" }
          - { Effect: Allow, Action: ["cloudwatch:PutMetricData"], Resource: "*", Condition: { StringEquals: { "cloudwatch:namespace": "StarRocks/${CLUSTER_NAME}" } } }
          - Effect: Allow
            Action: ["autoscaling:SetInstanceHealth", "autoscaling:CompleteLifecycleAction"]
            Resource: "*"
            Condition: { StringEquals: { "autoscaling:ResourceTag/eks:cluster-name": "${CLUSTER_NAME}" } }${sns_stmt}
YAML
  if kc get sa "$SA" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null | grep -q arn; then
    eksctl update iamserviceaccount -f "$cfg" --approve >/dev/null
  else
    eksctl create iamserviceaccount -f "$cfg" --approve >/dev/null
  fi
fi

kc create configmap sr-autoheal-script --from-file=autoheal.sh="$ROOT_DIR/autoheal/autoheal.sh" \
  --dry-run=client -o yaml | kc apply -f - >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: sr-autoheal }
rules:
  - { apiGroups: [""], resources: [nodes], verbs: [get, list] }
  - { apiGroups: [storage.k8s.io], resources: [volumeattachments], verbs: [get, list, delete] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: sr-autoheal }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: sr-autoheal }
subjects: [{ kind: ServiceAccount, name: ${SA}, namespace: ${NAMESPACE} }]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: sr-autoheal, namespace: ${NAMESPACE} }
rules:
  - { apiGroups: [""], resources: [pods, persistentvolumeclaims], verbs: [get, list] }
  - { apiGroups: [""], resources: [pods], verbs: [delete] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: sr-autoheal, namespace: ${NAMESPACE} }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: sr-autoheal }
subjects: [{ kind: ServiceAccount, name: ${SA}, namespace: ${NAMESPACE} }]
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: sr-autoheal, namespace: ${NAMESPACE}, labels: { app: sr-autoheal } }
spec:
  replicas: 1
  strategy: { type: Recreate }
  selector: { matchLabels: { app: sr-autoheal } }
  template:
    metadata:
      labels: { app: sr-autoheal }
      annotations: { script-hash: "$(sha256sum "$ROOT_DIR/autoheal/autoheal.sh" | cut -c1-16)" }
    spec:
      serviceAccountName: ${SA}
      # 可以跑在 FE 或 CN 节点上；所在节点故障时 30 秒内换到别的节点（默认要 5 分钟）
      tolerations:
        - { key: starrocks/role, operator: Equal, value: cn, effect: NoSchedule }
        - { key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
        - { key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference: { matchExpressions: [{ key: starrocks/role, operator: In, values: [fe] }] }
      containers:
        - name: autoheal
          image: $(image_ref tools)
          command: [sh, /scripts/autoheal.sh]
          env:
            - { name: CLUSTER_NAME, value: "${CLUSTER_NAME}" }
            - { name: NAMESPACE, value: "${NAMESPACE}" }
            - { name: AWS_REGION, value: "${AWS_REGION}" }
            - { name: SNS_TOPIC_ARN, value: "${TOPIC_ARN}" }
            - { name: NOTREADY_SECONDS, value: "${AUTOHEAL_NOTREADY_SECONDS:-30}" }
            - { name: MAX_PARALLEL, value: "${AUTOHEAL_MAX_PARALLEL:-1}" }
            - { name: MAX_ACTIONS_PER_HOUR, value: "${AUTOHEAL_MAX_ACTIONS_PER_HOUR:-3}" }
            - { name: DRY_RUN, value: "${dry}" }
            - { name: HEAL_ROLES, value: "${AUTOHEAL_ROLES:-cn}" }
          resources: { requests: { cpu: 20m, memory: 64Mi }, limits: { memory: 256Mi } }
          volumeMounts:
            - { name: script, mountPath: /scripts }
      volumes:
        - { name: script, configMap: { name: sr-autoheal-script } }
YAML
kc rollout status deployment/sr-autoheal --timeout=180s >/dev/null
kc get deploy sr-monitor >/dev/null 2>&1 && ! aws cloudwatch describe-alarms --alarm-names "${CLUSTER_NAME}-autoheal-down" --query 'MetricAlarms[0].AlarmName' --output text | grep -q autoheal \
  && log "alarms are on: run srctl alarms once more to add the autoheal-down alarm"
log "autoheal running (dry_run=$dry, sns=$([[ -n "$TOPIC_ARN" ]] && echo on || echo off)); logs: kubectl -n $NAMESPACE logs deploy/sr-autoheal -f"
