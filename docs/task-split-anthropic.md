# 任务：从 anthropic-messages 拆出流解析

## 边界

**只写 `I:
guruvilu-v2\lua/llm/api/anthropic-stream.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

`anthropic-messages.lua` 现在 217 行。把流事件解析拆出来：

```lua
anthropic.stream.decode(event)  -- {event, data} -> 内部事件 | nil
```

内部事件：`{kind="text"|"thinking"|"tool_call"|"usage"|"stop", ...}`。
**只写这个新文件，不改原文件。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "llm.api.anthropic-stream"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-split-anthropic.md` 三行：行数 / 验证 / 没做。

40 步。
