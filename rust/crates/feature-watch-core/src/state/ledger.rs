//! Validate the records of the decision ledger from one observation.

use std::fs;
use std::path::Path;

use serde_json::Value;

use super::text;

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
pub(super) fn links_to(line: &Value, kinds: &[&str], key: &str) -> bool {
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
pub(super) fn is_text(value: Option<&Value>) -> bool {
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
pub(super) fn ledger_accepted(lines: &[Option<Value>], confirmed: usize) -> bool {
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
