#!/bin/bash
# 服务器端：解包新界面上传包（已经在外面校验过 sha256），并自检。
set -u
PACK=$1
ROOT=/home/ubuntu/guruvilu2
echo "=== 包：$PACK ==="
sha256sum "$PACK"
rm -rf "$ROOT/ui"
mkdir -p "$ROOT/ui"
tar -xzf "$PACK" -C "$ROOT/ui" || { echo "解包失败"; exit 1; }
echo "--- 解包后 ---"
ls "$ROOT/ui/dist"
echo "  bundle: $(ls $ROOT/ui/dist/assets | grep -E '\.js$' | head -1)"
NEW=$(ls "$ROOT/ui/dist/assets" | grep -E '\.js$' | head -1)
echo "--- 站点（没重启）---"
curl -s --max-time 6 http://127.0.0.1:8088/ | grep -o 'assets/index-[^"]*\.js' | head -1
curl -s --max-time 8 -o /dev/null -w "  直接取新文件 http=%{http_code}\n" "http://127.0.0.1:8088/assets/$NEW"
echo "--- 服务还是同一个进程吗 ---"
systemctl is-active ngu-serve.service
systemctl show -p MainPID --value ngu-serve.service
rm -f "$PACK"
