use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use feature_watch_core::state::{Progress, classify, unit_spec_hash};
use feature_watch_core::time::{format_local, parse_local, parse_rfc3339};
use serde_json::{Value, json};

fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("feature-watch-state-{name}-{}", std::process::id()));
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

/// run-state.json version 1 whose current fields are the last history entry.
fn run_state(dir: &Path, history: &[(&str, &str, Option<&str>, &str)]) {
    let entries: Vec<Value> = history
        .iter()
        .map(|(stage, status, reason, at)| json!({ "stage": stage, "status": status, "reason": reason, "at": at }))
        .collect();
    let (stage, status, reason, at) = history.last().unwrap();
    write(
        &dir.join("run-state.json"),
        &json!({ "version": 1, "stage": stage, "status": status, "reason": reason, "detail": "MARKER-DETAIL",
                 "test_retries": 0, "stale_count": 0, "fast_check_retries": 0, "updated_at": at, "history": entries }),
    );
}

fn secs(n: u64) -> Option<u64> {
    Some(n)
}

#[test]
fn times_follow_the_trailing_state_and_ignore_repeated_entries() {
    let dir = scratch("times");
    run_state(
        &dir,
        &[
            ("design", "RUNNING", None, "2026-12-17 10:00:00"),
            ("design", "RUNNING", None, "2026-12-17 10:01:00"),
            (
                "design",
                "NEED_DOCS",
                Some("DESIGN_MISSING"),
                "2026-12-17 10:02:00",
            ),
            (
                "design",
                "NEED_DOCS",
                Some("DESIGN_MISSING"),
                "2026-12-17 10:03:00",
            ),
        ],
    );
    // A previous run archived by --new is not read.
    write(
        &dir.join("archive/old/run-state.json"),
        &json!({ "version": 1, "history": [{ "at": "2026-12-01 00:00:00" }] }),
    );
    let state = classify(&dir, at("2026-12-17 10:05:00")).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.attention),
        ("DOCS_WAIT", "문서 작업 대기", false)
    );
    assert_eq!(state.times.run_started_at, Some(at("2026-12-17 10:00:00")));
    assert_eq!(state.times.state_since, Some(at("2026-12-17 10:02:00")));
    assert_eq!(
        state.times.last_activity_at,
        Some(at("2026-12-17 10:02:00"))
    );
    assert_eq!(state.times.total_elapsed_sec, secs(300));
    assert_eq!(state.times.state_elapsed_sec, secs(180));
    assert_eq!(state.run_id.as_deref(), Some("2026-12-17 10:00:00"));
    assert_eq!(state.progress, None);

    // A 25-hour run does not wrap; without a live runner RUNNING is 실행 확인 필요.
    run_state(&dir, &[("worker", "RUNNING", None, "2026-12-16 09:00:00")]);
    let state = classify(&dir, at("2026-12-17 10:00:00")).unwrap();
    assert_eq!(
        (state.category, state.label.as_str()),
        ("CHECK_NEEDED", "실행 확인 필요")
    );
    assert_eq!(state.times.total_elapsed_sec, secs(25 * 3600));

    // Finished runs stop the total at the terminal entry; DONE and USER_ACCEPTED_UNAPPROVED stay distinct.
    for (status, label) in [
        ("DONE", "완료"),
        ("USER_ACCEPTED_UNAPPROVED", "리뷰 미승인 수용으로 종료"),
    ] {
        run_state(
            &dir,
            &[
                ("review", "RUNNING", None, "2026-12-17 10:00:00"),
                ("review", status, None, "2026-12-17 10:10:00"),
            ],
        );
        let state = classify(&dir, at("2026-12-17 12:00:00")).unwrap();
        assert_eq!((state.category, state.label.as_str()), ("FINISHED", label));
        assert_eq!(
            state.finished.as_ref().map(|f| f.result.as_str()),
            Some(status)
        );
        assert_eq!(
            state.finished.and_then(|f| f.at),
            Some(at("2026-12-17 10:10:00"))
        );
        assert_eq!(state.times.total_elapsed_sec, secs(600));
        assert_eq!(state.times.state_elapsed_sec, secs(0));
        let later = classify(&dir, at("2026-12-17 20:00:00")).unwrap();
        assert_eq!(later.times.total_elapsed_sec, secs(600));
        assert_eq!(later.times.state_elapsed_sec, secs(0));
        assert_eq!(later.times.last_activity_at, state.times.last_activity_at);
    }

    // Decreasing values make the times unresolved.
    run_state(
        &dir,
        &[
            ("design", "RUNNING", None, "2026-12-17 10:00:00"),
            ("design", "RUNNING", None, "2026-12-17 09:00:00"),
        ],
    );
    let state = classify(&dir, at("2026-12-17 12:00:00")).unwrap();
    assert_eq!(
        (state.times.run_started_at, state.times.total_elapsed_sec),
        (None, None)
    );
    fs::remove_dir_all(dir).unwrap();
}

fn escalation(dir: &Path, event_id: &str, recorded_at: &str, journal_lines: u64) {
    write(
        &dir.join("user-escalation-resume-impl.json"),
        &json!({ "version": 2, "event_id": event_id, "target": "impl", "reason": "ASK_USER", "next_step": "WAITING_USER",
                 "issues": [{ "id": "B-001", "question": "MARKER-QUESTION  어느 쪽?" }, { "id": "B-002", "question": "두 번째\n질문" }],
                 "journal_lines": journal_lines, "recorded_at": recorded_at }),
    );
}

fn ledger(dir: &Path, lines: &[Value]) {
    let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
    fs::write(dir.join("decisions.jsonl"), text).unwrap();
}

fn decision(id: &str, question: &str, answer: &str) -> Value {
    json!({ "type": "USER_DECISION", "scope": "impl", "link": { "kind": "ESCALATION", "key": id }, "question": question, "answer": answer })
}

#[test]
fn need_user_waits_keep_their_start_until_a_new_wait_record_and_count_only_unanswered() {
    let dir = scratch("waits");
    escalation(&dir, "ev-1", &format_local(at("2026-12-17 10:00:00")), 1);
    let (s1, s2, s3) = (
        "2026-12-17 10:00:05",
        "2026-12-17 10:01:00",
        "2026-12-17 10:02:00",
    );
    run_state(
        &dir,
        &[
            ("impl", "NEED_USER", Some("ASK_USER"), s1),
            ("impl", "RUNNING", None, s2),
            ("impl", "NEED_USER", Some("ASK_USER"), s3),
        ],
    );
    ledger(&dir, &[json!({ "type": "USER_DECISION" })]);
    let now = at("2026-12-17 10:10:00");
    let state = classify(&dir, now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.attention),
        ("ANSWER_NEEDED", "구현 계약 판단 필요", true)
    );
    assert_eq!(state.wait_identity.as_deref(), Some("ev-1"));
    assert_eq!(
        state.times.state_since,
        Some(at(s1)),
        "a rerun back to the same wait keeps its start"
    );

    // Partly answered and an unrelated line stay ANSWER_NEEDED.
    ledger(
        &dir,
        &[
            json!({ "type": "USER_DECISION" }),
            decision("B-001", "MARKER-QUESTION 어느 쪽? (options)", "A"),
            json!({ "type": "USER_DECISION", "scope": "design", "link": { "kind": "ESCALATION", "key": "B-002" }, "question": "두 번째 질문", "answer": "B" }),
            decision("B-002", "두 번째 질문", "<답>"),
        ],
    );
    assert_eq!(classify(&dir, now).unwrap().category, "ANSWER_NEEDED");

    // Fully answered: DOCS_WAIT, status kept, no attention.
    ledger(
        &dir,
        &[
            json!({ "type": "USER_DECISION" }),
            decision("B-001", "MARKER-QUESTION 어느 쪽?", "A"),
            decision("B-002", "두 번째   질문", "B"),
        ],
    );
    let state = classify(&dir, now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.attention),
        ("DOCS_WAIT", "답변 기록됨, 재실행 대기", false)
    );
    assert_eq!(state.status.as_deref(), Some("NEED_USER"));

    // An answer before journal_lines does not count.
    escalation(&dir, "ev-1", "2026-12-17T10:00:00+09:00", 3);
    assert_eq!(classify(&dir, now).unwrap().category, "ANSWER_NEEDED");

    // A new wait record with identical codes starts a new segment.
    escalation(&dir, "ev-2", &format_local(at("2026-12-17 10:04:50")), 3);
    let s4 = "2026-12-17 10:05:00";
    run_state(
        &dir,
        &[
            ("impl", "NEED_USER", Some("ASK_USER"), s1),
            ("impl", "RUNNING", None, s2),
            ("impl", "NEED_USER", Some("ASK_USER"), s3),
            ("impl", "NEED_USER", Some("ASK_USER"), s4),
        ],
    );
    let state = classify(&dir, now).unwrap();
    assert_eq!(state.wait_identity.as_deref(), Some("ev-2"));
    assert_eq!(state.times.state_since, Some(at(s4)));

    // Doc gap answered by an impl WORKER_GAP decision; other reasons fall back to the generic phrase.
    run_state(&dir, &[("worker", "NEED_USER", Some("UNDECIDED"), s1)]);
    write(
        &dir.join("doc-gap-resume.json"),
        &json!({ "version": 2, "event_id": "gap-1", "next_step": "WAITING_USER", "gaps": [{ "tag": "01-a#1" }], "recorded_at": format_local(at(s1)) }),
    );
    assert_eq!(classify(&dir, now).unwrap().label, "계약 범위 확인 필요");
    ledger(
        &dir,
        &[
            json!({ "type": "USER_DECISION", "scope": "impl", "link": { "kind": "WORKER_GAP", "key": "01-a#1" }, "answer": "예" }),
        ],
    );
    assert_eq!(classify(&dir, now).unwrap().category, "DOCS_WAIT");
    run_state(&dir, &[("worker", "NEED_USER", Some("SOMETHING_NEW"), s1)]);
    let state = classify(&dir, now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.wait_identity),
        ("ANSWER_NEEDED", "답변 필요", None)
    );
    run_state(&dir, &[("worker", "ENV_ERROR", Some("X"), s1)]);
    let state = classify(&dir, now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.attention),
        ("ERROR", "실행 환경 오류", true)
    );
    fs::remove_dir_all(dir).unwrap();
}

fn native(dir: &Path, state: &str, phase: Option<(&str, Option<&str>)>) {
    let request = dir.join("native-agent/requests/r1.json");
    write(
        &request,
        &json!({ "version": 1, "request_id": "r1", "state": state, "role": "reviewer", "created_at": "2026-12-17T10:05:00+0900" }),
    );
    write(
        &dir.join("native-agent/pending.json"),
        &json!({ "version": 1, "request_id": "r1", "request_path": request, "role": "reviewer" }),
    );
    let record = dir.join("native-agent/continuation/r1.json");
    let _ = fs::remove_file(&record);
    if let Some((phase, outcome)) = phase {
        write(
            &record,
            &json!({ "version": 2, "request_id": "r1", "generation": "g1", "phase": phase,
                     "outcome": outcome.map(|c| json!({ "code": c })), "supervisor": { "pid": 999_999, "lstart": "Thu Jan  1 00:00:00 1970" } }),
        );
    }
}

#[test]
fn native_waits_follow_the_recovery_order_and_never_need_attention() {
    let dir = scratch("native");
    run_state(
        &dir,
        &[
            (
                "review",
                "NATIVE_AGENT_REQUIRED",
                None,
                "2026-12-17 10:00:00",
            ),
            (
                "review",
                "NATIVE_AGENT_REQUIRED",
                None,
                "2026-12-17 10:01:00",
            ),
        ],
    );
    let now = at("2026-12-17 11:00:00");
    for (state, phase, category, label) in [
        ("PREPARED", None, "NATIVE", "리뷰어 호출 준비"),
        (
            "DISPATCHED",
            Some(("WAIT_NATIVE", None)),
            "NATIVE",
            "리뷰어 결과 대기",
        ),
        ("DISPATCHING", None, "NATIVE", "리뷰어 결과 대기"),
        ("RESULT_READY", None, "NATIVE", "리뷰어 결과 도착"),
        (
            "DISPATCHED",
            Some(("STOPPED", Some("CANCELLED"))),
            "STOPPED",
            "자동 재개 취소됨",
        ),
        (
            "DISPATCHED",
            Some(("STOPPED", Some("OWNER_SESSION_GONE"))),
            "STOPPED",
            "세션 종료로 멈춤",
        ),
        (
            "CONSUMED",
            Some(("RESUMING", None)),
            "CHECK_NEEDED",
            "실행 확인 필요",
        ),
    ] {
        native(&dir, state, phase);
        let found = classify(&dir, now).unwrap();
        assert_eq!(
            (found.category, found.label.as_str(), found.attention),
            (category, label, false),
            "{state} {phase:?}"
        );
        assert_eq!(
            found.native.as_ref().map(|n| n.request_id.as_str()),
            Some("r1")
        );
    }
    native(&dir, "PREPARED", None);
    let found = classify(&dir, now).unwrap();
    assert_eq!(
        found.times.state_since,
        parse_rfc3339("2026-12-17T10:05:00+0900").max(Some(at("2026-12-17 10:00:00")))
    );

    // The current generation in <rid>.cancel stops it too.
    native(&dir, "DISPATCHED", Some(("WAIT_NATIVE", None)));
    fs::write(dir.join("native-agent/continuation/r1.cancel"), "g1\n").unwrap();
    assert_eq!(classify(&dir, now).unwrap().category, "STOPPED");

    // Missing pending is CHECK_NEEDED; a broken request is a read error.
    fs::remove_dir_all(dir.join("native-agent")).unwrap();
    assert_eq!(classify(&dir, now).unwrap().category, "CHECK_NEEDED");
    native(&dir, "PREPARED", None);
    fs::write(dir.join("native-agent/requests/r1.json"), "{\"version\":1,").unwrap();
    assert_eq!(classify(&dir, now), Err("NATIVE_RECORD_UNREADABLE"));
    native(&dir, "PREPARED", None);
    let pending_path = dir.join("native-agent/pending.json");
    let pending: Value = serde_json::from_slice(&fs::read(&pending_path).unwrap()).unwrap();
    let mut versioned = pending.clone();
    versioned["version"] = json!(2);
    write(&pending_path, &versioned);
    assert_eq!(classify(&dir, now), Err("NATIVE_RECORD_UNKNOWN_VERSION"));
    let mut conflicting = pending.clone();
    conflicting["request_id"] = json!("other");
    write(&pending_path, &conflicting);
    assert_eq!(classify(&dir, now), Err("NATIVE_RECORD_CONTRADICTORY"));
    fs::write(dir.join("run-state.json"), "{\"version\":1,").unwrap();
    assert_eq!(classify(&dir, now), Err("RUN_STATE_UNREADABLE"));
    write(
        &dir.join("run-state.json"),
        &json!({ "version": 9, "history": [] }),
    );
    assert_eq!(classify(&dir, now), Err("RUN_STATE_UNKNOWN_VERSION"));
    fs::remove_dir_all(dir).unwrap();
}

fn unit_files(dir: &Path, unit: &Value, spec_hash: &str, done_fp: &str, contract_fp: &str) {
    let id = unit["id"].as_str().unwrap();
    write(
        &dir.join(format!("units/{id}/done.json")),
        &json!({ "version": 2, "unit_id": id, "spec_hash": spec_hash, "worker_status": "DONE", "targeted_test_status": "PASS", "unit_contract_fingerprint": done_fp }),
    );
    write(
        &dir.join(format!("units/{id}/contract/contract.json")),
        &json!({ "fingerprint": contract_fp }),
    );
}

#[test]
fn progress_counts_only_valid_runner_records_and_running_needs_a_live_runner() {
    let dir = scratch("units");
    let units = json!([
        { "id": "01-가", "title": "한글 \"제목\" é", "targeted_test": { "timeout_sec": 3000, "argv": ["bash", "t.sh"] }, "zeta": 1, "alpha": -2 },
        { "id": "02-b", "title": "b" },
        { "id": "03-c", "title": "c" }
    ]);
    write(
        &dir.join("implementation-units.json"),
        &json!({ "version": 1, "units": units }),
    );
    let [u1, u2, u3] = [&units[0], &units[1], &units[2]];
    unit_files(&dir, u1, &unit_spec_hash(u1), "fp1", "fp1");
    unit_files(&dir, u2, &"0".repeat(64), "fp2", "fp2");
    unit_files(&dir, u3, &unit_spec_hash(u3), "fp3", "other");

    // spec_hash equals jq -Sc | shasum on the same record.
    if let Ok(mut jq) = Command::new("jq")
        .args(["-Sc", ".units[0]"])
        .arg(dir.join("implementation-units.json"))
        .stdout(Stdio::piped())
        .spawn()
    {
        let out = jq.stdout.take().unwrap();
        let sum = Command::new("shasum")
            .args(["-a", "256"])
            .stdin(out)
            .output()
            .unwrap();
        jq.wait().unwrap();
        assert_eq!(
            String::from_utf8_lossy(&sum.stdout)
                .split_whitespace()
                .next(),
            Some(unit_spec_hash(u1).as_str())
        );
    }

    fs::create_dir_all(dir.join(".runner.lock")).unwrap();
    let pid_file = dir.join(".runner.lock/pid");
    fs::write(&pid_file, format!("{}\n", std::process::id())).unwrap();
    run_state(&dir, &[("worker", "RUNNING", None, "2026-12-17 10:00:00")]);
    let state = classify(&dir, at("2026-12-17 10:30:00")).unwrap();
    assert_eq!(state.progress, Some(Progress { done: 1, total: 3 }));
    assert_eq!(
        (state.category, state.label.as_str()),
        ("RUNNING", "3개 중 1개 구현 완료")
    );

    // A pid file older than the process holding that pid now is a stale lock.
    fs::File::options()
        .write(true)
        .open(&pid_file)
        .unwrap()
        .set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000))
        .unwrap();
    assert_eq!(
        classify(&dir, at("2026-12-17 10:30:00")).unwrap().category,
        "CHECK_NEEDED"
    );

    fs::remove_file(dir.join("implementation-units.json")).unwrap();
    assert_eq!(
        classify(&dir, at("2026-12-17 10:30:00")).unwrap().progress,
        None
    );
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_top_level_status_that_contradicts_the_last_history_entry_is_unreadable() {
    let dir = scratch("contradiction");
    run_state(
        &dir,
        &[
            ("impl", "RUNNING", None, "2026-12-17 10:00:00"),
            ("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:05:00"),
        ],
    );
    assert!(classify(&dir, at("2026-12-17 10:10:00")).is_ok());
    for history in [json!(null), json!([]), json!("x")] {
        let path = dir.join("run-state.json");
        let mut record: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        record["history"] = history;
        write(&path, &record);
        assert_eq!(
            classify(&dir, at("2026-12-17 10:10:00")).unwrap_err(),
            "RUN_STATE_CONTRADICTORY"
        );
        run_state(
            &dir,
            &[
                ("impl", "RUNNING", None, "2026-12-17 10:00:00"),
                ("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:05:00"),
            ],
        );
    }
    for (key, value) in [
        ("status", json!("RUNNING")),
        ("stage", json!("design")),
        ("reason", json!("DEADLOCK")),
    ] {
        let path = dir.join("run-state.json");
        let mut record: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        record[key] = value;
        write(&path, &record);
        assert_eq!(
            classify(&dir, at("2026-12-17 10:10:00")).unwrap_err(),
            "RUN_STATE_CONTRADICTORY",
            "{key}"
        );
        run_state(
            &dir,
            &[
                ("impl", "RUNNING", None, "2026-12-17 10:00:00"),
                ("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:05:00"),
            ],
        );
    }
    fs::remove_dir_all(dir).unwrap();
}
