//! Validate runner and continuation process identities.

use std::fs;
use std::path::Path;
use std::process::Command;

use serde_json::Value;

use super::{mtime, text};
use crate::time::parse_lstart;

fn proc_start(pid: i32) -> Option<String> {
    let out = Command::new("ps")
        .env("LC_ALL", "C")
        .args(["-o", "lstart=", "-p", &pid.to_string()])
        .output()
        .ok()?;
    let start = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!start.is_empty()).then_some(start)
}

fn pid_alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

fn pid_of(value: Option<&Value>) -> Option<i32> {
    match value? {
        Value::Number(n) => n.as_i64().and_then(|n| i32::try_from(n).ok()),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

/// Continuation supervisor of the record's own generation is live: kill(pid, 0) succeeds and its
/// lstart equals the recorded one.
pub(super) fn supervisor_live(record: &Value) -> bool {
    let Some(supervisor) = record.get("supervisor") else {
        return false;
    };
    let generation = text(record, "generation");
    let (Some(pid), Some(lstart), true) = (
        pid_of(supervisor.get("pid")),
        supervisor.get("lstart").and_then(Value::as_str),
        generation.is_some() && text(supervisor, "generation") == generation,
    ) else {
        return false;
    };
    pid_alive(pid) && proc_start(pid).as_deref() == Some(lstart)
}

/// Runner lock is live: kill(pid, 0) succeeds and the process started no later than the pid file mtime.
pub(super) fn runner_live(state_dir: &Path) -> bool {
    let pid_file = state_dir.join(".runner.lock").join("pid");
    let Ok(text) = fs::read_to_string(&pid_file) else {
        return false;
    };
    let Some(pid) = text
        .lines()
        .next()
        .and_then(|l| l.trim().parse::<i32>().ok())
    else {
        return false;
    };
    let (Some(written), true) = (mtime(&pid_file), pid_alive(pid)) else {
        return false;
    };
    proc_start(pid)
        .and_then(|s| parse_lstart(&s))
        .is_some_and(|started| started <= written)
}
