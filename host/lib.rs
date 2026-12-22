//! The Rust host: the four things Lua cannot do well.
//!
//! Every module here is a service Lua calls through `host.*`. Nothing in this
//! crate knows what an agent is, what a tool is, or what a session is — those
//! are Lua's. If a function here mentions any of them, it belongs in `lua/`.

pub mod assets;
pub mod agents;
pub mod base64;
pub mod cancel;
pub mod forward;
pub mod fs;
pub mod image;
pub mod http;
pub mod lua;
pub mod net;
pub mod proc;
pub mod procs;
pub mod registry;
pub mod worker;
pub mod session_read;
pub mod session_fork;
pub mod sq;
#[cfg(feature = "gui")]
pub mod window;

use std::path::PathBuf;

/// Where settings, sessions, packs and the index live.
///
/// `NGU_HOME` wins so a second instance can run beside the first without fighting
/// over one `~/.nguruvilu`; otherwise the same directory the kernel always used,
/// because the packs on this machine already live there.
///
/// # 为什么这个函数只能有一份
///
/// 以前内核用 `%USERPROFILE%\.nguruvilu` 兜底，而 HTTP 线程和窗口各自用
/// `std::env::var("NGU_HOME").unwrap_or(".")`。于是双击启动（没设环境变量）时，
/// 会话列表由内核发布、看得见，点进去却 404 —— HTTP 线程在进程的当前目录里找
/// `<id>.jsonl`。两处兜底不一样，就等于两个 home，而那种 404 看起来像"会话不存在"。
pub fn home_dir() -> PathBuf {
    // 空串等于"没设"：启动器/包装脚本常把环境变量写成 `NGU_HOME=`，而
    // `var_os` 对空串照样给 `Some("")` —— 于是 `host.home` 变成空串，所有
    // `settings.path()` 都指向空路径。实测 `--home=` 起服务：HTTP 端口先绑好、
    // `--serve` 打印"服务在 ..."，然后 `publish_settings` 一句
    // `settings.path: 没有 home 目录` 的栈回溯收场。宁可退回默认 home，也不要
    // 一个"服务起来了却什么都读不到"的半截进程。
    if let Some(dir) = std::env::var_os("NGU_HOME") {
        if !dir.is_empty() {
            return PathBuf::from(dir);
        }
    }
    let base = std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    base.join(".nguruvilu")
}
