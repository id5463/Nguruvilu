# 任务：写 `host/net.rs`

## 你的边界

**只写一个文件：`I:\nguruvilu-v2\host\net.rs`**

不许碰：`host/lib.rs`、`host/lua.rs`、`host/main.rs`、`host/fs.rs`、`host/proc.rs`、`host/sq.rs`、`lua/` 下任何文件、`docs/契约.md`、`Cargo.toml`。

## 必读

`I:\nguruvilu-v2\docs\契约.md` 的**第三节 3.2**。

## 要做到的

```rust
pub struct Request {
    pub url: String,
    pub method: String,                    // "GET" / "POST" / ...
    pub headers: Vec<(String, String)>,
    pub body: Option<String>,
    pub timeout: Option<u64>,              // 秒
}

pub fn request(req: Request) -> Result<Response>
pub fn stream(req: Request, idle_timeout: Option<u64>, on_event: ...) -> Result<Response>
```

`on_event` 收一个已经解好帧的 SSE 事件 `{ event: String, data: String }`，返回 `true` 继续 / `false` 停止。

另外 `pub fn install(lua: &Lua, host: &Table) -> Result<()>` 挂成 `host.net`。

## 硬性要求

1. **`stream` 必须解 SSE 帧。** 规则：以空行分帧，`data: ` 前缀取数据（多行 `data:` 用换行拼起来），`event: ` 取事件名。**Lua 不碰原始字节流，只收发解好的事件。**

2. **空闲超时是必须的，默认 45 秒。** 理由写进注释：慢网关能憋很久，实测 45 秒是分界。**注意这和整体 `timeout` 是两回事** —— 整体是"总共给多久"，空闲是"多久没数据算断"。

3. **`on_event` 返回 `false` 就立刻断开连接。** 这是"用户点停止"的实现方式，不能等到流自然结束。

4. **重试规则**：只在**连接阶段**失败时重试（最多 3 次，退避 200ms × 2^n）。**流已经开始之后不许重试** —— 重试会让模型的话说两遍。这条要写进注释。

5. **代理**：读环境变量 `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY`，也读 `no_proxy`。**不要硬编码任何代理地址。**

6. **`install` 挂进 Lua 的函数必须是同步的。** 内部用 `tokio::runtime::Runtime::new().block_on(...)` 包一层。**注意不要在已有的 tokio runtime 里再 new 一个** —— 用 `tokio::runtime::Handle::try_current()` 判断，有的话用 `Handle::block_on`（这在同步上下文里会 panic，所以要 `std::thread::spawn` + `channel` 兜一层）。

7. **不许引入新的 crate。** 只能用 Cargo.toml 里已有的：`tokio`、`futures-util`、`serde_json`、`anyhow`、`mlua`。**HTTP 客户端要自己用 tokio 的 TcpStream 写？不行，太重。**

   **所以：如果 `reqwest` 不在依赖里，你需要在报告里明确说"需要主代理往 Cargo.toml 加 reqwest"，并把你写的代码按 `reqwest` 的 API 写。** 这是允许的。

8. 每个公开函数上面写**为什么**。

## 交付报告

写在 `I:\nguruvilu-v2\docs\done-net.md`：

```
- 文件：host/net.rs（多少行）
- 导出：哪些函数
- 依赖：需要 Cargo.toml 加什么
- 验证：跑了什么、看到什么
- 没做：哪些没做，为什么
```

## 你的步数预算

90 步（这个模块最复杂）。
