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
pub fn build(raw: &str) -> Result<Proxy> {
    let proxy = Proxy::all(raw).with_context(|| format!("proxy={raw} 不是一个代理地址"))?;
    Ok(proxy.no_proxy(no_proxy()))
}

fn no_proxy() -> Option<reqwest::NoProxy> {
    env(&["NO_PROXY", "no_proxy"]).and_then(|(_, raw)| reqwest::NoProxy::from_string(&raw))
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
