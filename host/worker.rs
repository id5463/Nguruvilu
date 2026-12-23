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
//! **桌面窗口关闭 = 这一套全关**（用户 2026-12-23 定的方向，推翻以前“平级”规矩）：
//! 以前写的是“`setsid` 让它脱离本进程的会话组，入口退出它也不死”。后果是关窗/重启壳
//! 之后，18:41 起的旧 worker 一直活着，壳还连着它的旧端口跑旧内核。
//! 现在窗口关闭路径调用 `shutdown_all`：本会话 worker（连同它们的子进程树、后台作业、
//! MCP 子进程）一个不留。**无窗口的 `--serve` 守护进程（服务器）不走这条路径**，行为不变。

use std::collections::BTreeSet;
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

static OWNED_PIDS: Mutex<Vec<u32>> = Mutex::new(Vec::new());
static SHUT_LOCK: Mutex<()> = Mutex::new(());
static SHUT_DONE: AtomicBool = AtomicBool::new(false);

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
    let child = command.spawn().map_err(|e| format!("起不来：{e}"))?;
    if let Ok(mut owned) = OWNED_PIDS.lock() {
        owned.push(child.id());
    }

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

fn same_home(a: &str, b: &str) -> bool {
    #[cfg(windows)]
    {
        let na = a.replace('/', "\\");
        let nb = b.replace('/', "\\");
        na.trim_end_matches('\\').eq_ignore_ascii_case(nb.trim_end_matches('\\'))
    }
    #[cfg(not(windows))]
    {
        a.trim_end_matches('/') == b.trim_end_matches('/')
    }
}

/// 某个进程的**直接子进程** PID 列表（杀时传 tree=true 由 `proc::kill` 杀整棵子树，
/// 但不会误杀 pid 自己）。
fn direct_children(parent: u32) -> Vec<u32> {
    #[cfg(windows)]
    {
        use std::ffi::c_void;
        #[repr(C)]
        struct Entry { size: u32, usage: u32, pid: u32, heap: usize, module: u32, threads: u32,
            parent: u32, priority: i32, flags: u32, exe: [u8; 260] }
        extern "system" {
            fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> *mut c_void;
            fn Process32First(snapshot: *mut c_void, entry: *mut Entry) -> i32;
            fn Process32Next(snapshot: *mut c_void, entry: *mut Entry) -> i32;
            fn CloseHandle(handle: *mut c_void) -> i32;
        }
        unsafe {
            let snap = CreateToolhelp32Snapshot(0x2, 0);
            if snap as isize == -1 { return Vec::new(); }
            let mut e: Entry = std::mem::zeroed();
            e.size = std::mem::size_of::<Entry>() as u32;
            let mut out = Vec::new();
            let mut more = Process32First(snap, &mut e);
            while more != 0 {
                if e.parent == parent && e.pid != parent { out.push(e.pid); }
                more = Process32Next(snap, &mut e);
            }
            CloseHandle(snap);
            out
        }
    }
    #[cfg(not(windows))]
    {
        std::process::Command::new("ps")
            .args(["-eo", "pid=,ppid="])
            .output()
            .ok()
            .map(|o| {
                String::from_utf8_lossy(&o.stdout).lines().filter_map(|line| {
                    let mut it = line.split_whitespace();
                    let p: u32 = it.next()?.parse().ok()?;
                    let pp: u32 = it.next()?.parse().ok()?;
                    (pp == parent && p != parent).then_some(p)
                }).collect()
            })
            .unwrap_or_default()
    }
}

fn kill_tree_many(pids: &[u32]) {
    let mut list: Vec<u32> = Vec::new();
    for &p in pids {
        if p != 0 && p != std::process::id() && !list.contains(&p) && crate::proc::alive(p) {
            list.push(p);
        }
    }
    if list.is_empty() { return; }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let exe = std::env::var_os("SystemRoot")
            .map(|root| std::path::Path::new(&root).join("System32").join("taskkill.exe"))
            .unwrap_or_else(|| "taskkill".into());
        let mut cmd = std::process::Command::new(exe);
        // CREATE_NO_WINDOW：关窗时不在屏幕前闪一排黑色控制台窗口。
        cmd.creation_flags(0x0800_0000).arg("/F").arg("/T");
        for p in &list { cmd.arg("/PID").arg(p.to_string()); }
        if let Ok(out) = cmd.output() {
            if out.status.success() { return; }
        }
    }
    for p in list { let _ = crate::proc::kill(p, true); }
}

fn kill_direct_children_of(parent: u32) {
    kill_tree_many(&direct_children(parent));
}

fn kill_jobs_in(home: &std::path::Path) {
    let dir = home.join("jobs");
    let Ok(entries) = std::fs::read_dir(&dir) else { return };
    let mut pids = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        let Some(num) = name.strip_prefix("job-").and_then(|s| s.strip_suffix(".meta")) else { continue };
        if num.is_empty() || !num.chars().all(|c| c.is_ascii_digit()) { continue }
        if dir.join(format!("job-{num}.exit")).exists() { continue } // 已结算，不在跑
        let Ok(bytes) = std::fs::read(entry.path()) else { continue };
        let mut parts = bytes.split(|b| *b == 0);
        let _command = parts.next();
        let _cwd = parts.next();
        let Some(pid_field) = parts.next() else { continue };
        let Ok(pid) = std::str::from_utf8(pid_field).unwrap_or("").trim().parse::<u32>() else { continue };
        if pid != 0 { pids.push(pid); }
    }
    kill_tree_many(&pids);
}

/// 给 worker 自己用的收尾：停掉正在跑的流，杀掉自己的子进程树，然后退出进程。
pub fn shutdown_self_and_children() -> ! {
    crate::cancel::shared().request();
    kill_direct_children_of(std::process::id());
    std::thread::sleep(std::time::Duration::from_millis(80));
    std::process::exit(0);
}

/// 关桌面窗口时把这一套全关（只由窗口路径调用；`--serve` 服务器守护进程不调用）。
///
/// 安全边界：
///   * 只按 `<home>/workers.json` 里的端口找候选，并先 GET `/api/version` 核对
///     `home` 与本进程一致、且是 ngu 进程、且不是本进程 PID，才会把 PID 放进击杀名单；
///   * 本进程直接子进程一律清掉（它们本来就是桌面拉起来的 MCP / 工具 / 会话子进程）；
///   * 服务端 `--serve` 入口不在桌面 workers.json 里，也绝不走这个函数。
pub fn shutdown_all(home: &std::path::Path) {
    let _guard = SHUT_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if SHUT_DONE.load(Ordering::SeqCst) {
        return;
    }
    crate::cancel::shared().request();
    // 后台 jobs 在这里同步收（window.rs 在 ALIVE=false 之前调用，进程不会在清理完前退出）。
    kill_jobs_in(home);

    let mut ports: BTreeSet<u16> = BTreeSet::new();
    if let Ok(text) = std::fs::read_to_string(home.join("workers.json")) {
        if let Ok(map) = serde_json::from_str::<std::collections::HashMap<String, u16>>(&text) {
            for p in map.into_values() {
                if p != 0 { ports.insert(p); }
            }
        }
    }

    let home_str = home.to_string_lossy().to_string();
    let found: std::sync::Arc<Mutex<Vec<u32>>> = std::sync::Arc::new(Mutex::new(Vec::new()));
    let mut handles = Vec::new();
    if let Ok(client) = reqwest::blocking::Client::builder()
        .connect_timeout(std::time::Duration::from_millis(300))
        .timeout(std::time::Duration::from_millis(1000))
        .build()
    {
        let client = std::sync::Arc::new(client);
        for port in ports {
            let c = client.clone();
            let f = found.clone();
            let hs = home_str.clone();
            handles.push(std::thread::spawn(move || {
                let base = format!("http://127.0.0.1:{port}");
                if let Ok(resp) = c.get(format!("{base}/api/version")).send() {
                    if let Ok(v) = resp.json::<serde_json::Value>() {
                        let vhome = v.get("home").and_then(|x| x.as_str()).unwrap_or("");
                        let pid = v.get("pid").and_then(|x| x.as_u64()).unwrap_or(0) as u32;
                        if pid != 0 && pid != std::process::id() && v.get("version").is_some() && same_home(vhome, &hs) {
                            if let Ok(mut g) = f.lock() { g.push(pid); }
                        }
                    }
                }
                // 新版 worker 收到后自己收掉子进程树并退出；老版返回 404 没关系，下面按核对过的 PID 杀。
                let _ = c.post(format!("{base}/api/worker/shutdown"))
                    .json(&serde_json::json!({ "home": hs })).send();
            }));
        }
        for h in handles { let _ = h.join(); }
    }

    // 给收到 /api/worker/shutdown 的 worker 一点时间自己收尾，然后对还没死的整棵杀掉。
    std::thread::sleep(std::time::Duration::from_millis(250));
    let mut to_kill: Vec<u32> = Vec::new();
    if let Ok(g) = found.lock() {
        for pid in g.iter() { to_kill.push(*pid); }
    }
    if let Ok(owned) = OWNED_PIDS.lock() {
        for pid in owned.iter() { to_kill.push(*pid); }
    }
    kill_tree_many(&to_kill);
    // 最后兜底扫主进程自己的直接子进程（MCP、包起的常驻子进程、漏网 worker）。
    kill_direct_children_of(std::process::id());

    SHUT_DONE.store(true, Ordering::SeqCst);
}
