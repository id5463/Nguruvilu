# 任务：一次性 HTTP 请求

## 边界

**只写 `I:
guruvilu-v2\host/net/request.rs`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```rust
pub struct Request { pub url: String, pub method: String, pub headers: Vec<(String,String)>, pub body: Option<String>, pub timeout: Option<u64> }
pub struct Response { pub status: u16, pub headers: Vec<(String,String)>, pub body: String }
pub fn request(req: Request) -> Result<Response>
```

- 代理读 `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY` / `NO_PROXY`，不硬编码
- 只在连接阶段失败时重试（3 次，200ms×2^n）
- **需要 `reqwest`**：如果 Cargo.toml 里没有，在报告里说"需要加 reqwest"，代码按它的 API 写，主代理会加

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `host/net/request.rs`，Lua 里用 `require "host.net.request.rs"`

## 交付

写完在 `docs/done-net-request.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
