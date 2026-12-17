#!/bin/bash
# 服务器端：换入口二进制并重启。**不编译**（二进制在本地 WSL 编好上传）。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash swap-binary.sh b2-bin-44
# 注意：
#   · 只 systemctl restart 入口 —— 工作进程是 setsid 起的，不跟着死，也不去 kill 它们；
#   · 先确认包在；备份旧二进制，只留最新 3 个（服务器根盘余量只有 ~2GB）。
set -u
R=/home/ubuntu/guruvilu2
NEW=$1
[ -f "$NEW" ] || { echo "包不在：$NEW（先上传，别空跑）"; exit 1; }
cd "$R" || exit 1

TS=$(date +%Y%m%d-%H%M%S)
cp -a "$R/ngu" "$R/ngu.prev-$TS" && echo "备份：$R/ngu.prev-$TS"
mv "$NEW" "$R/ngu" && chmod +x "$R/ngu" || { echo "换二进制失败"; exit 1; }
sha256sum "$R/ngu"
"$R/ngu" --version | tail -1

echo "=== 重启入口（工作进程不受影响）==="
sudo systemctl restart ngu-serve.service
sleep 9
systemctl is-active ngu-serve.service
curl -s --max-time 8 http://127.0.0.1:8088/api/version | head -c 140; echo

ls -1t "$R"/ngu.prev-* 2>/dev/null | tail -n +4 | xargs -r rm -f
echo "=== 进程 ==="
pgrep -af 'guruvilu2/ngu' | sed 's/.*ngu/ngu/' | cut -c1-80
