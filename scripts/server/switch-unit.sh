#!/bin/bash
# 把 ngu-serve.service 从 v1 换成 v2（v1 是 systemd 托管的，杀进程没用，必须改 unit）。
# 全部保留原有的内存限制、重启策略、日志路径。
set -u
UNIT=/etc/systemd/system/ngu-serve.service
TS=$(date +%Y%m%d-%H%M%S)
BIN=/home/ubuntu/guruvilu2/ngu

echo "=== 0. 前置检查 ==="
[ -x "$BIN" ] || { echo "v2 二进制不可执行：$BIN"; exit 1; }
"$BIN" --version | tail -1

echo "=== 1. 备份 unit（两份：/etc 和 home）==="
sudo cp -a "$UNIT" "$UNIT.bak-pre-v2-$TS"
cp -a "$UNIT" "/home/ubuntu/guruvilu2/ngu-serve.service.bak-pre-v2-$TS" 2>/dev/null || sudo cp -a "$UNIT" "/home/ubuntu/guruvilu2/ngu-serve.service.bak-pre-v2-$TS"
ls -l "$UNIT.bak-pre-v2-$TS" | head -1

echo "=== 2. 写新 unit（只改 ExecStart / WorkingDirectory，其余原样）==="
sudo tee "$UNIT" > /dev/null <<'EOF'
[Unit]
Description=nguruvilu v2 serve on :8088 (agent + phone relay link)
After=network-online.target
Wants=network-online.target

[Service]
User=ubuntu
Group=ubuntu
WorkingDirectory=/home/ubuntu/guruvilu2
ExecStart=/home/ubuntu/guruvilu2/ngu --serve 0.0.0.0:8088
Restart=always
RestartSec=5
# The machine has 2 GB of RAM. A memory-hungry agent must lose its own process,
# not take sshd and the whole box down with it.
MemoryHigh=1100M
MemoryMax=1500M
MemorySwapMax=3G
# A page that fails this many times in a minute is not a page: the unit goes
# inactive instead of restarting forever and eating the box.
StartLimitIntervalSec=120
StartLimitBurst=6
StandardOutput=append:/home/ubuntu/serve-8088.log
StandardError=append:/home/ubuntu/serve-8088.log

[Install]
WantedBy=multi-user.target
EOF

echo "=== 3. 重载并重启 ==="
sudo systemctl daemon-reload
sudo systemctl restart ngu-serve.service
sleep 8

echo "=== 4. 自检 ==="
systemctl is-active ngu-serve.service
systemctl show -p MainPID --value ngu-serve.service
ps -o pid,etime,args --no-headers -p "$(systemctl show -p MainPID --value ngu-serve.service)" | head -2
echo "--- /api/version ---"
curl -s --max-time 8 http://127.0.0.1:8088/api/version | head -c 200
echo
echo "--- 会话数 ---"
curl -s --max-time 25 http://127.0.0.1:8088/api/sessions | python3 -c 'import json,sys; print("sessions =", len(json.load(sys.stdin)))' 2>/dev/null
echo "--- 大会话读取 ---"
BIG=$(ls -S /home/ubuntu/.nguruvilu/sessions/*.jsonl 2>/dev/null | head -1 | xargs -r basename | sed 's/\.jsonl$//')
echo "  id=$BIG"
curl -s --max-time 30 "http://127.0.0.1:8088/api/sessions/$BIG" -o /tmp/one.json -w '  bytes=%{size_download} time=%{time_total}s\n'
python3 -c "
import json
d = json.load(open('/tmp/one.json'))
print('  total =', d.get('total'), 'from =', d.get('from'), 'has_more =', d.get('has_more'), '条数 =', len(d.get('messages') or []))
" 2>/dev/null
