//! 每个对话一份内核进程。
//!
//! # 为什么
//!
//! 入口进程一次只能跑一个回合（`handle_prompt` 阻塞到这一轮结束）。两个对话都留在
//! 入口里，第二个就只能等第一个跑完 —— 用户说的"没法同时运行两个对话"就是这个。
//!
//! 所以：某个对话第一次有请求时，入口给它起一份**独立进程**
//! （`ngu --serve 127.0.0.1:<port> --session <id>`），把端口记进
//! **入口的登记簿**（内存 + `<home>/workers.json`，见 `registry.rs`），之后的请求由
//! `forward` 转过去。两份进程各跑各的，才是"平行"。
//!
//! 注意不是 `sessions/<id>/endpoint`：那个文件**不再由我们写、端口也不再从它读**（老的
//! 安装/包可能还在写它，`procs::prune` 只把它当遗留垃圾清掉，不看内容）。一个写者（入口）
//! 一句答案，才没有两处对不上。
//!
//! # 进程的归属
//!
//! 起完之后就不管了：`setsid` 让它脱离本进程的会话组，入口退出它也不死（这正是
//! "平级"的意思）。入口只负责"第一次把它叫起来"和记下端口。

use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::Mutex;

/// 串行化 ensure：两个并发请求各自"看不到端口"就会起两份工作进程。
/// 实测同一会话出现过两个 worker（pid 16032 / 16076），两份进程同时写一个 jsonl 会出事。
static ENSURE_LOCK: Mutex<()> = Mutex::new(());

/// 这个会话的工作进程端口；登记簿里没有（或那条连不上）就是 None。
pub fn port_of(home: &std::path::Path, session: &str) -> Option<u16> {
    crate::forward::loopback_port(home, session)
}

fn free_port() -> Option<u16> {
    let listener = TcpListener::bind("127.0.0.1:0").ok()?;
    let port = listener.local_addr().ok()?.port();
    drop(listener);
    Some(port)
}

fn can_connect(port: u16) -> bool {
    TcpStream::connect(("127.0.0.1", port)).is_ok()
}

/// 给这个会话起一份进程，返回它的端口。
///
/// 已经有活着的进程就直接返回它（同一个会话只有一份进程：两个进程同时写一个会话
/// 文件是要出事的）。
pub fn ensure(home: &std::path::Path, session: &str) -> Result<u16, String> {
    if session.is_empty() || session.contains('/') || session.contains('\\') || session.contains("..") {
        return Err("会话 id 不合法".to_string());
    }
    // 拿锁之后再查一次端口：第二个调用者会等到第一份起好、直接拿到它的端口。
    let _guard = ENSURE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(port) = port_of(home, session) {
        if can_connect(port) {
            return Ok(port);
        }
        // 记录在但进程没了：上面 port_of 已经把它从登记簿里划掉了。
    }

    let port = free_port().ok_or_else(|| "找不到空闲端口".to_string())?;
    let exe = std::env::current_exe().map_err(|e| format!("取不到自己的路径：{e}"))?;

    let log = home.join(format!("conversation-{session}.log"));
    // 怎么启动这份进程：
    //
    // Linux 上套一层 `setsid`：脱离本进程的会话组，入口退出时它不该跟着死
    // （"平级"就是这个意思）。不用 libc::pre_exec —— 这个工程没有 libc 依赖，
    // 而 Windows 上 cfg(unix) 段不参与编译，于是本地编得过、Linux 上 E0433 编不过。
    #[cfg(unix)]
    let mut command = {
        let mut wrapped = std::process::Command::new("setsid");
        wrapped.arg(&exe);
        wrapped
    };
    #[cfg(not(unix))]
    let mut command = std::process::Command::new(&exe);

    command
        .arg("--serve")
        .arg(format!("127.0.0.1:{port}"))
        .arg("--session")
        .arg(session)
        .env("NGU_HOME", home.to_string_lossy().to_string())
        // 标记"我是给某个对话跑回合的工作进程"：它只该看到自己的那一条会话。
        // 窗口模式不设这个 —— 窗口是给人用的，要点得了所有对话。
        .env("NGU_WORKER", "1")
        // 关键：把"我是入口"的环境变量摘掉。
        //
        // 入口进程会设 NGU_FRONT_ADDR，而子进程**继承环境**；回灌的自指防护
        // （relay.rs::target）看到它就以为"我就是入口"，于是工作进程从不回灌。
        // 实测：手工 POST /api/internal/emit 能进流，但工作进程一条都不发。
        .env_remove("NGU_FRONT_ADDR")
        .env_remove("NGU_PINNED")
        .stdin(std::process::Stdio::null());
    if let Ok(file) = std::fs::File::create(&log) {
        if let Ok(err) = file.try_clone() {
            command.stdout(std::process::Stdio::from(file));
            command.stderr(std::process::Stdio::from(err));
        }
    }
    command.spawn().map_err(|e| format!("起不来：{e}"))?;

    // 等它开始监听（最多 3 秒）。等不到就报错，让调用方回退到本进程跑。
    for _ in 0..60 {
        if can_connect(port) {
            // 登记簿记一笔（入口内存 + <home>/workers.json）。
            // 不再写 sessions/<id>/endpoint —— 那是每个工作进程自己写的状态文件。
            crate::registry::record(home, session, port);
            return Ok(port);
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    Err("工作进程没能在 3 秒内开始监听".to_string())
}

/// 只用于让编译器不抱怨未使用的导入。
pub fn _shutdown(stream: TcpStream) {
    let _ = stream.shutdown(Shutdown::Both);
}
