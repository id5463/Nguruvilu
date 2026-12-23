//! `host.net.download` — 把一个 URL 落成文件，边下边算 sha256。
//!
//! # 为什么不能复用 `host.net.request`
//!
//! 那个函数给 Lua 的是 `String`，而 reqwest 那边是 `response.text()` —— 它按 UTF-8
//! 解码。zip 是二进制，经过一次解码就已经不是原来的字节了，"下载一个包"会得到一个
//! 长度不对、校验必失败的文件。所以下载必须**字节流传文件**，不经过 Lua 字符串。
//!
//! # 为什么算 sha256 但不校验
//!
//! 算出来是为了**记账**：这个包到底是什么字节，事后要能回答。但不拿它拦截 ——
//! 索引里的哈希一旦滞后（换了镜像、作者重打了包），校验就会把本来能装的包装不上，
//! 而那种失败看起来像"包坏了"。记录是证据，拦截是闸门，这里只要证据。

use std::fs::File;
use std::io::{Read, Write};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use sha2::{Digest, Sha256};

/// 一次下载的结果。`sha256` 总是真实的（不管调用方有没有要求校验）。
pub struct Done {
    pub status: u16,
    pub bytes: u64,
    pub sha256: String,
}

/// 默认超时。比聊天请求宽得多：装包是"人已经决定了要等"的动作。
const DEFAULT_TIMEOUT: u64 = 600;

pub fn download(url: &str, path: &str, timeout: Option<u64>) -> Result<Done> {
    // 代理走和别的请求同一条判定（含 300ms 探活）：装了包却卡在一个死代理上，
    // 报出来的是一句 connect error，看不出是代理的问题。
    let mut builder = reqwest::blocking::Client::builder()
        .user_agent(super::user_agent())
        .connect_timeout(Duration::from_secs(30))
        .timeout(Duration::from_secs(timeout.unwrap_or(DEFAULT_TIMEOUT)));
    if let Some(proxy) = super::proxy::pick(None, url) {
        builder = builder.proxy(proxy);
    }
    let client = builder.build().context("building the download client")?;

    let mut response = client
        .get(url)
        .send()
        .with_context(|| format!("GET {url}"))?;
    let status = response.status().as_u16();
    if !(200..300).contains(&status) {
        let text: String = response
            .text()
            .unwrap_or_default()
            .chars()
            .take(300)
            .collect();
        bail!("{url} 返回 HTTP {status}：{}", text.trim());
    }

    if let Some(parent) = std::path::Path::new(path).parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("creating {}", parent.display()))?;
    }
    let mut file = File::create(path).with_context(|| format!("creating {path}"))?;

    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 64 * 1024];
    let mut total: u64 = 0;
    loop {
        let read = response.read(&mut buffer).context("reading the response body")?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
        file.write_all(&buffer[..read])
            .with_context(|| format!("writing {path}"))?;
        total += read as u64;
    }
    file.flush().ok();
    drop(file);

    let sha256 = format!("{:x}", hasher.finalize());

    Ok(Done { status, bytes: total, sha256 })
}
