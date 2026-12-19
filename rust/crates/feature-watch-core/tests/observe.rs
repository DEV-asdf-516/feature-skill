use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use feature_watch_core::observe::Observer;
use feature_watch_core::registry::{self, AddedVia};

fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("feature-watch-core-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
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
fn a_repository_registered_after_the_first_observation_shows_its_started_feature_next_time() {
    let root = scratch("late-register");
    let home = root.join("home");
    let repo = root.join("프로젝트 하나");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let tree = root.join("프로젝트 하나-feature-f1");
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
    fs::create_dir_all(tree.join(".agent-work")).unwrap();
    fs::write(
        tree.join(".agent-work/feature.json"),
        r#"{"version":1,"feature":"f1","branch":"feature/f1"}"#,
    )
    .unwrap();

    let mut observer = Observer::new(home.clone());
    let now = SystemTime::now();
    let first = observer.observe(now);
    assert!(first.projects.is_empty() && first.features.is_empty());

    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    let next = observer.observe(now + Duration::from_secs(2));
    assert_eq!(next.projects.len(), 1);
    assert!(next.projects[0].diagnostics.is_empty());
    assert_eq!(next.features.len(), 1);
    let feature = &next.features[0];
    assert_eq!(feature.worktree, tree);
    assert_eq!(feature.project_id, next.projects[0].id);
    assert_eq!(feature.feature_id.as_deref(), Some("f1"));
    assert_eq!(feature.branch.as_deref(), Some("feature/f1"));
    assert_eq!(feature.runtime, None);
    assert_eq!(feature.work_dir, ".agent-work");
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_broken_record_is_kept_once_then_makes_only_its_own_row_unreadable() {
    let root = scratch("broken");
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let state = r#"{"version":1,"stage":"design","status":"NEED_DOCS","reason":"DESIGN_MISSING","history":[{"stage":"design","status":"NEED_DOCS","reason":"DESIGN_MISSING","at":"2026-12-17 10:00:00"}]}"#;
    let trees: Vec<PathBuf> = ["f1", "f2"]
        .iter()
        .map(|id| {
            let tree = root.join(format!("repo-{id}"));
            git(
                &repo,
                &["worktree", "add", "-q", "-b", id, tree.to_str().unwrap()],
            );
            fs::create_dir_all(tree.join(".agent-work")).unwrap();
            fs::write(
                tree.join(".agent-work/feature.json"),
                format!(r#"{{"version":2,"feature":"{id}"}}"#),
            )
            .unwrap();
            fs::write(tree.join(".agent-work/run-state.json"), state).unwrap();
            tree
        })
        .collect();
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    let mut observer = Observer::new(home);
    let first = SystemTime::now();
    let category = |snapshot: &feature_watch_core::observe::Snapshot, tree: &PathBuf| {
        let f = snapshot
            .features
            .iter()
            .find(|f| f.worktree == *tree)
            .unwrap();
        (f.state.category, f.last_good_at)
    };
    let s1 = observer.observe(first);
    assert_eq!(category(&s1, &trees[1]), ("DOCS_WAIT", Some(first)));

    fs::write(
        trees[1].join(".agent-work/run-state.json"),
        "{\"version\":1,",
    )
    .unwrap();
    let s2 = observer.observe(first + Duration::from_secs(2));
    assert_eq!(category(&s2, &trees[1]), ("DOCS_WAIT", Some(first)));
    let s3 = observer.observe(first + Duration::from_secs(4));
    assert_eq!(category(&s3, &trees[1]), ("UNREADABLE", Some(first)));
    let row = s3.features.iter().find(|f| f.worktree == trees[1]).unwrap();
    assert_eq!(row.state.reason.as_deref(), Some("RUN_STATE_UNREADABLE"));
    assert!(!row.state.attention);
    assert_eq!(category(&s3, &trees[0]).0, "DOCS_WAIT");
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn corrupt_or_unknown_version_feature_and_runtime_records_make_only_their_row_unreadable() {
    let root = scratch("records");
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let state = r#"{"version":1,"stage":"design","status":"NEED_DOCS","reason":"DESIGN_MISSING","history":[{"stage":"design","status":"NEED_DOCS","reason":"DESIGN_MISSING","at":"2026-12-17 10:00:00"}]}"#;
    let cases: [(&str, &str, &str); 8] = [
        ("ok", r#"{"version":2,"feature":"ok"}"#, ""),
        ("badfeature", r#"{"version":2,"feature":"#, ""),
        ("newfeature", r#"{"version":9,"feature":"newfeature"}"#, ""),
        (
            "newruntime",
            r#"{"version":2,"feature":"newruntime"}"#,
            r#"{"version":7,"runtime_id":"r","commit":"c"}"#,
        ),
        ("noversion", r#"{"feature":"noversion"}"#, ""),
        ("noidentity", r#"{"version":2}"#, ""),
        ("emptyobject", "{}", ""),
        (
            "badruntime",
            r#"{"version":2,"feature":"badruntime"}"#,
            r#"{"version":1}"#,
        ),
    ];
    let mut trees = Vec::new();
    for (id, feature, runtime) in cases {
        let tree = root.join(format!("repo-{id}"));
        git(
            &repo,
            &["worktree", "add", "-q", "-b", id, tree.to_str().unwrap()],
        );
        fs::create_dir_all(tree.join(".agent-work")).unwrap();
        fs::write(tree.join(".agent-work/feature.json"), feature).unwrap();
        if !runtime.is_empty() {
            fs::write(tree.join(".agent-work/runtime.json"), runtime).unwrap();
        }
        fs::write(tree.join(".agent-work/run-state.json"), state).unwrap();
        trees.push(tree);
    }
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    let mut observer = Observer::new(home);
    let first = SystemTime::now();
    observer.observe(first);
    let snapshot = observer.observe(first + Duration::from_secs(2));
    let row = |tree: &PathBuf| {
        let f = snapshot
            .features
            .iter()
            .find(|f| f.worktree == *tree)
            .unwrap();
        (f.state.category, f.state.reason.clone(), f.state.attention)
    };
    assert_eq!(row(&trees[0]).0, "DOCS_WAIT");
    assert_eq!(
        row(&trees[1]),
        (
            "UNREADABLE",
            Some("FEATURE_RECORD_UNREADABLE".into()),
            false
        )
    );
    assert_eq!(
        row(&trees[2]),
        (
            "UNREADABLE",
            Some("FEATURE_RECORD_UNKNOWN_VERSION".into()),
            false
        )
    );
    assert_eq!(
        row(&trees[3]),
        (
            "UNREADABLE",
            Some("RUNTIME_RECORD_UNKNOWN_VERSION".into()),
            false
        )
    );
    for (index, reason) in [
        (4, "FEATURE_RECORD_UNREADABLE"),
        (5, "FEATURE_RECORD_UNREADABLE"),
        (6, "FEATURE_RECORD_UNREADABLE"),
        (7, "RUNTIME_RECORD_UNREADABLE"),
    ] {
        assert_eq!(
            row(&trees[index]),
            ("UNREADABLE", Some(reason.into()), false)
        );
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn the_attention_fingerprint_changes_with_the_registry_and_the_worktree_metadata() {
    let root = scratch("fingerprint");
    let home = root.join("home");
    let repo = root.join("repo");
    let other = root.join("other");
    for dir in [&repo, &other] {
        fs::create_dir_all(dir).unwrap();
        git(dir, &["init", "-q", "-b", "main"]);
        git(dir, &["commit", "-q", "--allow-empty", "-m", "init"]);
    }
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    let mut observer = Observer::new(home.clone());
    observer.observe(SystemTime::now());
    let base = observer.attention_fingerprint();
    assert_eq!(observer.attention_fingerprint(), base);

    registry::register(&home, &other, AddedVia::App, None).unwrap();
    let registered = observer.attention_fingerprint();
    assert_ne!(registered, base);

    observer.observe(SystemTime::now());
    let observed = observer.attention_fingerprint();
    let tree = root.join("repo-f1");
    git(
        &repo,
        &["worktree", "add", "-q", "-b", "f1", tree.to_str().unwrap()],
    );
    assert_ne!(observer.attention_fingerprint(), observed);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_work_dir_confirmed_for_a_worktree_wins_over_the_project_wide_one() {
    let root = scratch("work-dir");
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let tree = |name: &str| {
        let tree = root.join(name);
        git(
            &repo,
            &["worktree", "add", "-q", "-b", name, tree.to_str().unwrap()],
        );
        tree
    };
    let (one, two) = (tree("f1"), tree("f2"));
    let feature = |tree: &Path, work_dir: &str, id: &str| {
        let dir = tree.join(work_dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("feature.json"),
            format!(r#"{{"version":1,"feature":"{id}","branch":"{id}"}}"#),
        )
        .unwrap();
    };
    feature(&one, ".runs", "f1");
    feature(&two, "custom", "f2");
    feature(&one, "custom", "wrong");
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    registry::register(
        &home,
        &one,
        AddedVia::Run,
        Some((one.clone(), ".runs".into())),
    )
    .unwrap();
    let seen = |home: &Path| {
        let mut observer = Observer::new(home.to_path_buf());
        let snapshot = observer.observe(SystemTime::now());
        let mut seen: Vec<_> = snapshot
            .features
            .iter()
            .map(|f| (f.worktree.clone(), f.work_dir.clone(), f.feature_id.clone()))
            .collect();
        seen.sort();
        seen
    };

    registry::set_work_dir(&home, &repo, "custom").unwrap();
    assert_eq!(
        seen(&home),
        vec![
            (one.clone(), ".runs".to_string(), Some("f1".to_string())),
            (two.clone(), "custom".to_string(), Some("f2".to_string())),
        ]
    );

    // An absolute WORK_DIR belongs to the worktree holding it, never to every worktree.
    let absolute = two.join("custom");
    registry::set_work_dir(&home, &repo, absolute.to_str().unwrap()).unwrap();
    assert_eq!(
        seen(&home),
        vec![
            (one.clone(), ".runs".to_string(), Some("f1".to_string())),
            (
                two.clone(),
                absolute.to_str().unwrap().to_string(),
                Some("f2".to_string())
            ),
        ]
    );

    // A worktree nested inside another: the absolute WORK_DIR belongs to the inner one only.
    let nested = repo.join("nested");
    git(
        &repo,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "n1",
            nested.to_str().unwrap(),
        ],
    );
    feature(&nested, "abs", "n1");
    let absolute = nested.join("abs");
    registry::set_work_dir(&home, &repo, absolute.to_str().unwrap()).unwrap();
    assert_eq!(
        seen(&home),
        vec![
            (one.clone(), ".runs".to_string(), Some("f1".to_string())),
            (
                nested.clone(),
                absolute.to_str().unwrap().to_string(),
                Some("n1".to_string())
            ),
        ]
    );

    // A relative WORK_DIR that leaves the worktree would name one directory for every worktree.
    feature(&root, "shared", "s1");
    registry::set_work_dir(&home, &repo, "../shared").unwrap();
    assert_eq!(
        seen(&home),
        vec![(one.clone(), ".runs".to_string(), Some("f1".to_string()))]
    );

    // A feature record made for another worktree is not this worktree's row.
    feature(&two, "custom", "f2");
    fs::write(
        two.join("custom/feature.json"),
        format!(
            r#"{{"version":1,"feature":"f2","branch":"f2","worktree":"{}"}}"#,
            one.display()
        ),
    )
    .unwrap();
    registry::set_work_dir(&home, &repo, "custom").unwrap();
    assert_eq!(
        seen(&home),
        vec![(one.clone(), ".runs".to_string(), Some("f1".to_string()))]
    );
    // Its own runtime record keeps the row, but the details come from its own WORK_DIR, never the
    // directory holding the other worktree's record.
    fs::create_dir_all(two.join(".agent-work")).unwrap();
    fs::write(
        two.join(".agent-work/runtime.json"),
        r#"{"version":1,"runtime_id":"rt","commit":"abc1234"}"#,
    )
    .unwrap();
    fs::write(
        two.join("custom/usage-summary.json"),
        r#"{"reported_cost_usd":9}"#,
    )
    .unwrap();
    fs::write(two.join("custom/live.log"), "other feature's log\n").unwrap();
    assert_eq!(
        seen(&home),
        vec![
            (one.clone(), ".runs".to_string(), Some("f1".to_string())),
            (two.clone(), ".agent-work".to_string(), None),
        ]
    );
    let snapshot = Observer::new(home.clone()).observe(SystemTime::now());
    let key = snapshot
        .features
        .iter()
        .find(|f| f.worktree == two)
        .unwrap()
        .key
        .clone();
    assert_eq!(
        feature_watch_core::detail::feature_cost(&snapshot, &key),
        Some(serde_json::json!({ "status": "NOT_AGGREGATED" }))
    );
    let mut tail = feature_watch_core::detail::LogTail::default();
    let log = tail.read(&snapshot, &key);
    assert!(
        log.as_ref()
            .is_none_or(|chunk| !chunk.text.contains("other feature")),
        "{log:?}"
    );

    // The default WORK_DIR itself holds the other worktree's record next to this worktree's
    // runtime record: the row stays, but its state, cost and log are none of that directory's.
    registry::set_work_dir(&home, &repo, ".agent-work").unwrap();
    fs::write(
        two.join(".agent-work/feature.json"),
        format!(
            r#"{{"version":1,"feature":"f2","branch":"f2","worktree":"{}"}}"#,
            one.display()
        ),
    )
    .unwrap();
    fs::write(
        two.join(".agent-work/usage-summary.json"),
        r#"{"reported_cost_usd":9}"#,
    )
    .unwrap();
    fs::write(two.join(".agent-work/live.log"), "other feature's log\n").unwrap();
    let snapshot = Observer::new(home.clone()).observe(SystemTime::now());
    let row = snapshot
        .features
        .iter()
        .find(|f| f.worktree == two)
        .unwrap();
    assert_eq!(
        (row.work_dir.as_str(), row.feature_id.as_deref()),
        (".agent-work", None)
    );
    assert_eq!(row.state.category, "UNREADABLE");
    assert_eq!(row.state.reason.as_deref(), Some("WORK_DIR_UNRESOLVED"));
    assert_eq!(
        feature_watch_core::detail::feature_cost(&snapshot, &row.key),
        Some(serde_json::json!({ "status": "NOT_AGGREGATED" }))
    );
    assert_eq!(
        feature_watch_core::detail::LogTail::default().read(&snapshot, &row.key),
        None
    );
    // The same record after its worktree was removed: a path that no longer resolves is not this
    // worktree's either.
    let gone = root.join("removed-worktree");
    fs::write(
        two.join(".agent-work/feature.json"),
        format!(
            r#"{{"version":1,"feature":"f2","branch":"f2","worktree":"{}"}}"#,
            gone.display()
        ),
    )
    .unwrap();
    let snapshot = Observer::new(home.clone()).observe(SystemTime::now());
    let row = snapshot
        .features
        .iter()
        .find(|f| f.worktree == two)
        .unwrap();
    assert_eq!(row.state.reason.as_deref(), Some("WORK_DIR_UNRESOLVED"));
    assert_eq!(
        feature_watch_core::detail::feature_cost(&snapshot, &row.key),
        Some(serde_json::json!({ "status": "NOT_AGGREGATED" }))
    );
    assert_eq!(
        feature_watch_core::detail::LogTail::default().read(&snapshot, &row.key),
        None
    );
    fs::remove_dir_all(root).unwrap();
}
