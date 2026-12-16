//! `host.proc.spawn` — start a process and hand its output to line callbacks.

use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Command, Stdio};
use std::thread;

use anyhow::{Context, Result};
use std::collections::HashMap;
use std::io::Write as _;
use std::sync::{Mutex, OnceLock};

/// Live children by pid, holding the write end of their stdin.
///
/// A process that speaks JSON-RPC needs its stdin written to after it started,
/// which is why `SpawnSpec.stdin` (a one-shot payload) is not enough here.
/// How many pump threads are still running for each pid.
///
/// `wait` returns as soon as the process exits, but its output is delivered by
/// threads that read the pipe to EOF — which happens *after* the exit. Without
/// this count the last lines are lost and the command looks silent.
fn pumps() -> &'static Mutex<HashMap<u32, usize>> {
    static PUMPS: OnceLock<Mutex<HashMap<u32, usize>>> = OnceLock::new();
    PUMPS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Block until every pump thread for `pid` has drained its pipe.
pub fn drain(pid: u32) {
    for _ in 0..200 {
        let busy = pumps()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(&pid)
            .copied()
            .unwrap_or(0);
        if busy == 0 {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

fn note_pump(pid: u32, delta: isize) {
    let mut counts = pumps().lock().unwrap_or_else(|p| p.into_inner());
    let entry = counts.entry(pid).or_insert(0);
    if delta > 0 {
        *entry += 1;
    } else if *entry > 0 {
        *entry -= 1;
    }
}

/// The `Child` handle itself, kept so `wait` can reap it.
///
/// Reopening by pid loses the race when the process exits between the two
/// calls — on Windows that is `ERROR_INVALID_PARAMETER`, and the exit code is
/// gone for good. Holding the handle is the only way to read it reliably.
fn children() -> &'static Mutex<HashMap<u32, std::process::Child>> {
    static CHILDREN: OnceLock<Mutex<HashMap<u32, std::process::Child>>> = OnceLock::new();
    CHILDREN.get_or_init(|| Mutex::new(HashMap::new()))
}

/// `reap`'s answer when the stop button took the child down: distinguishable
/// from a real exit status, which is 0..=255, and from -1, which means "the code
/// was already consumed". The caller's next move is to say "cancelled", not to
/// report an exit code nobody will see.
pub const CANCELLED: i32 = -2;

/// Wait for a spawned child by pid, draining its pipes first.
///
/// `cancelled` is the stop button. It is polled here, not by the caller, because
/// the caller is Lua and it is blocked inside this function — by the time it
/// could check, `sleep 60` has already slept. A true probe kills the child with
/// its tree (bash starts sleep; killing only bash leaves sleep holding the pipe)
/// and answers [`CANCELLED`].
pub fn reap(
    pid: u32,
    timeout: Option<std::time::Duration>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> anyhow::Result<i32> {
    let started = std::time::Instant::now();
    loop {
        if cancelled.is_some_and(|probe| probe()) {
            let _ = crate::proc::kill::kill(pid, true);
            // Reap it ourselves rather than leaving a zombie behind, but do not
            // trust the code: it was killed, -1 means "no exit status".
            let mut all = children().lock().unwrap_or_else(|p| p.into_inner());
            all.remove(&pid);
            drop(all);
            drain(pid);
            return Ok(CANCELLED);
        }
        {
            let mut all = children().lock().unwrap_or_else(|p| p.into_inner());
            if let Some(child) = all.get_mut(&pid) {
                match child.try_wait() {
                    Ok(Some(status)) => {
                        let code = status.code().unwrap_or(-1);
                        all.remove(&pid);
                        // The pipes are still being drained by the pump threads;
                        // the caller's callbacks fire from those, so finishing
                        // first would drop the last lines.
                        drop(all);
                        drain(pid);
                        return Ok(code);
                    }
                    Ok(None) => {}
                    Err(error) => anyhow::bail!("wait pid {pid}: {error}"),
                }
            } else {
                // Already reaped: the code was consumed and is unknown.
                drop(all);
                drain(pid);
                return Ok(-1);
            }
        }
        if let Some(limit) = timeout {
            if started.elapsed() > limit {
                anyhow::bail!("timeout waiting for pid {pid}; it is still running");
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// Everything the child wrote, kept per pid until it is read.
///
/// This exists because a Lua callback cannot run while Lua is blocked inside a
/// host call: the pump thread would have to take the Lua state lock that the
/// caller already holds. Buffering here and reading it after the wait returns
/// is the shape that actually works for a synchronous language.
fn output() -> &'static Mutex<HashMap<u32, (Vec<String>, Vec<String>)>> {
    static OUTPUT: OnceLock<Mutex<HashMap<u32, (Vec<String>, Vec<String>)>>> = OnceLock::new();
    OUTPUT.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Take everything buffered for `pid`. Later calls return nothing.
pub fn take_output(pid: u32) -> (Vec<String>, Vec<String>) {
    output()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&pid)
        .unwrap_or_default()
}

fn push_output(pid: u32, line: &str, is_err: bool) {
    let mut all = output().lock().unwrap_or_else(|p| p.into_inner());
    let slot = all.entry(pid).or_default();
    if is_err {
        slot.1.push(line.to_string());
    } else {
        slot.0.push(line.to_string());
    }
}

fn registry() -> &'static Mutex<HashMap<u32, std::process::ChildStdin>> {
    static LIVE: OnceLock<Mutex<HashMap<u32, std::process::ChildStdin>>> = OnceLock::new();
    LIVE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Write one line to a child's stdin.
pub fn write_line(pid: u32, line: &str) -> Result<()> {
    let mut live = registry().lock().unwrap_or_else(|p| p.into_inner());
    let pipe = live
        .get_mut(&pid)
        .with_context(|| format!("no writable stdin for pid {pid}"))?;
    pipe.write_all(line.as_bytes())
        .with_context(|| format!("writing to pid {pid}"))?;
    pipe.write_all(b"
").with_context(|| format!("writing to pid {pid}"))?;
    pipe.flush().with_context(|| format!("flushing pid {pid}"))?;
    Ok(())
}

// The two callback field types are fixed by the contract; factoring them out
// would make the public struct read worse for the sake of a lint.
#[allow(clippy::type_complexity)]
pub struct SpawnSpec {
    pub exe: String,
    pub args: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    pub stdin: Option<String>,
    pub on_stdout: Option<Box<dyn Fn(&str) + Send + Sync>>,
    pub on_stderr: Option<Box<dyn Fn(&str) + Send + Sync>>,
}

type Sink = Option<Box<dyn Fn(&str) + Send + Sync>>;

/// Returns the pid as soon as the pipes are wired. The child runs on without
/// being waited for, because the Lua side is synchronous: it cannot sit in a
/// poll loop, so output has to arrive through callbacks on reader threads.
pub fn spawn(spec: SpawnSpec) -> Result<u32> {
    let SpawnSpec { exe, args, cwd, env, stdin, on_stdout, on_stderr } = spec;

    let mut command = Command::new(&exe);
    command.args(&args);
    // 空值 = **删掉**这个变量（env_remove），不是"设成空串"。
    //
    // 实测出来的差别：子代理的身份变量要清掉，若设成 "" 它仍是"存在但为空"，
    // 而 `cli.main` 的 session_id() 会把 "" 当成一个会话 id 传下去 →
    // 包账本报 "pack.scope: 会话 id 必须是非空字符串" → 子代理的 packs 全装不上
    // （用户看到的"packs 传了没用"）。cmd 的 `set X=` 是删掉，所以手敲命令反而正常。
    for (key, value) in env.iter() {
        if value.is_empty() {
            command.env_remove(key);
        } else {
            command.env(key, value);
        }
    }
    // 能让子进程说 UTF-8 的运行时，就在这里对齐 —— 调用方显式给了的不覆盖。
    //
    // 只解输出不够：python 读我们写进 stdin 的 JSON 时，默认也按控制台代码页解，
    // 一个中文参数进去就已经歪了。两个方向都对齐，才叫"能传中文"。
    for (key, value) in super::decode::utf8_env() {
        if !env.iter().any(|(have, _)| *have == key) {
            command.env(key, value);
        }
    }
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    if let Some(dir) = &cwd {
        command.current_dir(dir);
    }
    // Null rather than inherit: a child that reads our stdin would eat the
    // CLI's input, and the CLI has no way to ask for it back.
    // Always piped: a JSON-RPC child needs its stdin written after start.
    command.stdin(Stdio::piped());
    // `kill { tree = true }` signals the whole group on POSIX (`kill(-pgid)`),
    // so the child has to lead a group of its own.
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.process_group(0);
    }

    let mut child = command.spawn().with_context(|| format!("starting {exe}"))?;
    let pid = child.id();

    // The write end is kept, not dropped: a JSON-RPC child is written to long
    // after it started. `SpawnSpec.stdin` is the one-shot case, handled below.
    if let Some(pipe) = child.stdin.take() {
        registry()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(child.id(), pipe);
    }

    // A one-shot `stdin` payload is written on a thread: a child that reads only
    // after printing would deadlock against a full pipe if we wrote here.
    if let Some(text) = stdin {
        let pid = child.id();
        thread::spawn(move || {
            let _ = write_line(pid, &text);
        });
    }
    if let Some(pipe) = child.stdout.take() {
        note_pump(pid, 1);
        let owner = pid;
        thread::spawn(move || {
            pump(pipe, on_stdout, owner, false);
            note_pump(owner, -1);
        });
    }
    if let Some(pipe) = child.stderr.take() {
        note_pump(pid, 1);
        let owner = pid;
        thread::spawn(move || {
            pump(pipe, on_stderr, owner, true);
            note_pump(owner, -1);
        });
    }
    children()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(pid, child);
    Ok(pid)
}

/// Reads to EOF even with no callback installed, since a full pipe buffer
/// would otherwise block the child part-way through its run.
fn pump<R: Read>(pipe: R, sink: Sink, owner: u32, is_err: bool) {
    let mut pipe = BufReader::new(pipe);
    let mut line = Vec::new();
    loop {
        line.clear();
        match pipe.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        while line.last().is_some_and(|byte| *byte == b'\n' || *byte == b'\r') {
            line.pop();
        }
        // 按"UTF-8 → 系统 ANSI 代码页 → lossy"解码，见 proc/decode.rs：
        // 一个 Windows 上的 Python 插件写的是 cp936 字节，以前一次 lossy 就把
        // 中文变成了代替符，模型再也还原不回来。
        let text = super::decode::decode(&line);
        push_output(owner, &text, is_err);
        if let Some(sink) = &sink {
            sink(&text);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    fn collect() -> (Arc<Mutex<Vec<String>>>, Sink) {
        let lines = Arc::new(Mutex::new(Vec::new()));
        let sink = lines.clone();
        (lines, Some(Box::new(move |line: &str| sink.lock().unwrap().push(line.to_string()))))
    }

    fn await_lines(lines: &Arc<Mutex<Vec<String>>>, want: usize) -> Vec<String> {
        for _ in 0..400 {
            {
                let got = lines.lock().unwrap();
                if got.len() >= want {
                    return got.clone();
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("wanted {want} lines, got {:?}", lines.lock().unwrap());
    }

    fn shell(script: &str) -> (String, Vec<String>) {
        #[cfg(windows)]
        return ("cmd".into(), vec!["/c".into(), script.into()]);
        #[cfg(unix)]
        return ("sh".into(), vec!["-c".into(), script.into()]);
    }

    fn spec(script: &str) -> SpawnSpec {
        let (exe, args) = shell(script);
        SpawnSpec {
            exe,
            args,
            cwd: None,
            env: Vec::new(),
            stdin: None,
            on_stdout: None,
            on_stderr: None,
        }
    }

    #[test]
    fn stdout_lines_arrive_without_terminators() {
        let (lines, sink) = collect();
        let mut spec = spec("echo one && echo two");
        spec.on_stdout = sink;
        let pid = spawn(spec).unwrap();
        assert!(pid > 0);
        let got = await_lines(&lines, 2);
        let trimmed: Vec<&str> = got.iter().map(|line| line.trim_end()).collect();
        assert_eq!(trimmed, ["one", "two"]);
        assert!(!got.iter().any(|line| line.contains('\r')));
    }

    #[test]
    fn stderr_gets_its_own_callback() {
        let (lines, sink) = collect();
        let mut spec = spec("echo boom>&2");
        spec.on_stderr = sink;
        spawn(spec).unwrap();
        assert_eq!(await_lines(&lines, 1), vec!["boom".to_string()]);
    }

    #[test]
    fn stdin_is_written_then_closed() {
        #[cfg(windows)]
        let (lines, sink) = collect();
        #[cfg(windows)]
        let mut spec = spec("findstr .");
        #[cfg(unix)]
        let (lines, sink) = collect();
        #[cfg(unix)]
        let mut spec = spec("cat");
        spec.stdin = Some("hello\nworld\n".into());
        spec.on_stdout = sink;
        spawn(spec).unwrap();
        assert_eq!(await_lines(&lines, 2), vec!["hello".to_string(), "world".to_string()]);
    }

    #[test]
    fn a_burst_of_output_does_not_deadlock() {
        let (lines, sink) = collect();
        #[cfg(windows)]
        let want = 400;
        #[cfg(unix)]
        let want = 5;
        #[cfg(windows)]
        let mut spec = spec("for /l %i in (1,1,400) do @echo line%i");
        #[cfg(unix)]
        let mut spec = spec("seq 1 5");
        spec.on_stdout = sink;
        spawn(spec).unwrap();
        assert_eq!(await_lines(&lines, want).len(), want);
    }

    #[test]
    fn cwd_and_env_are_applied() {
        let cwd = std::env::temp_dir();
        let (lines, sink) = collect();
        let mut spec = spec("echo %NGU_SPAWN_TEST%&&cd");
        #[cfg(unix)]
        let mut spec = spec("echo $NGU_SPAWN_TEST&&pwd");
        spec.cwd = Some(cwd.to_string_lossy().to_string());
        spec.env = vec![("NGU_SPAWN_TEST".into(), "spawned".into())];
        spec.on_stdout = sink;
        spawn(spec).unwrap();
        let got = await_lines(&lines, 2);
        assert_eq!(got[0], "spawned");
        assert_eq!(
            std::fs::canonicalize(got[1].trim()).unwrap(),
            std::fs::canonicalize(&cwd).unwrap()
        );
    }

    #[test]
    fn a_missing_exe_names_the_exe() {
        let mut spec = spec("");
        spec.exe = "ngu-no-such-binary-here".into();
        let error = spawn(spec).unwrap_err().to_string();
        assert!(error.contains("ngu-no-such-binary-here"), "{error}");
    }
}
