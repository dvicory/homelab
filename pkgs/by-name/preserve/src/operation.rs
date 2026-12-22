use crate::{CopyPlan, Result};
use command_group::CommandGroup;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const LIMIT: usize = 1024 * 1024;

pub fn invoke(
    copy: &CopyPlan,
    operation: &str,
    point: Option<&Value>,
    destination: Option<&Path>,
    receipt: Option<&Value>,
) -> Result<Value> {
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
    let start = Instant::now();
    let outcome = loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break Ok(()),
            Ok(None) if start.elapsed() < Duration::from_secs(copy.timeout) => {
                thread::sleep(Duration::from_millis(15));
            }
            Ok(None) => break Err("operation timed out"),
            _ => break Err("operation failed"),
        }
    };
    // Close inherited pipes held by helpers even if the leader already exited.
    let _ = child.kill();
    let _ = child.wait();
    outcome?;
    while !input.is_finished() || !output.is_finished() {
        if start.elapsed() >= Duration::from_secs(copy.timeout) {
            return Err("operation pipes timed out");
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
