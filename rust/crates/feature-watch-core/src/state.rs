//! One feature's records (run-state, wait records, decision ledger, native records, runner lock, units)
//! turned into a display category, times, unit progress and a fixed-phrase label. Read-only.

use std::fs;
use std::io::{BufRead as _, BufReader};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::SystemTime;

use serde_json::Value;
use sha2::{Digest as _, Sha256};

use crate::time::{parse_local, parse_lstart, parse_rfc3339};

const RUN_STATE_VERSION: u64 = 1;
const WAIT_RECORD_VERSION: u64 = 2;
const NATIVE_PENDING_VERSION: u64 = 1;
const NATIVE_REQUEST_VERSION: u64 = 1;
const CONTINUATION_VERSION: u64 = 2;
const UNIT_DONE_VERSION: u64 = 2;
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

fn read_json(path: &Path) -> Option<Result<Value, ()>> {
    let bytes = fs::read(path).ok()?;
    Some(serde_json::from_slice(&bytes).map_err(|_| ()))
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key)?.as_str().map(str::to_string)
}

fn mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).and_then(|m| m.modified()).ok()
}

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

/// Continuation supervisor is live: kill(pid, 0) succeeds and its lstart equals the recorded one.
fn supervisor_live(record: &Value) -> bool {
    let Some(supervisor) = record.get("supervisor") else {
        return false;
    };
    let (Some(pid), Some(lstart)) = (
        pid_of(supervisor.get("pid")),
        supervisor.get("lstart").and_then(Value::as_str),
    ) else {
        return false;
    };
    pid_alive(pid) && proc_start(pid).as_deref() == Some(lstart)
}

/// Runner lock is live: kill(pid, 0) succeeds and the process started no later than the pid file mtime.
fn runner_live(state_dir: &Path) -> bool {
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

/// unit_spec_hash: SHA-256 of jq -Sc output of the unit record (with its newline).
pub fn unit_spec_hash(unit: &Value) -> String {
    let mut text = canonical_json(unit);
    text.push('\n');
    Sha256::digest(text.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// M of N from runner records only; null when the unit list is missing or unreadable.
fn progress(state_dir: &Path) -> Option<Progress> {
    let lock = state_dir.join("implementation-units.lock.json");
    let manifest = if lock.is_file() {
        lock
    } else {
        state_dir.join("implementation-units.json")
    };
    let manifest = read_json(&manifest)?.ok()?;
    let units = manifest.get("units")?.as_array()?;
    let done = units
        .iter()
        .filter(|unit| {
            let Some(id) = unit.get("id").and_then(Value::as_str) else {
                return false;
            };
            let dir = state_dir.join("units").join(id);
            let Some(Ok(record)) = read_json(&dir.join("done.json")) else {
                return false;
            };
            let fingerprint = read_json(&dir.join("contract").join("contract.json"))
                .and_then(Result::ok)
                .and_then(|c| text(&c, "fingerprint"));
            record.get("version").and_then(Value::as_u64) == Some(UNIT_DONE_VERSION)
                && text(&record, "unit_id").as_deref() == Some(id)
                && text(&record, "worker_status").as_deref() == Some("DONE")
                && text(&record, "targeted_test_status").as_deref() == Some("PASS")
                && text(&record, "spec_hash") == Some(unit_spec_hash(unit))
                && text(&record, "unit_contract_fingerprint")
                    .is_some_and(|f| !f.is_empty() && Some(&f) == fingerprint.as_ref())
        })
        .count();
    Some(Progress {
        done,
        total: units.len(),
    })
}

struct Wait {
    identity: String,
    recorded_at: Option<SystemTime>,
    answered: bool,
}

fn collapse(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn real_answer(line: &Value) -> bool {
    line.get("answer").and_then(Value::as_str).is_some_and(|a| {
        let a = a.trim();
        !(a.len() >= 2
            && a.starts_with('<')
            && a.ends_with('>')
            && !a[1..a.len() - 1].contains(['<', '>']))
    })
}

fn ledger(state_dir: &Path) -> Vec<Option<Value>> {
    let Ok(file) = fs::File::open(state_dir.join("decisions.jsonl")) else {
        return Vec::new();
    };
    BufReader::new(file)
        .lines()
        .map(|line| line.ok().and_then(|l| serde_json::from_str(&l).ok()))
        .collect()
}

fn is_decision(line: &Value, scope: &str, kinds: &[&str], key: &str) -> bool {
    text(line, "type").as_deref() == Some("USER_DECISION")
        && text(line, "scope").as_deref() == Some(scope)
        && line.get("link").is_some_and(|l| {
            text(l, "kind").is_some_and(|k| kinds.contains(&k.as_str()))
                && text(l, "key").as_deref() == Some(key)
        })
}

/// The runner's own wait record of a NEED_USER stop, counted only when readable, version 2 and WAITING_USER.
fn wait_record(state_dir: &Path, stage: Option<&str>, reason: Option<&str>) -> Option<Wait> {
    let reason = reason?;
    let file = match reason {
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" => match stage? {
            target @ ("design" | "impl") => format!("user-escalation-resume-{target}.json"),
            _ => return None,
        },
        "UNDECIDED" | "REVIEW_DOC_GAP" => "doc-gap-resume.json".to_string(),
        "REVIEW_ESCALATION" => "review-escalation-resume.json".to_string(),
        _ => return None,
    };
    let record = read_json(&state_dir.join(file))?.ok()?;
    if record.get("version").and_then(Value::as_u64) != Some(WAIT_RECORD_VERSION)
        || text(&record, "next_step").as_deref() != Some("WAITING_USER")
    {
        return None;
    }
    let recorded = text(&record, "recorded_at");
    let identity = text(&record, "event_id")
        .or_else(|| text(&record, "escalation_id"))
        .or_else(|| recorded.clone())?;
    let lines = ledger(state_dir);
    let answered = match reason {
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" => {
            let target = stage.unwrap_or_default();
            let skip = record
                .get("journal_lines")
                .and_then(Value::as_u64)
                .unwrap_or(u64::MAX) as usize;
            let issues = record
                .get("issues")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            !issues.is_empty()
                && issues.iter().all(|issue| {
                    let (Some(id), Some(question)) = (text(issue, "id"), text(issue, "question"))
                    else {
                        return false;
                    };
                    let question = collapse(&question);
                    !question.is_empty()
                        && lines.iter().skip(skip).flatten().any(|line| {
                            is_decision(line, target, &["ESCALATION"], &id)
                                && real_answer(line)
                                && text(line, "question")
                                    .is_some_and(|q| collapse(&q).contains(&question))
                        })
                })
        }
        "UNDECIDED" | "REVIEW_DOC_GAP" => {
            let gaps = record
                .get("gaps")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            !gaps.is_empty()
                && gaps.iter().all(|gap| {
                    let Some(tag) = text(gap, "tag") else {
                        return false;
                    };
                    lines.iter().flatten().any(|line| {
                        is_decision(line, "impl", &["WORKER_GAP", "REVIEW_ISSUE"], &tag)
                            && real_answer(line)
                            && line
                                .get("answer")
                                .and_then(Value::as_str)
                                .is_some_and(|a| !a.trim().is_empty())
                    })
                })
        }
        _ => false,
    };
    Some(Wait {
        identity,
        recorded_at: recorded.as_deref().and_then(parse_rfc3339),
        answered,
    })
}

struct Native {
    reference: Option<NativeRef>,
    category: &'static str,
    label: String,
    created_at: Option<SystemTime>,
    files: Vec<PathBuf>,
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
fn native(state_dir: &Path) -> Result<Native, &'static str> {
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
    let cancelled = generation.is_some_and(|g| {
        fs::read_to_string(
            dir.join("continuation")
                .join(format!("{request_id}.cancel")),
        )
        .is_ok_and(|c| c.trim() == g)
    });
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
    } else if phase == "RESUMING" && record.as_ref().is_some_and(supervisor_live) {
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

/// Classifies the feature whose state lives in `state_dir` (<worktree>/<WORK_DIR>) at `now`.
/// Err carries the reason code of a record that cannot be read.
pub fn classify(state_dir: &Path, now: SystemTime) -> Result<FeatureState, &'static str> {
    let run_state = match read_json(&state_dir.join("run-state.json")) {
        None | Some(Err(())) => return Err("RUN_STATE_UNREADABLE"),
        Some(Ok(v)) => v,
    };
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
    let progress = progress(state_dir);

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

    let mut files: Vec<PathBuf> = vec![state_dir.join("usage.jsonl")];
    let mut wait_identity = None;
    let mut native_ref = None;
    let mut finished = None;
    let mut state_since = trailing_start(false).and_then(|e| e.at);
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
        Some("NEED_USER") => match wait_record(state_dir, stage.as_deref(), reason.as_deref()) {
            Some(wait) => {
                state_since = wait.recorded_at.and_then(|recorded| {
                    history
                        .iter()
                        .filter(|e| e.status.as_deref() == Some("NEED_USER") && e.stage == stage)
                        .filter_map(|e| e.at)
                        .find(|at| *at >= recorded)
                });
                wait_identity = Some(wait.identity);
                if wait.answered {
                    ("DOCS_WAIT", "답변 기록됨, 재실행 대기".to_string(), false)
                } else {
                    (
                        "ANSWER_NEEDED",
                        answer_label(stage.as_deref(), reason.as_deref()).to_string(),
                        true,
                    )
                }
            }
            None => {
                state_since = trailing_start(true).and_then(|e| e.at);
                (
                    "ANSWER_NEEDED",
                    answer_label(stage.as_deref(), reason.as_deref()).to_string(),
                    true,
                )
            }
        },
        Some("ENV_ERROR") => ("ERROR", "실행 환경 오류".to_string(), true),
        Some("NEED_DOCS") => {
            state_since = trailing_start(true).and_then(|e| e.at);
            ("DOCS_WAIT", "문서 작업 대기".to_string(), false)
        }
        Some(result @ ("DONE" | "USER_ACCEPTED_UNAPPROVED")) => {
            finished = Some(Finished {
                result: result.to_string(),
                at: state_since,
            });
            let label = if result == "DONE" {
                "완료"
            } else {
                "리뷰 미승인 수용으로 종료"
            };
            ("FINISHED", label.to_string(), false)
        }
        _ => {
            let supervised = fs::read_dir(state_dir.join("native-agent").join("continuation"))
                .map(|entries| {
                    entries.flatten().any(|e| {
                        e.path().extension().is_some_and(|x| x == "json")
                            && read_json(&e.path())
                                .and_then(Result::ok)
                                .is_some_and(|r| supervisor_live(&r))
                    })
                })
                .unwrap_or(false);
            if status.as_deref() == Some("RUNNING") && (runner_live(state_dir) || supervised) {
                ("RUNNING", running_label(stage.as_deref(), progress), false)
            } else {
                ("CHECK_NEEDED", "실행 확인 필요".to_string(), false)
            }
        }
    };

    if let Ok(entries) = fs::read_dir(state_dir.join("units")) {
        files.extend(entries.flatten().map(|e| e.path().join("done.json")));
    }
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
        .max()
        .filter(|_| ordered);
    let state_since = state_since.filter(|_| ordered);
    let end = finished.as_ref().and_then(|f| f.at).unwrap_or(now);
    Ok(FeatureState {
        category,
        status,
        stage,
        reason,
        native: native_ref,
        label,
        attention,
        times: Times {
            run_started_at,
            state_since,
            last_activity_at,
            total_elapsed_sec: secs_between(run_started_at, end),
            state_elapsed_sec: secs_between(state_since, end),
        },
        progress,
        finished,
        run_id,
        wait_identity,
    })
}
