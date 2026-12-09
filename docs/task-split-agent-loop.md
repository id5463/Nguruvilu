# 任务：从 loop.lua 拆出单步

## 边界

**只写 `I:
guruvilu-v2\lua/agent/step.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

`lua/agent/loop.lua` 现在 322 行，超出上限。把「发一次请求、收完事件」这一步拆到本文件：

```lua
agent.step { client, request, on_event }  -- -> {text, tool_calls, usage, finish_reason}
```

`loop.lua` 里那部分删掉换成调你。**但你不许改 loop.lua**——只写这个新文件，主代理来改 loop。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "agent.step"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-split-agent-loop.md` 三行：行数 / 验证 / 没做。

40 步。
