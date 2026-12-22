//! `host.fs.read` — the whole file, or a window of its complete lines.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

use anyhow::{Context, Result};

/// 单次 `host.fs.read` 的上限：64 MiB，和 `host.fs.read_base64`（`mod.rs`）同一个数。
///
/// 为什么是这个数：
/// - 两个读口读的是同一类东西（"把一份文件整份拿进来"），上限不一致只会让同一个
///   文件在不同入口上给出互相矛盾的结果，调用方还得记住哪个口更松。
/// - 上限要防的失败模式是"手滑 `read` 一个几百 MB 的会话日志 / `--json` 事件流"
///   （几百 MB 的 `conversation-*.log`、60 MB 的 job 日志实测都有）。那些东西的
///   正当读法是 `read_tail`（尾段，4 MiB）或 `read_lines`（流式分页），不是整份
///   进内存。64 MiB 比任何一份合法的手写文本（设置、清单、包文件，都是 KB 级）
///   大四个数量级，所以卡在这里的只会是"该用别的口"的大文件。
/// - 64 MiB 也刚好是 `read_base64` 那条（防手滑读图）的量级，不多开一档内存峰值。
pub const MAX_READ_BYTES: u64 = 64 * 1024 * 1024;

fn too_large(path: &str, bytes: u64) -> anyhow::Error {
    anyhow::anyhow!(
        "{path} 太大（{bytes} 字节，整份读上限 64 MiB）；要看尾部用 read_tail，要按行分页用 read_lines"
    )
}

/// Invalid UTF-8 is an error, not a lossy replacement: rewritten bytes change the
/// record's content hash and nothing downstream could detect it.
///
/// 超上限是 `Err`（→ Lua 的 `nil, err`），不是截断：半份文本被当成整份读进去，
/// 上层的 JSON 解析/哈希只会看到"内容不对"，查不到是这里切短的。
pub fn read(path: &str) -> Result<String> {
    let mut file = File::open(path).with_context(|| format!("opening file {path}"))?;
    // 先看 stat，超了就不分配那块内存 —— 上限的意义是不让进程先吃下 300MB 再报错。
    let length = file.metadata().with_context(|| format!("stat {path}"))?.len();
    if length > MAX_READ_BYTES {
        return Err(too_large(path, length));
    }
    // 读的时候再数一次：`/proc/*` 这类文件 stat 长度是 0，内容却可以无限长，
    // 上限只能按"真读了多少字节"算，不能只信 metadata。`take(cap + 1)` 让这里
    // 最多只多读一个字节就停，不会先把巨型文件整个读进 Vec 再判断。
    let mut bytes = Vec::new();
    file.by_ref()
        .take(MAX_READ_BYTES + 1)
        .read_to_end(&mut bytes)
        .with_context(|| format!("reading file {path}"))?;
    if bytes.len() as u64 > MAX_READ_BYTES {
        return Err(too_large(path, bytes.len() as u64));
    }
    String::from_utf8(bytes).with_context(|| format!("{path} is not valid UTF-8"))
}

/// 只读文件最后 `max_bytes` 字节（上限 4 MiB），并且丢掉开头那半行。
///
/// 为什么要它：子代理/后台作业的日志能到 60MB（`--json` 事件流，每行一个 JSON；
/// job-233 63.5MB、job-241 51.5MB），而调用方每次只需要最后几行/尾部事件。
/// `read` / `read_lines` 都是整份读，26 次 delegate_check 就是 26 次几十 MB。
///
/// 尾部是 lossy UTF-8：只用于看日志尾段，不参与任何内容哈希；从中间切进来
/// 可能把多字节字符劈开，用 lossy 才不会让整段读取失败。
pub fn read_tail(path: &str, max_bytes: usize) -> Result<String> {
    let cap = max_bytes.clamp(1, 4 * 1024 * 1024);
    let mut file = File::open(path).with_context(|| format!("opening {path}"))?;
    let length = file.metadata().with_context(|| format!("stat {path}"))?.len();
    let start = length.saturating_sub(cap as u64);
    file.seek(SeekFrom::Start(start))
        .with_context(|| format!("seeking {path}"))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)
        .with_context(|| format!("reading tail of {path}"))?;
    if start > 0 {
        // 第一行可能从一行 JSON 的中途开始：切到第一个换行之后；整份没有换行
        // （单行巨型文件）就不冒半行风险，回空串之外的内容也不猜。
        match bytes.iter().position(|byte| *byte == b'\n') {
            Some(position) => {
                bytes.drain(..=position);
            }
            None => bytes.clear(),
        }
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

/// Streamed instead of reusing `read`: callers page through session files that
/// reach hundreds of MB.
///
/// A tail with no trailing newline is dropped — the writer is mid-append, and a
/// half JSONL record reads downstream as corruption rather than as "not yet".
pub fn read_lines(path: &str, from: usize, count: usize) -> Result<Vec<String>> {
    if from == 0 {
        return Err(anyhow::anyhow!(
            "read_lines({path}): `from` is 1-based, so 0 is not a line number"
        ));
    }

    let file = File::open(path).with_context(|| format!("reading lines from {path}"))?;
    let mut reader = BufReader::new(file);
    let mut raw = Vec::new();
    let mut lines = Vec::new();
    let mut number = 0usize;

    while count == 0 || lines.len() < count {
        raw.clear();
        let read = reader
            .read_until(b'\n', &mut raw)
            .with_context(|| format!("reading lines from {path}"))?;
        if read == 0 || raw.last() != Some(&b'\n') {
            break;
        }
        number += 1;
        if number < from {
            continue;
        }
        raw.pop();
        if raw.last() == Some(&b'\r') {
            // CRLF survives a Windows editor, and a trailing `\r` breaks every
            // `line == expected` compare in Lua.
            raw.pop();
        }
        let text = std::str::from_utf8(&raw)
            .with_context(|| format!("{path}: line {number} not UTF-8"))?;
        lines.push(text.to_owned());
    }

    Ok(lines)
}
