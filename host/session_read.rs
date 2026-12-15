//! 读一个会话文件，只返回"界面要显示的那一段"。
//!
//! # 为什么要截断
//!
//! 服务器上的一条老会话有 225 条消息、20 MB —— 其中绝大部分是 base64 内联的截图。
//! 实测把它整份发给浏览器：**13.5 MB / 286 秒**（约 47 KB/s），而且传不完就被中断，
//! 前端拿到半截 JSON 自然白屏。表现就是"网站卡得要死"。
//!
//! 所以这里做两件事：
//!   1. 默认只回最近 `DEFAULT_TAIL` 条，并告诉调用方 `total` / `from` / `hasMore`；
//!   2. 把内联图片的 `url` 换成一个短的占位标记 —— 图还在磁盘上，只是不再随
//!      每次打开会话重传一遍。

use std::path::Path;

/// 默认返回最近多少条。够看清上下文，又不至于把手机拖死。
pub const DEFAULT_TAIL: usize = 40;

/// 内联图片换成占位符后留下的标记。
const OMITTED: &str = "data:;omitted";

/// What `/api/sessions/:id` answers with.
pub struct SessionRead {
    pub id: String,
    /// 这个会话一共有多少条消息（不是返回了几条）。
    pub total: usize,
    /// 返回的这一段从第几条开始（1 起；空会话是 0）。
    pub from: usize,
    pub messages: Vec<serde_json::Value>,
    /// 还有更早的没发。
    pub has_more: bool,
}

/// Read one session. `None` when the file does not exist.
///
/// `tail` 是要返回的最近条数：`None` 用 `DEFAULT_TAIL`，`0` 表示全要（给命令行/导出用）。
pub fn read(home: &str, id: &str, tail: Option<usize>) -> Option<SessionRead> {
    // An id is pasted into a path, so anything with a separator or a parent
    // reference is refused rather than normalised: `..%2f` decoded by the URL
    // layer would otherwise turn this into "read any file".
    if id.is_empty() || id.contains('/') || id.contains('\\') || id.contains("..") {
        return None;
    }

    let path = Path::new(home).join("sessions").join(format!("{id}.jsonl"));
    let body = std::fs::read_to_string(&path).ok()?;

    let mut messages = Vec::new();
    for line in body.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(mut record) = serde_json::from_str::<serde_json::Value>(line) else {
            // A malformed line is skipped rather than fatal: sessions written by
            // an older kernel may carry fields this build does not know, and one
            // bad line should not make the whole conversation unreadable.
            continue;
        };
        if record.get("role").and_then(|v| v.as_str()).is_none() {
            continue;
        }
        if let Some(kind) = record.get("type").and_then(|v| v.as_str()) {
            if kind != "message" {
                continue;
            }
        }
        if let Some(object) = record.as_object_mut() {
            object.remove("type");
        }
        drop_inline_images(&mut record);
        messages.push(record);
    }

    // 正在流式的那一条：内核每 ~400ms 把它写到 sessions/<id>/partial.json。
    //
    // 会话文件是"每一步结束"才追加的，所以不合并这个的话，切走再切回来（或刷新、
    // 换设备）就看不到正在输出的正文 —— 看着像"工作被终止"。写进文件是单一真相：
    // 任何客户端读到的都一样，不靠界面内存缓存。
    if let Ok(text) = std::fs::read_to_string(Path::new(home).join("sessions").join(id).join("partial.json")) {
        if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
            let body = value.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let thinking = value.get("thinking").and_then(|v| v.as_str()).unwrap_or("");
            // 只把"还没收尾 + 锁还在"的那份当 live 消息。
            //
            // partial.json 现在**留在磁盘上**（用户要"永久保留"）：收尾后 done=true，
            // 那时它只是记录，不能再合并进来 —— 否则每次读会话都会多一条重复消息。
            let done = value.get("done").and_then(|v| v.as_bool()).unwrap_or(false);
            let locked = Path::new(home).join("sessions").join(format!("{id}.lock")).exists();
            if !done && locked && (!body.is_empty() || !thinking.is_empty()) {
                let mut live = serde_json::Map::new();
                live.insert("id".to_string(), serde_json::Value::String("live".to_string()));
                live.insert("role".to_string(), serde_json::Value::String("assistant".to_string()));
                live.insert("content".to_string(), serde_json::Value::String(body.to_string()));
                if !thinking.is_empty() {
                    live.insert("reasoning".to_string(), serde_json::Value::String(thinking.to_string()));
                }
                live.insert("live".to_string(), serde_json::Value::Bool(true));
                messages.push(serde_json::Value::Object(live));
            }
        }
    }

    let total = messages.len();
    // 按**体积**取，不按条数。
    //
    // 按条数（之前是 40 条）会把一段 100 条的对话切成"只给你 40 条"——用户看到的是
    // "我的对话丢了一大半"。而真正该防的是体积：几十 MB 的内联截图。那些图已经被
    // 换成占位标记（见 drop_inline_images），所以现在一条消息通常只有几百字节。
    //
    // 规则：从最新往回取，直到累计字节到 BUDGET；至少给 MIN_MESSAGES 条。
    // `tail = Some(0)` 仍然表示"全要"（导出/命令行用）。
    const BUDGET: usize = 2_000_000;
    const MIN_MESSAGES: usize = 60;
    let want = match tail {
        Some(0) => total,
        Some(n) => n.min(total),
        None => {
            let mut taken = 0usize;
            let mut bytes = 0usize;
            while taken < total && (taken < MIN_MESSAGES || bytes < BUDGET) {
                let size = messages[total - 1 - taken].to_string().len();
                if taken >= MIN_MESSAGES && bytes + size > BUDGET {
                    break;
                }
                bytes += size;
                taken += 1;
            }
            taken
        }
    };
    let start = total.saturating_sub(want);
    let has_more = start > 0;
    let messages: Vec<serde_json::Value> = messages.into_iter().skip(start).collect();
    let from = if messages.is_empty() { 0 } else { start + 1 };

    Some(SessionRead {
        id: id.to_string(),
        total,
        from,
        messages,
        has_more,
    })
}

/// 把 base64 内联图片换成占位标记。
///
/// 只动看起来像内联数据的 `url`（`data:` 开头且很长）：真正的 http 链接留着，
/// 那是几字节的指针，不是负担。
fn drop_inline_images(record: &mut serde_json::Value) {
    let Some(images) = record.get_mut("images").and_then(|v| v.as_array_mut()) else {
        return;
    };
    for image in images {
        let Some(object) = image.as_object_mut() else { continue };
        if let Some(url) = object.get("url").and_then(|v| v.as_str()) {
            if url.starts_with("data:") && url.len() > 512 {
                object.insert("url".to_string(), serde_json::Value::String(OMITTED.to_string()));
                object.insert("omitted".to_string(), serde_json::Value::Bool(true));
            }
        }
    }
}

/// Serialise a read result. Hand-rolled rather than derived so the field order
/// stays stable for the interface that parses it.
pub fn to_json(read: &SessionRead) -> Vec<u8> {
    let body = serde_json::json!({
        "id": read.id,
        "total": read.total,
        "from": read.from,
        "has_more": read.has_more,
        "messages": read.messages,
    });
    serde_json::to_vec(&body).unwrap_or_else(|_| b"{}".to_vec())
}
