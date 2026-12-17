use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use feature_watch_core::detail::{LogTail, feature_cost};
use feature_watch_core::observe::{FeatureView, Snapshot};
use feature_watch_core::state::unreadable;
use serde_json::{Value, json};

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "feature-watch-detail-{name}-{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
}

/// A snapshot holding one feature per worktree, keyed by the worktree directory name.
fn snapshot(trees: &[&Path]) -> Snapshot {
    let features = trees
        .iter()
        .map(|tree| {
            fs::create_dir_all(tree.join(".agent-work")).unwrap();
            FeatureView {
                key: tree.file_name().unwrap().to_string_lossy().into_owned(),
                project_id: "p".into(),
                feature_id: None,
                worktree: tree.to_path_buf(),
                work_dir: ".agent-work".into(),
                branch: None,
                runtime: None,
                state: unreadable("TEST"),
                last_good_at: None,
            }
        })
        .collect();
    Snapshot {
        observed_at: SystemTime::now(),
        home: PathBuf::from("/nonexistent"),
        projects: Vec::new(),
        features,
    }
}

fn lines(from: usize, to: usize) -> String {
    (from..to)
        .map(|i| format!("line {i:06} ......................\n"))
        .collect()
}

fn append(path: &Path, text: &str) {
    OpenOptions::new()
        .append(true)
        .open(path)
        .unwrap()
        .write_all(text.as_bytes())
        .unwrap();
}

#[test]
fn log_reads_stay_bounded_and_restart_from_the_tail_on_shrink_or_replacement() {
    let root = scratch("log");
    let tree = root.join("t1");
    let other = root.join("t2");
    let snap = snapshot(&[&tree, &other]);
    let log = tree.join(".agent-work/live.log");
    let mut tail = LogTail::default();

    assert_eq!(tail.read(&snap, "t1"), None);
    assert_eq!(tail.read(&snap, "unknown"), None);

    // 3000 lines of 37 bytes: more than 64 KiB, so the first read is a tail of whole lines, at most 200.
    fs::write(&log, lines(0, 3000)).unwrap();
    let first = tail.read(&snap, "t1").unwrap();
    assert!(first.reset);
    assert!(first.text.len() <= 65536);
    assert_eq!(first.text, lines(2800, 3000));

    // A log under 64 KiB with more than 200 lines is still cut to 200 whole lines.
    fs::write(other.join(".agent-work/live.log"), lines(0, 500)).unwrap();
    assert_eq!(tail.read(&snap, "t2").unwrap().text, lines(300, 500));

    // Appends return only the new bytes.
    append(&log, &lines(3000, 3002));
    let next = tail.read(&snap, "t1").unwrap();
    assert_eq!((next.text, next.reset), (lines(3000, 3002), false));
    assert_eq!(tail.read(&snap, "t1").unwrap().text, "");

    // A large append is capped at 64 KiB per read and continues where it stopped.
    let big = lines(3002, 6002);
    append(&log, &big);
    let a = tail.read(&snap, "t1").unwrap();
    let b = tail.read(&snap, "t1").unwrap();
    assert_eq!((a.text.len(), a.reset, b.reset), (65536, false, false));
    assert_eq!(format!("{}{}", a.text, b.text), big);

    // Truncation restarts from the tail.
    fs::write(&log, lines(0, 3)).unwrap();
    let shrunk = tail.read(&snap, "t1").unwrap();
    assert_eq!((shrunk.text, shrunk.reset), (lines(0, 3), true));

    // Replacement by rename (new inode) restarts from the tail even when the new file is larger.
    let replacement = tree.join(".agent-work/live.log.new");
    fs::write(&replacement, lines(10, 20)).unwrap();
    fs::rename(&replacement, &log).unwrap();
    let replaced = tail.read(&snap, "t1").unwrap();
    assert_eq!((replaced.text, replaced.reset), (lines(10, 20), true));
    fs::remove_dir_all(root).unwrap();
}

fn set_mtime(path: &Path, at: SystemTime) {
    File::options()
        .write(true)
        .open(path)
        .unwrap()
        .set_modified(at)
        .unwrap();
}

#[test]
fn cost_separates_reported_estimated_and_unobserved_and_never_shows_zero_for_missing_data() {
    let root = scratch("cost");
    let tree = root.join("t1");
    let snap = snapshot(&[&tree]);
    let dir = tree.join(".agent-work");
    let not_aggregated = json!({ "status": "NOT_AGGREGATED" });

    assert_eq!(feature_cost(&snap, "unknown"), None);
    assert_eq!(feature_cost(&snap, "t1"), Some(not_aggregated.clone()));
    fs::write(dir.join("usage-summary.json"), "{\"reported_cost_usd\":").unwrap();
    assert_eq!(feature_cost(&snap, "t1"), Some(not_aggregated));

    let summary = dir.join("usage-summary.json");
    fs::write(
        &summary,
        json!({ "invocations": 4, "reported_cost_usd": 1.25, "estimated_cost_usd": 0.5,
                "cost_unknown_invocations": 1, "usage_unobserved_invocations": 2,
                "main_orchestrator": { "status": "unobserved", "reason": "x" } })
        .to_string(),
    )
    .unwrap();
    let base = SystemTime::now() - Duration::from_secs(600);
    set_mtime(&summary, base);
    fs::write(dir.join("usage.jsonl"), "{}\n").unwrap();
    set_mtime(&dir.join("usage.jsonl"), base - Duration::from_secs(5));
    let cost = feature_cost(&snap, "t1").unwrap();
    assert_eq!(cost["status"], "AGGREGATED");
    assert_eq!(cost["reported_cost_usd"], json!(1.25));
    assert_eq!(cost["estimated_cost_usd"], json!(0.5));
    assert_eq!(cost["cost_unknown_invocations"], json!(1));
    assert_eq!(cost["usage_unobserved_invocations"], json!(2));
    assert_eq!(
        cost["main_orchestrator"],
        json!({ "status": "unobserved", "estimated_cost_usd": null })
    );
    assert_eq!(
        cost["aggregated_at"],
        json!(feature_watch_core::time::format_local(base))
    );
    assert_eq!(cost["stale"], json!(false));

    // usage.jsonl newer than the summary: later calls are not included.
    set_mtime(&dir.join("usage.jsonl"), base + Duration::from_secs(5));
    assert_eq!(feature_cost(&snap, "t1").unwrap()["stale"], json!(true));

    // Missing amounts stay null and the attributed parent estimate is shown separately.
    fs::write(
        &summary,
        json!({ "reported_cost_usd": null,
                "main_orchestrator": { "status": "partial", "attributed": { "estimated_cost_usd": 0.3, "total_estimated_cost_usd": 0.4 } } })
        .to_string(),
    )
    .unwrap();
    let cost = feature_cost(&snap, "t1").unwrap();
    assert_eq!(cost["reported_cost_usd"], Value::Null);
    assert_eq!(cost["estimated_cost_usd"], Value::Null);
    assert_eq!(
        cost["main_orchestrator"],
        json!({ "status": "partial", "estimated_cost_usd": 0.4 })
    );
    fs::remove_dir_all(root).unwrap();
}
