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

/// 把登记簿写回 `workers.json`。
///
/// # 为什么先写临时文件再换名
///
/// `std::fs::write` 是截断后写：写到一半崩了/断电，`workers.json` 就是半截 JSON。
/// 下一次 `load` 解析失败 → 表变空 → 那些**还在跑**的工作进程全部"没登记"，
/// 于是下一个请求又给它起一份（同一个会话两份进程写一个 jsonl，正是这个文件头
/// 说要避免的事）。`rename` 在同一个目录里是原子的：读者要么看到旧的完整文件，
/// 要么看到新的完整文件。临时名带 pid，两个进程同时写不会互相踩。
fn save(home: &Path, map: &HashMap<String, u16>) {
    let mut object = serde_json::Map::new();
    for (key, port) in map {
        object.insert(key.clone(), serde_json::json!(port));
    }
    let body = serde_json::Value::Object(object).to_string();
    let target = book(home);
    let tmp = home.join(format!("workers.json.tmp-{}", std::process::id()));
    if std::fs::write(&tmp, body.as_bytes()).is_err() {
        return;
    }
    // Windows 上 rename 到已存在的目标会失败（Unix 是覆盖），先试一次再删旧的试一次。
    // 删了旧的再 rename 会有一个"文件不在"的窗口 —— 但比起写半截 JSON，那一瞬间
    // 读不到文件只意味着"表里没有"（load 会得到空表，下次 record 再补上），不会
    // 留下解析不了的文件。
    if std::fs::rename(&tmp, &target).is_err() {
        let _ = std::fs::remove_file(&target);
        if std::fs::rename(&tmp, &target).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

/// 清掉登记簿里已经连不上的条目（工作进程空闲退出后会留下这种；以前只在"查某个
/// 具体会话"时才顺带清一个，于是 workers.json 越积越长）。
///
/// # 什么时候被调
///
/// `record()`（起新工作进程时）顺带一次，手动清理端点一次，以及**每次查端口时**
/// 走 [`prune_if_due`] 的节流版本 —— 少了最后这一条，一个没有新对话的实例里
/// 空闲退出的工作进程留下的条目就一直留在 `workers.json` 里（`load` 每次都要解析
/// 整份 JSON，条目越多越慢，而且管理端那张表会列出早就不在的进程）。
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

/// 距上次全量清理过了多少秒。0 = 还没清理过。
static LAST_PRUNE: OnceLock<Mutex<u64>> = OnceLock::new();

/// 多少秒才允许一次全量清理。
///
/// # 为什么节流
///
/// `prune` 要对每个条目做一次 TCP 连接（40 毫秒超时）。查端口是**每个属于某个
/// 对话的请求**都走的路（`forward::loopback_port`），不节流就等于每次请求都去连
/// 一遍所有 worker —— 那会把本来是个 map 查找的事情变成网络探测。
/// 一分钟一次足够：条目只会因为"工作进程空闲退出"而变脏，那不是秒级的事。
const PRUNE_EVERY_SECS: u64 = 60;

/// 该清理了才清理。走查端口这条路时顺带调一次（见 [`prune`] 的说明）。
fn prune_if_due(home: &Path) {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    let slot = LAST_PRUNE.get_or_init(|| Mutex::new(0));
    let mut last = slot.lock().unwrap_or_else(|p| p.into_inner());
    // `now < *last`（时钟被拨回去）也当成"该清理了"：一直等着会把清理饿死。
    if now >= *last && now - *last < PRUNE_EVERY_SECS {
        return;
    }
    *last = now;
    drop(last);
    prune(home);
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
    // 顺带（节流地）清一次死条目：查端口是每个属于某个对话的请求都会走的路，
    // 这里补上了 `prune` 以前只在 `record()`（起新工作进程）时才跑的缺口 ——
    // 一个不再有新对话的实例里，空闲退出的工作进程留下的条目会一直留在
    // workers.json 里，而管理端那张表会列出早就不在的进程。
    prune_if_due(home);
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
