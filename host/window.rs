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

/// Open a window pointing at `url` and run until it closes.
///
/// Blocks: the event loop owns the main thread for as long as the window lives.
/// Everything else (HTTP, the kernel) runs on threads started before this call.
pub fn run(url: &str, title: &str, home: &std::path::Path, mut tick: impl FnMut() + 'static) -> Result<()> {
    use tao::dpi::LogicalSize;
    use tao::event::{Event, WindowEvent};
    use tao::event_loop::{ControlFlow, EventLoop};
    use tao::window::WindowBuilder;
    use wry::WebViewBuilder;

    // WebView2 keeps its profile wherever it is told to. Pointing it at the
    // kernel's home keeps megabytes of cache out of whatever directory the
    // program happened to be launched from, which may be read-only.
    std::env::set_var("WEBVIEW2_USER_DATA_FOLDER", profile_dir(home));

    let event_loop = EventLoop::new();
    let window = WindowBuilder::new()
        .with_title(title)
        .with_inner_size(LogicalSize::new(1280.0, 820.0))
        .with_min_inner_size(LogicalSize::new(760.0, 500.0))
        .build(&event_loop)
        .context("creating the window")?;

    let webview = WebViewBuilder::new()
        .with_url(url)
        // The page is edited while being written, so a cached copy is a stale
        // one — and a stale copy of a UI under development looks like a bug in
        // the kernel.
        .with_devtools(cfg!(debug_assertions))
        .build(&window)
        .context("starting the embedded browser")?;

    event_loop.run(move |event, _, control_flow| {
        // `WaitUntil` rather than `Wait`: the kernel has work to do between
        // events (taking a prompt off the queue, running it), and there is no
        // other thread that may touch Lua. Waking every 16 ms costs nothing and
        // is what makes the window and the conversation share one Lua state.
        *control_flow =
            ControlFlow::WaitUntil(std::time::Instant::now() + std::time::Duration::from_millis(16));
        match event {
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => *control_flow = ControlFlow::Exit,
            Event::MainEventsCleared => {
                let _ = &webview;
                tick();
            }
            _ => {}
        }
    });
}

/// Where the embedded browser keeps its cache.
fn profile_dir(home: &std::path::Path) -> PathBuf {
    let dir = home.join("webview");
    let _ = std::fs::create_dir_all(&dir);
    dir
}
