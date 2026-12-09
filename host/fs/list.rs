//! `host.fs.list` — one directory, no recursion.

use std::time::UNIX_EPOCH;

use anyhow::{Context, Result};

pub struct Entry {
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub mtime: u64,
}

pub fn list(dir: &str) -> Result<Vec<Entry>> {
    let reader =
        std::fs::read_dir(dir).with_context(|| format!("list({dir}): opening the directory"))?;
    let mut entries = Vec::new();
    for entry in reader {
        let entry = entry.with_context(|| format!("list({dir}): reading an entry"))?;
        let path = entry.path().display().to_string();
        entries.push(describe(&entry).with_context(|| format!("list({dir}): {path}"))?);
    }
    // readdir order is filesystem-arbitrary; a stable order lets callers diff two listings.
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(entries)
}

fn describe(entry: &std::fs::DirEntry) -> Result<Entry> {
    // metadata(), not file_type(): one stat gives mode, size and mtime, and it does not
    // follow links, so a link to a directory is listed as a link.
    let meta = entry.metadata().context("stat")?;
    let is_dir = meta.is_dir();
    let name = entry
        .file_name()
        .into_string()
        .map_err(|raw| anyhow::anyhow!("name is not UTF-8 ({} bytes)", raw.len()))?;
    Ok(Entry {
        name,
        is_dir,
        // A directory's len() is its block size on Unix, which reads downstream as a file size.
        size: if is_dir { 0 } else { meta.len() },
        mtime: seconds(&meta),
    })
}

fn seconds(meta: &std::fs::Metadata) -> u64 {
    // A pre-epoch stamp or a filesystem with no mtime is not a reason to fail the listing.
    meta.modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}
