//! One feature's records (run-state, wait records, decision ledger, native records, runner lock, units)
//! turned into a display category, times, unit progress and a fixed-phrase label. Read-only.

use std::fs;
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
const UNIT_CONTRACT_VERSION: u64 = 2;
const USER_ACCEPTANCE_VERSION: u64 = 1;
const FINALIZE_VERSION: u64 = 2;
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
fn supervisor_live(record: &Value) -> bool {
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
fn pending_resuming(state_dir: &Path) -> bool {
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

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// unit_spec_hash: SHA-256 of jq -Sc output of the unit record (with its newline).
pub fn unit_spec_hash(unit: &Value) -> String {
    let mut text = canonical_json(unit);
    text.push('\n');
    sha256_hex(text.as_bytes())
}

/// unit_done_valid of the runner, read-only: Some(true) counts, Some(false) does not, None when the
/// unit's contract is not CURRENT in the runner's last rendering, where only the runner can decide.
fn unit_done(state_dir: &Path, unit: &Value) -> Option<bool> {
    let Some(id) = unit.get("id").and_then(Value::as_str) else {
        return Some(false);
    };
    let dir = state_dir.join("units").join(id);
    let record = match read_json(&dir.join("done.json")) {
        None => return Some(false),
        Some(Err(())) => return None,
        Some(Ok(record)) => record,
    };
    let contract = read_json(&dir.join("contract").join("contract.json")).and_then(Result::ok);
    let fingerprint = contract.as_ref().and_then(|c| text(c, "fingerprint"));
    let recorded = record.get("version").and_then(Value::as_u64) == Some(UNIT_DONE_VERSION)
        && text(&record, "unit_id").as_deref() == Some(id)
        && text(&record, "worker_status").as_deref() == Some("DONE")
        && text(&record, "targeted_test_status").as_deref() == Some("PASS")
        && text(&record, "spec_hash") == Some(unit_spec_hash(unit))
        && text(&record, "unit_contract_fingerprint")
            .is_some_and(|f| !f.is_empty() && Some(&f) == fingerprint.as_ref());
    if !recorded || dir.join("worker-rerun-owed.json").exists() {
        return Some(false);
    }
    let contract = contract?;
    if contract.get("version").and_then(Value::as_u64) != Some(UNIT_CONTRACT_VERSION) {
        return Some(false);
    }
    // The rendering is the runner's view of the contract only if no input changed after it was written.
    let rendered = state_dir.join(".unit-contract").join(id);
    let (local_file, global_file) = (rendered.join("local.json"), rendered.join("global.json"));
    let rendered_at = mtime(&local_file).min(mtime(&global_file))?;
    let canonical = mtime(&state_dir.join("feature-contract.json"))?;
    let ledger = state_dir.join("decisions.jsonl");
    if canonical > rendered_at || (ledger.exists() && mtime(&ledger)? > rendered_at) {
        return None;
    }
    let global_bytes = fs::read(&global_file).ok()?;
    if !conventions_rendered(state_dir, &global_bytes)? {
        return None;
    }
    let local = fs::read(local_file).ok().map(|b| sha256_hex(&b));
    let global = Some(sha256_hex(&global_bytes));
    let current = local.is_some()
        && local == text(&contract, "local_fingerprint")
        && global.is_some()
        && global == text(&contract, "global_fingerprint");
    current.then_some(true)
}

/// The conventions text in a rendered global.json is what the runner would render now: the
/// worktree's conventions.md, or "(absent)". A conventions.md in the feature scope with a worker
/// baseline is read from that baseline, which does not change. None when it cannot be told.
fn conventions_rendered(state_dir: &Path, global: &[u8]) -> Option<bool> {
    let scope = ["feature-scope.lock.json", "feature-scope.json"]
        .iter()
        .map(|name| state_dir.join(name))
        .find(|path| path.is_file());
    let in_scope = scope
        .and_then(|path| read_json(&path)?.ok())
        .and_then(|scope| scope.get("files").and_then(Value::as_array).cloned())
        .is_some_and(|files| files.iter().any(|f| f.as_str() == Some("conventions.md")));
    let root = match read_json(&state_dir.join("feature.json")) {
        Some(Ok(meta)) => fs::canonicalize(text(&meta, "worktree")?).ok()?,
        _ => state_dir.parent()?.to_path_buf(),
    };
    let git = |args: &[&str]| {
        Command::new("git")
            .arg("-C")
            .arg(&root)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output()
            .ok()
    };
    let baseline = state_dir.join("worker-baseline.tree");
    // consensus.sh conventions_contract_content: in scope with a baseline and not ignored by git
    // (any check-ignore result but 0), the baseline tree's blob, "(absent)" when it has none or the
    // tree is not valid; otherwise the worktree file.
    let from_baseline = in_scope
        && baseline.is_file()
        && git(&["check-ignore", "-q", "--", "conventions.md"])?
            .status
            .code()
            != Some(0);
    let current = if from_baseline {
        let tree = fs::read_to_string(&baseline).ok()?;
        let object = format!("{}:conventions.md", tree.trim_end_matches('\n'));
        let blob = git(&["cat-file", "-e", &object])?
            .status
            .success()
            .then(|| git(&["cat-file", "blob", &object]))
            .flatten();
        match blob {
            None => "(absent)".to_string(),
            Some(out) if out.status.success() => String::from_utf8(out.stdout).ok()?,
            Some(_) => return None,
        }
    } else {
        match fs::read_to_string(root.join("conventions.md")) {
            Ok(text) => text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => "(absent)".to_string(),
            Err(_) => return None,
        }
    };
    let rendered: Value = serde_json::from_slice(global).ok()?;
    Some(rendered.get("conventions").and_then(Value::as_str) == Some(current.as_str()))
}

/// M of N under the runner's unit_done_valid, with the done.json files that count; no progress when
/// the unit list is missing or unreadable or a unit cannot be confirmed.
fn progress(state_dir: &Path) -> (Option<Progress>, Vec<PathBuf>) {
    let lock = state_dir.join("implementation-units.lock.json");
    let manifest = if lock.is_file() {
        lock
    } else {
        state_dir.join("implementation-units.json")
    };
    let Some(Ok(manifest)) = read_json(&manifest) else {
        return (None, Vec::new());
    };
    let Some(units) = manifest.get("units").and_then(Value::as_array) else {
        return (None, Vec::new());
    };
    let mut done = Vec::new();
    for unit in units {
        match unit_done(state_dir, unit) {
            None => return (None, Vec::new()),
            Some(false) => {}
            Some(true) => {
                let id = unit.get("id").and_then(Value::as_str).unwrap_or_default();
                done.push(state_dir.join("units").join(id).join("done.json"));
            }
        }
    }
    let progress = Progress {
        done: done.len(),
        total: units.len(),
    };
    (Some(progress), done)
}

struct Wait {
    identity: String,
    recorded_at: Option<SystemTime>,
    /// Label of a wait the user already settled and that waits only for the next run.
    settled: Option<&'static str>,
}

const ANSWERED_LABEL: &str = "답변 기록됨, 재실행 대기";

fn collapse(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Lines of decisions.jsonl, None for a line that is not JSON; empty when the file does not exist.
/// Like feature-contract read_journal: the file splits on LF, a last line without its LF and a line
/// that is not one strict JSON value (duplicate object keys included) are None.
/// decisions.jsonl read once per observation, so its records and its prefix hashes come from the
/// same bytes; None when it does not exist.
fn read_ledger(state_dir: &Path) -> Result<Option<Vec<u8>>, &'static str> {
    match fs::read(state_dir.join("decisions.jsonl")) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("DECISION_LEDGER_UNREADABLE"),
    }
}

fn ledger(raw: Option<&[u8]>) -> Result<Vec<Option<Value>>, &'static str> {
    let Some(bytes) = raw else {
        return Ok(Vec::new());
    };
    let body = std::str::from_utf8(bytes).map_err(|_| "DECISION_LEDGER_UNREADABLE")?;
    if body.is_empty() {
        return Ok(Vec::new());
    }
    let mut parts: Vec<&str> = body.split('\n').collect();
    let unterminated = parts.pop().is_some_and(|last| !last.is_empty());
    let mut lines: Vec<Option<Value>> = parts
        .into_iter()
        .map(|line| {
            serde_json::from_str(line)
                .ok()
                .filter(|_| !duplicate_keys(line))
        })
        .collect();
    if unterminated {
        lines.push(None);
    }
    Ok(lines)
}

/// Whether a JSON text (already valid) repeats a key inside one object.
fn duplicate_keys(json: &str) -> bool {
    let bytes = json.as_bytes();
    let mut objects: Vec<Option<Vec<String>>> = Vec::new();
    let mut expect_key = false;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                let start = i;
                i += 1;
                while i < bytes.len() && bytes[i] != b'"' {
                    i += if bytes[i] == b'\\' { 2 } else { 1 };
                }
                if expect_key && let Some(Some(keys)) = objects.last_mut() {
                    let Ok(key) =
                        serde_json::from_str::<String>(&json[start..=i.min(json.len() - 1)])
                    else {
                        return true;
                    };
                    if keys.contains(&key) {
                        return true;
                    }
                    keys.push(key);
                    expect_key = false;
                }
            }
            b'{' => {
                objects.push(Some(Vec::new()));
                expect_key = true;
            }
            b'[' => objects.push(None),
            b'}' | b']' => {
                objects.pop();
            }
            b',' => expect_key = matches!(objects.last(), Some(Some(_))),
            _ => {}
        }
        i += 1;
    }
    false
}

/// A USER_DECISION line linked to `key` by one of `kinds`, valid or not.
fn links_to(line: &Value, kinds: &[&str], key: &str) -> bool {
    text(line, "type").as_deref() == Some("USER_DECISION")
        && line.get("link").is_some_and(|l| {
            text(l, "kind").is_some_and(|k| kinds.contains(&k.as_str()))
                && text(l, "key").as_deref() == Some(key)
        })
}

/// `<...>` with no angle bracket inside, after trimming: feature-contract's placeholder value.
fn placeholder(value: &str) -> bool {
    let value = value.trim();
    value.len() >= 2
        && value.starts_with('<')
        && value.ends_with('>')
        && !value[1..value.len() - 1].contains(['<', '>'])
}

/// feature-contract checks.rs link key formats. WORKER_GAP: `NN-slug#N[@N]` or `review-gap#N[@N]`;
/// REVIEW_ISSUE: no `@` or whitespace before an optional `@N`; ESCALATION: no whitespace.
fn link_key_ok(kind: &str, key: &str) -> bool {
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let suffix = |s: &str| s.is_empty() || s.strip_prefix('@').is_some_and(digits);
    match kind {
        "WORKER_GAP" => {
            let Some((head, rest)) = key.split_once('#') else {
                return false;
            };
            let (n, tail) = rest.find('@').map_or((rest, ""), |at| rest.split_at(at));
            let slug = |s: &str| {
                s.split('-').all(|part| {
                    !part.is_empty()
                        && part
                            .bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                })
            };
            let named = head == "review-gap"
                || head
                    .split_once('-')
                    .is_some_and(|(num, name)| num.len() >= 2 && digits(num) && slug(name));
            named && digits(n) && suffix(tail)
        }
        "REVIEW_ISSUE" => {
            let (base, tail) = key.find('@').map_or((key, ""), |at| key.split_at(at));
            !base.is_empty() && !base.contains(char::is_whitespace) && suffix(tail)
        }
        "ESCALATION" => !key.is_empty() && !key.contains(char::is_whitespace),
        _ => false,
    }
}

/// schema $defs/text: a string with a non-whitespace character.
fn is_text(value: Option<&Value>) -> bool {
    value
        .and_then(Value::as_str)
        .is_some_and(|v| v.chars().any(|c| !c.is_whitespace()))
}

/// An object holding only `allowed` keys.
fn only_keys(value: &Value, allowed: &[&str]) -> bool {
    value
        .as_object()
        .is_some_and(|object| object.keys().all(|key| allowed.contains(&key.as_str())))
}

/// The user_decision schema check of feature-contract read_journal (required fields, no others,
/// UD-NNN id, scope design|impl, texts with a non-space character, options of texts, link{kind,
/// key}, scope_extension, source.kind ASK_USER_QUESTION|USER_MESSAGE).
fn decision_schema(line: &Value) -> bool {
    const FIELDS: [&str; 10] = [
        "type",
        "id",
        "scope",
        "question",
        "answer",
        "options",
        "link",
        "scope_extension",
        "source",
        "recorded_at",
    ];
    let ud_id = text(line, "id").is_some_and(|id| {
        id.strip_prefix("UD-")
            .is_some_and(|n| n.len() >= 3 && n.bytes().all(|b| b.is_ascii_digit()))
    });
    let scope = text(line, "scope");
    let options = line.get("options").is_none_or(|options| {
        options
            .as_array()
            .is_some_and(|list| list.iter().all(|o| is_text(Some(o))))
    });
    let link = line.get("link").is_none_or(|link| {
        only_keys(link, &["kind", "key"])
            && matches!(
                text(link, "kind").as_deref(),
                Some("ESCALATION" | "WORKER_GAP" | "REVIEW_ISSUE")
            )
            && is_text(link.get("key"))
    });
    let unit_id = |unit: &str| {
        unit.split_once('-').is_some_and(|(num, name)| {
            num.len() >= 2
                && num.bytes().all(|b| b.is_ascii_digit())
                && name.split('-').all(|part| {
                    !part.is_empty()
                        && part
                            .bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                })
        })
    };
    let extension = line.get("scope_extension").is_none_or(|items| {
        items.as_array().is_some_and(|items| {
            items.iter().all(|item| {
                only_keys(item, &["unit", "paths"])
                    && text(item, "unit").is_some_and(|u| unit_id(&u))
                    && item
                        .get("paths")
                        .and_then(Value::as_array)
                        .is_some_and(|paths| {
                            !paths.is_empty() && paths.iter().all(|p| is_text(Some(p)))
                        })
            })
        })
    });
    let source = line.get("source").is_some_and(|source| {
        only_keys(source, &["kind"])
            && matches!(
                text(source, "kind").as_deref(),
                Some("ASK_USER_QUESTION" | "USER_MESSAGE")
            )
    });
    only_keys(line, &FIELDS)
        && text(line, "type").as_deref() == Some("USER_DECISION")
        && ud_id
        && matches!(scope.as_deref(), Some("design" | "impl"))
        && ["question", "answer", "recorded_at"]
            .iter()
            .all(|key| is_text(line.get(*key)))
        && options
        && link
        && extension
        && source
}

/// The checks read_journal makes after the schema and the duplicate id: the link key format of its
/// kind, gap and review issue answers only in impl, no placeholder question, answer or option.
fn decision_meaning(line: &Value) -> bool {
    let scope = text(line, "scope");
    let link = line.get("link").is_none_or(|link| {
        let (Some(kind), Some(key)) = (text(link, "kind"), text(link, "key")) else {
            return false;
        };
        link_key_ok(&kind, &key) && (kind == "ESCALATION" || scope.as_deref() == Some("impl"))
    });
    let options = line
        .get("options")
        .and_then(Value::as_array)
        .is_none_or(|list| !list.iter().any(|o| o.as_str().is_some_and(placeholder)));
    link && options
        && !["question", "answer"]
            .iter()
            .any(|key| text(line, key).is_some_and(|v| placeholder(&v)))
}

/// The USER_DECISION lines of the ledger with their index and whether read_journal accepts them. As
/// there, an id counts as taken once its line passes the schema, so a later line with that id is
/// rejected even when the first one fails the checks after it.
fn decisions(lines: &[Option<Value>]) -> Vec<(usize, &Value, bool)> {
    let mut seen = Vec::new();
    lines
        .iter()
        .enumerate()
        .filter_map(|(index, line)| Some((index, line.as_ref()?)))
        .filter(|(_, line)| text(line, "type").as_deref() == Some("USER_DECISION"))
        .map(|(index, line)| {
            if !decision_schema(line) {
                return (index, line, false);
            }
            let id = text(line, "id").unwrap_or_default();
            let repeated = seen.contains(&id);
            seen.push(id);
            (index, line, !repeated && decision_meaning(line))
        })
        .collect()
}

/// The disposition schema of feature-contract read_journal: the runner's DISPOSITION line.
fn disposition_schema(line: &Value) -> bool {
    const FIELDS: [&str; 9] = [
        "type",
        "role",
        "stage",
        "attempt",
        "round",
        "issue_id",
        "disposition",
        "reason",
        "recorded_at",
    ];
    let role = text(line, "role");
    let allowed = match role.as_deref() {
        Some("DESIGNER") => &["ACCEPT", "REJECT"][..],
        Some("FIXER") => &["ACCEPT", "REJECT", "DEFER"][..],
        _ => return false,
    };
    only_keys(line, &FIELDS)
        && text(line, "type").as_deref() == Some("DISPOSITION")
        && matches!(
            text(line, "stage").as_deref(),
            Some("design" | "impl" | "review")
        )
        && line.get("attempt").is_none_or(|a| is_text(Some(a)))
        && line.get("round").is_some_and(|r| r.is_i64() || r.is_u64())
        && text(line, "disposition").is_some_and(|d| allowed.contains(&d.as_str()))
        && ["issue_id", "reason", "recorded_at"]
            .iter()
            .all(|key| is_text(line.get(*key)))
}

/// Whether read_journal accepts every line: each parses, is a USER_DECISION it accepts (schema,
/// unique id, link, placeholder) or a DISPOSITION of its schema; any other line rejects the ledger.
/// A DISPOSITION past the range the runner confirmed (contract-state.json journal.lines) is not
/// the runner's (JOURNAL_FOREIGN_DISPOSITION).
fn ledger_accepted(lines: &[Option<Value>], confirmed: usize) -> bool {
    let all_known = lines.iter().enumerate().all(|(index, line)| {
        line.as_ref()
            .is_some_and(|line| match text(line, "type").as_deref() {
                Some("USER_DECISION") => true,
                Some("DISPOSITION") => disposition_schema(line) && index < confirmed,
                _ => false,
            })
    });
    all_known && decisions(lines).iter().all(|(_, _, accepted)| *accepted)
}

/// The review wait record review-resolution.sh review_escalation_step accepts: anything else the
/// runner reads as CORRUPT.
fn review_record_ok(record: &Value, step: &str) -> bool {
    let str_ = |v: &Value, key: &str| text(v, key).is_some_and(|s| !s.is_empty());
    let num = |v: &Value, key: &str| v.get(key).is_some_and(Value::is_number);
    let ids = |v: Option<&Value>| {
        v.and_then(Value::as_array)
            .is_some_and(|list| list.iter().all(Value::is_string))
    };
    let issue = |item: &Value| {
        item.is_object()
            && ["id", "category", "required_outcome"]
                .iter()
                .all(|key| str_(item, key))
            && ids(item.get("code_refs"))
            && ids(item.get("allowed_actions"))
    };
    let snapshot = record.get("snapshot").is_some_and(|snap| {
        let source = snap.get("source").is_some_and(|s| {
            s.is_object() && str_(s, "approval_fingerprint") && str_(s, "index_fingerprint")
        });
        let contract = snap.get("contract").is_some_and(|c| {
            c.is_object()
                && str_(c, "design_pass_fingerprint")
                && str_(c, "impl_pass_fingerprint")
                && c.get("review_docs")
                    .and_then(Value::as_object)
                    .is_some_and(|docs| !docs.is_empty() && docs.values().all(Value::is_string))
        });
        let versions = snap.get("versions").is_some_and(|v| {
            v.is_object() && num(v, "reviewer_contract") && num(v, "review_checkpoint")
        });
        snap.is_object() && source && str_(snap, "units_hash") && contract && versions
    });
    let resolution = record.get("resolution");
    let resolved = |r: &Value| {
        r.is_object()
            && num(r, "seq")
            && str_(r, "resolution_sha256")
            && matches!(
                text(r, "outcome").as_deref(),
                Some("FIX" | "DISPUTE" | "CONTRACT_CHANGE" | "ACCEPT_CURRENT")
            )
            && ["fix_ids", "dispute_ids", "contract_change_ids"]
                .iter()
                .all(|key| ids(r.get(*key)))
            && r.get("accept_ids")
                .is_none_or(|a| a.is_null() || ids(Some(a)))
            && str_(r, "accepted_at")
    };
    let outcome = resolution.and_then(|r| text(r, "outcome"));
    let by_step = match step {
        "WAITING_USER" => resolution.is_some_and(Value::is_null),
        "SUPERSEDED" => {
            str_(record, "superseded_from")
                && str_(record, "superseded_reason")
                && resolution.is_some_and(|r| r.is_null() || resolved(r))
        }
        "ACCEPTED" => {
            resolution.is_some_and(resolved) && outcome.as_deref() == Some("ACCEPT_CURRENT")
        }
        _ => resolution.is_some_and(resolved) && outcome.as_deref() != Some("ACCEPT_CURRENT"),
    };
    let consumed = step != "CONSUMED"
        || record
            .get("consumed")
            .is_some_and(|c| c.is_object() && num(c, "attempt") && str_(c, "at"));
    str_(record, "escalation_id")
        && record.get("feature_id").is_some_and(Value::is_string)
        && str_(record, "reason")
        && num(record, "attempt")
        && num(record, "round")
        && str_(record, "review")
        && str_(record, "review_sha256")
        && record.get("tree").is_some_and(Value::is_string)
        && record
            .get("issues")
            .and_then(Value::as_array)
            .is_some_and(|items| !items.is_empty() && items.iter().all(issue))
        && snapshot
        && by_step
        && consumed
}

/// The runner's own wait record of a NEED_USER stop. Ok(None) when the reason has no such record or
/// it does not exist; Err when it or the decision ledger cannot be read, so no answer is assumed.
fn wait_record(
    state_dir: &Path,
    stage: Option<&str>,
    reason: Option<&str>,
    stop: &Value,
    ledger_file: Result<Option<&[u8]>, &'static str>,
) -> Result<Option<Wait>, &'static str> {
    let Some(reason) = reason else {
        return Ok(None);
    };
    if reason.starts_with("CONTRACT_CHANGE_") {
        return contract_change_wait(state_dir, stop);
    }
    // The next_step values each record's own runner reader accepts.
    let (file, steps): (String, &[&str]) = match (reason, stage) {
        ("ASK_USER" | "DEADLOCK" | "MAX_ROUNDS", Some(target @ ("design" | "impl"))) => (
            format!("user-escalation-resume-{target}.json"),
            &["WAITING_USER", "USER_RESOLVED", "SUPERSEDED"],
        ),
        ("UNDECIDED" | "REVIEW_DOC_GAP", _) => (
            "doc-gap-resume.json".to_string(),
            &[
                "WAITING_USER",
                "WORKER_PENDING",
                "REVIEW_PENDING",
                "RESOLVED",
                "SUPERSEDED",
            ],
        ),
        ("REVIEW_ESCALATION", _) => (
            "review-escalation-resume.json".to_string(),
            &[
                "WAITING_USER",
                "RESOLVED",
                "CONSUMED",
                "CONTRACT_CHANGE_PENDING",
                "SUPERSEDED",
                "ACCEPTED",
            ],
        ),
        _ => return Ok(None),
    };
    let record = match read_json(&state_dir.join(file)) {
        None => return Ok(None),
        Some(Err(())) => return Err("WAIT_RECORD_UNREADABLE"),
        Some(Ok(record)) => record,
    };
    if record.get("version").and_then(Value::as_u64) != Some(WAIT_RECORD_VERSION) {
        return Err("WAIT_RECORD_UNKNOWN_VERSION");
    }
    let recorded = text(&record, "recorded_at");
    let identity = text(&record, "event_id")
        .or_else(|| text(&record, "escalation_id"))
        .or_else(|| recorded.clone())
        .ok_or("WAIT_RECORD_UNREADABLE")?;
    let wait = |settled| {
        Ok(Some(Wait {
            identity: identity.clone(),
            recorded_at: recorded.as_deref().and_then(parse_rfc3339),
            settled,
        }))
    };
    if reason == "REVIEW_ESCALATION"
        && !text(&record, "next_step").is_some_and(|step| review_record_ok(&record, &step))
    {
        return Err("WAIT_RECORD_UNREADABLE");
    }
    match text(&record, "next_step").as_deref() {
        Some(step) if !steps.contains(&step) => return Err("WAIT_RECORD_UNREADABLE"),
        Some("WAITING_USER") => {}
        Some("SUPERSEDED") => return wait(Some("질문 닫힘, 재실행 대기")),
        Some(_) => return wait(Some(ANSWERED_LABEL)),
        None => return Err("WAIT_RECORD_UNREADABLE"),
    }
    let listed = |key: &str| {
        record
            .get(key)
            .and_then(Value::as_array)
            .filter(|items| !items.is_empty())
            .ok_or("WAIT_RECORD_UNREADABLE")
    };
    let escalation = matches!(reason, "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS");
    if escalation && text(&record, "target").as_deref() != stage {
        return Err("WAIT_RECORD_UNREADABLE");
    }
    // Escalation and doc gap records hold the ledger length at the stop; answers count only after it
    // (contract-change.sh gap_answer). The review escalation record holds none.
    let skip = if reason == "REVIEW_ESCALATION" {
        0
    } else {
        let lines = record.get("journal_lines").and_then(Value::as_u64);
        usize::try_from(lines.ok_or("WAIT_RECORD_UNREADABLE")?)
            .map_err(|_| "WAIT_RECORD_UNREADABLE")?
    };
    let raw = ledger_file?;
    let lines = ledger(raw)?;
    if lines.len() < skip {
        return Err("DECISION_LEDGER_UNREADABLE");
    }
    // The runner's checkpoints of the same bytes: the range contract-state.json confirmed
    // (contract_journal_sync) and the prefix the wait was recorded after (journal_prefix_sha256).
    // A changed earlier line is tampering the runner stops on, so no answer is assumed.
    let prefix = |n: usize| {
        let bytes = raw.unwrap_or_default();
        let end = match n {
            0 => 0,
            n => bytes
                .iter()
                .enumerate()
                .filter(|(_, b)| **b == b'\n')
                .nth(n - 1)
                .map_or(bytes.len(), |(at, _)| at + 1),
        };
        sha256_hex(&bytes[..end])
    };
    // contract_state_get: no contract-state.json is a ledger of 0 confirmed lines and the empty sha.
    let confirmed = match read_json(&state_dir.join("contract-state.json")) {
        None => 0,
        Some(Err(())) => return Err("DECISION_LEDGER_UNREADABLE"),
        Some(Ok(state)) => {
            let journal = state.get("journal");
            let count = journal.and_then(|j| j.get("lines")).and_then(Value::as_u64);
            let sha = journal.and_then(|j| text(j, "prefix_sha256"));
            let (Some(count), Some(sha)) = (count, sha) else {
                return Err("DECISION_LEDGER_UNREADABLE");
            };
            let count = usize::try_from(count).map_err(|_| "DECISION_LEDGER_UNREADABLE")?;
            // read_journal compares the prefix for 0 lines too, and a ledger shorter than the
            // confirmed lines has no such prefix.
            if lines.len() < count || prefix(count) != sha {
                return Err("DECISION_LEDGER_UNREADABLE");
            }
            count
        }
    };
    if reason != "REVIEW_ESCALATION" {
        let recorded = text(&record, "journal_prefix_sha256").ok_or("WAIT_RECORD_UNREADABLE")?;
        // doc-gap.sh writes MISSING for lines of a ledger that does not exist.
        let doc_gap = matches!(reason, "UNDECIDED" | "REVIEW_DOC_GAP");
        let current = if doc_gap && skip > 0 && raw.is_none() {
            "MISSING".to_string()
        } else {
            prefix(skip)
        };
        if current != recorded {
            return Err("DECISION_LEDGER_UNREADABLE");
        }
    }
    let field = |item: &Value, key: &str| {
        text(item, key)
            .map(|v| collapse(&v))
            .filter(|v| !v.is_empty())
            .ok_or("WAIT_RECORD_UNREADABLE")
    };
    // Answers after the stop that read_journal accepts; a line linked to a current question that it
    // rejects (the runner stops on DECISION_JOURNAL_INVALID) leaves the answer unknown.
    let recorded = decisions(&lines);
    let answer = |kinds: &[&str], key: &str, fits: &dyn Fn(&Value) -> bool| {
        let linked: Vec<_> = recorded
            .iter()
            .filter(|(index, line, _)| *index >= skip && links_to(line, kinds, key))
            .collect();
        if linked.iter().any(|(_, _, accepted)| !accepted) {
            return Err("DECISION_LEDGER_UNREADABLE");
        }
        Ok(linked.iter().any(|(_, line, _)| fits(line)))
    };
    let answered = match reason {
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" => {
            let target = stage.unwrap_or_default();
            let questions = listed("issues")?
                .iter()
                .map(|issue| Ok((field(issue, "id")?, field(issue, "question")?)))
                .collect::<Result<Vec<_>, &'static str>>()?;
            let mut all = true;
            for (id, question) in &questions {
                let fits = |line: &Value| {
                    text(line, "scope").as_deref() == Some(target)
                        && text(line, "question")
                            .is_some_and(|q| collapse(&q).contains(question.as_str()))
                };
                all &= answer(&["ESCALATION"], id, &fits)?;
            }
            all
        }
        "UNDECIDED" | "REVIEW_DOC_GAP" => {
            let tags = listed("gaps")?
                .iter()
                .map(|gap| field(gap, "tag"))
                .collect::<Result<Vec<_>, &'static str>>()?;
            let mut all = true;
            for tag in &tags {
                all &= answer(&["WORKER_GAP", "REVIEW_ISSUE"], tag, &|line: &Value| {
                    text(line, "scope").as_deref() == Some("impl")
                })?;
            }
            all
        }
        _ => false,
    };
    // read_journal rejects the whole ledger on any line it does not accept (parse, record type,
    // schema, repeated id, link, placeholder), so no answer in it can be relied on, wherever it is.
    if !ledger_accepted(&lines, confirmed) {
        return Err("DECISION_LEDGER_UNREADABLE");
    }
    wait(answered.then_some(ANSWERED_LABEL))
}

/// The plan a contract change stop waits for: write_state puts it in the stop's own history entry
/// (plan {id, candidate_canonical_sha256, since}); settled once applied.jsonl holds that plan's line.
/// Ok(None) when the stop entry carries no plan.
fn contract_change_wait(state_dir: &Path, stop: &Value) -> Result<Option<Wait>, &'static str> {
    let Some(plan) = stop.get("plan") else {
        return Ok(None);
    };
    let (Some(id), Some(candidate), Some(since)) = (
        text(plan, "id").filter(|p| !p.is_empty()),
        text(plan, "candidate_canonical_sha256").filter(|c| !c.is_empty()),
        text(plan, "since").and_then(|at| parse_local(&at)),
    ) else {
        return Err("WAIT_RECORD_UNREADABLE");
    };
    let applied = match fs::read(state_dir.join("contract-change/applied.jsonl")) {
        Ok(bytes) => applied_line(&bytes, &id, &candidate)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => return Err("WAIT_RECORD_UNREADABLE"),
    };
    Ok(Some(Wait {
        identity: id,
        recorded_at: Some(since),
        settled: applied.then_some("변경 적용됨, 재실행 대기"),
    }))
}

/// The runner's _contract_change_applied_line: applied.jsonl is LF-terminated JSON object lines,
/// with exactly one line of the plan and that line names the approved candidate canonical sha.
fn applied_line(bytes: &[u8], plan: &str, candidate: &str) -> Result<bool, &'static str> {
    const BROKEN: &str = "WAIT_RECORD_UNREADABLE";
    if bytes.is_empty() {
        return Ok(false);
    }
    let body = std::str::from_utf8(bytes).map_err(|_| BROKEN)?;
    let body = body.strip_suffix('\n').ok_or(BROKEN)?;
    let lines = body
        .split('\n')
        .map(|line| {
            serde_json::from_str::<Value>(line)
                .ok()
                .filter(Value::is_object)
        })
        .collect::<Option<Vec<_>>>()
        .ok_or(BROKEN)?;
    let mut ours = lines
        .iter()
        .filter(|line| text(line, "plan_id").as_deref() == Some(plan));
    match (ours.next(), ours.next()) {
        (None, _) => Ok(false),
        (Some(line), None) if text(line, "canonical_sha256").as_deref() == Some(candidate) => {
            Ok(true)
        }
        _ => Err(BROKEN),
    }
}

/// Whether the `result` of the run that started at `run_started_at` reached the source repository:
/// the latest finalize record of this worktree's lifecycle written after the start, else the
/// acceptance record of the current review escalation. None when the records cannot tell.
fn source_applied(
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
            ("DOCS_WAIT", "문서 작업 대기".to_string(), false)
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
