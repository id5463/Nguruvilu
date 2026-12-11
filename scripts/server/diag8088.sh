#!/bin/bash
echo "=== 谁在听 8088 ==="
sudo -n ss -ltnp 2>/dev/null | grep ':8088' || ss -ltn | grep ':8088'
echo "=== ngu 进程 ==="
ps -eo pid,stat,etime,%cpu,args --no-headers | grep -E '[/.]ngu( |$)' | grep -v grep | head -5
echo "=== 日志里 serve 失败那一段 ==="
tail -40 /home/ubuntu/guruvilu2/serve8088.log | grep -a -A6 -B6 'traceback' | head -30
echo "=== 日志最后 12 行（去掉二进制噪声）==="
tail -12 /home/ubuntu/guruvilu2/serve8088.log | tr -d '\000' | cut -c1-160
echo "=== 端口占用与监听再确认 ==="
ss -ltn | grep -E ':(8088|8090)' || echo "8088/8090 都没有监听"
