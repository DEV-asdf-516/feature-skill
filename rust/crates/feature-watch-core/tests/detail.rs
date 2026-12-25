use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

use feature_watch_core::detail::{HistoryEntry, LogTail, feature_cost, run_record};
use feature_watch_core::observe::{FeatureView, Snapshot};
use feature_watch_core::state::{classify, unreadable};
use feature_watch_core::time::parse_local;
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
    // A summary from before the counts carries none: null, never a count made from today's log.
    assert_eq!(cost["reported_observed_invocations"], Value::Null);
    assert_eq!(
        cost["main_orchestrator"],
        json!({ "status": "unobserved", "estimated_cost_usd": null, "estimated_observed_requests": null })
    );
    assert_eq!(
        cost["aggregated_at"],
        json!(feature_watch_core::time::format_local(base))
    );
    assert_eq!(cost["stale"], json!(false));

    // Either ledger can be collected independently after the snapshot.
    let later = base + Duration::from_secs(5);
    set_mtime(&dir.join("usage.jsonl"), later);
    assert_eq!(feature_cost(&snap, "t1").unwrap()["stale"], json!(true));
    set_mtime(&dir.join("usage.jsonl"), base);
    let parent_ledger = dir.join("parent-usage.jsonl");
    fs::write(&parent_ledger, "{}\n").unwrap();
    set_mtime(&parent_ledger, later);
    assert_eq!(feature_cost(&snap, "t1").unwrap()["stale"], json!(true));
    set_mtime(&summary, later);
    assert_eq!(feature_cost(&snap, "t1").unwrap()["stale"], json!(false));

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
        json!({ "status": "partial", "estimated_cost_usd": 0.4, "estimated_observed_requests": null })
    );

    // The counts are the summary's, made from the same deduplicated rows as its amounts.
    fs::write(
        &summary,
        json!({ "reported_cost_usd": 0, "reported_observed_invocations": 1, "estimated_cost_usd": 0, "estimated_observed_invocations": 0,
                "main_orchestrator": { "status": "partial", "attributed": { "requests": 2, "cost_unknown_requests": 2, "estimated_cost_usd": 0 } } })
        .to_string(),
    )
    .unwrap();
    fs::write(
        dir.join("usage.jsonl"),
        "{\"cost_usd\":3}\n{\"estimated_cost_usd\":1}\n",
    )
    .unwrap();
    let cost = feature_cost(&snap, "t1").unwrap();
    assert_eq!(cost["reported_observed_invocations"], json!(1));
    assert_eq!(cost["estimated_observed_invocations"], json!(0));
    assert_eq!(
        cost["main_orchestrator"],
        json!({ "status": "partial", "estimated_cost_usd": 0, "estimated_observed_requests": 0 })
    );

    // A total that holds side iterations counts their observed amounts too: a request of unknown
    // cost next to a paid side iteration is an observed parent estimate.
    fs::write(
        &summary,
        json!({ "main_orchestrator": { "status": "partial", "attributed": { "requests": 1, "cost_unknown_requests": 1,
                "estimated_cost_usd": 0, "total_estimated_cost_usd": 0.4,
                "auxiliary": { "iterations": 1, "estimated_cost_usd": 0.4, "cost_unknown_iterations": 0 } } } })
        .to_string(),
    )
    .unwrap();
    assert_eq!(
        feature_cost(&snap, "t1").unwrap()["main_orchestrator"],
        json!({ "status": "partial", "estimated_cost_usd": 0.4, "estimated_observed_requests": 1 })
    );
    fs::write(
        &summary,
        json!({ "estimated_cost_usd": 1.25, "estimated_observed_invocations": 1,
                "incomplete_invocations": 1, "partial_cost_invocations": 1,
                "cost_unknown_reasons": {"CACHE_TTL_SPLIT_MISSING": 1},
                "main_orchestrator": {"status": "partial", "attributed": {
                    "known_cost_requests": 1, "cost_unknown_requests_including_auxiliary": 1,
                    "total_estimated_cost_usd": 4.7734114}}})
        .to_string(),
    )
    .unwrap();
    let cost = feature_cost(&snap, "t1").unwrap();
    assert_eq!(cost["estimated_cost_usd"], json!(1.25));
    assert_eq!(cost["incomplete_invocations"], json!(1));
    assert_eq!(cost["partial_cost_invocations"], json!(1));
    assert_eq!(
        cost["cost_unknown_reasons"]["CACHE_TTL_SPLIT_MISSING"],
        json!(1)
    );
    assert_eq!(
        cost["main_orchestrator"]["estimated_observed_requests"],
        json!(1)
    );
    assert_eq!(cost["main_orchestrator"]["cost_unknown_requests"], json!(1));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn cost_passes_the_feature_total_of_the_summary_and_opens_no_transcript() {
    let root = scratch("feature-total");
    let tree = root.join("t1");
    let snap = snapshot(&[&tree]);
    let dir = tree.join(".agent-work");
    let summary = dir.join("usage-summary.json");
    let mut content = json!({
        "scope": "child_invocations", "estimated_cost_usd": 10, "estimated_observed_invocations": 2,
        "main_orchestrator": { "status": "partial", "child_recorded": 1, "attributed": {
            "requests": 2, "cost_unknown_requests": 0, "total_estimated_cost_usd": 2 } },
    });
    fs::write(&summary, content.to_string()).unwrap();
    let old = feature_cost(&snap, "t1").unwrap();
    assert_eq!(old.get("feature_total"), None);
    assert_eq!(old.get("explore"), None);

    let block = |requests: u64, cost: u64, unknown: u64| json!({ "requests": requests, "estimated_cost_usd": cost, "cost_unknown_requests": unknown });
    let total = json!({
        "confirmed_cost_usd": 15, "child_confirmed_cost_usd": 10,
        "parent_confirmed_cost_usd": 2, "explore_confirmed_cost_usd": 3,
        "complete": false, "incomplete_reasons": ["parent_shared_cost_unknown"],
        "excluded": {
            "parent_shared": block(2, 1, 1), "parent_unattributed_in_window": block(1, 2, 0),
            "explore_shared": block(1, 3, 0), "explore_unattributed": block(1, 3, 0),
            "cost_unknown": { "child_invocations": 0, "parent_requests": 1, "explore_requests": 0 },
            "unobserved_parent_sessions": 0,
        },
    });
    let explore = json!({ "status": "observed", "agents": { "linked": 3 } });
    content["feature_total"] = total.clone();
    content["explore"] = explore.clone();
    fs::write(&summary, content.to_string()).unwrap();

    // Opening this transcript for reading would wait forever.
    let transcript = root.join("agent.jsonl");
    let made = Command::new("mkfifo").arg(&transcript).status().unwrap();
    assert!(made.success());
    let row = json!({ "row": "agent", "transcript_path": transcript }).to_string();
    for ledger in ["usage.jsonl", "parent-usage.jsonl", "explore-usage.jsonl"] {
        fs::write(dir.join(ledger), format!("{row}\n")).unwrap();
    }
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for _ in 0..20 {
            sender.send(feature_cost(&snap, "t1").unwrap()).unwrap();
        }
    });
    for _ in 0..20 {
        let cost = receiver.recv_timeout(Duration::from_secs(20)).unwrap();
        assert_eq!(cost["feature_total"], total);
        assert_eq!(cost["explore"], explore);
        assert_eq!(cost["estimated_cost_usd"], json!(10));
        assert_eq!(cost["main_orchestrator"], old["main_orchestrator"]);
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_row_that_leaves_the_snapshot_and_returns_starts_from_the_recent_tail() {
    let root = scratch("log-return");
    let tree = root.join("t1");
    let shown = snapshot(&[&tree]);
    let log = tree.join(".agent-work/live.log");
    fs::write(&log, lines(0, 10)).unwrap();
    let mut tail = LogTail::default();
    assert!(tail.read(&shown, "t1").unwrap().reset);
    append(&log, &lines(10, 12));
    assert_eq!(tail.read(&shown, "t1").unwrap().text, lines(10, 12));

    tail.retain(&snapshot(&[]));
    let again = tail.read(&shown, "t1").unwrap();
    assert!(again.reset);
    assert_eq!(again.text, lines(0, 12));

    tail.retain(&shown);
    append(&log, &lines(12, 13));
    assert_eq!(tail.read(&shown, "t1").unwrap().text, lines(12, 13));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn recent_history_returns_the_latest_ten_entries_newest_first_and_only_from_a_bounded_file() {
    let history = |snap: &Snapshot, key: &str| run_record(snap, key).and_then(|r| r.history);
    let root = scratch("history");
    let tree = root.join("t1");
    let snap = snapshot(&[&tree]);
    let file = tree.join(".agent-work/run-state.json");
    let at = |i: usize| format!("2026-12-17 10:00:{i:02}");
    let write = |count: usize| {
        let history: Vec<Value> = (0..count)
            .map(|i| json!({ "at": at(i), "stage": format!("s{i}"), "status": "RUNNING", "reason": "R" }))
            .collect();
        fs::write(
            &file,
            json!({ "version": 1, "history": history }).to_string(),
        )
        .unwrap();
    };
    let entry = |i: usize| HistoryEntry {
        at: parse_local(&at(i)),
        stage: Some(format!("s{i}")),
        status: Some("RUNNING".into()),
    };

    assert_eq!(history(&snap, "t1"), None);
    write(0);
    assert_eq!(history(&snap, "t1"), Some(Vec::new()));
    write(3);
    let three: Vec<_> = (0..3).rev().map(entry).collect();
    assert_eq!(history(&snap, "t1"), Some(three));
    write(12);
    let latest: Vec<_> = (2..12).rev().map(entry).collect();
    assert_eq!(history(&snap, "t1"), Some(latest));
    assert_eq!(history(&snap, "unknown"), None);

    // A broken time or field empties only itself.
    let broken = json!({ "history": [{ "at": "yesterday", "stage": 3, "status": "DONE" }] });
    fs::write(&file, broken.to_string()).unwrap();
    let kept = HistoryEntry {
        at: None,
        stage: None,
        status: Some("DONE".into()),
    };
    assert_eq!(history(&snap, "t1"), Some(vec![kept]));

    for unusable in ["{\"history\":[", "{}", "{\"history\":{}}"] {
        fs::write(&file, unusable).unwrap();
        assert_eq!(history(&snap, "t1"), None, "{unusable}");
    }

    // Exactly 1 MiB is read, one byte more is not.
    write(3);
    let text = fs::read_to_string(&file).unwrap();
    let padded = |size: usize| text.clone() + &" ".repeat(size - text.len());
    fs::write(&file, padded(1024 * 1024)).unwrap();
    assert_eq!(history(&snap, "t1").unwrap().len(), 3);
    fs::write(&file, padded(1024 * 1024 + 1)).unwrap();
    let large = run_record(&snap, "t1").unwrap();
    assert_eq!((large.run_id, large.history), (Some(at(0)), None));

    // Of a larger file only the first part is read, whatever follows. The pipe takes 64 KiB more.
    let long: Vec<Value> = (0..3)
        .map(|i| json!({ "at": at(i), "stage": "s" }))
        .collect();
    let mut start = json!({ "version": 1, "history": long }).to_string();
    start.truncate(start.len() - 2);
    fs::remove_file(&file).unwrap();
    let made = Command::new("mkfifo").arg(&file).status().unwrap();
    assert!(made.success());
    let writer = {
        let file = file.clone();
        std::thread::spawn(move || {
            let mut pipe = OpenOptions::new().write(true).open(file).unwrap();
            pipe.write_all(start.as_bytes()).unwrap();
            let (block, mut written) = ([b' '; 4096], start.len());
            while written < 8 * 1024 * 1024 && pipe.write_all(&block).is_ok() {
                written += block.len();
            }
            written
        })
    };
    let part = run_record(&snap, "t1").unwrap();
    assert_eq!((part.run_id, part.history), (Some(at(0)), None));
    let written = writer.join().unwrap();
    assert!(written <= 1024 * 1024 + 128 * 1024, "{written}");
    fs::remove_file(&file).unwrap();

    // The first valid time in the part names the run; without one the run is unknown.
    let filler = "x".repeat(1024 * 1024);
    for (text, run) in [
        (
            format!(
                r#"{{ "history" : [ {{"at":"yesterday"}} , {{"at":"{}"}}, "{filler}"]}}"#,
                at(4)
            ),
            Some(at(4)),
        ),
        (
            format!(
                r#"{{"reason":"say \"history","history":[{{"at":"{}"}},"{filler}"]}}"#,
                at(4)
            ),
            Some(at(4)),
        ),
        (
            format!(
                r#"{{"n":1.5,"metadata":{{"history":[{{"at":"{}"}}]}},"x":null,"history":[{{"at":"{}"}},"{filler}"]}}"#,
                at(3),
                at(4)
            ),
            Some(at(4)),
        ),
        (
            format!(
                r#"{{"metadata":{{"history":[{{"at":"{}"}}]}},"other":"{filler}","history":[]}}"#,
                at(3)
            ),
            None,
        ),
        (
            format!(r#"[{{"history":[{{"at":"{}"}}]}},"{filler}"]"#, at(3)),
            None,
        ),
        (
            format!(r#"{{"other":"{filler}","history":[{{"at":"{}"}}]}}"#, at(4)),
            None,
        ),
        (
            format!(
                r#"{{"history":[{{"reason":"{filler}","at":"{}"}}]}}"#,
                at(4)
            ),
            None,
        ),
        (format!(r#"{{"history":[],"other":"{filler}"}}"#), None),
        (
            format!(r#"{{"history":{{"at":"{}"}},"other":"{filler}"}}"#, at(4)),
            None,
        ),
    ] {
        fs::write(&file, &text).unwrap();
        assert_eq!(run_record(&snap, "t1").unwrap().run_id, run, "{text:.60}");
    }

    // The run is the first valid time, as the classification has it.
    let entry = |at: &str| json!({ "at": at, "stage": "worker", "status": "RUNNING" });
    let entries = [entry("yesterday"), entry(&at(5)), entry(&at(6))];
    let state = json!({
        "version": 1, "stage": "worker", "status": "RUNNING", "history": entries,
    });
    fs::write(&file, state.to_string()).unwrap();
    let classified = classify(file.parent().unwrap(), SystemTime::now()).unwrap();
    assert_eq!(run_record(&snap, "t1").unwrap().run_id, Some(at(5)));
    assert_eq!(classified.run_id, Some(at(5)));

    // A record made for another worktree is not this feature's.
    write(3);
    let foreign = root.join("other");
    fs::create_dir_all(&foreign).unwrap();
    let record = json!({ "version": 2, "feature": "x", "worktree": foreign });
    fs::write(tree.join(".agent-work/feature.json"), record.to_string()).unwrap();
    assert_eq!(history(&snap, "t1"), None);
    fs::remove_dir_all(root).unwrap();
}
