//! 管理端的数据面：谁在跑、在哪个端口、能不能停。
//!
//! # 为什么要有它
//!
//! 一个对话一个进程之后，"哪个进程在服务哪个对话"这件事散在三处：内核推的会话清单
//! （sessions）、`sessions/<id>/endpoint`（那张便条）、以及真正在监听的端口。界面不该
//! 去拼这三样，所以在这里合成一张表给 `/api/procs`。
//!
//! # 只信现场
//!
//! 便条会过期（进程死了它还在，我们在这上面栽过）。所以 `alive` 是**真的连一下**，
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

/// 监听这个端口的那份进程的 pid。
///
/// 两种来源，先便宜后精确：
///   1. `peers.tsv`（server-ops 包写的登记表）—— 有就用，不扫 /proc
///   2. Linux 上扫 `/proc/*/cmdline` 找 `--serve 127.0.0.1:<port>`
///
/// 拿不到就返回 None：管理端显示成 "—"，不影响别的列。
fn pid_of_port(home: &Path, port: u16) -> Option<u32> {
    let needle = format!("127.0.0.1:{port}");
    // 1. 登记表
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
    // 2. /proc 扫描（只在 unix 上有）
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
            "pid": port.and_then(|p| pid_of_port(home, p)),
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
pub fn prune(home: &Path) -> usize {
    let dir = home.join("sessions");
    let Ok(entries) = std::fs::read_dir(&dir) else { return 0 };
    let mut removed = 0usize;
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
    removed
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
