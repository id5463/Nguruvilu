# 任务：SSE 帧解析

## 边界

**只写 `I:
guruvilu-v2\host/net/sse.rs`。** 别的文件一个都不许碰。

## 代码上限

**100 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub struct Event { pub event: String, pub data: String }
pub fn push(buffer: &mut String, chunk: &str) -> Vec<Event>
```

- 空行分帧；`data: ` 取数据，多行 `data:` 用 `
` 拼；`event: ` 取事件名
- **不完整的一帧留在 buffer 里**，下次 push 继续
- 注释里写清：这个函数不碰网络，纯文本处理，所以能单独验证

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/net/sse.rs`，Lua 里用 `require "host.net.sse.rs"`

## 交付

写完在 `docs/done-net-sse.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
