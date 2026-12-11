#!/bin/bash
# 把新二进制换上去并重启 v2。只做"放文件 + 起进程"，不编译。
set -u
BIN=/home/ubuntu/guruvilu2/ngu

echo "=== 1. 留一份旧的（回滚用）==="
if [ -f "$BIN" ]; then
  cp -a "$BIN" "$BIN.prev-$(date +%Y%m%d-%H%M%S)"
  ls -l /home/ubuntu/guruvilu2/ngu.prev-* | tail -2
fi

echo "=== 2. 换新的 ==="
mv /home/ubuntu/guruvilu2/ngu.new "$BIN"
chmod +x "$BIN"
sha256sum "$BIN"
"$BIN" --version | tail -1

echo "=== 3. 重启（看门狗先停，否则 v1 会回来抢 8088）==="
pkill -9 -f 'ngu-restart' 2>/dev/null || true
pkill -9 -f 'ngu --serve' 2>/dev/null || true
sleep 2
ss -ltn | grep ':8088' && echo "8088 还被占" || echo "8088 已空"

cd /home/ubuntu/guruvilu2 || exit 1
setsid nohup "$BIN" --serve 0.0.0.0:8088 >> serve8088.log 2>&1 < /dev/null &
sleep 8

echo "=== 4. 自检 ==="
curl -s --max-time 8 http://127.0.0.1:8088/api/version
echo
BIG=$(ls -S /home/ubuntu/.nguruvilu/sessions/*.jsonl 2>/dev/null | head -1 | xargs -r basename | sed 's/\.jsonl$//')
echo "最大的会话 = $BIG"
if [ -n "$BIG" ]; then
  curl -s --max-time 30 "http://127.0.0.1:8088/api/sessions/$BIG" -o /tmp/one.json \
    -w '  默认读取：bytes=%{size_download} time=%{time_total}s\n'
  python3 - <<'PY'
import json
try:
    d = json.load(open('/tmp/one.json'))
    print('  total =', d.get('total'), 'from =', d.get('from'), 'has_more =', d.get('has_more'), '返回条数 =', len(d.get('messages') or []))
except Exception as exc:
    print('  解析失败:', exc)
PY
fi
echo "=== 5. 回合冒烟 ==="
curl -s --max-time 10 -X POST http://127.0.0.1:8088/api/prompt \
  -H 'Content-Type: application/json' -d '{"text":"只回答两个字：在线"}'
echo
for i in $(seq 1 12); do
  sleep 5
  curl -s --max-time 15 'http://127.0.0.1:8088/api/poll?since=0' -o /tmp/poll.json
  n=$(python3 -c "
import json
try:
    print(len(json.load(open('/tmp/poll.json')).get('events') or []))
except Exception:
    print(-1)
" 2>/dev/null)
  echo "  第 $i 次：事件 $n"
  [ "$n" != "0" ] && [ "$n" != "-1" ] && break
done
python3 - <<'PY'
import json
try:
    kinds = {}
    for ev in (json.load(open('/tmp/poll.json')).get('events') or []):
        try:
            k = json.loads(ev).get('ev')
        except Exception:
            k = 'unparsed'
        kinds[k] = kinds.get(k, 0) + 1
    print('  事件 =', kinds)
except Exception as exc:
    print('  解析失败:', exc)
PY
