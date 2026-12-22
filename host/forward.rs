//! 把"某个对话的请求"转给它自己的工作进程。
//!
//! # 为什么在这层
//!
//! 一个对话可以由它自己的进程服务（端口记在入口的登记簿里：内存 + `<home>/workers.json`，
//! 见 `registry.rs`；老的 `sessions/<id>/endpoint` 文件已经不读了）。但界面
//! **不该知道**这件事：它只跟自己的来源说话，地址栏永远不变。于是由这一层把请求转过去 ——
//! 前端是前端，后端是后端。
//!
//! # 转发什么
//!
//! 只转发"属于某个对话"的请求：发消息、读那个会话、轮询它的事件。别的（会话清单、
//! 设置、包、静态文件）都留在本进程 —— 那些是全局面，跟哪个对话无关。
//!
//! # 为什么不解析响应
//!
//! 原样搬字节：我们的服务端说普通 HTTP/1.1 + Content-Length，回应也是。中间解析一遍
//! 再拼回去只会多一处可能出错的地方。

use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::Path;

/// 这个会话自己的进程在哪个回环端口上。没有就是 `None`。
///
/// 登记簿里存的就是一个 16 位端口，本来就只可能是本机的；探活连的是
/// `127.0.0.1:<port>`（`registry::alive`）—— 连不上就把那条记录当死的忘掉，
/// 而不是报一个连不到的地址让上层去等超时。
pub fn loopback_port(home: &Path, session: &str) -> Option<u16> {
    // 端口不再写在 sessions/<id>/endpoint 里 —— 由入口的登记簿回答（见 registry.rs）。
    crate::registry::port(home, session)
}

/// 从客户端请求头里挑出"能透传给工作进程"的那些（`name: value`，两端空白去掉）。
///
/// # 为什么不能原样抄过去
///
/// * **hop-by-hop 头描述的是连接，不是请求**（RFC 7230 §6.1）：`Connection`、
///   `Keep-Alive`、`TE`、`Trailer`、`Transfer-Encoding`、`Upgrade`、`Proxy-*`，
///   以及 `Connection: te, upgrade` 这类**点名**的头。转发层自己另开一条连接并写
///   `Connection: close` —— 抄过去对面就会以为能复用/升级一条它并没有的连接。
/// * `Host` / `Content-Length` 由转发层按目标端口和实际 body 长度重写（抄来的值属于
///   客户端的连接，抄错了就是 truncation）；`X-Ngu-Forwarded` 由我们设。
/// * 网页凭据（`Authorization` / `Cookie` / `Proxy-Authorization`）不带到另一个进程：
///   回环端口不做鉴权，但"本进程网页的凭据"没有理由出现在别人的请求里。
///
/// 其余（首要的是 `Content-Type`：`POST /api/prompt` 靠它判断 JSON）原样带上 ——
/// 只给三个头的老写法把 `Content-Type` 也丢了，那是转发层替后面改了请求。
pub fn forwardable_headers(headers: &[String]) -> Vec<String> {
    // 先扫一遍 `Connection:` 点名的头（`Connection: te, upgrade` 很常见）。
    let named: Vec<String> = headers
        .iter()
        .filter_map(|line| {
            let (name, value) = line.split_once(':')?;
            if name.trim().eq_ignore_ascii_case("connection") {
                Some(value.to_string())
            } else {
                None
            }
        })
        .flat_map(|value| {
            value
                .split(',')
                .map(|one| one.trim().to_ascii_lowercase())
                .filter(|one| !one.is_empty())
                .collect::<Vec<String>>()
        })
        .collect();
    let hop = [
        "connection",
        "keep-alive",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "proxy-connection",
        "proxy-authorization",
        "proxy-authenticate",
    ];
    headers
        .iter()
        .filter_map(|line| {
            let (name, value) = line.split_once(':')?;
            let lowered = name.trim().to_ascii_lowercase();
            if lowered.is_empty() {
                return None;
            }
            let blocked = hop.contains(&lowered.as_str())
                || named.iter().any(|one| *one == lowered)
                || lowered.starts_with("proxy-")
                || matches!(
                    lowered.as_str(),
                    "host" | "content-length" | "authorization" | "cookie" | "x-ngu-forwarded"
                );
            if blocked {
                None
            } else {
                Some(format!("{name}: {}", value.trim()))
            }
        })
        .collect()
}

/// 把一次请求转给 `port`，回应原样写回 `client`。
///
/// `body` 是已经读出来的请求体（调用方读过了，这里不能再去读流）。
/// `headers` 是客户端原始请求头，经 [`forwardable_headers`] 筛过再带过去。
pub fn forward(
    mut client: TcpStream,
    method: &str,
    path: &str,
    body: &[u8],
    port: u16,
    headers: &[String],
) -> std::io::Result<()> {
    let mut upstream = TcpStream::connect(("127.0.0.1", port))?;
    upstream.set_read_timeout(Some(std::time::Duration::from_secs(120)))?;
    // 慢客户端：浏览器标签挂住 / 网络断了时，写不出去不该把这个连接线程占着不放。
    // 和上游读超时同一个量级：一份大回应在慢链路上要几十秒，再短就误杀。
    client.set_write_timeout(Some(std::time::Duration::from_secs(120)))?;

    // 请求头只给最小的那几个：Host 换成工作进程，Connection: close 让对面读全就关，
    // 这样我们这边 copy 到 EOF 就是完整回应，不需要解析分块。
    // （x-ngu-front 已不需要：回灌层删掉了，事件由各自的 iframe 直连 /events）
    //
    // 顺序要紧：筛过的头必须排在终结空行**之前**（拼成同一个字符串一次写出去，
    // 分两次写就有一份是"空行之后"的内容，会被对面当成 body）。
    let mut head = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Ngu-Forwarded: 1\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for line in forwardable_headers(headers) {
        head.push_str(&line);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");
    upstream.write_all(head.as_bytes())?;
    if !body.is_empty() {
        upstream.write_all(body)?;
    }
    upstream.flush()?;

    // 回应原样搬回去。超过一定量就不设上限 —— 会话正文本来就可能很大。
    let mut buffer = [0u8; 16 * 1024];
    loop {
        match upstream.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                if let Err(error) = client.write_all(&buffer[..n]) {
                    // 客户端半路走了（关标签页/断网）：直接收工，别在这条死连接上
                    // 继续把上游的几十 MB 往没人读的套接字里灌。
                    let _ = upstream.shutdown(std::net::Shutdown::Both);
                    return Err(error);
                }
            }
            Err(error) => {
                // 对面断在半路：把能给的给了，别把客户端也搞成半截连接。
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut
                {
                    break;
                }
                return Err(error);
            }
        }
    }
    let _ = client.shutdown(std::net::Shutdown::Write);
    Ok(())
}
