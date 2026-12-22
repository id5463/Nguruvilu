//! 读一个会话文件，只返回"界面要显示的那一段"。
//!
//! # 为什么要截断
//!
//! 服务器上的一条老会话有 225 条消息、20 MB —— 其中绝大部分是 base64 内联的截图。
//! 实测把它整份发给浏览器：**13.5 MB / 286 秒**（约 47 KB/s），而且传不完就被中断，
//! 前端拿到半截 JSON 自然白屏。表现就是"网站卡得要死"。
//!
//! 所以这里做两件事：
//!   1. 默认只回最近一段，并告诉调用方 `total` / `from` / `has_more`；
//!   2. 把内联图片的 `url` 换成一个短的占位标记 —— 图还在磁盘上，只是不再随
//!      每次打开会话重传一遍。
//!
//! # 为什么不每次重读整份
//!
//! 以前这里每次请求都 `read_to_string` + 逐行 `serde_json::from_str`：打开一个 2.9 MB /
//! 1670 条的老会话，实测每次请求烧掉 ~180 ms CPU（`/api/version` 只花 10 ms，那 170 ms
//! 全是这个函数的）。而文件是 append-only 的（AGENTS.md 第 8 条），所以"上次扫到哪儿"
//! 是可以滚动的 —— 这里把**扫描结果**（消息行偏移 + 已收尾的 turn）按文件缓存，
//! 之后每次请求只解析要返回的那几行。`?tail=5` 从 95 ms 掉到个位数毫秒（实测）。
//!
//! 缓存按"文件长度 + 最后写的时刻"判版本；文件被换过（不是追加）时用文件头 4 KB 的
//! 指纹兜住 —— 指纹对不上就整份重扫，不会把新文件接着旧文件的偏移往下读。
//!
//! # 正在流式的那一段（事件驱动）
//!
//! 助手消息要等"这一步结束"才追加进 jsonl，正在吐的正文如果只活在内存里，切走再
//! 切回来（或刷新）就看着像空白。所以 `agent.loop` 在 delta 上每攒够 ~400 字把
//! `{turn, text, thinking}` **覆盖写**进 `sessions/<id>.partial`（不是 append：长
//! 答案会把 jsonl 撑成 O(n²)）。这里读到它就补一条 `streaming:true` 的 assistant
//! 消息；同一 `turn` 的最终消息一到（带 `turn` 字段）草稿就作废。

use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

/// 默认返回最近多少条。够看清上下文，又不至于把手机拖死。
///
/// 注意：`tail = None` 时真正生效的是下面的体积预算（[`BUDGET`]），这个常量只是
/// "一个够用的参考值"，被 `?tail=` 显式调用方与文档引用。
pub const DEFAULT_TAIL: usize = 40;

/// 内联图片换成占位符后留下的标记。
const OMITTED: &str = "data:;omitted";

/// 一次回应里最多带多少字节的消息正文（不含骨架）。
const BUDGET: usize = 2_000_000;

/// 至少回这么多条，哪怕它超预算（保证短会话不显示成"只有 3 条"）。
const MIN_MESSAGES: usize = 60;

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

/// 一份文件扫到哪儿了。
///
/// 只在"同一个文件被追加"时往前推进（见 [`advance`]）—— 会话文件是 append-only 的，
/// 这是那份契约在这一层的用法。
struct Scan {
    /// 文件长度（扫到这里）。变长 = 追加，变短 = 重写，得重扫。
    file_len: u64,
    /// 最后一次写的时刻（Unix 秒）。和长度一起当版本号。
    mtime: u64,
    /// 文件头 4 KB 的指纹：长度没变但内容被换过时靠它认出来。
    prefix: u64,
    /// 已经消费掉的完整行的字节数（最后那半行留到下次）
    scanned: u64,
    /// 每条消息行在文件里的起始偏移，按文件顺序。
    offsets: Vec<u64>,
    /// 已经收尾的 turn（最终 assistant 消息带 `turn` 字段，见 [`message_at`]）。
    finished: HashSet<String>,
}

/// 文件头指纹用多少字节。4 KB 够长（header 行通常有几百字节，含 id/model/时间），
/// 又短到一次请求读它几乎不花钱。
const PREFIX_PROBE: usize = 4 * 1024;

/// 缓存多少份文件。一个 home 下有几百个会话，全留会常驻几十 MB 的偏移表；
/// 8 份覆盖"正在翻/正在跑的那几个"，其余每次重扫一遍也只是一次 IO。
const MAX_CACHED: usize = 8;

fn cache() -> &'static Mutex<HashMap<PathBuf, Scan>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Scan>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn hash(bytes: &[u8]) -> u64 {
    // FNV-1a：和 host.fs.hash 同一个用法（变更键，不是安全摘要）。
    let mut state: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        state ^= u64::from(*byte);
        state = state.wrapping_mul(0x0000_0100_0000_01b3);
    }
    state
}

/// 读文件头的前 `PREFIX_PROBE` 字节，算指纹。
fn prefix_of(path: &Path) -> Option<u64> {
    let mut file = std::fs::File::open(path).ok()?;
    let mut bytes = vec![0u8; PREFIX_PROBE];
    let mut filled = 0usize;
    // 一次 `read` 未必读满（短读是常态）：循环到读满、或者读到 EOF。
    while filled < bytes.len() {
        match file.read(&mut bytes[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(_) => break,
        }
    }
    bytes.truncate(filled);
    Some(hash(&bytes))
}

/// 一条 jsonl 行解码成"消息 + 它的 turn"。
///
/// `None` = 不是消息（header / stats / prune 之类，或者坏行）。坏行跳过而不是整份
/// 失败：老内核写下的会话可能带这个 build 不认识的字段，一行坏不该让整段对话读不了。
fn message_of(line: &str) -> Option<(serde_json::Value, Option<String>)> {
    let mut record: serde_json::Value = serde_json::from_str(line).ok()?;
    if record.get("role").and_then(|v| v.as_str()).is_none() {
        return None;
    }
    if let Some(kind) = record.get("type").and_then(|v| v.as_str()) {
        if kind != "message" {
            return None;
        }
    }
    let mut turn = None;
    if let Some(object) = record.as_object_mut() {
        object.remove("type");
        if let Some(value) = object.remove("turn") {
            if let Some(text) = value.as_str() {
                turn = Some(text.to_string());
            }
        }
    }
    Some((record, turn))
}

/// 从 `scan.scanned` 往前再扫一遍，把新追加的完整行吃进来。
///
/// 只消费到最后一个换行为止：最后那半行（写者正在 append）留到下次 —— 在这里解析它
/// 会得到一条坏行，而且下次就再也读不到它的后半截了（[`Scan::scanned`] 已经越过它）。
fn advance(path: &Path, scan: &mut Scan) -> std::io::Result<()> {
    let mut file = std::fs::File::open(path)?;
    file.seek(SeekFrom::Start(scan.scanned))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
        // 一行都还没有（或者只有半行）：什么都不消费，下次还是从这里读。
        return Ok(());
    };
    let consumed = &bytes[..=last_newline];
    let base = scan.scanned;
    let mut start = 0usize;
    for index in 0..consumed.len() {
        if consumed[index] != b'\n' {
            continue;
        }
        let mut line = &consumed[start..index];
        if line.last() == Some(&b'\r') {
            line = &line[..line.len() - 1];
        }
        // 非法 UTF-8 的行跳过（老行为是整份读不出来 → 404；一行坏让整个对话读不了
        // 比跳过它更糟）。
        if let Ok(text) = std::str::from_utf8(line) {
            let text = text.trim();
            if !text.is_empty() {
                if let Some((_, turn)) = message_of(text) {
                    scan.offsets.push(base + start as u64);
                    if let Some(turn) = turn {
                        scan.finished.insert(turn);
                    }
                }
            }
        }
        start = index + 1;
    }
    scan.scanned = base + consumed.len() as u64;
    Ok(())
}

/// 把缓存里的那份推进到"这个文件现在的样子"。
///
/// 三条路：版本号一样 → 什么都不做（0 IO）；只是变长 → 从上次的地方接着读；
/// 别的（变短、指纹变了）→ 整份重扫。
fn scan_of(path: &Path, file_len: u64, mtime: u64) -> Option<Scan> {
    let prefix = prefix_of(path)?;
    let mut map = cache().lock().unwrap_or_else(|p| p.into_inner());
    let reuse = match map.get(path) {
        Some(scan) if scan.file_len == file_len && scan.mtime == mtime && scan.prefix == prefix => {
            return Some(Scan {
                file_len: scan.file_len,
                mtime: scan.mtime,
                prefix: scan.prefix,
                scanned: scan.scanned,
                offsets: scan.offsets.clone(),
                finished: scan.finished.clone(),
            });
        }
        Some(scan) if scan.prefix == prefix && scan.scanned <= file_len => {
            Some(Scan {
                file_len: scan.file_len,
                mtime: scan.mtime,
                prefix: scan.prefix,
                scanned: scan.scanned,
                offsets: scan.offsets.clone(),
                finished: scan.finished.clone(),
            })
        }
        _ => None,
    };
    let mut scan = reuse.unwrap_or(Scan {
        file_len,
        mtime,
        prefix,
        scanned: 0,
        offsets: Vec::new(),
        finished: HashSet::new(),
    });
    let _ = advance(path, &mut scan);
    scan.file_len = file_len;
    scan.mtime = mtime;
    scan.prefix = prefix;
    if map.len() >= MAX_CACHED && !map.contains_key(path) {
        map.clear();
    }
    map.insert(path.to_path_buf(), Scan {
        file_len: scan.file_len,
        mtime: scan.mtime,
        prefix: scan.prefix,
        scanned: scan.scanned,
        offsets: scan.offsets.clone(),
        finished: scan.finished.clone(),
    });
    Some(scan)
}

/// 把第 `index` 条消息行读出来（局部读：seek 到偏移，只读这一行）。
fn message_at(path: &Path, offset: u64) -> Option<serde_json::Value> {
    let mut file = std::fs::File::open(path).ok()?;
    file.seek(SeekFrom::Start(offset)).ok()?;
    // 一条消息行最多几 MB（带内联截图的老记录）—— 读到 8 MB 还没换行就放弃这一行。
    let mut buf = vec![0u8; 64 * 1024];
    let mut line: Vec<u8> = Vec::new();
    loop {
        let read = file.read(&mut buf).ok()?;
        if read == 0 {
            break;
        }
        if let Some(at) = buf[..read].iter().position(|byte| *byte == b'\n') {
            line.extend_from_slice(&buf[..at]);
            break;
        }
        line.extend_from_slice(&buf[..read]);
        if line.len() > 8 * 1024 * 1024 {
            return None;
        }
    }
    let text = std::str::from_utf8(&line).ok()?;
    let text = text.trim_end_matches('\r').trim();
    let (mut record, _) = message_of(text)?;
    drop_inline_images(&mut record);
    Some(record)
}

/// `.running` 标记还"活着"吗。
///
/// 上一版只看文件在不在 —— 而 `session.end` 才删它，进程被硬杀（或 OOM、Ctrl+C 掉
/// 的那一份）就留下一个永远存在的标记，界面于是幽灵似的挂着一条 `streaming:true`。
/// `session/list.lua` 早就在用 pid 判死了（`host.proc.alive`），这里现在跟它一致。
fn running(home: &str, id: &str) -> bool {
    let path = Path::new(home).join("sessions").join(format!("{id}.running"));
    let Ok(text) = std::fs::read_to_string(&path) else {
        return false;
    };
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
        if let Some(pid) = value.get("pid").and_then(|v| v.as_u64()) {
            if !crate::proc::alive(pid as u32) {
                // 进程没了：标记是残迹，删掉它（本地自己清理，别让下一个读者再判一遍）。
                let _ = std::fs::remove_file(&path);
                return false;
            }
        }
    }
    true
}

/// Read one session. `None` when the file does not exist.
///
/// `tail` 是要返回的最近条数：`None` 按体积预算取，`0` 表示全要（给命令行/导出用）。
pub fn read(home: &str, id: &str, tail: Option<usize>) -> Option<SessionRead> {
    // An id is pasted into a path, so anything with a separator or a parent
    // reference is refused rather than normalised: `..%2f` decoded by the URL
    // layer would otherwise turn this into "read any file".
    if id.is_empty() || id.contains('/') || id.contains('\\') || id.contains("..") {
        return None;
    }

    let path = Path::new(home).join("sessions").join(format!("{id}.jsonl"));
    let meta = std::fs::metadata(&path).ok()?;
    let file_len = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|since| since.as_secs())
        .unwrap_or(0);
    let scan = scan_of(&path, file_len, mtime)?;

    // 流式草稿：正在吐的正文（见文件头注释）。它在逻辑上排在**所有落盘消息之后**，
    // `total` 也把它算进去（老行为；界面靠 total/from 算"还差几条没拿"）。
    let mut draft: Option<serde_json::Value> = None;
    let partial_path = Path::new(home).join("sessions").join(format!("{id}.partial"));
    if let Ok(text) = std::fs::read_to_string(&partial_path) {
        if let Ok(partial) = serde_json::from_str::<serde_json::Value>(&text) {
            let turn = partial.get("turn").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let said = partial.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let thinking = partial
                .get("thinking")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !turn.is_empty() && !scan.finished.contains(&turn) && !(said.is_empty() && thinking.is_empty())
            {
                // 只在"回合真的在跑"时才认这份草稿：.running 是 session.start 写的、
                // session.end 才删；草稿也只在这个窗口里写。没有标记却有草稿 = 那一轮
                // 是被硬杀/中断留下的残迹 —— 不认它。否则界面上会幽灵似的挂着一条
                // streaming 消息（以前靠"10 分钟内还算"兜，那 10 分钟里看起来就是卡在流式）。
                if running(home, id) {
                    let mut message = serde_json::json!({
                        "role": "assistant",
                        "content": said,
                        "id": turn,
                        "streaming": true,
                    });
                    if !thinking.is_empty() {
                        if let Some(object) = message.as_object_mut() {
                            // 键叫 `reasoning` 不是 `thinking`：落盘的最终消息（message.lua:171）
                            // 与界面从历史还原思考（App.tsx:200）读的都是 `reasoning`；草稿这里
                            // 以前写 `thinking`，于是"重新打开正在流的会话"会丢掉整个思考块。
                            object.insert("reasoning".to_string(), serde_json::Value::String(thinking));
                        }
                    }
                    draft = Some(message);
                }
            }
        }
    }

    let real_total = scan.offsets.len();
    let total = real_total + usize::from(draft.is_some());

    /// 第 `index` 条（0 起）的正文。真消息按偏移局部读盘；草稿在最后一条。
    fn value_at(
        path: &Path,
        scan: &Scan,
        draft: &Option<serde_json::Value>,
        index: usize,
    ) -> Option<serde_json::Value> {
        if index < scan.offsets.len() {
            message_at(path, scan.offsets[index])
        } else {
            draft.clone()
        }
    }

    // 按**体积**从最新往回取，不按条数。
    //
    // 按条数（曾经是 40 条）会把一段 100 条的对话切成"只给你 40 条"——用户看到的是
    // "我的对话丢了一大半"。而真正该防的是体积：几十 MB 的内联截图。那些图已经被
    // 换成占位标记（见 drop_inline_images），所以现在一条消息通常只有几百字节。
    //
    // 规则：从最新往回取，直到累计字节到 BUDGET；至少给 MIN_MESSAGES 条。
    // `tail = Some(0)` 仍然表示"全要"（导出/命令行用）。
    let mut picked: Vec<serde_json::Value> = Vec::new();
    let mut bytes = 0usize;
    let mut index = total;
    while index > 0 {
        let take = match tail {
            Some(0) => true,
            Some(n) => picked.len() < n,
            None => picked.len() < MIN_MESSAGES || bytes < BUDGET,
        };
        if !take {
            break;
        }
        let Some(value) = value_at(&path, &scan, &draft, index - 1) else {
            // 这一行读不出来（文件在请求期间被改写/截断）：后面的更早行也不可靠，停。
            break;
        };
        let size = value.to_string().len();
        if tail.is_none() && picked.len() >= MIN_MESSAGES && bytes + size > BUDGET {
            break;
        }
        bytes += size;
        picked.push(value);
        index -= 1;
    }
    picked.reverse();

    let taken = picked.len();
    let start = total.saturating_sub(taken);
    let has_more = start > 0;
    let from = if picked.is_empty() { 0 } else { start + 1 };

    Some(SessionRead {
        id: id.to_string(),
        total,
        from,
        messages: picked,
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
