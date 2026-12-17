#!/bin/bash
# 服务器端：换内核 lua/（74 个文件）并重启。**不编译**。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash deploy-kernel.sh b2-lua-45.tgz
# 先解到临时目录、数够 50 个 lua 才换 —— 以前是"先 rm -rf $R/lua 再解包"，
# 包缺失/损坏时会把服务器上的内核清空（踩过一次），所以改成这个顺序。
set -u
R=/home/ubuntu/guruvilu2
PACK=$1
[ -f "$PACK" ] || { echo "包不在：$PACK（先上传；$R/lua 没动）"; exit 1; }

TMP=$(mktemp -d)
tar -xzf "$PACK" -C "$TMP" --strip-components=1 || { echo "解包失败：$R/lua 没动"; rm -rf "$TMP"; exit 1; }
COUNT=$(find "$TMP" -name '*.lua' | wc -l)
if [ "$COUNT" -lt 50 ]; then
  echo "解出来只有 $COUNT 个 lua，不对，放弃（$R/lua 没动）"
  rm -rf "$TMP"; exit 1
fi
echo "  lua 文件数: $COUNT"

rm -rf "$R/lua" && mv "$TMP" "$R/lua" || { echo "换目录失败：$R/lua 可能不完整，手工处理"; exit 1; }
echo "=== 重启 ==="
sudo systemctl restart ngu-serve.service
sleep 9
systemctl is-active ngu-serve.service
curl -s --max-time 8 http://127.0.0.1:8088/api/version | head -c 140; echo
rm -f "$PACK"
