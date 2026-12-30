//! Determine whether the runner still needs an answer for its current event.

use std::fs;
use std::path::Path;
use std::time::SystemTime;

use serde_json::Value;

use super::ledger::{decisions, is_text, ledger, ledger_accepted, links_to};
use super::{read_json, sha256_hex, text};
use crate::time::{parse_local, parse_rfc3339};

const WAIT_RECORD_VERSION: u64 = 2;

pub(super) struct Wait {
    pub(super) identity: String,
    pub(super) recorded_at: Option<SystemTime>,
    /// Label of a wait the user already settled and that waits only for the next run.
    pub(super) settled: Option<&'static str>,
}

const ANSWERED_LABEL: &str = "답변 기록됨, 재실행 대기";

fn collapse(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The review wait record review-resolution.sh review_escalation_step accepts: anything else the
/// runner reads as CORRUPT.
fn review_record_ok(record: &Value, step: &str) -> bool {
    let str_ = |v: &Value, key: &str| text(v, key).is_some_and(|s| !s.is_empty());
    let num = |v: &Value, key: &str| v.get(key).is_some_and(Value::is_number);
    let ids = |v: Option<&Value>| {
        v.and_then(Value::as_array)
            .is_some_and(|list| list.iter().all(Value::is_string))
    };
    let issue = |item: &Value| {
        item.is_object()
            && ["id", "category", "required_outcome"]
                .iter()
                .all(|key| str_(item, key))
            && ids(item.get("code_refs"))
            && ids(item.get("allowed_actions"))
    };
    let snapshot = record.get("snapshot").is_some_and(|snap| {
        let source = snap.get("source").is_some_and(|s| {
            s.is_object() && str_(s, "approval_fingerprint") && str_(s, "index_fingerprint")
        });
        let contract = snap.get("contract").is_some_and(|c| {
            c.is_object()
                && str_(c, "design_pass_fingerprint")
                && str_(c, "impl_pass_fingerprint")
                && c.get("review_docs")
                    .and_then(Value::as_object)
                    .is_some_and(|docs| !docs.is_empty() && docs.values().all(Value::is_string))
        });
        let versions = snap.get("versions").is_some_and(|v| {
            v.is_object() && num(v, "reviewer_contract") && num(v, "review_checkpoint")
        });
        snap.is_object() && source && str_(snap, "units_hash") && contract && versions
    });
    let resolution = record.get("resolution");
    let resolved = |r: &Value| {
        r.is_object()
            && num(r, "seq")
            && str_(r, "resolution_sha256")
            && matches!(
                text(r, "outcome").as_deref(),
                Some("FIX" | "DISPUTE" | "CONTRACT_CHANGE" | "ACCEPT_CURRENT")
            )
            && ["fix_ids", "dispute_ids", "contract_change_ids"]
                .iter()
                .all(|key| ids(r.get(*key)))
            && r.get("accept_ids")
                .is_none_or(|a| a.is_null() || ids(Some(a)))
            && str_(r, "accepted_at")
    };
    let outcome = resolution.and_then(|r| text(r, "outcome"));
    let by_step = match step {
        "WAITING_USER" => resolution.is_some_and(Value::is_null),
        "SUPERSEDED" => {
            str_(record, "superseded_from")
                && str_(record, "superseded_reason")
                && resolution.is_some_and(|r| r.is_null() || resolved(r))
        }
        "ACCEPTED" => {
            resolution.is_some_and(resolved) && outcome.as_deref() == Some("ACCEPT_CURRENT")
        }
        _ => resolution.is_some_and(resolved) && outcome.as_deref() != Some("ACCEPT_CURRENT"),
    };
    let consumed = step != "CONSUMED"
        || record
            .get("consumed")
            .is_some_and(|c| c.is_object() && num(c, "attempt") && str_(c, "at"));
    str_(record, "escalation_id")
        && record.get("feature_id").is_some_and(Value::is_string)
        && str_(record, "reason")
        && num(record, "attempt")
        && num(record, "round")
        && str_(record, "review")
        && str_(record, "review_sha256")
        && record.get("tree").is_some_and(Value::is_string)
        && record
            .get("issues")
            .and_then(Value::as_array)
            .is_some_and(|items| !items.is_empty() && items.iter().all(issue))
        && snapshot
        && by_step
        && consumed
}

/// The runner's own wait record of a NEED_USER stop. Ok(None) when the reason has no such record or
/// it does not exist; Err when it or the decision ledger cannot be read, so no answer is assumed.
pub(super) fn wait_record(
    state_dir: &Path,
    stage: Option<&str>,
    reason: Option<&str>,
    stop: &Value,
    action: &Value,
    ledger_file: Result<Option<&[u8]>, &'static str>,
) -> Result<Option<Wait>, &'static str> {
    let Some(reason) = reason else {
        return Ok(None);
    };
    if reason.starts_with("CONTRACT_CHANGE_") {
        return contract_change_wait(state_dir, stop);
    }
    // The next_step values each record's own runner reader accepts.
    let (file, steps): (String, &[&str]) = match (reason, stage) {
        ("ASK_USER" | "DEADLOCK" | "MAX_ROUNDS", Some(target @ ("design" | "impl"))) => (
            format!("user-escalation-resume-{target}.json"),
            &["WAITING_USER", "USER_RESOLVED", "SUPERSEDED"],
        ),
        ("UNDECIDED" | "REVIEW_DOC_GAP", _) => (
            "doc-gap-resume.json".to_string(),
            &[
                "WAITING_USER",
                "WORKER_PENDING",
                "REVIEW_PENDING",
                "RESOLVED",
                "SUPERSEDED",
            ],
        ),
        ("REVIEW_ESCALATION", _) => (
            "review-escalation-resume.json".to_string(),
            &[
                "WAITING_USER",
                "RESOLVED",
                "CONSUMED",
                "CONTRACT_CHANGE_PENDING",
                "SUPERSEDED",
                "ACCEPTED",
            ],
        ),
        _ => return Ok(None),
    };
    let record = match read_json(&state_dir.join(file)) {
        None => return Ok(None),
        Some(Err(())) => return Err("WAIT_RECORD_UNREADABLE"),
        Some(Ok(record)) => record,
    };
    if record.get("version").and_then(Value::as_u64) != Some(WAIT_RECORD_VERSION) {
        return Err("WAIT_RECORD_UNKNOWN_VERSION");
    }
    let recorded = text(&record, "recorded_at");
    let identity = text(&record, "event_id")
        .or_else(|| text(&record, "escalation_id"))
        .or_else(|| recorded.clone())
        .ok_or("WAIT_RECORD_UNREADABLE")?;
    let wait = |settled| {
        Ok(Some(Wait {
            identity: identity.clone(),
            recorded_at: recorded.as_deref().and_then(parse_rfc3339),
            settled,
        }))
    };
    if reason == "REVIEW_ESCALATION"
        && !text(&record, "next_step").is_some_and(|step| review_record_ok(&record, &step))
    {
        return Err("WAIT_RECORD_UNREADABLE");
    }
    match text(&record, "next_step").as_deref() {
        Some(step) if !steps.contains(&step) => return Err("WAIT_RECORD_UNREADABLE"),
        Some("WAITING_USER") => {}
        Some("SUPERSEDED") => return wait(Some("질문 닫힘, 재실행 대기")),
        Some(_) => return wait(Some(ANSWERED_LABEL)),
        None => return Err("WAIT_RECORD_UNREADABLE"),
    }
    let listed = |key: &str| {
        record
            .get(key)
            .and_then(Value::as_array)
            .filter(|items| !items.is_empty())
            .ok_or("WAIT_RECORD_UNREADABLE")
    };
    let escalation = matches!(reason, "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS");
    if escalation && text(&record, "target").as_deref() != stage {
        return Err("WAIT_RECORD_UNREADABLE");
    }
    // Escalation and doc gap records hold the ledger length at the stop; answers count only after it
    // (contract-change.sh gap_answer). The review escalation record holds none.
    let skip = if reason == "REVIEW_ESCALATION" {
        0
    } else {
        let lines = record.get("journal_lines").and_then(Value::as_u64);
        usize::try_from(lines.ok_or("WAIT_RECORD_UNREADABLE")?)
            .map_err(|_| "WAIT_RECORD_UNREADABLE")?
    };
    let raw = ledger_file?;
    let lines = ledger(raw)?;
    if lines.len() < skip {
        return Err("DECISION_LEDGER_UNREADABLE");
    }
    // The runner's checkpoints of the same bytes: the range contract-state.json confirmed
    // (contract_journal_sync) and the prefix the wait was recorded after (journal_prefix_sha256).
    // A changed earlier line is tampering the runner stops on, so no answer is assumed.
    let prefix = |n: usize| {
        let bytes = raw.unwrap_or_default();
        let end = match n {
            0 => 0,
            n => bytes
                .iter()
                .enumerate()
                .filter(|(_, b)| **b == b'\n')
                .nth(n - 1)
                .map_or(bytes.len(), |(at, _)| at + 1),
        };
        sha256_hex(&bytes[..end])
    };
    // contract_state_get: no contract-state.json is a ledger of 0 confirmed lines and the empty sha.
    let confirmed = match read_json(&state_dir.join("contract-state.json")) {
        None => 0,
        Some(Err(())) => return Err("DECISION_LEDGER_UNREADABLE"),
        Some(Ok(state)) => {
            let journal = state.get("journal");
            let count = journal.and_then(|j| j.get("lines")).and_then(Value::as_u64);
            let sha = journal.and_then(|j| text(j, "prefix_sha256"));
            let (Some(count), Some(sha)) = (count, sha) else {
                return Err("DECISION_LEDGER_UNREADABLE");
            };
            let count = usize::try_from(count).map_err(|_| "DECISION_LEDGER_UNREADABLE")?;
            // read_journal compares the prefix for 0 lines too, and a ledger shorter than the
            // confirmed lines has no such prefix.
            if lines.len() < count || prefix(count) != sha {
                return Err("DECISION_LEDGER_UNREADABLE");
            }
            count
        }
    };
    if reason != "REVIEW_ESCALATION" {
        let recorded = text(&record, "journal_prefix_sha256").ok_or("WAIT_RECORD_UNREADABLE")?;
        // doc-gap.sh writes MISSING for lines of a ledger that does not exist.
        let doc_gap = matches!(reason, "UNDECIDED" | "REVIEW_DOC_GAP");
        let current = if doc_gap && skip > 0 && raw.is_none() {
            "MISSING".to_string()
        } else {
            prefix(skip)
        };
        if current != recorded {
            return Err("DECISION_LEDGER_UNREADABLE");
        }
    }
    let field = |item: &Value, key: &str| {
        text(item, key)
            .map(|v| collapse(&v))
            .filter(|v| !v.is_empty())
            .ok_or("WAIT_RECORD_UNREADABLE")
    };
    // Answers after the stop that read_journal accepts; a line linked to a current question that it
    // rejects (the runner stops on DECISION_JOURNAL_INVALID) leaves the answer unknown.
    let recorded = decisions(&lines);
    let answer = |kinds: &[&str], key: &str, fits: &dyn Fn(&Value) -> bool| {
        let linked: Vec<_> = recorded
            .iter()
            .filter(|(index, line, _)| *index >= skip && links_to(line, kinds, key))
            .collect();
        if linked.iter().any(|(_, _, accepted)| !accepted) {
            return Err("DECISION_LEDGER_UNREADABLE");
        }
        Ok(linked.iter().any(|(_, line, _)| fits(line)))
    };
    let same_event = action["version"] == 1 && action["event_id"] == identity;
    let answered = match reason {
        "ASK_USER" | "DEADLOCK" | "MAX_ROUNDS" => {
            let target = stage.unwrap_or_default();
            let questions = listed("issues")?
                .iter()
                .map(|issue| Ok((field(issue, "id")?, field(issue, "question")?)))
                .collect::<Result<Vec<_>, &'static str>>()?;
            let mut all = true;
            for (id, question) in &questions {
                let fits = |line: &Value| {
                    text(line, "scope").as_deref() == Some(target)
                        && text(line, "question")
                            .is_some_and(|q| collapse(&q).contains(question.as_str()))
                };
                all &= answer(&["ESCALATION"], id, &fits)?;
            }
            all
        }
        "UNDECIDED" | "REVIEW_DOC_GAP" => {
            let mut all = true;
            for gap in listed("gaps")? {
                let tag = field(gap, "tag")?;
                // Only the runner resolves citations. Require its matching projection
                // for this stop, even when other answers were recorded later.
                if let Some(note) = gap.get("resolution").filter(|note| !note.is_null()) {
                    if !same_event
                        || reason != "UNDECIDED"
                        || record["origin"] != "worker"
                        || gap["kind"] != "DOC_GAP"
                        || gap["link_kind"] != "WORKER_GAP"
                        || note["source"] != "APPROVED_CONTRACT"
                        || !is_text(gap.get("question"))
                        || note["text"] != gap["question"]
                        || !gap["options"].as_array().is_some_and(Vec::is_empty)
                        || note["ref"] != field(gap, "basis_ref")?
                        || !action["approved_notes"].as_array().is_some_and(|notes| {
                            notes
                                .iter()
                                .any(|n| n["key"] == tag && n["ref"] == note["ref"])
                        })
                    {
                        return Err("WAIT_RECORD_UNREADABLE");
                    }
                    continue;
                }
                all &= answer(&["WORKER_GAP", "REVIEW_ISSUE"], &tag, &|line: &Value| {
                    text(line, "scope").as_deref() == Some("impl")
                })?;
            }
            all
        }
        _ => false,
    };
    // read_journal rejects the whole ledger on any line it does not accept (parse, record type,
    // schema, repeated id, link, placeholder), so no answer in it can be relied on, wherever it is.
    if !ledger_accepted(&lines, confirmed) {
        return Err("DECISION_LEDGER_UNREADABLE");
    }
    if reason == "REVIEW_ESCALATION" && same_event && action["code"] == "USER_PAUSED" {
        return wait(Some("리뷰 보류 중"));
    }
    wait(answered.then_some(ANSWERED_LABEL))
}

/// The plan a contract change stop waits for: write_state puts it in the stop's own history entry
/// (plan {id, candidate_canonical_sha256, since}); settled once applied.jsonl holds that plan's line.
/// Ok(None) when the stop entry carries no plan.
fn contract_change_wait(state_dir: &Path, stop: &Value) -> Result<Option<Wait>, &'static str> {
    let Some(plan) = stop.get("plan") else {
        return Ok(None);
    };
    let (Some(id), Some(candidate), Some(since)) = (
        text(plan, "id").filter(|p| !p.is_empty()),
        text(plan, "candidate_canonical_sha256").filter(|c| !c.is_empty()),
        text(plan, "since").and_then(|at| parse_local(&at)),
    ) else {
        return Err("WAIT_RECORD_UNREADABLE");
    };
    let applied = match fs::read(state_dir.join("contract-change/applied.jsonl")) {
        Ok(bytes) => applied_line(&bytes, &id, &candidate)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => return Err("WAIT_RECORD_UNREADABLE"),
    };
    Ok(Some(Wait {
        identity: id,
        recorded_at: Some(since),
        settled: applied.then_some("변경 적용됨, 재실행 대기"),
    }))
}

/// The runner's _contract_change_applied_line: applied.jsonl is LF-terminated JSON object lines,
/// with exactly one line of the plan and that line names the approved candidate canonical sha.
fn applied_line(bytes: &[u8], plan: &str, candidate: &str) -> Result<bool, &'static str> {
    const BROKEN: &str = "WAIT_RECORD_UNREADABLE";
    if bytes.is_empty() {
        return Ok(false);
    }
    let body = std::str::from_utf8(bytes).map_err(|_| BROKEN)?;
    let body = body.strip_suffix('\n').ok_or(BROKEN)?;
    let lines = body
        .split('\n')
        .map(|line| {
            serde_json::from_str::<Value>(line)
                .ok()
                .filter(Value::is_object)
        })
        .collect::<Option<Vec<_>>>()
        .ok_or(BROKEN)?;
    let mut ours = lines
        .iter()
        .filter(|line| text(line, "plan_id").as_deref() == Some(plan));
    match (ours.next(), ours.next()) {
        (None, _) => Ok(false),
        (Some(line), None) if text(line, "canonical_sha256").as_deref() == Some(candidate) => {
            Ok(true)
        }
        _ => Err(BROKEN),
    }
}
