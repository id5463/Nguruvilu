//! 选出这次请求要走哪个代理 —— 并且**先用 300ms 确认它有人接**。
//!
//! # 为什么必须探活
//!
//! "设置里留着一个已经关掉的代理客户端"是最常见的一种"什么都没配错、就是连不上"：
//! 客户端关了，地址还在，于是每次请求都去撞一个没人监听的口，报出来是
//! `tunnel error: ... 由于目标计算机积极拒绝`，而直连本来是通的。
//!
//! 旧内核（`I:\nguruvilu` 的 `effective_proxy`）用一次 300ms TCP 探测解决过这件事，
//! v2 重写时把它丢了 —— 于是本机 Clash 一关，整个 v2 一条消息都发不出去。
//!
//! # 为什么只有这一处
//!
//! `net::stream`（LLM）和 `net::request`（其他一次性请求）以前各自实现一遍代理
//! 选择，行为还不一样：request 只认环境变量，完全不看设置里那个 `proxy`。
//! 两个"真相"里较真那个永远是错的，所以合成一份。

use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

use anyhow::{Context, Result};
use reqwest::Proxy;

/// 一个选中的代理：谁说的、地址是什么。名字要进日志，否则"这条请求为什么走了
/// 代理"在事后完全查不出来。
pub type Chosen = (&'static str, String);

/// 探测超时。本机 loopback 的 TCP 握手远低于它；而一个真代理要跨网络，也不会
/// 因为这一次探测而多花时间 —— 探测完的连接立刻关掉，不复用。
const PROBE_MS: u64 = 300;

fn is_https(url: &str) -> bool {
    url.get(..8).is_some_and(|head| head.eq_ignore_ascii_case("https://"))
}

/// 这个 URL 指向本机吗（loopback）。
///
/// 必须单独识别：系统代理是给"出网"用的，把 `127.0.0.1:8894` 的请求交给它是
/// 双重错误 ——
///
///   1. 慢：开着 Clash（`ProxyEnable=1` / `ProxyServer=127.0.0.1:7897`）的机器上，
///      实测一次对 127.0.0.1 的 `host.net.request` 平均 9.8 秒，直连 0.9 秒
///      （同一个 URL 的 curl 是 0.2 秒）。而内核自己的回环调用 ——
///      `/api/internal/changed`、`/api/prompt` 自唤醒、转发给工作进程 ——
///      全是 loopback，全部踩中。
///   2. 错：代理客户端对 loopback 目标常常直接 403 / 超时，于是"自己调自己"
///      在装了代理客户端的机器上随机失败 —— 而那正是会话列表不刷新、
///      自动回传不唤醒时看起来像"内核坏了"的那类现象。
///
/// 所以 loopback 永远直连：不管请求自带的、环境变量的还是系统代理。
fn loopback(url: &str) -> bool {
    let Some(rest) = url.split_once("://").map(|(_, rest)| rest) else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    // 去掉可能的 `user@` 前缀。
    let host = authority.rsplit_once('@').map(|(_, host)| host).unwrap_or(authority);
    // 去掉端口：`[::1]:8080` 要先看方括号，否则按冒号切会切坏。
    let host = match host.strip_prefix('[') {
        Some(inner) => inner.split(']').next().unwrap_or(inner),
        None => host.split(':').next().unwrap_or(host),
    };
    let host = host.trim().to_ascii_lowercase();
    if host == "localhost" || host.ends_with(".localhost") || host == "::1" {
        return true;
    }
    // `::ffff:127.0.0.1` 是同一个地址的 IPv4 映射写法：浏览器/Node 在双栈 socket
    // 上会这么写 authority，reqwest 的那套代理匹配认得出它是 IP，我们按字符串比
    // 就会漏 —— 漏掉的表现正是"装代理的机器上本机调用又变慢/被 403"。
    // 交给 `Ipv6Addr` 解，再折回 IPv4 看：`to_ipv4_mapped` 正是干这个的。
    if let Ok(v6) = host.parse::<std::net::Ipv6Addr>() {
        if let Some(v4) = v6.to_ipv4_mapped() {
            return v4.is_loopback();
        }
        // 其它 IPv6 地址不是本机（`::` 是未指定地址，不是"我"）。
        return false;
    }
    // `127.` 前缀不够：`127.0.0.1.example.com` 也以它开头，那是别人家的域名。
    // 按 IPv4 的四段来认，`127.1` 这种两段写法也收（浏览器与多数解析器都当它
    // 是 127.0.0.0/8，而内核不会真的这么写）。
    let octets: Vec<&str> = host.split('.').collect();
    octets.len() >= 2
        && octets.len() <= 4
        && octets[0] == "127"
        && octets.iter().skip(1).all(|part| part.parse::<u8>().is_ok())
}

/// `host:port` 还是 `http://host:port` 都收：注册表和环境变量两种写法都有人用，
/// 而 reqwest 只认带 scheme 的那种。
fn absolute(raw: &str) -> String {
    let raw = raw.trim();
    if raw.contains("://") {
        raw.to_string()
    } else {
        format!("http://{raw}")
    }
}

fn env(names: &[&'static str]) -> Option<Chosen> {
    names.iter().find_map(|name| {
        // 空值是 shell 表达"取消"的方式，不是"代理到空地址"。
        let value = std::env::var(name).ok().filter(|value| !value.trim().is_empty())?;
        Some((*name, absolute(&value)))
    })
}

/// Windows 系统代理，读的是 Internet Settings 里的 `ProxyEnable` / `ProxyServer`。
///
/// **必须两个都读。** 上一次关掉系统代理之后，`ProxyServer` 里仍然留着那个地址；
/// 只看它就等于把"我关了代理"这句话当没听见 —— 而那句话正是用户表达"现在直连"
/// 的唯一方式。旧实现只查了 `ProxyServer`，因此在 ProxyEnable=0 的机器上依然
/// 走一个死代理。
fn system() -> Option<Chosen> {
    if !cfg!(windows) {
        return None;
    }
    // 每次 `reg query` 是一次 CreateProcess + 起一个 conhost，实测两次约 500ms
    // （装了这个 exe 的机器上"发一条消息"会撞 1~2 次非 loopback 请求）。
    // 注册表不是热数据：用户的代理开关不会在两次请求之间变，缓存 5 秒足够。
    // 走 `OnceLock<Mutex<..>>` 而不是 thread_local —— 请求跑在 tokio 的工作
    // 线程上，thread_local 会让每个线程各读一遍。
    static CACHE: std::sync::OnceLock<
        std::sync::Mutex<Option<(std::time::Instant, Option<Chosen>)>>,
    > = std::sync::OnceLock::new();
    const TTL: Duration = Duration::from_secs(5);
    if let Ok(guard) = CACHE.get_or_init(|| std::sync::Mutex::new(None)).lock() {
        if let Some((at, chosen)) = guard.as_ref() {
            if at.elapsed() < TTL {
                return chosen.clone();
            }
        }
    }
    let chosen = system_uncached();
    if let Ok(mut guard) = CACHE.get_or_init(|| std::sync::Mutex::new(None)).lock() {
        *guard = Some((std::time::Instant::now(), chosen.clone()));
    }
    chosen
}

fn system_uncached() -> Option<Chosen> {
    let query = |name: &str| -> Option<String> {
        let output = std::process::Command::new("reg")
            .args([
                "query",
                r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
                "/v",
                name,
            ])
            .output()
            .ok()?;
        let text = String::from_utf8_lossy(&output.stdout);
        let value = text
            .lines()
            .find(|line| line.contains(name))
            .and_then(|line| line.split_whitespace().last())
            .map(str::to_string)?;
        let value = value.trim().to_string();
        (!value.is_empty()).then_some(value)
    };

    // 0x0 / 0 都表示关着。缺这个值按关着处理：默认直连比默认走一个猜来的代理更安全。
    let enabled = query("ProxyEnable")?;
    let enabled = enabled.trim_start_matches("0x");
    if enabled.trim_matches('0').is_empty() {
        return None;
    }

    let server = query("ProxyServer")?;
    // 注册表里可能是 `http=host:port;https=host:port` 这种多协议写法。
    let picked = server
        .split(';')
        .find_map(|pair| pair.strip_prefix("https="))
        .or_else(|| server.split(';').find_map(|pair| pair.strip_prefix("http=")))
        .unwrap_or(server.as_str());
    Some(("system", absolute(picked)))
}

/// 这次请求该走哪个代理。`None` 表示直连。
///
/// 优先级：请求自带（内核从设置里读出来、明确传下来的）> 环境变量 > 系统代理。
pub fn resolve(request_proxy: Option<&str>, url: &str) -> Result<Option<Chosen>> {
    // loopback 直连，连"请求自带"那一层都不用问：可以是内核从设置里读出来的
    // 那个代理，但把本机地址交给代理永远是错的（见 `loopback()` 上面的注释）。
    if loopback(url) {
        return Ok(None);
    }
    if let Some(raw) = request_proxy.map(str::trim).filter(|one| !one.is_empty()) {
        return Ok(Some(("设置", absolute(raw))));
    }
    let names: &[&'static str] = if is_https(url) {
        &["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
    } else {
        &["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"]
    };
    Ok(env(names).or_else(system))
}

/// 代理地址上有没有人在监听。
///
/// 一次失败就足够下结论：代理客户端要么起着要么没起，而"刚起来还没监听"那种
/// 几百毫秒的窗口不值得为它把每条请求都拖慢三倍。
pub fn live(raw: &str) -> bool {
    let Some(rest) = raw.split_once("://").map(|(_, rest)| rest) else {
        return false;
    };
    let host_port = rest.split('/').next().unwrap_or(rest);
    let (host, port) = match host_port.rsplit_once(':') {
        Some((host, port)) => match port.parse::<u16>() {
            Ok(port) if port > 0 => (host.to_string(), port),
            _ => return false,
        },
        None => return false,
    };
    // `[::1]:7897` 这种 IPv6 写法：去掉方括号再解。
    let host = host.trim_start_matches('[').trim_end_matches(']').to_string();

    let Ok(addrs) = (host.as_str(), port).to_socket_addrs() else {
        return false;
    };
    addrs.into_iter().any(|addr| {
        TcpStream::connect_timeout(&addr, Duration::from_millis(PROBE_MS)).is_ok()
    })
}

/// 把选中的地址变成 reqwest 的代理对象，连同 `NO_PROXY` 一起。
///
/// `NO_PROXY` 是**只在有代理的时候**才起作用的那一半：loopback 由 `resolve()`
/// 直接判掉（不看这个变量 —— 本机地址永远直连，用户把它写进 `NO_PROXY` 只是
/// "顺便"），而用户列在 `NO_PROXY` 里的**非**本机主机（公司内网域名之类）由
/// reqwest 的匹配器在挑代理时排除。两边不重复实现同一个匹配器。
pub fn build(raw: &str) -> Result<Proxy> {
    let proxy = Proxy::all(raw).with_context(|| format!("proxy={raw} 不是一个代理地址"))?;
    Ok(proxy.no_proxy(no_proxy()))
}

fn no_proxy() -> Option<reqwest::NoProxy> {
    // 必须读**原样**的值，不能过 `absolute()`：那个函数是给"代理地址"用的
    // （`127.0.0.1:7897` → `http://127.0.0.1:7897`），套在 `NO_PROXY` 上会把
    // `127.0.0.1,localhost,internal.corp` 变成 `http://127.0.0.1,localhost,…` ——
    // 匹配器认不出这个"域名"，于是**整个 NO_PROXY 静默失效**（"我明明写了不走
    // 代理"却还是走了，正是最难查的一类）。
    let raw = ["NO_PROXY", "no_proxy"]
        .iter()
        .find_map(|name| std::env::var(name).ok().filter(|value| !value.trim().is_empty()))?;
    reqwest::NoProxy::from_string(&raw)
}

/// 选一个能用的代理，或者明确说"这次直连"。
///
/// 选中的代理没人接时打一行 `[net]` 然后直连：静默退回直连会让"我的代理没起来"
/// 这件事永远查不出来，而直接失败又等于把一条本来通的请求判死。
pub fn pick(request_proxy: Option<&str>, url: &str) -> Option<Proxy> {
    let (name, raw) = match resolve(request_proxy, url) {
        Ok(Some(chosen)) => chosen,
        Ok(None) => return None,
        Err(error) => {
            eprintln!("[net] 代理地址看不懂，这次直连：{error:#}");
            return None;
        }
    };
    if !live(&raw) {
        eprintln!("[net] {name}={raw} 没人监听，这次直连");
        return None;
    }
    match build(&raw) {
        Ok(proxy) => Some(proxy),
        Err(error) => {
            eprintln!("[net] {error:#}；这次直连");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// loopback 的识别只看 host，不看端口与路径：这几条覆盖内核真正会打的形状
    /// （`http://127.0.0.1:8894/api/sessions`、`http://localhost:8765/`）以及
    /// 几个不该被当成 loopback 的近似项（`127.0.0.1.example.com`）。
    #[test]
    fn loopback_is_only_the_local_host() {
        assert!(loopback("http://127.0.0.1:8894/api/sessions"));
        assert!(loopback("http://127.0.0.1/"));
        assert!(loopback("http://localhost:8765/x"));
        assert!(loopback("http://LOCALHOST/x"));
        assert!(loopback("http://[::1]:8080/x"));
        assert!(loopback("http://127.1:80/x"));
        // IPv4 映射的 IPv6 地址是同一个 loopback：双栈 socket 会这么写 authority。
        assert!(loopback("http://[::ffff:127.0.0.1]:8894/api/sessions"));
        assert!(!loopback("http://[::ffff:8.8.8.8]/x"));
        assert!(!loopback("http://[::]/x"));
        assert!(!loopback("https://api.deepseek.com/v1/chat"));
        assert!(!loopback("http://127.0.0.1.example.com/x"));
        assert!(!loopback("http://example.com/127.0.0.1"));
        assert!(!loopback("not a url"));
    }
}
