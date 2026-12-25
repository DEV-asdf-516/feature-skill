//! decisions.jsonl: reading the journal with its diagnostics and selecting the decisions of a stage.

use super::*;

pub(super) struct Journal {
    pub(super) records: Vec<JsValue>,
    pub(super) diags: Vec<Diag>,
}

/// readJournal: optional ledger prefix check, then one strict JSON record per line, validated against the schema.
pub(super) fn read_journal(buf: &[u8], sc: &Schema, ledger: Option<(usize, String)>) -> Journal {
    let mut diags = Vec::new();
    let mut records = Vec::new();
    if let Some((lines, sha)) = &ledger {
        let mut end = Some(0usize);
        for _ in 0..*lines {
            end = end.and_then(|e| {
                buf[e..]
                    .iter()
                    .position(|&b| b == b'\n')
                    .map(|nl| e + nl + 1)
            });
            if end.is_none() {
                break;
            }
        }
        if end.is_none_or(|e| sha256_hex(&buf[..e]) != *sha) {
            return Journal {
                records,
                diags: vec![d(
                    "JOURNAL_PREFIX_CHANGED",
                    js(""),
                    m!(
                        "the first ",
                        *lines,
                        " lines no longer match the recorded ledger"
                    ),
                    None,
                )],
            };
        }
    }
    let Ok(text_all) = std::str::from_utf8(buf) else {
        return Journal {
            records,
            diags: vec![d(
                "JOURNAL_PARSE",
                js(""),
                js("journal is not valid UTF-8"),
                None,
            )],
        };
    };
    if text_all.is_empty() {
        return Journal { records, diags };
    }
    let mut lines: Vec<&str> = text_all.split('\n').collect();
    if lines.last() != Some(&"") {
        diags.push(d(
            "JOURNAL_PARSE",
            m!("/", lines.len() - 1),
            js("last line has no trailing newline"),
            None,
        ));
    }
    lines.pop();
    let gap_key = regex(
        r"^([0-9]{2,}-[a-z0-9]+(-[a-z0-9]+)*|review-gap)#[0-9]+(@[0-9]+)?$",
        "",
    );
    let issue_key = regex(r"^[^@\s]+(@[0-9]+)?$", "");
    let escalation_key = regex(r"^\S+$", "");
    let answer_placeholder = regex(r"^<[^<>]*>$", "");
    let rules = JsonRules {
        syntax: "JOURNAL_PARSE",
        duplicate: "JOURNAL_PARSE",
        range: "JOURNAL_PARSE",
    };
    let mut ids: Vec<(JsString, usize)> = Vec::new();
    for (i, line) in lines.iter().enumerate() {
        let at = m!("/", i);
        let rec = match parse_strict(line.as_bytes(), &rules) {
            Ok(rec) => rec,
            Err(r) => {
                diags.push(if line.is_empty() {
                    d("JOURNAL_PARSE", at, js("empty line"), None)
                } else {
                    d(r.rule, m!(at, r.pointer), r.message, None)
                });
                continue;
            }
        };
        let rv = Some(&rec);
        let kind = if is(get(rv, "type"), "USER_DECISION") {
            "user_decision"
        } else if is(get(rv, "type"), "DISPOSITION") {
            "disposition"
        } else {
            diags.push(d(
                "JOURNAL_SCHEMA",
                m!(at, "/type"),
                js("type must be USER_DECISION or DISPOSITION"),
                None,
            ));
            continue;
        };
        if ledger.as_ref().is_some_and(|(n, _)| i >= *n) && kind == "disposition" {
            diags.push(d(
                "JOURNAL_FOREIGN_DISPOSITION",
                at,
                js("only the runner appends DISPOSITION records"),
                None,
            ));
            continue;
        }
        let mut bad = Vec::new();
        validate(sc, &rec, def(sc, kind), &at, &mut bad, "JOURNAL_SCHEMA");
        if !bad.is_empty() {
            diags.extend(bad);
            continue;
        }
        if kind == "user_decision" {
            let id = get(rv, "id");
            let id_text = tostr(id);
            if let Some((_, first)) = ids.iter().find(|(k, _)| *k == id_text) {
                diags.push(d(
                    "JOURNAL_DUPLICATE_ID",
                    m!(at, "/id"),
                    m!("duplicate id ", id_text, " (first at /", *first, ")"),
                    id,
                ));
                continue;
            }
            ids.push((id_text, i));
            let link = get(rv, "link");
            if link.is_some() {
                let link_kind = get(link, "kind");
                let key = text(get(link, "key")).cloned().unwrap_or_default();
                let ok = if is(link_kind, "WORKER_GAP") {
                    test(&gap_key, false, &key)
                } else if is(link_kind, "REVIEW_ISSUE") {
                    test(&issue_key, false, &key)
                } else {
                    test(&escalation_key, false, &key)
                };
                if !ok {
                    diags.push(d(
                        "JOURNAL_LINK",
                        m!(at, "/link/key"),
                        m!("malformed ", tostr(link_kind), " key ", quoted(&key)),
                        id,
                    ));
                    continue;
                }
                if (is(link_kind, "WORKER_GAP") || is(link_kind, "REVIEW_ISSUE"))
                    && !is(get(rv, "scope"), "impl")
                {
                    diags.push(d(
                        "JOURNAL_LINK_SCOPE",
                        m!(at, "/scope"),
                        m!(
                            "an answer linked to ",
                            tostr(link_kind),
                            " must be scope=impl"
                        ),
                        id,
                    ));
                    continue;
                }
            }
            let mut texts: Vec<(JsString, JsString)> = vec![
                (
                    js("question"),
                    text(get(rv, "question")).cloned().unwrap_or_default(),
                ),
                (
                    js("answer"),
                    text(get(rv, "answer")).cloned().unwrap_or_default(),
                ),
            ];
            for (j, o) in list(get(rv, "options")).iter().enumerate() {
                texts.push((m!("options/", j), tostr(Some(o))));
            }
            let placeholders: Vec<_> = texts
                .iter()
                .filter(|(_, v)| test(&answer_placeholder, false, &js_trim(v)))
                .collect();
            if !placeholders.is_empty() {
                for (f, v) in placeholders {
                    diags.push(d(
                        "JOURNAL_PLACEHOLDER",
                        m!(at, "/", f),
                        m!("placeholder value ", quoted(v)),
                        id,
                    ));
                }
                continue;
            }
        }
        records.push(rec);
    }
    Journal { records, diags }
}

/// readJournalFile: a missing or unnamed journal is empty; any journal diagnostic rejects.
pub(super) fn read_journal_file(
    file: Option<&OsString>,
    sc: &Schema,
) -> Result<Vec<JsValue>, Failure> {
    let Some(file) = file.filter(|f| !f.is_empty() && Path::new(f).exists()) else {
        return Ok(Vec::new());
    };
    let journal = read_journal(&read_bytes(file)?, sc, None);
    if !journal.diags.is_empty() {
        return Err(Failure::Rejected(journal.diags));
    }
    Ok(journal.records)
}

pub(super) fn scoped_decisions<'a>(records: &'a [JsValue], target: &str) -> Vec<&'a JsValue> {
    let scopes: &[&str] = if target == "design" {
        &["design"]
    } else {
        &["design", "impl"]
    };
    records
        .iter()
        .filter(|r| {
            is(get(Some(r), "type"), "USER_DECISION")
                && scopes.iter().any(|s| is(get(Some(r), "scope"), s))
        })
        .collect()
}
