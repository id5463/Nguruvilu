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

/// 长凭据 token 的掩码：**读口**（`/api/log`、`/api/agents`、`/api/agents/log`）统一走它。
///
/// 为什么必须有：后台作业的日志和 `delegate/` 下的 `.task`/`index.json` 是子代理自己的
/// 运行痕迹 —— 命令行里的 `API_KEY=sk-…`、`Authorization: Bearer …` 会原样落进去
/// （审计实测：`/api/log?name=job-1.log` 一条 90 字节的响应里 `FAKEfake` 出现 4 次，
/// `/api/agents/log` 的 `readable` 4 次、`/api/agents` 的 `task` 2 次）。日志要给人看、
/// 给模型看，但真值一进浏览器就等于这把 key 作废，所以出口处一律抹成首尾各留 4 字。
///
/// 为什么**只按前缀白名单**匹配（`sk-` / `tvly-` / `user_` / `Bearer `）：通用
/// "长随机串"规则会把 base64 图片、sha256、长 hash、压缩数据全都误伤 —— 那些是
/// 正常内容，抹了就是把人看得懂的东西变成看不懂的东西。
///
/// 为什么还要看前一字节：`task-list-of-things-long-name` 这种普通长词里就藏着
/// `sk-`，按子串一匹配就会把一句正常的人话抹掉。真 key 在日志里总是跟在
/// `=` `:` `"` 空白 `,` 之后（不是字母数字），所以要求前缀前一字节不是
/// `[A-Za-z0-9_-.]`。
///
/// 掩码本身不能被二次匹配（`sk-ABCD…WXYZ` 里 `…` 不在字符集内，前缀后的连续串
/// 只剩 4 字 < 阈值）→ 这个函数**幂等**：读口里外各套一层不会越抹越长。
pub fn redact(text: &str) -> String {
    /// 掩码首尾各留几个字（看 `lua/cli/main.lua` 的 `has[path]`：`sub(1,3).."…"..sub(-4)`）。
    const LEAD: usize = 4;
    const TAIL: usize = 4;
    /// (前缀, 前缀后允许的字符集, 最少几个字符才算一把 key)
    const RULES: [(&str, u8, usize); 4] = [
        // OpenAI / DeepSeek / 各类 `sk-` 兼容 key
        ("sk-", 1, 20),
        // Tavily 的 search.apiKey
        ("tvly-", 1, 20),
        // `user_` 开头的长 id / token（40 位 base62）
        ("user_", 2, 40),
        // HTTP 头里的 bearer
        ("Bearer ", 3, 20),
    ];

    fn in_set(byte: u8, set: u8) -> bool {
        match set {
            1 => byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-',
            2 => byte.is_ascii_alphanumeric() || byte == b'_',
            _ => byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-' || byte == b'.',
        }
    }

    // 前缀前一字节不能是"词的一部分"，否则普通长词里的 `sk-` 会被当成 key。
    fn boundary(bytes: &[u8], at: usize) -> bool {
        if at == 0 {
            return true;
        }
        let prev = bytes[at - 1];
        !(prev.is_ascii_alphanumeric() || prev == b'_' || prev == b'-' || prev == b'.')
    }

    fn mask(run: &str) -> String {
        let head: String = run.chars().take(LEAD).collect();
        let tail: String = run
            .chars()
            .rev()
            .take(TAIL)
            .collect::<Vec<char>>()
            .into_iter()
            .rev()
            .collect();
        format!("{head}…{tail}")
    }

    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut copy_from = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        let mut hit: Option<(usize, usize)> = None;
        if bytes[i].is_ascii() && boundary(bytes, i) {
            let rest = &text[i..];
            for (prefix, set, min) in RULES {
                if !rest.starts_with(prefix) {
                    continue;
                }
                let start = i + prefix.len();
                let mut end = start;
                while end < bytes.len() && in_set(bytes[end], set) {
                    end += 1;
                }
                if end - start >= min {
                    hit = Some((start, end));
                }
                break;
            }
        }
        match hit {
            Some((start, end)) => {
                out.push_str(&text[copy_from..start]);
                out.push_str(&mask(&text[start..end]));
                i = end;
                copy_from = end;
            }
            // 逐字符前进：按字节走会停在多字节字符中间，`text[i..]` 直接 panic。
            None => {
                i += text[i..].chars().next().map_or(1, |c| c.len_utf8());
            }
        }
    }
    out.push_str(&text[copy_from..]);
    out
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
                "task": redact(rec.get("task").and_then(|v| v.as_str()).unwrap_or("")),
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
    // 先抹再切（不是切完再抹）：`tail_chars` 从前面砍，砍在 token 中间会留下一个
    // 不到阈值（<20 字）的残段 —— 那是真 key 的前半截，照样不能出这个进程。真的
    // 先抹掉再切，切到的只是掩码（`sk-ABCD…WXYZ`）。redact 幂等，多套一层无害。
    let (readable, truncated) = tail_chars(&redact(&body), limit);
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

#[cfg(test)]
mod tests {
    use super::redact;

    /// 四种前缀都抹成"首尾各留 4 字 + …"，且响应里再也找不回完整真值。
    #[test]
    fn masks_every_whitelisted_prefix() {
        let key = "sk-FAKEfakeFAKEfake1234567890";
        let out = redact(&format!("API_KEY={key}\n"));
        assert_eq!(out, "API_KEY=sk-FAKE…7890\n");
        assert!(!out.contains("FAKEfake"), "真值不该留下：{out}");

        let tvly = "tvly-FAKEfakeFAKEfake1234567890";
        assert_eq!(redact(&format!("{{\"search\":\"{tvly}\"}}")), "{\"search\":\"tvly-FAKE…7890\"}");

        // `user_` 是 40 位 base62：39 位不认（阈值没到）、40 位认。
        let user = "user_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmn";
        assert_eq!(user.len(), 45);
        assert_eq!(redact(&format!("id={user}")), "id=user_ABCD…klmn");
        let short = "user_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklm";
        assert_eq!(redact(short), short, "39 位不该被抹");

        let bear = "Bearer abcdefghijklmnopqrstuvwxyz0123456789";
        assert_eq!(redact(&format!("Authorization: {bear}")), "Authorization: Bearer abcd…6789");
    }

    /// 白名单之外的普通长串一字不动：base64 图片、sha256、路径、中文正文。
    #[test]
    fn leaves_non_secrets_alone() {
        let b64 = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAABmJLR0QA/wD/AP+gvaeTAAAA";
        let text = format!("{b64}\nsha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n");
        assert_eq!(redact(&text), text, "base64 / hash 不该被当 key");
        // 前缀前一字节是字母数字 → 那只是一个普通长词里的 `sk-`。
        assert_eq!(redact("task-list-of-things-long-name"), "task-list-of-things-long-name");
        // 中文正文里本来就有的 `sk-` 也要原样留着（阈值没到）。
        assert_eq!(redact("把 sk-settings 这个键改一下"), "把 sk-settings 这个键改一下");
        // 多字节字符不能把扫描切在中间（原本按字节走会 panic）。
        let mixed = "中文一二三 sk-FAKEfakeFAKEfake1234567890 结尾";
        assert_eq!(redact(mixed), "中文一二三 sk-FAKE…7890 结尾");
    }

    /// 幂等：读口可能里外各套一层（http.rs 的 /api/log 与 agents::transcript）。
    #[test]
    fn is_idempotent() {
        let once = redact("key=sk-FAKEfakeFAKEfake1234567890&b=Bearer abcdefghijklmnopqrstuvwxyz0123456789");
        assert_eq!(redact(&once), once);
    }
}
