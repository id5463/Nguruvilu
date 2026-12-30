#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""time — 按 IANA 时区查时间/换算（stdio JSON-RPC 2.0，无网络依赖）。"""
import sys, json, datetime
from zoneinfo import ZoneInfo

COMMON = [
    "UTC", "Asia/Shanghai", "Asia/Tokyo", "Asia/Kolkata", "Asia/Dubai",
    "Europe/Moscow", "Europe/London", "Europe/Berlin",
    "America/New_York", "America/Chicago", "America/Los_Angeles", "Australia/Sydney",
]
WD = ["星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"]

TOOLS = [
    {
        "name": "time_lookup",
        "description": "查阅时间：给定 IANA 时区（如 Asia/Shanghai、UTC、Europe/Moscow、America/New_York）和可选 Unix 时间戳（秒），返回该时区的 ISO 时间、日期、时间、星期、UTC 偏移、Unix 时间戳、UTC 时间与服务器本机时间。不传 timezone 时返回 UTC + 服务器本机时间。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "timezone": {"type": "string", "description": "IANA 时区名，如 Asia/Shanghai、UTC、Europe/Moscow、America/New_York"},
                "timestamp": {"type": "number", "description": "可选 Unix 时间戳（秒）；省略=当前时间"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "time_convert",
        "description": "时间换算：把 datetime 字符串（如 2026-12-30 07:30 或 ISO8601；未带时区时按 from_timezone 解释）或 Unix 时间戳从一个时区换算到另一个时区。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "datetime": {"type": "string", "description": "'YYYY-MM-DD HH:MM[:SS]' 或 ISO8601；与 timestamp 二选一"},
                "timestamp": {"type": "number", "description": "Unix 时间戳（秒）；与 datetime 二选一"},
                "from_timezone": {"type": "string", "description": "datetime 未带时区时所属 IANA 时区（默认 UTC）"},
                "to_timezone": {"type": "string", "description": "目标 IANA 时区（默认 Asia/Shanghai）"},
            },
            "additionalProperties": False,
        },
    },
]


def zone(name):
    if not name:
        return None
    try:
        return ZoneInfo(str(name))
    except Exception:
        raise ValueError(f"未知时区 {name!r}；可用示例：{', '.join(COMMON)}")


def fmt(dt):
    z = dt.strftime("%z") or "+0000"
    off = z[:3] + ":" + z[3:] if len(z) >= 5 else z
    return {
        "iso": dt.isoformat(timespec="seconds"),
        "date": dt.strftime("%Y-%m-%d"),
        "time": dt.strftime("%H:%M:%S"),
        "weekday": WD[dt.weekday()],
        "utc_offset": off,
        "unix_timestamp": int(dt.timestamp()),
        "timezone": dt.tzname() or "",
    }


def tool_time_lookup(args):
    tzname = args.get("timezone")
    ts = args.get("timestamp")
    if ts is not None:
        try:
            ts = float(ts)
        except Exception:
            raise ValueError("timestamp 必须是数字（Unix 秒）")
        now = datetime.datetime.fromtimestamp(ts, tz=datetime.timezone.utc)
    else:
        now = datetime.datetime.now(tz=datetime.timezone.utc)
    out = {"ok": True}
    out["utc"] = {**fmt(now), "timezone_name": "UTC"}
    if tzname:
        dt = now.astimezone(zone(tzname))
        out.update(fmt(dt))
        out["timezone_name"] = str(tzname)
    else:
        local = datetime.datetime.now().astimezone()
        out.update({**fmt(local), "timezone_name": local.tzname() or "local"})
        out["server_local"] = {**fmt(local), "timezone_name": local.tzname() or "local"}
    if ts is not None:
        out["unix_timestamp"] = int(ts)
    out["query_timestamp"] = int(now.timestamp())
    return out


def tool_time_convert(args):
    from_name = args.get("from_timezone") or "UTC"
    to_name = args.get("to_timezone") or "Asia/Shanghai"
    tz_from = zone(from_name)
    tz_to = zone(to_name)
    if args.get("timestamp") is not None:
        try:
            ts = float(args["timestamp"])
        except Exception:
            raise ValueError("timestamp 必须是数字（Unix 秒）")
        dt0 = datetime.datetime.fromtimestamp(ts, tz=datetime.timezone.utc).astimezone(tz_from)
    elif args.get("datetime"):
        s = str(args["datetime"]).strip().replace("Z", "+00:00")
        try:
            dt0 = datetime.datetime.fromisoformat(s)
        except Exception:
            try:
                dt0 = datetime.datetime.strptime(s, "%Y-%m-%d %H:%M")
            except Exception:
                raise ValueError("datetime 解析失败（示例：2026-12-30 07:30）")
        dt0 = dt0.replace(tzinfo=tz_from) if dt0.tzinfo is None else dt0.astimezone(tz_from)
    else:
        raise ValueError("需要 datetime 或 timestamp")
    dst = dt0.astimezone(tz_to)
    return {
        "ok": True,
        "from": {**fmt(dt0), "timezone_name": from_name},
        "to": {**fmt(dst), "timezone_name": to_name},
    }


DISPATCH = {"time_lookup": tool_time_lookup, "time_convert": tool_time_convert}


def send(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception:
            continue
        mid = req.get("id")
        method = req.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": req.get("params", {}).get("protocolVersion") or "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "time", "version": "1.0.0"},
            }})
        elif method == "notifications/initialized":
            continue
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = req.get("params") or {}
            name = params.get("name")
            args = params.get("arguments") or {}
            if name not in DISPATCH:
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": f"unknown tool {name}"}], "isError": True}})
                continue
            try:
                res = DISPATCH[name](args if isinstance(args, dict) else {})
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}],
                    "isError": not bool(res.get("ok", True)),
                }})
            except Exception as e:
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": f"ERROR: {type(e).__name__}: {str(e)[:300]}"}],
                    "isError": True,
                }})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})


if __name__ == "__main__":
    main()
