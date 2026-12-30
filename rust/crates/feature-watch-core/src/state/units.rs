//! Derive progress from current unit contracts.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde_json::Value;

use super::{Progress, canonical_json, mtime, read_json, sha256_hex, text};

const UNIT_DONE_VERSION: u64 = 2;
const UNIT_CONTRACT_VERSION: u64 = 2;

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
pub(super) fn progress(state_dir: &Path) -> (Option<Progress>, Vec<PathBuf>) {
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
