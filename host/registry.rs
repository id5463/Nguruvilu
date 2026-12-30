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
        *slot = Some(read_book(home));
    }
    slot.clone().unwrap_or_default()
}

/// 磁盘上那份登记簿（不碰内存槽）。
///
/// 单独拆出来是因为"以磁盘为准做一次清理"这件事和"取内存里的表"是两回事：
/// `load` 只读一次盘（`OnceLock` 的槽一旦有值就再也不看磁盘），于是外部改过
/// `workers.json` 之后内存里的表是旧的 —— N6-C 就栽在这上面（数出 50 条死条目、
/// 清掉 0 条）。清理必须重读磁盘。
fn read_book(home: &Path) -> HashMap<String, u16> {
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
    map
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
/// 具体会话"时才顺带清一个，于是 workers.json 越积越长）。**返回清掉了几条。**
///
/// # 返回数量的意义（N6-C）
///
/// 以前它是个 `()`，于是管理端那次数（`procs::prune` 的 `removed`）只能自己另读
/// 一份磁盘再数一遍 —— 而它数的那份、这里清的那份可以不是同一张表（见下）。
/// 现在数量从"真的动手清的那个循环"里直接数出来，两处口径不可能再对不上。
///
/// # 为什么要重读磁盘，而不是用内存里的表
///
/// `load` 只在内存槽为 `None` 时读一次盘，之后永远返回缓存 —— 缓存一旦是空表，
/// 外部（管理端的"清理死条目"、别人手工改 `workers.json`、或另一个进程）往文件里
/// 写进去的死条目就永远清不掉：实测写 50 条死端口 → `POST /api/procs/prune`
/// 报 `removed:50`、磁盘上仍是 50 条。清盘上的东西必须看盘上现在有什么。
///
/// # 什么时候被调
///
/// `record()`（起新工作进程时）走 [`prune_if_due`] 的节流版本，手动清理端点一次
/// 无条件清，以及**每次查端口时**也走节流版本 —— 少了最后这一条，一个没有新对话
/// 的实例里空闲退出的工作进程留下的条目就一直留在 `workers.json` 里（`load` 每次
/// 都要解析整份 JSON，条目越多越慢，而且管理端那张表会列出早就不在的进程）。
pub fn prune(home: &Path) -> usize {
    let mut snapshot = read_book(home);
    // 顺便把"内存里认、盘上还没有"的条目也并进来：`load` 可能是早前写坏的旧视图，
    // 只按盘上的表清会让那种残留永远留在内存槽里（`port()` 看的是内存）。
    snapshot.extend(load(home));
    if snapshot.is_empty() {
        return 0;
    }
    // 探活并行做：50 个死端口 × 40 ms 顺序探是 2.0~2.4 秒（实测 2.4–7.7 s），
    // 而这是"打开管理端那张表""起一份新工作进程"都会走的路。8 路并行 → 50 条
    // 大约 6 个批次（~0.24 s，死端口连接在 Windows 上是直接 RST，不吃满 40 ms）。
    // 为什么设 8：并发探测本身对别的工作进程是新连接，别把人家 accept 队列压满。
    let entries: Vec<(String, u16)> = snapshot.into_iter().collect();
    let dead: Vec<String> = parallel_filter_dead(entries, 8);
    let mut removed = 0usize;
    for session in dead {
        // forget 自己会看"内存里有没有这条"再决定要不要写盘；死条目在内存里也可能
        // 只有一份，所以两处都要清 —— forget 做全了。
        if forget_returns(home, &session) {
            removed += 1;
        }
    }
    removed
}

/// 按 8 路并行探活，返回连不上的那些会话 id。
fn parallel_filter_dead(entries: Vec<(String, u16)>, lanes: usize) -> Vec<String> {
    let lanes = lanes.max(1).min(entries.len().max(1));
    let chunk = entries.len().div_ceil(lanes).max(1);
    let mut dead = Vec::new();
    std::thread::scope(|scope| {
        let mut handles = Vec::new();
        for slice in entries.chunks(chunk) {
            let slice: Vec<(String, u16)> = slice.to_vec();
            handles.push(scope.spawn(move || {
                slice
                    .into_iter()
                    .filter(|(_, port)| !alive_quick(*port))
                    .map(|(session, _)| session)
                    .collect::<Vec<String>>()
            }));
        }
        for handle in handles {
            if let Ok(part) = handle.join() {
                dead.extend(part);
            }
        }
    });
    dead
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

/// 该清理了才清理。**返回这次清掉了几条**（没到点就是 0）。
///
/// 走查端口这条路时顺带调一次（见 [`prune`] 的说明），`record()` 也走它
/// （F7：以前 `record()` 直接调无节流的 `prune(home)`，于是每起一份工作进程
/// 就要把整张表探一遍 —— 50 个死端口实测 2.4–7.7 秒，全都压在那个本来只是
/// "写一行登记"的调用上）。
fn prune_if_due(home: &Path) -> usize {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    let slot = LAST_PRUNE.get_or_init(|| Mutex::new(0));
    let mut last = slot.lock().unwrap_or_else(|p| p.into_inner());
    // `now < *last`（时钟被拨回去）也当成"该清理了"：一直等着会把清理饿死。
    if now >= *last && now - *last < PRUNE_EVERY_SECS {
        return 0;
    }
    *last = now;
    // 锁不能跨 `prune` 持有：那要探几秒的网，期间别的线程查端口会被这颗锁挡住。
    drop(last);
    prune(home)
}

/// 距上次物理清理过了多少秒。0 = 还没清理过。`prune_once` 是人按按钮/管理端来的。
static LAST_FORCED: OnceLock<Mutex<u64>> = OnceLock::new();

/// 手动清理（管理端「清理死条目」），节流到 10 秒一次 —— **返回这次清掉了几条**。
///
/// 为什么它不直接调 `prune`：打这个按钮的人常连着点几下（页面刷新/手滑），
/// 每次都全表 40 ms 探活是 2 秒级的卡顿；10 秒的窗口对"手点"足够，而真正的
/// 定时清理另有 `prune_if_due`（60 秒）。返回真实数量，所以第二次点会得到 0
/// —— 这比"每次都说清了 50 条"诚实。
pub fn prune_once(home: &Path) -> usize {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    let slot = LAST_FORCED.get_or_init(|| Mutex::new(0));
    let mut last = slot.lock().unwrap_or_else(|p| p.into_inner());
    if now >= *last && now - *last < 10 {
        return 0;
    }
    *last = now;
    drop(last);
    prune(home)
}

/// 起了一份工作进程：记下它在哪个端口。
pub fn record(home: &Path, session: &str, port: u16) {
    if !safe(session) {
        return;
    }
    // F7：以前这里是 `prune(home)`（无节流）。`record` 是"刚起了一份工作进程"时
    // 调用的，它的正事是写一行登记；顺带全表探活意味着每起一个会话就要探几十个
    // 端口，而这项工作 `port()` 那边的 `prune_if_due` 已经在做了。改成节流版。
    prune_if_due(home);
    let mut map = load(home);
    map.insert(session.to_string(), port);
    save(home, &map);
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if let Some(current) = slot.as_mut() {
        current.insert(session.to_string(), port);
    }
}

/// 忘掉它（进程没了）。返回"确实忘掉了"（盘上或内存里原本有它）。
pub fn forget(home: &Path, session: &str) -> bool {
    forget_returns(home, session)
}

fn forget_returns(home: &Path, session: &str) -> bool {
    let mut map = load(home);
    let from_disk = map.remove(session).is_some();
    if from_disk {
        save(home, &map);
    }
    let mut from_mem = false;
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if let Some(current) = slot.as_mut() {
        from_mem = current.remove(session).is_some();
    }
    from_disk || from_mem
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
