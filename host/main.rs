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
        // `--` 之后全是位置参数（`args.lua` 的 loose 语义）：`ngu run -- -H /tmp`
        // 是给模型的一句提示词，不是"换个 home"。以前这里不看 `--`，照收 ——
        // 于是提示词里的 `-H /tmp` 悄悄把整份 home 换掉了。
        if arg == "--" {
            break;
        }
        let value = match arg.as_str() {
            "--home" | "-H" => args.get(index + 1).cloned(),
            other if other.starts_with("--home=") => Some(other[7..].to_string()),
            // `-H=<dir>` 故意不收：`args.lua` 收它（`-<字母>=值`），两边就会得出两个
            // home。`lua/cli/main.lua` 在起跑前专门警告这一种（"宿主不认，请写
            // -H <dir> 或 --home=<dir>"）—— 要收这一种，就得同时把那条警告删掉，
            // 而那是 lua/ 的地盘（本轮不能改）。
            _ => None,
        };
        // 空值当成"没给"（`--home=` / `--home ""`）：以前会把 NGU_HOME 设成空串，
        // 于是 `host.home == ""`，内核在端口绑好之后拿空路径去读写设置——崩溃。
        // 也正因为这里 break 得早，后面的 `--home <真目录>` 会被空值挡住。
        if let Some(dir) = value.filter(|dir| !dir.is_empty()) {
            std::env::set_var("NGU_HOME", dir);
            break;
        }
    }

    let home = home_dir();
    let kernel = kernel_dir(&home);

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
/// 优先级：`NGU_LUA` 环境变量 → exe 旁边的 `lua\` → **编进二进制的这份** →
/// 源码树（只在开发时用得到）。
///
/// 这个顺序是"单个 exe 拷走就能跑"和"改内核不用编译"同时成立的原因：想改内核的人
/// 把 `lua\` 放在 exe 旁边（或者用 NGU_LUA 指过去），那份会盖过二进制里的；只想用
/// 的人只拿一个 exe，什么目录都不需要。
fn kernel_dir(home: &std::path::Path) -> PathBuf {
    if let Some(dir) = std::env::var_os("NGU_LUA") {
        return PathBuf::from(dir);
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let beside = dir.join("lua");
            if beside.join("init.lua").is_file() {
                return beside;
            }
        }
    }
    // exe 旁边没有：说明这是一个"只有一个文件"的安装，把内核从二进制里展开。
    match ngu_host::assets::materialize_kernel(home) {
        Ok(dir) => return dir,
        Err(error) => eprintln!("[kernel] 展开内嵌内核失败：{error:#}"),
    }
    // 最后才退回源码树：只对"在仓库里直接跑 target/release/ngu.exe"有意义。
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("lua")
}
