# 任务：内部消息 → 请求体

## 边界

**只写 `I:
guruvilu-v2\lua/llm/wire.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```lua
llm.wire { model, messages, tools, system, stream }  -- -> request body table
```

OpenAI Chat Completions 形状。`messages` 已经是内部形状，用 `message.to_wire` 的部分逻辑，但**这个文件不许 require message**——需要的转换写在自己这里，或者接受已转换好的。

`content` 为 nil 时不要写成空字符串（有些端点会拒）。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `lua/llm/wire.lua`，Lua 里用 `require "llm.wire"`

## 交付

写完在 `docs/done-llm-wire.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
