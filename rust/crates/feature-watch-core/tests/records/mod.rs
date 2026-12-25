//! Wait, ledger, continuation, acceptance and activity records read the way the runner writes them.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::SystemTime;

use feature_watch_core::state::{FeatureState, classify};
use feature_watch_core::time::{format_local, parse_local};
use serde_json::{Value, json};

use super::{DISPOSITION, disposition, sealed, sha_hex};

mod run;
mod wait;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "feature-watch-records-{name}-{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
}

fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, value.to_string()).unwrap();
}

fn at(clock: &str) -> SystemTime {
    parse_local(clock).unwrap()
}

fn run_state(dir: &Path, history: &[(&str, &str, Option<&str>, &str)]) {
    let entries: Vec<Value> = history
        .iter()
        .map(|(stage, status, reason, at)| json!({ "stage": stage, "status": status, "reason": reason, "at": at }))
        .collect();
    let (stage, status, reason, at) = history.last().unwrap();
    write(
        &dir.join("run-state.json"),
        &json!({ "version": 1, "stage": stage, "status": status, "reason": reason, "updated_at": at, "history": entries }),
    );
}

const NOW: &str = "2026-12-17 11:00:00";

fn observe(dir: &Path) -> Result<FeatureState, &'static str> {
    classify(sealed(dir), at(NOW))
}

fn shown(dir: &Path) -> (&'static str, String, bool) {
    let state = observe(dir).unwrap();
    (state.category, state.label, state.attention)
}

fn escalation(dir: &Path, record: Value) {
    let mut base = json!({ "version": 2, "event_id": "ev-1", "target": "impl", "reason": "ASK_USER", "next_step": "WAITING_USER",
        "issues": [{ "id": "B-001", "question": "어느 쪽?" }], "journal_lines": 1, "recorded_at": "2026-12-17T10:00:00+0900" });
    for (key, value) in record.as_object().unwrap() {
        base[key] = value.clone();
    }
    write(&dir.join("user-escalation-resume-impl.json"), &base);
}

fn answer() -> String {
    json!({ "type": "USER_DECISION", "id": "UD-001", "scope": "impl", "link": { "kind": "ESCALATION", "key": "B-001" },
            "question": "어느 쪽?", "answer": "A", "source": { "kind": "ASK_USER_QUESTION" }, "recorded_at": "2026-12-17T10:00:01+0900" })
        .to_string()
}
