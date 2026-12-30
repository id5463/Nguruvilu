# time 1.0.0 — 查时间包

两个工具（Python MCP stdio + Lua bridge，纯本地计算、不联网）：

- `mcp__time__time_lookup`：按 IANA 时区名（`Asia/Shanghai`、`UTC`、`Europe/Moscow`、`America/New_York` …）和可选 Unix 时间戳（秒）查时间；返回 ISO 时间、日期、时间、星期、UTC 偏移、Unix 时间戳、UTC 时间与服务器本机时间。不传时区时返回 UTC + 服务器本机时间。
- `mcp__time__time_convert`：`datetime`（`YYYY-MM-DD HH:MM[:SS]` 或 ISO8601）或 `timestamp` 在 `from_timezone` → `to_timezone` 之间换算（默认 UTC → Asia/Shanghai）。

依赖：系统 `python3`（带 `zoneinfo`，Ubuntu 24.04 自带 tzdata）。

说明：内核默认会在最后一条 user 消息尾部注入 `[当前时间] 莫斯科时间…`（`settings.json` 的 `inject_time` 开关）；服务器端已设为 `false`，需要时间时由模型调用本包工具查询。
