//! The Lua kernel: load it, hand it the host table, run it.
//!
//! This module is the whole boundary. Lua never sees a Rust type; it sees
//! plain tables and strings. Anything richer would make the kernel depend on
//! this crate's shapes, which is the coupling the rewrite exists to remove.

use std::path::Path;

use anyhow::{Context, Result};
use mlua::{Lua, LuaSerdeExt};

/// Start the kernel and run one command line.
///
/// A Lua error is returned as an error, not thrown across the FFI: the process
/// exit code and the message on stderr are how a caller learns the kernel
/// failed, and a panic would print a backtrace instead of the reason.
pub fn run(kernel_dir: &Path, home: &Path, args: &[String]) -> Result<()> {
    let lua = Lua::new();

    {
        let globals = lua.globals();
        let host = lua.create_table()?;
        host.set("home", home.to_string_lossy().to_string())?;
        host.set("os", std::env::consts::OS)?;
        host.set("arch", std::env::consts::ARCH)?;
        globals.set("host", &host)?;

        let argv = lua.create_table()?;
        for (index, arg) in args.iter().enumerate() {
            argv.set(index + 1, arg.as_str())?;
        }
        globals.set("arg", argv)?;

        // Each host module installs itself onto the same table Lua already
        // holds. A module that is not implemented yet simply has no key, and
        // Lua calling it gets "attempt to call a nil value" naming the field —
        // which is more useful than a stub that returns nil and pretends.
        crate::fs::install(&lua, &host)?;
    crate::image::install(&lua, &host)?;
        crate::proc::install(&lua, &host)?;
        crate::net::install(&lua, &host)?;
        crate::sq::install(&lua, &host)?;
        install_plain(&lua, &host)?;
        install_serve(&lua, &host)?;
    }

    // `package.path` is set rather than relying on `dofile`: every kernel file
    // is loaded by name (`require "dispatch"`), which is what makes a pack able
    // to replace one module without editing an entry file.
    {
        let package: mlua::Table = lua.globals().get("package")?;
        let current: String = package.get("path")?;
        let lua_dir = kernel_dir.to_string_lossy().replace('\\', "/");
        package.set("path", format!("{lua_dir}/?.lua;{lua_dir}/?/init.lua;{current}"))?;
    }

    let init = kernel_dir.join("init.lua");
    let source = std::fs::read_to_string(&init)
        .with_context(|| format!("reading the kernel entry {}", init.display()))?;

    let result: mlua::Result<()> = lua.load(&source).set_name("@init.lua").exec();

    result.map_err(|error| anyhow::anyhow!("{error}"))
}

/// The functions that are not a service: time, ids, JSON, logging.
///
/// They live here rather than in a module because each is three lines and none
/// of them owns state. A module per function would be the coupling this
/// rewrite exists to remove.
/// The bus a `host.emit` writes to, swapped in when a server starts.
///
/// A single global rather than a per-server handle because a running handler
/// has no way to reach the server it belongs to: it is called by address, not
/// by reference. One process serves one port, so one slot is enough.
static ACTIVE_BUS: std::sync::OnceLock<std::sync::Mutex<Option<std::sync::Arc<crate::http::Bus>>>> =
    std::sync::OnceLock::new();

/// 待写入的设置队列。和 `active_bus` 一样的用法：`host.serve` 起来时挂上。
static ACTIVE_SETTINGS: std::sync::OnceLock<
    std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>>,
> = std::sync::OnceLock::new();

/// 包启停队列。和 active_settings 一样的用法。
static ACTIVE_PACK_TOGGLES: std::sync::OnceLock<
    std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>>,
> = std::sync::OnceLock::new();

fn active_pack_toggles() -> &'static std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>> {
    ACTIVE_PACK_TOGGLES.get_or_init(|| std::sync::Mutex::new(None))
}

fn active_settings() -> &'static std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>> {
    ACTIVE_SETTINGS.get_or_init(|| std::sync::Mutex::new(None))
}

fn active_bus() -> &'static std::sync::Mutex<Option<std::sync::Arc<crate::http::Bus>>> {
    ACTIVE_BUS.get_or_init(|| std::sync::Mutex::new(None))
}

fn install_plain(lua: &Lua, host: &mlua::Table) -> anyhow::Result<()> {
    host.set(
        "now",
        lua.create_function(|_, ()| {
            Ok(std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0))
        })?,
    )?;

    // A real sleep, because the kernel waits for child processes by polling.
    host.set(
        "sleep",
        lua.create_function(|_, ms: u64| {
            std::thread::sleep(std::time::Duration::from_millis(ms));
            Ok(())
        })?,
    )?;

    host.set(
        "json_encode",
        lua.create_function(|lua, value: mlua::Value| {
            let json = lua.from_value::<serde_json::Value>(value)?;
            Ok(serde_json::to_string(&json).map_err(|e| mlua::Error::RuntimeError(format!("{e}")))?)
        })?,
    )?;

    host.set(
        "json_decode",
        lua.create_function(|lua, text: String| match serde_json::from_str::<serde_json::Value>(&text) {
            Ok(value) => Ok(lua.to_value(&value)?),
            Err(error) => Err(mlua::Error::RuntimeError(format!("{error}"))),
        })?,
    )?;

    // `host.emit` exists from the start, before any server binds. It drops its
    // argument while no server is running, so a kernel that emits during a CLI
    // run does not have to check.
    // 取走并清掉"会话状态变了"的脏位（HTTP 线程的 /api/internal/changed 置的）。
    // 内核在服务循环里看到 true 就重推清单并 emit 一条 sessions.changed。
    host.set(
        "sessions_dirty",
        lua.create_function(|_, ()| {
            Ok(crate::http::SESSIONS_DIRTY.swap(false, std::sync::atomic::Ordering::Relaxed))
        })?,
    )?;

    // 工作进程空闲退出用：这个进程闲置了多少秒 / 还挂着几个 SSE 订阅。
    host.set(
        "idle_secs",
        lua.create_function(|_, ()| Ok(crate::http::idle_secs()))?,
    )?;
    host.set(
        "sse_clients",
        lua.create_function(|_, ()| Ok(crate::http::sse_clients() as i64))?,
    )?;

    host.set(
        "emit",
        lua.create_function(|_, line: String| {
            if let Some(bus) = active_bus()
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .as_ref()
            {
                bus.push(line.clone());
            }
            // 回灌层已删：小前端（iframe）直连它自己那份工作进程的 /events。
            // 这里只更新"这一轮在不在跑"，入口想知道会问 /api/status。
            crate::registry::observe(&line);
            Ok(())
        })?,
    )?;

    host.set(
        "env",
        lua.create_function(|_, name: String| Ok(std::env::var(name).ok()))?,
    )?;

    // `host.setenv` exists for one reason: a child process inherits the
    // environment, and a Lua table does not cross a process boundary. The
    // current session id is the thing that needs both — the kernel reads it
    // from `state`, a spawned sub-agent reads it from here.
    //
    // Not `unsafe` in this edition, but it is still process-global: setting it
    // from Lua changes what every later `std::env::var` in this process sees,
    // which is exactly what "this process is now that session" means.
    host.set(
        "setenv",
        lua.create_function(|_, (name, value): (String, String)| {
            std::env::set_var(&name, &value);
            Ok(())
        })?,
    )?;

    host.set(
        "uuid",
        lua.create_function(|_, ()| {
            let n = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            Ok(format!("{:x}-{:x}", std::process::id(), n))
        })?,
    )?;

    host.set(
        "log",
        // 契约写的是 `host.log { level = "info", text = "..." }`（一张表），而这里
        // 原来是两个位置参数。两边的差异一直没暴露，因为 `loader.apply` 从来没被
        // 调用过 —— 一旦包真的装起来，`record()` 第一句就撞上"Lua table 转不了
        // String"。两种形状都收：调用方不该为了打一行日志去猜宿主的口味。
        lua.create_function(|_, args: mlua::MultiValue| {
            let mut parts = args.into_iter();
            let first = parts.next().unwrap_or(mlua::Value::Nil);
            let (level, text) = match first {
                mlua::Value::Table(table) => (
                    table.get::<Option<String>>("level")?.unwrap_or_else(|| "info".into()),
                    table.get::<Option<String>>("text")?.unwrap_or_default(),
                ),
                mlua::Value::String(level) => {
                    let text = match parts.next() {
                        Some(mlua::Value::String(value)) => {
                            value.to_str().map(|one| one.to_string()).unwrap_or_default()
                        }
                        Some(other) => other.to_string().unwrap_or_default(),
                        None => String::new(),
                    };
                    (level.to_str().map(|one| one.to_string()).unwrap_or_default(), text)
                }
                other => ("info".to_string(), other.to_string().unwrap_or_default()),
            };
            eprintln!("[{level}] {text}");
            Ok(())
        })?,
    )?;

    Ok(())
}


/// `host.serve` — start HTTP on its own thread and return at once.
///
/// # Why this does not take a handler
///
/// A handler would have to call Lua, and Lua may only be touched from the thread
/// that made it. So the split is: HTTP runs on a spawned thread and never calls
/// Lua; the kernel thread pulls work out of a queue with `host.next_prompt` and
/// pushes results back with `host.emit`.
///
/// Nothing crosses except strings behind a mutex.
fn install_serve(lua: &Lua, host: &mlua::Table) -> anyhow::Result<()> {
    host.set(
        "serve",
        lua.create_function(|_, spec: mlua::Table| {
            let addr: String = spec.get("addr")?;
            // 界面目录的相对路径按 exe 所在目录解析，不按进程的当前目录。
            //
            // 传进来的是 `ui/dist` 这种相对路径，而"当前目录"取决于怎么启动的：
            // 双击 启动.cmd 时它先 cd 到脚本目录，所以能跑；从快捷方式、从别的
            // 目录、或被别的程序拉起时，同一个 exe 就找不到界面 —— 表现为首页
            // 404，而没有任何地方说"是路径问题"。
            let dist: Option<String> = match spec.get::<Option<String>>("dist")? {
                Some(raw) if !raw.is_empty() => {
                    let given = std::path::PathBuf::from(&raw);
                    if given.is_absolute() {
                        Some(raw)
                    } else {
                        let base = std::env::current_exe()
                            .ok()
                            .and_then(|exe| exe.parent().map(std::path::Path::to_path_buf))
                            .unwrap_or_else(|| std::path::PathBuf::from("."));
                        Some(base.join(given).to_string_lossy().to_string())
                    }
                }
                _ => None,
            };

            // 界面目录也走三级回退：显式给的（相对 exe 解析）→ exe 旁边的 ui/dist
            // → 编进二进制的那份。
            //
            // 最后一步是"单个 exe 拷走就能跑"的另一半：内核能从二进制里展开，界面
            // 不能的话首页就是 404 —— 而 404 不会告诉你缺的是界面。
            // 界面目录三级回退。
            //
            // 判据必须是"这个路径里真的有 index.html"，而不是"调用方给没给值"：
            // 内核永远传 `ui/dist`（非空），所以后者永远为真，回退一辈子走不到 ——
            // 表现为单文件 exe 的首页 404，而 404 不会告诉你缺的是界面。
            let dist = {
                let usable = |path: &str| {
                    !path.is_empty() && std::path::Path::new(path).join("index.html").is_file()
                };
                let beside = std::env::current_exe()
                    .ok()
                    .and_then(|exe| exe.parent().map(|dir| dir.join("ui").join("dist")))
                    .map(|dir| dir.to_string_lossy().to_string());

                let given_ok = dist.as_deref().filter(|path| usable(path)).map(str::to_string);
                let beside_ok = beside.filter(|path| usable(path));
                match given_ok.or(beside_ok) {
                    Some(path) => Some(path),
                    None => match crate::assets::materialize_ui(&crate::home_dir()) {
                        Ok(dir) => Some(dir.to_string_lossy().to_string()),
                        Err(error) => {
                            eprintln!("[ui] 展开内嵌界面失败：{error:#}");
                            None
                        }
                    },
                }
            };

            let server = crate::http::Server::bind(&addr)
                .map_err(|e| mlua::Error::RuntimeError(format!("{e:#}")))?;

            let bus = std::sync::Arc::clone(&server.bus);
            *active_settings().lock().unwrap_or_else(|p| p.into_inner()) =
                Some(std::sync::Arc::clone(&server.settings));
            *active_pack_toggles().lock().unwrap_or_else(|p| p.into_inner()) =
                Some(std::sync::Arc::clone(&server.packs));
            *active_bus().lock().unwrap_or_else(|p| p.into_inner()) = Some(bus);

            let queue = std::sync::Arc::clone(&server.prompts);
            *active_prompts()
                .lock()
                .unwrap_or_else(|p| p.into_inner()) = Some(queue);

            let port = server
                .spawn(dist)
                .map_err(|e| mlua::Error::RuntimeError(format!("{e:#}")))?;
            Ok(port)
        })?,
    )?;

    // 没有 gui feature 的构建（服务器）：窗口模式不可用，但必须给出说得清的错误，
    // 而不是"尝试调用一个 nil"。
    #[cfg(not(feature = "gui"))]
    {
        host.set(
            "window",
            lua.create_function(|_, _: mlua::Table| -> mlua::Result<()> {
                Err(mlua::Error::RuntimeError(
                    "这份二进制没有编译窗口模式（--no-default-features）；用 --serve 起服务".to_string(),
                ))
            })?,
        )?;
        host.set(
            "window_alive",
            lua.create_function(|_, ()| Ok(false))?,
        )?;
    }

    // 窗口还开着吗。内核的窗口模式靠它决定什么时候退出。
    #[cfg(feature = "gui")]
    host.set(
        "window_alive",
        lua.create_function(|_, ()| Ok(crate::window::alive()))?,
    )?;

#[cfg(feature = "gui")]
    // 一个原生窗口，里面是 loopback 地址上的界面。
    //
    // 阻塞到用户关窗为止：窗口的事件循环必须占着主线程，而内核这边唯一能碰
    // Lua 的也只有主线程。两者共用同一个线程的办法是 `tick` —— 窗口在事件之间
    // 叫它一声，对话循环就在那里往前走一步。
    host.set(
        "window",
        lua.create_function(
            |lua, (url, title, tick): (String, Option<String>, Option<mlua::Function>)| {
                let home = crate::home_dir();
                let tick_key = match tick {
                    Some(f) => Some(lua.create_registry_value(f)?),
                    None => None,
                };
                let state = lua.clone();
                // 非阻塞：窗口在自己的线程里跑，主线程回去推对话循环。
                crate::window::spawn(&url, title.as_deref().unwrap_or("Nguruvilu"), home.clone())
                    .map_err(|e| mlua::Error::RuntimeError(format!("{e:#}")))?;
                let _ = &tick_key;
                let _ = &state;
                Ok(())
            },
        )?,
    )?;

    // 装了哪些包（含启停）推给界面；界面提交的启停改动从队列里取。
    host.set(
        "publish_installed",
        lua.create_function(|_, json: String| {
            if let Some(bus) = active_bus().lock().unwrap_or_else(|p| p.into_inner()).clone() {
                bus.publish_installed(json.into_bytes());
            }
            Ok(())
        })?,
    )?;
    host.set(
        "next_pack_toggle",
        lua.create_function(|_, wait_ms: Option<u64>| {
            let queue = active_pack_toggles().lock().unwrap_or_else(|p| p.into_inner()).clone();
            let Some(queue) = queue else { return Ok(None) };
            let wait = std::time::Duration::from_millis(wait_ms.unwrap_or(0));
            Ok(queue.take(wait))
        })?,
    )?;

    // 设置：推给 HTTP 线程（给界面读），以及从队列里取界面提交的改动（交给内核写盘）。
    host.set(
        "publish_settings",
        lua.create_function(|_, json: String| {
            if let Some(bus) = active_bus().lock().unwrap_or_else(|p| p.into_inner()).clone() {
                bus.publish_settings(json.into_bytes());
            }
            Ok(())
        })?,
    )?;
    host.set(
        "next_settings",
        lua.create_function(|_, wait_ms: Option<u64>| {
            let queue = active_settings().lock().unwrap_or_else(|p| p.into_inner()).clone();
            let Some(queue) = queue else { return Ok(None) };
            let wait = std::time::Duration::from_millis(wait_ms.unwrap_or(0));
            Ok(queue.take(wait))
        })?,
    )?;

    // The session list is published, not queried: `/api/sessions` is answered by
    // the HTTP thread, which may not call Lua. The kernel refreshes it after each
    // turn so the next page load is current.
    host.set(
        "publish_sessions",
        lua.create_function(|_, json: String| {
            let bus = active_bus().lock().unwrap_or_else(|p| p.into_inner()).clone();
            if let Some(bus) = bus {
                bus.publish_sessions(json.into_bytes());
            }
            Ok(())
        })?,
    )?;

    // 哪些包带界面。和 `publish_sessions` 同一个理由：HTTP 线程不能碰 Lua，所以
    // 内核推一份快照过来，路由那边只读它。包的界面文件本身由 `/packs/...` 路由
    // 直接从磁盘读，不经过这里。
    host.set(
        "publish_packs",
        lua.create_function(|_, json: String| {
            let bus = active_bus().lock().unwrap_or_else(|p| p.into_inner()).clone();
            if let Some(bus) = bus {
                bus.publish_packs(json.into_bytes());
            }
            Ok(())
        })?,
    )?;

    // The kernel thread waits here between conversations. `None` means nothing
    // arrived within the wait, which is the caller's cue to do its own
    // housekeeping rather than block forever.
    //
    // 交出提示词的那一刻清掉停止标志，而不是等这一轮跑完再清：清早了，这一轮
    // 中途会读到 false 接着跑；清晚了，下一次对话刚开口就被上一次的停止键停掉。
    host.set(
        "next_prompt",
        lua.create_function(|_, wait_ms: Option<u64>| {
            let queue = active_prompts().lock().unwrap_or_else(|p| p.into_inner()).clone();
            let Some(queue) = queue else {
                return Ok(None);
            };
            let taken = queue.take(std::time::Duration::from_millis(wait_ms.unwrap_or(500)));
            if taken.is_some() {
                crate::cancel::shared().clear();
            }
            Ok(taken)
        })?,
    )?;

    // 停止标志的读端。循环每一帧问一次，工具在阻塞中问一次 —— 后者是它能真的
    // 停掉 `sleep 60` 的唯一办法：等工具返回再检查，检查的是已经跑完的结果。
    host.set(
        "cancelled",
        lua.create_function(|_, ()| Ok(crate::cancel::shared().cancelled()))?,
    )?;

    Ok(())
}

/// The queue the kernel thread pulls from, set when a server starts.
static ACTIVE_PROMPTS: std::sync::OnceLock<
    std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>>,
> = std::sync::OnceLock::new();

fn active_prompts() -> &'static std::sync::Mutex<Option<std::sync::Arc<crate::http::Queue>>> {
    ACTIVE_PROMPTS.get_or_init(|| std::sync::Mutex::new(None))
}

/// A `&'static str` content type from a runtime string.
///
/// The set is tiny and fixed, so leaking one short string per response is not a
/// leak in any meaningful sense — and it keeps the handler's return type a plain
/// `&'static str` instead of threading a lifetime through the server.
fn leak(value: String) -> &'static str {
    match value.as_str() {
        "application/json" | "application/json; charset=utf-8" => "application/json; charset=utf-8",
        "text/plain" | "text/plain; charset=utf-8" => "text/plain; charset=utf-8",
        "text/html" | "text/html; charset=utf-8" => "text/html; charset=utf-8",
        other => Box::leak(other.to_string().into_boxed_str()),
    }
}

fn content_type(path: &str) -> &'static str {
    if path.ends_with(".js") {
        "text/javascript; charset=utf-8"
    } else if path.ends_with(".css") {
        "text/css; charset=utf-8"
    } else if path.ends_with(".html") || path == "/" {
        "text/html; charset=utf-8"
    } else if path.ends_with(".svg") {
        "image/svg+xml"
    } else if path.ends_with(".json") {
        "application/json; charset=utf-8"
    } else {
        "application/octet-stream"
    }
}

fn read_static(root: &str, path: &str) -> Option<Vec<u8>> {
    let relative = path.trim_start_matches('/');
    let relative = if relative.is_empty() { "index.html" } else { relative };
    // No `..`: a request is not allowed to name a file outside the build.
    if relative.contains("..") {
        return None;
    }
    let full = std::path::Path::new(root).join(relative);
    std::fs::read(&full).ok()
}
