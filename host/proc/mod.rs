//! `host.proc` — starting, watching and ending processes.

pub mod kill;
pub mod query;
pub mod spawn;

pub use kill::kill;
pub use query::{alive, exit_now, own_pid, parent_pid, wait};
pub mod decode;
pub use spawn::{drain, reap, spawn, take_output, write_line, SpawnSpec};

use anyhow::Result;
use mlua::{Lua, Table};

type Outcome<T> = std::result::Result<T, String>;

fn message(error: anyhow::Error) -> String {
    format!("{error:#}")
}

pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let table = lua.create_table()?;

    table.set(
        "kill",
        // 成功时必须真的回一个 `true`：契约写的是 `-> true | nil, err`，而
        // `Ok(kill(..))` 里 `kill` 返回 `Result<()>`，`Ok(())` 到 Lua 是**零个
        // 返回值** —— 于是 `local ok, err = host.proc.kill(...)` 拿到两个 nil，
        // 所有 `if not ok` 的调用方（`mcp.client.stop`、`plugin.protocol.stop`）
        // 都把"杀成功了"报成"杀不掉：nil"，而失败时第一个值是字符串（真值），
        // 又被当成成功。两个方向都反了。
        lua.create_function(|_, (pid, tree): (u32, Option<bool>)| match kill(pid, tree.unwrap_or(false)) {
            Ok(()) => Ok((Some(true), None)),
            Err(error) => Ok((None, Some(message(error)))),
        })?,
    )?;
    table.set(
        "wait",
        lua.create_function(|_, (pid, timeout): (u32, Option<u64>)| {
            match reap(pid, timeout.map(std::time::Duration::from_secs), None) {
                Ok(code) => Ok(Ok(code)),
                Err(error) => Ok(Err(message(error))),
            }
        })?,
    )?;
    table.set("alive", lua.create_function(|_, pid: u32| Ok(alive(pid)))?)?;
    // 取走这个进程到目前为止的输出（stdout 与 stderr 分开，取走即清空）。
    //
    // 泵线程一直在往这张表里写（`pump` → `push_output`），但一直只有 `run`
    // 用过它。进程插件需要的正是这个：它必须**自己来拿**，因为回调在 Lua 阻塞
    // 期间不会触发（本文件下面那段注释讲的就是这件事）。
    table.set(
        "take_output",
        lua.create_function(|lua, pid: u32| {
            let (out, err) = take_output(pid);
            let table = lua.create_table()?;
            let stdout = lua.create_table()?;
            for (index, line) in out.iter().enumerate() {
                stdout.set(index + 1, line.as_str())?;
            }
            let stderr = lua.create_table()?;
            for (index, line) in err.iter().enumerate() {
                stderr.set(index + 1, line.as_str())?;
            }
            table.set("stdout", stdout)?;
            table.set("stderr", stderr)?;
            Ok(table)
        })?,
    )?;
    table.set("pid", lua.create_function(|_, ()| Ok(own_pid()))?)?;
    // 自己这份 exe 的路径。
    //
    // 起子代理（agent.spawn / delegate）必须回到"自己这份可执行文件"。以前靠从内核目录
    // 往上猜（package.path → lua/ → <hash>/ → target/release），在桌面安装形态下
    // 内核被展开到 ~/.nguruvilu/kernel/<hash>/lua，那一带的候选路径**都不存在**，
    // 于是报 "认不出自己的 exe"。这里直接问操作系统最稳。
    table.set(
        "exe",
        lua.create_function(|_, ()| {
            Ok(std::env::current_exe()
                .map(|path| path.to_string_lossy().to_string())
                .unwrap_or_default())
        })?,
    )?;
    table.set("parent", lua.create_function(|_, ()| Ok(parent_pid()))?)?;
    table.set(
        "spawn",
        lua.create_function(|lua, spec: Table| {
            // Callbacks are held in the Lua registry because the pump threads
            // outlive this call. Without them a long command produces no output
            // until it exits, which reads exactly like a hang.
            let state = lua.clone();
            let stdout_key = match spec.get::<Option<mlua::Function>>("on_stdout")? {
                Some(f) => Some(lua.create_registry_value(f)?),
                None => None,
            };
            let stderr_key = match spec.get::<Option<mlua::Function>>("on_stderr")? {
                Some(f) => Some(lua.create_registry_value(f)?),
                None => None,
            };
            let stdout_sink: Option<Box<dyn Fn(&str) + Send + Sync>> = stdout_key.map(|key| {
                let state = state.clone();
                Box::new(move |line: &str| {
                    if let Ok(f) = state.registry_value::<mlua::Function>(&key) {
                        let _ = f.call::<mlua::Value>(line.to_string());
                    }
                }) as Box<dyn Fn(&str) + Send + Sync>
            });
            let stderr_sink: Option<Box<dyn Fn(&str) + Send + Sync>> = stderr_key.map(|key| {
                let state = state.clone();
                Box::new(move |line: &str| {
                    if let Ok(f) = state.registry_value::<mlua::Function>(&key) {
                        let _ = f.call::<mlua::Value>(line.to_string());
                    }
                }) as Box<dyn Fn(&str) + Send + Sync>
            });

            let parsed = SpawnSpec {
                exe: spec.get("exe")?,
                args: spec.get::<Option<Vec<String>>>("args")?.unwrap_or_default(),
                cwd: spec.get("cwd")?,
                env: spec
                    .get::<Option<Table>>("env")?
                    .map(|t| -> mlua::Result<Vec<(String, String)>> {
                        let mut out = Vec::new();
                        for pair in t.sequence_values::<Table>() {
                            let pair = pair?;
                            out.push((pair.get(1)?, pair.get(2)?));
                        }
                        Ok(out)
                    })
                    .transpose()?
                    .unwrap_or_default(),
                stdin: spec.get("stdin")?,
                on_stdout: stdout_sink,
                on_stderr: stderr_sink,
            };
            Ok(spawn(parsed).map_err(message))
        })?,
    )?;
    table.set(
        "write_stdin",
        lua.create_function(|_, (pid, line): (u32, String)| {
            Ok(write_line(pid, &line).map_err(message).map(|()| true))
        })?,
    )?;
    table.set(
        // One call for the common case: run to completion, return everything.
        //
        // A callback cannot fire while Lua is blocked in a host call, so
        // streaming output through `on_stdout` only works for a caller that
        // polls. This is the shape a tool actually needs.
        "run",
        lua.create_function(|lua, spec: Table| {
            let exe: String = spec.get("exe")?;
            let args: Vec<String> = spec.get::<Option<Vec<String>>>("args")?.unwrap_or_default();
            let cwd: Option<String> = spec.get("cwd")?;
            let stdin: Option<String> = spec.get("stdin")?;
            let timeout: Option<u64> = spec.get("timeout")?;

            let spawned = spawn(SpawnSpec {
                exe,
                args,
                cwd,
                env: Vec::new(),
                stdin,
                on_stdout: None,
                on_stderr: None,
            });
            let pid = match spawned {
                Ok(pid) => pid,
                Err(error) => return Ok(Err(message(error))),
            };
            // 停止键要在等待里被看见。`run` 是 Lua 唯一会长时间阻塞的宿主调用，
            // 所以探针只在这里接——在上面 `spawn` 时接就得让每个回调线程拿一次
            // 状态锁，而锁正在这个调用手里。
            let probe = move || crate::cancel::shared().cancelled();
            match reap(pid, timeout.map(std::time::Duration::from_secs), Some(&probe)) {
                Ok(code) => {
                    let (out, err) = take_output(pid);
                    let result = lua.create_table()?;
                    let stdout = lua.create_table()?;
                    for (index, line) in out.iter().enumerate() {
                        stdout.set(index + 1, line.as_str())?;
                    }
                    let stderr = lua.create_table()?;
                    for (index, line) in err.iter().enumerate() {
                        stderr.set(index + 1, line.as_str())?;
                    }
                    result.set("code", code)?;
                    // 被杀掉和被跑完，调用方要分得开：一个说"我按了停止"，另一个说
                    // "命令退出了"。混成一个负退出码，工具会把停止报成命令失败。
                    if code == crate::proc::spawn::CANCELLED {
                        result.set("cancelled", true)?;
                    }
                    result.set("stdout", stdout)?;
                    result.set("stderr", stderr)?;
                    Ok(Ok(result))
                }
                Err(error) => Ok(Err(message(error))),
            }
        })?,
    )?;
    table.set(
        "exit",
        lua.create_function(|_, (code, reason): (i32, Option<String>)| -> mlua::Result<()> {
            exit_now(code, reason.as_deref().unwrap_or(""));
        })?,
    )?;

    host.set("proc", table)?;
    Ok(())
}
