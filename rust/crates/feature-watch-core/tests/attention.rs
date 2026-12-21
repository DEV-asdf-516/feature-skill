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

#[test]
fn explicit_ask_user_question_lifecycle_is_independent_of_runner_state() {
    use std::io::Write as _;

    let root = scratch("explicit-questions");
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let tree = root.join("repo-f1");
    git(
        &repo,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "feature/f1",
            tree.to_str().unwrap(),
        ],
    );
    let dir = tree.join("custom-state");
    write(
        &dir.join("feature.json"),
        &json!({ "version": 2, "feature": "f1", "worktree": tree }),
    );
    let wait = (
        "design",
        "NEED_DOCS",
        Some("DESIGN_MISSING"),
        "2026-12-17 10:00:00",
    );
    run_state(&dir, &[wait]);
    fs::write(
        dir.join("parent-sessions.jsonl"),
        "{\"session_id\":\"fixture-parent\"}\n",
    )
    .unwrap();
    registry::register(
        &home,
        &repo,
        AddedVia::Run,
        Some((tree.clone(), "custom-state".into())),
    )
    .unwrap();
    let mut observer = Observer::new(home.clone());
    let mut tracker = AttentionTracker::default();
    let now = at("2026-12-17 10:30:00");
    tracker.prime(&observer.observe(now));

    let call = |event: &str, tool: &str, session: &str, id: &str| {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../.claude/hooks/feature_watch_question.sh");
        let mut child = Command::new("bash")
            .arg(path)
            .env("CLAUDE_PROJECT_DIR", &repo)
            .env("FEATURE_SKILL_HOME", &home)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(
                json!({
                    "hook_event_name": event, "tool_name": tool,
                    "session_id": session, "tool_use_id": id, "cwd": repo,
                    "tool_input": {"questions": [{"question": "do not store this question"}]},
                    "tool_response": {"answers": {"do not store this answer": "sensitive"}},
                })
                .to_string()
                .as_bytes(),
            )
            .unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success());
        assert!(out.stdout.is_empty());
    };

    let initial = observer.attention_fingerprint();
    call("PreToolUse", "AskUserQuestion", "unbound", "wrong");
    call("PreToolUse", "Bash", "fixture-parent", "not-a-question");
    assert_eq!(observer.attention_fingerprint(), initial);
    assert!(tracker.new_events(&observer.observe(now)).is_empty());

    call("PreToolUse", "AskUserQuestion", "fixture-parent", "one");
    assert_ne!(observer.attention_fingerprint(), initial);
    let observed = observer.observe(now);
    assert_eq!(observed.features[0].state.category, "DOCS_WAIT");
    assert!(observed.features[0].state.attention);
    let events = tracker.new_events(&observed);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].category, "USER_QUESTION");
    assert_eq!(events[0].feature_id.as_deref(), Some("f1"));

    call("PreToolUse", "AskUserQuestion", "fixture-parent", "one");
    assert!(tracker.new_events(&observer.observe(now)).is_empty());
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "two");
    call("PostToolUse", "AskUserQuestion", "fixture-parent", "two");
    assert!(tracker.new_events(&observer.observe(now)).is_empty());

    // Distinct pending questions can recur during the same status; old resolved ones never do.
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "three");
    assert_eq!(tracker.new_events(&observer.observe(now)).len(), 1);
    call(
        "PostToolUseFailure",
        "AskUserQuestion",
        "fixture-parent",
        "three",
    );
    call("Stop", "", "fixture-parent", "");
    assert!(!observer.observe(now).features[0].state.attention);
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "two");
    assert!(tracker.new_events(&observer.observe(now)).is_empty());

    run_state(
        &dir,
        &[wait, ("worker", "RUNNING", None, "2026-12-17 10:20:00")],
    );
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "four");
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "five");
    assert_eq!(tracker.new_events(&observer.observe(now)).len(), 2);
    call("SessionEnd", "", "fixture-parent", "");
    assert!(!observer.observe(now).features[0].state.attention);

    // An explicit question is the specific event when the same snapshot also needs an answer.
    run_state(
        &dir,
        &[
            wait,
            (
                "worker",
                "NEED_USER",
                Some("BLOCKING"),
                "2026-12-17 10:21:00",
            ),
        ],
    );
    call("PreToolUse", "AskUserQuestion", "fixture-parent", "six");
    let events = tracker.new_events(&observer.observe(now));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].category, "USER_QUESTION");
    call("PostToolUse", "AskUserQuestion", "fixture-parent", "six");
    assert!(tracker.new_events(&observer.observe(now)).is_empty());

    for file in fs::read_dir(dir.join("user-questions")).unwrap().flatten() {
        let value = fs::read_to_string(file.path()).unwrap();
        assert!(!value.contains("do not store"));
        assert!(!value.contains("fixture-parent"));
        assert!(!value.contains("sensitive"));
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn question_routing_uses_the_same_store_and_worktrees_as_watch() {
    let root = scratch("question-registry");
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let legacy_home = root.join(".local/share/feature-skill");
    let xdg = root.join("data store");
    let home = xdg.join("feature-skill");
    let tree_a = root.join("tree-a");
    let tree_b = root.join("tree-b");
    let state_a = tree_a.join(".agent-work");
    let state_b = tree_b.join("nondefault state");
    for (name, tree, state, dir) in [
        ("a", &tree_a, &state_a, ".agent-work"),
        ("b", &tree_b, &state_b, "nondefault state"),
    ] {
        git(
            &repo,
            &["worktree", "add", "-q", "-b", name, tree.to_str().unwrap()],
        );
        write(
            &state.join("feature.json"),
            &json!({ "version": 2, "feature": name, "worktree": tree }),
        );
        run_state(
            state,
            &[("design", "NEED_DOCS", None, "2026-12-17 10:00:00")],
        );
        fs::write(
            state.join("parent-sessions.jsonl"),
            "{\"session_id\":\"shared-parent\"}\n",
        )
        .unwrap();
        registry::register(
            &home,
            &repo,
            AddedVia::Run,
            Some((tree.clone(), dir.into())),
        )
        .unwrap();
    }
    registry::register(&legacy_home, &repo, AddedVia::Run, None).unwrap();

    let call = |event: &str, cwd: &Path, override_home: Option<&Path>, id: &str| {
        use std::io::Write as _;
        let mut child = Command::new("bash")
            .arg(
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../../.claude/hooks/feature_watch_question.sh"),
            )
            .env("HOME", &root)
            .env("XDG_DATA_HOME", &xdg)
            .env("CLAUDE_PROJECT_DIR", &repo)
            .env("FEATURE_SKILL_HOME", override_home.unwrap_or(Path::new("")))
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(
                json!({
                    "hook_event_name": event, "tool_name": "AskUserQuestion",
                    "session_id": "shared-parent", "tool_use_id": id, "cwd": cwd
                })
                .to_string()
                .as_bytes(),
            )
            .unwrap();
        assert!(child.wait().unwrap().success());
    };

    let now = at("2026-12-17 10:30:00");
    let mut observer = Observer::new(home.clone());
    let mut tracker = AttentionTracker::default();
    tracker.prime(&observer.observe(now));
    call("PreToolUse", &repo, None, "ambiguous");
    assert!(!state_a.join("user-questions").exists());
    assert!(!state_b.join("user-questions").exists());
    assert!(tracker.new_events(&observer.observe(now)).is_empty());

    call("PreToolUse", &tree_b, None, "exact");
    let events = tracker.new_events(&observer.observe(now));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].feature_id.as_deref(), Some("b"));
    // A closing hook may run from the shared parent after Watch disconnects the project.
    let id = observer.observe(now).features[0].project_id.clone();
    registry::disconnect(&home, &id).unwrap();
    call("PreToolUse", &tree_b, None, "while-disconnected");
    call("PostToolUse", &repo, None, "exact");
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    assert!(
        !observer
            .observe(now)
            .features
            .iter()
            .any(|f| f.state.attention)
    );

    run_state(
        &state_b,
        &[("design", "FINALIZED", None, "2026-12-17 10:00:00")],
    );
    call("PreToolUse", &tree_b, None, "finalized");
    assert!(!state_a.join("user-questions").exists());

    // An explicit unreadable/uninitialized store must not fall back to the XDG/default one.
    call(
        "PreToolUse",
        &tree_a,
        Some(&root.join("missing")),
        "missing",
    );
    assert!(!state_a.join("user-questions").exists());
    call("PreToolUse", &repo, Some(&legacy_home), "override");
    let events = tracker.new_events(&observer.observe(now));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].feature_id.as_deref(), Some("a"));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn question_routing_uses_bound_event_repository_not_hook_project_fallback() {
    use std::io::Write as _;

    let root = scratch("question-repos");
    let home = root.join("store");
    let mut repos = Vec::new();
    for name in ["a", "b", "unregistered"] {
        let repo = root.join(name);
        let tree = repo.join("feature");
        fs::create_dir(&repo).unwrap();
        git(&repo, &["init", "-q", "-b", "main"]);
        git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
        git(
            &repo,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "feature",
                tree.to_str().unwrap(),
            ],
        );
        let dir = tree.join(".agent-work");
        write(
            &dir.join("feature.json"),
            &json!({ "version": 2, "feature": name, "worktree": tree }),
        );
        run_state(
            &dir,
            &[("design", "NEED_DOCS", None, "2026-12-17 10:00:00")],
        );
        fs::write(
            dir.join("parent-sessions.jsonl"),
            "{\"session_id\":\"shared-parent\"}\n",
        )
        .unwrap();
        if name != "unregistered" {
            registry::register(&home, &repo, AddedVia::Run, None).unwrap();
        }
        repos.push((repo, tree, dir));
    }
    let call = |event: &str, cwd: &Path, sid: &str| {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../.claude/hooks/feature_watch_question.sh");
        let mut child = Command::new("bash")
            .arg(path)
            .env("CLAUDE_PROJECT_DIR", &repos[0].0)
            .env("FEATURE_SKILL_HOME", &home)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(
                json!({
                    "hook_event_name": event, "tool_name": "AskUserQuestion",
                    "session_id": sid, "tool_use_id": "current-question", "cwd": cwd
                })
                .to_string()
                .as_bytes(),
            )
            .unwrap();
        assert!(child.wait().unwrap().success());
    };
    let now = at("2026-12-17 10:30:00");
    let mut observer = Observer::new(home.clone());
    let mut tracker = AttentionTracker::default();
    tracker.prime(&observer.observe(now));
    call("PreToolUse", &repos[2].1, "shared-parent");
    call("PreToolUse", &root, "shared-parent");
    call("PreToolUse", &repos[1].0, "unbound");
    assert!(
        repos
            .iter()
            .all(|(_, _, dir)| !dir.join("user-questions").exists())
    );
    call("PreToolUse", &repos[1].1, "shared-parent");
    let events = tracker.new_events(&observer.observe(now));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].feature_id.as_deref(), Some("b"));
    call("PostToolUse", &repos[1].0, "shared-parent");
    assert!(
        !observer
            .observe(now)
            .features
            .iter()
            .any(|f| f.state.attention)
    );
    assert!(!repos[0].2.join("user-questions").exists());
    fs::remove_dir_all(root).unwrap();
}
