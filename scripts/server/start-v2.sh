#!/bin/bash
# 把服务器上的服务从 v1 换成 v2。
# 规矩：setsid nohup + stdin 脱离通道；v1 对 SIGTERM 不生效，要 -9。
set -u
cd /home/ubuntu/guruvilu2 || exit 1

echo "=== 停掉冒烟实例（8090，同一个 home，不能和正式实例并存）==="
pkill -f 'guruvilu2/ngu --serve' 2>/dev/null
sleep 1

echo "=== 停掉 v1（8088）==="
pkill -9 -f 'ngu-desktop --serve' 2>/dev/null
sleep 2
pgrep -f 'ngu-desktop --serve' >/dev/null && echo "v1 还在！" || echo "v1 已停"

echo "=== 起 v2 在 0.0.0.0:8088 ==="
setsid nohup ./ngu --serve 0.0.0.0:8088 >> serve8088.log 2>&1 < /dev/null &
sleep 7

echo "=== 自检 ==="
ss -ltn | grep ':8088' || echo "8088 没监听"
curl -s --max-time 8 http://127.0.0.1:8088/api/version
echo
curl -s --max-time 20 -o /dev/null -w 'sessions http=%{http_code} time=%{time_total}s\n' http://127.0.0.1:8088/api/sessions
curl -s --max-time 8 -o /dev/null -w 'index http=%{http_code}\n' http://127.0.0.1:8088/
echo "=== 内存里的会话数 ==="
curl -s --max-time 20 http://127.0.0.1:8088/api/sessions | python3 -c 'import json,sys; d=json.load(sys.stdin); print("sessions =", len(d))' 2>/dev/null
