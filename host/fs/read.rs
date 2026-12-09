//! `host.fs.read` — the whole file, or a window of its complete lines.

use std::fs::File;
use std::io::{BufRead, BufReader};

use anyhow::{Context, Result};

/// Invalid UTF-8 is an error, not a lossy replacement: rewritten bytes change the
/// record's content hash and nothing downstream could detect it.
pub fn read(path: &str) -> Result<String> {
    let bytes = std::fs::read(path).with_context(|| format!("reading file {path}"))?;
    String::from_utf8(bytes).with_context(|| format!("{path} is not valid UTF-8"))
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
