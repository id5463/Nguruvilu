//! `host.net.request` — one request in, one response out, no streaming.

use std::sync::OnceLock;
use std::time::Duration;

use anyhow::{Context, Result};
use tokio::runtime::Runtime;

const ATTEMPTS: u32 = 3;

pub struct Request {
    pub url: String,
    pub method: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<String>,
    pub timeout: Option<u64>,
    /// How long a silent stream may stay silent, in seconds.
    ///
    /// Carried on the request rather than read from a constant because it is a
    /// setting: a user who wants a different bound must not have to rebuild the
    /// kernel for it. `None` means "use the built-in default".
    pub idle_timeout: Option<u64>,
    /// 调用方说过"停"之后，还愿意把**已经在路上**的帧读完多少秒（`host.net.stream`）。
    ///
    /// 为什么要有它：`run()` 收到 `on_event` 的 `false` 就 `return Ok(status)`——
    /// 那会丢掉 `response`，也就是**当场关 socket**，于是同一块 `chunk()` 里还没
    /// 派发出去的帧（以及紧跟着到的那一帧）都没机会被读出来。OpenAI 系网关的
    /// usage 帧恰好排在 `finish_reason` 之后（见 `lua/llm/api/openai-completions.lua`
    /// 的 DRAIN_SECS），`false` 一到就关 socket 等于把成本永久丢成 0。
    ///
    /// 0 表示"停了就关"（旧行为，默认值），因为大多数流不需要排空，
    /// 而"按下停止之后还要等两秒"是实打实的延迟。
    pub drain_after_stop_secs: Option<u64>,
    /// Proxy URL for this request, e.g. `http://127.0.0.1:7897`.
    ///
    /// Empty means direct. Carried per-request rather than read from the
    /// environment because the setting is the user's answer to "how does this
    /// machine reach the network", and the old kernel had exactly this field —
    /// dropping it is what made every request here try to go direct.
    pub proxy: Option<String>,
}

pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: String,
}

pub fn request(req: Request) -> Result<Response> {
    // 当前线程已经在驱动一个运行时（窗口模式就是这样：tao/tokio 跑在主线程上），
    // `block_on` 会直接 panic —— "Cannot start a runtime from within a runtime"。
    //
    // 实测：只有窗口模式会崩，`--serve` 不会。`net/stream.rs` 早就这样处理了，这里漏了。
    if tokio::runtime::Handle::try_current().is_ok() {
        return match std::thread::spawn(move || request(req)).join() {
            Ok(result) => result,
            Err(_) => anyhow::bail!("the request thread panicked"),
        };
    }
    let runtime = runtime()?;
    let client = client(&req)?;
    let mut attempt = 0;
    loop {
        let error = match runtime.block_on(send(&client, &req)) {
            Ok(response) => return Ok(response),
            Err(error) => error,
        };
        // A 404 is an answer, so only a transport failure gets repeated — and
        // only up to the limit, because a dead proxy stays dead.
        if attempt + 1 >= ATTEMPTS || !is_connect(&error) {
            return Err(error);
        }
        std::thread::sleep(Duration::from_millis(200 << attempt));
        attempt += 1;
    }
}

/// Building a runtime per call would cost a thread pool per request, and there
/// are many requests per turn.
fn runtime() -> Result<&'static Runtime> {
    static RUNTIME: OnceLock<std::io::Result<Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(Runtime::new)
        .as_ref()
        .context("building the Tokio runtime for host.net")
}

fn client(req: &Request) -> Result<reqwest::Client> {
    // 代理选择归 `super::proxy` 一处管：先探活再决定，否则设置里那个已经关掉的
    // 代理客户端会让每一条一次性请求都撞空。这里以前只认环境变量、完全不看
    // 设置里的 `proxy`，和 `net::stream` 是两套行为 —— 一致的那个才是对的。
    let mut builder = reqwest::Client::builder().no_proxy().user_agent(super::user_agent());
    if let Some(proxy) = super::proxy::pick(req.proxy.as_deref(), &req.url) {
        builder = builder.proxy(proxy);
    }
    if let Some(secs) = req.timeout {
        builder = builder.timeout(Duration::from_secs(secs));
    }
    builder.build().context("building the HTTP client")
}

async fn send(client: &reqwest::Client, req: &Request) -> Result<Response> {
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

    let response = builder.send().await?;
    let status = response.status().as_u16();
    let headers = response
        .headers()
        .iter()
        .map(|(name, value)| {
            let value = String::from_utf8_lossy(value.as_bytes()).into_owned();
            (name.to_string(), value)
        })
        .collect();
    let body = response.text().await?;
    Ok(Response { status, headers, body })
}

/// `is_connect` is the only variant that means nothing reached the server, so
/// the work is guaranteed to be safe to repeat.
fn is_connect(error: &anyhow::Error) -> bool {
    error
        .chain()
        .filter_map(|cause| cause.downcast_ref::<reqwest::Error>())
        .any(reqwest::Error::is_connect)
}
