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

/// 生成一个还没被占用的新会话 id。
///
/// 以前的问题是"先看文件在不在、之后再写"：两个并发分支同时算到同一个 id 时，
/// 两边都通过了 `exists()` 检查，后写的那一份静默覆盖前一份 —— 新 id 就不再是
/// "唯一"的。所以 id 的占用必须由内核裁决：`create_new(true)` 成功才算拿到，
/// 失败（AlreadyExists）就换一个重试。
///
/// `.partial` / `.running` 也要一起看：那是同一条会话名的另外两个文件，撞上就会让
/// 新会话一出生就带着别人的流式草稿或"运行中"标记。
fn claim_id(dir: &Path) -> Result<(String, std::fs::File)> {
    for attempt in 0..64u64 {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let secs = now.as_secs();
        let rnd = ((now.subsec_nanos() as u64)
            ^ ((std::process::id() as u64) << 17)
            ^ attempt.wrapping_mul(0x9e37_79b9))
            & 0xf_ffff;
        let id = format!("s{secs}-{rnd:06x}");
        let taken = dir.join(format!("{id}.partial")).exists()
            || dir.join(format!("{id}.running")).exists();
        if taken {
            continue;
        }
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(dir.join(format!("{id}.jsonl")))
        {
            Ok(file) => return Ok((id, file)),
            // 别人刚抢到这个名字：换下一个，不覆盖。
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(error).with_context(|| format!("占不住新会话名 {id}（{}）", dir.display()))
            }
        }
    }
    bail!(
        "连试 64 个新会话 id 都被占用了（{}）—— 会话目录里的 s<时间戳>-<6位> 撞车太多",
        dir.display()
    )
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
            // 外部编辑器/Windows 工具写的会话文件可能带 UTF-8 BOM。serde_json 不认它，
            // 于是一整行解析失败：带 BOM 的 header 行就成了"没有 header"，fork 出来的
            // 新会话 header 悄悄丢掉 model / cwd（实测：BOM 会话 fork 后 header 只剩
            // type/id/时间戳）。读端（Lua 的 session.list/read）是剥 BOM 的，这里也得剥，
            // 否则 fork 是唯一把带 BOM 的 "好文件" 判成 "没有 header" 的地方。
            let t = t.strip_prefix('\u{feff}').unwrap_or(t);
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
    // 目标自身带 tool_calls、或者目标落在**一组 tool 结果的中间**（用户在一条 tool
    // 消息上点「分支」）：只复制到它为止，新会话尾巴就是"assistant 有 2 个 tool_calls，
    // 却只剩 1 条结果"—— 新会话第一条请求就 400（见文件头那条规矩）。
    // 所以：找到末尾那组 tool 消息的领头消息；它缺的结果从目标之后按 id 补收，
    // 收不齐就拒绝分支，而不是交出一个切一半的组（以前只处理了"目标是 assistant"）。
    let mut group: Vec<usize> = Vec::new();
    let mut head_pos = target_index;
    while head_pos > 0
        && parsed[head_pos]
            .as_ref()
            .and_then(|r| r.get("role").and_then(|v| v.as_str()))
            == Some("tool")
    {
        head_pos -= 1;
    }
    let call_ids: Vec<String> = parsed[head_pos]
        .as_ref()
        .and_then(|r| r.get("tool_calls").and_then(|v| v.as_array()))
        .map(|calls| {
            calls
                .iter()
                .filter_map(|c| c.get("id").and_then(|x| x.as_str()).map(|s| s.to_string()))
                .collect()
        })
        .unwrap_or_default();
    if !call_ids.is_empty() {
        // 前缀里已经带走的结果（目标本身可能就是其中之一）。
        let mut got: HashSet<String> = HashSet::new();
        for value in parsed.iter().take(target_index + 1).skip(head_pos + 1).flatten() {
            if value.get("role").and_then(|v| v.as_str()) == Some("tool") {
                if let Some(id) = value.get("tool_call_id").and_then(|v| v.as_str()) {
                    got.insert(id.to_string());
                }
            }
        }
        let mut remaining: Vec<String> =
            call_ids.into_iter().filter(|id| !got.contains(id)).collect();
        for (j, value) in parsed.iter().enumerate().skip(target_index + 1) {
            if remaining.is_empty() {
                break;
            }
            // 坏行 / 非消息记录（prune·compaction·injection）夹在中间不算打断。
            let Some(record) = value.as_ref().filter(|r| r.get("role").is_some()) else {
                continue;
            };
            let role = record.get("role").and_then(|v| v.as_str());
            if role == Some("tool") {
                if let Some(id) = record.get("tool_call_id").and_then(|v| v.as_str()) {
                    if let Some(at) = remaining.iter().position(|want| want == id) {
                        remaining.remove(at);
                        group.push(j);
                        continue;
                    }
                }
                break;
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
    include.extend(group);

    let old = header.unwrap_or(Value::Null);
    // 先占住 id（create_new 是内核裁决的占用，见 claim_id 的注释），再往它里面写。
    let (id, placeholder) = claim_id(&dir)?;
    // 占位句柄的作用只是"这个名字归我"；内容走下面的临时文件 + rename 落盘，
    // 中途崩掉会留下 0 字节的占位文件 —— 那比半截 JSONL 好（读端把空文件当空会话），
    // 而失败路径上我们会把它删掉。
    drop(placeholder);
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
        // 上面解析时剥了 BOM，这里复制也要剥：带 BOM 的文件第一行如果正好是一条消息
        // （没有 header 的老文件），原样抄过去就是"新文件中间某行以 U+FEFF 开头" —— 读端
        // 解那行会失败（`session.read` 对坏行是报错而不是跳过），fork 反而把一份能读的
        // 会话变成读不了的。BOM 只该出现在文件最开头，而新文件的第 1 行是我们自己写的 header。
        let raw = raw.strip_prefix('\u{feff}').unwrap_or(raw);
        out.push_str(raw);
        out.push('\n');
        if parsed.get(i).and_then(|v| v.as_ref()).is_some_and(|r| r.get("role").is_some()) {
            messages += 1;
        }
    }
    let dest = dir.join(format!("{id}.jsonl"));
    // 原子写：临时文件落在同一个目录（rename 只在同一文件系统内原子），sync 之后
    // 再 rename 到位。以前是 `std::fs::write` 直接往目标里截断写 —— 中途崩掉会留下
    // 半截 JSONL，而新会话文件的第一行是 header，缺了它 list 就再也认不出这条会话。
    // 失败清理临时文件，并且把占位的空 jsonl 删掉：留一个 0 字节文件在清单里，
    // 用户看到的就是"一条打不开的新对话"。
    let temp = dir.join(format!(".{id}.jsonl.tmp"));
    let staged = (|| -> Result<()> {
        use std::io::Write as _;
        let mut file = std::fs::File::create(&temp)
            .with_context(|| format!("写不了新会话的临时文件 {}", temp.display()))?;
        file.write_all(out.as_bytes())
            .with_context(|| format!("写不了新会话的临时文件 {}", temp.display()))?;
        file.sync_all()
            .with_context(|| format!("刷不了新会话的临时文件 {}", temp.display()))?;
        drop(file);
        std::fs::rename(&temp, &dest)
            .with_context(|| format!("把新会话放到 {}", dest.display()))?;
        Ok(())
    })();
    if let Err(error) = staged {
        let _ = std::fs::remove_file(&temp);
        let _ = std::fs::remove_file(&dest);
        return Err(error);
    }
    Ok(Forked { id, messages })
}
