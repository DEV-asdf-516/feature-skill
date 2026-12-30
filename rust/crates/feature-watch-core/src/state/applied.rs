//! Identify a source application belonging to this particular run.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde_json::Value;

use super::{read_json, text};
use crate::time::parse_rfc3339;

const USER_ACCEPTANCE_VERSION: u64 = 1;
const FINALIZE_VERSION: u64 = 2;

/// Whether the `result` of the run that started at `run_started_at` reached the source repository:
/// the latest finalize record of this worktree's lifecycle written after the start, else the
/// acceptance record of the current review escalation. None when the records cannot tell.
pub(super) fn source_applied(
    state_dir: &Path,
    result: &str,
    run_started_at: Option<SystemTime>,
) -> Option<bool> {
    let started = run_started_at?;
    let after_start = |record: &Value, key: &str| {
        text(record, key)
            .and_then(|at| parse_rfc3339(&at))
            .is_some_and(|at| at >= started)
    };
    let Some(Ok(meta)) = read_json(&state_dir.join("feature.json")) else {
        return None;
    };
    let (Some(source), Some(id), Some(worktree)) = (
        text(&meta, "source_root"),
        text(&meta, "feature"),
        text(&meta, "worktree"),
    ) else {
        return None;
    };
    let work_dir = state_dir
        .strip_prefix(fs::canonicalize(&worktree).ok()?)
        .ok()?;
    let escalation_id = match read_json(&state_dir.join("review-escalation-resume.json")) {
        Some(Ok(record)) => text(&record, "escalation_id"),
        _ => None,
    };
    let unapproved = result == "USER_ACCEPTED_UNAPPROVED";
    let approval = if unapproved {
        "USER_ACCEPTED_UNAPPROVED"
    } else {
        "APPROVED"
    };
    let archive = Path::new(&source)
        .join(work_dir)
        .join("archive/worktree")
        .join(&id);
    let mut stamps: Vec<PathBuf> = match fs::read_dir(&archive) {
        Ok(entries) => entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_dir())
            .collect(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(_) => return None,
    };
    stamps.sort();
    let mut finalized = None;
    for dir in stamps.iter().rev() {
        let Some(Ok(record)) = read_json(&dir.join("finalize.json")) else {
            return None;
        };
        if record.get("version").and_then(Value::as_u64) != Some(FINALIZE_VERSION) {
            return None;
        }
        // Only a record that is provably another run's is skipped; a missing or unreadable binding
        // field could be this run's record, so the outcome is unknown.
        let (Some(named), Some(created), Some(approved), Some(updated)) = (
            text(&record, "worktree"),
            text(&record, "bootstrap_created_at"),
            text(&record, "approval"),
            text(&record, "updated_at").and_then(|at| parse_rfc3339(&at)),
        ) else {
            return None;
        };
        let accepted = record
            .get("acceptance")
            .and_then(|a| text(a, "escalation_id"));
        if unapproved && approved == approval && accepted.is_none() {
            return None;
        }
        let bound = named == worktree
            && Some(created) == text(&meta, "created_at")
            && approved == approval
            && (!unapproved || (escalation_id.is_some() && accepted == escalation_id))
            && updated >= started;
        if bound {
            finalized = Some(text(&record, "status"));
            break;
        }
    }
    // finalize.json statuses feature-worktree.sh writes; a bound record with any other or no status
    // tells nothing, unlike no bound record at all.
    match finalized.map(|status| status.as_deref().map(str::to_string)) {
        None => {}
        Some(Some(status)) => match status.as_str() {
            "APPLIED" | "APPLIED_CLEANUP_INCOMPLETE" | "FINALIZED" | "APPLIED_UNAPPROVED" => {
                return Some(true);
            }
            "ABANDONED" | "CONFLICT" | "FAILED" => {}
            _ => return None,
        },
        Some(None) => return None,
    }
    if !unapproved {
        return Some(false);
    }
    let Some(Ok(acceptance)) = read_json(&state_dir.join("user-acceptance.json")) else {
        return None;
    };
    let bound = acceptance.get("version").and_then(Value::as_u64) == Some(USER_ACCEPTANCE_VERSION)
        && escalation_id.is_some()
        && text(&acceptance, "escalation_id") == escalation_id
        && after_start(&acceptance, "recorded_at");
    match (bound, text(&acceptance, "apply_status").as_deref()) {
        (true, Some("APPLIED_UNAPPROVED")) => Some(true),
        (true, Some("NOT_APPLIED")) => Some(false),
        _ => None,
    }
}
