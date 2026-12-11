#!/bin/bash
# 诊断 + 修：把 stream_idle_secs 调到 45，重启 v2，再试一次回合。
set -u
CFG=/home/ubuntu/.nguruvilu/settings.json

echo "=== 改之前 ==="
python3 - "$CFG" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for k in ('stream_idle_secs', 'model', 'base_url', 'proxy', 'tool_timeout_secs'):
    print(' ', k, '=', d.get(k, '(缺)'))
net = d.get('network') or {}
print('  network.streamIdleSecs =', net.get('streamIdleSecs', '(缺)'))
print('  network.requestTimeoutSecs =', net.get('requestTimeoutSecs', '(缺)'))
PY

echo "=== 改成 45 秒（缺的键补上）==="
cp -a "$CFG" "$CFG.bak-pre-v2-$(date +%Y%m%d-%H%M%S)"
python3 - "$CFG" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['stream_idle_secs'] = 45
net = d.get('network')
if isinstance(net, dict):
    net['streamIdleSecs'] = 45
    net.setdefault('requestTimeoutSecs', 300)
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=2)
print('  stream_idle_secs =', d['stream_idle_secs'])
PY

echo "=== 重启 v2（按真实 cmdline 匹配）==="
pkill -9 -f 'ngu --serve' 2>/dev/null
sleep 2
pgrep -f 'ngu --serve' >/dev/null && echo "还在！" || echo "已停干净"
cd /home/ubuntu/guruvilu2 || exit 1
setsid nohup ./ngu --serve 0.0.0.0:8088 >> serve8088.log 2>&1 < /dev/null &
sleep 7
echo "  pid=$(pgrep -f 'ngu --serve' | head -1)"
curl -s --max-time 8 http://127.0.0.1:8088/api/version
echo
echo "=== 试一次回合（留 90 秒给它）==="
curl -s --max-time 10 -X POST http://127.0.0.1:8088/api/prompt \
  -H 'Content-Type: application/json' \
  -d '{"text":"只回答两个字：在线"}' > /tmp/post.json 2>&1
cat /tmp/post.json
echo
sleep 25
curl -s --max-time 20 'http://127.0.0.1:8088/api/poll?since=0' -o /tmp/poll.json -w 'poll http=%{http_code} bytes=%{size_download}\n'
python3 - <<'PY'
import json
try:
    d = json.load(open('/tmp/poll.json'))
    evs = d.get('events') or []
    kinds = {}
    for ev in evs:
        try:
            k = json.loads(ev).get('ev')
        except Exception:
            k = 'unparsed'
        kinds[k] = kinds.get(k, 0) + 1
    print('  事件 =', kinds)
except Exception as exc:
    print('  解析失败:', exc)
PY
echo "=== 日志尾 ==="
tail -6 /home/ubuntu/guruvilu2/serve8088.log
