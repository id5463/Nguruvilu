//! `host.http` — the server that puts the kernel on a socket.
//!
//! # Two threads, one queue
//!
//! Lua is single-threaded and its state may only be touched from the thread
//! that made it. A conversation blocks for seconds, so serving requests on the
//! same thread means the browser sees nothing until the model finishes.
//!
//! The split:
//!
//! * **this thread** — HTTP. It never calls Lua. A prompt goes into a queue;
//!   polled events come out of another.
//! * **the kernel thread** — takes a prompt from that queue, runs it, pushes
//!   events back.
//!
//! Nothing crosses except `String`s behind a mutex, which is the only kind of
//! sharing a single-threaded runtime can do safely.
//!
//! # What it does not do
//!
//! No TLS, no keep-alive, no chunked responses, no compression. It binds to
//! loopback and serves one machine's browser.

use std::collections::VecDeque;

/// 工作进程触发的"会话状态变了"脏位。HTTP 线程只置位；内核线程取走并清掉，
/// 然后重推清单 + `host.emit(sessions.changed)` —— 壳靠那条事件取列表，不轮询。
pub static SESSIONS_DIRTY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// 这个进程最后一次收到 HTTP 请求的时刻（Unix 秒）。工作进程拿它算"闲置多久"：
/// 没有请求 + 没有 SSE 客户端挂着 + 不在跑回合 → 自己退出（main.lua M.serve）。
pub static LAST_REQUEST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// 距最后一次请求过了多少秒（还没收到过请求时算 0 = 不催它退出）。
pub fn idle_secs() -> u64 {
    let last = LAST_REQUEST.load(std::sync::atomic::Ordering::Relaxed);
    if last == 0 {
        return 0;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    now.saturating_sub(last)
}

/// 这个进程当前挂着的 SSE 订阅数（iframe 被隐藏/关掉就掉下来）。
pub fn sse_clients() -> usize {
    SUBSCRIBERS.load(std::sync::atomic::Ordering::Relaxed)
}
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};

/// A queue of strings that several threads may touch.
///
/// `Condvar` rather than polling: the kernel thread blocks here between
/// conversations, and a sleep loop would wake it 100 times a second for nothing.
#[derive(Default)]
pub struct Queue {
    items: Mutex<VecDeque<String>>,
    ready: Condvar,
}

impl Queue {
    pub fn push(&self, item: String) {
        let mut items = self.items.lock().unwrap_or_else(|p| p.into_inner());
        items.push_back(item);
        // Cap it: a browser that fires prompts faster than the kernel runs them
        // would otherwise grow this without bound.
        if items.len() > 64 {
            items.pop_front();
        }
        self.ready.notify_one();
    }

    /// Wait up to `wait` for one item.
    ///
    /// `None` on timeout, so the caller can do its own housekeeping (log
    /// rotation, checking a stop flag) instead of blocking forever.
    pub fn take(&self, wait: Duration) -> Option<String> {
        let deadline = Instant::now() + wait;
        let mut items = self.items.lock().unwrap_or_else(|p| p.into_inner());
        loop {
            if let Some(item) = items.pop_front() {
                return Some(item);
            }
            let left = deadline.checked_duration_since(Instant::now())?;
            let (next, timed_out) = self
                .ready
                .wait_timeout(items, left)
                .unwrap_or_else(|p| p.into_inner());
            items = next;
            if timed_out.timed_out() && items.is_empty() {
                return None;
            }
        }
    }

    pub fn len(&self) -> usize {
        self.items.lock().unwrap_or_else(|p| p.into_inner()).len()
    }
}

/// One line pushed to every connected browser.
///
/// # 为什么要一个序号，而不是"已经发了多少条"
///
/// 这里以前把"版本号"和"数组下标"当成同一个数：`since` 传进来的是版本号，
/// 却拿去做 `lines[start..]` 的下标，而缓冲区满了会把最旧的丢掉。结果是累计
/// 事件一旦超过缓冲区容量，**下标就永远追不上版本号，浏览器再也收不到任何
/// 新事件**（实测：发 2055 条之后 `since=2050` 返回 0 条，最后 5 条永久丢失）。
///
/// 现在每条事件带一个单调递增的 `seq`，`since` 只和 `seq` 比，和长度无关。
/// 缓冲区丢掉的跨度用 `gap` 明确告诉调用方 —— 静默丢事件是这类 bug 里最难查的
/// 一种：内核在跑、事件在产生、页面却停在几小时前，而且没有任何地方报错。
#[derive(Default)]
struct Inner {
    /// 最后一条事件的序号。0 表示一条都还没有。
    head: u64,
    lines: VecDeque<(u64, String)>,
}

#[derive(Default)]
pub struct Bus {
    inner: Mutex<Inner>,
    ready: Condvar,
    /// The last session list the kernel published, as JSON.
    sessions: Mutex<Vec<u8>>,
    /// The last "which packs ship UI" list the kernel published, as JSON.
    /// Same shape as the session list, same reason: the HTTP thread may not call Lua.
    packs: Mutex<Vec<u8>>,
    /// 账本里装着的包（含启停状态）。设置页那一栏读它。
    installed: Mutex<Vec<u8>>,
    /// 内核推上来的"生效中的设置"。界面读它，写走另一条队列。
    settings: Mutex<Vec<u8>>,
}

/// 缓冲区上限。够一次长回合的追赶，又不至于把内存留给没人读的历史。
const CAP: usize = 2000;

impl Bus {
    pub fn push(&self, line: String) {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.head += 1;
        let seq = inner.head;
        inner.lines.push_back((seq, line));
        while inner.lines.len() > CAP {
            inner.lines.pop_front();
        }
        // notify_all 而不是 notify_one：SSE 的每条连接都在等同一片内存，
        // 叫醒一个会让其余的等到心跳超时才发现自己漏了。
        self.ready.notify_all();
    }

    /// `from` 之后的事件、当前头序号、以及"有没有断档"。
    ///
    /// `gap` 为真表示调用方要的第一条已经被缓冲区丢掉了，它必须重拉状态而不是
    /// 假装自己看到的还是连续的。
    pub fn since(&self, from: u64) -> (Vec<String>, u64, bool) {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        Self::collect(&inner, from)
    }

    fn collect(inner: &Inner, from: u64) -> (Vec<String>, u64, bool) {
        let oldest = inner.lines.front().map(|(seq, _)| *seq).unwrap_or(inner.head + 1);
        let gap = from + 1 < oldest;
        let events = inner
            .lines
            .iter()
            .filter(|(seq, _)| *seq > from)
            .map(|(_, line)| line.clone())
            .collect();
        (events, inner.head, gap)
    }

    /// 阻塞到 `from` 之后有新事件，或者超时。
    ///
    /// 这是 `/events` 能用一条长连接的原因：等在这里的是宿主的条件变量，不是
    /// 浏览器每 250ms 问一次。超时返回空表示"还没有"，调用方拿去发心跳。
    pub fn wait_since(&self, from: u64, wait: Duration) -> (Vec<String>, u64, bool) {
        let deadline = Instant::now() + wait;
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        loop {
            if inner.head > from {
                return Self::collect(&inner, from);
            }
            let Some(left) = deadline.checked_duration_since(Instant::now()) else {
                return (Vec::new(), inner.head, false);
            };
            let (next, _) = self
                .ready
                .wait_timeout(inner, left)
                .unwrap_or_else(|p| p.into_inner());
            inner = next;
        }
    }

    /// Replace the published session list. The kernel pushes this whenever it
    /// finishes a turn, so the next page load sees the new session.
    pub fn publish_sessions(&self, json: Vec<u8>) {
        *self.sessions.lock().unwrap_or_else(|p| p.into_inner()) = json;
    }

    pub fn sessions(&self) -> Vec<u8> {
        let stored = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
        if stored.is_empty() {
            b"[]".to_vec()
        } else {
            stored.clone()
        }
    }

    /// 设置由内核推上来：`/api/settings` 由 HTTP 线程回答，而它读不到 Lua。
    pub fn publish_installed(&self, json: Vec<u8>) {
        let mut slot = self.installed.lock().unwrap_or_else(|p| p.into_inner());
        *slot = json;
    }

    pub fn installed(&self) -> Vec<u8> {
        let slot = self.installed.lock().unwrap_or_else(|p| p.into_inner());
        if slot.is_empty() { b"[]".to_vec() } else { slot.clone() }
        }

    pub fn publish_settings(&self, json: Vec<u8>) {
        let mut slot = self.settings.lock().unwrap_or_else(|p| p.into_inner());
        *slot = json;
    }

    pub fn settings(&self) -> Vec<u8> {
        let slot = self.settings.lock().unwrap_or_else(|p| p.into_inner());
        if slot.is_empty() { b"{}".to_vec() } else { slot.clone() }
    }

    pub fn publish_packs(&self, json: Vec<u8>) {
        *self.packs.lock().unwrap_or_else(|p| p.into_inner()) = json;
    }

    pub fn packs(&self) -> Vec<u8> {
        let stored = self.packs.lock().unwrap_or_else(|p| p.into_inner());
        if stored.is_empty() {
            b"[]".to_vec()
        } else {
            stored.clone()
        }
    }

    pub fn head(&self) -> u64 {
        self.inner.lock().unwrap_or_else(|p| p.into_inner()).head
    }
}

pub struct Server {
    pub bus: Arc<Bus>,
    pub prompts: Arc<Queue>,
    /// 界面提交的包启停。改磁盘标记只能由内核做，所以这里只排队。
    pub packs: Arc<Queue>,
    /// 界面提交的设置改动。写盘只能由内核做（它有 settings 模块），
    /// 所以 HTTP 线程只管排队，内核每轮取一次。
    pub settings: Arc<Queue>,
    listener: TcpListener,
}

impl Server {
    pub fn bind(addr: &str) -> Result<Self> {
        let listener = TcpListener::bind(addr).with_context(|| format!("binding {addr}"))?;
        // 谁写 front.addr / internal.token：由内核决定（见 cli/main.lua 的 M.serve）。
        // 放在这里写是错的 —— 每个 `--serve` 进程都会覆盖，工作进程会把自己当地址写进去。
        Ok(Self {
            bus: Arc::new(Bus::default()),
            prompts: Arc::new(Queue::default()),
            settings: Arc::new(Queue::default()),
            packs: Arc::new(Queue::default()),
            listener,
        })
    }

    pub fn port(&self) -> Result<u16> {
        Ok(self.listener.local_addr()?.port())
    }

    /// Serve on a background thread and return immediately.
    ///
    /// The listener moves with it; this struct is consumed so the caller cannot
    /// accidentally hold two accept loops on one port.
    pub fn spawn(self, dist: Option<String>) -> Result<u16> {
        let port = self.port()?;
        let bus = Arc::clone(&self.bus);
        let prompts = Arc::clone(&self.prompts);
        let settings = Arc::clone(&self.settings);
        let pack_toggles = Arc::clone(&self.packs);
        std::thread::spawn(move || {
            for stream in self.listener.incoming() {
                let Ok(stream) = stream else { continue };
                // F6：在途连接上限。没设上限时每来一条连接就 `thread::spawn` 一条
                // 常驻线程，实测 300 条"只发了半个头就不动"的连接 → 进程线程数 320：
                // 一个本机进程（或者浏览器里一个还没死透的 iframe 风暴）就能把线程
                // 预算吃光，每个线程 8 MB 栈上限，接着就是分配失败/整进程卡死。
                // 128 的依据：正常一台机器同时开着的会话页 + 轮询 + 静态文件并发也就
                // 十几条；放大到 128 给足余量，又远低于"能把线程预算吃光"的量级。
                // 超了**不开线程**，直接在 accept 出来的这条连接上回 503 并关掉 ——
                // 开线程再回 503 等于"上限只限住了干活的人，没限住线程"。
                let Some(connection_slot) = Slot::acquire(&CONNECTIONS, MAX_CONNECTIONS) else {
                    let _ = write_response(
                        stream,
                        503,
                        "application/json; charset=utf-8",
                        format!(
                            "{{\"error\":\"同时挂着的连接太多（上限 {MAX_CONNECTIONS}），稍后再试\"}}"
                        )
                        .into_bytes(),
                    );
                    continue;
                };
                let bus = Arc::clone(&bus);
                let prompts = Arc::clone(&prompts);
                let settings = Arc::clone(&settings);
                let pack_toggles = Arc::clone(&pack_toggles);
                let dist = dist.clone();
                // One thread per connection is what lets `/api/poll` answer
                // while a prompt is queued.
                std::thread::spawn(move || {
                    // 席位跟着连接走：线程退出（正常收工、出错、panic 展开）都会
                    // `Drop` 归还。放这里而不是 accept 循环里，是因为**在这里**才
                    // 等价于"这条连接真的结束了" —— 提前还就等于又把上限放了。
                    let _connection_slot = connection_slot;
                    let _ = answer(stream, &bus, &prompts, &settings, &pack_toggles, dist.as_deref());
                });
            }
        });
        Ok(port)
    }
}

fn answer(
    stream: TcpStream,
    bus: &Bus,
    prompts: &Queue,
    writes: &Queue,
    toggles: &Queue,
    dist: Option<&str>,
) -> Result<()> {
    // F5b：读请求阶段的超时。以前全文件没有一处 `set_read_timeout`，于是"连上来
    // 不发一个字节"的连接会让这条线程永久阻塞在 `read_line` 上 —— 实测 35 秒后
    // 线程还挂着（这类连接既不是长连接、也不是会话，纯粹是白占一个线程 + 一个
    // 限额席位）。
    //
    // 只设在**读请求**这一阶段：请求行 + 头 + body 全是本机浏览器/curl 一次发完
    // 的东西，30 秒对一个真客户端宽到夸张；而读完请求之后，这条 socket 要么已被
    // 交给 `forward`（那边自己另设读写超时，见 forward.rs）、要么走 `/events`
    // 的长写循环（见下面 `sse` 里把超时改回 None）。
    //
    // **顺序要紧，必须是"先设超时，再 try_clone"**：Windows 上 `try_clone()` 复制
    // 出一个句柄，而 Rust 把读超时记在句柄这一侧（不是 socket 的 SO_RCVTIMEO，
    // 那是 Unix 的语义）——实测顺序反了（clone 之后再对原句柄 set_read_timeout）
    // 时，`reader.read_line` 完全不超时（最小实验 t3.rs：order=0 → 3.02 s 报
    // TimedOut，order=1 → 6 s 还在阻塞）；先设好、clone 时就把超时值一起带过去。
    const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
    stream.set_read_timeout(Some(REQUEST_TIMEOUT))?;

    let mut reader = BufReader::new(stream.try_clone()?);

    let mut request_line = String::new();
    reader.read_line(&mut request_line)?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let path = parts.next().unwrap_or("/").to_string();
    let mut path = path;
    // 记下"这个进程刚刚有请求"：空闲退出看的就是它（事件驱动，不是扫进程）。
    LAST_REQUEST.store(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        std::sync::atomic::Ordering::Relaxed,
    );

    let mut length = 0usize;
    let mut forwarded_here = false;
    // 原样收下的请求头。转发给工作进程时要挑着透传（见 forward.rs）。
    let mut headers: Vec<String> = Vec::new();
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header)? == 0 {
            break;
        }
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        let lowered = header.to_ascii_lowercase();
        headers.push(header.to_string());
        // （x-ngu-front：回灌层删掉后没人再看这个头）
        if lowered.starts_with("x-ngu-forwarded:") {
            // 已经是被转发过来的请求：这一层不能再转，否则会无限自转
            // （实测：工作进程读同一个 endpoint，把请求又发给自己，客户端一直等）。
            forwarded_here = true;
        }
        if let Some(value) = lowered.strip_prefix("content-length:") {
            length = value.trim().parse().unwrap_or(0);
        }
    }

    // 请求体上限：以前是 `vec![0u8; length]`，一个 `Content-Length: 99999999999` 的
    // 请求就让这个进程当场分配几十 GB（连接线程 panic 或被 OOM 杀掉，整个服务一起没）。
    // 我们自己的请求体最大是 `/api/prompt` 的一条消息（实测带多张内联图的提示词也就
    // 几 MB），64 MiB 足够，又不是能拿来打内存的数字。超了直接 413 —— 说清原因，
    // 而不是让对面等到连接被重置。
    const MAX_BODY: usize = 64 * 1024 * 1024;
    if length > MAX_BODY {
        return write_response(
            stream,
            413,
            "application/json; charset=utf-8",
            format!("{{\"error\":\"请求体太大：{length} 字节，上限 {MAX_BODY}\"}}").into_bytes(),
        );
    }
    let mut body = vec![0u8; length];
    if length > 0 {
        reader.read_exact(&mut body)?;
    }

    // 请求读完了：把读超时撤掉（见上面 REQUEST_TIMEOUT 处的说明 —— 它是 socket 级的，
    // 留着会顺着 `try_clone()` 的同一个 socket 作用到后面的 `/events` 长连接上）。
    // 客户端此时已经把请求发完，不再需要读它的任何字节。
    stream.set_read_timeout(None)?;

    // 桌面关窗专用：让单个会话 worker 自关。**绝不在转发层往后传**（放转发逻辑之前），
    // 且只对 NGU_WORKER=1 且 body.home 等于本进程 home 的进程生效——普通入口 / 服务守护进程
    // 收到一律 403，不可能被这条请求关掉。
    if path.split('?').next() == Some("/api/worker/shutdown") {
        let is_worker = std::env::var("NGU_WORKER").map(|v| v == "1").unwrap_or(false);
        let want = serde_json::from_slice::<serde_json::Value>(&body).ok()
            .and_then(|v| v.get("home").and_then(|x| x.as_str()).map(|s| s.to_string()))
            .unwrap_or_default();
        let mine = crate::home_dir().to_string_lossy().to_string();
        let norm = |s: &str| -> String {
            #[cfg(windows)]
            { s.replace('/', "\\").trim_end_matches('\\').to_lowercase() }
            #[cfg(not(windows))]
            { s.trim_end_matches('/').to_string() }
        };
        if is_worker && !want.is_empty() && norm(&want) == norm(&mine) {
            let sent = write_response(stream, 200, "application/json; charset=utf-8",
                br#"{"ok":true}"#.to_vec());
            std::thread::spawn(|| {
                std::thread::sleep(std::time::Duration::from_millis(150));
                crate::worker::shutdown_self_and_children();
            });
            return sent;
        }
        return write_response(stream, 403, "application/json; charset=utf-8",
            br#"{"ok":false,"error":"only session worker of this home"}"#.to_vec());
    }

    // ---- 这一层只做一件事：属于某个对话的请求，转给它自己的工作进程 ----
    //
    // 前端永远只跟自己的来源说话（地址栏不变），所以"这个对话有没有独立进程、
    // 在哪个端口"必须在这一层消化掉。转发目标只认回环地址（见 forward::loopback_port）。
    {
        let home = crate::home_dir();
        let route_session = session_of_request(&method, &path, &body);
        // 这份进程自己就是某个对话（`--serve :port --session <id>` 或窗口模式）：
        // 那个对话的请求**留在这里跑**，不许再转给别的工作进程 —— 否则同一个对话
        // 会有两份进程同时写它，而这里这一份永远不跑回合。
        let pinned = std::env::var("NGU_PINNED").unwrap_or_default();
        // 钉住的进程（窗口模式）= 自成一体：所有对话都在这份进程里跑。
        //
        // 之前只挡了"我自己那一条"，于是在窗口里切到别的对话再发消息，会去起一份
        // 工作进程；而窗口不公布回灌地址，那份进程的事件回不来 —— 界面就永远不动
        // （用户说的"连对话都没办法进行"）。
        // 窗口模式（桌面）自成一体：一份进程服务所有对话，不再派生。
        let desktop = std::env::var("NGU_SELF_CONTAINED").map(|v| !v.is_empty()).unwrap_or(false);
        let self_contained = !pinned.is_empty() || desktop;
        if !forwarded_here && !self_contained {
        if let Some((session, rewritten)) = route_session {
            // 新对话的 id 是这里补的：请求体也要换成带 id 的那份，工作进程按它建会话。
            let body = match rewritten {
                Some(bytes) => bytes,
                None => body.clone(),
            };
            // 这个对话还没有自己的工作进程：给它起一份。
            //
            // 不起的话，两个对话都排在入口里跑 —— 入口一次只跑一个回合，
            // 于是"同时开两个对话"变成排队（用户报的正是这个）。
            // 只在**发消息**时给它起工作进程。
            //
            // 以前"任何属于这个对话的请求"都会起 —— 于是"点开一个对话"（一次 GET）
            // 就多一个 ngu.exe，桌面上堆一片（用户说的"桌面特别乱"）。
            // 读会话、轮询这些没有进程就本地处理，不派生。
            let is_prompt = method == "POST" && path.split('?').next() == Some("/api/prompt");
            let mut target = crate::forward::loopback_port(&home, &session);
            if target.is_none() && is_prompt {
                match crate::worker::ensure(&home, &session) {
                    Ok(port) => {
                        eprintln!("[worker] 会话 {session} 起了工作进程 127.0.0.1:{port}");
                        target = Some(port);
                    }
                    Err(why) => eprintln!("[worker] 会话 {session} 起不来：{why}（这一轮留在这里跑）"),
                }
            }
            if let Some(port) = target {
                eprintln!("[forward] {method} {path} session={session} → 127.0.0.1:{port}");
                match crate::forward::forward(stream, &method, &path, &body, port, &headers) {
                    Ok(()) => eprintln!("[forward] 完成"),
                    Err(error) => eprintln!("[forward] 失败：{error}"),
                }
                return Ok(());
            }
        }
        }
    }

    // ---- 壳：每个对话一个页面（/c/<会话>/…）----
    //
    // 壳里每个标签是一个 iframe，地址 /c/<会话>/ —— 它连的是那个对话自己的进程。
    // 这里只做字节转发：不解析、不缓存、不判活、不记状态。路径去掉 /c/<id> 前缀
    // 交给那个会话的本机回环端口（127.0.0.1，公网碰不到）。
    //
    // 事件流（SSE）也是这条：边收边写，不能攒整包 —— 攒了流式就废了。
    if let Some(tail) = path.strip_prefix("/c/") {
        // 只有**入口**（没被转发过来、也没被钉住的进程）才代理 /c/ 路径。
        // 被钉住的进程自己听到 /c/ 时，查到的 loopback_port 就是它自己 ——
        // 不挡的话又是一次"转发给自己"的无限递归（和刚修的 /api/cancel 同类）。
        // 判断依据要看得住：`NGU_PINNED` 是**会被继承的环境变量**，
        // 桌面窗口从任何带它的父进程启动就带着它 —— 于是窗口里"新建对话"被挡成 404
        // （用户看到的"没办法新建对话"）。`NGU_WORKER=1` 由宿主在起工作进程时设，
        // 只有 worker 有，不会漏出去。
        let is_worker = std::env::var("NGU_WORKER").map(|v| !v.is_empty()).unwrap_or(false);
        if forwarded_here || is_worker {
            return write_response(stream, 404, "application/json; charset=utf-8",
                b"{\"error\":\"/c/ proxy is entry-only\"}".to_vec());
        }
        let (raw_id, rest) = match tail.split_once('/') {
            Some((id, rest)) => (id, rest),
            None => (tail, ""),
        };
        let id = raw_id.to_string();
        if !safe_segment(&id) {
            // N6-F：这里以前把 `raw_id` 原样回显（`会话 id 不合法：{raw_id}`）。那句
            // 是给"用户手改地址栏"看的，但一个带 `../` / `%2e%2e` 的探针请求正好借它
            // 把任意路径成分再读回来一遍 —— 于是 `/c/` 前缀成了一条小便条：把探针
            // 字符串写多长、写成什么，就能在响应里看回来（并且会误导前端以为
            // "这是个真会话"）。诊断字段（home/file/exists）一类本来就不该给非安全段
            // 的 id：判断"这个 id 在不在盘上"的唯一前提是 id 得是个**段**。
            // 规则统一成：不合法 / 带路径成分的 id 只回一句"没有这个会话"，
            // 前端（api.ts / App.tsx）把这个串当"新对话"处理，用户看到的结果不变。
            return write_response(
                stream,
                404,
                "application/json; charset=utf-8",
                r#"{"error":"没有这个会话"}"#.as_bytes().to_vec(),
            );
        }
        let home = crate::home_dir();
        // 只有"发消息"才为这个对话起工作进程。打开页面、读会话、连事件流都不起 ——
        // 以前任何 /c/<id>/... 请求都会 ensure，于是点开一个对话就多一个 ngu.exe。
        let is_prompt = method == "POST" && (rest == "api/prompt" || rest.starts_with("api/prompt?"));
        let mut port = crate::forward::loopback_port(&home, &id);
        if port.is_none() && is_prompt {
            port = crate::worker::ensure(&home, &id).ok();
        }
        if let Some(port) = port {
            let target_path = format!("/{rest}");
            let _ = crate::forward::forward(stream, &method, &target_path, &body, port, &headers);
            return Ok(());
        }
        // 没有工作进程、也不是发消息：把 /c/<id> 前缀摘掉，交给本进程自己的路由。
        //
        // 但先要问一句"这个 id 真的存在吗"。以前不问：`/c/fake-id/` 得到的是本进程
        // 的 index.html（200），壳里的 iframe 于是打开一张**空界面**，前端 base() 还认
        // `/c/fake-id` 这个前缀，所有请求都打在一个永远不存在的会话上 —— 用户看到的是
        // "点进去是个空白对话"，看不出是哪一步错了。现在不存在就给 404（带 id）。
        //
        // "存在"的判据与内核同一处：`sessions/<id>.jsonl`（新建会话先落 header 才有它，
        // 见 session/new.lua）或 `<home>/sessions/<id>/`（会话级设置目录）。HTTP 线程
        // 碰不到 Lua，只能读盘；盘上这两样就是"会话在"的全部证据。
        let exists = {
            let dir = home.join("sessions");
            dir.join(format!("{id}.jsonl")).is_file() || dir.join(&id).is_dir()
        };
        if !exists {
            return write_response(
                stream,
                404,
                "application/json; charset=utf-8",
                format!("{{\"error\":\"没有这个会话：{id}\"}}").into_bytes(),
            );
        }

        // 没有工作进程、而且不是发消息：把 /c/<id> 前缀摘掉，交给本进程自己的路由
        // （读盘、/events 走本进程 bus、dist 静态文件、设置页…）。页面路径按 index.html
        // 走静态文件 —— 不能落到 "/" 那个壳页分支，否则 iframe 里又套一层壳。
        let stripped = rest.trim_start_matches('/');
        path = if stripped.is_empty() || stripped == "index.html" {
            "/index.html".to_string()
        } else {
            format!("/{stripped}")
        };
    }

    // ---- 405：路由只按路径匹配，method 不对时以前会落进"看着像这个路由"的分支 ----
    //
    // 实测（改前）：`DELETE /api/sessions` 拿到 **200** `{}`（`path == "/api/sessions"` 那条
    // 分支不看 method，请求被当成读会话清单处理），`POST /api/version` 也拿 **200**。
    // 客户端以为动作成功了，而服务端什么都没做 —— 这类"假成功"比报错难查得多。
    // 这里按"路径 → 允许的 method"给出 405 + `Allow`（RFC 7231 §6.5.5 要求 405 带 Allow，
    // 否则调用方只能猜它该用什么）。`/c/<id>` 前缀已在上面消化掉，这里看到的是摘掉前缀后
    // 的本机路径；转发给工作进程的请求由工作进程自己过这一关（同一份代码）。
    if let Some(allowed) = allowed_methods(&path) {
        // HEAD 是"GET 不要 body"：凡是读接口都该答（静态文件那条由下面的 write_raw
        // 只写头）。统一在这里认，而不是每张表里再手写一遍 HEAD。
        let ok = allowed.iter().any(|one| *one == method)
            || (method == "HEAD" && allowed.contains(&"GET"));
        if !ok {
            let allow = allowed.join(", ");
            return write_response_allow(
                stream,
                405,
                "application/json; charset=utf-8",
                format!(
                    "{{\"error\":\"{method} 不支持：{}\",\"allow\":\"{allow}\"}}",
                    path.split('?').next().unwrap_or(&path)
                )
                .into_bytes(),
                &allow,
            );
        }
    }

    // 长连接事件流。这是旧内核（`I:\nguruvilu\desktop\src\serve.rs` 的 `sse()`）
    // 就有的东西，v2 重写时退化成了 250 毫秒轮询，于是流式最快只有 4Hz。
    // 连接一直开着不占 Lua 线程：Lua 只负责 `host.emit`，拿走的是这里。
    if path.split('?').next() == Some("/events") {
        return sse(stream, bus);
    }

    if path.starts_with("/api/poll") {
        let since = query_of(&path, "since").and_then(|v| v.parse().ok()).unwrap_or(0);
        let (lines, head, gap) = bus.since(since);
        // `version` 仍然是序号而不是"已经发了多少条"，所以前端把上一次拿到的
        // `version` 原样传回来就是对的 —— 这条接口的语义在 2026-12-09 之前是坏的
        // （版本号被当数组下标用），换了语义之后老前端不改也能正常工作。
        let payload = serde_json::json!({ "version": head, "events": lines, "gap": gap });
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            payload.to_string().into_bytes(),
        );
    }

    if path == "/api/prompt" && method == "POST" {
        let text = String::from_utf8_lossy(&body).to_string();
        let parsed: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
        if parsed.get("text").and_then(|v| v.as_str()).is_none_or(str::is_empty) {
            return write_response(
                stream,
                400,
                "application/json; charset=utf-8",
                "{\"error\":\"text 不能为空\"}".as_bytes().to_vec(),
            );
        }
        // Queued, not run: this thread must stay free to answer the poll that
        // carries the progress of what it just queued.
        //
        // 回应里带上**这条消息属于哪个会话**。界面以前只能靠"第一个到达的
        // session.start"来认新对话 —— 上一个对话还在跑时，它的 session.start
        // 先到就会被误认，于是新建的对话里出现别人的思考和工具记录。
        let session = parsed
            .get("session")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .or_else(|| {
                let pinned = std::env::var("NGU_PINNED").unwrap_or_default();
                if pinned.is_empty() { None } else { Some(pinned) }
            })
            .unwrap_or_else(new_session_id);
        // 体里没有 session 就补一个：内核按它建会话，界面也拿到同一个 id。
        let mut queued = parsed.clone();
        if queued.get("session").and_then(|v| v.as_str()).is_none() {
            if let Some(object) = queued.as_object_mut() {
                object.insert("session".to_string(), serde_json::Value::String(session.clone()));
            }
            prompts.push(queued.to_string());
        } else {
            prompts.push(text);
        }
        let ack = serde_json::json!({ "ok": true, "queued": true, "session": session });
        return write_response(stream, 200, "application/json; charset=utf-8", ack.to_string().into_bytes());
    }

    // 这一份到底是哪个程序、什么时候编的、home 在哪。
    //
    // 存在的理由只有一个：当"列表里有、点进去 404"这种事发生时，第一个要排除的
    // 就是"你跑的根本不是刚修的那一份"。把答案摆在界面上，就不用靠猜。
    // 这一场对话的工作进程在不在跑（只有它自己知道）。
    if path.split('?').next() == Some("/api/status") {
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            format!("{{\"running\":{}}}", crate::registry::busy()).into_bytes(),
        );
    }

    // 工作进程触发入口：这个对话的状态变了（session.start / session.end / 新会话）。
    // 只置脏位；内核下一轮（≤0.5 秒）重推清单并 host.emit(sessions.changed)，壳收到
    // 那条事件才去取 /api/sessions —— 不再 2 秒一次地"检测"。
    if path.split('?').next() == Some("/api/internal/changed") && method == "POST" {
        SESSIONS_DIRTY.store(true, std::sync::atomic::Ordering::Relaxed);
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            br#"{"ok":true,"dirty":true}"#.to_vec(),
        );
    }

    if path.split('?').next() == Some("/api/version") {
        let exe = std::env::current_exe().unwrap_or_default();
        let built = std::fs::metadata(&exe)
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|since| since.as_secs())
            .unwrap_or(0);
        let body = serde_json::json!({
            "version": env!("CARGO_PKG_VERSION"),
            "pid": std::process::id(),
            "exe": exe.to_string_lossy(),
            "exe_built_unix": built,
            "home": crate::home_dir().to_string_lossy(),
        });
        return write_response(stream, 200, "application/json; charset=utf-8",
            body.to_string().into_bytes());
    }

    // 装了哪些包（含启停）。设置页那一栏读它；POST 只排队，改磁盘标记由内核做。
    if path.split('?').next() == Some("/api/installed") {
        return write_response(stream, 200, "application/json; charset=utf-8", bus.installed());
    }
    if path.split('?').next() == Some("/api/packs/toggle") {
        let text = String::from_utf8_lossy(&body).to_string();
        match serde_json::from_str::<serde_json::Value>(&text) {
            Ok(value) if value.get("name").and_then(|v| v.as_str()).is_some() => {
                toggles.push(text);
                return write_response(stream, 200, "application/json; charset=utf-8",
                    br#"{"ok":true,"queued":true}"#.to_vec());
            }
            _ => {
                return write_response(stream, 400, "application/json; charset=utf-8",
                    "{\"error\":\"need { name, enabled }\"}".as_bytes().to_vec());
            }
        }
    }

    // 生效中的设置：内核推上来的快照。GET 直接给，POST 排进队列让内核去写。
    //
    // 为什么 POST 不直接写文件：写设置要经过 settings 模块（它会合并文件层、
    // 包层、命令行层，还要拒绝覆盖一份解析不了的文件），而那是 Lua 的活。
    // HTTP 线程碰不到 Lua，所以只排队 —— 内核每轮取一次，取了就落盘。
    if path.split('?' ).next() == Some("/api/settings") {
        if method == "POST" {
            let text: String = String::from_utf8_lossy(&body).to_string();
            // 只收看得懂的：一份不是 JSON 的请求体排进去，内核每轮都要报一次错。
            match serde_json::from_str::<serde_json::Value>(&text) {
                Ok(value) if value.is_object() => {
                    writes.push(text);
                    return write_response(stream, 200, "application/json; charset=utf-8",
                        br#"{"ok":true,"queued":true}"#.to_vec());
                }
                _ => {
                    return write_response(stream, 400, "application/json; charset=utf-8",
                        "{\"error\":\"设置必须是一个 JSON 对象\"}".as_bytes().to_vec());
                }
            }
        }
        return write_response(stream, 200, "application/json; charset=utf-8", bus.settings());
    }

    // 哪些包带界面。和 /api/sessions 同一个理由：内核已经发布过，这里只是读一份
    // 快照，不走 prompt 队列。
    if path.split('?').next() == Some("/api/packs") {
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            bus.packs(),
        );
    }

    // 包自己的界面文件。路径在 <home>/packs/<id>/ui/ 下，id 和剩余路径都不许带
    // 分隔符或 `..` —— 那会把"包能提供界面"变成"包能读任意文件"。
    if let Some(rest) = path.strip_prefix("/packs/") {
        let rest = rest.split('?').next().unwrap_or(rest);
        let (id, file) = match rest.split_once('/') {
            Some((id, file)) => (id, file),
            None => (rest, "index.html"),
        };
        if crate::http::safe_segment(id) && !file.contains("..") && crate::http::safe_segment_path(file) {
            // 和内核用同一个函数取 home。自己写 `NGU_HOME` 兜底 `"."` 的话，
        // 双击启动的实例会去当前目录里找会话文件 —— 列表看得见、点进去 404。
        let home = crate::home_dir().to_string_lossy().to_string();
            // URL 是 `/packs/<目录名>/ui/<文件…>`，所以 `file` 里已经带着 `ui/`，
            // 这里不能再 join 一次（拼成 `ui/ui/x` 就是永远 404）。
            let full = std::path::Path::new(&home).join("packs").join(id).join(file);
            // 走和 `ui/dist` 同一个按 (len, mtime) 校验的缓存（见 `read_cached`）：
            // 包的界面也是界面的一部分，每次开页面都全量读一遍磁盘没有理由 —— 裸
            // `fs::read` 就是"每次全量读"那一点没被缓存覆盖的地方。
            if let Some(bytes) = read_cached(&full.to_string_lossy(), &full) {
                return write_response(stream, 200, content_type(file), bytes.as_slice());
            }
        }
        return write_response(
            stream,
            404,
            "text/plain; charset=utf-8",
            format!("包里没有这个界面文件：{rest}").into_bytes(),
        );
    }

    // Session list is answered from the bus rather than queued: it is a read of
    // something the kernel already published on `session.list`, and a round trip
    // through the prompt queue would serialise it behind a running conversation.
    // ---- 管理端：进程表与三个动作 ----
    // 管理端页面：**不受任何包影响**（它不走壳的插槽/主题），因为它要是能被
    // 包的 CSS 或面板顶掉，控制面就被数据面接管了。
    if path == "/console" || path == "/console/" {
        return write_response(stream, 200, "text/html; charset=utf-8",
            include_str!("console.html").as_bytes().to_vec());
    }

    if path == "/api/procs" {
        let body = crate::procs::list(&crate::home_dir(), &bus.sessions());
        return write_response(stream, 200, "application/json; charset=utf-8", body);
    }
    if path.split('?').next() == Some("/api/procs/start") {
        let text = String::from_utf8_lossy(&body).to_string();
        let session = serde_json::from_str::<serde_json::Value>(&text)
            .ok()
            .and_then(|v| v.get("session").and_then(|s| s.as_str()).map(str::to_string))
            .unwrap_or_default();
        let home = crate::home_dir();
        let reply = match crate::procs::start(&home, &session) {
            Ok(port) => serde_json::json!({ "ok": true, "port": port }).to_string(),
            Err(why) => serde_json::json!({ "ok": false, "error": why }).to_string(),
        };
        return write_response(stream, 200, "application/json; charset=utf-8", reply.into_bytes());
    }
    if path.split('?').next() == Some("/api/procs/stop") {
        let text = String::from_utf8_lossy(&body).to_string();
        let session = serde_json::from_str::<serde_json::Value>(&text)
            .ok()
            .and_then(|v| v.get("session").and_then(|s| s.as_str()).map(str::to_string))
            .unwrap_or_default();
        let home = crate::home_dir();
        let stopped = crate::procs::stop(&home, &session);
        return write_response(stream, 200, "application/json; charset=utf-8",
            serde_json::json!({ "ok": stopped }).to_string().into_bytes());
    }
    if path.split('?').next() == Some("/api/procs/prune") {
        let removed = crate::procs::prune(&crate::home_dir());
        return write_response(stream, 200, "application/json; charset=utf-8",
            serde_json::json!({ "ok": true, "removed": removed }).to_string().into_bytes());
    }

    if path == "/api/sessions" {
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            bus.sessions(),
        );
    }

    // One session, read straight off disk. The prefix match has to come after the
    // exact match above, or `/api/sessions` would be treated as an id.
    if let Some(id) = path.strip_prefix("/api/sessions/") {
        // 先切掉查询串再取 id：不然 `?tail=0` 会被当成文件名的一部分。
        let (id, query) = match id.split_once('?') {
            Some((head, rest)) => (head, rest),
            None => (id, ""),
        };
        let id = decode_path_segment(id);
        // 和内核用同一个函数取 home。自己写 `NGU_HOME` 兜底 `"."` 的话，
        // 双击启动的实例会去当前目录里找会话文件 —— 列表看得见、点进去 404。
        let home = crate::home_dir().to_string_lossy().to_string();
        // `?tail=N`：界面默认只拿最近 40 条；N=0 表示全要（导出/命令行用）。
        // 整份会话可能有 20 MB 内联截图，实测整份传一次要 286 秒 —— 默认必须收窄。
        let tail = query
            .split('&')
            .find_map(|pair| pair.strip_prefix("tail="))
            .and_then(|value| value.parse::<usize>().ok());
        // 走 `reply`（带按版本号校验的字节缓存）而不是 `read` + `to_json`：同一条
        // 会话连着看五次是最常见的动作（切换、刷新、两台设备），第 2–5 次只做一次
        // 版本号比较。`write_response` 收 `impl AsRef<[u8]>`，`Arc<Vec<u8>>` 不拷一份。
        return match crate::session_read::reply(&home, &id, tail) {
            Some(bytes) => write_response(
                stream,
                200,
                "application/json; charset=utf-8",
                bytes.as_ref().as_slice(),
            ),
            None => {
                // 404 必须自己说清是"文件不在"还是"文件在但读不出来" —— 这两种
                // 原因完全不同，而一句"没有这个会话"把它们混成了一件看起来像
                // 用户点错了的事。
                //
                // 但 N6-F：以前这段诊断**无条件**给出，而且带 `home` 与拼好的绝对
                // 路径 `file`。实测 `GET /api/sessions/..%2f..%2fprobe-exists`
                // 就能从 `exists` 读出"home 外的某个 .jsonl 在不在"（我在 home 外
                // 造一个 probe-exists.jsonl，它就报 true）—— 一个布尔探测任意路径的
                // oracle，顺带把拼出来的绝对路径也回给了浏览器。所以收成两条规则：
                //   1. 只有 id 过 `safe_segment`（纯单段、无 `.`/`..`/分隔符）才给
                //      诊断字段。不够格的 id 只回一句"没有这个会话"—— 它本来也
                //      不可能是一个真会话（内核的 id 规则与这个函数同源）。
                //   2. 就算 id 合法，也不再回 `home` / `file` 这两个绝对路径：前端
                //      `detailOf` 对缺字段是容错的，排错的人要的是"文件在不在 +
                //      这个 home 里有没有相近的名字"，不是把用户的目录结构摊到浏览器
                //      里（`/api/version` 给 home 是另一回事、那是显式诊断入口）。
                if !safe_segment(&id) {
                    return write_response(
                        stream,
                        404,
                        "application/json; charset=utf-8",
                        r#"{"error":"没有这个会话"}"#.as_bytes().to_vec(),
                    );
                }
                let file = std::path::Path::new(&home)
                    .join("sessions")
                    .join(format!("{id}.jsonl"));
                let exists = file.is_file();
                let mut near: Vec<String> = Vec::new();
                if let Ok(entries) = std::fs::read_dir(std::path::Path::new(&home).join("sessions")) {
                    let head: String = id.chars().take(15).collect();
                    for entry in entries.flatten().take(8000) {
                        let name = entry.file_name().to_string_lossy().to_string();
                        if name.starts_with(&head) {
                            near.push(name);
                            if near.len() >= 5 {
                                break;
                            }
                        }
                    }
                }
                let body = serde_json::json!({
                    "error": format!("没有这个会话：{id}"),
                    "exists": exists,
                    "near": near,
                    "note": if exists {
                        "文件在，但读不出来（格式或权限问题）"
                    } else {
                        "这个 home 下没有这个文件"
                    },
                });
                write_response(
                    stream,
                    404,
                    "application/json; charset=utf-8",
                    body.to_string().into_bytes(),
                )
            }
        };
    }

    // 停止按钮。翻转那块原子内存而不是排一条消息：按下的人要的是"立刻就停"，
    // 而排队意味着它得等当前这一轮先跑完 —— 那正是按停止想避免的事。
    //
    // 不看 method、不看 body：前端发的是 `POST` 带 `{session}`，但标识是进程级
    // 的一块内存，服务的是整个进程，所以一条命令行列也一样能用。
    if path.split('?').next() == Some("/api/cancel") {
        // 先翻本进程的停止标志：这一轮可能就跑在这里。
        crate::cancel::shared().request();

        // 再把它送到"真正在跑这一轮"的那份进程去。
        //
        // 一条对话一个进程之后，回合常常跑在它自己的工作进程里；只翻本进程的标志
        // 等于按了没反应 —— 用户那边就是"强烈要求停止、它绝对不停"（实测：
        // 会话 s1797189731-0fc366 在 127.0.0.1:33427 里跑到 250 行还在继续）。
        let session = query_value(&path, "session")
            .or_else(|| {
                serde_json::from_slice::<serde_json::Value>(&body)
                    .ok()
                    .and_then(|value| value.get("session").and_then(|v| v.as_str()).map(str::to_string))
            })
            .unwrap_or_default();
        // 已经是被转发过来的，就不要再转 —— 否则工作进程查到的是**自己的**
        // 端口，会不停地把停止转发给自己（新的结构下 /c/<id>/api/cancel 直接落在
        // 工作进程上，所以这一条现在真会被走到）。
        if !forwarded_here && !session.is_empty() {
            if let Some(port) = crate::forward::loopback_port(&crate::home_dir(), &session) {
                let path_with_session = format!("/api/cancel?session={session}");
                // forward 把 stream 交出去；失败时连接已经被它带走，不能再写响应。
                // 停止已经在本进程翻过了，所以"转发失败"不等于没生效。
                return match crate::forward::forward(stream, "POST", &path_with_session, &body, port, &headers) {
                    Ok(()) => Ok(()),
                    Err(error) => {
                        eprintln!("[cancel] 转发停止失败：{error}");
                        Ok(())
                    }
                };
            }
        }
        return write_response(
            stream,
            200,
            "application/json; charset=utf-8",
            b"{\"ok\":true}".to_vec(),
        );
    }

    // 壳页面：只要"有哪些对话、显示哪一个"。它不知道对话内容。
    //
    // 只有**入口**（没被钉住的那个进程）才给壳页。被钉住的进程（`--session`）
    // 走的是同一份代码，但它的 `/` 必须给对话界面 —— 否则壳里的 iframe 加载
    // `/c/<会话>/` 时又会拿回一张壳页（实测就是这样自嵌套了）。
    let pinned_self = std::env::var("NGU_PINNED").map(|v| !v.is_empty()).unwrap_or(false);
    if (path == "/" || path == "/shell") && method == "GET" && !pinned_self {
        return write_response(stream, 200, "text/html; charset=utf-8",
            include_str!("shell.html").as_bytes().to_vec());
    }

    // 新建一个对话：生成 id + 起它自己的进程，返回 id 给壳。
    // 只有入口能建对话；被钉住的进程（一个对话一份）不该再派生。
    // 只有 worker 不许建对话（它会套娃）；入口和桌面窗口都能建 ——
    // 依据是 NGU_WORKER 而不是会被继承的 NGU_PINNED。
    let shell_worker = std::env::var("NGU_WORKER").map(|v| !v.is_empty()).unwrap_or(false);
    if path.split('?').next() == Some("/api/shell/new") && method == "POST" && !shell_worker {
        let home = crate::home_dir();
        let id = new_session_id();
        let reply = match crate::worker::ensure(&home, &id) {
            Ok(port) => serde_json::json!({ "session": id, "port": port }).to_string(),
            Err(why) => serde_json::json!({ "session": id, "error": why }).to_string(),
        };
        return write_response(stream, 200, "application/json; charset=utf-8", reply.into_bytes());
    }

    // 会话分支：从某条消息处复制出一个**新的独立会话**（新 jsonl 文件；旧文件不动；
    // 不继承 sessions/<旧>/settings.json 里的 packs/设置；只复制到此条为止的消息）。
    // 与 /api/shell/new 同理，入口与工作进程都能处理（都看得见同一个 home）。
    if path.split('?').next() == Some("/api/fork") && method == "POST" {
        let text = String::from_utf8_lossy(&body).to_string();
        let parsed: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
        let session = parsed.get("session").and_then(|v| v.as_str()).unwrap_or("");
        let at = parsed.get("at").and_then(|v| v.as_str()).unwrap_or("");
        let home = crate::home_dir().to_string_lossy().to_string();
        let reply = match crate::session_fork::fork(&home, session, at) {
            Ok(forked) => {
                // 新会话文件刚落盘：让会话清单快点推出来（壳的侧栏才会出现这一条）。
                // 入口进程自己置脏位；工作进程 POST 给入口（它继承的 NGU_ENTRY_URL）。
                let worker_mode = std::env::var("NGU_WORKER").map(|v| v == "1").unwrap_or(false);
                if worker_mode {
                    if let Ok(entry) = std::env::var("NGU_ENTRY_URL") {
                        if !entry.is_empty() {
                            let _ = reqwest::blocking::Client::builder()
                                .user_agent(crate::net::user_agent())
                                .timeout(std::time::Duration::from_millis(1500))
                                .build()
                                .and_then(|client| {
                                    client
                                        .post(format!("{entry}/api/internal/changed"))
                                        .header("content-type", "application/json")
                                        .body("{}")
                                        .send()
                                });
                        }
                    }
                } else {
                    SESSIONS_DIRTY.store(true, std::sync::atomic::Ordering::Relaxed);
                }
                serde_json::json!({ "ok": true, "session": forked.id, "messages": forked.messages }).to_string()
            }
            Err(why) => serde_json::json!({ "ok": false, "error": format!("{why:#}") }).to_string(),
        };
        return write_response(stream, 200, "application/json; charset=utf-8", reply.into_bytes());
    }

    // 子代理列表（给界面左栏和 delegate_list 的同一份数据）：delegate/index.json +
    // jobs/<job>.{meta,exit,log}。旧的 /api/log 只找 delegate/ 目录，而新版 delegate 跑在
    // jobs/ 下 → 界面一直显示"（没找到这份日志）"（服务端 /api/log?name=job-240.log 实测）。
    if path.split('?').next() == Some("/api/agents") && method == "GET" {
        let session = query_value(&path, "session").unwrap_or_default();
        let home = crate::home_dir().to_string_lossy().to_string();
        let reply = match crate::agents::list(&home, &session) {
            Ok(rows) => serde_json::json!({ "ok": true, "agents": rows }).to_string(),
            Err(why) => serde_json::json!({ "ok": false, "agents": [], "error": format!("{why:#}") }).to_string(),
        };
        // 出口再套一层 `agents::redact`（`list` 里 `task` 自己已经抹过一遍，这里幂等）：
        // 一个响应里还有 `label` / `name` / `error` 这些来自盘上文件的字段，谁能保证
        // 下一版不会有人把 key 塞进其中之一？白名单式 redact 只认 `sk-`/`tvly-`/
        // `user_`/`Bearer ` 四种前缀，正常内容一字不动，套在整份响应上没有代价。
        let reply = crate::agents::redact(&reply);
        return write_response(stream, 200, "application/json; charset=utf-8", reply.into_bytes());
    }

    // 一个子代理的日志尾段（可读版：正文 + 工具 + 结束标记；只读尾 1MB，跳过 thinking）。
    if path.split('?').next() == Some("/api/agents/log") && method == "GET" {
        let id = query_value(&path, "id").unwrap_or_default();
        let chars = query_value(&path, "chars")
            .and_then(|value| value.parse::<usize>().ok())
            .unwrap_or(8000);
        let home = crate::home_dir().to_string_lossy().to_string();
        let reply = match crate::agents::transcript(&home, &id, chars) {
            Ok(value) => value.to_string(),
            Err(why) => serde_json::json!({ "ok": false, "error": format!("{why:#}") }).to_string(),
        };
        // `transcript` 的 `readable` 已经抹过（先抹再切，避免半截 key 留下来）；这里
        // 是出口的最后一道：`id` / `job` / `error` 同样是可回显的字段，整份响应再抹一次。
        let reply = crate::agents::redact(&reply);
        return write_response(stream, 200, "application/json; charset=utf-8", reply.into_bytes());
    }

    // 兼容旧入口：/api/log?name=<文件>&tail=<字节>。现在是 jobs/ 优先再 delegate/，
    // 并且只读尾部（以前整份 read_to_string：60MB 日志会把浏览器/服务器拖死）。
    if path.split('?').next() == Some("/api/log") {
        let name = query_value(&path, "name").unwrap_or_default();
        let safe = !name.is_empty()
            && name.len() < 128
            && !name.contains('/')
            && !name.contains('\\')
            && !name.contains("..");
        if !safe {
            return write_response(stream, 400, "text/plain; charset=utf-8",
                b"bad name".to_vec());
        }
        let home = crate::home_dir();
        let jobs_file = home.join("jobs").join(&name);
        let delegate_file = home.join("delegate").join(&name);
        let file = if jobs_file.is_file() {
            jobs_file
        } else if delegate_file.is_file() {
            delegate_file
        } else {
            return write_response(stream, 200, "text/plain; charset=utf-8",
                "（没找到这份日志）".as_bytes().to_vec());
        };
        let tail = query_value(&path, "tail")
            .and_then(|value| value.parse::<usize>().ok())
            .unwrap_or(512 * 1024);
        let text = match crate::fs::read_tail(&file.to_string_lossy(), tail) {
            Ok(text) => text,
            Err(error) => format!("（读不了这份日志：{error:#}）"),
        };
        // 日志是子代理命令行/输出原样落的盘 —— 里面本来就有 `API_KEY=sk-…`、
        // `Authorization: Bearer …`（审计实测 4 次命中）。这条读口是真值进浏览器的
        // 最后一站，所以出站前统一抹掉（和 `/api/agents*` 同一个 `agents::redact`：
        // 只认四种凭据前缀，base64 / hash / 普通长词一字不动）。
        let text = crate::agents::redact(&text);
        return write_response(stream, 200, "text/plain; charset=utf-8", text.into_bytes());
    }

    if path.starts_with("/api/") {
        return write_response(
            stream,
            404,
            "application/json; charset=utf-8",
            format!(r#"{{"error":"没有这个路由：{path}"}}"#).into_bytes(),
        );
    }

    // Static files, last: a browser asking for the app should cost one read.
    // 未知的非 /api/ 路径给 404 时仍回 `text/plain` 的 `not found` —— 这是既有形状。
    match dist.and_then(|root| read_static(root, &path)) {
        Some(bytes) => {
            // HEAD：只要头。浏览器/探针用它确认资源在不在，回 body 是白花几百 KB 带宽。
            if method == "HEAD" {
                let head = format!(
                    "HTTP/1.1 200 OK
Content-Type: {kind}
Content-Length: {len}
Cache-Control: no-store
Connection: close

",
                    kind = content_type(&path),
                    len = bytes.len()
                );
                return write_raw(stream, head);
            }
            write_response(stream, 200, content_type(&path), bytes.as_slice())
        }
        None => write_response(
            stream,
            404,
            "text/plain; charset=utf-8",
            b"not found".to_vec(),
        ),
    }
}

/// 包 id：只允许字母数字下划线短横线点。它是路径的一段，所以不许有分隔符。
pub fn safe_segment(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
        && value != "."
        && value != ".."
}

/// 包里的文件路径：可以有子目录，但每一段都必须过 `safe_segment`。
pub fn safe_segment_path(value: &str) -> bool {
    value.split('/').all(safe_segment)
}

/// 把 URL 里的一段解成明文。会话 id 只含字母数字和短横线，但调用方可能把
/// `%2e%2e` 编码进来 —— 解码是在校验之前，所以解出来的东西还要被 id 规则挡一次。
fn decode_path_segment(raw: &str) -> String {
    let mut out = Vec::with_capacity(raw.len());
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("");
            if let Ok(byte) = u8::from_str_radix(hex, 16) {
                out.push(byte);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

fn query_of(path: &str, key: &str) -> Option<String> {
    let query = path.split_once('?')?.1;
    for pair in query.split('&') {
        let (name, value) = pair.split_once('=')?;
        if name == key {
            return Some(value.to_string());
        }
    }
    None
}

/// 这个请求属于哪个会话。不属于任何会话就返回 None（那些是全局请求）。
///
/// 归口的三类：
///   * `POST /api/prompt` —— 请求体里的 `session`
///   * `GET /api/sessions/<id>` —— 路径里的 id
///   * `GET /api/poll` —— 查询串里的 `session`（界面轮询时带上，前端仍然不知道端口）
// 新对话的 id：唯一、能放进路径、按时间能排序。
//
// 入口要抢先给 id：一条对话一个进程之后，"这一轮属于哪个对话"决定它去哪份进程里跑。
// 新对话还没有 id —— 不给的话它只能留在入口进程里，而入口一次只跑一个回合，
// 两个新对话就变成排队（用户报的正是这个）。
fn new_session_id() -> String {
    use std::time::{SystemTime, UNIX_EPOCH};
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = now.as_secs();
    let rnd = (now.subsec_nanos() as u64) ^ ((std::process::id() as u64) << 17);
    format!("s{secs}-{:06x}", rnd & 0xf_ffff)
}

/// 属于某个对话的请求 → 那个对话的 id。新对话的 id 会补进请求体一并返回。
/// 从 `?a=1&b=2` 里取一个值。
fn query_value(path: &str, key: &str) -> Option<String> {
    let (_, query) = path.split_once('?')?;
    query.split('&').find_map(|pair| {
        let (name, value) = pair.split_once('=')?;
        if name == key {
            Some(value.to_string())
        } else {
            None
        }
    })
}
fn session_of_request(
    method: &str,
    path: &str,
    body: &[u8],
) -> Option<(String, Option<Vec<u8>>)> {
    let (route, query) = match path.split_once('?') {
        Some((head, rest)) => (head, rest),
        None => (path, ""),
    };

    if route == "/api/prompt" && method == "POST" {
        let Ok(mut value) = serde_json::from_slice::<serde_json::Value>(body) else {
            return None;
        };
        if let Some(id) = value.get("session").and_then(|v| v.as_str()) {
            return Some((id.to_string(), None));
        }
        let id = new_session_id();
        let object = value.as_object_mut()?;
        object.insert("session".to_string(), serde_json::Value::String(id.clone()));
        let rewritten = serde_json::to_vec(&value).ok();
        return Some((id, rewritten));
    }

    if let Some(id) = route.strip_prefix("/api/sessions/") {
        if !id.is_empty() && !id.contains('/') {
            return Some((id.to_string(), None));
        }
    }

    if route == "/api/poll" {
        return query
            .split('&')
            .find_map(|pair| pair.strip_prefix("session="))
            .map(|value| (value.to_string(), None));
    }

    None
}

/// 写一份响应。
///
/// `bytes` 收 `impl AsRef<[u8]>` 而不是 `Vec<u8>`：静态文件走缓存时手里是
/// `Arc<Vec<u8>>`，按值收就等于每请求把 506 KB 的 js 再拷一遍 —— 缓存省下的那点
/// 磁盘时间又原样花回内存拷贝上，还多一份临时峰值。
fn write_response(
    mut stream: TcpStream,
    status: u16,
    kind: &'static str,
    bytes: impl AsRef<[u8]>,
) -> Result<()> {
    let bytes = bytes.as_ref();
    let head = format!(
        "HTTP/1.1 {status} {reason}
Content-Type: {kind}
Content-Length: {len}
Cache-Control: no-store
Connection: close

",
        reason = reason(status),
        len = bytes.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(bytes)?;
    stream.flush()?;
    Ok(())
}

/// 只写头（HEAD）：body 长度照报，字节不写。
fn write_raw(mut stream: TcpStream, head: String) -> Result<()> {
    stream.write_all(head.as_bytes())?;
    stream.flush()?;
    Ok(())
}

/// 同时挂着的长连接上限。
///
/// 每条 `/events` 占一个线程并且一直不结束，而这里没有 tokio 那样的任务调度器
/// 兜底。旧内核给的是 16（`serve.rs:58` 的 `MAX_SSE_SUBSCRIBERS`），同一台机器
/// 上一个浏览器标签页算一条，够用；不设上限时"开一百个标签页"就是一百个常驻线程。
const MAX_SUBSCRIBERS: usize = 16;

static SUBSCRIBERS: AtomicUsize = AtomicUsize::new(0);

/// 同时挂着的普通连接上限（**不含** `/events`，那个由 `MAX_SUBSCRIBERS` 单独限）。
///
/// 128 的依据：一个实例正常同时挂着的连接是"几个会话页 × (轮询 + 静态文件并发)"
/// 这个量级，十几条；给 128 是留足余量。为什么要设：每条连接一个线程，而线程栈
/// 上限 8 MB、线程数也有系统上限 —— 没有上限时"开 300 条只发了半个头的连接"
/// 就让线程数打到 320（实测），等于一个本机进程就能把服务挤死。
const MAX_CONNECTIONS: usize = 128;

static CONNECTIONS: AtomicUsize = AtomicUsize::new(0);

/// 一张限额的席位（连接数 / SSE 订阅数共用），Drop 时归还给**自己那张**计数器。
///
/// 把计数器和席位绑在同一个值里，是为了让"减"这件事不可能写错对象 —— 以前
/// 只有一张表（`SUBSCRIBERS`）时，`Drop` 里写常量名还行；再上线第二张表，两处
/// 复制粘贴就有把 A 的席位还给 B 的风险，那会让限额永久泄漏、直到重启。
struct Slot(&'static AtomicUsize);

impl Slot {
    /// 占一个席位，占不到就是 `None`。
    ///
    /// 以前是 `fetch_add(1) >= MAX` 再看要不要 `fetch_sub` 退回去 —— 那是先占后查：
    /// 两个线程同时进来各自读到 15 就会双双拿到"第 16 席"，上限被越过 N 个线程那么多
    /// （实测：一次打 17 条 `/events` 全部 200，一条都没被 503 挡下来）。
    /// 改 `compare_exchange`：只有在 `cur < MAX` 时把 15→16，否则原样退出，谁也插不进去。
    fn acquire(counter: &'static AtomicUsize, max: usize) -> Option<Slot> {
        let mut current = counter.load(Ordering::Relaxed);
        loop {
            if current >= max {
                return None;
            }
            match counter.compare_exchange_weak(
                current,
                current + 1,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => return Some(Slot(counter)),
                // 有别的线程抢先改了数：`Err` 里带回来的是它改成的新值，重试即是。
                Err(now) => current = now,
            }
        }
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

/// `/events`：页面的长连接事件流。
///
/// # 形状
///
/// 一次头，然后一条一条写；空闲时每 15 秒一个注释帧（`: ping`），让中间的空闲
/// 代理不会判定连接已死。写失败就是对面走了，直接退出。
///
/// # 为什么落后了要说出来
///
/// 缓冲区只有 [`CAP`] 条。落后太多时**修不了**，只能告诉页面"你漏了，去重拉"：
/// 静默跳过会让页面把几小时前的历史当成现在。旧内核的 `event: resync` 就是这个
/// 意思，这里的语义一致。
fn sse(mut stream: TcpStream, bus: &Bus) -> Result<()> {
    // N6-D：席位（`Slot`）什么时候归还 = 这个函数什么时候返回，所以"能多快发现
    // 对面走了"直接决定"关掉一个标签页之后，多久新标签页又能拿到席位"。以前是：
    // 只在**写**的时候才发现（每 15 秒一次 ping），而客户端正常关标签页发的是 FIN，
    // 发送方第一次写还可能被接受成功（对端已 FIN、还没回 RST），于是最坏要等两个
    // ping 周期 —— 实测 35 秒才回落。这里两处一起改：ping 周期不动（代理靠它判活），
    // 但循环改成 1 秒一片，每片用非阻塞 peek 看一眼对面还在不在（见 `peer_gone`）。
    const PING_EVERY: Duration = Duration::from_secs(15);
    const SLICE: Duration = Duration::from_secs(1);

    let Some(_slot) = Slot::acquire(&SUBSCRIBERS, MAX_SUBSCRIBERS) else {
        return write_response(
            stream,
            503,
            "text/plain; charset=utf-8",
            format!("已经有 {MAX_SUBSCRIBERS} 条事件流挂着，先关掉别的标签页\n").into_bytes(),
        );
    };

    // 写方向也要一个上限：对端不再读（挂了但还没被探到、或中间层把握手挂住）时，
    // 这条线程会卡在 `write_all` 上永不返回，席位就一直不还 —— 和 N6-D 是同一个
    // 病根的另一种形态。30 秒远大于"本地回环发一条几百字节的帧"，不会误杀。
    stream.set_write_timeout(Some(Duration::from_secs(30)))?;

    // `X-Accel-Buffering: no`：前面挂着 nginx（部署脚本里就有）时默认会开响应缓冲，
    // 一缓冲就把"边收边写"的 SSE 攒成整包 —— 流式变成"等这一轮跑完才出来"，
    // 而服务端这边看起来一切正常。nginx/Varnish 认这个头；不认它的中间层无害。
    // `Cache-Control: no-store` 而不是 `no-cache`：`no-cache` 仍允许存副本，事件流
    // 被存下来本身就是脏的（下一条连接会看到上一段的旧帧）。
    let head = "HTTP/1.1 200 OK\r\n\
                Content-Type: text/event-stream\r\n\
                Cache-Control: no-store\r\n\
                X-Accel-Buffering: no\r\n\
                Connection: keep-alive\r\n\r\n";
    stream.write_all(head.as_bytes())?;
    stream.flush()?;

    // 起点是"现在"：连上的页面自己会拉一次会话，不该被灌一缓冲区旧事件。
    let mut last = bus.head();
    let mut last_ping = Instant::now();
    loop {
        let (lines, head, gap) = bus.wait_since(last, SLICE);
        // 先看对面还在不在，再决定要不要写 —— 这样"客户端已关"能在 1 秒内被发现，
        // 而不用等下一次 ping（原来最坏要两个 15 秒周期）。
        if peer_gone(&mut stream) {
            break;
        }
        if gap {
            let frame = format!("event: resync\ndata: {{\"version\":{head}}}\n\n");
            if stream.write_all(frame.as_bytes()).is_err() {
                break;
            }
            last = head;
        } else if lines.is_empty() {
            // 心跳不跟着 SLICE 走：代理判活的节奏还是 15 秒一次，只是"发现对面走了"
            // 变成了每秒看一眼。
            if last_ping.elapsed() >= PING_EVERY {
                if stream.write_all(b": ping\n\n").is_err() {
                    break;
                }
                last_ping = Instant::now();
            }
        } else {
            for line in lines {
                last += 1;
                let frame = format!("id: {last}\ndata: {line}\n\n");
                if stream.write_all(frame.as_bytes()).is_err() {
                    return Ok(());
                }
            }
        }
        if stream.flush().is_err() {
            break;
        }
    }
    Ok(())
}

/// 对面是不是已经走了（FIN / RST）。
///
/// 为什么用非阻塞 `peek` 而不是"再写点什么看看"：客户端关闭标签页发的是一条 FIN，
/// 那之后**第一次写仍然可能成功**（数据进了对端的接收队列，对端内核才回 RST），
/// 所以靠写来判活最坏要等两个心跳周期。`peek`（`MSG_PEEK`）不消耗字节：连接还在
/// 但没数据 → `WouldBlock`；收到 FIN → `Ok(0)`；被 RST → 连接类错误。
///
/// 为什么要临时切非阻塞再切回来：`set_nonblocking` 是**整个 socket** 的属性，
/// 而这条 socket 同时被用来写帧（写方向要求阻塞语义，否则发送缓冲满时
/// `write_all` 会拿到 `WouldBlock` 而把连接当成断了）。查询只在这一瞬，中间没有
/// 别的使用者。
fn peer_gone(stream: &mut TcpStream) -> bool {
    if stream.set_nonblocking(true).is_err() {
        return false;
    }
    let mut byte = [0u8; 1];
    let gone = match stream.peek(&mut byte) {
        // 0 字节 = 对端发了 FIN 且接收队列已空（对端还活着但没数据是 WouldBlock）。
        Ok(0) => true,
        Ok(_) => false,
        Err(error) => matches!(
            error.kind(),
            std::io::ErrorKind::ConnectionReset
                | std::io::ErrorKind::ConnectionAborted
                | std::io::ErrorKind::BrokenPipe
                | std::io::ErrorKind::NotConnected
                | std::io::ErrorKind::UnexpectedEof
        ),
    };
    let _ = stream.set_nonblocking(false);
    gone
}

/// 每条固定路由允许的 method。
///
/// # 为什么是手写表而不是让每个分支自己判
///
/// 30 多个分支各自 `&& method == "..."` 的结果实测是：有的判了、有的没判，于是
/// `DELETE /api/sessions` 回 200、`PUT /api/prompt` 回 404（"没有这个路由"，而路由
/// 明明在）。一张表放在路由入口，一眼能看全，缺了哪条立刻就暴露。
fn allowed_methods(path: &str) -> Option<&'static [&'static str]> {
    const GET: &[&'static str] = &["GET"];
    const POST: &[&'static str] = &["POST"];
    const GET_POST: &[&'static str] = &["GET", "POST"];
    let route = path.split('?').next().unwrap_or(path);
    Some(match route {
        "/events" | "/api/poll" | "/api/status" | "/api/version" | "/api/installed"
        | "/api/packs" | "/console" | "/console/" | "/api/procs" | "/api/sessions"
        | "/" | "/shell" | "/api/agents" | "/api/agents/log" | "/api/log" => GET,
        "/api/prompt" | "/api/internal/changed" | "/api/packs/toggle" | "/api/procs/start"
        | "/api/procs/stop" | "/api/procs/prune" | "/api/shell/new" | "/api/fork" => POST,
        // `/api/cancel` 故意不看 method：标识是进程级的一块内存，前端发的是 POST 带
        // `{session}`，但一条命令行 GET 也一样能用（原注释如此，别收紧）。
        "/api/settings" | "/api/cancel" => GET_POST,
        other if other.starts_with("/api/sessions/") => GET,
        other if other.starts_with("/packs/") => GET,
        _ => return None,
    })
}

/// 带 `Allow` 的响应（405 必须带，见上面那张表）。
fn write_response_allow(
    mut stream: TcpStream,
    status: u16,
    kind: &'static str,
    bytes: Vec<u8>,
    allow: &str,
) -> Result<()> {
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {kind}\r\nContent-Length: {len}\r\nAllow: {allow}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        reason = reason(status),
        len = bytes.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(&bytes)?;
    stream.flush()?;
    Ok(())
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "OK",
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
    } else if path.ends_with(".woff2") {
        // 字体：`ui/dist/assets` 里有 59 个（KaTeX 的 woff/woff2/ttf）。以前全落到
        // `application/octet-stream`，浏览器只好靠嗅探去猜 —— 猜错就是不显示公式。
        // 这三个 MIME 是 RFC 8081 之后的标准写法。
        "font/woff2"
    } else if path.ends_with(".woff") {
        "font/woff"
    } else if path.ends_with(".ttf") {
        "font/ttf"
    } else if path.ends_with(".png") {
        "image/png"
    } else if path.ends_with(".ico") {
        "image/x-icon"
    } else {
        "application/octet-stream"
    }
}

/// 静态文件的字节。
///
/// # 为什么带缓存
///
/// `index.html` 每次请求都去 `fs::read` 一遍；前端包是 506 KB 的 js + 29 KB 的 css +
/// 59 个字体，每刷新一次页面就是十几次全量读盘（在 HDD 上这就是可感的等待）。
/// 缓存按 (mtime, len) 校验：重建过前端就换了一份，键对不上自然重读，不需要谁去清缓存。
/// 只缓存 4 MB 以下的文件：真放一个巨大的东西进去，一份就要常驻几十 MB。
fn read_static(root: &str, path: &str) -> Option<std::sync::Arc<Vec<u8>>> {
    let relative = path.split('?').next()?.trim_start_matches('/');
    let relative = if relative.is_empty() { "index.html" } else { relative };
    // No `..`: a request is not allowed to name a file outside the build.
    if relative.contains("..") {
        return None;
    }
    let full = std::path::Path::new(root).join(relative);
    read_cached(&full.to_string_lossy(), &full)
}

/// 读一个"不常变"的文件，按 (长度, mtime 秒) 校验的进程内缓存。
///
/// # 为什么带缓存
///
/// `index.html` 每次请求都去 `fs::read` 一遍；前端包是 506 KB 的 js + 29 KB 的 css +
/// 59 个字体，每刷新一次页面就是十几次全量读盘（在 HDD 上这就是可感的等待）。
/// 包的界面（`/packs/<id>/ui/…`）走同一个函数 —— 那里以前是裸 `fs::read`，
/// 就是"每次全量读"没被缓存覆盖到的最后一点。
///
/// 缓存按 (mtime, len) 校验：重建过前端 / 换过包就换了一份，键对不上自然重读，
/// 不需要谁去清缓存。只缓存 4 MB 以下的文件：一份巨大的东西进去就要常驻几十 MB。
fn read_cached(key_ref: &str, full: &std::path::Path) -> Option<std::sync::Arc<Vec<u8>>> {
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex, OnceLock};

    const MAX_CACHED: usize = 4 * 1024 * 1024;
    const MAX_ENTRIES: usize = 256;

    static CACHE: OnceLock<Mutex<HashMap<String, (u64, u64, Arc<Vec<u8>>)>>> = OnceLock::new();

    let stamp = std::fs::metadata(full)
        .ok()
        .and_then(|meta| meta.modified().ok().map(|time| (meta.len(), time)))
        .map(|(len, time)| {
            // mtime 换成 Unix 秒就够分辨"重建过没有"；纳秒在缓存里只会让命中率变差。
            let secs = time
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0);
            (len, secs)
        })?;
    let key = key_ref.to_string();
    let cell = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some((len, secs, bytes)) = cell.lock().unwrap_or_else(|p| p.into_inner()).get(&key).cloned()
    {
        if (len, secs) == stamp {
            return Some(bytes);
        }
    }
    let bytes = std::fs::read(full).ok()?;
    let bytes = Arc::new(bytes);
    if bytes.len() <= MAX_CACHED {
        let mut map = cell.lock().unwrap_or_else(|p| p.into_inner());
        if map.len() >= MAX_ENTRIES {
            map.clear();
        }
        map.insert(key, (stamp.0, stamp.1, Arc::clone(&bytes)));
    }
    Some(bytes)
}