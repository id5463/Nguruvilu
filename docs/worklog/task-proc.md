# 任务：写 `host/proc.rs`

## 你的边界

**只写一个文件：`I:\nguruvilu-v2\host\proc.rs`**

不许碰：`host/lib.rs`、`host/lua.rs`、`host/main.rs`、`host/fs.rs`、`host/net.rs`、`host/sq.rs`、`lua/` 下任何文件、`docs/契约.md`。

## 必读

`I:\nguruvilu-v2\docs\契约.md` 的**第三节 3.3**。

## 要做到的

```rust
pub fn spawn(spec: SpawnSpec) -> Result<u32>          // 返回 pid
pub fn wait(pid: u32, timeout: Option<u64>) -> Result<i32>
pub fn kill(pid: u32, tree: bool) -> Result<()>
pub fn alive(pid: u32) -> bool
pub fn exit_now(code: i32, reason: &str) -> !         // 不返回
pub fn own_pid() -> u32
pub fn parent_pid() -> Option<u32>
```

`SpawnSpec` 是一个 `pub struct`：`exe: String, args: Vec<String>, cwd: Option<String>, env: Vec<(String,String)>, stdin: Option<String>`，还有三个可选的 `on_stdout` / `on_stderr` 回调（用 `Box<dyn Fn(&str) + Send + Sync>`）。

另外 `pub fn install(lua: &Lua, host: &Table) -> Result<()>` 挂成 `host.proc`。

## 硬性要求

1. **`kill { tree: true }` 必须连子进程一起杀。**
   - Windows：`taskkill /F /T /PID <pid>`
   - POSIX：杀进程组（`setpgid` + `kill(-pgid)`），或者退一步用 `pkill -P`
   - 这条写进注释：**理由**是不杀树会留下孤儿进程，最典型的是 bash 起了 cargo，cargo 又起了编译器。

2. **`exit_now` 是"优雅退出"的唯一出口。** 它必须先睡眠一小会儿（让 stdout 刷完），再 `std::process::exit`。**不要在 `host/` 里调用 `std::process::exit` 以外的任何退出路径。**

3. **`wait` 带超时**：超时返回 `Err("timeout")`，进程**不杀**（调用方决定杀不杀）。

4. **`spawn` 的 stdout/stderr 读循环必须用线程**，因为 Lua 调用是同步的，回调必须在宿主这一侧被消化。用 `std::thread::spawn` + `BufReader::lines()`。

5. **不要用 tokio。** 这一层是同步的，用 `std::process::Command` + 线程就够。理由：异步会让 Lua 那边没法同步等，而契约说"所有 `host.*` 函数全部是同步的"。

6. 每个公开函数上面写**为什么**。

## 交付报告

写在 `I:\nguruvilu-v2\docs\done-proc.md`：

```
- 文件：host/proc.rs（多少行）
- 导出：哪些函数
- 验证：跑了什么命令、看到什么
- 没做：哪些没做，为什么
```

## 验证提示

写完之后 `cd I:\nguruvilu-v2 && c:\Users\a\.cargo\bin\cargo.exe check` 或者
`/i/cargo/bin/cargo.exe check` —— **但别 `git commit`**，主代理统一提交。

如果编译报错来自 `host/lib.rs` 少了 `pub use`，那是主代理的事，你只保证自己的文件能编过（可以在报告里说明"需要 lib.rs 加 X"）。

## 你的步数预算

60 步。
