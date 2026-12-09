//! `host.net.stream` — one SSE request, events handed out as they arrive.

use std::sync::OnceLock;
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
    block(run(req, idle, on_event))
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
        match sent.await {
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
    loop {
        let chunk = match tokio::time::timeout(limit(deadline, idle), response.chunk()).await {
            Ok(Ok(Some(chunk))) => chunk,
            Ok(Ok(None)) => break,
            Ok(Err(error)) => return Err(anyhow::Error::from(error)).context("reading the stream body"),
            Err(_) if spent(deadline) => bail!("the stream used up its total time budget"),
            Err(_) => bail!("stream stalled: no data for {idle_secs}s"),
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
