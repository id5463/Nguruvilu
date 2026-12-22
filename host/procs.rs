//! 管理端的数据面：谁在跑、在哪个端口、能不能停。
//!
//! # 为什么要有它
//!
//! 一个对话一个进程之后，"哪个进程在服务哪个对话"这件事散在三处：内核推的会话清单
//! （sessions）、端口从哪张表来（入口的登记簿 `<home>/workers.json`，见 `registry.rs`；
//! server-ops 包的 `peers.tsv` 是另一张、只用来把端口换算成 pid）、以及真正在监听的
//! 端口。界面不该去拼这三样，所以在这里合成一张表给 `/api/procs`。
//!
//! 老的 `sessions/<id>/endpoint` 文件**不作为来源**：现在的 worker 不写它，登记簿才是
//! 答案（它连得上就说明那个端口上真有进程）。`prune` 仍会顺手清掉遗留的 endpoint 文件 ——
//! 那是别人的安装/包可能还在写的垃圾，不是这里的依据。
//!
//! # 只信现场
//!
//! 登记簿会过期（进程空闲退出后条目还在，我们在这上面栽过）。所以 `alive` 是**真的连一下**，
//! 不是"文件存在就算活着"。

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::Path;
use std::time::Duration;

use serde_json::{json, Value};

/// 那个工作进程这一轮在不在跑（问它自己：GET /api/status）。
fn turn_running(port: u16) -> bool {
    let Ok(mut stream) = TcpStream::connect(("127.0.0.1", port)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(400)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(400)));
    let request = format!("GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    if stream.write_all(request.as_bytes()).is_err() {
        return false;
    }
    let mut text = String::new();
    let _ = stream.read_to_string(&mut text);
    text.contains("\"running\":true")
}

fn connectable(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(120)).is_ok()
}

/// Windows 的 `netstat -ano` 解析出来的「端口 → pid」表，一次 `/api/procs` 只跑一次。
///
/// 为什么缓存：`list()` 是每个对话一行，netstat 一次几十到两百毫秒；开着几十个
/// 对话时每行各跑一次，管理端页面会明显卡住。表是惰性的：第一次问 `pid_of_port`
/// 时才跑一次 netstat，之后整轮 list 都用同一份。
struct PortPids {
    #[cfg(windows)]
    table: Option<std::collections::HashMap<u16, u32>>,
}

impl PortPids {
    fn new() -> Self {
        #[cfg(windows)]
        {
            Self { table: None }
        }
        #[cfg(not(windows))]
        {
            Self {}
        }
    }

    /// 端口上的监听进程 pid。非 Windows 上这条来源不存在，返回 None。
    fn listening(&mut self, port: u16) -> Option<u32> {
        #[cfg(windows)]
        {
            if self.table.is_none() {
                self.table = Some(windows_listening_pids());
            }
            self.table.as_ref().and_then(|table| table.get(&port).copied())
        }
        #[cfg(not(windows))]
        {
            let _ = port;
            None
        }
    }
}

/// 跑一次 `netstat -ano`，把 LISTENING 的行解析成 端口 → pid。
///
/// 只认 LISTENING：客户端连接的本地端口也可能是这个数，把浏览器当成服务进程
/// 杀掉是最糟的错答案。
#[cfg(windows)]
fn windows_listening_pids() -> std::collections::HashMap<u16, u32> {
    let mut out = std::collections::HashMap::new();
    // 走 SystemRoot：PATH 上放一个同名的 netstat.exe 就能决定管理端显示谁。
    let exe = std::env::var_os("SystemRoot")
        .map(|root| std::path::Path::new(&root).join("System32").join("netstat.exe"))
        .unwrap_or_else(|| std::path::PathBuf::from("netstat"));
    let Ok(output) = std::process::Command::new(exe).arg("-ano").output() else {
        return out;
    };
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        // 行形如：`  TCP    127.0.0.1:60636    0.0.0.0:0    LISTENING    51368`
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() < 5 || !cols[0].eq_ignore_ascii_case("TCP") {
            continue;
        }
        if !cols[3].eq_ignore_ascii_case("LISTENING") {
            continue;
        }
        let Some((_, port)) = cols[1].rsplit_once(':') else { continue };
        let (Ok(port), Ok(pid)) = (port.parse::<u16>(), cols[cols.len() - 1].parse::<u32>()) else {
            continue;
        };
        out.entry(port).or_insert(pid);
    }
    out
}

/// 监听这个端口的那份进程的 pid。
///
/// 三个来源，先现场后登记：
///   1. Windows 上问 `netstat -ano`（见 `windows_listening_pids`）—— 它是"此刻
///      谁在监听这个端口"的直接答案
///   2. `peers.tsv`（server-ops 包写的登记表）—— netstat 没答案（Windows 上没有
///      netstat、端口还没被登记）、或非 Windows 上的便宜来源
///   3. Linux 上扫 `/proc/*/cmdline` 找 `--serve 127.0.0.1:<port>`
///
/// 拿不到就返回 None：管理端显示成 "—"，不影响别的列。
fn pid_of_port(home: &Path, port: u16, pids: &mut PortPids) -> Option<u32> {
    let needle = format!("127.0.0.1:{port}");
    // 1. 现场（Windows）。
    //
    // 以前登记表排前面，理由是"便宜"；但它是**别人写的**，会过期。实测真实 home
    // 的 peers.tsv 三条全指向已经不存在的 pid（2612 / 17676），其中第三条的
    // 14120 眼下是 msedgewebview2.exe —— 管理端会把浏览器显示成"这个会话的进程"，
    // 再点"停止"就打到浏览器头上了。这与本模块"只信现场"的规矩相违。
    // netstat 表是按一次 /api/procs 缓存的（PortPids），不是每行都跑。
    if let Some(pid) = pids.listening(port) {
        return Some(pid);
    }
    // 2. 登记表
    if let Ok(text) = std::fs::read_to_string(home.join("peers.tsv")) {
        for line in text.lines() {
            let cols: Vec<&str> = line.split('\t').collect();
            if cols.len() >= 3 && cols[1] == port.to_string() {
                if let Ok(pid) = cols[2].trim().parse::<u32>() {
                    return Some(pid);
                }
            }
        }
    }
    // 3. /proc 扫描（只在 unix 上有）
    #[cfg(target_os = "linux")]
    {
        let Ok(dir) = std::fs::read_dir("/proc") else { return None };
        for entry in dir.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            let Ok(pid) = name.parse::<u32>() else { continue };
            let Ok(raw) = std::fs::read(entry.path().join("cmdline")) else { continue };
            if raw.is_empty() { continue }
            let text = String::from_utf8_lossy(&raw);
            if text.contains("--serve") && text.contains(&needle) {
                return Some(pid);
            }
        }
    }
    let _ = needle;
    None
}

/// 进程表：会话 / 标题 / 端口 / 存活 / 运行中 / 点名的包。
pub fn list(home: &Path, sessions_json: &[u8]) -> Vec<u8> {
    let mut rows: Vec<Value> = serde_json::from_slice::<Vec<Value>>(sessions_json).unwrap_or_default();
    // 最近活动的排前面：管理端第一眼要看的正是"刚才在干的那些"。
    rows.sort_by(|a, b| {
        let am = a.get("mtime").and_then(|v| v.as_i64()).unwrap_or(0);
        let bm = b.get("mtime").and_then(|v| v.as_i64()).unwrap_or(0);
        bm.cmp(&am)
    });

    let mut out: Vec<Value> = Vec::new();
    let mut pids = PortPids::new();
    for row in rows {
        let id = row.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if id.is_empty() {
            continue;
        }
        let port = crate::forward::loopback_port(home, &id);
        let alive = port.map(connectable).unwrap_or(false);
        out.push(json!({
            "session": id,
            "title": row.get("title").cloned().unwrap_or(Value::Null),
            "port": port,
            "pid": port.and_then(|p| pid_of_port(home, p, &mut pids)),
            "alive": alive,
            "running": port.map(turn_running).unwrap_or(false),
            "packs": row.get("packs").cloned().unwrap_or(Value::Null),
            "mtime": row.get("mtime").cloned().unwrap_or(Value::Null),
        }));
    }
    serde_json::to_vec(&out).unwrap_or_else(|_| b"[]".to_vec())
}

/// 起一份进程（已经有就是复用）。
pub fn start(home: &Path, session: &str) -> Result<u16, String> {
    crate::worker::ensure(home, session)
}

/// 清掉指向死端口的便条。返回清了几条。
///
/// 两种"便条"都要清：
///   · `sessions/<id>/endpoint` —— 老工作进程写的那种（现在的 worker 不写了，
///     但别的安装/包可能还在写，清理动作不能只认新的）
///   · `workers.json` 里连不上的条目（registry::prune）—— 这才是现在真正会积起来的
///     那一份：工作进程空闲退出后条目还在，管理端点「清理死条目」以前什么都清不掉
///     （`removed` 恒为 0），因为它只看 endpoint 文件。
pub fn prune(home: &Path) -> usize {
    let dir = home.join("sessions");
    let mut removed = 0usize;
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let path = entry.path().join("endpoint");
            if !path.is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let port = crate::forward::loopback_port(home, &name);
            if port.map(connectable).unwrap_or(false) {
                continue;
            }
            // `loopback_port` 探活失败时已经删过一次；这里兜住"端口解析不出来"的情况。
            if std::fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
    }
    removed + dead_worker_entries(home)
}

/// `workers.json` 里连不上的条目有几个；同时把它们清掉（`registry::prune` 做清理，
/// 这里只是把"清了几条"数出来 —— 那个函数不返回数量，而 `registry.rs` 不是本文件
/// 的地盘，不该为了一句计数改它的签名）。
fn dead_worker_entries(home: &Path) -> usize {
    let Ok(text) = std::fs::read_to_string(home.join("workers.json")) else {
        return 0;
    };
    let Ok(value) = serde_json::from_str::<Value>(&text) else {
        return 0;
    };
    let Some(object) = value.as_object() else {
        return 0;
    };
    let dead = object
        .values()
        .filter_map(|raw| raw.as_u64())
        // 用 registry 自己那套 40 毫秒快速探活（alive_quick），不是这里 120 毫秒的
        // connectable：两个阈值不一样，就会出现"我数到 2 条、它清掉 3 条"的错报。
        // 判据必须和动手的那份一致。
        .filter(|port| {
            TcpStream::connect_timeout(
                &SocketAddr::from(([127, 0, 0, 1], *port as u16)),
                Duration::from_millis(40),
            )
            .is_err()
        })
        .count();
    if dead > 0 {
        crate::registry::prune(home);
    }
    dead
}

/// 一个最小的本机 POST：给工作进程送 `/api/cancel`。
fn post(port: u16, path: &str, body: &str) -> std::io::Result<()> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))?;
    stream.set_read_timeout(Some(Duration::from_secs(4)))?;
    stream.set_write_timeout(Some(Duration::from_secs(4)))?;
    let head = format!(
        "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()?;
    let mut sink = [0u8; 256];
    let _ = stream.read(&mut sink);
    Ok(())
}

/// 停止这个对话正在跑的那一轮（送到真正在跑的那份进程）。
pub fn stop(home: &Path, session: &str) -> bool {
    let Some(port) = crate::forward::loopback_port(home, session) else {
        // 没有自己的进程：这一轮可能就跑在入口里。
        crate::cancel::shared().request();
        return true;
    };
    let body = json!({ "session": session }).to_string();
    post(port, &format!("/api/cancel?session={session}"), &body).is_ok()
}
