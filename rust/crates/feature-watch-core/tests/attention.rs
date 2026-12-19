use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::SystemTime;

use feature_watch_core::attention::AttentionTracker;
use feature_watch_core::observe::{FeatureView, Observer, Snapshot};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::state::{classify, unreadable};
use feature_watch_core::time::{format_local, parse_local};
use serde_json::{Value, json};

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "feature-watch-attention-{name}-{}",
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

fn escalation(dir: &Path, event_id: &str, recorded_at: &str) {
    write(
        &dir.join("user-escalation-resume-impl.json"),
        &json!({ "version": 2, "event_id": event_id, "target": "impl", "reason": "ASK_USER", "next_step": "WAITING_USER",
                 "issues": [{ "id": "B-001", "question": "어느 쪽?" }], "journal_lines": 0,
                 "journal_prefix_sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "recorded_at": recorded_at }),
    );
}

fn native(dir: &Path, state: &str, cancelled: bool) {
    let request = dir.join("native-agent/requests/r1.json");
    write(
        &request,
        &json!({ "version": 1, "request_id": "r1", "state": state, "role": "reviewer", "created_at": "2026-12-17T10:05:00+0900" }),
    );
    write(
        &dir.join("native-agent/pending.json"),
        &json!({ "version": 1, "request_id": "r1", "request_path": request }),
    );
    if cancelled {
        write(
            &dir.join("native-agent/continuation/r1.json"),
            &json!({ "version": 2, "request_id": "r1", "generation": "g1", "phase": "WAITING" }),
        );
        fs::write(dir.join("native-agent/continuation/r1.cancel"), "g1\n").unwrap();
    }
}

fn at(clock: &str) -> SystemTime {
    parse_local(clock).unwrap()
}

/// Classifies each worktree's .agent-work into a snapshot row keyed by the directory name.
fn snapshot(root: &Path, names: &[&str]) -> Snapshot {
    let now = at("2026-12-17 12:00:00");
    let features = names
        .iter()
        .map(|name| {
            let tree = root.join(name);
            FeatureView {
                key: name.to_string(),
                project_id: "p".into(),
                feature_id: Some(name.to_string()),
                worktree: tree.clone(),
                work_dir: ".agent-work".into(),
                branch: None,
                runtime: None,
                state: classify(&tree.join(".agent-work"), now).unwrap_or_else(unreadable),
                last_good_at: None,
            }
        })
        .collect();
    Snapshot {
        observed_at: now,
        home: root.join("home"),
        projects: Vec::new(),
        features,
    }
}

fn keys(events: &[feature_watch_core::attention::AttentionEvent]) -> Vec<(&str, &str)> {
    events
        .iter()
        .map(|e| (e.feature_key.as_str(), e.category))
        .collect()
}

#[test]
fn each_new_attention_event_is_reported_once_and_other_categories_never() {
    let root = scratch("events");
    let dir = |name: &str| root.join(name).join(".agent-work");
    let names = [
        "ask", "error", "docs", "native", "check", "stopped", "broken",
    ];
    run_state(
        &dir("ask"),
        &[("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:00:00")],
    );
    escalation(
        &dir("ask"),
        "ev-1",
        &format_local(at("2026-12-17 09:59:00")),
    );
    run_state(
        &dir("error"),
        &[(
            "worker",
            "ENV_ERROR",
            Some("TOOL_MISSING"),
            "2026-12-17 10:00:00",
        )],
    );
    run_state(
        &dir("docs"),
        &[(
            "design",
            "NEED_DOCS",
            Some("DESIGN_MISSING"),
            "2026-12-17 10:00:00",
        )],
    );
    run_state(
        &dir("native"),
        &[(
            "review",
            "NATIVE_AGENT_REQUIRED",
            None,
            "2026-12-17 10:00:00",
        )],
    );
    native(&dir("native"), "DISPATCHED", false);
    run_state(
        &dir("check"),
        &[("worker", "RUNNING", None, "2026-12-17 10:00:00")],
    );
    run_state(
        &dir("stopped"),
        &[(
            "review",
            "NATIVE_AGENT_REQUIRED",
            None,
            "2026-12-17 10:00:00",
        )],
    );
    native(&dir("stopped"), "DISPATCHED", true);
    run_state(
        &dir("broken"),
        &[(
            "design",
            "NEED_DOCS",
            Some("DESIGN_MISSING"),
            "2026-12-17 10:00:00",
        )],
    );

    let s = snapshot(&root, &names);
    let categories: Vec<&str> = s.features.iter().map(|f| f.state.category).collect();
    assert_eq!(
        categories,
        [
            "ANSWER_NEEDED",
            "ERROR",
            "DOCS_WAIT",
            "NATIVE",
            "CHECK_NEEDED",
            "STOPPED",
            "DOCS_WAIT"
        ]
    );
    let mut tracker = AttentionTracker::default();
    let first = tracker.new_events(&s);
    assert_eq!(keys(&first), [("ask", "ANSWER_NEEDED"), ("error", "ERROR")]);
    assert_eq!(first[0].feature_id.as_deref(), Some("ask"));
    assert_eq!(first[0].project_id, "p");
    assert!(tracker.new_events(&s).is_empty());

    // The broken record first appears: an UNREADABLE row is not an event.
    fs::write(dir("broken").join("run-state.json"), "{\"version\":1,").unwrap();
    let s = snapshot(&root, &names);
    assert_eq!(s.features[6].state.category, "UNREADABLE");
    assert!(tracker.new_events(&s).is_empty());

    // A rerun that passes through RUNNING and stops on the same unanswered wait record is the same event.
    let rerun = [
        ("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:00:00"),
        ("impl", "RUNNING", None, "2026-12-17 10:10:00"),
        ("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:11:00"),
    ];
    run_state(&dir("ask"), &rerun);
    assert!(tracker.new_events(&snapshot(&root, &names)).is_empty());

    // After resolution a new wait record with identical stage, status and reason notifies again.
    let mut asked_again = rerun.to_vec();
    asked_again.push(("impl", "RUNNING", None, "2026-12-17 10:20:00"));
    asked_again.push(("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:30:00"));
    run_state(&dir("ask"), &asked_again);
    escalation(
        &dir("ask"),
        "ev-2",
        &format_local(at("2026-12-17 10:29:00")),
    );
    let s = snapshot(&root, &names);
    assert_eq!(keys(&tracker.new_events(&s)), [("ask", "ANSWER_NEEDED")]);
    assert!(tracker.new_events(&s).is_empty());

    // An error that resolves and occurs again is a new event.
    run_state(
        &dir("error"),
        &[
            (
                "worker",
                "ENV_ERROR",
                Some("TOOL_MISSING"),
                "2026-12-17 10:00:00",
            ),
            ("worker", "RUNNING", None, "2026-12-17 10:40:00"),
            (
                "worker",
                "ENV_ERROR",
                Some("TOOL_MISSING"),
                "2026-12-17 10:41:00",
            ),
        ],
    );
    let s = snapshot(&root, &names);
    assert_eq!(keys(&tracker.new_events(&s)), [("error", "ERROR")]);

    // A restarted tracker primed on existing waits reports nothing for them.
    let mut restarted = AttentionTracker::default();
    restarted.prime(&s);
    assert!(restarted.new_events(&s).is_empty());
    fs::remove_dir_all(root).unwrap();
}

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.email=t@t", "-c", "user.name=t"])
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} in {}", dir.display());
}

#[test]
fn the_fingerprint_changes_only_when_an_attention_file_changes() {
    let root = scratch("fingerprint");
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let tree = root.join("repo-f1");
    git(
        &repo,
        &["worktree", "add", "-q", "-b", "f1", tree.to_str().unwrap()],
    );
    let dir = tree.join(".agent-work");
    write(
        &dir.join("feature.json"),
        &json!({ "version": 2, "feature": "f1" }),
    );
    run_state(
        &dir,
        &[(
            "design",
            "NEED_DOCS",
            Some("DESIGN_MISSING"),
            "2026-12-17 10:00:00",
        )],
    );
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    let mut observer = Observer::new(home);
    let empty = observer.attention_fingerprint();
    observer.observe(SystemTime::now());
    let base = observer.attention_fingerprint();
    assert_ne!(base, empty);
    assert_eq!(observer.attention_fingerprint(), base);

    // Log, usage and unrelated files do not count.
    fs::write(dir.join("live.log"), "x\n").unwrap();
    fs::write(dir.join("usage.jsonl"), "{}\n").unwrap();
    fs::write(dir.join("usage-summary.json"), "{}").unwrap();
    assert_eq!(observer.attention_fingerprint(), base);

    let mut last = base;
    let mut changed = |what: &str| {
        let now = observer.attention_fingerprint();
        assert_ne!(now, last, "{what}");
        last = now;
    };
    run_state(
        &dir,
        &[("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:00:00")],
    );
    changed("run-state.json");
    escalation(&dir, "ev-1", "2026-12-17T10:00:00+0900");
    changed("wait record");
    fs::write(dir.join("decisions.jsonl"), "{}\n").unwrap();
    changed("decision ledger");
    let checkpoint = dir.join("contract-state.json");
    fs::write(&checkpoint, r#"{"journal":{"lines":0}}"#).unwrap();
    changed("checkpoint created");
    let staged = dir.join("contract-state.json.tmp");
    fs::write(&staged, r#"{"journal":{"lines":1}}"#).unwrap();
    fs::rename(&staged, &checkpoint).unwrap();
    changed("checkpoint replaced");
    fs::remove_file(&checkpoint).unwrap();
    changed("checkpoint removed");
    native(&dir, "PREPARED", false);
    changed("native pending and request");
    native(&dir, "DISPATCHED", true);
    changed("continuation and cancel");
    fs::remove_dir_all(root).unwrap();
}
