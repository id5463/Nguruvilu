//! `host.net.stream` — one SSE request, events handed out as they arrive.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use tokio::runtime::Runtime;
use tokio::time::Instant;

use super::sse::{self, Event};
use super::Request;

/// Measured against a slow gateway: shorter treats a normal thinking pause as a
/// dropped line, and this is the boundary those runs settled on.
/// How long a silent stream may stay silent before it counts as dropped.
///
/// This was 45 s, chosen so a slow gateway's thinking pause would not be read as
/// a broken line. The cost was hidden in the wrong place: any stream that ended
/// without the caller noticing sat here for the whole 45 s, so a two-second
/// answer took forty-seven.
///
/// Three was too tight: under three concurrent turns the model's first thinking
/// pause crossed it and a working turn died as `stream stalled`. Eight is still
/// an order of magnitude below the old value — a stream that ended without the
/// caller noticing now costs eight seconds, not forty-five — while leaving room
/// for a gateway that is merely busy.
const IDLE_SECS: u64 = 8;
const ATTEMPTS: u32 = 3;

/// Events go straight to `on_event` instead of being collected, because a turn
/// can run for minutes and the caller has to be able to stop it mid-sentence.
pub fn stream(
    req: Request,
    idle_timeout: Option<u64>,
    on_event: Box<dyn Fn(Event) -> bool + Send + Sync>,
) -> Result<u16> {
    // The argument wins over the request's own field, but both are honoured:
    // callers that build the request themselves set it there, and the ones that
    // pass it separately keep working.
    let idle = idle_timeout.or(req.idle_timeout).unwrap_or(IDLE_SECS);

    // 事件**不在 HTTP 线程上调回调**，而是先入队、由调用方（Lua 线程）自己取。
    //
    // 为什么必须这样：回调要进 Lua，而 Lua 锁正被"正在等这条流"的调用线程握着。
    // 窗口模式下多一个 WebView2 线程参与调度，谁先抢到锁就变成随机的 —— 一旦
    // 回调线程先到，它就永久阻塞在 on_event 里，读循环停住，连空闲超时都不可能
    // 触发（实测：窗口模式两次一次卡死在 thinking×9，什么错都不报）。
    //
    // 现在：tokio 线程只管收字节、把事件塞进队列；本线程取出来再调回调 ——
    // 回调永远在 Lua 线程上，锁竞争消失，空闲超时也照常生效。
    let shared = Arc::new(Slot::default());
    let worker = std::thread::Builder::new()
        .name("ngu-stream".to_string())
        .spawn({
            let shared = Arc::clone(&shared);
            move || {
                let push = {
                    let shared = Arc::clone(&shared);
                    move |event: Event| -> bool {
                        let mut state = shared.lock();
                        if state.stopped {
                            return false;
                        }
                        state.queue.push_back(event);
                        true
                    }
                };
                // 这条线程是新的，没有"当前运行时"，可以安全地 block_on。
                let result = match runtime() {
                    Ok(rt) => rt.block_on(run(req, idle, Box::new(push))),
                    Err(error) => Err(error),
                };
                let mut state = shared.lock();
                state.result = Some(result);
                state.done = true;
            }
        })
        .context("spawning the stream thread")?;

    // 取事件、在**本线程**上回调。
    loop {
        let batch: Vec<Event> = {
            let mut state = shared.lock();
            let batch: Vec<Event> = state.queue.drain(..).collect();
            batch
        };
        let mut stop = false;
        for event in batch {
            if !on_event(event) {
                stop = true;
                break;
            }
        }
        if stop {
            shared.lock().stopped = true;
            break;
        }
        // 结束条件有两个：流线程正常收尾（done），或者它自己没了（panic）。
        //
        // 只看 done 会死循环：线程 panic 时没人置这个标志，调用线程就永远空转 ——
        // 那正是"卡在 thinking×9、什么错都不报"的第二种形态（实测 4 次里 1 次）。
        let finished = {
            let state = shared.lock();
            (state.done || worker.is_finished()) && state.queue.is_empty()
        };
        if finished {
            break;
        }
        std::thread::sleep(Duration::from_millis(4));
    }

    // 流线程结束（或我们叫它停）之后再取结果：停的时候它会因为 push 返回 false 收尾。
    if worker.join().is_err() {
        bail!("the stream thread panicked");
    }
    let mut state = shared.lock();
    match state.result.take() {
        Some(result) => result,
        None => bail!("the stream thread ended without a result"),
    }
}

#[derive(Default)]
struct SlotInner {
    queue: VecDeque<Event>,
    done: bool,
    stopped: bool,
    result: Option<Result<u16>>,
}

#[derive(Default)]
struct Slot {
    inner: Mutex<SlotInner>,
}

impl Slot {
    fn lock(&self) -> std::sync::MutexGuard<'_, SlotInner> {
        self.inner.lock().unwrap_or_else(|poison| poison.into_inner())
    }
}

fn block<T: Send + 'static>(
    future: impl std::future::Future<Output = Result<T>> + Send + 'static,
) -> Result<T> {
    // `block_on` panics on a thread that already drives a runtime, and the Lua
    // side calls this synchronously, so that case hands the work to a thread
    // which owns nothing.
    if tokio::runtime::Handle::try_current().is_ok() {
        return match std::thread::spawn(move || runtime()?.block_on(future)).join() {
            Ok(result) => result,
            Err(_) => bail!("the streaming thread panicked"),
        };
    }
    runtime()?.block_on(future)
}

fn runtime() -> Result<&'static Runtime> {
    static RUNTIME: OnceLock<std::io::Result<Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(Runtime::new)
        .as_ref()
        .context("starting the Tokio runtime for host.net.stream")
}

async fn run(req: Request, idle_secs: u64, on_event: Box<dyn Fn(Event) -> bool + Send + Sync>) -> Result<u16> {
    let idle = Duration::from_secs(idle_secs);
    let deadline = req.timeout.map(|secs| Instant::now() + Duration::from_secs(secs));
    let client = client(&req)?;

    // Retrying after the first byte would say the model's words twice, so the
    // retry budget is spent here and nowhere else.
    let mut attempt = 0;
    let mut response = loop {
        let sent = tokio::time::timeout(limit(deadline, idle), connect(&client, &req));
        // 等首字节时同样要能停：模型可能想很久，而"停止"不该等到它开口。
        let sent = tokio::select! {
            result = sent => result,
            _ = cancelled() => return Ok(0),
        };
        match sent {
            Ok(Ok(response)) => break response,
            Ok(Err(error)) if attempt + 1 < ATTEMPTS && is_connect(&error) => {
                tokio::time::sleep(Duration::from_millis(200u64 << attempt)).await;
                attempt += 1;
            }
            Ok(Err(error)) => return Err(error),
            Err(_) if spent(deadline) => bail!("the request used up its total time budget"),
            Err(_) => bail!("no response within {idle_secs}s"),
        }
    };

    let status = response.status().as_u16();
    if !(200..300).contains(&status) {
        // An error body is a short JSON document, not a stream: reading it is
        // what lets the caller report *why* the gateway refused.
        let text = response.text().await.unwrap_or_default();
        let text: String = text.trim().chars().take(600).collect();
        bail!("HTTP {status}: {text}");
    }

    let mut buffer = String::new();
    let mut pending: Vec<u8> = Vec::new();
    // 停止要"立刻"生效，而流可能正安静地在思考。
    //
    // 上一版只在**收到数据**时才问一次取消，于是按了停止之后还得等模型吐下一个
    // 字 —— 实测从按下到收尾 9.9 秒，那期间界面看起来像卡住了。
    //
    // 这里用 `select!` 而不是把等待切成小片：切片会在每次超时时丢掉没读完的
    // `chunk()`，那等于随机丢流里的字节。`select!` 让「读一块」和「被取消」
    // 同时被 poll，取消时丢掉读取正是我们要的效果。
    loop {
        let chunk = tokio::select! {
            result = tokio::time::timeout(limit(deadline, idle), response.chunk()) => match result {
                Ok(Ok(Some(chunk))) => chunk,
                Ok(Ok(None)) => break,
                Ok(Err(error)) => {
                    return Err(anyhow::Error::from(error)).context("reading the stream body")
                }
                Err(_) if spent(deadline) => bail!("the stream used up its total time budget"),
                Err(_) => bail!("stream stalled: no data for {idle_secs}s"),
            },
            // 丢掉 response 就等于关 socket，这正是"停止"该做的事。
            _ = cancelled() => return Ok(status),
        };
        for event in sse::push(&mut buffer, &decode(&mut pending, &chunk)) {
            // Dropping the response closes the socket now, which is the whole
            // point of "the user pressed stop".
            if !on_event(event) {
                return Ok(status);
            }
        }
    }

    // A well-behaved server ends with a blank line; one that just closes leaves
    // the last frame unterminated, and dropping it would lose the final answer.
    for event in sse::push(&mut buffer, "\n\n") {
        if !on_event(event) {
            break;
        }
    }
    Ok(status)
}

/// 每 100 毫秒问一次"用户按了停止吗"。
///
/// 用它和真正的等待放进 `tokio::select!`：等待本身是一个 future，反复用
/// `timeout` 切片会把没读完的 `chunk()` 丢掉（那会丢数据）；`select!` 则是
/// 两个 future 同时被 poll，谁先完成谁赢，取消时把另一个丢掉正是我们要的。
async fn cancelled() {
    loop {
        if crate::cancel::shared().cancelled() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn limit(deadline: Option<Instant>, idle: Duration) -> Duration {
    deadline.map_or(idle, |end| end.saturating_duration_since(Instant::now()).min(idle))
}

fn spent(deadline: Option<Instant>) -> bool {
    deadline.is_some_and(|end| Instant::now() >= end)
}

/// A chunk can end in the middle of a UTF-8 character, so the incomplete tail
/// waits in `pending` rather than being replaced with a box character.
fn decode(pending: &mut Vec<u8>, chunk: &[u8]) -> String {
    pending.extend_from_slice(chunk);
    let valid = match std::str::from_utf8(pending) {
        Ok(text) => text.len(),
        Err(error) => error.valid_up_to(),
    };
    let text = String::from_utf8_lossy(&pending[..valid]).into_owned();
    pending.drain(..valid);
    text
}

fn client(req: &Request) -> Result<reqwest::Client> {
    // 代理怎么选归 `super::proxy` 一处管，并且那里会先做一次 300ms 探活：
    // 设置里留着一个已经关掉的代理客户端时，直连才是能通的那条路。
    let mut builder = reqwest::Client::builder()
        // 连接池要长期留着：每次新建客户端就是每次新的 TLS 握手，而网关对
        // 频繁的新连接会掐断（实测 curl 复用连接稳定，reqwest 每次新建则
        // 间歇性 10054）。这里设一个足够长的空闲期，让同一进程里的请求复用。
        .pool_idle_timeout(Duration::from_secs(300))
        .tcp_nodelay(true);
    if let Some(proxy) = super::proxy::pick(req.proxy.as_deref(), &req.url) {
        builder = builder.proxy(proxy);
    }
    builder.build().context("building the HTTP client")
}

fn is_connect(error: &anyhow::Error) -> bool {
    error
        .chain()
        .filter_map(|cause| cause.downcast_ref::<reqwest::Error>())
        .any(reqwest::Error::is_connect)
}

async fn connect(client: &reqwest::Client, req: &Request) -> Result<reqwest::Response> {
    let method = reqwest::Method::from_bytes(req.method.to_ascii_uppercase().as_bytes())
        .with_context(|| format!("{:?} is not an HTTP method", req.method))?;
    let url = reqwest::Url::parse(&req.url).with_context(|| format!("parsing {}", req.url))?;

    let mut builder = client.request(method, url);
    for (name, value) in &req.headers {
        builder = builder.header(name.as_str(), value.as_str());
    }
    if let Some(body) = &req.body {
        builder = builder.body(body.clone());
    }
    builder.send().await.context("sending the stream request")
}
