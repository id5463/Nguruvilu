//! 会话 → 工作进程端口 的登记簿，以及"这一轮在不在跑"。
//!
//! 以前这两件事散在文件里：
//!   sessions/<id>/endpoint  谁在服务这个对话（每个工作进程自己写）
//!   sessions/<id>.lock      在不在跑（工作进程写；进程被杀就没人删 → 僵死绿灯）
//!
//! 现在都由**入口进程**一家持有：
//!   · 内存里的 HashMap（起工作进程时记上）
//!   · 落一份 <home>/workers.json（入口重启后还能接上活着的）
//!   · "在不在跑"由工作进程从它自己发出的事件里判断（observe），
//!     入口想知道就问那个进程的 /api/status。
//!
//! 一个写者，一句答案 —— 没有谁和谁对不上。

use std::collections::HashMap;
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

static PORTS: OnceLock<Mutex<Option<HashMap<String, u16>>>> = OnceLock::new();
static BUSY: AtomicBool = AtomicBool::new(false);

fn cell() -> &'static Mutex<Option<HashMap<String, u16>>> {
    PORTS.get_or_init(|| Mutex::new(None))
}

/// 会话 id 是路径/键的一段，不许有分隔符。
fn safe(id: &str) -> bool {
    !id.is_empty() && !id.contains('/') && !id.contains('\\') && !id.contains("..")
}

fn book(home: &Path) -> PathBuf {
    home.join("workers.json")
}

/// 内存里的表；第一次用时从 workers.json 读回来。
fn load(home: &Path) -> HashMap<String, u16> {
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if slot.is_none() {
        let mut map: HashMap<String, u16> = HashMap::new();
        if let Ok(text) = std::fs::read_to_string(book(home)) {
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
                if let Some(object) = value.as_object() {
                    for (key, raw) in object {
                        if let Some(port) = raw.as_u64() {
                            map.insert(key.clone(), port as u16);
                        }
                    }
                }
            }
        }
        *slot = Some(map);
    }
    slot.clone().unwrap_or_default()
}

fn save(home: &Path, map: &HashMap<String, u16>) {
    let mut object = serde_json::Map::new();
    for (key, port) in map {
        object.insert(key.clone(), serde_json::json!(port));
    }
    let _ = std::fs::write(book(home), serde_json::Value::Object(object).to_string());
}

/// 清掉登记簿里已经连不上的条目（工作进程空闲退出后会留下这种；以前只在"查某个
/// 具体会话"时才顺带清一个，于是 workers.json 越积越长）。
pub fn prune(home: &Path) {
    let snapshot = load(home);
    let dead: Vec<String> = snapshot
        .iter()
        .filter(|(_, port)| !alive_quick(**port))
        .map(|(session, _)| session.clone())
        .collect();
    for session in dead {
        forget(home, &session);
    }
}

/// 起了一份工作进程：记下它在哪个端口。
pub fn record(home: &Path, session: &str, port: u16) {
    if !safe(session) {
        return;
    }
    prune(home);
    let mut map = load(home);
    map.insert(session.to_string(), port);
    save(home, &map);
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if let Some(current) = slot.as_mut() {
        current.insert(session.to_string(), port);
    }
}

/// 忘掉它（进程没了）。
pub fn forget(home: &Path, session: &str) {
    let mut map = load(home);
    if map.remove(session).is_some() {
        save(home, &map);
    }
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if let Some(current) = slot.as_mut() {
        current.remove(session);
    }
}

/// 快速探活（40 毫秒）：清死条目用，别把 dispatch 线程卡住。
fn alive_quick(port: u16) -> bool {
    TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(40),
    )
    .is_ok()
}

fn alive(port: u16) -> bool {
    TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(120),
    )
    .is_ok()
}

/// 这个对话的工作进程端口。记录在但连不上 → 顺手清掉。
pub fn port(home: &Path, session: &str) -> Option<u16> {
    if !safe(session) {
        return None;
    }
    let map = load(home);
    let port = map.get(session).copied()?;
    if alive(port) {
        return Some(port);
    }
    forget(home, session);
    None
}

/// 工作进程里：每来一条事件更新"这一轮在不在跑"。
///
/// 只有工作进程自己知道答案（回合跑在它的 Lua 线程里）；它把答案摆在这里，
/// 入口想知道就问它的 /api/status。
pub fn observe(line: &str) {
    if line.contains("\"session.start\"") {
        BUSY.store(true, Ordering::Relaxed);
    } else if line.contains("\"session.end\"") {
        BUSY.store(false, Ordering::Relaxed);
    }
}

/// 这一轮在不在跑。
pub fn busy() -> bool {
    BUSY.load(Ordering::Relaxed)
}
