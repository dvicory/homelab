use crate::{CopyPlan, Result};
use command_group::CommandGroup;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const LIMIT: usize = 1024 * 1024;
static CANCELLED: AtomicBool = AtomicBool::new(false);

pub fn handle_cancellation() {
    extern "C" fn cancel(_: libc::c_int) {
        CANCELLED.store(true, Ordering::Relaxed);
    }
    // Only set a flag in signal context. The normal wait path owns cleanup.
    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
        unsafe {
            libc::signal(signal, cancel as *const () as libc::sighandler_t);
        }
    }
}

// The CLI runs one wrapper at a time. On Linux its orphaned grandchildren
// belong to this thread even if they detached from the original process group.
#[cfg(target_os = "linux")]
fn reap_helpers(grace_until: Instant, deadline: Instant) -> Result<()> {
    // A container monitor can finish after its wrapper. Let it exit on its
    // own, reserving the last 100 ms for killing and reaping real leaks.
    let grace = grace_until.min(deadline - Duration::from_millis(100));
    let mut leaked = false;
    loop {
        let children = std::fs::read_to_string("/proc/thread-self/children")
            .map_err(|_| "cannot account for operation children")?;
        if children.is_empty() {
            break;
        }
        // Signal all outstanding helpers before waiting. Even SIGKILL cannot
        // immediately terminate a task in uninterruptible kernel I/O.
        for child in children.split_whitespace() {
            let pid: libc::pid_t = child.parse().map_err(|_| "invalid child id")?;
            unsafe {
                match libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG) {
                    0 if Instant::now() < grace && !CANCELLED.load(Ordering::Relaxed) => continue,
                    0 => {
                        leaked = true;
                        if libc::kill(pid, libc::SIGKILL) != 0 {
                            return Err("cannot stop operation child");
                        }
                    }
                    -1 => return Err("cannot account for operation child"),
                    _ => (),
                }
            }
        }
        if Instant::now() >= deadline {
            return Err("operation cleanup timed out");
        }
        thread::sleep(Duration::from_millis(5));
    }
    if leaked {
        Err("operation left a running helper")
    } else {
        Ok(())
    }
}

pub fn invoke(
    copy: &CopyPlan,
    operation: &str,
    point: Option<&Value>,
    destination: Option<&Path>,
    receipt: Option<&Value>,
) -> Result<Value> {
    if CANCELLED.load(Ordering::Relaxed) {
        return Err("operation cancelled");
    }
    let executable = copy
        .operations
        .get(operation)
        .ok_or("unsupported operation")?;
    if !executable.is_absolute() {
        return Err("operation path must be absolute");
    }
    let request = json!({
        "version": 1, "state": copy.state, "copy": copy.copy, "target": copy.target,
        "operation": operation, "point": point, "destination": destination, "receipt": receipt
    });
    let data = serde_json::to_vec(&request).map_err(|_| "cannot encode operation")?;
    if data.len() > LIMIT {
        return Err("operation input too large");
    }
    #[cfg(target_os = "linux")]
    if unsafe { libc::prctl(libc::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) } != 0 {
        return Err("cannot supervise operation descendants");
    }
    // Never forward native logs or untrusted diagnostic text to the operator.
    let mut child = Command::new(executable)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .group_spawn()
        .map_err(|_| "cannot start operation")?;
    let mut stdin = child.inner().stdin.take().unwrap();
    let stdout = child.inner().stdout.take().unwrap();
    let input = thread::spawn(move || stdin.write_all(&data));
    let output = thread::spawn(move || {
        let mut buf = Vec::new();
        stdout
            .take((LIMIT + 1) as u64)
            .read_to_end(&mut buf)
            .map(|_| buf)
    });
    let expires = Instant::now() + Duration::from_secs(copy.timeout);
    let outcome = loop {
        if CANCELLED.load(Ordering::Relaxed) {
            break Err("operation cancelled");
        }
        match child.inner().try_wait() {
            Ok(Some(status)) if status.success() => break Ok(()),
            Ok(None) if Instant::now() < expires => {
                thread::sleep(Duration::from_millis(15));
            }
            Ok(None) => break Err("operation timed out"),
            _ => break Err("operation failed"),
        }
    };
    // Linux adopts surviving helpers when the wrapper exits. Elsewhere only
    // the original process group can be stopped, not detached sessions.
    if outcome.is_err() || !cfg!(target_os = "linux") {
        let _ = child.kill();
    }
    let deadline = Instant::now() + Duration::from_millis(250);
    while child
        .inner()
        .try_wait()
        .map_err(|_| "cannot reap operation")?
        .is_none()
    {
        if Instant::now() >= deadline {
            return Err("operation cleanup timed out");
        }
        thread::sleep(Duration::from_millis(5));
    }
    #[cfg(target_os = "linux")]
    let cleanup = reap_helpers(
        if outcome.is_ok() {
            expires
        } else {
            Instant::now()
        },
        deadline,
    );
    outcome?;
    if CANCELLED.load(Ordering::Relaxed) {
        return Err("operation cancelled");
    }
    #[cfg(target_os = "linux")]
    cleanup?;
    loop {
        if Instant::now() >= expires {
            return Err("operation pipes timed out");
        }
        if input.is_finished() && output.is_finished() {
            break;
        }
        thread::sleep(Duration::from_millis(5));
    }
    let written = input.join();
    let read = output.join();
    written
        .map_err(|_| "operation input error")?
        .map_err(|_| "operation input error")?;
    let bytes = read
        .map_err(|_| "operation output error")?
        .map_err(|_| "operation output error")?;
    if bytes.len() > LIMIT {
        return Err("operation output too large");
    }
    let result: Value = serde_json::from_slice(&bytes).map_err(|_| "invalid operation output")?;
    if result["version"] != 1 || result.get("error").is_some() {
        return Err("invalid operation result or version");
    }
    Ok(result)
}
