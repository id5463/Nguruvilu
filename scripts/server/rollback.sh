#!/bin/bash
# 回滚：把服务退回 v1（原样参数：cwd=/home/ubuntu, --serve 0.0.0.0:8088 --token x --ui ui）。
# 出事就跑这个：bash /home/ubuntu/guruvilu2/rollback.sh
set -u
echo "=== 停掉 v2 ==="
pkill -f 'guruvilu2/ngu --serve' 2>/dev/null
sleep 2
pgrep -f 'guruvilu2/ngu --serve' >/dev/null && echo "v2 还在！" || echo "v2 已停"

echo "=== 起回 v1 ==="
cd /home/ubuntu || exit 1
setsid nohup /home/ubuntu/Nguruvilu/desktop/target/release/ngu-desktop \
  --serve 0.0.0.0:8088 --token x --ui ui >> /home/ubuntu/v1-restart.log 2>&1 < /dev/null &
sleep 7

ss -ltn | grep ':8088' || echo "8088 没监听"
curl -s --max-time 8 -o /dev/null -w 'index http=%{http_code}\n' http://127.0.0.1:8088/
