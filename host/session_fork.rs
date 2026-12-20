//! 会话分支：把一条对话在用户选定的消息处复制成一个**新的独立会话**。
//!
//! 规矩（用户 2026-12-20 定的，照 DSH 的 fork 语义）：
//!   * 新会话 = 新的 session id + 新的 `sessions/<新id>.jsonl`；旧文件一个字节不改、不追加。
//!   * 不复制旧会话的会话级设置（`sessions/<旧id>/settings.json` 里的 packs / model 覆盖等）——
//!     新会话只从全局 settings.json + 全局包配置开始，目录里不会凭空多出旧覆盖。
//!   * 只保留"到此条消息为止"的历史（含这条消息）；assistant 带 tool_calls 时连同它紧随的
//!     tool 结果整组复制，否则新会话一上来就是一条没有结果的 tool_calls → 厂商 400。
//!   * 物理行原样复制：prune / compaction 记录也跟着前缀走（它们是指令记录不是消息，
//!     Lua 读会话时按同样的锚点重放，模型看到的上下文和旧会话当时一致）。
//!
//! 不做的事：不在同一会话里按 parentId 切分支（那是 UI 层的 `services/branches.ts`，
//! 不是用户要的"新对话"）；不自动发消息；不复制 .partial/.running（正在流式的那段不属于历史）。

use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

pub struct Forked {
    pub id: String,
    pub messages: usize,
}

fn safe_segment(value: &str) -> bool {
    !value.is_empty() && !value.contains('/') && !value.contains('\\') && !value.contains("..")
}

/// `YYYY-MM-DDTHH:MM:SS.mmmZ`（UTC）——和 `lua/session/new.lua` 的 header 格式一致。
fn iso_now() -> String {
    let dur = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = dur.as_secs() as i64;
    let ms = dur.subsec_millis();
    let days = secs.div_euclid(86400);
    let od = secs.rem_euclid(86400);
    let (hour, minute, second) = (od / 3600, (od % 3600) / 60, od % 60);
    // Howard Hinnant 的 civil_from_days：不引 chrono，只为一个时间戳不值得多一个依赖。
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 }.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096).div_euclid(365);
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { y + 1 } else { y };
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{ms:03}Z")
}

fn new_id(dir: &Path) -> String {
    for attempt in 0..64u64 {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let secs = now.as_secs();
        let rnd = ((now.subsec_nanos() as u64)
            ^ ((std::process::id() as u64) << 17)
            ^ attempt.wrapping_mul(0x9e37_79b9))
            & 0xf_ffff;
        let id = format!("s{secs}-{rnd:06x}");
        if !dir.join(format!("{id}.jsonl")).exists() {
            return id;
        }
    }
    format!("s{}-{:06x}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs(), std::process::id() & 0xffffff)
}

fn is_header(record: &Value) -> bool {
    record.get("type").and_then(|v| v.as_str()) == Some("header")
}

/// 在 `session` 的 `at` 这条消息处分支：新会话只包含到它为止的历史。
pub fn fork(home: &str, session: &str, at: &str) -> Result<Forked> {
    if !safe_segment(session) {
        bail!("会话 id 不合法：{session}");
    }
    if !safe_segment(at) {
        bail!("要分支到的消息 id 不合法：{at}");
    }
    let dir = Path::new(home).join("sessions");
    let path = dir.join(format!("{session}.jsonl"));
    let body = std::fs::read_to_string(&path)
        .with_context(|| format!("读不到会话 {session}（sessions/{session}.jsonl）"))?;
    let lines: Vec<&str> = body.lines().collect();
    // 与 Lua / Rust 读端一致：解不出来的行跳过，不让一行坏数据把整条会话判死。
    let parsed: Vec<Option<Value>> = lines
        .iter()
        .map(|line| {
            let t = line.trim();
            if t.is_empty() {
                return None;
            }
            serde_json::from_str::<Value>(t).ok()
        })
        .collect();

    let mut header: Option<Value> = None;
    for value in parsed.iter().flatten() {
        if is_header(value) {
            header = Some(value.clone());
            break;
        }
    }

    let Some(target_index) = parsed
        .iter()
        .position(|v| v.as_ref().is_some_and(|r| !is_header(r) && r.get("role").is_some() && r.get("id").and_then(|x| x.as_str()) == Some(at)))
    else {
        bail!("找不到消息 {at}（可能它还在流式、还没落盘；等这一条结束再分支）");
    };
    let target = parsed[target_index].clone().unwrap_or(Value::Null);

    // assistant 带 tool_calls 时，把它紧跟着的 tool 结果按 id 收齐（不完整就拒绝分支：
    // 复制出去的历史里 assistant 的调用没有结果，新会话第一条请求就 400）。
    let mut trailing: Vec<usize> = Vec::new();
    let call_ids: Vec<String> = target
        .get("tool_calls")
        .and_then(|v| v.as_array())
        .map(|calls| {
            calls
                .iter()
                .filter_map(|c| c.get("id").and_then(|x| x.as_str()).map(|s| s.to_string()))
                .collect()
        })
        .unwrap_or_default();
    if !call_ids.is_empty() {
        let mut remaining: HashSet<String> = call_ids.iter().cloned().collect();
        for (j, value) in parsed.iter().enumerate().skip(target_index + 1) {
            let Some(record) = value else { continue };
            let role = record.get("role").and_then(|v| v.as_str());
            if role == Some("tool") {
                if let Some(id) = record.get("tool_call_id").and_then(|v| v.as_str()) {
                    if remaining.remove(id) {
                        trailing.push(j);
                        if remaining.is_empty() {
                            break;
                        }
                        continue;
                    }
                }
                break;
            }
            // 非消息记录（prune/compaction）夹在中间就跳过，不打断这一组。
            if role.is_none() {
                continue;
            }
            break;
        }
        if !remaining.is_empty() {
            bail!("这条消息还有 {} 个工具调用没收齐结果，等这一轮跑完再分支", remaining.len());
        }
    }

    let mut include: Vec<usize> = Vec::new();
    for i in 0..=target_index {
        if let Some(value) = parsed.get(i).and_then(|v| v.as_ref()) {
            if !is_header(value) {
                include.push(i);
            }
        }
    }
    include.extend(trailing);

    let old = header.unwrap_or(Value::Null);
    let id = new_id(&dir);
    let now = iso_now();
    let mut head = serde_json::Map::new();
    head.insert("type".into(), json!("header"));
    head.insert("id".into(), json!(id));
    head.insert("created_at".into(), json!(now));
    head.insert("updated_at".into(), json!(now));
    if let Some(model) = old.get("model").filter(|v| v.as_str().is_some_and(|s| !s.is_empty())) {
        head.insert("model".into(), model.clone());
    }
    if let Some(cwd) = old.get("cwd").filter(|v| v.as_str().is_some_and(|s| !s.is_empty())) {
        head.insert("cwd".into(), cwd.clone());
    }
    let header_line = serde_json::to_string(&Value::Object(head))?;

    let mut out = String::new();
    out.push_str(&header_line);
    out.push('\n');
    let mut messages = 0usize;
    for i in include {
        let raw = lines[i].trim();
        out.push_str(raw);
        out.push('\n');
        if parsed.get(i).and_then(|v| v.as_ref()).is_some_and(|r| r.get("role").is_some()) {
            messages += 1;
        }
    }
    let dest = dir.join(format!("{id}.jsonl"));
    std::fs::write(&dest, out).with_context(|| format!("写不了新会话 {}", dest.display()))?;
    Ok(Forked { id, messages })
}
