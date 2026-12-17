# 任务：MCP stdio 客户端

## 边界

**只写 `I:
guruvilu-v2\lua/mcp/client.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
mcp.start { id, command, args, env, cwd }  -- -> { id, pid }
mcp.request { id, method, params, timeout } -- -> result | nil, err
mcp.stop(id)
```

JSON-RPC over stdio，一行一条。`initialize` 要发，然后 `notifications/initialized`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "mcp.client"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-mcp-client.md` 三行：行数 / 验证 / 没做。

40 步。
