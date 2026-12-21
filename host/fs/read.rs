//! `host.fs.read` — the whole file, or a window of its complete lines.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

use anyhow::{Context, Result};

/// Invalid UTF-8 is an error, not a lossy replacement: rewritten bytes change the
/// record's content hash and nothing downstream could detect it.
pub fn read(path: &str) -> Result<String> {
    let bytes = std::fs::read(path).with_context(|| format!("reading file {path}"))?;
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
