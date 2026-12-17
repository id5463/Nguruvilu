# 任务：起进程与读管道

## 边界

**只写 `I:
guruvilu-v2\host/proc/spawn.rs`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub struct SpawnSpec {
    pub exe: String,
    pub args: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    pub stdin: Option<String>,
    pub on_stdout: Option<Box<dyn Fn(&str) + Send + Sync>>,
    pub on_stderr: Option<Box<dyn Fn(&str) + Send + Sync>>,
}
pub fn spawn(spec: SpawnSpec) -> Result<u32>
```

用 `std::process::Command` + `std::thread` 读 stdout/stderr 每行，**不要用 tokio**（契约里所有 host 函数同步）。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/proc/spawn.rs`，Lua 里用 `require "host.proc.spawn.rs"`

## 交付

写完在 `docs/done-proc-spawn.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
