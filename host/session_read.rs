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
//! 再往上一层还有一份**回应字节**的缓存（[`reply`]）：同一条会话连着看五次是最常见
//! 的动作（切换、刷新、两台设备），第 2–5 次只比一次版本号（会话文件 + `.partial` +
//! `.running` 的 len/mtime）。扫描本身也用字节判据（[`looks_like_message`]）而不是
//! 逐行 `serde_json` —— 冷启动第一次读也不该解析那 18.8 MB。
//!
//! 单条太大的消息（> [`MAX_MESSAGE`]）只读头尾两段窗口（[`big_message_at`]），中间
//! 换成一句说明：收窄只省"回出去的字节"，不省"读盘与解析"。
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

/// 默认读（不带 `?tail=`）最想回的条数：界面那一栏的"最近一段"。
///
/// # 为什么还是 60（上一版的问题不在这个数）
///
/// 上一版把这个下限和体积预算用 `||` 写在一起（`picked.len() < MIN_MESSAGES ||
/// bytes < BUDGET`）—— 60 条以内永远不看体积，而长会话尾部 60 条里正好塞着 7 条
/// 1.5 MB 的 tool 回显，于是两条规则一起给出 **11.2 MB**（§3 复现的那份响应）。
/// 错的不是"至少 60 条"，是**短路**。
///
/// 现在体积断点逐条生效（循环里每一条都算一遍），下限只决定"最多回多少条"：
/// 一条 60 字节的短消息 60 条才 4 KB，一条 1.5 MB 的 tool 回显收窄后 8 KB —— 60 条
/// 装得下，所以默认读就是 60 条；装不下（真有 60 条各带几 MB 的）就在体积到点时停。
/// 至少留一条：空的 `messages` 会让界面看着像"这条对话没了"。
const MIN_MESSAGES: usize = 60;

/// 一条消息在盘上超过这么多字节就收窄（`?tail=0` 的整份导出不受它约束）。
///
/// # 为什么要有这一条
///
/// "至少回 MIN_MESSAGES 条"与"整份回应 ≤ 2 MB"这两个规则以前是打架的：尾部 60 条里
/// 塞着 7 条 1.5 MB 的 tool 回显时，两条规则一起给出 11.2 MB（实测）——`?tail=20`
/// 也只按条数取，20 条照样是 11.2 MB。头尾各留几 KB 已经够看清"这是什么、到哪儿断了"，
/// 中间那几 MB 只有整份导出才需要（指针写在说明里，见 [`clip_message`]）。
const MAX_MESSAGE: usize = 256 * 1024;

/// 收窄时长字符串保留的头/尾字节。按字符边界切（切进多字节序列会留下半个汉字，
/// 而半个汉字进了 JSON 就是乱码）。
const CLIP_HEAD: usize = 6 * 1024;
const CLIP_TAIL: usize = 2 * 1024;

/// 回应字节的缓存：一份回应超过这么大就不进缓存（`?tail=0` 的 20 MB 导出不该常驻）。
/// 3 MB 盖得住 [`CEILING`]（2.25 MB + 一条收窄过的消息），否则"默认读"永远进不了缓存，
/// §3 那条"第 2–5 次 ≤ 20 毫秒"就落不了地。
const REPLY_MAX_BYTES: usize = 3 * 1024 * 1024;

/// 缓存几份回应。4 份 × 最多 3 MB ≈ 12 MB 上限；一次翻看通常是同一个会话的默认 /
/// `tail=20` / `tail=0`（最后那个太大不进缓存）几个请求。
const REPLY_MAX_ENTRIES: usize = 4;

/// `.running` 标记（以及草稿、会话文件）多久没有任何写入就不再当真。
///
/// 和 `lua/session/list.lua` 的 `STALE_SECS` 同一条规则、同一个数：pid 会被系统复用，
/// 只问 `proc::alive(pid)` 分不出"还是那个进程"和"pid 被别的进程拿到了"。真在跑的
/// 回合每一步都在往 jsonl 或 .partial 里写东西，6 小时没有一次写入不可能是真的在跑。
const STALE_SECS: u64 = 6 * 3600;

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

/// 默认读时"从盘上真的读进来"的字节预算（`?tail=0` 与显式 `?tail=n` 不看它）。
///
/// # 为什么除了回应的字节还要有它
///
/// 只看"回出去的字节"是不够的：一条 1.5 MB 的 tool 回显收窄之后只出去 9 KB，可为了
/// 收窄它，我们还得把那一行从盘上读进来、解析成 JSON。实测长会话尾部 60 条里塞着
/// 7 条 1.5 MB 的行，"至少 MIN_MESSAGES 条"这一条规则本身就要吃掉 11 MB 的读盘 +
/// 解析 —— 那正是 §3 判据里"不解析 18.8 MB"要防的事。给了读预算，默认读就会在
/// "已经读了不少、条数下限也够了"时停下，把剩下的留给显式的 `?tail=n` / `?tail=0`。
const READ_BUDGET: usize = 4 * 1024 * 1024;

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
    /// 每条消息行的**精确字节数**（含行尾换行），和 `offsets` 一一对应。
    ///
    /// 为什么要单独记：以前靠"下一条消息的偏移减这一条"估行长，但两条消息之间
    /// 可能夹着 `type: prune` 之类的非消息行 —— 那头差比真实行长更大，拿它去窗口读
    /// 就会多读到下一行的内容（拼出来解析不了或截错段）。行长在扫描时本来就已经
    /// 算出来了（我们正在切行），存下来是零成本的。
    lengths: Vec<u64>,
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

/// 一行是不是消息：看字节，不看 JSON。
///
/// # 为什么不全量 `serde_json::from_str`
///
/// 冷启动第一次读要扫完整个文件（长会话 18.8 MB / 1010 行）。上一版对每一行都做一次
/// `serde_json::from_str` —— 那是 18.8 MB 的解析，§3 判据"默认读 ≤ 0.10 s、不许解析
/// 18.8 MB"直接被它废掉（一次请求 0.25–0.30 s，且每次都在扫）。判断本身只需要
/// "有 `role`"+"`type` 是 `message`"，其余 8 MB 是正文，不解析它也能答。
///
/// 判据和 `lua/session/list.lua` 的 `is_message_line` 是同一条（那份也是字节查）：
/// 两边必须一致，否则列表的条数和 `/api/sessions/<id>` 的 `total` 会对不上。
fn looks_like_message(line: &str) -> bool {
    // 不看 JSON，只看字节：找一个顶层 `"type"` 的值是不是 `"message"`。
    //
    // 三条踩过的坑，决定它长得像现在这样：
    //   * `role` 不在行首 —— 内核写会话走 serde_json（键按字母序），`content` 排在
    //     `role` 前面，实测 5490 条消息里有 1130 条的 `role` 在 2 KB 之外。只看行首
    //     2 KB 会把它们判成"不是消息"，`total` 就少了一大截。
    //   * `"type"` 会出现好几次 —— `content` 里的分片自己带着 `"type":"text"` /
    //     `"type":"image_url"`（实测 `long-20mb` 那条 200 KB 的图就是这样）。所以
    //     要扫**所有** `"type"`，看到 `"message"` 才算；只看到一个 `"text"` 不算。
    //   * 老文件没有 `type` 键 —— 那时退回"有 `role` 就算"（和 `message_of` 的
    //     兜底同一条；v1 会话确实没这个键）。
    let mut saw_type = false;
    let mut from = 0usize;
    while let Some(at) = line[from..].find("\"type\"") {
        let pos = from + at;
        from = pos + 6;
        let rest = line[from..].trim_start();
        let Some(rest) = rest.strip_prefix(':') else { continue };
        let rest = rest.trim_start();
        saw_type = true;
        if rest.starts_with("\"message\"") {
            return true;
        }
    }
    if saw_type {
        return false;
    }
    line.contains("\"role\"")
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
            if !text.is_empty() && looks_like_message(text) {
                scan.offsets.push(base + start as u64);
                // 这一行在文件里的字节数（含行尾那个换行；偏移按文件原样算）。
                scan.lengths.push((index - start + 1) as u64);
                // `turn` 是"这一轮的最终消息"，只有带它的行才作废草稿。它也在行尾
                // （serde_json 按字母序，`turn` 排在最后），所以从行尾找；找到就记下。
                // 大行的多数（tool 回显）根本没有 turn，不必为它解析 8 MB 的正文。
                if let Some(turn) = turn_of(text) {
                    scan.finished.insert(turn);
                }
            }
        }
        start = index + 1;
    }
    scan.scanned = base + consumed.len() as u64;
    Ok(())
}

/// 一行里带 `turn` 字段的值（没有就是 None）。
///
/// 只看行尾 8 KB：`turn` 的键按字母序排在 `type` 前面（也就是几乎最后），而
/// `turn` 的值是 `p<时间>-<随机>`（几十字节）—— 只要有，它一定在这个尾窗里。
/// 尾窗里没有就说没有：一条 8 MB 的 tool 回显不该为了"它有没有 turn"被整行解析
/// 或整行扫一遍（`str::contains` 跑 8 MB 也是一次 8 MB 的读取量）。
fn turn_of(line: &str) -> Option<String> {
    const TAIL: usize = 8 * 1024;
    let from = line.len().saturating_sub(TAIL);
    let mut at = from;
    while at < line.len() && !line.is_char_boundary(at) {
        at += 1;
    }
    if let Some(found) = turn_in(&line[at..]) {
        return Some(found);
    }
    // 小行（整个都在尾窗里）里解析失败可能是转义之类：退一步用 JSON 解析。
    // 大行不解析 —— 见上面的理由。
    if line.len() <= TAIL {
        return serde_json::from_str::<serde_json::Value>(line)
            .ok()
            .and_then(|value| value.get("turn").and_then(|v| v.as_str()).map(str::to_string));
    }
    None
}

/// 在一段（行尾的）文本里找 `"turn":"<值>"`。
fn turn_in(text: &str) -> Option<String> {
    let at = text.find("\"turn\"")?;
    let after = text[at + 6..].trim_start();
    let after = after.strip_prefix(':')?.trim_start();
    let after = after.strip_prefix('"')?;
    // 值里不该有引号/反斜线（是本内核生成的 id），遇到就放弃（宁可退回解析）。
    let mut end = 0usize;
    for byte in after.bytes() {
        if byte == b'"' {
            return Some(after[..end].to_string());
        }
        if byte == b'\\' {
            return None;
        }
        end += 1;
    }
    None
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
                lengths: scan.lengths.clone(),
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
                lengths: scan.lengths.clone(),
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
        lengths: Vec::new(),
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
        lengths: scan.lengths.clone(),
        finished: scan.finished.clone(),
    });
    Some(scan)
}

/// 一小段字节窗口。
///
/// # 为什么复用同一个文件句柄
///
/// 默认读要取 40 条消息，每条都要 seek 到自己的偏移再读。以前每条都 `File::open`
/// 一次（40 次 open + 40 次 close），在 Windows/HDD 上那是实打实的开销 —— 复用
/// 一个句柄，seek 就是纯内存操作。
fn read_window(file: &mut std::fs::File, from: u64, len: usize) -> Option<Vec<u8>> {
    file.seek(SeekFrom::Start(from)).ok()?;
    let mut buf = vec![0u8; len];
    let mut got = 0usize;
    while got < len {
        match file.read(&mut buf[got..]) {
            Ok(0) => break,
            Ok(n) => got += n,
            Err(_) => return None,
        }
    }
    buf.truncate(got);
    Some(buf)
}

/// 一段字节里，"能当 UTF-8 用的前缀"。
fn valid_prefix(bytes: &[u8]) -> &str {
    match std::str::from_utf8(bytes) {
        Ok(text) => text,
        Err(error) => std::str::from_utf8(&bytes[..error.valid_up_to()]).unwrap_or(""),
    }
}

/// 把头的切点退到"可以接一段说明"的位置。
///
/// 三种会把它拼坏的切法要退：
///   * 切在多字节 UTF-8 的中间（半个汉字进 JSON 就是乱码）；
///   * 切在转义序列中间（`\` 后面什么都没有，或者 `\u00` 少了十六进制位）；
///   * 切出来的不是合法 UTF-8（同一个理由）。
fn head_cut(bytes: &[u8]) -> &str {
    let text = valid_prefix(bytes);
    let raw = text.as_bytes();
    if let Some(at) = raw.iter().rposition(|byte| *byte == b'\\') {
        // 这个反斜线前面连着几个？偶数 = 它自己开一个新的转义序列。
        let mut run = 0usize;
        let mut index = at;
        while index > 0 && raw[index - 1] == b'\\' {
            run += 1;
            index -= 1;
        }
        if run % 2 == 0 {
            let rest = &text[at + 1..];
            let complete = match rest.as_bytes().first() {
                None => false,
                Some(b'u') => {
                    rest.len() >= 5 && rest.as_bytes()[1..5].iter().all(|c| c.is_ascii_hexdigit())
                }
                Some(c) => b"\\\"/bfnrt".contains(c),
            };
            if !complete {
                return &text[..at];
            }
        }
    }
    text
}

/// 把尾的切点推到"不是从半个字符/半个转义开始"的位置。
///
/// `lead` 是窗口前面多读的 64 字节（算转义的奇偶要用到它）。
fn tail_cut<'a>(lead: &[u8], bytes: &'a [u8]) -> &'a str {
    // 开头的继续字节（10xxxxxx）说明从字符中间切进来了。
    let mut start = 0usize;
    while start < bytes.len() && (bytes[start] & 0xC0) == 0x80 {
        start += 1;
    }
    // 落在转义序列中间（窗口前一个字节是奇数个反斜线）→ 再让开一个字符。
    let mut slashes = 0usize;
    let mut index = lead.len();
    while index > 0 && lead[index - 1] == b'\\' {
        slashes += 1;
        index -= 1;
    }
    if slashes % 2 == 1 {
        while start < bytes.len() && (bytes[start] & 0xC0) == 0x80 {
            start += 1;
        }
        if start < bytes.len() {
            start += 1;
        }
        while start < bytes.len() && (bytes[start] & 0xC0) == 0x80 {
            start += 1;
        }
    }
    valid_prefix(&bytes[start..])
}

/// 一条**很大**的行：只读头尾两段窗口，中间换成一句说明。
///
/// # 为什么不整行读再收窄
///
/// §3 的判据是"默认读 ≤ 0.10 s，不许解析 18.8 MB"。长会话尾部 7 条 1.5 MB 的 tool
/// 回显 + 1 条 8 MB 的：整行读进来就是 11 MB 的 IO 加 11 MB 的 JSON 解析，而收窄只
/// 省**回出去**的字节，不省读盘和解析。所以这里只 seek 两次：头 [`CLIP_HEAD`] + 尾
/// [`CLIP_TAIL`]（实测 60 次窗口读 4.6 ms，整行读 60 条要 107 ms）。
///
/// 拼出来的还是一行合法 JSON：内核写会话走的是 serde_json（键按字母序），大值一定是
/// 某个字符串值，头窗口落在它的开头、尾窗口落在它的结尾，中间插一段没有引号/反斜线的
/// 说明就仍然是一个字符串。拼不出来（万一某行的结构不是这个形状）就回退到整行读 ——
/// 正确性不许打折，慢一点可以。
fn big_message_at(
    file: &mut std::fs::File,
    offset: u64,
    length: u64,
) -> Option<serde_json::Value> {
    let size = length as usize;
    // 头：多读 512 字节是为了 head_cut 的前视；尾：多读 64 字节算转义奇偶。
    let head_len = CLIP_HEAD.min(size);
    let Some(head) = read_window(file, offset, head_len + 512) else {
        return None;
    };
    let tail_from = offset + size.saturating_sub(CLIP_TAIL + 64) as u64;
    let Some(whole_tail) = read_window(file, tail_from, CLIP_TAIL + 64) else {
        return None;
    };
    let split = whole_tail.len().saturating_sub(CLIP_TAIL.min(size));
    let (lead, tail) = whole_tail.split_at(split);
    let head = head_cut(&head);
    // 行长含行尾那个换行，尾窗就会带着它 —— 拼进 JSON 之前去掉（`}` 之后的换行
    // 不是 JSON 的一部分）。
    let tail = tail_cut(lead, tail).trim_end_matches(|c: char| c == '\r' || c == '\n');
    let note = format!(
        "…（这一行 {size} 字节，中间省掉了 {} 字节；要看全文用 ?tail=0 重取这一份会话）…",
        size.saturating_sub(head.len() + tail.len())
    );
    let line = format!("{head}{note}{tail}");
    let (mut record, _) = message_of(&line)?;
    drop_inline_images(&mut record);
    drop_inline_content(&mut record);
    Some(record)
}

/// 读出第 `at` 条消息：小行整读，大行只读窗口（见 [`big_message_at`]）。
///
/// `whole` = 要原文（`?tail=0` 的导出）：一条都不收窄，大行也整行读。
fn message_at(
    file: &mut std::fs::File,
    offset: u64,
    length: u64,
    whole: bool,
) -> Option<serde_json::Value> {
    if length as usize > MAX_MESSAGE && !whole {
        if let Some(record) = big_message_at(file, offset, length) {
            return Some(record);
        }
    }
    // 小行（或回退）：整行读出来解析。
    let bytes = read_window(file, offset, length as usize)?;
    let text = valid_prefix(&bytes);
    let text = text.trim_end_matches('\r').trim();
    let (mut record, _) = message_of(text)?;
    drop_inline_images(&mut record);
    // 分片形状的内联图占位只给"收窄过"的读：`?tail=0` 是导出，要原样。
    if !whole {
        drop_inline_content(&mut record);
    }
    if !whole && length as usize > MAX_MESSAGE {
        // 回退路径：收窄是唯一的防线，收窄完再出去。
        record = clip_message(record, length as usize);
    }
    Some(record)
}

/// `.running` 标记还"活着"吗。
///
/// # 为什么单看文件在不在不够
///
/// `session.end` 才删它，进程被硬杀（OOM、Ctrl+C、崩溃）就留下一个永远存在的标记，
/// 界面于是幽灵似的挂着一条 `streaming:true`。所以这里和 `lua/session/list.lua` 的
/// `live_state` 走**同一条**规则（两份判断必须一致，否则侧栏说"在跑"、点进去却
/// 没有草稿，或者反过来 —— 那是用户最容易当成"丢消息"的一类不一致）：
///
///   1. 标记读不出来（空文件 / 半截 JSON）→ 判死，连草稿一起删（证明不了是谁写的）；
///   2. 标记、草稿、会话文件三个时间戳都很老（超过 [`STALE_SECS`]）→ 不当真，
///      但**不删**（pid 会被系统复用，睡一觉醒来那一轮还会继续写；和列表同一取舍）；
///   3. 标记里有 pid 且 `proc::alive(pid)` 为假 → 判死、删标记与草稿；
///   4. 其余（带 pid 且活着、或标记里没有 pid 字段）→ 在跑。
fn running(home: &str, id: &str) -> bool {
    let dir = Path::new(home).join("sessions");
    let marker = dir.join(format!("{id}.running"));
    let partial = dir.join(format!("{id}.partial"));
    let session = dir.join(format!("{id}.jsonl"));
    let stamp = |path: &Path| -> u64 {
        std::fs::metadata(path)
            .ok()
            .and_then(|meta| meta.modified().ok())
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|since| since.as_secs())
            .unwrap_or(0)
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    // 先看时间戳：三个都老，连标记都不用打开（列表那边也是这个顺序）。
    let newest = stamp(&marker).max(stamp(&partial)).max(stamp(&session));
    if now.saturating_sub(newest) > STALE_SECS {
        return false;
    }
    let Ok(text) = std::fs::read_to_string(&marker) else {
        return false;
    };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) else {
        // 空文件 / 半截 JSON：证明不了是谁写的，当没在跑（顺手把残迹清掉）。
        let _ = std::fs::remove_file(&partial);
        let _ = std::fs::remove_file(&marker);
        return false;
    };
    if let Some(pid) = value.get("pid").and_then(|v| v.as_u64()) {
        if !crate::proc::alive(pid as u32) {
            // 进程没了：标记是残迹，删掉它（本地自己清理，别让下一个读者再判一遍）。
            // 草稿同样删 —— 没有 .running 时谁也不认它，留着只会让下一份同 id 的
            // 会话读到一段过期正文（列表那边删的是同一对文件）。
            let _ = std::fs::remove_file(&partial);
            let _ = std::fs::remove_file(&marker);
            return false;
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

    // 一条长会话的文件句柄：40 条消息共用它（每条消息整行读或 seek 窗口）。
    let mut handle = std::fs::File::open(&path).ok()?;

    // 盘上这一行有多少字节：扫描时记下的精确长度（[`Scan::lengths`]）。
    // **不读也不解析**就能知道 —— 这正是"大行只读窗口"能成立的前提。
    let line_len = |at: usize| -> u64 {
        match scan.lengths.get(at) {
            Some(length) => *length,
            None => file_len.saturating_sub(scan.offsets[at]),
        }
    };

    // 按**体积**从最新往回取，不按条数。
    //
    // 按条数（曾经是 40 条）会把一段 100 条的对话切成"只给你 40 条"——用户看到的是
    // "我的对话丢了一大半"。而真正该防的是体积：几十 MB 的内联 tool 回显 / 截图。
    //
    // 四条规则一起生效（缺一条都会让上一版的 11.2 MB 回来）：
    //   · 单条超 [`MAX_MESSAGE`] → 只读头尾窗口（[`message_at`]），不整行读；
    //   · `tail = Some(n)` —— 就要 n 条；
    //   · `tail = None`    —— 从最新往回取到 [`MIN_MESSAGES`] 条，且逐条检查体积
    //     [`BUDGET`] 与读盘 [`READ_BUDGET`]（到点就停，但至少留一条）；
    //   · `tail = Some(0)` —— 全要、一条都不收窄（导出 / 命令行靠它拿到原文）。
    //
    // 为什么默认还必须有条数上限（MIN_MESSAGES=60）：大行改成窗口读之后"读一条"
    // 变得很便宜，只按体积停就会把一条 1000 条短消息的会话整份回出去（界面那个
    // "更早还有 N 条"的入口就永远不出现了）—— 那是把"最近一段"改成了"全部"。
    let mut picked: Vec<serde_json::Value> = Vec::new();
    let mut bytes = 0usize;
    let mut read_bytes = 0u64;
    let mut index = total;
    let whole = tail == Some(0);
    while index > 0 {
        let take = match tail {
            Some(0) => true,
            Some(n) => picked.len() < n,
            None => picked.len() < MIN_MESSAGES,
        };
        if !take {
            break;
        }
        let at = index - 1;
        let value = if at < scan.offsets.len() {
            let length = line_len(at);
            // 读盘预算逐条生效（上一版是 `picked.len() >= MIN_MESSAGES &&` 短路掉的）：
            // 只在"已经有一条"时才拦 —— 一条都不回比回得少更糟。
            if tail.is_none() && picked.len() >= 1 && read_bytes + length > READ_BUDGET as u64 {
                break;
            }
            // 大行只读头尾窗口 → 读盘只算窗口那么大，不算整行（见 message_at）。
            let charged = if length > MAX_MESSAGE as u64 && !whole {
                (CLIP_HEAD + CLIP_TAIL + 576) as u64
            } else {
                length
            };
            match message_at(&mut handle, scan.offsets[at], length, whole) {
                Some(value) => {
                    read_bytes += charged;
                    value
                }
                // 这一行读不出来（文件在请求期间被改写/截断）：后面的更早行也不可靠，停。
                None => break,
            }
        } else {
            match draft.clone() {
                Some(value) => value,
                None => break,
            }
        };
        let size = value.to_string().len();
        // 同上：体积断点不再被条数下限短路。
        if tail.is_none() && picked.len() >= 1 && bytes + size > BUDGET {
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
///
/// # 为什么 `file_data` 也要换
///
/// `lua/message.lua:80-83` 的 `normalize_images` 留下三种形态：`url`（image_url）、
/// `file_id`（DeepSeek Files API，一个指针，几字节）、`file_data`（**内联**文件块，
/// 和 `url` 的 data URL 一样是整份 base64 塞在消息里）。上一版只认 `url` 的 `data:`
/// 前缀，于是挂着 `file_data` 的老会话整份原样出去 —— 而这一层存在的理由就是
/// "内联的图片不再随每次打开重传一遍"。`file_id` 不动：它本来就只是指针。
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
        if let Some(data) = object.get("file_data").and_then(|v| v.as_str()) {
            if data.starts_with("data:") && data.len() > 512 {
                object.insert(
                    "file_data".to_string(),
                    serde_json::Value::String(OMITTED.to_string()),
                );
                object.insert("omitted".to_string(), serde_json::Value::Bool(true));
            }
        }
    }
}

/// 把超长的字符串按"头 + 说明 + 尾"收窄到大约 `head + tail` 字节。
///
/// # 为什么按字符边界切
///
/// 切进一个多字节序列会留下半个汉字，而半个汉字进 JSON 就是乱码 —— 而且它是
/// 一条"看起来像内容被弄坏了"的乱码，比"被截断"难解释得多。
fn clip_text(text: &str, head: usize, tail: usize) -> String {
    let bytes = text.len();
    if bytes <= head + tail + 512 {
        return text.to_string();
    }
    let mut at = head;
    while at > 0 && !text.is_char_boundary(at) {
        at -= 1;
    }
    let mut from = bytes.saturating_sub(tail);
    while from < bytes && !text.is_char_boundary(from) {
        from += 1;
    }
    // 说明里写清"截了多少、完整内容在哪"：这是读的一方唯一能自查的凭据，
    // 也和 `tools/spill` 的 `[full output: …]` 同一个约定 —— 让人知道还能要回来。
    format!(
        "{}\n…（共 {bytes} 字节，这里省掉了中间 {} 字节；要看全文用 ?tail=0 重取这一份会话）…\n{}",
        &text[..at],
        from.saturating_sub(at),
        &text[from..]
    )
}

/// 一条消息在盘上超过 [`MAX_MESSAGE`] 就收窄它的长字符串。
///
/// 只动"正文"这一类字段（`content` / `reasoning` / `name` 之类的长文本）：它们是
/// tool 回显和长答案所在，也是唯一会把回应撑到十几 MB 的地方。结构和字段名一个
/// 都不改 —— 界面、`hydrate`、`ChatStream` 读的是同一份形状。
fn clip_message(mut record: serde_json::Value, on_disk: usize) -> serde_json::Value {
    if on_disk <= MAX_MESSAGE {
        return record;
    }
    let Some(object) = record.as_object_mut() else {
        return record;
    };
    // 只收窄两个可能装长正文的键：`content`（正文 / tool 回显）与 `reasoning`（长思考）。
    // 键名一个都不碰 —— 改了 `tool_call_id` / `id` 界面就对不上工具调用了。
    for key in ["content", "reasoning"] {
        if let Some(serde_json::Value::String(text)) = object.get_mut(key) {
            if !text.is_empty() {
                *text = clip_text(text, CLIP_HEAD, CLIP_TAIL);
            }
        }
    }
    // `content` 的分片形状（`[{type:"text", text:…}, {type:"image_url", …}]`）：
    // 大块是 text 片。内联图片的占位不在这里做（`drop_inline_images` 管这个形状，
    // 而且它对**每一条**消息都跑，不只超长的）—— 这里只管"把正文收窄"。
    if let Some(serde_json::Value::Array(parts)) = object.get_mut("content") {
        for part in parts {
            let Some(fields) = part.as_object_mut() else { continue };
            if let Some(serde_json::Value::String(text)) = fields.get_mut("text") {
                *text = clip_text(text, CLIP_HEAD, CLIP_TAIL);
            }
        }
    }
    record
}

/// 回应的字节缓存的一格：版本号（会话文件的 len/mtime，草稿与标记的 len/mtime）
/// 加上已经序列化好的字节。
///
/// # 为什么缓存的是**序列化后的字节**
///
/// 之前只缓存"扫到哪儿"（偏移表），每次请求还要把要回的那几条读出来、解析、
/// 再序列化一遍。默认读的那 60 条里如果有 1.5 MB 的 tool 行，光收窄+序列化就
/// 是几十毫秒 —— 而"同一条会话连着看五次"是最常见的动作（切换、刷新、两台设备）。
/// 缓存字节就等于第 2–5 次只做一次 `memcmp` 级别的比较（版本号对得上就回）。
///
/// 版本号里必须带上 `.partial` / `.running` 的 len+mtime：草稿一变（流式在吐字）
/// 或者标记一删（回合结束），回应的内容就变了，只用会话文件的版本号会让界面
/// 卡在旧草稿上。`?tail` 也在键里（同一份会话的默认读和 `?tail=20` 是两份回应）。
type ReplyVersion = (u64, u64, u64, u64, u64, u64);

fn replies() -> &'static Mutex<HashMap<(PathBuf, Option<usize>), (ReplyVersion, std::sync::Arc<Vec<u8>>)>> {
    static REPLIES: OnceLock<
        Mutex<HashMap<(PathBuf, Option<usize>), (ReplyVersion, std::sync::Arc<Vec<u8>>)>>,
    > = OnceLock::new();
    REPLIES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn stamp_of(path: &Path) -> (u64, u64) {
    match std::fs::metadata(path) {
        Ok(meta) => (
            meta.len(),
            meta.modified()
                .ok()
                .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|since| since.as_secs())
                .unwrap_or(0),
        ),
        Err(_) => (0, 0),
    }
}

/// 一份会话的回应字节（已 JSON 编码），带按版本号校验的缓存。
///
/// 返回 `None` = 会话文件不在（由调用方决定 404 的长相）。
pub fn reply(home: &str, id: &str, tail: Option<usize>) -> Option<std::sync::Arc<Vec<u8>>> {
    if id.is_empty() || id.contains('/') || id.contains('\\') || id.contains("..") {
        return None;
    }
    let dir = Path::new(home).join("sessions");
    let file = dir.join(format!("{id}.jsonl"));
    // 文件不在就不进缓存、也不去算版本号：调用方要拿 404 的细节（exists/near）。
    if !file.is_file() {
        return None;
    }
    let (len, mtime) = stamp_of(&file);
    let (plen, pmtime) = stamp_of(&dir.join(format!("{id}.partial")));
    let (rlen, rmtime) = stamp_of(&dir.join(format!("{id}.running")));
    let version: ReplyVersion = (len, mtime, plen, pmtime, rlen, rmtime);
    let key = (file.clone(), tail);
    {
        let map = replies().lock().unwrap_or_else(|p| p.into_inner());
        if let Some((known, bytes)) = map.get(&key) {
            if *known == version {
                return Some(std::sync::Arc::clone(bytes));
            }
        }
    }
    let read = read(home, id, tail)?;
    let bytes = to_json(&read);
    let bytes = std::sync::Arc::new(bytes);
    if bytes.len() <= REPLY_MAX_BYTES {
        let mut map = replies().lock().unwrap_or_else(|p| p.into_inner());
        if map.len() >= REPLY_MAX_ENTRIES && !map.contains_key(&key) {
            map.clear();
        }
        map.insert(key, (version, std::sync::Arc::clone(&bytes)));
    }
    Some(bytes)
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

/// 老形状的内联图片：`content` 是分片数组
///   [{"type":"text","text":"看图"},{"type":"image_url","image_url":{"url":"data:…"}}]
///
/// 只在 `images` 里找占位的话，这种一次 200 KB、60 条就是 12 MB —— 正是这一层要防的。
/// 只用于**不是** `?tail=0` 的读：整份导出要拿原样（§3 的判据是"默认收窄、导出不许
/// 回归"，导出里字节变了就不算同一份了）。
fn drop_inline_content(record: &mut serde_json::Value) {
    let Some(parts) = record.get_mut("content").and_then(|v| v.as_array_mut()) else {
        return;
    };
    for part in parts {
        let Some(fields) = part.as_object_mut() else { continue };
        // 先算出"这一片里有内联数据吗"，再回头改 —— `image_url` 的借用还没结束
        // 时不能再问 `fields` 要第二个可变借用（E0499）。
        let mut inline = false;
        if let Some(serde_json::Value::Object(image)) = fields.get_mut("image_url") {
            for key in ["url", "file_data"] {
                if let Some(serde_json::Value::String(value)) = image.get_mut(key) {
                    if value.starts_with("data:") && value.len() > 512 {
                        *value = OMITTED.to_string();
                        inline = true;
                    }
                }
            }
        }
        if inline {
            fields.insert("omitted".to_string(), serde_json::Value::Bool(true));
        }
    }
}

