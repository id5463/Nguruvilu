# 任务：Anthropic Messages 协议

## 边界

**只写 `I:
guruvilu-v2\lua/llm/api/anthropic-messages.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
api.stream { model, messages, tools, system, key, base_url, on_event }
```

差异：`system` 是顶层字段不是消息；工具是 `tool_use` 内容块；流事件有 `event:` 行；
鉴权头 `x-api-key` + `anthropic-version: 2023-06-01`。
**DeepSeek 官方前端走的就是这个协议。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/llm/api/anthropic-messages.lua`，`require "llm.api.anthropic-messages"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-llm-anthropic.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
