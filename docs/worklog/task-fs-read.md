# 任务：读整文件、按行切片

## 边界

**只写 `I:
guruvilu-v2\host/fs/read.rs`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub fn read(path: &str) -> Result<String>
pub fn read_lines(path: &str, from: usize, count: usize) -> Result<Vec<String>>
```

- `read_lines` 是 **1-based**，`count = 0` 读到末尾
- **只读完整行**：末尾没有换行结尾的行必须丢掉（正在写的 JSONL 会读到半行）
- 不缓存、不做路径沙箱、不处理编码

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/fs/read.rs`，Lua 里用 `require "host.fs.read.rs"`

## 交付

写完在 `docs/done-fs-read.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
