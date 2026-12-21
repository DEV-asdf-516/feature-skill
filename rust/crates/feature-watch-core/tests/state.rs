use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use feature_watch_core::state::{Progress, classify, unit_spec_hash};
use feature_watch_core::time::{format_local, parse_local, parse_rfc3339};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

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

/// A DISPOSITION line as the runner appends it (feature-contract disposition schema).
const DISPOSITION: &str = r#"{"type":"DISPOSITION","role":"FIXER","stage":"impl","round":1,"issue_id":"R-1","disposition":"ACCEPT","reason":"고친다","recorded_at":"2026-12-17T09:00:00+0900"}"#;

fn disposition() -> Value {
    serde_json::from_str(DISPOSITION).unwrap()
}

/// The ledger checkpoints as the runner leaves them over an intact ledger: journal_prefix_sha256 of
/// each wait record is the sha256 of the ledger's first journal_lines lines now (an empty prefix
/// when there is no ledger), and contract-state.json confirms the ledger through its last
/// DISPOSITION (the runner appends those itself). Records that are not JSON objects with
/// journal_lines, and a contract-state.json a test wrote itself (anything but a "sealed" one), are
/// left alone.
fn sealed(dir: &Path) -> &Path {
    let raw = fs::read(dir.join("decisions.jsonl")).unwrap_or_default();
    let prefix_end = |n: usize| match n {
        0 => 0,
        n => raw
            .iter()
            .enumerate()
            .filter(|(_, b)| **b == b'\n')
            .nth(n - 1)
            .map_or(raw.len(), |(at, _)| at + 1),
    };
    let state = dir.join("contract-state.json");
    let own = fs::read(&state).is_ok_and(|bytes| {
        serde_json::from_slice::<Value>(&bytes).map_or(true, |v| v.get("sealed").is_none())
    });
    if !own {
        let confirmed = String::from_utf8_lossy(&raw)
            .split('\n')
            .enumerate()
            .filter(|(_, line)| line.contains("\"DISPOSITION\""))
            .map(|(index, _)| index + 1)
            .max()
            .unwrap_or(0);
        let sha = sha_hex(&raw[..prefix_end(confirmed)]);
        fs::write(
            &state,
            json!({ "sealed": true, "journal": { "lines": confirmed, "prefix_sha256": sha } })
                .to_string(),
        )
        .unwrap();
    }
    for name in [
        "user-escalation-resume-design.json",
        "user-escalation-resume-impl.json",
        "doc-gap-resume.json",
    ] {
        let path = dir.join(name);
        let Some(mut record) = fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .filter(Value::is_object)
        else {
            continue;
        };
        let Some(n) = record.get("journal_lines").and_then(Value::as_u64) else {
            continue;
        };
        record["journal_prefix_sha256"] = json!(sha_hex(&raw[..prefix_end(n as usize)]));
        fs::write(&path, record.to_string()).unwrap();
    }
    dir
}

fn ledger(dir: &Path, lines: &[Value]) {
    let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
    fs::write(dir.join("decisions.jsonl"), text).unwrap();
}

/// A USER_DECISION line as decision-record.sh writes it (feature-contract user_decision schema).
fn decision(id: &str, question: &str, answer: &str) -> Value {
    static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    json!({ "type": "USER_DECISION", "id": format!("UD-{n:03}"), "scope": "impl", "link": { "kind": "ESCALATION", "key": id },
            "question": question, "answer": answer, "source": { "kind": "ASK_USER_QUESTION" }, "recorded_at": "2026-12-17T10:00:01+0900" })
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
    ledger(&dir, &[disposition()]);
    let now = at("2026-12-17 10:10:00");
    let state = classify(sealed(&dir), now).unwrap();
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
            disposition(),
            decision("B-001", "MARKER-QUESTION 어느 쪽? (options)", "A"),
            {
                let mut other_scope = decision("B-002", "두 번째 질문", "B");
                other_scope["scope"] = json!("design");
                other_scope
            },
        ],
    );
    assert_eq!(
        classify(sealed(&dir), now).unwrap().category,
        "ANSWER_NEEDED"
    );
    // A line for a current question that the ledger reader rejects (placeholder answer, missing
    // source or id, a repeated id) makes the answer unknown, never answered.
    let mut no_source = decision("B-002", "두 번째 질문", "B");
    no_source.as_object_mut().unwrap().remove("source");
    let first = decision("B-001", "MARKER-QUESTION 어느 쪽?", "A");
    let mut repeated = decision("B-002", "두 번째 질문", "B");
    repeated["id"] = first["id"].clone();
    for rejected in [
        decision("B-002", "두 번째 질문", "<답>"),
        decision("B-002", "두 번째 질문", "   "),
        no_source,
        repeated,
    ] {
        ledger(&dir, &[disposition(), first.clone(), rejected.clone()]);
        assert_eq!(
            classify(sealed(&dir), now).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "{rejected}"
        );
    }

    // Fully answered: DOCS_WAIT, status kept, no attention.
    ledger(
        &dir,
        &[
            disposition(),
            decision("B-001", "MARKER-QUESTION 어느 쪽?", "A"),
            decision("B-002", "두 번째   질문", "B"),
        ],
    );
    let state = classify(sealed(&dir), now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.attention),
        ("DOCS_WAIT", "답변 기록됨, 재실행 대기", false)
    );
    assert_eq!(state.status.as_deref(), Some("NEED_USER"));
    // The same answers in a ledger read_journal rejects (JOURNAL_PARSE): the last line without its
    // LF, or an answer line repeating a key. The answer is unknown, never recorded.
    let lines = [
        disposition(),
        decision("B-001", "MARKER-QUESTION 어느 쪽?", "A"),
        decision("B-002", "두 번째   질문", "B"),
    ];
    let joined: Vec<String> = lines.iter().map(Value::to_string).collect();
    fs::write(dir.join("decisions.jsonl"), joined.join("\n")).unwrap();
    assert_eq!(
        classify(sealed(&dir), now).unwrap_err(),
        "DECISION_LEDGER_UNREADABLE",
        "no final LF"
    );
    let repeated_key =
        joined[2].replacen("\"answer\":\"B\"", "\"answer\":\"B\",\"answer\":\"B\"", 1);
    assert_ne!(repeated_key, joined[2]);
    fs::write(
        dir.join("decisions.jsonl"),
        format!("{}\n{}\n{repeated_key}\n", joined[0], joined[1]),
    )
    .unwrap();
    assert_eq!(
        classify(sealed(&dir), now).unwrap_err(),
        "DECISION_LEDGER_UNREADABLE",
        "repeated key"
    );
    fs::write(
        dir.join("decisions.jsonl"),
        format!("{}\n", joined.join("\n")),
    )
    .unwrap();

    // An answer before journal_lines does not count.
    escalation(&dir, "ev-1", "2026-12-17T10:00:00+09:00", 3);
    assert_eq!(
        classify(sealed(&dir), now).unwrap().category,
        "ANSWER_NEEDED"
    );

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
    let state = classify(sealed(&dir), now).unwrap();
    assert_eq!(state.wait_identity.as_deref(), Some("ev-2"));
    assert_eq!(state.times.state_since, Some(at(s4)));

    // Doc gap answered by an impl WORKER_GAP decision; other reasons fall back to the generic phrase.
    run_state(&dir, &[("worker", "NEED_USER", Some("UNDECIDED"), s1)]);
    write(
        &dir.join("doc-gap-resume.json"),
        &json!({ "version": 2, "event_id": "gap-1", "next_step": "WAITING_USER", "gaps": [{ "tag": "01-a#1" }], "journal_lines": 0, "recorded_at": format_local(at(s1)) }),
    );
    assert_eq!(
        classify(sealed(&dir), now).unwrap().label,
        "계약 범위 확인 필요"
    );
    ledger(
        &dir,
        &[{
            let mut gap = decision("01-a#1", "캐시를 쓸까?", "예");
            gap["link"]["kind"] = json!("WORKER_GAP");
            gap
        }],
    );
    assert_eq!(classify(sealed(&dir), now).unwrap().category, "DOCS_WAIT");
    run_state(&dir, &[("worker", "NEED_USER", Some("SOMETHING_NEW"), s1)]);
    let state = classify(sealed(&dir), now).unwrap();
    assert_eq!(
        (state.category, state.label.as_str(), state.wait_identity),
        ("ANSWER_NEEDED", "답변 필요", None)
    );
    run_state(&dir, &[("worker", "ENV_ERROR", Some("X"), s1)]);
    let state = classify(sealed(&dir), now).unwrap();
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
        let found = classify(sealed(&dir), now).unwrap();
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
    let found = classify(sealed(&dir), now).unwrap();
    assert_eq!(
        found.times.state_since,
        parse_rfc3339("2026-12-17T10:05:00+0900").max(Some(at("2026-12-17 10:00:00")))
    );

    // The current generation in <rid>.cancel stops it too.
    native(&dir, "DISPATCHED", Some(("WAIT_NATIVE", None)));
    fs::write(dir.join("native-agent/continuation/r1.cancel"), "g1\n").unwrap();
    assert_eq!(classify(sealed(&dir), now).unwrap().category, "STOPPED");

    // Missing pending is CHECK_NEEDED; a broken request is a read error.
    fs::remove_dir_all(dir.join("native-agent")).unwrap();
    assert_eq!(
        classify(sealed(&dir), now).unwrap().category,
        "CHECK_NEEDED"
    );
    native(&dir, "PREPARED", None);
    fs::write(dir.join("native-agent/requests/r1.json"), "{\"version\":1,").unwrap();
    assert_eq!(classify(sealed(&dir), now), Err("NATIVE_RECORD_UNREADABLE"));
    native(&dir, "PREPARED", None);
    let pending_path = dir.join("native-agent/pending.json");
    let pending: Value = serde_json::from_slice(&fs::read(&pending_path).unwrap()).unwrap();
    let mut versioned = pending.clone();
    versioned["version"] = json!(2);
    write(&pending_path, &versioned);
    assert_eq!(
        classify(sealed(&dir), now),
        Err("NATIVE_RECORD_UNKNOWN_VERSION")
    );
    let mut conflicting = pending.clone();
    conflicting["request_id"] = json!("other");
    write(&pending_path, &conflicting);
    assert_eq!(
        classify(sealed(&dir), now),
        Err("NATIVE_RECORD_CONTRADICTORY")
    );
    fs::write(dir.join("run-state.json"), "{\"version\":1,").unwrap();
    assert_eq!(classify(sealed(&dir), now), Err("RUN_STATE_UNREADABLE"));
    write(
        &dir.join("run-state.json"),
        &json!({ "version": 9, "history": [] }),
    );
    assert_eq!(
        classify(sealed(&dir), now),
        Err("RUN_STATE_UNKNOWN_VERSION")
    );
    fs::remove_dir_all(dir).unwrap();
}

fn unit_files(dir: &Path, unit: &Value, spec_hash: &str, done_fp: &str, contract_fp: &str) {
    let id = unit["id"].as_str().unwrap();
    write(
        &dir.join(format!("units/{id}/done.json")),
        &json!({ "version": 2, "unit_id": id, "spec_hash": spec_hash, "worker_status": "DONE", "targeted_test_status": "PASS", "unit_contract_fingerprint": done_fp }),
    );
    let rendered = dir.join(format!(".unit-contract/{id}"));
    fs::create_dir_all(&rendered).unwrap();
    fs::write(rendered.join("local.json"), format!("local {id}\n")).unwrap();
    fs::write(rendered.join("global.json"), GLOBAL).unwrap();
    write(
        &dir.join(format!("units/{id}/contract/contract.json")),
        &json!({
            "version": 2,
            "fingerprint": contract_fp,
            "local_fingerprint": sha_hex(format!("local {id}\n").as_bytes()),
            "global_fingerprint": sha_hex(GLOBAL.as_bytes()),
        }),
    );
}

const GLOBAL: &str = "{\"conventions\":\"(absent)\"}\n";

fn sha_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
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
    let set_mtime = |path: &Path, time: SystemTime| {
        fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(time)
            .unwrap();
    };
    let long_ago = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
    let canonical = dir.join("feature-contract.json");
    write(&canonical, &json!({ "version": 1 }));
    set_mtime(&canonical, long_ago);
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

    let progress = |dir: &Path| classify(dir, at("2026-12-17 10:30:00")).unwrap().progress;
    // A unit the runner owes a rerun is not done.
    fs::write(dir.join("units/01-가/worker-rerun-owed.json"), "{}").unwrap();
    assert_eq!(progress(&dir), Some(Progress { done: 0, total: 3 }));
    fs::remove_file(dir.join("units/01-가/worker-rerun-owed.json")).unwrap();
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    // A local or global contract that changed since the unit was done (STALE, IMPACT_REQUIRED)
    // is the runner's call: no numbers rather than a count the runner may reject.
    for file in ["local.json", "global.json"] {
        let path = dir.join(".unit-contract/01-가").join(file);
        let kept = fs::read(&path).unwrap();
        fs::write(&path, "changed\n").unwrap();
        assert_eq!(progress(&dir), None, "{file} changed");
        fs::remove_file(&path).unwrap();
        assert_eq!(progress(&dir), None, "{file} not rendered");
        fs::write(&path, kept).unwrap();
    }
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    // A contract record of another format is not a baseline the runner accepts.
    let meta = dir.join("units/01-가/contract/contract.json");
    let kept = fs::read(&meta).unwrap();
    let mut other: Value = serde_json::from_slice(&kept).unwrap();
    other["version"] = json!(1);
    write(&meta, &other);
    assert_eq!(progress(&dir), Some(Progress { done: 0, total: 3 }));
    fs::write(&meta, kept).unwrap();
    // The canonical contract or the decision ledger written after the last rendering (an applied
    // contract change, a recorded answer): the rendering no longer shows the current contract.
    let ledger = dir.join("decisions.jsonl");
    fs::write(&ledger, "").unwrap();
    set_mtime(&ledger, long_ago);
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    for input in [&canonical, &ledger] {
        set_mtime(input, SystemTime::now() + Duration::from_secs(60));
        assert_eq!(progress(&dir), None, "{}", input.display());
        set_mtime(input, long_ago);
    }
    // conventions.md is a closure input too: the rendering holds the text it was rendered with.
    write(
        &dir.join("feature.json"),
        &json!({ "version": 2, "feature": "f", "worktree": dir }),
    );
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    fs::write(dir.join("conventions.md"), "new rule\n").unwrap();
    assert_eq!(progress(&dir), None, "conventions changed after rendering");
    // In the feature scope with a worker baseline the runner reads the baseline tree's
    // conventions.md, "(absent)" when the tree has none or is not a tree (rendered: "(absent)").
    write(
        &dir.join("feature-scope.lock.json"),
        &json!({ "files": ["conventions.md"] }),
    );
    let git = |args: &[&str], input: &str| {
        let mut child = Command::new("git")
            .arg("-C")
            .arg(&dir)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        std::io::Write::write_all(&mut child.stdin.take().unwrap(), input.as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "git {args:?}");
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    };
    git(&["init", "-q"], "");
    let empty_tree = git(&["mktree"], "");
    let blob = git(&["hash-object", "-w", "--stdin"], "rule1\n");
    let rule_tree = git(
        &["mktree"],
        &format!("100644 blob {blob}\tconventions.md\n"),
    );
    let baseline =
        |tree: &str| fs::write(dir.join("worker-baseline.tree"), format!("{tree}\n")).unwrap();
    baseline(&empty_tree);
    assert_eq!(
        progress(&dir),
        Some(Progress { done: 1, total: 3 }),
        "baseline without it"
    );
    baseline("not-a-tree");
    assert_eq!(
        progress(&dir),
        Some(Progress { done: 1, total: 3 }),
        "invalid baseline"
    );
    baseline(&rule_tree);
    assert_eq!(progress(&dir), None, "baseline holds another text");
    // An ignored conventions.md is not read from the baseline: the worktree file counts.
    baseline(&empty_tree);
    fs::write(dir.join(".gitignore"), "conventions.md\n").unwrap();
    assert_eq!(progress(&dir), None, "ignored conventions.md changed");
    fs::remove_file(dir.join(".gitignore")).unwrap();
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    fs::remove_file(dir.join("worker-baseline.tree")).unwrap();
    assert_eq!(
        progress(&dir),
        None,
        "no baseline: the worktree file counts"
    );
    fs::remove_file(dir.join("conventions.md")).unwrap();
    assert_eq!(progress(&dir), Some(Progress { done: 1, total: 3 }));
    fs::remove_file(&canonical).unwrap();
    assert_eq!(progress(&dir), None, "no canonical contract");

    fs::remove_file(dir.join("implementation-units.json")).unwrap();
    assert_eq!(progress(&dir), None);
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

/// Wait, ledger, continuation, acceptance and activity records read the way the runner writes them.
mod records {
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::time::SystemTime;

    use feature_watch_core::state::{FeatureState, classify};
    use feature_watch_core::time::{format_local, parse_local};
    use serde_json::{Value, json};

    use super::{DISPOSITION, disposition, sealed, sha_hex};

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

    #[test]
    fn a_ledger_the_runner_checkpoints_reject_never_settles_a_wait() {
        let dir = scratch("ledger-checkpoints");
        run_state(
            &dir,
            &[("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:00:05")],
        );
        escalation(&dir, json!({}));
        let answered = ("DOCS_WAIT", "답변 기록됨, 재실행 대기".to_string(), false);
        let first = format!("{DISPOSITION}\n");
        let path = dir.join("decisions.jsonl");
        fs::write(&path, format!("{first}{}\n", answer())).unwrap();
        assert_eq!(shown(&dir), answered);
        // An earlier line changed after the wait was recorded (journal_prefix_sha256 of the first
        // journal_lines lines, _user_escalation_journal_prefix_sha / _doc_gap_journal_prefix_ok).
        // The checkpoint confirms the changed ledger, so only the wait record's prefix disagrees.
        let mut changed = disposition();
        changed["reason"] = json!("바꾼 이유");
        fs::write(&path, format!("{changed}\n{}\n", answer())).unwrap();
        let state = dir.join("contract-state.json");
        let confirm = |lines: u64, sha: &str| {
            fs::write(
                &state,
                json!({ "journal": { "lines": lines, "prefix_sha256": sha } }).to_string(),
            )
            .unwrap();
        };
        confirm(1, &sha_hex(format!("{changed}\n").as_bytes()));
        assert_eq!(
            classify(&dir, at(NOW)).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "prefix of the wait record"
        );
        // contract-state.json journal: the range the runner confirmed (contract_journal_sync).
        fs::write(&path, format!("{first}{}\n", answer())).unwrap();
        confirm(1, &sha_hex(first.as_bytes()));
        assert_eq!(shown(&dir), answered, "confirmed prefix intact");
        // A valid answer appended after the confirmed range is the orchestrator's: still answered.
        let mut more: Value = serde_json::from_str(&answer()).unwrap();
        more["id"] = json!("UD-002");
        fs::write(&path, format!("{first}{}\n{more}\n", answer())).unwrap();
        assert_eq!(shown(&dir), answered, "normal append");
        // A DISPOSITION after the confirmed range is not the runner's (JOURNAL_FOREIGN_DISPOSITION).
        fs::write(&path, format!("{first}{}\n{DISPOSITION}\n", answer())).unwrap();
        assert_eq!(
            observe(&dir).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "foreign disposition"
        );
        // The confirmed prefix changed (the wait record resealed to isolate the checkpoint).
        fs::write(&path, format!("{changed}\n{}\n", answer())).unwrap();
        assert_eq!(
            observe(&dir).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "confirmed prefix"
        );
        confirm(3, &sha_hex(first.as_bytes()));
        fs::write(&path, format!("{first}{}\n", answer())).unwrap();
        assert_eq!(
            observe(&dir).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "confirmed lines lost"
        );
        fs::write(&state, "{").unwrap();
        assert_eq!(
            observe(&dir).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "checkpoint unreadable"
        );
        // contract_state_get without contract-state.json: 0 confirmed lines, so the runner's own
        // DISPOSITION is foreign to it too; a 0-line checkpoint still names the empty prefix.
        fs::remove_file(&state).unwrap();
        assert_eq!(
            classify(&dir, at(NOW)).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "no checkpoint"
        );
        // No DISPOSITION and a wait after 0 lines, so only the 0-line checkpoint sha disagrees.
        fs::write(&path, format!("{}\n", answer())).unwrap();
        escalation(&dir, json!({ "journal_lines": 0 }));
        confirm(0, &sha_hex(b"other"));
        assert_eq!(
            observe(&dir).unwrap_err(),
            "DECISION_LEDGER_UNREADABLE",
            "0-line sha"
        );
        confirm(0, &sha_hex(b""));
        assert_eq!(shown(&dir), answered, "0 confirmed lines, no disposition");
        fs::remove_file(&state).unwrap();
        assert_eq!(
            classify(&dir, at(NOW)).unwrap().category,
            "DOCS_WAIT",
            "no checkpoint, no disposition"
        );
        fs::remove_file(&state).ok();
        fs::write(&path, format!("{first}{}\n", answer())).unwrap();
        escalation(&dir, json!({}));
        // A wait record without its prefix cannot be checked.
        let record = dir.join("user-escalation-resume-impl.json");
        let mut unsealed: Value = serde_json::from_slice(&fs::read(&record).unwrap()).unwrap();
        unsealed
            .as_object_mut()
            .unwrap()
            .remove("journal_prefix_sha256");
        fs::write(&record, unsealed.to_string()).unwrap();
        assert_eq!(
            classify(&dir, at(NOW)).unwrap_err(),
            "WAIT_RECORD_UNREADABLE"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_review_escalation_with_an_issue_the_runner_reads_as_corrupt_never_asks() {
        let dir = scratch("review-escalation");
        run_state(
            &dir,
            &[(
                "review",
                "NEED_USER",
                Some("REVIEW_ESCALATION"),
                "2026-12-17 10:00:05",
            )],
        );
        let valid = json!({ "id": "R-1", "category": "BUG", "required_outcome": "고친다", "code_refs": ["a.rs:1"], "allowed_actions": ["FIX"] });
        // A record review-resolution.sh review_escalation_step accepts (WAITING_USER).
        let full = json!({ "version": 2, "escalation_id": "e1", "feature_id": "f", "reason": "MAX_ROUNDS", "attempt": 1, "round": 3,
            "review": "reviews/impl-review-attempt-01-round-03.json", "review_sha256": "r", "tree": "t", "next_step": "WAITING_USER",
            "issues": [valid.clone()], "resolution": null, "recorded_at": "2026-12-17T10:00:00+0900",
            "snapshot": { "source": { "approval_fingerprint": "a", "index_fingerprint": "i" }, "units_hash": "u",
                          "contract": { "design_pass_fingerprint": "d", "impl_pass_fingerprint": "p", "review_docs": { "feature-contract.json": "h" } },
                          "versions": { "reviewer_contract": 1, "review_checkpoint": 1 } } });
        let path = dir.join("review-escalation-resume.json");
        let record = |issues: Value| {
            let mut r = full.clone();
            r["issues"] = issues;
            write(&path, &r);
        };
        record(json!([valid.clone()]));
        let state = observe(&dir).unwrap();
        assert_eq!((state.category, state.attention), ("ANSWER_NEEDED", true));
        assert_eq!(state.wait_identity.as_deref(), Some("e1"));
        // review-resolution.sh review_escalation_step's issue condition.
        let mut broken = vec![json!(null), json!("R-1")];
        for key in [
            "id",
            "category",
            "required_outcome",
            "code_refs",
            "allowed_actions",
        ] {
            let mut missing = valid.clone();
            missing.as_object_mut().unwrap().remove(key);
            broken.push(missing);
        }
        for (key, value) in [
            ("id", json!("")),
            ("category", json!(1)),
            ("code_refs", json!([1])),
            ("allowed_actions", json!("FIX")),
        ] {
            let mut wrong = valid.clone();
            wrong[key] = value;
            broken.push(wrong);
        }
        // Common fields and the resolution each step requires.
        let resolution = json!({ "seq": 1, "resolution_sha256": "s", "outcome": "FIX", "fix_ids": ["R-1"], "dispute_ids": [],
                                 "contract_change_ids": [], "accepted_at": "2026-12-17T10:30:00+0900" });
        let mut variants = Vec::new();
        for key in [
            "feature_id",
            "reason",
            "attempt",
            "round",
            "review",
            "review_sha256",
            "tree",
            "snapshot",
            "resolution",
        ] {
            let mut r = full.clone();
            r.as_object_mut().unwrap().remove(key);
            variants.push(r);
        }
        let mut r = full.clone();
        r["snapshot"]["contract"]["review_docs"] = json!({});
        variants.push(r);
        let mut r = full.clone();
        r["resolution"] = resolution.clone();
        variants.push(r);
        let mut r = full.clone();
        r["next_step"] = json!("RESOLVED");
        variants.push(r);
        let mut r = full.clone();
        r["next_step"] = json!("ACCEPTED");
        r["resolution"] = resolution.clone();
        variants.push(r);
        let mut r = full.clone();
        r["next_step"] = json!("CONSUMED");
        r["resolution"] = resolution.clone();
        variants.push(r);
        for r in variants {
            write(&path, &r);
            assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE", "{r}");
        }
        let mut r = full.clone();
        r["next_step"] = json!("RESOLVED");
        r["resolution"] = resolution.clone();
        write(&path, &r);
        assert_eq!(
            shown(&dir),
            ("DOCS_WAIT", "답변 기록됨, 재실행 대기".to_string(), false)
        );
        let mut r = full.clone();
        r["next_step"] = json!("CONSUMED");
        r["resolution"] = resolution;
        r["consumed"] = json!({ "attempt": 2, "at": "2026-12-17T10:40:00+0900" });
        write(&path, &r);
        assert_eq!(shown(&dir).0, "DOCS_WAIT");
        for issue in broken {
            record(json!([valid.clone(), issue.clone()]));
            assert_eq!(
                observe(&dir).unwrap_err(),
                "WAIT_RECORD_UNREADABLE",
                "{issue}"
            );
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_wait_record_or_ledger_that_cannot_be_read_is_unreadable_and_never_asks() {
        let dir = scratch("unreadable-wait");
        run_state(
            &dir,
            &[("impl", "NEED_USER", Some("ASK_USER"), "2026-12-17 10:00:05")],
        );
        let needed = ("ANSWER_NEEDED", "구현 계약 판단 필요".to_string(), true);

        // No record of its own: the run-state alone still asks.
        assert_eq!(shown(&dir), needed);

        fs::write(dir.join("user-escalation-resume-impl.json"), "{ broken").unwrap();
        assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
        escalation(&dir, json!({ "version": 3 }));
        assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNKNOWN_VERSION");
        escalation(&dir, json!({ "next_step": null }));
        assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
        // A next_step the runner never writes is not an answer.
        escalation(&dir, json!({ "next_step": "SOMETHING_NEW" }));
        assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
        // A waiting record without its questions, ledger position or own target cannot be judged.
        fs::write(dir.join("decisions.jsonl"), format!("{DISPOSITION}\n")).unwrap();
        for broken in [
            json!({ "issues": null }),
            json!({ "issues": [] }),
            json!({ "issues": [null] }),
            json!({ "issues": [{ "id": "B-001" }] }),
            json!({ "issues": [{ "id": "", "question": "어느 쪽?" }] }),
            json!({ "issues": [{ "id": "B-001", "question": "  " }] }),
            json!({ "journal_lines": null }),
            json!({ "target": "design" }),
        ] {
            escalation(&dir, broken.clone());
            assert_eq!(
                observe(&dir).unwrap_err(),
                "WAIT_RECORD_UNREADABLE",
                "{broken}"
            );
        }
        // A record that exists but cannot be opened is not a missing one.
        escalation(&dir, json!({}));
        let file = dir.join("user-escalation-resume-impl.json");
        let mode = |bits| {
            fs::set_permissions(&file, std::os::unix::fs::PermissionsExt::from_mode(bits)).unwrap()
        };
        mode(0o000);
        let denied = observe(&dir);
        mode(0o644);
        assert_eq!(denied.unwrap_err(), "WAIT_RECORD_UNREADABLE");
        // A ledger shorter than when the wait was recorded lost lines, the answer among them maybe.
        escalation(&dir, json!({ "journal_lines": 2 }));
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        fs::remove_file(dir.join("decisions.jsonl")).unwrap();
        escalation(&dir, json!({}));
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");

        escalation(&dir, json!({}));
        fs::write(dir.join("decisions.jsonl"), format!("{DISPOSITION}\n")).unwrap();
        assert_eq!(shown(&dir), needed);
        // A line after the wait that cannot be read may be the answer.
        fs::write(
            dir.join("decisions.jsonl"),
            format!("{DISPOSITION}\nnot json\n"),
        )
        .unwrap();
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        // read_journal rejects the whole ledger on any line it cannot parse: before the wait
        // (journal_lines) too, and next to a valid answer, the answer cannot be relied on.
        fs::write(
            dir.join("decisions.jsonl"),
            format!("not json\n{DISPOSITION}\n"),
        )
        .unwrap();
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        fs::write(
            dir.join("decisions.jsonl"),
            format!("x\nnot json\n{}\n", answer()),
        )
        .unwrap();
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        // A valid answer followed by a second answer to the same question that read_journal
        // rejects as JOURNAL_PARSE (no final LF, a repeated key).
        let valid = answer();
        let mut second: Value = serde_json::from_str(&valid).unwrap();
        second["id"] = json!("UD-002");
        let second = second.to_string();
        let repeated_key =
            second.replacen("\"answer\":\"A\"", "\"answer\":\"A\",\"answer\":\"A\"", 1);
        assert_ne!(repeated_key, second);
        for ledger_text in [
            format!("{DISPOSITION}\n{valid}\n{second}"),
            format!("{DISPOSITION}\n{valid}\n{repeated_key}\n"),
        ] {
            fs::write(dir.join("decisions.jsonl"), &ledger_text).unwrap();
            assert_eq!(
                observe(&dir).unwrap_err(),
                "DECISION_LEDGER_UNREADABLE",
                "{ledger_text}"
            );
        }
        // The same lines, terminated and without the repeated key, are a ledger read_journal accepts.
        fs::write(
            dir.join("decisions.jsonl"),
            format!("{DISPOSITION}\n{valid}\n{second}\n"),
        )
        .unwrap();
        assert_eq!(
            shown(&dir),
            ("DOCS_WAIT", "답변 기록됨, 재실행 대기".to_string(), false)
        );
        // Any other line read_journal rejects (JOURNAL_SCHEMA and the checks after it) rejects the
        // ledger with the answer in it, even when it is no answer to this question.
        let mut foreign_id = second.clone();
        foreign_id = foreign_id.replacen("\"id\":\"UD-002\"", "\"id\":\"x\"", 1);
        let mut designer_defer = disposition();
        designer_defer["role"] = json!("DESIGNER");
        designer_defer["disposition"] = json!("DEFER");
        let mut fractional_round = disposition();
        fractional_round["round"] = json!(1.5);
        for rejected in [
            "{\"type\":\"OTHER\"}".to_string(),
            "{\"type\":\"USER_DECISION\"}".to_string(),
            "[]".to_string(),
            foreign_id,
            designer_defer.to_string(),
            fractional_round.to_string(),
        ] {
            fs::write(
                dir.join("decisions.jsonl"),
                format!("{DISPOSITION}\n{valid}\n{rejected}\n"),
            )
            .unwrap();
            assert_eq!(
                observe(&dir).unwrap_err(),
                "DECISION_LEDGER_UNREADABLE",
                "{rejected}"
            );
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_wait_the_user_settled_outside_the_runner_stops_asking() {
        let dir = scratch("settled");
        let stop = "2026-12-17 10:00:05";

        // --supersede-doc-gap closes the gap; the runner moves on only at the next run.
        run_state(&dir, &[("doc-gap", "NEED_USER", Some("UNDECIDED"), stop)]);
        let gap = |step: &str| {
            write(
                &dir.join("doc-gap-resume.json"),
                &json!({ "version": 2, "event_id": "gap-1", "next_step": step, "gaps": [{ "tag": "01-a#1" }], "journal_lines": 0, "recorded_at": "2026-12-17T10:00:00+0900" }),
            );
        };
        gap("WAITING_USER");
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED");
        gap("SUPERSEDED");
        assert_eq!(
            shown(&dir),
            ("DOCS_WAIT", "질문 닫힘, 재실행 대기".to_string(), false)
        );
        gap("WORKER_PENDING");
        assert_eq!(
            shown(&dir),
            ("DOCS_WAIT", "답변 기록됨, 재실행 대기".to_string(), false)
        );
        // The ledger must still hold the lines the gap was recorded after, and an answer counts only
        // after them.
        let gap_at = |lines: u64| {
            write(
                &dir.join("doc-gap-resume.json"),
                &json!({ "version": 2, "event_id": "gap-1", "next_step": "WAITING_USER", "gaps": [{ "tag": "01-a#1" }],
                         "journal_lines": lines, "recorded_at": "2026-12-17T10:00:00+0900" }),
            );
        };
        let gap_answer = json!({ "type": "USER_DECISION", "id": "UD-001", "scope": "impl", "link": { "kind": "WORKER_GAP", "key": "01-a#1" },
                                 "question": "캐시를 쓸까?", "answer": "예", "source": { "kind": "USER_MESSAGE" }, "recorded_at": "2026-12-17T10:00:01+0900" });
        fs::write(dir.join("decisions.jsonl"), format!("{gap_answer}\n")).unwrap();
        gap_at(0);
        assert_eq!(shown(&dir).0, "DOCS_WAIT");
        gap_at(1);
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED", "answer before the gap");
        gap_at(2);
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        fs::remove_file(dir.join("decisions.jsonl")).unwrap();
        assert_eq!(observe(&dir).unwrap_err(), "DECISION_LEDGER_UNREADABLE");
        write(
            &dir.join("doc-gap-resume.json"),
            &json!({ "version": 2, "event_id": "gap-1", "next_step": "WAITING_USER", "gaps": [{ "tag": "01-a#1" }], "recorded_at": "2026-12-17T10:00:00+0900" }),
        );
        assert_eq!(
            observe(&dir).unwrap_err(),
            "WAIT_RECORD_UNREADABLE",
            "no journal_lines"
        );
        for gaps in [json!([null]), json!([{ "tag": "" }]), json!([{}])] {
            write(
                &dir.join("doc-gap-resume.json"),
                &json!({ "version": 2, "event_id": "gap-1", "next_step": "WAITING_USER", "gaps": gaps, "journal_lines": 0, "recorded_at": "2026-12-17T10:00:00+0900" }),
            );
            assert_eq!(
                observe(&dir).unwrap_err(),
                "WAIT_RECORD_UNREADABLE",
                "{gaps}"
            );
        }

        // Applying a plan records it in applied.jsonl and leaves run-state alone; the stop's own
        // history entry names the plan it waits for (write_state publishes both at once).
        let reason = "CONTRACT_CHANGE_APPROVAL_REQUIRED";
        let stops = |entries: &[(&str, Option<(&str, &str)>)]| {
            let history: Vec<Value> = entries
                .iter()
                .map(|(clock, plan)| {
                    let mut entry = json!({ "stage": "worker", "status": "NEED_USER", "reason": reason, "at": clock });
                    if let Some((id, since)) = plan {
                        entry["plan"] = json!({ "id": id, "candidate_canonical_sha256": format!("sha-{id}"), "since": since });
                    }
                    entry
                })
                .collect();
            let last = entries.last().unwrap().0;
            write(
                &dir.join("run-state.json"),
                &json!({ "version": 1, "stage": "worker", "status": "NEED_USER", "reason": reason, "updated_at": last, "history": history }),
            );
        };
        stops(&[(stop, None)]);
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED", "no plan on the stop");
        let applied = dir.join("contract-change/applied.jsonl");
        fs::create_dir_all(applied.parent().unwrap()).unwrap();
        let line = |plan: &str, clock: &str| {
            format!(
                "{}\n",
                json!({ "plan_id": plan, "canonical_sha256": format!("sha-{plan}"), "applied_at": format_local(at(clock)) })
            )
        };
        stops(&[(stop, Some(("A", stop)))]);
        let state = observe(&dir).unwrap();
        assert_eq!((state.category, state.attention), ("ANSWER_NEEDED", true));
        assert_eq!(state.wait_identity.as_deref(), Some("A"));
        // An apply of another plan, even a later one, does not settle this stop.
        fs::write(&applied, line("old", "2026-12-17 10:30:00")).unwrap();
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED");
        fs::write(
            &applied,
            line("old", "2026-12-17 10:30:00") + &line("A", "2026-12-17 10:31:00"),
        )
        .unwrap();
        assert_eq!(
            shown(&dir),
            ("DOCS_WAIT", "변경 적용됨, 재실행 대기".to_string(), false)
        );
        // An apply history the runner's _contract_change_applied_line rejects settles nothing:
        // no final LF, a line that is not a JSON object, the plan twice, another canonical sha.
        let a_line = line("A", "2026-12-17 10:31:00");
        for broken in [
            a_line.trim_end().to_string(),
            format!("{a_line}not json\n"),
            format!("{a_line}[1]\n"),
            format!("{a_line}{a_line}"),
            format!(
                "{}\n",
                json!({ "plan_id": "A", "canonical_sha256": "sha-other" })
            ),
            format!("{}\n", json!({ "plan_id": "A" })),
        ] {
            fs::write(&applied, &broken).unwrap();
            assert_eq!(
                observe(&dir).unwrap_err(),
                "WAIT_RECORD_UNREADABLE",
                "{broken}"
            );
        }
        fs::write(&applied, "").unwrap();
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED", "empty history");

        // The draft changed without applying A and the next run stops on plan B with the same stage
        // and reason: a new wait, its own start and identity; A's apply does not settle it.
        let again = "2026-12-17 10:40:00";
        fs::write(
            &applied,
            line("old", "2026-12-17 10:30:00") + &line("A", "2026-12-17 10:31:00"),
        )
        .unwrap();
        stops(&[(stop, Some(("A", stop))), (again, Some(("B", again)))]);
        let state = observe(&dir).unwrap();
        assert_eq!((state.category, state.attention), ("ANSWER_NEEDED", true));
        assert_eq!(state.wait_identity.as_deref(), Some("B"));
        assert_eq!(state.times.state_since, Some(at(again)));
        // A new plan's stop is activity even when nothing else was written since A's stop.
        assert_eq!(state.times.last_activity_at, Some(at(again)));
        // The plan is part of the stop entry, so a stop whose plan could not be read carries none
        // and never inherits the previous stop's plan.
        stops(&[(stop, Some(("A", stop))), (again, None)]);
        let state = observe(&dir).unwrap();
        assert_eq!(
            (state.category, state.wait_identity),
            ("ANSWER_NEEDED", None)
        );
        // The same plan stopping again carries the first stop's start (plan.since), so neither the
        // wait start, the identity nor the last activity moves.
        let third = "2026-12-17 10:50:00";
        stops(&[
            (stop, Some(("A", stop))),
            (again, Some(("B", again))),
            (third, Some(("B", again))),
        ]);
        let state = observe(&dir).unwrap();
        assert_eq!(state.wait_identity.as_deref(), Some("B"));
        assert_eq!(state.times.state_since, Some(at(again)));
        assert_eq!(state.times.last_activity_at, Some(at(again)));
        stops(&[(stop, Some(("A", stop))), (again, Some(("B", again)))]);
        // A applied in the same second the run stopped on B: B is still waiting.
        fs::write(
            &applied,
            line("old", "2026-12-17 10:30:00") + &line("A", again),
        )
        .unwrap();
        assert_eq!(shown(&dir).0, "ANSWER_NEEDED");
        fs::write(
            &applied,
            line("old", "2026-12-17 10:30:00") + &line("A", again) + &line("B", again),
        )
        .unwrap();
        assert_eq!(shown(&dir).0, "DOCS_WAIT");
        // A plan entry that cannot be read is no guess.
        let mut run: Value =
            serde_json::from_slice(&fs::read(dir.join("run-state.json")).unwrap()).unwrap();
        run["history"][1]["plan"] = json!({ "id": "B" });
        write(&dir.join("run-state.json"), &run);
        assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
        fs::remove_dir_all(dir).unwrap();
    }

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
        let repeated_key =
            valid.replacen("\"answer\":\"A\"", "\"answer\":\"A\",\"answer\":\"A\"", 1);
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
}

#[test]
fn watch_closure_finishes_only_the_bound_stopped_run() {
    let dir = scratch("superseded");
    let old = (
        "design",
        "NEED_DOCS",
        Some("DESIGN_MISSING"),
        "2026-12-17 10:00:00",
    );
    run_state(&dir, &[old]);
    let now = at("2026-12-17 10:05:00");
    let digest: String = Sha256::digest(fs::read(dir.join("run-state.json")).unwrap())
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let questions = dir.join("user-questions");
    fs::create_dir(&questions).unwrap();
    let question_id = "a".repeat(64);
    write(
        &questions.join(format!("{question_id}.json")),
        &json!({ "version": 1, "state": "pending", "run_id": old.3 }),
    );
    assert_eq!(
        classify(&dir, now).unwrap().pending_questions,
        vec![question_id]
    );

    let marker = dir.join("watch-superseded.json");
    let mut closure = json!({
        "version": 1, "successor": "080-v2", "run_state_sha256": digest,
        "closed_at": format_local(now),
    });
    write(&marker, &closure);
    let closed = classify(&dir, now).unwrap();
    assert_eq!(closed.category, "FINISHED");
    assert!(!closed.attention);
    assert!(closed.pending_questions.is_empty());
    assert_eq!(closed.finished.unwrap().result, "SUPERSEDED");
    assert_eq!(closed.label, "080-v2에서 대체 완료");

    closure["version"] = json!(2);
    write(&marker, &closure);
    assert_eq!(classify(&dir, now).unwrap().category, "DOCS_WAIT");
    closure["user_confirmed"] = json!(true);
    write(&marker, &closure);
    let closed = classify(&dir, now).unwrap();
    assert_eq!(closed.category, "FINISHED");
    assert!(!closed.attention);
    assert!(closed.pending_questions.is_empty());
    assert_eq!(closed.finished.unwrap().result, "USER_CONFIRMED");
    run_state(
        &dir,
        &[old, ("worker", "NEED_USER", None, "2026-12-17 10:04:00")],
    );
    assert_eq!(classify(&dir, now).unwrap().category, "ANSWER_NEEDED");
}
