//! `host.window` — a native window with an embedded browser.
//!
//! # Why a window around a local HTTP server
//!
//! The interface is HTML. Two ways exist to show HTML without a browser tab: a
//! custom scheme, or a real origin. The custom scheme loses — WebView refuses an
//! unknown scheme as the document's own origin, so the window comes up blank,
//! and inline scripts are refused under the opaque origin it does produce.
//!
//! So the kernel already serves the interface over loopback (`host.serve`), and
//! this module only puts a frame around it. That is also why there is no IPC
//! channel here: the page talks to the kernel over the same HTTP it would use in
//! a browser, so the two paths cannot drift.
//!
//! # What it is not
//!
//! Not a renderer, not a second UI. If the interface works in a browser it works
//! here, and a bug that only shows up in one of them is an embedding bug, not a
//! logic bug.

use std::path::PathBuf;

use anyhow::{Context, Result};

use std::sync::atomic::{AtomicBool, Ordering};

/// 窗口还开着吗。host.window_alive() 用它：内核那边的循环靠它决定何时收摊。
static ALIVE: AtomicBool = AtomicBool::new(false);

pub fn alive() -> bool {
    ALIVE.load(Ordering::Relaxed)
}

/// 在后台线程起一个窗口，立刻返回。
///
/// 为什么不在主线程跑窗口：窗口的事件循环必须占住它所在的那个线程。以前它占的是
/// 主线程 —— 也就是 Lua 的线程 —— 于是"把排队的对话往前推"只能靠事件循环里的一个
/// 回调（tick）。实测那个回调一次都没有被调到：tao 的 Windows 后端在这个窗口上不
/// 派发 MainEventsCleared，而错误又被吞了。表现就是"窗口能看见、发消息永远没反应"。
///
/// 换过来：窗口在自己的线程里跑，主线程回到它本来就会做的事 —— 一个取消息、跑一轮
/// 的循环（和 --serve 一模一样，那条路是验过的）。
pub fn spawn(url: &str, title: &str, home: std::path::PathBuf) -> Result<()> {
    let url = url.to_string();
    let title = title.to_string();
    ALIVE.store(true, Ordering::Relaxed);
    let started = std::thread::Builder::new()
        .name("ngu-window".to_string())
        .spawn(move || {
            // 守卫先于窗口建立：线程一退出（正常收摊或 panic）就把 ALIVE 放回
            // false。`run()` 之后再写一句 store(false) 只覆盖了正常路径 —— tao 在
            // Windows 上有硬断言（会 panic），展开时跳过它，`host.window_alive()`
            // 永不为假，主线程的 `while host.window_alive()` 永远出不来。
            let _alive = AliveOnDrop;
            if let Err(error) = run(&url, &title, &home) {
                eprintln!("[win] 窗口起不来：{error:#}");
            }
        });
    if started.is_err() {
        // 线程都没起来：窗口不存在，别让内核对着一个永远为真的 window_alive 空转。
        ALIVE.store(false, Ordering::Relaxed);
    }
    started.context("spawning the window thread")?;
    Ok(())
}

/// 线程退出时把窗口标成"没了"。用 Drop 而不是一句 `store(false)`：panic 展开时
/// 也要执行。
struct AliveOnDrop;

impl Drop for AliveOnDrop {
    fn drop(&mut self) {
        ALIVE.store(false, Ordering::Relaxed);
    }
}

/// Open a window pointing at `url` and run until it closes.
///
/// Blocks: the event loop owns the main thread for as long as the window lives.
/// Everything else (HTTP, the kernel) runs on threads started before this call.
pub fn run(url: &str, title: &str, home: &std::path::Path) -> Result<()> {
    use tao::dpi::LogicalSize;
    use tao::event::{Event, WindowEvent};
    use tao::event_loop::ControlFlow;
    use tao::window::WindowBuilder;
    use wry::WebViewBuilder;

    // WebView2 keeps its profile wherever it is told to. Pointing it at the
    // kernel's home keeps megabytes of cache out of whatever directory the
    // program happened to be launched from, which may be read-only.
    std::env::set_var("WEBVIEW2_USER_DATA_FOLDER", profile_dir(home));

    // 窗口跑在自己的线程上，而 tao 默认拒绝在非主线程建事件循环（它在 Windows
    // 上是硬断言，会直接 panic）。`any_thread` 就是为此开的口子：Windows 和
    // 大多数 X11 都能这么用，代价是跨平台兼容性得自己注意（macOS 不行）。
    let mut event_loop = {
        use tao::event_loop::EventLoopBuilder;
        let mut builder = EventLoopBuilder::new();
        #[cfg(windows)]
        {
            use tao::platform::windows::EventLoopBuilderExtWindows;
            builder.with_any_thread(true);
        }
        builder.build()
    };
    let window = WindowBuilder::new()
        .with_title(title)
        .with_inner_size(LogicalSize::new(1280.0, 820.0))
        .with_min_inner_size(LogicalSize::new(760.0, 500.0))
        .build(&event_loop)
        .context("creating the window")?;

    let webview = WebViewBuilder::new()
        .with_url(url)
        // 显式给底色：默认底色在页面还没画出来的那几十毫秒里是可见的，
        // 而深色底配浅色界面会闪一下黑。
        .with_background_color((255, 255, 255, 255))
        // The page is edited while being written, so a cached copy is a stale
        // one — and a stale copy of a UI under development looks like a bug in
        // the kernel.
        .with_devtools(cfg!(debug_assertions))
        .build(&window)
        .context("starting the embedded browser")?;

    // `run_return` 而不是 `run`：后者在 `ControlFlow::Exit` 时直接
    // `std::process::exit`（tao 的 windows 后端就是这么实现的），于是这个线程
    // 死在循环里，下面那句 `ALIVE.store(false)` 永远不会执行 ——
    // `host.window_alive()` 永不为假，内核主线程的 `while host.window_alive() do`
    // 永远出不来。用户看到的是"关掉窗口，ngu.exe 还在跑、还占着端口"（任务管理器
    // 里那一份不知道该怎么停）。`run_return` 是 tao 为"我要收摊回我自己"准备的
    // 口子（`platform/run_return.rs`，我用到的其实只是 windows 侧的
    // `EventLoopBuilderExtWindows::with_any_thread` 那一套已经确认可用）。
    let home_for_close = home.to_path_buf();
    let control = {
        use tao::platform::run_return::EventLoopExtRunReturn;
        event_loop.run_return(move |event, _, control_flow| {
            *control_flow = ControlFlow::WaitUntil(
                std::time::Instant::now() + std::time::Duration::from_millis(16),
            );
            match event {
                Event::WindowEvent {
                    event: WindowEvent::CloseRequested,
                    ..
                } => {
                    // 关窗第一动作：先置全局取消（正在跑的流/等待子进程的循环会立刻停），
                    // 再挂一个 5 秒看门狗：万一清理卡死，5 秒后强制把这一套全收掉并退出进程，
                    // 绝不留孤儿 worker（以前 worker 故意脱离入口，关窗后一直活着）。
                    crate::cancel::shared().request();
                    let home_bg = home_for_close.clone();
                    std::thread::spawn(move || {
                        std::thread::sleep(std::time::Duration::from_secs(5));
                        crate::worker::shutdown_all(&home_bg);
                        std::process::exit(0);
                    });
                    *control_flow = ControlFlow::Exit;
                }
                Event::MainEventsCleared => {
                    // 窗口这边不需要做别的事：对话循环在主线程里跑，窗口只负责画。
                    let _ = &webview;
                }
                _ => {}
            }
        })
    };
    // 窗口循环已退：先把 WebView 与窗口本身在这里释放完（不拖到函数末尾跟主进程退出并发抢），
    // 再同步收掉这一套 worker/jobs/子进程（期间 ALIVE 仍为 true，主线程不会抢先退出进程），
    // 最后放 ALIVE=false 让主线程走完收尾退出。
    drop(window);
    crate::worker::shutdown_all(home);
    ALIVE.store(false, Ordering::Relaxed);
    // 清理已经全部同步完成（jobs、worker 树、直接子进程树都杀完，WebView 也已随闭包 drop）：
    // 直接从这里退出进程，不等 Lua 主线程再走一轮循环 + CRT 的 ExitProcess 钩子在 WebView2 加载器里磨几秒。
    std::process::exit(0);
    if control != 0 {
        anyhow::bail!("window event loop returned {control}");
    }
    Ok(())
}

/// Where the embedded browser keeps its cache.
fn profile_dir(home: &std::path::Path) -> PathBuf {
    let dir = home.join("webview");
    let _ = std::fs::create_dir_all(&dir);
    dir
}
