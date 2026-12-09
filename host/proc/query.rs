//! `host.proc.query` — the pid we kept no handle for.

pub fn own_pid() -> u32 { std::process::id() }

/// The reason goes to stderr: stdout is the stream whose reader we just woke,
/// so it is the one least likely to have drained by the time we exit.
pub fn exit_now(code: i32, reason: &str) -> ! {
    use std::io::Write;
    if !reason.is_empty() {
        eprintln!("{reason}");
    }
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().flush();
    // Buffered bytes live in the kernel once flushed, and exit does not wait for
    // the reader to drain the pipe; a spawned helper would lose its last lines.
    std::thread::sleep(std::time::Duration::from_millis(50));
    std::process::exit(code)
}

/// `timeout` is seconds, the unit every other timeout in the contract uses.
///
/// Expiring is an error and nothing more: killing here would make "wait 5s" and
/// "kill after 5s" the same call, and the contract hands that choice to the caller.
pub use sys::{alive, parent_pid, wait};

#[cfg(windows)]
mod sys {
    use std::ffi::c_void;

    use anyhow::{bail, Result};

    const ACCESS: u32 = 0x0010_1000; // SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION
    const DENIED: u32 = 5;
    const TIMEOUT: u32 = 0x102;
    const FOREVER: u32 = u32::MAX;
    const SNAPSHOT: u32 = 0x2;

    /// The layout is the API; only `pid` and `parent` are ever read.
    #[repr(C)] #[allow(dead_code)]
    struct Entry { size: u32, usage: u32, pid: u32, heap: usize, module: u32, threads: u32,
        parent: u32, priority: i32, flags: u32, exe: [u8; 260] }

    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut c_void;
        fn WaitForSingleObject(handle: *mut c_void, millis: u32) -> u32;
        fn GetExitCodeProcess(handle: *mut c_void, code: *mut u32) -> i32;
        fn CloseHandle(handle: *mut c_void) -> i32;
        fn GetLastError() -> u32;
        fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> *mut c_void;
        fn Process32First(snapshot: *mut c_void, entry: *mut Entry) -> i32;
        fn Process32Next(snapshot: *mut c_void, entry: *mut Entry) -> i32;
    }

    pub fn wait(pid: u32, timeout: Option<u64>) -> Result<i32> {
        let handle = unsafe { OpenProcess(ACCESS, 0, pid) };
        if handle.is_null() {
            bail!("open pid {pid}: windows error {}", unsafe { GetLastError() });
        }
        let millis = timeout.map_or(FOREVER, |secs| secs.saturating_mul(1000).min(u64::from(FOREVER - 1)) as u32);
        let waited = unsafe { WaitForSingleObject(handle, millis) };
        let mut code = 0u32;
        let read = waited == 0 && unsafe { GetExitCodeProcess(handle, &mut code) } != 0;
        let error = unsafe { GetLastError() };
        unsafe { CloseHandle(handle) };
        match (waited, read) {
            (_, true) => Ok(code as i32),
            (TIMEOUT, _) => bail!("timeout waiting for pid {pid}; it is still running"),
            _ => bail!("wait pid {pid}: windows error {error}"),
        }
    }

    pub fn alive(pid: u32) -> bool {
        let handle = unsafe { OpenProcess(ACCESS, 0, pid) };
        if handle.is_null() {
            // Access denied is the one failure that still proves it is there.
            return unsafe { GetLastError() } == DENIED;
        }
        let running = unsafe { WaitForSingleObject(handle, 0) } == TIMEOUT;
        unsafe { CloseHandle(handle) };
        running
    }

    /// The parent id is a frozen field of the process entry, so it survives the
    /// parent's death — after that there is nobody left to ask.
    pub fn parent_pid() -> Option<u32> {
        let snapshot = unsafe { CreateToolhelp32Snapshot(SNAPSHOT, 0) };
        if snapshot as isize == -1 {
            return None;
        }
        let mut entry: Entry = unsafe { std::mem::zeroed() };
        entry.size = std::mem::size_of::<Entry>() as u32;
        let me = super::own_pid();
        let mut more = unsafe { Process32First(snapshot, &mut entry) };
        while more != 0 && entry.pid != me {
            more = unsafe { Process32Next(snapshot, &mut entry) };
        }
        unsafe { CloseHandle(snapshot) };
        (more != 0 && entry.parent != 0).then_some(entry.parent)
    }
}

#[cfg(unix)]
mod sys {
    use std::time::{Duration, Instant};

    use anyhow::{bail, Result};

    const NO_HANG: i32 = 1; // WNOHANG

    /// A pid wider than an `i32` casts to a negative one, and these syscalls read
    /// a negative pid as a process *group* — one loose cast signals every process
    /// we own.
    fn check(pid: u32) -> Result<()> {
        if pid == 0 || pid > i32::MAX as u32 {
            bail!("not a pid: {pid}");
        }
        Ok(())
    }

    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
        fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
        fn getppid() -> i32;
    }

    pub fn wait(pid: u32, timeout: Option<u64>) -> Result<i32> {
        check(pid)?;
        let deadline = timeout.map(|secs| Instant::now() + Duration::from_secs(secs));
        loop {
            let mut status = 0;
            match unsafe { waitpid(pid as i32, &mut status, NO_HANG) } {
                // A signal death becomes 128 + signal, the number a shell reports,
                // so callers keep one comparison instead of decoding two shapes.
                reaped if reaped > 0 => {
                    let code = if status & 0x7f == 0 { (status >> 8) & 0xff } else { 128 + (status & 0x7f) };
                    return Ok(code);
                }
                0 => {}
                _ => bail!("pid {pid} is not a child of this process"),
            }
            if deadline.is_some_and(|at| Instant::now() >= at) {
                bail!("timeout waiting for pid {pid}; it is still running");
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn alive(pid: u32) -> bool {
        check(pid).is_ok() && unsafe { kill(pid as i32, 0) } == 0
    }

    pub fn parent_pid() -> Option<u32> {
        let parent: u32 = unsafe { getppid() }.try_into().ok()?;
        (parent > 0).then_some(parent)
    }
}
