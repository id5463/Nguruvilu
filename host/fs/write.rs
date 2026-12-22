//! `host.fs.write` — replace, append, create a directory, delete.

use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// A half-written file is worse than no write: a reader cannot tell a truncated
/// JSONL record from a corrupt one, and nothing upstream can repair it.
pub fn write(path: &str, text: &str) -> Result<()> {
    let temp = temp_beside(Path::new(path), path)?;
    let staged = stage(path, &temp, text.as_bytes()).and_then(|()| {
        std::fs::rename(&temp, path)
            .with_context(|| format!("write({path}): moving the temp file into place"))
    });
    if staged.is_err() {
        // A leftover would show up in the next `list` as a file nobody wrote.
        let _ = std::fs::remove_file(&temp);
    }
    staged
}

/// Rewriting the file to add one record makes every append O(size), and session
/// files reach hundreds of MB.
pub fn append(path: &str, text: &str) -> Result<()> {
    let mut file = OpenOptions::new()
        .append(true)
        .create(true)
        .open(path)
        .with_context(|| format!("append({path}): opening"))?;
    file.write_all(text.as_bytes())
        .with_context(|| format!("append({path}): writing"))?;
    // The caller is told the record is on disk, so it has to be on disk.
    file.sync_all().with_context(|| format!("append({path}): flushing"))
}

/// Every writer calls it before writing and no caller wants to stat first.
pub fn mkdirp(path: &str) -> Result<()> {
    std::fs::create_dir_all(path).with_context(|| format!("mkdirp({path})"))
}

/// Files and links only. Recursing into a directory turns one typo in a path into
/// an `rm -rf` of a home directory, so a directory is an error that names itself.
pub fn remove(path: &str) -> Result<()> {
    // symlink_metadata, not metadata: a link to a directory is a link, and
    // deleting it must not reach the target.
    let meta = std::fs::symlink_metadata(path).with_context(|| format!("remove({path}): stat"))?;
    if meta.is_dir() {
        anyhow::bail!("remove({path}): it is a directory, and remove() deletes files only");
    }
    std::fs::remove_file(path).with_context(|| format!("remove({path}): deleting"))
}

/// `chmod(path, mode)` —— `mode` 是**八进制字符串**（`"600"`），因为 Lua 侧
/// (`settings.lua` 的 `set_credential`) 传的就是这个字面量：`0600` 在 Lua 里
/// 是十进制 600，写成数字反而会设成别的位。
///
/// 为什么要它：`credentials.json` 存着 API key，同一台机器上的别的用户不该读到。
/// 一直没人做这件事，是因为 `host.fs.chmod` 根本没在宿主里绑过，而 Lua 那头的
/// 守卫是 `type(host.fs.chmod) == "function"` —— 一个永远不成立的条件，于是
/// "写 0600"变成了一句注释。补上这个绑定的目的就是不留那个空转。
pub fn chmod(path: &str, mode: &str) -> Result<bool> {
    let bits = parse_octal_mode(path, mode)?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // `from_mode` 只看低 12 位（9 位权限 + setuid/sticky 那三位），所以
        // 0o600 不会顺手抹掉文件类型位 —— 那三位是内核的，不是权限。
        let permissions = std::fs::Permissions::from_mode(bits);
        std::fs::set_permissions(path, permissions)
            .with_context(|| format!("chmod({path}, {bits:o})"))?;
        Ok(true)
    }

    #[cfg(not(unix))]
    {
        // Windows 没有"0600"这个语义：文件权限是 DACL 里的一条条 ACE，按用户/组
        // 授权，没有一个能对上的 9 位模式。这里**不去伪造 ACL**：拿一套手搓的规则
        // 冒充 chmod，不但覆盖不掉继承下来的权限，还会让审计的人以为"已经收紧"。
        // 之所以是 Ok(true) 而不是 Err：调用点是 `pcall(host.fs.chmod, ...)`，而
        // "这个平台没有这个操作"不是写入失败 —— 凭据文件该落在 %USERPROFILE% 下，
        // 那是按用户隔离的目录，别的本地用户本来就读不到。返回 true 是"没有该做的
        // 事"，不是"设好了权限"。
        // (bits 已经过 parse_octal_mode 校验：两个平台的错误行为一致，拼错的模式
        //  不该在 Windows 上静默放过。)
        let _ = (path, bits);
        Ok(true)
    }
}

/// 把 `"600"` / `"0o600"` / `"0600"` 读成 0o600。非八进制字符、空串、超过 0o7777
/// 都是错误：一个拼错的模式不能悄悄落到"默认 umask"，那正是这个函数要治的病。
fn parse_octal_mode(path: &str, mode: &str) -> Result<u32> {
    let digits = mode.trim();
    let digits = digits.strip_prefix("0o").or_else(|| digits.strip_prefix("0O")).unwrap_or(digits);
    if digits.is_empty() || !digits.bytes().all(|byte| (b'0'..=b'7').contains(&byte)) {
        anyhow::bail!("chmod({path}): 模式必须是八进制字符串（例如 \"600\"），拿到的是 {mode:?}");
    }
    u32::from_str_radix(digits, 8)
        .ok()
        .filter(|bits| *bits <= 0o7777)
        .ok_or_else(|| anyhow::anyhow!("chmod({path}): 模式 {mode:?} 超出了一次能设的位（最大 \"7777\"）"))
}

fn stage(path: &str, temp: &Path, bytes: &[u8]) -> Result<()> {
    let mut file =
        File::create(temp).with_context(|| format!("write({path}): creating the temp file"))?;
    file.write_all(bytes)
        .with_context(|| format!("write({path}): filling the temp file"))?;
    // Before the rename, not after: the rename is atomic, but a crash straight
    // after it must not leave the name pointing at bytes that never hit the platter.
    file.sync_all()
        .with_context(|| format!("write({path}): flushing the temp file"))
}

/// Same directory as the target, because `rename` is only atomic inside one
/// filesystem — a temp in %TEMP% would degrade into copy-then-unlink.
fn temp_beside(target: &Path, path: &str) -> Result<PathBuf> {
    let Some(name) = target.file_name() else {
        anyhow::bail!("write({path}): has no file name to build a temp file beside");
    };
    let mut temp = OsString::from(".");
    temp.push(name);
    temp.push(format!(".tmp.{}", token()));
    let parent = match target.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent,
        _ => Path::new("."),
    };
    Ok(parent.join(temp))
}

/// pid + nanoseconds + a process-local counter: that is unique among the writers
/// sharing a directory, and cryptographic entropy buys nothing here.
fn token() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or(0);
    let count = COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{}.{nanos}.{count}", std::process::id())
}
