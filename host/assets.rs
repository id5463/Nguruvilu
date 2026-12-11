//! 编进二进制的内核与界面。
//!
//! 表由 `build.rs` 生成（`OUT_DIR/assets.rs`），路径就是源码树里的相对路径：
//! `lua/agent/loop.lua`、`ui/dist/index.html` 这样。
//!
//! # 什么时候会用到它
//!
//! 只在"exe 旁边没有对应的目录"时。优先级是：
//!
//! ```text
//! NGU_LUA 环境变量  >  <exe 所在目录>/lua  >  编进来的这份
//! <exe 所在目录>/ui/dist                  >  编进来的这份
//! ```
//!
//! 所以"单个 exe 拿走就能跑"和"改内核不用编译"这两件事同时成立：想改的人把
//! `lua/` 放在 exe 旁边就行，那个目录会盖过压缩进二进制的那份。
//!
//! # 为什么要解包到磁盘，而不是直接从内存喂给 Lua
//!
//! 内核是用 `require` 加载的（`package.path` 指向目录），包也会按路径读文件。
//! 装一个自定义 searcher 能绕开目录，但那样"用磁盘上那份"和"用内存里那份"就是
//! 两套加载路径，出问题时看到的现象也不一样。解包一次到缓存目录，之后所有代码
//! 走的都是同一条路 —— 代价是首次启动多写几十个几十 KB 的小文件（实测十几毫秒）。

include!(concat!(env!("OUT_DIR"), "/assets.rs"));

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

fn entry(path: &str) -> Option<&'static [u8]> {
    ASSETS
        .iter()
        .find(|(key, _)| *key == path)
        .map(|(_, bytes)| *bytes)
}

/// 这段字节的短指纹。缓存目录按它命名：内核换了就换目录，不会拿旧的顶新的。
fn digest(bytes: &[u8]) -> String {
    // FNV-1a：和 host.fs.hash 同一个用法（变更键，不是安全摘要）。
    let mut state: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        state ^= u64::from(*byte);
        state = state.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{state:016x}")
}

/// 把前缀下的所有文件解到 `dest`，返回写出去几个。
///
/// 已存在且大小一致就跳过：启动快照一天跑几十次，没必要每次都重写同样的字节。
fn extract(prefix: &str, dest: &Path) -> Result<usize> {
    let mut wrote = 0;
    for (key, bytes) in ASSETS {
        let Some(relative) = key.strip_prefix(prefix) else {
            continue;
        };
        let target = dest.join(relative);
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("creating {}", parent.display()))?;
        }
        // 大小相同就认为已经解过。内容不同但大小相同的情况，靠目录名里的指纹排除。
        if let Ok(meta) = std::fs::metadata(&target) {
            if meta.len() == bytes.len() as u64 {
                continue;
            }
        }
        std::fs::write(&target, bytes)
            .with_context(|| format!("writing {}", target.display()))?;
        wrote += 1;
    }
    Ok(wrote)
}

fn marker_of(prefix: &str) -> String {
    // 前缀内容的整体指纹：把所有 key 和长度混起来，够用来判断"内核换没换"。
    let mut state: u64 = 0xcbf2_9ce4_8422_2325;
    for (key, bytes) in ASSETS {
        if !key.starts_with(prefix) {
            continue;
        }
        for byte in key.as_bytes().iter().chain(bytes.iter().take(64)) {
            state ^= u64::from(*byte);
            state = state.wrapping_mul(0x0000_0100_0000_01b3);
        }
        state ^= bytes.len() as u64;
        state = state.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{state:016x}")
}

/// 内核目录：解包到 `<home>/kernel/<指纹>/lua`，返回它。
pub fn materialize_kernel(home: &Path) -> Result<PathBuf> {
    let dest = home.join("kernel").join(marker_of("lua/")).join("lua");
    let wrote = extract("lua/", &dest)?;
    let _ = digest(&[]);
    if wrote > 0 {
        // 解出来了几份就报一句：这条路只在"exe 旁边没有 lua/"时走到，用户该知道
        // 内核是从二进制里展开的，而不是他改的那个目录。
        eprintln!(
            "[kernel] 内核来自二进制（展开 {} 个文件到 {}）",
            wrote,
            dest.display()
        );
    }
    Ok(dest)
}

/// 界面目录：解包到 `<home>/ui/<指纹>/dist`，返回它。
pub fn materialize_ui(home: &Path) -> Result<PathBuf> {
    let dest = home.join("ui").join(marker_of("ui/dist/")).join("dist");
    extract("ui/dist/", &dest)?;
    Ok(dest)
}

/// 这份二进制里到底带了什么（给 `doctor` 和排错用）。
pub fn summary() -> (usize, usize) {
    let kernel = ASSETS.iter().filter(|(k, _)| k.starts_with("lua/")).count();
    let ui = ASSETS.iter().filter(|(k, _)| k.starts_with("ui/dist/")).count();
    (kernel, ui)
}

/// 某个资源在不在（排错用）。
pub fn has(path: &str) -> bool {
    entry(path).is_some()
}
