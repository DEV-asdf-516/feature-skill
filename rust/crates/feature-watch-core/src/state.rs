//! One feature's records (run-state, wait records, decision ledger, native records, runner lock, units)
//! turned into a display category, times, unit progress and a fixed-phrase label. Read-only.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde_json::Value;
use sha2::{Digest as _, Sha256};

use crate::time::{parse_local, parse_rfc3339};

mod applied;
mod ledger;
mod native;
mod process;
mod units;
mod wait;

use applied::source_applied;
use ledger::{decisions, ledger, read_ledger};
use native::{native, pending_resuming};
use process::runner_live;
use units::progress;
pub use units::unit_spec_hash;
use wait::wait_record;

const RUN_STATE_VERSION: u64 = 1;
pub const UNREADABLE_LABEL: &str = "상태 기록을 읽을 수 없어요";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NativeRef {
    pub request_id: String,
    pub role: Option<String>,
    pub state: &'static str,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Times {
    pub run_started_at: Option<SystemTime>,
    pub state_since: Option<SystemTime>,
    pub last_activity_at: Option<SystemTime>,
    pub total_elapsed_sec: Option<u64>,
    pub state_elapsed_sec: Option<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Progress {
    pub done: usize,
    pub total: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Finished {
    pub result: String,
    pub at: Option<SystemTime>,
    /// Whether this run's result was applied to the source repository; None when the records cannot tell.
    pub source_applied: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FeatureState {
    pub category: &'static str,
    pub status: Option<String>,
    pub stage: Option<String>,
    pub reason: Option<String>,
    pub native: Option<NativeRef>,
    pub label: String,
    pub attention: bool,
    pub times: Times,
    pub progress: Option<Progress>,
    pub finished: Option<Finished>,
    /// Text of the run's first valid history at; identifies the run.
    pub run_id: Option<String>,
    /// event_id, escalation_id or recorded_at of the current wait record.
    pub wait_identity: Option<String>,
    /// Opaque IDs for live questions emitted independently of the runner status.
    pub pending_questions: Vec<String>,
}

/// The row of a feature whose records cannot be read, with the reason code.
pub fn unreadable(reason: &str) -> FeatureState {
    FeatureState {
        category: "UNREADABLE",
        status: None,
        stage: None,
        reason: Some(reason.to_string()),
        native: None,
        label: UNREADABLE_LABEL.to_string(),
        attention: false,
        times: Times::default(),
        progress: None,
        finished: None,
        run_id: None,
        wait_identity: None,
        pending_questions: Vec::new(),
    }
}

struct Entry {
    stage: Option<String>,
    status: Option<String>,
    reason: Option<String>,
    at: Option<SystemTime>,
    at_text: Option<String>,
}

impl Entry {
    fn same_state(&self, other: &Entry) -> bool {
        self.stage == other.stage && self.status == other.status
    }
}

/// None only when the file does not exist; any other read failure is Some(Err).
fn read_json(path: &Path) -> Option<Result<Value, ()>> {
    match fs::read(path) {
        Ok(bytes) => Some(serde_json::from_slice(&bytes).map_err(|_| ())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => Some(Err(())),
    }
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key)?.as_str().map(str::to_string)
}

fn mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Keys sorted, no whitespace: the same bytes as jq -Sc for integer and string values.
pub fn canonical_json(value: &Value) -> String {
    let mut out = String::new();
    write_canonical(value, &mut out);
    out
}

fn write_canonical(value: &Value, out: &mut String) {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push('{');
            for (i, key) in keys.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&Value::from(key.as_str()).to_string());
                out.push(':');
                write_canonical(&map[key], out);
            }
            out.push('}');
        }
        Value::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical(item, out);
            }
            out.push(']');
        }
        scalar => out.push_str(&scalar.to_string()),
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn answer_label(stage: Option<&str>, reason: Option<&str>) -> &'static str {
    match reason.unwrap_or_default() {
        r if r.starts_with("DOC_GAP") || r.starts_with("SCOPE") => "계약 범위 확인 필요",
        "UNDECIDED" | "REVIEW_DOC_GAP" => "계약 범위 확인 필요",
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" if stage == Some("design") => "설계 판단 필요",
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" => "구현 계약 판단 필요",
        "REVIEW_ESCALATION" => "리뷰 판단 필요",
        _ => "답변 필요",
    }
}

fn running_label(stage: Option<&str>, progress: Option<Progress>) -> String {
    match stage.unwrap_or_default() {
        "preflight" => "시작 준비 중".into(),
        "design" => "설계 합의 중".into(),
        "impl" => "구현 계약 합의 중".into(),
        "worker" => match progress {
            Some(p) => format!("{}개 중 {}개 구현 완료", p.total, p.done),
            None => "구현 중".into(),
        },
        "doc-gap" => "계약 보완 반영 중".into(),
        "review" => "리뷰 중".into(),
        "verify" => "최종 검증 중".into(),
        _ => "실행 중".into(),
    }
}

fn secs_between(from: Option<SystemTime>, to: SystemTime) -> Option<u64> {
    to.duration_since(from?).ok().map(|d| d.as_secs())
}

/// Only the question ID and lifecycle are read. Question text does not leave Claude.
fn pending_questions(state_dir: &Path, run_id: Option<&str>) -> Vec<String> {
    let Some(run_id) = run_id else {
        return Vec::new();
    };
    let mut pending = fs::read_dir(state_dir.join("user-questions"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            if !entry.file_type().ok()?.is_file() || entry.metadata().ok()?.len() > 4096 {
                return None;
            }
            let name = entry.file_name();
            let id = name.to_str()?.strip_suffix(".json")?;
            if id.len() != 64
                || !id
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                return None;
            }
            let r = read_json(&entry.path())?.ok()?;
            (r.get("version").and_then(Value::as_u64) == Some(1)
                && r.get("state").and_then(Value::as_str) == Some("pending")
                && r.get("run_id").and_then(Value::as_str) == Some(run_id))
            .then(|| id.to_string())
        })
        .collect::<Vec<_>>();
    pending.sort_unstable();
    pending
}

/// Classifies the feature whose state lives in `state_dir` (<worktree>/<WORK_DIR>) at `now`.
/// Err carries the reason code of a record that cannot be read.
pub fn classify(state_dir: &Path, now: SystemTime) -> Result<FeatureState, &'static str> {
    let raw_run = fs::read(state_dir.join("run-state.json")).map_err(|_| "RUN_STATE_UNREADABLE")?;
    let run_state: Value = serde_json::from_slice(&raw_run).map_err(|_| "RUN_STATE_UNREADABLE")?;
    if run_state.get("version").and_then(Value::as_u64) != Some(RUN_STATE_VERSION) {
        return Err("RUN_STATE_UNKNOWN_VERSION");
    }
    // write_state appends the entry it publishes, so a run-state without a history is not a runner record.
    let Some(items) = run_state
        .get("history")
        .and_then(Value::as_array)
        .filter(|items| !items.is_empty())
    else {
        return Err("RUN_STATE_CONTRADICTORY");
    };
    let history: Vec<Entry> = items
        .iter()
        .map(|e| {
            let at_text = text(e, "at");
            Entry {
                stage: text(e, "stage"),
                status: text(e, "status"),
                reason: text(e, "reason"),
                at: at_text.as_deref().and_then(parse_local),
                at_text,
            }
        })
        .collect();
    let stage = text(&run_state, "stage");
    let status = text(&run_state, "status");
    let reason = text(&run_state, "reason");
    // write_state appends the entry it publishes, so the top-level fields equal the last entry.
    if let Some(last) = history.last()
        && (last.stage != stage || last.status != status || last.reason != reason)
    {
        return Err("RUN_STATE_CONTRADICTORY");
    }
    let (progress, done_files) = progress(state_dir);

    // A history whose times go backwards makes every derived time unresolved.
    let ordered = history
        .iter()
        .filter_map(|e| e.at)
        .collect::<Vec<_>>()
        .windows(2)
        .all(|w| w[0] <= w[1]);
    let first = history.iter().find(|e| e.at.is_some());
    let run_id = first.and_then(|e| e.at_text.clone());
    let run_started_at = first.and_then(|e| e.at).filter(|_| ordered);

    // Trailing run of entries with the current stage and status (and reason, when it is the only identity).
    let by_reason = |e: &Entry, last: &Entry| e.same_state(last) && e.reason == last.reason;
    let trailing_start = |with_reason: bool| -> Option<&Entry> {
        let last = history.last()?;
        let mut start = last;
        for e in history.iter().rev() {
            if if with_reason {
                by_reason(e, last)
            } else {
                e.same_state(last)
            } {
                start = e;
            } else {
                break;
            }
        }
        Some(start)
    };

    let closure_label = |record: &Value| match record.get("version").and_then(Value::as_u64) {
        Some(1) => text(record, "successor")
            .filter(|name| {
                !name.is_empty()
                    && name.len() <= 80
                    && name
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
            })
            .map(|name| ("SUPERSEDED", format!("{name}에서 대체 완료"))),
        Some(2) if record.get("user_confirmed").and_then(Value::as_bool) == Some(true) => {
            Some(("USER_CONFIRMED", "사용자 확인으로 종료".into()))
        }
        _ => None,
    };
    // The owner's Watch-only closure is tied to the stopped run, not to a reusable feature ID.
    // If the runner publishes anything new, the original classification takes precedence again.
    if ordered
        && matches!(
            status.as_deref(),
            Some("NEED_DOCS" | "NEED_USER" | "ENV_ERROR")
        )
        && let Some(Ok(closure)) = read_json(&state_dir.join("watch-superseded.json"))
        && text(&closure, "run_state_sha256").as_deref() == Some(sha256_hex(&raw_run).as_str())
        && let Some((result, label)) = closure_label(&closure)
        && let Some(closed) = text(&closure, "closed_at").and_then(|at| parse_rfc3339(&at))
        && history
            .last()
            .and_then(|entry| entry.at)
            .is_some_and(|last| last <= closed)
        && !runner_live(state_dir)
    {
        return Ok(FeatureState {
            category: "FINISHED",
            status: Some(result.into()),
            stage: None,
            reason: None,
            native: None,
            label,
            attention: false,
            times: Times {
                run_started_at,
                state_since: Some(closed),
                last_activity_at: Some(closed),
                total_elapsed_sec: secs_between(run_started_at, closed),
                state_elapsed_sec: Some(0),
            },
            progress,
            finished: Some(Finished {
                result: result.into(),
                at: Some(closed),
                source_applied: None,
            }),
            run_id,
            wait_identity: None,
            pending_questions: Vec::new(),
        });
    }

    let ledger_file = read_ledger(state_dir);
    let mut files: Vec<PathBuf> = vec![state_dir.join("usage.jsonl")];
    let mut wait_identity = None;
    let mut native_ref = None;
    let mut finished = None;
    let mut state_since = trailing_start(false).and_then(|e| e.at);
    let mut wait_started = None;
    let (category, label, attention) = match status.as_deref() {
        Some("NATIVE_AGENT_REQUIRED") => {
            let found = native(state_dir)?;
            files.extend(found.files);
            native_ref = found.reference;
            if let Some(created) = found.created_at {
                state_since = state_since.map(|s| s.max(created));
            }
            (found.category, found.label, false)
        }
        Some("NEED_USER") => {
            let needed = || {
                (
                    "ANSWER_NEEDED",
                    answer_label(stage.as_deref(), reason.as_deref()).to_string(),
                    true,
                )
            };
            let stop = items.last().unwrap_or(&Value::Null);
            let ledger_file = ledger_file
                .as_ref()
                .map(|raw| raw.as_deref())
                .map_err(|e| *e);
            match wait_record(
                state_dir,
                stage.as_deref(),
                reason.as_deref(),
                stop,
                &run_state["next_action"],
                ledger_file,
            )? {
                Some(wait) => {
                    state_since = wait.recorded_at.and_then(|recorded| {
                        history
                            .iter()
                            .filter(|e| {
                                e.status.as_deref() == Some("NEED_USER") && e.stage == stage
                            })
                            .filter_map(|e| e.at)
                            .find(|at| *at >= recorded)
                    });
                    wait_started = state_since;
                    wait_identity = Some(wait.identity);
                    match wait.settled {
                        Some(label) => ("DOCS_WAIT", label.to_string(), false),
                        None => needed(),
                    }
                }
                None => {
                    state_since = trailing_start(true).and_then(|e| e.at);
                    needed()
                }
            }
        }
        Some("ENV_ERROR") => ("ERROR", "실행 환경 오류".to_string(), true),
        Some("NEED_DOCS") => {
            state_since = trailing_start(true).and_then(|e| e.at);
            let label = match reason.as_deref() {
                Some("DECISION_CONTRACT_CONFLICT") => "계약과 답변 대조 필요",
                _ => "문서 작업 대기",
            };
            ("DOCS_WAIT", label.to_string(), false)
        }
        Some(result @ ("DONE" | "USER_ACCEPTED_UNAPPROVED")) => {
            let applied = source_applied(state_dir, result, run_started_at);
            files.push(state_dir.join("user-acceptance.json"));
            finished = Some(Finished {
                result: result.to_string(),
                at: state_since,
                source_applied: applied,
            });
            let label = match (result, applied) {
                ("DONE", Some(true)) => "완료, 원본 반영됨",
                ("DONE", _) => "완료",
                (_, Some(true)) => "리뷰 미승인 수용, 원본 반영됨",
                (_, _) => "리뷰 미승인 수용으로 종료",
            };
            ("FINISHED", label.to_string(), false)
        }
        _ => {
            if status.as_deref() == Some("RUNNING")
                && (runner_live(state_dir) || pending_resuming(state_dir))
            {
                ("RUNNING", running_label(stage.as_deref(), progress), false)
            } else {
                ("CHECK_NEEDED", "실행 확인 필요".to_string(), false)
            }
        }
    };

    files.extend(done_files);
    // A recorded answer of this run is activity; rewriting the file or other lines is not.
    let answered = run_started_at.and_then(|started| {
        let raw = ledger_file.as_ref().ok()?.as_deref();
        let lines = ledger(raw).unwrap_or_default();
        decisions(&lines)
            .into_iter()
            .filter(|(_, _, accepted)| *accepted)
            .map(|(_, line, _)| line)
            .filter_map(|line| parse_rfc3339(&text(line, "recorded_at")?))
            .filter(|at| *at >= started)
            .max()
    });
    let changed = history
        .iter()
        .enumerate()
        .rev()
        .find(|(i, e)| *i == 0 || !by_reason(e, &history[i - 1]))
        .and_then(|(_, e)| e.at);
    let last_activity_at = files
        .iter()
        .filter_map(|f| mtime(f))
        .chain(changed)
        .chain(wait_started)
        .chain(answered)
        .max()
        .filter(|_| ordered);
    let state_since = state_since.filter(|_| ordered);
    let end = match &finished {
        Some(f) => f.at,
        None => Some(now),
    };
    let elapsed = |from: Option<SystemTime>| end.and_then(|end| secs_between(from, end));
    let pending_questions = pending_questions(state_dir, run_id.as_deref());
    Ok(FeatureState {
        category,
        status,
        stage,
        reason,
        native: native_ref,
        label,
        attention: attention || !pending_questions.is_empty(),
        times: Times {
            run_started_at,
            state_since,
            last_activity_at,
            total_elapsed_sec: elapsed(run_started_at),
            state_elapsed_sec: elapsed(state_since),
        },
        progress,
        finished,
        run_id,
        wait_identity,
        pending_questions,
    })
}
