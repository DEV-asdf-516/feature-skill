//! Continuation, finished-run and last-activity records.

use super::*;

fn lstart(pid: u32) -> String {
    let out = Command::new("ps")
        .env("LC_ALL", "C")
        .args(["-o", "lstart=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn continuation(dir: &Path, file: &str, record: Value) {
    write(&dir.join("native-agent/continuation").join(file), &record);
}

fn resuming_record(request_id: &str, generation: &str, supervisor_generation: &str) -> Value {
    let pid = std::process::id();
    json!({ "version": 2, "request_id": request_id, "generation": generation, "phase": "RESUMING",
            "supervisor": { "pid": pid, "lstart": lstart(pid), "generation": supervisor_generation } })
}

#[test]
fn a_continuation_counts_only_for_its_own_request_and_generation() {
    let dir = scratch("continuation");
    let request = dir.join("native-agent/requests/r1.json");
    write(
        &request,
        &json!({ "version": 1, "request_id": "r1", "state": "DISPATCHED", "role": "reviewer", "created_at": "2026-12-17T10:05:00+0900" }),
    );
    write(
        &dir.join("native-agent/pending.json"),
        &json!({ "version": 1, "request_id": "r1", "request_path": request }),
    );
    run_state(
        &dir,
        &[(
            "review",
            "NATIVE_AGENT_REQUIRED",
            None,
            "2026-12-17 10:05:00",
        )],
    );
    let native = |dir: &Path| observe(dir).map(|s| s.native.unwrap().state);

    continuation(&dir, "r1.json", resuming_record("r1", "g2", "g2"));
    assert_eq!(native(&dir), Ok("RESUMING"));
    // A supervisor left over from an earlier generation does not resume this one.
    continuation(&dir, "r1.json", resuming_record("r1", "g2", "g1"));
    assert_eq!(native(&dir), Ok("DISPATCHED"));
    continuation(&dir, "r1.json", resuming_record("r1", "g2", "g2"));
    fs::write(dir.join("native-agent/continuation/r1.cancel"), "g2\n").unwrap();
    assert_eq!(native(&dir), Ok("CANCELLED"));
    fs::remove_file(dir.join("native-agent/continuation/r1.cancel")).unwrap();
    // The record in r1.json must be about r1 and carry a generation.
    continuation(&dir, "r1.json", resuming_record("r2", "g2", "g2"));
    assert_eq!(native(&dir), Err("NATIVE_RECORD_CONTRADICTORY"));
    continuation(
        &dir,
        "r1.json",
        json!({ "version": 2, "request_id": "r1", "phase": "STOPPED", "outcome": { "code": "OWNER_SESSION_GONE" } }),
    );
    assert_eq!(native(&dir), Err("NATIVE_RECORD_CONTRADICTORY"));

    // RUNNING without a live runner lock: only the pending request's own resuming record of a known
    // version and its generation shows it runs.
    run_state(&dir, &[("review", "RUNNING", None, "2026-12-17 10:06:00")]);
    fs::remove_file(dir.join("native-agent/continuation/r1.json")).unwrap();
    continuation(&dir, "r2.json", resuming_record("r2", "g1", "g1"));
    assert_eq!(
        shown(&dir).0,
        "CHECK_NEEDED",
        "r2 is not the pending request"
    );
    // pending.json naming r2 but pointing at r1's request contradicts itself.
    write(
        &dir.join("native-agent/pending.json"),
        &json!({ "version": 1, "request_id": "r2", "request_path": request }),
    );
    assert_eq!(shown(&dir).0, "CHECK_NEEDED", "request file is r1's");
    let request2 = dir.join("native-agent/requests/r2.json");
    write(
        &request2,
        &json!({ "version": 9, "request_id": "r2", "state": "DISPATCHED", "role": "reviewer" }),
    );
    write(
        &dir.join("native-agent/pending.json"),
        &json!({ "version": 1, "request_id": "r2", "request_path": request2 }),
    );
    assert_eq!(shown(&dir).0, "CHECK_NEEDED", "unknown request version");
    write(
        &request2,
        &json!({ "version": 1, "request_id": "r2", "state": "DISPATCHED", "role": "reviewer" }),
    );
    assert_eq!(shown(&dir).0, "RUNNING");
    continuation(&dir, "r2.json", resuming_record("r2", "g1", "g0"));
    assert_eq!(shown(&dir).0, "CHECK_NEEDED");
    continuation(&dir, "r2.json", resuming_record("r3", "g1", "g1"));
    assert_eq!(shown(&dir).0, "CHECK_NEEDED");
    let mut unknown = resuming_record("r2", "g1", "g1");
    unknown["version"] = json!(3);
    continuation(&dir, "r2.json", unknown);
    assert_eq!(shown(&dir).0, "CHECK_NEEDED");
    continuation(&dir, "r2.json", resuming_record("r2", "g1", "g1"));
    assert_eq!(shown(&dir).0, "RUNNING");
    fs::write(dir.join("native-agent/continuation/r2.cancel"), "g1").unwrap();
    assert_eq!(shown(&dir).0, "CHECK_NEEDED");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_finished_run_without_an_end_time_has_no_elapsed_time() {
    let dir = scratch("finished");
    run_state(
        &dir,
        &[
            ("worker", "RUNNING", None, "2026-12-17 10:00:00"),
            ("verify", "DONE", None, "not a time"),
        ],
    );
    let state = observe(&dir).unwrap();
    assert_eq!(state.category, "FINISHED");
    assert_eq!(state.finished.unwrap().at, None);
    assert_eq!(
        (state.times.total_elapsed_sec, state.times.state_elapsed_sec),
        (None, None)
    );
    assert_eq!(
        classify(&dir, at("2026-12-18 11:00:00"))
            .unwrap()
            .times
            .total_elapsed_sec,
        None
    );

    run_state(
        &dir,
        &[
            ("worker", "RUNNING", None, "2026-12-17 10:00:00"),
            ("verify", "DONE", None, "2026-12-17 10:30:00"),
        ],
    );
    assert_eq!(observe(&dir).unwrap().times.total_elapsed_sec, Some(1800));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_finished_run_tells_whether_it_was_applied_to_the_source() {
    let root = scratch("applied");
    let (source, worktree) = (root.join("source"), root.join("wt"));
    let dir = worktree.join(".agent-work");
    write(
        &dir.join("feature.json"),
        &json!({ "version": 2, "feature": "f", "worktree": worktree, "source_root": source, "created_at": "c1" }),
    );
    write(
        &dir.join("review-escalation-resume.json"),
        &json!({ "version": 2, "escalation_id": "e1", "next_step": "ACCEPTED" }),
    );
    let finished = |result: &str| {
        run_state(
            &dir,
            &[
                ("worker", "RUNNING", None, "2026-12-17 10:00:00"),
                ("review", result, None, "2026-12-17 10:30:00"),
            ],
        );
    };
    let acceptance = |status: &str, clock: &str, escalation: &str| {
        write(
            &dir.join("user-acceptance.json"),
            &json!({ "version": 1, "escalation_id": escalation, "apply_status": status, "recorded_at": format_local(at(clock)) }),
        );
    };
    let finalize = |stamp: &str, record: Value| {
        let mut base = json!({ "version": 2, "worktree": worktree, "bootstrap_created_at": "c1", "approval": "APPROVED",
            "acceptance": null, "status": "APPLIED_CLEANUP_INCOMPLETE", "updated_at": format_local(at("2026-12-17 10:40:00")) });
        for (key, value) in record.as_object().unwrap() {
            base[key] = value.clone();
        }
        write(
            &source
                .join(".agent-work/archive/worktree/f")
                .join(stamp)
                .join("finalize.json"),
            &base,
        );
    };
    let result = |dir: &Path| {
        let state = observe(dir).unwrap();
        (state.label, state.finished.unwrap().source_applied)
    };
    let unapplied = "리뷰 미승인 수용으로 종료".to_string();

    finished("USER_ACCEPTED_UNAPPROVED");
    assert_eq!(result(&dir), (unapplied.clone(), None));
    acceptance("NOT_APPLIED", "2026-12-17 10:29:00", "e1");
    assert_eq!(result(&dir), (unapplied.clone(), Some(false)));
    acceptance("APPLIED_UNAPPROVED", "2026-12-17 10:29:00", "e1");
    assert_eq!(
        result(&dir),
        ("리뷰 미승인 수용, 원본 반영됨".to_string(), Some(true))
    );
    // A record from an earlier run or of another escalation is not this run's.
    acceptance("APPLIED_UNAPPROVED", "2026-12-17 09:00:00", "e1");
    assert_eq!(result(&dir), (unapplied.clone(), None));
    acceptance("APPLIED_UNAPPROVED", "2026-12-17 10:29:00", "e0");
    assert_eq!(result(&dir), (unapplied.clone(), None));
    // The finalize record tells it even when the acceptance record missed the update.
    acceptance("NOT_APPLIED", "2026-12-17 10:29:00", "e1");
    finalize(
        "20261217-104000",
        json!({ "approval": "USER_ACCEPTED_UNAPPROVED", "acceptance": { "escalation_id": "e1" }, "status": "APPLIED_UNAPPROVED" }),
    );
    assert_eq!(result(&dir).1, Some(true));

    // An approved run applied with the cleanup left over keeps its worktree.
    finished("DONE");
    assert_eq!(result(&dir), ("완료".to_string(), Some(false)));
    finalize("20261217-104500", json!({}));
    assert_eq!(result(&dir), ("완료, 원본 반영됨".to_string(), Some(true)));
    finalize("20261217-104500", json!({ "bootstrap_created_at": "c0" }));
    assert_eq!(result(&dir).1, Some(false), "another lifecycle");
    finalize("20261217-104500", json!({ "status": "APPLY_INCOMPLETE" }));
    assert_eq!(result(&dir).1, None);
    // A bound record with no status or one finalize does not write tells nothing, unlike none.
    for status in [Value::Null, json!("SOMETHING_NEW"), json!("PENDING")] {
        finalize("20261217-104500", json!({ "status": status }));
        assert_eq!(result(&dir).1, None, "{status}");
    }
    finalize("20261217-104500", json!({ "status": "CONFLICT" }));
    assert_eq!(result(&dir).1, Some(false));
    // The newest record that cannot be read may be this run's: no answer, and no older one used.
    finalize("20261217-104500", json!({}));
    let newest = source.join(".agent-work/archive/worktree/f/20261217-105000/finalize.json");
    fs::create_dir_all(newest.parent().unwrap()).unwrap();
    fs::write(&newest, "{ cut").unwrap();
    assert_eq!(result(&dir).1, None, "unreadable newest");
    fs::write(
        &newest,
        json!({ "version": 3, "status": "PENDING" }).to_string(),
    )
    .unwrap();
    assert_eq!(result(&dir).1, None, "unknown version");
    // A readable record shown to be another lifecycle's is skipped for the older one of this run.
    finalize(
        "20261217-105000",
        json!({ "bootstrap_created_at": "c0", "status": "PENDING" }),
    );
    assert_eq!(result(&dir).1, Some(true));
    // A newest record missing a binding field or with an unreadable time may be this run's: no
    // answer, even with an older applied record of this run.
    for (key, value) in [
        ("worktree", Value::Null),
        ("bootstrap_created_at", Value::Null),
        ("approval", Value::Null),
        ("updated_at", Value::Null),
        ("updated_at", json!("not a time")),
    ] {
        finalize(
            "20261217-105000",
            json!({ "status": "PENDING", key: value }),
        );
        assert_eq!(result(&dir).1, None, "{key} {value}");
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn last_activity_counts_valid_unit_records_and_recorded_answers_only() {
    let dir = scratch("activity");
    run_state(
        &dir,
        &[(
            "worker",
            "NEED_USER",
            Some("ASK_USER"),
            "2026-12-17 10:00:00",
        )],
    );
    let touch = |path: &Path, clock: &str| {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "{}").unwrap();
        fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(at(clock))
            .unwrap();
    };
    let last = |dir: &Path| observe(dir).unwrap().times.last_activity_at;
    assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")));
    // A done.json outside the unit list or not valid under it is no activity of this run.
    touch(&dir.join("units/99-gone/done.json"), "2026-12-17 10:40:00");
    assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")));
    // The user's recorded answer of this run is; rewriting the file, other lines or an earlier
    // answer are not.
    let decision = |clock: &str| {
        json!({ "type": "USER_DECISION", "id": "UD-001", "scope": "impl", "question": "어느 쪽?", "answer": "A",
                "link": { "kind": "ESCALATION", "key": "B-001" }, "source": { "kind": "ASK_USER_QUESTION" },
                "recorded_at": format_local(at(clock)) })
    };
    fs::write(
        dir.join("decisions.jsonl"),
        format!(
            "{}\n{{\"type\":\"OTHER\",\"recorded_at\":\"2026-12-17T10:50:00+0900\"}}\nbroken\n",
            decision("2026-12-17 09:00:00")
        ),
    )
    .unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")));
    // A line that only says USER_DECISION without the fields the runner writes is not an answer.
    for key in ["id", "scope", "question", "answer", "source"] {
        let mut partial = decision("2026-12-17 10:20:00");
        partial.as_object_mut().unwrap().remove(key);
        fs::write(dir.join("decisions.jsonl"), format!("{partial}\n")).unwrap();
        assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "{key}");
    }
    // Values outside the ledger schema: another scope, an empty or unknown link kind, an empty source kind.
    for (key, value) in [
        ("scope", json!("other")),
        ("link", json!({ "kind": "", "key": "B-001" })),
        ("link", json!({ "kind": "OTHER", "key": "B-001" })),
        ("link", json!({ "kind": "ESCALATION", "key": "" })),
        ("source", json!({ "kind": "" })),
    ] {
        let mut wrong = decision("2026-12-17 10:20:00");
        wrong[key] = value;
        fs::write(dir.join("decisions.jsonl"), format!("{wrong}\n")).unwrap();
        assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "{key}");
    }
    // What the ledger reader (feature-contract read_journal) rejects is no answer either: a gap or
    // review issue answer outside impl, a malformed key of its kind, a placeholder text.
    for (key, value) in [
        ("link", json!({ "kind": "WORKER_GAP", "key": "01-a#1" })),
        ("link", json!({ "kind": "REVIEW_ISSUE", "key": "R-1" })),
    ] {
        let mut wrong = decision("2026-12-17 10:20:00");
        wrong[key] = value;
        wrong["scope"] = json!("design");
        fs::write(dir.join("decisions.jsonl"), format!("{wrong}\n")).unwrap();
        assert_eq!(
            last(&dir),
            Some(at("2026-12-17 10:00:00")),
            "design gap answer"
        );
    }
    for (key, value) in [
        ("link", json!({ "kind": "WORKER_GAP", "key": "a#1" })),
        ("link", json!({ "kind": "WORKER_GAP", "key": "01-A#1" })),
        ("link", json!({ "kind": "WORKER_GAP", "key": "01-a#x" })),
        ("link", json!({ "kind": "REVIEW_ISSUE", "key": "R 1" })),
        ("link", json!({ "kind": "REVIEW_ISSUE", "key": "R-1@x" })),
        ("link", json!({ "kind": "ESCALATION", "key": "B 001" })),
        ("answer", json!(" <답> ")),
        ("answer", json!("   ")),
        ("id", json!("x")),
        ("id", json!("UD-01")),
        ("source", json!({ "kind": "OTHER" })),
        ("source", json!({ "kind": "USER_MESSAGE", "extra": 1 })),
        ("options", json!([1])),
        ("options", json!(["A", " "])),
        ("recorded_by", json!("me")),
        ("scope_extension", json!([{ "unit": "01-a", "paths": [] }])),
        ("question", json!("<질문>")),
        ("options", json!(["A", "<선택>"])),
    ] {
        let mut wrong = decision("2026-12-17 10:20:00");
        wrong[key] = value.clone();
        fs::write(dir.join("decisions.jsonl"), format!("{wrong}\n")).unwrap();
        assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "{key} {value}");
    }
    for key in [
        json!({ "kind": "WORKER_GAP", "key": "01-core-a#2@3" }),
        json!({ "kind": "WORKER_GAP", "key": "review-gap#1" }),
        json!({ "kind": "REVIEW_ISSUE", "key": "R-1@2" }),
    ] {
        let mut linked = decision("2026-12-17 10:15:00");
        linked["link"] = key.clone();
        fs::write(dir.join("decisions.jsonl"), format!("{linked}\n")).unwrap();
        assert_eq!(last(&dir), Some(at("2026-12-17 10:15:00")), "{key}");
    }
    // A line repeating the id of an earlier decision is rejected by the ledger reader: its time is
    // no activity, while the first one's is.
    let first = decision("2026-12-17 10:05:00");
    fs::write(
        dir.join("decisions.jsonl"),
        format!("{first}\n{}\n", decision("2026-12-17 10:25:00")),
    )
    .unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:05:00")), "repeated id");
    // read_journal takes an id once its line passes the schema, before the link and placeholder
    // checks: a placeholder or malformed-link line with UD-001 makes the later valid UD-001 a
    // repeat too, so neither is activity.
    let mut placeholder = decision("2026-12-17 10:05:00");
    placeholder["answer"] = json!("<답>");
    let mut bad_link = decision("2026-12-17 10:05:00");
    bad_link["link"] = json!({ "kind": "ESCALATION", "key": "B 001" });
    for first in [placeholder, bad_link] {
        fs::write(
            dir.join("decisions.jsonl"),
            format!("{first}\n{}\n", decision("2026-12-17 10:25:00")),
        )
        .unwrap();
        assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "{first}");
    }
    // A valid line that read_journal rejects as JOURNAL_PARSE is no activity either.
    let valid = decision("2026-12-17 10:25:00").to_string();
    fs::write(dir.join("decisions.jsonl"), &valid).unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "no final LF");
    let repeated_key = valid.replacen("\"answer\":\"A\"", "\"answer\":\"A\",\"answer\":\"A\"", 1);
    assert_ne!(repeated_key, valid);
    fs::write(dir.join("decisions.jsonl"), format!("{repeated_key}\n")).unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:00:00")), "repeated key");
    // link is optional: a decision the orchestrator recorded with no open question counts.
    let mut unlinked = decision("2026-12-17 10:10:00");
    unlinked.as_object_mut().unwrap().remove("link");
    fs::write(dir.join("decisions.jsonl"), format!("{unlinked}\n")).unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:10:00")));
    fs::write(
        dir.join("decisions.jsonl"),
        format!("{}\n", decision("2026-12-17 10:20:00")),
    )
    .unwrap();
    assert_eq!(last(&dir), Some(at("2026-12-17 10:20:00")));
    fs::remove_dir_all(dir).unwrap();
}
