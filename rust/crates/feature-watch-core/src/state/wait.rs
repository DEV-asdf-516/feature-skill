//! Wait records of a feature: the decision ledger, the validity of its decision and disposition
//! lines, and whether a recorded wait is still open, answered or applied.

use super::*;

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

/// Lines of decisions.jsonl, None for a line that is not JSON; empty when the file does not exist.
/// Like feature-contract read_journal: the file splits on LF, a last line without its LF and a line
/// that is not one strict JSON value (duplicate object keys included) are None.
/// decisions.jsonl read once per observation, so its records and its prefix hashes come from the
/// same bytes; None when it does not exist.
pub(super) fn read_ledger(state_dir: &Path) -> Result<Option<Vec<u8>>, &'static str> {
    match fs::read(state_dir.join("decisions.jsonl")) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("DECISION_LEDGER_UNREADABLE"),
    }
}

pub(super) fn ledger(raw: Option<&[u8]>) -> Result<Vec<Option<Value>>, &'static str> {
    let Some(bytes) = raw else {
        return Ok(Vec::new());
    };
    let body = std::str::from_utf8(bytes).map_err(|_| "DECISION_LEDGER_UNREADABLE")?;
    if body.is_empty() {
        return Ok(Vec::new());
    }
    let mut parts: Vec<&str> = body.split('\n').collect();
    let unterminated = parts.pop().is_some_and(|last| !last.is_empty());
    let mut lines: Vec<Option<Value>> = parts
        .into_iter()
        .map(|line| {
            serde_json::from_str(line)
                .ok()
                .filter(|_| !duplicate_keys(line))
        })
        .collect();
    if unterminated {
        lines.push(None);
    }
    Ok(lines)
}

/// Whether a JSON text (already valid) repeats a key inside one object.
fn duplicate_keys(json: &str) -> bool {
    let bytes = json.as_bytes();
    let mut objects: Vec<Option<Vec<String>>> = Vec::new();
    let mut expect_key = false;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                let start = i;
                i += 1;
                while i < bytes.len() && bytes[i] != b'"' {
                    i += if bytes[i] == b'\\' { 2 } else { 1 };
                }
                if expect_key && let Some(Some(keys)) = objects.last_mut() {
                    let Ok(key) =
                        serde_json::from_str::<String>(&json[start..=i.min(json.len() - 1)])
                    else {
                        return true;
                    };
                    if keys.contains(&key) {
                        return true;
                    }
                    keys.push(key);
                    expect_key = false;
                }
            }
            b'{' => {
                objects.push(Some(Vec::new()));
                expect_key = true;
            }
            b'[' => objects.push(None),
            b'}' | b']' => {
                objects.pop();
            }
            b',' => expect_key = matches!(objects.last(), Some(Some(_))),
            _ => {}
        }
        i += 1;
    }
    false
}

/// A USER_DECISION line linked to `key` by one of `kinds`, valid or not.
fn links_to(line: &Value, kinds: &[&str], key: &str) -> bool {
    text(line, "type").as_deref() == Some("USER_DECISION")
        && line.get("link").is_some_and(|l| {
            text(l, "kind").is_some_and(|k| kinds.contains(&k.as_str()))
                && text(l, "key").as_deref() == Some(key)
        })
}

/// `<...>` with no angle bracket inside, after trimming: feature-contract's placeholder value.
fn placeholder(value: &str) -> bool {
    let value = value.trim();
    value.len() >= 2
        && value.starts_with('<')
        && value.ends_with('>')
        && !value[1..value.len() - 1].contains(['<', '>'])
}

/// feature-contract checks.rs link key formats. WORKER_GAP: `NN-slug#N[@N]` or `review-gap#N[@N]`;
/// REVIEW_ISSUE: no `@` or whitespace before an optional `@N`; ESCALATION: no whitespace.
fn link_key_ok(kind: &str, key: &str) -> bool {
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let suffix = |s: &str| s.is_empty() || s.strip_prefix('@').is_some_and(digits);
    match kind {
        "WORKER_GAP" => {
            let Some((head, rest)) = key.split_once('#') else {
                return false;
            };
            let (n, tail) = rest.find('@').map_or((rest, ""), |at| rest.split_at(at));
            let slug = |s: &str| {
                s.split('-').all(|part| {
                    !part.is_empty()
                        && part
                            .bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                })
            };
            let named = head == "review-gap"
                || head
                    .split_once('-')
                    .is_some_and(|(num, name)| num.len() >= 2 && digits(num) && slug(name));
            named && digits(n) && suffix(tail)
        }
        "REVIEW_ISSUE" => {
            let (base, tail) = key.find('@').map_or((key, ""), |at| key.split_at(at));
            !base.is_empty() && !base.contains(char::is_whitespace) && suffix(tail)
        }
        "ESCALATION" => !key.is_empty() && !key.contains(char::is_whitespace),
        _ => false,
    }
}

/// schema $defs/text: a string with a non-whitespace character.
fn is_text(value: Option<&Value>) -> bool {
    value
        .and_then(Value::as_str)
        .is_some_and(|v| v.chars().any(|c| !c.is_whitespace()))
}

/// An object holding only `allowed` keys.
fn only_keys(value: &Value, allowed: &[&str]) -> bool {
    value
        .as_object()
        .is_some_and(|object| object.keys().all(|key| allowed.contains(&key.as_str())))
}

/// The user_decision schema check of feature-contract read_journal (required fields, no others,
/// UD-NNN id, scope design|impl, texts with a non-space character, options of texts, link{kind,
/// key}, scope_extension, source.kind ASK_USER_QUESTION|USER_MESSAGE).
fn decision_schema(line: &Value) -> bool {
    const FIELDS: [&str; 10] = [
        "type",
        "id",
        "scope",
        "question",
        "answer",
        "options",
        "link",
        "scope_extension",
        "source",
        "recorded_at",
    ];
    let ud_id = text(line, "id").is_some_and(|id| {
        id.strip_prefix("UD-")
            .is_some_and(|n| n.len() >= 3 && n.bytes().all(|b| b.is_ascii_digit()))
    });
    let scope = text(line, "scope");
    let options = line.get("options").is_none_or(|options| {
        options
            .as_array()
            .is_some_and(|list| list.iter().all(|o| is_text(Some(o))))
    });
    let link = line.get("link").is_none_or(|link| {
        only_keys(link, &["kind", "key"])
            && matches!(
                text(link, "kind").as_deref(),
                Some("ESCALATION" | "WORKER_GAP" | "REVIEW_ISSUE")
            )
            && is_text(link.get("key"))
    });
    let unit_id = |unit: &str| {
        unit.split_once('-').is_some_and(|(num, name)| {
            num.len() >= 2
                && num.bytes().all(|b| b.is_ascii_digit())
                && name.split('-').all(|part| {
                    !part.is_empty()
                        && part
                            .bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                })
        })
    };
    let extension = line.get("scope_extension").is_none_or(|items| {
        items.as_array().is_some_and(|items| {
            items.iter().all(|item| {
                only_keys(item, &["unit", "paths"])
                    && text(item, "unit").is_some_and(|u| unit_id(&u))
                    && item
                        .get("paths")
                        .and_then(Value::as_array)
                        .is_some_and(|paths| {
                            !paths.is_empty() && paths.iter().all(|p| is_text(Some(p)))
                        })
            })
        })
    });
    let source = line.get("source").is_some_and(|source| {
        only_keys(source, &["kind"])
            && matches!(
                text(source, "kind").as_deref(),
                Some("ASK_USER_QUESTION" | "USER_MESSAGE")
            )
    });
    only_keys(line, &FIELDS)
        && text(line, "type").as_deref() == Some("USER_DECISION")
        && ud_id
        && matches!(scope.as_deref(), Some("design" | "impl"))
        && ["question", "answer", "recorded_at"]
            .iter()
            .all(|key| is_text(line.get(*key)))
        && options
        && link
        && extension
        && source
}

/// The checks read_journal makes after the schema and the duplicate id: the link key format of its
/// kind, gap and review issue answers only in impl, no placeholder question, answer or option.
fn decision_meaning(line: &Value) -> bool {
    let scope = text(line, "scope");
    let link = line.get("link").is_none_or(|link| {
        let (Some(kind), Some(key)) = (text(link, "kind"), text(link, "key")) else {
            return false;
        };
        link_key_ok(&kind, &key) && (kind == "ESCALATION" || scope.as_deref() == Some("impl"))
    });
    let options = line
        .get("options")
        .and_then(Value::as_array)
        .is_none_or(|list| !list.iter().any(|o| o.as_str().is_some_and(placeholder)));
    link && options
        && !["question", "answer"]
            .iter()
            .any(|key| text(line, key).is_some_and(|v| placeholder(&v)))
}

/// The USER_DECISION lines of the ledger with their index and whether read_journal accepts them. As
/// there, an id counts as taken once its line passes the schema, so a later line with that id is
/// rejected even when the first one fails the checks after it.
pub(super) fn decisions(lines: &[Option<Value>]) -> Vec<(usize, &Value, bool)> {
    let mut seen = Vec::new();
    lines
        .iter()
        .enumerate()
        .filter_map(|(index, line)| Some((index, line.as_ref()?)))
        .filter(|(_, line)| text(line, "type").as_deref() == Some("USER_DECISION"))
        .map(|(index, line)| {
            if !decision_schema(line) {
                return (index, line, false);
            }
            let id = text(line, "id").unwrap_or_default();
            let repeated = seen.contains(&id);
            seen.push(id);
            (index, line, !repeated && decision_meaning(line))
        })
        .collect()
}

/// The disposition schema of feature-contract read_journal: the runner's DISPOSITION line.
fn disposition_schema(line: &Value) -> bool {
    const FIELDS: [&str; 9] = [
        "type",
        "role",
        "stage",
        "attempt",
        "round",
        "issue_id",
        "disposition",
        "reason",
        "recorded_at",
    ];
    let role = text(line, "role");
    let allowed = match role.as_deref() {
        Some("DESIGNER") => &["ACCEPT", "REJECT"][..],
        Some("FIXER") => &["ACCEPT", "REJECT", "DEFER"][..],
        _ => return false,
    };
    only_keys(line, &FIELDS)
        && text(line, "type").as_deref() == Some("DISPOSITION")
        && matches!(
            text(line, "stage").as_deref(),
            Some("design" | "impl" | "review")
        )
        && line.get("attempt").is_none_or(|a| is_text(Some(a)))
        && line.get("round").is_some_and(|r| r.is_i64() || r.is_u64())
        && text(line, "disposition").is_some_and(|d| allowed.contains(&d.as_str()))
        && ["issue_id", "reason", "recorded_at"]
            .iter()
            .all(|key| is_text(line.get(*key)))
}

/// Whether read_journal accepts every line: each parses, is a USER_DECISION it accepts (schema,
/// unique id, link, placeholder) or a DISPOSITION of its schema; any other line rejects the ledger.
/// A DISPOSITION past the range the runner confirmed (contract-state.json journal.lines) is not
/// the runner's (JOURNAL_FOREIGN_DISPOSITION).
fn ledger_accepted(lines: &[Option<Value>], confirmed: usize) -> bool {
    let all_known = lines.iter().enumerate().all(|(index, line)| {
        line.as_ref()
            .is_some_and(|line| match text(line, "type").as_deref() {
                Some("USER_DECISION") => true,
                Some("DISPOSITION") => disposition_schema(line) && index < confirmed,
                _ => false,
            })
    });
    all_known && decisions(lines).iter().all(|(_, _, accepted)| *accepted)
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

/// Whether the `result` of the run that started at `run_started_at` reached the source repository:
/// the latest finalize record of this worktree's lifecycle written after the start, else the
/// acceptance record of the current review escalation. None when the records cannot tell.
pub(super) fn source_applied(
    state_dir: &Path,
    result: &str,
    run_started_at: Option<SystemTime>,
) -> Option<bool> {
    let started = run_started_at?;
    let after_start = |record: &Value, key: &str| {
        text(record, key)
            .and_then(|at| parse_rfc3339(&at))
            .is_some_and(|at| at >= started)
    };
    let Some(Ok(meta)) = read_json(&state_dir.join("feature.json")) else {
        return None;
    };
    let (Some(source), Some(id), Some(worktree)) = (
        text(&meta, "source_root"),
        text(&meta, "feature"),
        text(&meta, "worktree"),
    ) else {
        return None;
    };
    let work_dir = state_dir
        .strip_prefix(fs::canonicalize(&worktree).ok()?)
        .ok()?;
    let escalation_id = match read_json(&state_dir.join("review-escalation-resume.json")) {
        Some(Ok(record)) => text(&record, "escalation_id"),
        _ => None,
    };
    let unapproved = result == "USER_ACCEPTED_UNAPPROVED";
    let approval = if unapproved {
        "USER_ACCEPTED_UNAPPROVED"
    } else {
        "APPROVED"
    };
    let archive = Path::new(&source)
        .join(work_dir)
        .join("archive/worktree")
        .join(&id);
    let mut stamps: Vec<PathBuf> = match fs::read_dir(&archive) {
        Ok(entries) => entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_dir())
            .collect(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(_) => return None,
    };
    stamps.sort();
    let mut finalized = None;
    for dir in stamps.iter().rev() {
        let Some(Ok(record)) = read_json(&dir.join("finalize.json")) else {
            return None;
        };
        if record.get("version").and_then(Value::as_u64) != Some(FINALIZE_VERSION) {
            return None;
        }
        // Only a record that is provably another run's is skipped; a missing or unreadable binding
        // field could be this run's record, so the outcome is unknown.
        let (Some(named), Some(created), Some(approved), Some(updated)) = (
            text(&record, "worktree"),
            text(&record, "bootstrap_created_at"),
            text(&record, "approval"),
            text(&record, "updated_at").and_then(|at| parse_rfc3339(&at)),
        ) else {
            return None;
        };
        let accepted = record
            .get("acceptance")
            .and_then(|a| text(a, "escalation_id"));
        if unapproved && approved == approval && accepted.is_none() {
            return None;
        }
        let bound = named == worktree
            && Some(created) == text(&meta, "created_at")
            && approved == approval
            && (!unapproved || (escalation_id.is_some() && accepted == escalation_id))
            && updated >= started;
        if bound {
            finalized = Some(text(&record, "status"));
            break;
        }
    }
    // finalize.json statuses feature-worktree.sh writes; a bound record with any other or no status
    // tells nothing, unlike no bound record at all.
    match finalized.map(|status| status.as_deref().map(str::to_string)) {
        None => {}
        Some(Some(status)) => match status.as_str() {
            "APPLIED" | "APPLIED_CLEANUP_INCOMPLETE" | "FINALIZED" | "APPLIED_UNAPPROVED" => {
                return Some(true);
            }
            "ABANDONED" | "CONFLICT" | "FAILED" => {}
            _ => return None,
        },
        Some(None) => return None,
    }
    if !unapproved {
        return Some(false);
    }
    let Some(Ok(acceptance)) = read_json(&state_dir.join("user-acceptance.json")) else {
        return None;
    };
    let bound = acceptance.get("version").and_then(Value::as_u64) == Some(USER_ACCEPTANCE_VERSION)
        && escalation_id.is_some()
        && text(&acceptance, "escalation_id") == escalation_id
        && after_start(&acceptance, "recorded_at");
    match (bound, text(&acceptance, "apply_status").as_deref()) {
        (true, Some("APPLIED_UNAPPROVED")) => Some(true),
        (true, Some("NOT_APPLIED")) => Some(false),
        _ => None,
    }
}
