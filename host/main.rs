//! `ngu` — the entry point. Parse arguments, start the Lua kernel, get out of
//! the way.
//!
//! Everything the program *does* lives in `lua/`. This file exists to hand the
//! kernel a host table and a home directory, and to report a Lua error as an
//! error rather than a panic.

use std::path::PathBuf;

fn main() -> anyhow::Result<()> {
    use_utf8_console();

    let args: Vec<String> = std::env::args().skip(1).collect();

    // `--home` 必须在这里处理：内核在加载时就把 home 定下了（`host.home`、账本、
    // 会话目录全从它派生）。等到 Lua 里再读，那时候目录已经指错了。
    for (index, arg) in args.iter().enumerate() {
        let value = match arg.as_str() {
            "--home" | "-H" => args.get(index + 1).cloned(),
            other if other.starts_with("--home=") => Some(other[7..].to_string()),
            _ => None,
        };
        if let Some(dir) = value {
            std::env::set_var("NGU_HOME", dir);
            break;
        }
    }

    let home = home_dir();
    let kernel = kernel_dir();

    ngu_host::lua::run(&kernel, &home, &args)
}

/// Make the console speak UTF-8 on Windows.
///
/// The default code page on a Chinese Windows is 936 (GBK). A UTF-8 string
/// printed to it comes out as mojibake — the bytes are right, the terminal's
/// interpretation is wrong. Setting both the output and the input code page to
/// 65001 is what makes `你好` arrive as `你好` rather than four question marks.
///
/// A no-op everywhere else, and harmless if the call fails: a redirected
/// handle has no code page, and the bytes are already UTF-8 either way.
fn use_utf8_console() {
    #[cfg(windows)]
    {
        const CP_UTF8: u32 = 65001;
        extern "system" {
            fn SetConsoleOutputCP(code_page: u32) -> i32;
            fn SetConsoleCP(code_page: u32) -> i32;
        }
        unsafe {
            SetConsoleOutputCP(CP_UTF8);
            SetConsoleCP(CP_UTF8);
        }
    }
}

/// Where settings, sessions, packs and the index live.
///
/// 实现只有一个：`ngu_host::home_dir()`。这里再抄一份就会和 HTTP 线程分叉，
/// 而分叉的表现是"列表里有、点进去 404"。
use ngu_host::home_dir;

/// Where the Lua sources live.
///
/// Beside the executable when installed, beside the Cargo manifest when run out
/// of the source tree: both are one directory up from `target/<profile>`, and
/// neither needs an environment variable to work.
fn kernel_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("NGU_LUA") {
        return PathBuf::from(dir);
    }
    let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    let beside = exe.parent().map(|p| p.join("lua")).unwrap_or_default();
    if beside.join("init.lua").is_file() {
        return beside;
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("lua")
}
