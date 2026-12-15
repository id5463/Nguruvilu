//! 把"某个对话的请求"转给它自己的工作进程。
//!
//! # 为什么在这层
//!
//! 一个对话可以由它自己的进程服务（`sessions/<id>/endpoint` 记着那个地址）。但界面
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
/// 只认回环地址：`endpoint` 是别的机器的地址时不该被当成"内部工作进程"去连，
/// 那会把一台机器上的请求转发到另一台上去。
pub fn loopback_port(home: &Path, session: &str) -> Option<u16> {
    if session.is_empty() || session.contains('/') || session.contains('\\') || session.contains("..") {
        return None;
    }
    let text = std::fs::read_to_string(home.join("sessions").join(session).join("endpoint")).ok()?;
    let url = text.trim();
    let rest = url
        .strip_prefix("http://127.0.0.1:")
        .or_else(|| url.strip_prefix("http://localhost:"))?;
    let port = rest.split('/').next()?.parse::<u16>().ok()?;
    if port == 0 {
        return None;
    }
    // 这个端口还活着吗？
    //
    // `endpoint` 是"谁在服务这个对话"的便条，进程死了便条不会自己消失。之前不查
    // 活不活：转发到一个死端口 → 客户端拿到空响应（浏览器 "Failed to fetch"），
    // 整个对话打不开。实测就是这么坏的（几个测试留下的死端口）。
    let ok = std::net::TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
        std::time::Duration::from_millis(120),
    )
    .is_ok();
    if !ok {
        let _ = std::fs::remove_file(home.join("sessions").join(session).join("endpoint"));
        return None;
    }
    Some(port)
}

/// 把一次请求转给 `port`，回应原样写回 `client`。
///
/// `body` 是已经读出来的请求体（调用方读过了，这里不能再去读流）。
pub fn forward(
    mut client: TcpStream,
    method: &str,
    path: &str,
    body: &[u8],
    port: u16,
) -> std::io::Result<()> {
    let mut upstream = TcpStream::connect(("127.0.0.1", port))?;
    upstream.set_read_timeout(Some(std::time::Duration::from_secs(120)))?;

    // 请求头只给最小的那几个：Host 换成工作进程，Connection: close 让对面读全就关，
    // 这样我们这边 copy 到 EOF 就是完整回应，不需要解析分块。
    // `x-ngu-front` 告诉对端"这份请求是谁转的" —— 它的事件要回给这一份，
    // 不是回给 home 下那个会被后起程序覆盖的 front.addr。
    let front = client
        .local_addr()
        .map(|a| format!("127.0.0.1:{}", a.port()))
        .unwrap_or_default();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Ngu-Forwarded: 1\r\nX-Ngu-Front: {front}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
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
                client.write_all(&buffer[..n])?;
                client.flush()?;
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
