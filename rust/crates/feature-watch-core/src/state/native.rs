//! Project the lifecycle of one native agent request.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde_json::Value;

use super::process::supervisor_live;
use super::{NativeRef, read_json, text};
use crate::time::parse_rfc3339;

const NATIVE_PENDING_VERSION: u64 = 1;
const NATIVE_REQUEST_VERSION: u64 = 1;
const CONTINUATION_VERSION: u64 = 2;

/// The generation of continuation/<request_id> was cancelled (<request_id>.cancel names it).
fn cancelled(continuation: &Path, request_id: &str, generation: Option<&str>) -> bool {
    generation.is_some_and(|g| {
        fs::read_to_string(continuation.join(format!("{request_id}.cancel")))
            .is_ok_and(|c| c.trim() == g)
    })
}

/// A continuation record of `request_id`: RESUMING, not cancelled, under a live supervisor of its generation.
fn resuming(continuation: &Path, record: &Value, request_id: &str) -> bool {
    record.get("version").and_then(Value::as_u64) == Some(CONTINUATION_VERSION)
        && text(record, "request_id").as_deref() == Some(request_id)
        && text(record, "phase").as_deref() == Some("RESUMING")
        && !cancelled(
            continuation,
            request_id,
            text(record, "generation").as_deref(),
        )
        && supervisor_live(record)
}

/// The request pending.json names is being resumed by its live supervisor (before the resumed runner
/// takes the lock and consumes it).
pub(super) fn pending_resuming(state_dir: &Path) -> bool {
    let dir = state_dir.join("native-agent");
    let Some(Ok(pending)) = read_json(&dir.join("pending.json")) else {
        return false;
    };
    let Some(request_id) = text(&pending, "request_id")
        .filter(|_| pending.get("version").and_then(Value::as_u64) == Some(NATIVE_PENDING_VERSION))
    else {
        return false;
    };
    let Some(Ok(request)) = text(&pending, "request_path").and_then(|p| read_json(Path::new(&p)))
    else {
        return false;
    };
    if request.get("version").and_then(Value::as_u64) != Some(NATIVE_REQUEST_VERSION)
        || text(&request, "request_id").as_deref() != Some(request_id.as_str())
    {
        return false;
    }
    let continuation = dir.join("continuation");
    let Some(Ok(record)) = read_json(&continuation.join(format!("{request_id}.json"))) else {
        return false;
    };
    resuming(&continuation, &record, &request_id)
}

pub(super) struct Native {
    pub(super) reference: Option<NativeRef>,
    pub(super) category: &'static str,
    pub(super) label: String,
    pub(super) created_at: Option<SystemTime>,
    pub(super) files: Vec<PathBuf>,
}

fn role_name(role: Option<&str>) -> &'static str {
    match role {
        Some("designer") => "디자이너",
        Some("validator") => "검증자",
        Some("worker") => "워커",
        Some("reviewer") => "리뷰어",
        Some("fixer") => "수정자",
        _ => "에이전트",
    }
}

/// NATIVE_AGENT_REQUIRED in the feature-recovery.sh order. Err for a record that exists but cannot be read.
pub(super) fn native(state_dir: &Path) -> Result<Native, &'static str> {
    let dir = state_dir.join("native-agent");
    let check = |files: Vec<PathBuf>, reference: Option<NativeRef>| Native {
        reference,
        category: "CHECK_NEEDED",
        label: "실행 확인 필요".into(),
        created_at: None,
        files,
    };
    let pending = match read_json(&dir.join("pending.json")) {
        None => return Ok(check(Vec::new(), None)),
        Some(Err(())) => return Err("NATIVE_RECORD_UNREADABLE"),
        Some(Ok(p)) => p,
    };
    if pending.get("version").and_then(Value::as_u64) != Some(NATIVE_PENDING_VERSION) {
        return Err("NATIVE_RECORD_UNKNOWN_VERSION");
    }
    let Some(request_path) = text(&pending, "request_path").map(PathBuf::from) else {
        return Err("NATIVE_RECORD_UNREADABLE");
    };
    let request = match read_json(&request_path) {
        None => return Ok(check(Vec::new(), None)),
        Some(Err(())) => return Err("NATIVE_RECORD_UNREADABLE"),
        Some(Ok(r)) => r,
    };
    if request.get("version").and_then(Value::as_u64) != Some(NATIVE_REQUEST_VERSION) {
        return Err("NATIVE_RECORD_UNKNOWN_VERSION");
    }
    let request_id = text(&request, "request_id").ok_or("NATIVE_RECORD_UNREADABLE")?;
    if text(&pending, "request_id").as_deref() != Some(request_id.as_str()) {
        return Err("NATIVE_RECORD_CONTRADICTORY");
    }
    let role = text(&request, "role");
    let rstate = text(&request, "state").unwrap_or_default();
    let created_at = text(&request, "created_at").and_then(|t| parse_rfc3339(&t));
    let record_path = dir.join("continuation").join(format!("{request_id}.json"));
    let record = match read_json(&record_path) {
        None => None,
        Some(Err(())) => return Err("NATIVE_RECORD_UNREADABLE"),
        Some(Ok(r)) if r.get("version").and_then(Value::as_u64) != Some(CONTINUATION_VERSION) => {
            return Err("NATIVE_RECORD_UNKNOWN_VERSION");
        }
        Some(Ok(r))
            if text(&r, "request_id").as_deref() != Some(request_id.as_str())
                || text(&r, "generation").is_none() =>
        {
            return Err("NATIVE_RECORD_CONTRADICTORY");
        }
        Some(Ok(r)) => Some(r),
    };
    let mut files = vec![request_path.clone()];
    if record.is_some() {
        files.push(record_path.clone());
    }
    let phase = record
        .as_ref()
        .and_then(|r| text(r, "phase"))
        .unwrap_or_default();
    let outcome = record
        .as_ref()
        .and_then(|r| r.get("outcome"))
        .and_then(|o| text(o, "code"))
        .unwrap_or_default();
    let generation = record.as_ref().and_then(|r| text(r, "generation"));
    let continuation = dir.join("continuation");
    let cancelled = cancelled(&continuation, &request_id, generation.as_deref());
    let reference = |state: &'static str| {
        Some(NativeRef {
            request_id: request_id.clone(),
            role: role.clone(),
            state,
        })
    };
    let who = role_name(role.as_deref());
    let (category, state, label) = if cancelled || (phase == "STOPPED" && outcome == "CANCELLED") {
        ("STOPPED", "CANCELLED", "자동 재개 취소됨".to_string())
    } else if phase == "STOPPED" && outcome == "OWNER_SESSION_GONE" {
        (
            "STOPPED",
            "OWNER_SESSION_GONE",
            "세션 종료로 멈춤".to_string(),
        )
    } else if rstate == "PREPARED" {
        ("NATIVE", "PREPARED", format!("{who} 호출 준비"))
    } else if record
        .as_ref()
        .is_some_and(|r| resuming(&continuation, r, &request_id))
    {
        ("NATIVE", "RESUMING", "결과 반영 후 재개 중".to_string())
    } else if rstate == "RESULT_READY" {
        ("NATIVE", "RESULT_READY", format!("{who} 결과 도착"))
    } else if rstate == "DISPATCHED" {
        ("NATIVE", "DISPATCHED", format!("{who} 결과 대기"))
    } else if rstate == "DISPATCHING" {
        ("NATIVE", "DISPATCHING", format!("{who} 결과 대기"))
    } else {
        return Ok(check(files, reference("UNKNOWN")));
    };
    Ok(Native {
        reference: reference(state),
        category,
        label,
        created_at,
        files,
    })
}
