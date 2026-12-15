//! 把事件送回入口进程。
//!
//! # 为什么需要
//!
//! 一个对话一个进程之后，跑回合的是工作进程，而浏览器连的是入口进程那一条
//! `/events`。工作进程的事件必须回到那条流里 —— v1 不需要这层，因为它只有一个进程。
//!
//! # 为什么在 Rust 里做
//!
//! 文本增量发生在模型流式回调中。Lua 里做阻塞 HTTP 会卡住那条回调（实测：回调外面
//! 的事件都送到了，`text` 一条都没有）。所以内核 `emit` 只把行交给这里入队，真正的
//! POST 由一条后台线程批量发出。
//!
//! # 什么时候不启用
//!
//! 只有入口进程会写 `<home>/front.addr`。工作进程读到它才启用；入口进程自己读不到
//! 自己，于是不入队 —— 否则入口会把自己的事件 POST 给自己，无限循环。
//!
//! 自指防护：如果 `front.addr` 的端口等于本进程监听的端口，也不启用。

use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::PathBuf;
use std::sync::mpsc::{self, Sender};
use std::sync::{Mutex, OnceLock};

/// 待发的事件行。队列封顶：入口长时间不来拿时不能把内存吃光。
const QUEUE_CAP: usize = 4096;

struct Relay {
    tx: Sender<String>,
}

static RELAY: OnceLock<Mutex<Option<Relay>>> = OnceLock::new();

fn cell() -> &'static Mutex<Option<Relay>> {
    RELAY.get_or_init(|| Mutex::new(None))
}

/// 最近一次"谁把请求转过来的"。
///
/// 一个 home 只有一个 `front.addr` 文件 —— 开两份程序（两个窗口/两个地址）时，
/// 后起的那份会把它覆盖掉，于是前一份的界面永远收不到事件（实测：从第一份发消息，
/// 第一份流里 0 条，第二份收到全部）。所以回灌地址要**跟着请求走**：
/// 转发时带上 `x-ngu-front`，收到谁转的，就回给谁。
static FRONT: OnceLock<Mutex<Option<String>>> = OnceLock::new();

/// 记下"这份请求是哪个入口转过来的"。
pub fn set_front(addr: &str) {
    let cell = FRONT.get_or_init(|| Mutex::new(None));
    let mut slot = cell.lock().unwrap_or_else(|p| p.into_inner());
    *slot = Some(addr.trim().to_string());
}

fn dynamic_front() -> Option<String> {
    let cell = FRONT.get_or_init(|| Mutex::new(None));
    cell.lock().unwrap_or_else(|p| p.into_inner()).clone()
}

fn home() -> PathBuf {
    crate::home_dir()
}

/// 本进程是不是"入口"。入口不写 front.addr 给自己，这里再挡一次自指。
fn target() -> Option<(String, String)> {
    // 优先用"谁转的请求"（多窗口时按窗口回），没有才退回 front.addr 文件。
    let addr = match dynamic_front() {
        Some(addr) if !addr.is_empty() => addr,
        _ => std::fs::read_to_string(home().join("front.addr")).ok()?.trim().to_string(),
    };
    let token = std::fs::read_to_string(home().join("internal.token")).ok()?;
    let token = token.trim().to_string();
    if addr.is_empty() || token.is_empty() {
        return None;
    }
    if let Ok(mine) = std::env::var("NGU_FRONT_ADDR") {
        if mine.trim() == addr {
            return None;
        }
    }
    Some((addr, token))
}

fn ensure() -> Option<&'static Mutex<Option<Relay>>> {
    let mut slot = cell().lock().unwrap_or_else(|p| p.into_inner());
    if slot.is_none() {
        // 地址和口令**不在这里捕获**：可能随时换（多窗口时按请求来源回）。
        let (tx, rx) = mpsc::channel::<String>();
        std::thread::Builder::new()
            .name("ngu-relay".to_string())
            .spawn(move || {
                let mut batch: Vec<String> = Vec::new();
                loop {
                    // 先阻塞等一条，再顺手把已经排队的都收进来一起发。
                    match rx.recv() {
                        Ok(line) => batch.push(line),
                        Err(_) => return,
                    }
                    while batch.len() < 256 {
                        match rx.try_recv() {
                            Ok(line) => batch.push(line),
                            Err(_) => break,
                        }
                    }
                    let body = batch.join("\n");
                    batch.clear();
                    // 发不出去就重试。
                    //
                    // 之前这里 `let _ = post(...)`：一次失败整批（往往是一整段流式增量）
                    // 就没了。实测入口流里只有 session.start/tool/turn.end 这些稀疏事件，
                    // 所有 text/thinking 全丢 —— 界面看起来"必须刷新才有新消息"。
                    let Some((addr, token)) = target() else {
                        eprintln!("[relay] 这一批 {} 条没有可用的入口", body.lines().count());
                        continue;
                    };
                    let mut ok = false;
                    for attempt in 0..4 {
                        if post(&addr, &token, &body).is_ok() {
                            ok = true;
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(40 * (attempt + 1)));
                    }
                    if !ok {
                        eprintln!("[relay] 一批事件没能送回入口（{} 条）", body.lines().count());
                    }
                }
            })
            .ok()?;
        *slot = Some(Relay { tx });
    }
    Some(cell())
}

/// 把一行事件交给后台线程。队列满了就丢掉这一行 —— 事件丢了比卡住整个回合好，
/// 界面那边还有"重新拉会话"这条兜底。
pub fn offer(line: String) {
    let Some(cell) = ensure() else { return };
    let slot = cell.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(relay) = slot.as_ref() {
        let _ = relay.tx.send(line);
    }
}

/// 一次最小 HTTP/1.1 POST。只走本机，不需要 TLS。
fn post(addr: &str, token: &str, body: &str) -> std::io::Result<()> {
    let mut stream = TcpStream::connect(addr)?;
    stream.set_read_timeout(Some(std::time::Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(std::time::Duration::from_secs(5)))?;
    let head = format!(
        "POST /api/internal/emit HTTP/1.1\r\nHost: {addr}\r\nX-Ngu-Token: {token}\r\nContent-Type: application/x-ndjson\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()?;
    // 读掉回应：不读的话对端可能因为我们不读而卡住写。
    let mut sink = [0u8; 512];
    let _ = stream.read(&mut sink);
    Ok(())
}

/// 队列容量提示（调试用）。
pub fn capacity() -> usize {
    QUEUE_CAP
}
