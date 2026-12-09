//! `host.fs.hash` — a cheap fingerprint, not a digest you can trust against an attacker.

use anyhow::{Context, Result};
use std::fs::File;
use std::io::Read;

const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const PRIME: u64 = 0x0000_0100_0000_01b3;

/// FNV-1a 64 instead of SHA-256: the value is only a change key for caches and
/// "did this file move" checks, so we trade collision resistance against a
/// deliberate adversary for zero dependencies and a 13-line loop. Anything that
/// needs to verify a download must not use this.
pub fn hash(path: &str) -> Result<String> {
    let mut file = File::open(path).with_context(|| format!("open {path}"))?;
    let mut state = OFFSET;
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let filled = file.read(&mut buffer).with_context(|| format!("read {path}"))?;
        if filled == 0 {
            break;
        }
        for &byte in &buffer[..filled] {
            state ^= u64::from(byte);
            state = state.wrapping_mul(PRIME);
        }
    }
    Ok(format!("{state:016x}"))
}
