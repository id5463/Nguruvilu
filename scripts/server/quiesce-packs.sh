#!/bin/bash
# 停掉服务器上 v1 时代的包：它们的 plugin 协议和 v2 不一样，v2 每个都要等 30 秒
# describe 超时，7 个包就把第一轮对话拖死。
# 做法：在每个包目录里写 .ngu-disabled（v2 认这个标记），然后重启服务。
set -u
echo "=== 停用前的包 ==="
ls /home/ubuntu/.nguruvilu/packs | head -20

for dir in /home/ubuntu/.nguruvilu/packs/*/; do
  [ -d "$dir" ] || continue
  touch "$dir.ngu-disabled"
done
echo "=== 已写标记 ==="
ls /home/ubuntu/.nguruvilu/packs/*/.ngu-disabled 2>/dev/null | wc -l

echo "=== 重启 v2 ==="
bash /home/ubuntu/guruvilu2/start-v2.sh 2>&1 | tail -8
