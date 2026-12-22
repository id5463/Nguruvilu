//! 子代理（delegate）的两个界面/模型共用读口：列表与可读对话尾段。
//!
//! 数据源：
//!   * `<home>/delegate/index.json` —— 每次派活一条记录（n / id / name / job / task / owner / …）；
//!   * `<home>/jobs/<job>.meta`（NUL 分隔 6~7 段：command\0cwd\0pid\0notify\0session\0started_at\0label）
//!     + `<job>.exit`（退出码）+ `<job>.log`（`ngu --json` 事件流，每行一个 JSON）。
//!
//! 为什么日志只读尾段：实测 job-233 63.5MB、job-241 51.5MB、job-240 34.5MB，其中
//! ~98% 是 `{"ev":"thinking","delta":…}` 的思考增量（job-240 尾段 2MB：32507/33200 条）。
//! 按子串跳过 thinking、只解剩下的事件，读 1MB 尾段是毫秒级；整份读是以前
//! delegate_check / 界面读日志卡死的原因。

use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

use crate::fs::read_tail;

fn safe(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && !value.contains('/')
        && !value.contains('\\')
        && !value.contains("..")
        && !value.contains('\0')
}

// 走 host/proc 的那一份（同一套 FFI），不再在这里手写第三条 OpenProcess：
// 这一版以前只 OpenProcess + CloseHandle，两个毛病：
//   1. ERROR_ACCESS_DENIED 当成"不在"—— 别人的/受保护的进程明明活着却被报成 stale；
//   2. 不看进程是否已退出：Windows 上僵尸进程在父进程收尸前 OpenProcess 依然成功，
//      于是作业已经 .exit 落盘、界面却还挂着"运行中"。
// proc::alive 两条都处理了（DENIED 即活着；SYNCHRONIZE+WaitForSingleObject 判退出）。
// 剩下的边界：pid 被系统回收给别人时仍会误报 running —— 这只影响一处文案，
// 判断"是否结束"的第一依据永远是 .exit（见 list() 里 exit.is_some() 分支）。
fn pid_alive(pid: u32) -> bool {
    crate::proc::alive(pid)
}

/// 读日志时取多少字节的尾段。1MB 足够放下一轮的事件流（正文/工具/结束标记），
/// 而 thinking 占 ~98%，多读也只是多啃 thinking —— 43MB 日志实测读 1MB 是毫秒级。
/// 上限 4MB 在 `fs::read_tail` 里；这里是调用方的选择，不是硬限制。
const TAIL_BYTES: usize = 1024 * 1024;

/// 读 `delegate/index.json`（每次派活一条记录的账本）。
///
/// 它坏了必须**报错**，不能装作"这个对话没派过子代理"：空列表是看得见的假话，
/// `delegate_list` 会告诉模型"没有子代理"，界面左栏一片空白 —— 而真相是有一整份
/// 账本的记录读不出来。文件不存在才是空（还没派过活）。文件太大也报错：这个账本
/// 每 3 秒被界面拉一次，几万个历史记录读进内存只为显示最近 20 条不值当。
fn read_index(home: &str) -> Result<Vec<Value>> {
    const MAX_BYTES: u64 = 8 * 1024 * 1024;
    let path = Path::new(home).join("delegate").join("index.json");
    let size = std::fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
    if size > MAX_BYTES {
        bail!(
            "delegate/index.json 有 {size} 字节，超过 {MAX_BYTES} 字节的账本上限 —— 它只是记录，可以删掉重建"
        );
    }
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => bail!("读不了 {}：{error}", path.display()),
    };
    // 老账本可能带 BOM（Lua 的 delegate.lua 自己会剥一个），serde_json 不认 BOM：
    // 不剥的话"能读的文件"会变成"坏内容"，那就把一次放宽改成了一次收紧。
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let doc = serde_json::from_str::<Value>(text).with_context(|| {
        format!(
            "delegate/index.json 不是合法 JSON（{}）：文件被写坏或写了一半；它只是账本，删掉它再派一次活会重建",
            path.display()
        )
    })?;
    // records 不是数组（比如老版本写成别的形状）就算空账本：那不是坏文件，
    // 只是这个版本没有记录 —— 与"文件解不开"要区分开。
    Ok(doc
        .get("records")
        .and_then(|value| value.as_array())
        .cloned()
        .unwrap_or_default())
}

fn meta_fields(path: &Path) -> Vec<String> {
    std::fs::read(path)
        .map(|bytes| {
            String::from_utf8_lossy(&bytes)
                .split('\0')
                .map(|part| part.to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn file_i64(path: &Path) -> Option<i64> {
    std::fs::read_to_string(path).ok()?.trim().parse::<i64>().ok()
}

fn file_meta(path: &Path) -> (u64, u64) {
    std::fs::metadata(path)
        .map(|meta| {
            let mtime = meta
                .modified()
                .ok()
                .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|duration| duration.as_secs())
                .unwrap_or(0);
            (meta.len(), mtime)
        })
        .unwrap_or((0, 0))
}

/// 这个 owner 派过的子代理（新的在前）。`session` 为空 → 全部。
pub fn list(home: &str, session: &str) -> Result<Vec<Value>> {
    let home_path = Path::new(home);
    let jobs = home_path.join("jobs");
    let mut rows: Vec<(i64, Value)> = Vec::new();
    for rec in read_index(home)? {
        let owner = rec.get("owner").and_then(|v| v.as_str()).unwrap_or("");
        if !session.is_empty() && !owner.is_empty() && owner != session {
            continue;
        }
        let id = rec.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let name = rec.get("name").and_then(|v| v.as_str()).unwrap_or(&id).to_string();
        let job = rec.get("job").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let n = rec.get("n").and_then(|v| v.as_i64()).unwrap_or(0);
        let (pid, exit, status, log_bytes, updated_at, label) = if job.is_empty() {
            (None, None, "stale", 0u64, 0u64, String::new())
        } else {
            let fields = meta_fields(&jobs.join(format!("{job}.meta")));
            let pid = fields.get(2).and_then(|v| v.trim().parse::<u32>().ok());
            let exit = file_i64(&jobs.join(format!("{job}.exit")));
            let (bytes, mtime) = file_meta(&jobs.join(format!("{job}.log")));
            let status = if exit.is_some() {
                "done"
            } else if pid.map(pid_alive).unwrap_or(false) {
                "running"
            } else {
                "stale"
            };
            let label = fields.get(6).cloned().unwrap_or_default();
            (pid, exit, status, bytes, mtime, label)
        };
        let started = rec
            .get("started_at")
            .and_then(|v| v.as_i64())
            .unwrap_or(0);
        rows.push((
            n,
            json!({
                "n": n,
                "id": id,
                "name": name,
                "job": job,
                "provider": rec.get("provider").and_then(|v| v.as_str()).unwrap_or(""),
                "model": rec.get("model").and_then(|v| v.as_str()).unwrap_or(""),
                "task": rec.get("task").and_then(|v| v.as_str()).unwrap_or(""),
                "owner": owner,
                "started_at": started,
                "updated_at": if updated_at > 0 { updated_at as i64 } else { started },
                "status": status,
                "exit": exit,
                "pid": pid,
                "log_bytes": log_bytes,
                "label": label,
            }),
        ));
    }
    rows.sort_by(|a, b| b.0.cmp(&a.0));
    Ok(rows.into_iter().map(|(_, value)| value).collect())
}

fn clip_chars(text: &str, limit: usize) -> String {
    if limit == 0 {
        return String::new();
    }
    let mut out: String = text.chars().take(limit).collect();
    if text.chars().count() > limit {
        out.push('…');
    }
    out
}

fn tail_chars(text: &str, limit: usize) -> (String, bool) {
    let total = text.chars().count();
    if total <= limit {
        return (text.to_string(), false);
    }
    let mut out: String = text.chars().skip(total - limit).collect();
    out.insert(0, '…');
    (out, true)
}

fn flush(buf: &mut String, lines: &mut Vec<String>) {
    let trimmed = buf.trim();
    if !trimmed.is_empty() {
        lines.push(trimmed.to_string());
    }
    buf.clear();
}

fn hint_of(args: Option<&Value>) -> String {
    let Some(args) = args else { return String::new() };
    for key in ["command", "path", "query", "pattern", "action"] {
        if let Some(text) = args.get(key).and_then(|v| v.as_str()) {
            let compressed = text.split_whitespace().collect::<Vec<_>>().join(" ");
            if !compressed.is_empty() {
                return clip_chars(&compressed, 90);
            }
        }
    }
    String::new()
}

// 账本（records）作为参数传进来，不在这里再读一遍：一次请求读两次同一份文件
// 除了浪费，还会在"两次读之间文件被改写"时给出前后不一致的两个答案。
fn locate_log(home: &Path, records: &[Value], key: &str) -> (Option<String>, PathBuf) {
    let jobs = home.join("jobs");
    let delegate = home.join("delegate");
    let mut job: Option<String> = None;
    for rec in records.iter().rev() {
        let same = ["id", "name", "job"].iter().any(|field| {
            rec.get(*field)
                .and_then(|v| v.as_str())
                .is_some_and(|value| value == key)
        });
        if same {
            job = rec
                .get("job")
                .and_then(|v| v.as_str())
                .filter(|value| !value.is_empty())
                .map(|value| value.to_string());
            break;
        }
    }
    if job.is_none() && key.starts_with("job-") && key.chars().skip(4).all(|c| c.is_ascii_digit()) {
        job = Some(key.to_string());
    }
    if let Some(job_ref) = job.as_deref() {
        let file = jobs.join(format!("{job_ref}.log"));
        if file.is_file() {
            return (job, file);
        }
    }
    if key.starts_with("job-") {
        let file = jobs.join(format!("{key}.log"));
        if file.is_file() {
            return (Some(key.to_string()), file);
        }
    }
    let legacy = delegate.join(format!("{key}.log"));
    if legacy.is_file() {
        return (job, legacy);
    }
    let fallback = job.clone().unwrap_or_else(|| key.to_string());
    (job, jobs.join(format!("{fallback}.log")))
}

/// 把一个子代理（id/name/job 任意一个当 key）的日志尾段渲染成可读文字。
/// 返回 { ok, id, job, log_bytes, readable, truncated, events, thinking }。
pub fn transcript(home: &str, key: &str, chars: usize) -> Result<Value> {
    if !safe(key) {
        bail!("子代理 id 不合法：{key}");
    }
    let home_path = Path::new(home);
    let limit = chars.clamp(500, 20_000);
    // 账本坏了要在找日志之前就报出来：否则"找不到日志"会把"账本读不出来"
    // 说成"没有这个子代理"，两个原因完全不同的故障又混成了一件。
    let records = read_index(home)?;
    let (job, log) = locate_log(home_path, &records, key);
    let size = std::fs::metadata(&log).map(|meta| meta.len()).unwrap_or(0);
    if !log.is_file() {
        bail!("找不到子代理「{key}」的日志（它不在 delegate/index.json 里，也不是 job 号）");
    }
    let raw = read_tail(&log.to_string_lossy(), TAIL_BYTES)
        .with_context(|| format!("读取日志尾段 {}", log.display()))?;

    let mut lines: Vec<String> = Vec::new();
    let mut buf = String::new();
    let mut events = 0usize;
    let mut thinking = 0usize;
    let mut tools = 0usize;
    let mut json_lines = 0usize;
    for line in raw.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('{') {
            continue;
        }
        json_lines += 1;
        if trimmed.contains("\"ev\":\"thinking\"") || trimmed.contains("\"ev\": \"thinking\"") {
            thinking += 1;
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(trimmed) else { continue };
        let Some(kind) = value.get("ev").and_then(|v| v.as_str()) else { continue };
        events += 1;
        match kind {
            "text" => {
                if let Some(delta) = value.get("delta").and_then(|v| v.as_str()) {
                    buf.push_str(delta);
                }
            }
            "tool.start" => {
                flush(&mut buf, &mut lines);
                tools += 1;
                let name = value.get("name").and_then(|v| v.as_str()).unwrap_or("?");
                let hint = hint_of(value.get("args"));
                if hint.is_empty() {
                    lines.push(format!("[工具] {name}"));
                } else {
                    lines.push(format!("[工具] {name}  {hint}"));
                }
            }
            "tool.end" => {
                if value.get("ok").and_then(|v| v.as_bool()) == Some(false) {
                    let ms = value.get("ms").and_then(|v| v.as_i64()).unwrap_or(0);
                    lines.push(format!("  └ 失败（{ms}ms）"));
                }
            }
            "error" => {
                flush(&mut buf, &mut lines);
                let message = value.get("message").and_then(|v| v.as_str()).unwrap_or("错误");
                lines.push(format!("[错误] {}", clip_chars(message, 600)));
            }
            "turn.end" => {
                flush(&mut buf, &mut lines);
                let steps = value.get("steps").and_then(|v| v.as_i64()).unwrap_or(0);
                let calls = value.get("tool_calls").and_then(|v| v.as_i64()).unwrap_or(0);
                lines.push(format!("── 一轮结束（{steps} 步 / {calls} 次工具）"));
            }
            "session.end" => {
                flush(&mut buf, &mut lines);
                lines.push("── 结束".to_string());
            }
            _ => {}
        }
    }
    flush(&mut buf, &mut lines);

    let mut body = if events == 0 {
        // 事件流（json_lines>0）但一条非 thinking 的事件也没有：说明子代理还在思考，
        // 还没有正文。以前这里落到"最后 80 行原文"——左栏灌的是 50 行
        // `{"ev":"thinking",…}` 的 JSON，而下面那句"只有思考"永远不成立（events 恒为 0）。
        // 只有"根本不是事件流"（plain text 日志）才该回原文行。
        if json_lines > 0 {
            if thinking > 0 {
                format!("（尾段只有思考 {thinking} 条，还没有正文）")
            } else {
                // 尾段里有 `{` 开头的行、一条都解不成事件：全是坏 JSON 或别的 JSON
                // 形状的噪声。说清楚"读了但没解出来"，而不是给一段空白让人以为跑挂了。
                format!("（尾段 {json_lines} 行 JSON 都解不成事件，可能日志写了一半或格式变了）")
            }
        } else if raw.trim().is_empty() && size > 0 {
            // 最后 1MB 里一个换行都没有（单行超长日志，比如一次把整段思考写成一行）：
            // read_tail 宁可回空串也不交半行，所以这里必须点明，否则界面/模型看到的
            // 是一条没有任何解释的空回答。
            format!(
                "（日志尾段 {:.1}MB 里没有完整的一行，读不出内容；整份 {:.1}MB）",
                TAIL_BYTES as f64 / 1048576.0,
                size as f64 / 1048576.0
            )
        } else {
            let all: Vec<&str> = raw.lines().filter(|line| !line.trim().is_empty()).collect();
            let start = all.len().saturating_sub(80);
            all[start..].join("\n")
        }
    } else {
        lines.join("\n")
    };
    if body.trim().is_empty() && thinking > 0 {
        body = format!("（尾段只有思考 {thinking} 条，还没有正文）");
    }
    let (readable, truncated) = tail_chars(&body, limit);
    Ok(json!({
        "ok": true,
        "id": key,
        "job": job.unwrap_or_default(),
        "log_bytes": size,
        "readable": readable,
        "truncated": truncated,
        "events": events,
        "tools": tools,
        "thinking": thinking,
        "json_lines": json_lines,
    }))
}
