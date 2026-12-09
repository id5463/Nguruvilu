//! `host.proc.kill` — end a process, optionally with everything it started.
//!
//! Killing only the direct child leaves grandchildren running and holding the
//! pipes — bash starts cargo, cargo starts rustc — so `tree` is the ordinary
//! case, not the exotic one.

use std::process::Command;

use anyhow::{bail, Context, Result};

/// End `pid`, and with `tree`, every process it started.
///
/// A process that is already gone is `Ok`: the caller asked for it to not be
/// running, and it is not. A process that survives SIGKILL is an error, because
/// that is the one case the caller has to be told about.
pub fn kill(pid: u32, tree: bool) -> Result<()> {
    // POSIX reads a zero target as "my own process group": an unguarded tree
    // kill here would end the host itself.
    if pid == 0 {
        bail!("refusing to kill pid 0, which names the caller's own process group");
    }
    #[cfg(windows)]
    return on_windows(pid, tree);
    #[cfg(unix)]
    return on_posix(pid, tree);
    #[cfg(not(any(windows, unix)))]
    bail!("no implementation of host.proc.kill for this platform");
}

#[cfg(windows)]
fn on_windows(pid: u32, tree: bool) -> Result<()> {
    // taskkill answers 128 for "no such process", which is the state asked for.
    const GONE: i32 = 128;
    let output = taskkill(pid, tree)?;
    if output.status.success() || output.status.code() == Some(GONE) {
        return Ok(());
    }
    // One resisting descendant makes `/T` exit non-zero after the target
    // itself is already dead, so the target is the thing re-checked.
    if tree {
        let alone = taskkill(pid, false)?;
        if alone.status.success() || alone.status.code() == Some(GONE) {
            return Ok(());
        }
    }
    // taskkill prints in the OEM code page and this decodes as UTF-8, so the
    // words can come out mangled; the pid inside them still does not.
    let bytes = if output.stderr.is_empty() { &output.stdout } else { &output.stderr };
    bail!("taskkill /PID {pid} failed: {}", String::from_utf8_lossy(bytes).trim());
}

#[cfg(windows)]
fn taskkill(pid: u32, tree: bool) -> Result<std::process::Output> {
    // Going through SystemRoot stops a same-named file planted on PATH from
    // deciding whether a process dies.
    let exe = std::env::var_os("SystemRoot")
        .map(|root| std::path::Path::new(&root).join("System32").join("taskkill.exe"))
        .unwrap_or_else(|| "taskkill".into());
    let mut command = Command::new(exe);
    command.arg("/F");
    if tree {
        command.arg("/T");
    }
    command
        .args(["/PID", &pid.to_string()])
        .output()
        .with_context(|| format!("running taskkill on pid {pid}"))
}

#[cfg(unix)]
fn on_posix(pid: u32, tree: bool) -> Result<()> {
    // A negative target names the process group, which exists only because
    // spawn made the child a group leader; the bare pid covers the rest.
    if tree && signal(&format!("-{pid}"))? {
        return Ok(());
    }
    if signal(&pid.to_string())? || !exists(pid) {
        return Ok(());
    }
    bail!("pid {pid} survived SIGKILL (owned by another user?)");
}

#[cfg(unix)]
fn signal(target: &str) -> Result<bool> {
    let output = Command::new("kill")
        .args(["-KILL", "--", target])
        .output()
        .with_context(|| format!("running kill -KILL {target}"))?;
    Ok(output.status.success())
}

#[cfg(unix)]
fn exists(pid: u32) -> bool {
    // `kill -0` cannot tell "gone" from "not mine", and a process we may not
    // signal still has to be reported as alive.
    Command::new("ps")
        .args(["-o", "pid=", "-p", &pid.to_string()])
        .output()
        .is_ok_and(|output| output.status.success() && !output.stdout.is_empty())
}

#[cfg(test)]
mod tests {
    use super::kill;
    use std::process::{Child, Command, Stdio};
    use std::thread::sleep;
    use std::time::Duration;

    fn sleeper() -> Child {
        #[cfg(windows)]
        let (exe, args) = ("cmd", vec!["/c", "ping", "-n", "30", "127.0.0.1"]);
        #[cfg(unix)]
        let (exe, args) = ("sleep", vec!["30"]);
        Command::new(exe).args(args).stdout(Stdio::null()).spawn().unwrap()
    }

    // Neither taskkill nor SIGKILL waits for the target to be reaped, so
    // polling is part of the assertion rather than a workaround.
    fn ended(child: &mut Child) -> bool {
        (0..100).any(|_| {
            sleep(Duration::from_millis(50));
            child.try_wait().unwrap().is_some()
        })
    }

    #[test]
    fn kill_ends_a_running_process_and_tolerates_a_gone_one() {
        let mut child = sleeper();
        let pid = child.id();
        kill(pid, false).unwrap();
        assert!(ended(&mut child), "pid {pid} outlived kill");
        child.wait().unwrap();
        kill(pid, false).unwrap();
        kill(pid, true).unwrap();
    }
}
