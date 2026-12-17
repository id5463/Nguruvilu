行数: 代码 99 / 注释 25

验证:
本仓库 `cargo build` 目前编不过，原因不在我：`host/fs/mod.rs` 引用了还不存在的 `list.rs` / `write.rs`，
且 `host/lib.rs` 同时看到 `host/net.rs` 与 `host/net/mod.rs`、`host/proc.rs` 与 `host/proc/mod.rs`（E0761 二义）。
所以我在仓库外建了一个只依赖 `anyhow` 的 scratch crate，用 `#[path]` 直接把 `host/proc/kill.rs` 挂进去编译测试，
`cargo test` 和 `cargo clippy --all-targets` 都 0 warning 0 error。

- `cargo test`：`kill_ends_a_running_process_and_tolerates_a_gone_one` ok —— 真起进程，`kill` 后 `try_wait` 到退出；
  再对同一个已回收的 pid 调 `kill(pid, false)` 和 `kill(pid, true)`，都返回 `Ok`。
- 真进程树的验证（最关键的一条）：用 `cmd /c spawner.bat` 起一个 `cmd`，它再 `start` 一个死循环写文件的孙进程。
  先确认装置活着（marker 在涨），`kill(pid, true)`，再等 1.5 秒看 marker 是否还在涨。
  结果：`tree=true` 时 marker 冻结（ok）；**把同一个测试改成 `tree=false` 作为反向对照，孙进程活下来（324 → 438 字节）**。
  这条对照是关键——它证明测试能区分"杀了树"和"只杀了直接子进程"，`tree=true` 不是碰巧通过。
- 没跑 `cargo build`（仓库级）因为上面说的四个错误是别人文件的，我不许碰。

过程中查到两个必须写进代码的事实（都已在注释里说明为什么）：
1. `taskkill /F /T /PID` **即使目标已经死了，只要有后代杀不掉（比如"不支持该请求"），退出码也是非 0**。
   原实现会把它报成失败。现在的做法是：非 0 且 `tree=true` 时再对目标本身补一次不带 `/T` 的 taskkill，
   目标已经不在了就算成功——调用方要的是"它别跑了"，而后代杀不掉是另一回事。
2. `taskkill` 对不存在的 pid 返回 **128**，这个当作成功（终态已达成）。

没做:
1. `host/proc/mod.rs` 的 `install` 没接上。那是别人（主代理）的文件，且 `mod.rs` 里 `pub use kill::kill;`
   已经写好，我这边的函数签名和它一致，接上时不用改我的文件。
2. POSIX 分支**只做了编译检查，没运行**。手上只有 Windows（`rustup target list --installed` 只有
   `x86_64-pc-windows-msvc`）。为了让 `#[cfg(unix)]` 那段真被 rustc 看到，我复制了一份文件、把 cfg 换成
   `cfg(all())` / `cfg(any())` 强制编译 unix 分支，`cargo check` 通过（0 error）——所以类型和语法是对的，
   但 `kill -KILL` / `ps` 的实际行为在 Windows 上验不了。
3. POSIX 杀进程组有个前提：`spawn` 那边必须 `setpgid` 让子进程当组长，`kill(-pid)` 才命中整组。
   如果 `spawn.rs` 没这么做，负 pid 会失败，代码此时回退到杀单个 pid。这个回退是我加的，
   但"整组"能不能真杀掉取决于 `spawn.rs`——不在我的边界里，没去核对。
4. POSIX 里判断进程是否还活着用 `ps -o pid= -p`，没引 `libc`（不在 `Cargo.toml` 里）。所以多起一个进程，
   但换来不要求主代理加依赖；同时 `kill -0` 分不清"没了"和"不是我的"，`ps` 能分清。
5. 没做 `SIGTERM` 后超时再 `SIGKILL` 的优雅梯度。契约 3.3 只要求 `kill`，`spawn` 那边的僵死回收也不归这里。
