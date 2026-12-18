#!/bin/bash
# CN preStop（ConfigMap sr-cn-hooks 挂到 /opt/starrocks/cn/hooks，由 02-deploy-starrocks.sh 创建）。
# 3.3 的 FE 不感知 CN 退出，会继续把新查询发给正在退出的 CN，所以 CN 退出前先从 FE 摘掉自己。
# 摘除前要确认「其他 CN 在每一台 FE 上都是 Alive」：
#   - 滚动更新时新 CN Pod Ready 了，但 FE 要等下一次心跳才认为它存活；
#   - Alive 由 Leader 的心跳写进元数据日志，Follower 回放有延迟（实测 FE 同时滚动时晚了 5 秒），
#     只问一台 FE 时，Leader 已经看到新 CN 存活、Follower 还没有，摘掉旧 CN 后经 Follower 的查询报
#     「No alive backend or compute node」（实测 4 次查询失败）。
# 所以逐台询问所有 Alive 的 FE，连续 2 次都满足才摘除；查询失败不算「没有其他 CN」。
# 只有自己一台 CN 时（所有 FE 都看不到其他 CN），连续 15 次确认后直接摘除。最多等 WAIT 秒。
me="$(hostname -f)"
# 用运维用户 sr_ops（cluster_admin，见 scripts/sr-user.sh）；它还没建好或密码不对时退回 root
U=root; [ -s /opt/starrocks/cn/root-pw/password ] && export MYSQL_PWD="$(cat /opt/starrocks/cn/root-pw/password)"
if [ -s /opt/starrocks/cn/ops-pw/password ] && MYSQL_PWD="$(cat /opt/starrocks/cn/ops-pw/password)" \
     timeout 10 mysql --connect-timeout 3 -h "$FE_SERVICE_NAME" -P "${FE_QUERY_PORT:-9030}" -usr_ops -e 'SELECT 1' >/dev/null 2>&1; then
  U=sr_ops; MYSQL_PWD="$(cat /opt/starrocks/cn/ops-pw/password)"
fi
WAIT=__WAIT__; DRAIN=__DRAIN__
say() { echo "preStop: $*" >/proc/1/fd/1; echo "$(date +%FT%T) $*" >>/opt/starrocks/cn/log/prestop.log; }   # 日志目录在节点盘上，Pod 删除后还在
q() { timeout 10 mysql --connect-timeout 3 -h "$1" -P "${FE_QUERY_PORT:-9030}" -u"$U" -B -e "$2" 2>/dev/null; }

# 输出 ok|wait|alone|err 之一
check() {
  local fes fe st n=0 alone=0 res=ok
  fes="$(q "$FE_SERVICE_NAME" 'SHOW FRONTENDS' | awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $h["Alive"]=="true"{print $h["IP"]}')"
  [ -n "$fes" ] || { echo err; return; }
  for fe in $fes; do
    st="$(q "$fe" 'SHOW COMPUTE NODES' | awk -F'\t' -v me="$me" 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;ok=1;next} $h["IP"]!=me{t++; if($h["Alive"]=="true")a++} END{if(ok) print t+0, a+0}')"
    [ -n "$st" ] || { echo err; return; }
    set -- $st; n=$((n+1))
    if [ "$1" -eq 0 ]; then alone=$((alone+1)); elif [ "$2" -lt "$1" ]; then res=wait; fi
  done
  if [ "$alone" -eq "$n" ]; then echo alone; elif [ "$alone" -gt 0 ]; then echo wait; else echo $res; fi
}

say "start (user $U)"
good=0; solo=0; last=""
for i in $(seq 1 "$WAIT"); do
  r="$(check)"
  case "$r" in
    ok) good=$((good+1)); solo=0 ;;
    alone) solo=$((solo+1)); good=0 ;;
    *) good=0; solo=0 ;;
  esac
  [ "$r" != "$last" ] && say "check=$r (t=${i}s)"; last="$r"
  [ "$good" -ge 2 ] && break
  [ "$solo" -ge 15 ] && break
  sleep 1
done
[ "$good" -ge 2 ] || [ "$solo" -ge 15 ] || say "gave up waiting for other CN after ${WAIT}s (last check=$r)"
q "$FE_SERVICE_NAME" "ALTER SYSTEM DROP COMPUTE NODE \"$me:9050\"" >/proc/1/fd/1 2>&1 && say "dropped $me from FE"
sleep "$DRAIN"
exec /opt/starrocks/cn/bin/stop_cn.sh -g
