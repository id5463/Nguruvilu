#!/bin/bash
# 真正的切换：先杀看门狗（v1 的 restart 包），再杀 v1，再起 v2。
# 顺序错了就是死循环：v1 被杀 → ngu-restart 立刻拉起来 → v2 绑不上 8088。
set -u

echo "=== 1. 停看门狗与 v1 的包进程 ==="
pkill -9 -f 'ngu-restart' 2>/dev/null && echo "  ngu-restart 已停" || echo "  ngu-restart 本来没在跑"
pkill -9 -f 'ngu-long-horizon' 2>/dev/null && echo "  ngu-long-horizon 已停" || true
pkill -9 -f 'ngu-delegate' 2>/dev/null && echo "  ngu-delegate 已停" || true
sleep 1

echo "=== 2. 停 v1 ==="
pkill -9 -f 'ngu-desktop --serve' 2>/dev/null || true
sleep 2
if ss -ltn | grep -q ':8088'; then
  echo "  8088 还被占着："
  ss -ltnp 2>/dev/null | grep ':8088' || true
else
  echo "  8088 已空"
fi

echo "=== 3. 等 3 秒确认没有被看门狗复活 ==="
sleep 3
ss -ltn | grep ':8088' && echo "  又被占回来了！" || echo "  仍然空"

echo "=== 4. 起 v2 ==="
cd /home/ubuntu/guruvilu2 || exit 1
setsid nohup ./ngu --serve 0.0.0.0:8088 >> serve8088.log 2>&1 < /dev/null &
sleep 8
ss -ltn | grep ':8088' || echo "  8088 没监听（v2 起不来）"
curl -s --max-time 8 http://127.0.0.1:8088/api/version
echo

echo "=== 5. 回合冒烟（给它 90 秒）==="
curl -s --max-time 10 -X POST http://127.0.0.1:8088/api/prompt \
  -H 'Content-Type: application/json' -d '{"text":"只回答两个字：在线"}'
echo
for i in $(seq 1 18); do
  sleep 5
  curl -s --max-time 15 'http://127.0.0.1:8088/api/poll?since=0' -o /tmp/poll.json
  n=$(python3 -c "
import json
try:
    d=json.load(open('/tmp/poll.json'))
except Exception:
    print(-1); raise SystemExit
evs=d.get('events') or []
print(len(evs))
" 2>/dev/null)
  echo "  第 $i 次：事件数 $n"
  [ "$n" != "0" ] && [ "$n" != "-1" ] && break
done

echo "=== 6. 事件明细 ==="
python3 - <<'PY'
import json
try:
    d = json.load(open('/tmp/poll.json'))
    kinds = {}
    for ev in (d.get('events') or []):
        try:
            k = json.loads(ev).get('ev')
        except Exception:
            k = 'unparsed'
        kinds[k] = kinds.get(k, 0) + 1
    print(' ', kinds)
except Exception as exc:
    print('  解析失败:', exc)
PY
echo "=== 7. 日志尾 ==="
tail -8 /home/ubuntu/guruvilu2/serve8088.log | tr -d '\000' | cut -c1-140
