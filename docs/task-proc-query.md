# 任务：等待、存活、自己的 pid、退出

## 边界

**只写 `I:
guruvilu-v2\host/proc/query.rs`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub fn wait(pid: u32, timeout: Option<u64>) -> Result<i32>
pub fn alive(pid: u32) -> bool
pub fn own_pid() -> u32
pub fn parent_pid() -> Option<u32>
pub fn exit_now(code: i32, reason: &str) -> !
```

`wait` 超时返回 `Err`，**不杀进程**（调用方决定）。`exit_now` 先睡 50ms 让 stdout 刷完再 exit。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/proc/query.rs`，Lua 里用 `require "host.proc.query.rs"`

## 交付

写完在 `docs/done-proc-query.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
