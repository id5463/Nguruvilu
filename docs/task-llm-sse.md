# 任务：把流事件翻成内部事件

## 边界

**只写 `I:
guruvilu-v2\lua/llm/sse.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```lua
llm.sse(event)  -- host.net.stream 给的 {event, data} -> 内部事件 | nil
-- 内部事件: {kind="text"|"thinking"|"tool_call"|"usage"|"stop", ...}
```

只处理 OpenAI Chat Completions 的 `data: {...}` 形状。`[DONE]` 返回 `{kind="stop"}`。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `lua/llm/sse.lua`，Lua 里用 `require "llm.sse"`

## 交付

写完在 `docs/done-llm-sse.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
