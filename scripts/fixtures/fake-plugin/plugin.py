# 最小可用的进程插件：一行 JSON 进来，一行 JSON 出去。
import json, sys

TOOLS = [{
    "name": "fake_hello",
    "description": "假插件：回一句问候，用来证明 plugin: 协议通了",
    "schema": {"type": "object", "properties": {"who": {"type": "string"}}},
}]

def reply(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        frame = json.loads(line)
    except Exception:
        continue
    op = frame.get("op")
    if op == "describe":
        reply({"op": "describe", "id": frame.get("id", 0), "tools": TOOLS, "panels": []})
    elif op == "call":
        who = (frame.get("args") or {}).get("who", "世界")
        reply({"op": "call", "id": frame.get("id", 0),
               "result": {"text": f"你好，{who}！（来自假插件）"}})
    else:
        reply({"op": op, "id": frame.get("id", 0), "error": f"不认识 {op}"})
