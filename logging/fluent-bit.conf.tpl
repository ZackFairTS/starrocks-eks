# Fluent Bit sidecar：把 StarRocks 日志文件送到 CloudWatch Logs。__ROLE__ = fe | cn
# 读取位置记在日志目录的 .flb-<文件>.db 里，Pod 重启不会重复发送也不会漏发。
[SERVICE]
    Flush             5
    Log_Level         warn
    HTTP_Server       On
    HTTP_Listen       127.0.0.1
    HTTP_Port         2020
    Health_Check      On
    Parsers_File      /tmp/parsers.conf

__INPUTS__
