# 任务：流式请求

## 边界

**只写 `I:
guruvilu-v2\host/net/stream.rs`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub fn stream(req: Request, idle_timeout: Option<u64>, on_event: Box<dyn Fn(Event) -> bool + Send + Sync>) -> Result<u16>
```

- 空闲超时默认 **45 秒**（慢网关实测），和整体 timeout 是两回事
- `on_event` 返回 `false` 立刻断开（这是"用户点停止"）
- **流开始之后不许重试**（会让模型的话说两遍）
- HTTP 客户端复用 `net-request` 那一层的写法

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/net/stream.rs`，Lua 里用 `require "host.net.stream.rs"`

## 交付

写完在 `docs/done-net-stream.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
