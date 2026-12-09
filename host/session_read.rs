//! Reading one session off disk, for the HTTP thread.
//!
//! # Why this is in Rust and not Lua
//!
//! The HTTP thread may not touch Lua — a session file is plain JSONL, so the
//! read needs nothing from the kernel. Doing it here means opening a session
//! costs one file read instead of a round trip through the prompt queue, where
//! it would queue behind a conversation that may run for a minute.
//!
//! # The shape on disk
//!
//! One record per line. The first line is a header; the rest are either
//! messages (`"type": "message"`) or bookkeeping the kernel writes (injection,
//! compaction, stats). Only messages are returned, and the `type` field is
//! dropped from them — a caller asking for messages expects messages, not
//! records.

use std::path::Path;

/// What `/api/sessions/:id` answers with.
pub struct SessionRead {
    pub id: String,
    pub total: usize,
    pub messages: Vec<serde_json::Value>,
}

/// Read one session. `None` when the file does not exist.
pub fn read(home: &str, id: &str) -> Option<SessionRead> {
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
        messages.push(record);
    }

    let total = messages.len();
    Some(SessionRead {
        id: id.to_string(),
        total,
        messages,
    })
}

/// Serialise a read result. Hand-rolled rather than derived so the field order
/// stays stable for the interface that parses it.
pub fn to_json(read: &SessionRead) -> Vec<u8> {
    let body = serde_json::json!({
        "id": read.id,
        "total": read.total,
        "from": if read.messages.is_empty() { 0 } else { 1 },
        "messages": read.messages,
    });
    serde_json::to_vec(&body).unwrap_or_else(|_| b"{}".to_vec())
}
