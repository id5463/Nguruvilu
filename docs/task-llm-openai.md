# 任务：OpenAI Chat Completions 协议

## 边界

**只写 `I:
guruvilu-v2\lua/llm/api/openai-completions.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
api.stream { model, messages, tools, system, key, base_url, on_event }
  -- on_event({kind="text"|"thinking"|"tool_call"|"usage"|"stop", ...})
end
```

用 `host.net.stream` 发请求、`llm.sse` 解事件、`llm.toolcalls` 拼工具调用。
鉴权头 `Authorization: Bearer <key>`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/llm/api/openai-completions.lua`，`require "llm.api.openai-completions"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-llm-openai.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
