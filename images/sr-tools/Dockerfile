# 运维工具镜像：aws-cli + kubectl + mysql 客户端 + jq。
# 给 FE 元数据保护 init 容器、autoheal、元数据备份 CronJob 用，避免运行时从公网下载任何东西。
ARG AWS_CLI_IMAGE=public.ecr.aws/aws-cli/aws-cli:2.44.2
FROM ${AWS_CLI_IMAGE}
ARG KUBECTL_VERSION=v1.35.12
RUN dnf install -y -q mariadb1011-client-utils jq tar gzip findutils procps-ng && dnf clean all \
 && curl -fsSLo /usr/local/bin/kubectl https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl \
 && echo "$(curl -fsSL https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256)  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod +x /usr/local/bin/kubectl && kubectl version --client && mysql --version
ENTRYPOINT []
