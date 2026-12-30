//! Wait records and the decision ledger: what settles a wait, what is unreadable, what never asks.

use super::*;

#[test]
fn a_conflicting_reply_needs_contract_work_without_repeating_the_question() {
    let dir = scratch("decision-conflict");
    escalation(&dir, json!({}));
    run_state(
        &dir,
        &[(
            "design",
            "NEED_DOCS",
            Some("DECISION_CONTRACT_CONFLICT"),
            "2026-12-17 10:00:05",
        )],
    );
    assert_eq!(
        shown(&dir),
        ("DOCS_WAIT", "계약과 답변 대조 필요".to_string(), false)
    );
    fs::remove_dir_all(dir).unwrap();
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
    let run_path = dir.join("run-state.json");
    let mut run: Value = serde_json::from_slice(&fs::read(&run_path).unwrap()).unwrap();
    run["next_action"] = json!({"version":1,"event_id":"previous","code":"USER_PAUSED"});
    write(&run_path, &run);
    assert_eq!(shown(&dir).0, "ANSWER_NEEDED");
    run["next_action"]["event_id"] = json!("e1");
    write(&run_path, &run);
    assert_eq!(
        shown(&dir),
        ("DOCS_WAIT", "리뷰 보류 중".to_string(), false)
    );
    run["next_action"] = Value::Null;
    write(&run_path, &run);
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
    let repeated_key = second.replacen("\"answer\":\"A\"", "\"answer\":\"A\",\"answer\":\"A\"", 1);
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
fn only_matching_approved_notes_are_excluded_from_a_mixed_wait() {
    let dir = scratch("mixed-gap");
    run_state(
        &dir,
        &[(
            "worker",
            "NEED_USER",
            Some("UNDECIDED"),
            "2026-12-17 10:00:05",
        )],
    );
    let path = dir.join("run-state.json");
    let mut run: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    run["next_action"] = json!({"version":1,"code":"ANSWER_ONCE","event_id":"gap-1",
        "approved_notes":[{"key":"02-drop#1","ref":"IMP-002.behavior"}]});
    write(&path, &run);
    let ck = dir.join("doc-gap-resume.json");
    let mut record = json!({"version":2,"event_id":"gap-1","origin":"worker","next_step":"WAITING_USER",
        "journal_lines":0,"recorded_at":"2026-12-17T10:00:00+0900","gaps":[
            {"tag":"02-drop#1","kind":"DOC_GAP","question":"Keep the limit.","options":[],"link_kind":"WORKER_GAP",
             "basis_ref":"IMP-002.behavior","resolution":{"source":"APPROVED_CONTRACT","ref":"IMP-002.behavior","text":"Keep the limit."}},
            {"tag":"02-drop#2","kind":"USER_DECISION"}]});
    write(&ck, &record);
    assert_eq!(shown(&dir).0, "ANSWER_NEEDED");
    let reply = json!({"type":"USER_DECISION","id":"UD-001","scope":"impl",
        "link":{"kind":"WORKER_GAP","key":"02-drop#2"},"question":"Which?","answer":"A",
        "source":{"kind":"USER_MESSAGE"},"recorded_at":"2026-12-17T10:00:30+0900"});
    fs::write(dir.join("decisions.jsonl"), format!("{reply}\n")).unwrap();
    assert_eq!(shown(&dir).0, "DOCS_WAIT");
    record["event_id"] = json!("gap-2");
    write(&ck, &record);
    assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
    record["event_id"] = json!("gap-1");
    record["gaps"][0]["kind"] = json!("USER_DECISION");
    write(&ck, &record);
    assert_eq!(observe(&dir).unwrap_err(), "WAIT_RECORD_UNREADABLE");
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
