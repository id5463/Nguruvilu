#!/bin/bash
# 把界面目录放上去并让它生效。
# 界面目录优先级：启动参数里的 dist（= cwd/ui/dist）→ 二进制旁 ui/dist → 内嵌。
# 所以放进 ~/guruvilu2/ui/dist 之后，只需要重启**一次**让进程改用它；
# 之后替换这里的文件是立刻生效的（静态文件每次请求现读磁盘）。
set -u
ROOT=/home/ubuntu/guruvilu2
echo "=== 1. 解包界面 ==="
rm -rf "$ROOT/ui"
mkdir -p "$ROOT/ui"
tar -xzf "$ROOT/ui-dist.tgz" -C "$ROOT/ui"
ls "$ROOT/ui/dist" | head -3
echo "  bundle: $(ls $ROOT/ui/dist/assets | grep -E '\.js$' | head -1)"

echo "=== 2. 重启一次让进程改从磁盘读界面 ==="
sudo systemctl restart ngu-serve.service
sleep 7
systemctl is-active ngu-serve.service

echo "=== 3. 确认它服务的是磁盘上那份 ==="
curl -s --max-time 8 http://127.0.0.1:8088/ | grep -o 'assets/index-[^"]*\.js' | head -1
echo "  磁盘上的: $(ls $ROOT/ui/dist/assets | grep -E '\.js$' | head -1)"

echo "=== 4. 之后改界面不用重启：换一个文件立刻能读到 ==="
MARK="$ROOT/ui/dist/PROOF.txt"
echo "proof-$(date +%H%M%S)" > "$MARK"
curl -s --max-time 8 -o /dev/null -w "  /PROOF.txt -> http=%{http_code}\n" http://127.0.0.1:8088/PROOF.txt
curl -s --max-time 8 http://127.0.0.1:8088/PROOF.txt
rm -f "$MARK"

echo "=== 5. 会话与大会话读取 ==="
curl -s --max-time 25 http://127.0.0.1:8088/api/sessions | python3 -c 'import json,sys; print("sessions =", len(json.load(sys.stdin)))'
BIG=$(ls -S /home/ubuntu/.nguruvilu/sessions/*.jsonl 2>/dev/null | head -1 | xargs -r basename | sed 's/\.jsonl$//')
curl -s --max-time 30 "http://127.0.0.1:8088/api/sessions/$BIG" -o /dev/null -w "  bytes=%{size_download} time=%{time_total}s\n"
