//! `host.fs` — bytes in, bytes out. Nothing here knows what a session or a pack is.

pub mod hash;
pub mod list;
pub mod read;
pub mod unzip;
pub mod write;

pub use hash::hash;
pub use list::{list, Entry};
pub use read::{read, read_lines, read_tail};
pub use unzip::unzip;
pub use write::{append, chmod, mkdirp, remove, write};

use anyhow::Result;
use mlua::{Lua, Table};

/// The inner `Err` becomes Lua's `nil, err` pair; the outer one is reserved for
/// "Lua itself failed to build the value", which really is a thrown error. A
/// missing file must not throw — the kernel decides per call whether that is fatal.
type Outcome<T> = std::result::Result<T, String>;

fn message(error: anyhow::Error) -> String {
    format!("{error:#}")
}

fn outcome<T>(result: Result<T>) -> mlua::Result<Outcome<T>> {
    Ok(result.map_err(message))
}


pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let table = lua.create_table()?;

    table.set("read", lua.create_function(|_, path: String| outcome(read(&path)))?)?;
    table.set(
        "read_tail",
        lua.create_function(|_, (path, max_bytes): (String, Option<usize>)| {
            outcome(read_tail(&path, max_bytes.unwrap_or(1024 * 1024)))
        })?,
    )?;
    table.set(
        "read_lines",
        lua.create_function(|lua, (path, from, count): (String, Option<usize>, Option<usize>)| {
            let lines = match read_lines(&path, from.unwrap_or(1), count.unwrap_or(0)) {
                Ok(lines) => lines,
                Err(error) => return Ok(Err(message(error))),
            };
            let out = lua.create_table()?;
            for (index, line) in lines.iter().enumerate() {
                out.set(index + 1, line.as_str())?;
            }
            Ok(Ok(out))
        })?,
    )?;
    table.set("write", lua.create_function(|_, (path, text): (String, String)| outcome(write(&path, &text).map(|()| true)))?)?;
    table.set("append", lua.create_function(|_, (path, text): (String, String)| outcome(append(&path, &text).map(|()| true)))?)?;
    table.set("exists", lua.create_function(|_, path: String| Ok(std::path::Path::new(&path).exists()))?)?;

    // 二进制读：图片给模型要 base64，而 `read` 走 UTF-8，在图片上直接报"不是合法 UTF-8"。
    table.set(
        "read_base64",
        lua.create_function(|_, path: String| {
            let bytes = match std::fs::read(&path) {
                Ok(bytes) => bytes,
                Err(error) => return Ok(Err(message(anyhow::anyhow!("{path}：{error}")))),
            };
            // 64 MiB 上限：DeepSeek 内联上限是 48 MiB 请求体，这里的上限只是防手滑。
            if bytes.len() > 64 * 1024 * 1024 {
                return Ok(Err(format!("{path} 太大（{} 字节）；读图上限 64 MiB", bytes.len())));
            }
            Ok(Ok(crate::base64::encode(&bytes)))
        })?,
    )?;
    table.set(
        "list",
        lua.create_function(|lua, dir: String| {
            let entries = match list(&dir) {
                Ok(entries) => entries,
                Err(error) => return Ok(Err(message(error))),
            };
            let out = lua.create_table()?;
            for (index, entry) in entries.iter().enumerate() {
                let row = lua.create_table()?;
                row.set("name", entry.name.as_str())?;
                row.set("is_dir", entry.is_dir)?;
                row.set("size", entry.size)?;
                row.set("mtime", entry.mtime)?;
                out.set(index + 1, row)?;
            }
            Ok(Ok(out))
        })?,
    )?;
    table.set("remove", lua.create_function(|_, path: String| outcome(remove(&path).map(|()| true)))?)?;
    // `lua/settings.lua` `set_credential`: guard is type(host.fs.chmod)=="function",
    // and the host never bound it. Second arg is an octal string ("600").
    table.set(
        "chmod",
        lua.create_function(|_, (path, mode): (String, String)| outcome(chmod(&path, &mode)))?,
    )?;
    table.set("mkdirp", lua.create_function(|_, path: String| outcome(mkdirp(&path).map(|()| true)))?)?;
    table.set("hash", lua.create_function(|_, path: String| outcome(hash(&path)))?)?;
    // 换当前目录。`--cwd` 需要它，而"在哪儿跑"是包的 bash 工具唯一会看的环境事实。
    table.set(
        "chdir",
        lua.create_function(|_, path: String| outcome(
            std::env::set_current_dir(&path)
                .map_err(|error| anyhow::anyhow!("chdir {path}: {error}"))
                .map(|()| true),
        ))?,
    )?;
    // 解开一个 zip（`.ngupack` 同）到目录，返回写出去的相对路径清单。
    // 包的分发格式就是 zip，而 `pack.install` 只认已解开的目录 —— 没有这个，
    // "下载一个包再装"这条路从中间断掉。
    table.set(
        "unzip",
        lua.create_function(
            |lua, (archive, dest, strip): (String, String, Option<String>)| {
                let written = match unzip(&archive, &dest, strip.as_deref()) {
                    Ok(list) => list,
                    Err(error) => return Ok(Err(message(error))),
                };
                let out = lua.create_table()?;
                for (index, one) in written.iter().enumerate() {
                    out.set(index + 1, one.as_str())?;
                }
                Ok(Ok(out))
            },
        )?,
    )?;

    host.set("fs", table)?;
    Ok(())
}
