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
