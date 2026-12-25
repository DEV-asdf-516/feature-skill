//! The refs command: references of a contract resolved against records and files.

use super::*;

pub(super) fn resolve_field_path(rec: &JsValue, field_path: &JsString) -> bool {
    let mut cur = rec;
    for seg in split(field_path, u16::from(b'/')).into_iter().skip(1) {
        let seg = JsString(
            String::from_utf16_lossy(&seg.0)
                .replace("~1", "/")
                .replace("~0", "~")
                .encode_utf16()
                .collect(),
        );
        let next = match cur {
            JsValue::Array(items) => index_of(&seg).and_then(|i| items.get(i)),
            JsValue::Object(o) => o.get(&seg),
            _ => None,
        };
        match next {
            Some(n) => cur = n,
            None => return false,
        }
    }
    true
}

pub(super) struct RefsOpts {
    pub(super) worktree: OsString,
    pub(super) journal: Option<OsString>,
    pub(super) diff: Option<JsValue>,
}

#[allow(clippy::too_many_lines)]
pub(super) fn refs_diags(
    target: &str,
    c: &JsValue,
    review: &JsValue,
    o: &RefsOpts,
    sc: &Schema,
) -> Result<Vec<Diag>, Failure> {
    let mut out = Vec::new();
    let locations = record_locations(c)?;
    let allowed: &[&str] = if target == "design" {
        &["request", "design"]
    } else {
        &["request", "design", "implementation", "approach", "units"]
    };
    let reviewer = target == "review";
    let records = read_journal_file(o.journal.as_ref(), sc)?;
    let decisions: HashSet<JsString> =
        scoped_decisions(&records, if reviewer { "impl" } else { target })
            .into_iter()
            .map(id_of)
            .collect();
    let mut files = Files::new(&o.worktree, None)?;
    let contract_re = regex(r"^contract:([^/]+)(\/.*)?$", "");
    let line_re = regex(r"^(.+):L([1-9][0-9]*)-L([1-9][0-9]*)$", "");
    let mut source_ok = |p: &JsString, a: f64, b: f64| -> Result<bool, Failure> {
        if !canonical_path(p, false) {
            return Ok(false);
        }
        Ok(match files.state(&p.to_utf8_lossy())? {
            FileState::Ok(bytes) => a >= 1.0 && a <= b && b <= line_count(&bytes) as f64,
            _ => false,
        })
    };
    let num = |s: &Option<JsString>| {
        s.as_ref()
            .map_or(f64::NAN, |s| s.to_utf8_lossy().parse().unwrap_or(f64::NAN))
    };
    let contract_ok = |reference: &JsString| -> bool {
        let Some(groups) = captures(&contract_re, reference) else {
            return false;
        };
        let Some(id) = groups.get(1).cloned().flatten() else {
            return false;
        };
        let key = Some(JsValue::String(id));
        let Some(loc) = locate(&locations, &key) else {
            return false;
        };
        if !allowed.contains(&loc.sec) {
            return false;
        }
        let parts = split(&loc.at, u16::from(b'/'));
        let rec = if loc.sec == "units" {
            member(get(Some(c), "units"), &parts[2])
        } else {
            member(
                get(get(Some(c), loc.sec), &parts[2].to_utf8_lossy()),
                &parts[3],
            )
        };
        match groups.get(2).cloned().flatten() {
            None => true,
            Some(field) => rec.is_some_and(|r| resolve_field_path(r, &field)),
        }
    };
    let list_name = if reviewer {
        "issues"
    } else {
        "blocking_issues"
    };
    for (i, issue) in list(get(Some(review), list_name)).iter().enumerate() {
        if matches!(issue, JsValue::Null) {
            return Err(env("Cannot read properties of null"));
        }
        let iv = Some(issue);
        let issue_id = get(iv, "id");
        let fields: &[&str] = if reviewer {
            &["basis_refs"]
        } else {
            &["basis_refs", "conflict_refs", "code_refs"]
        };
        for field in fields {
            for (j, reference) in list(get(iv, field)).iter().enumerate() {
                let at = m!("/", list_name, "/", i, "/", *field, "/", j);
                let ok = if *field == "code_refs" {
                    let r = tostr(Some(reference));
                    match captures(&line_re, &r) {
                        Some(g) => {
                            source_ok(&g[1].clone().unwrap_or_default(), num(&g[2]), num(&g[3]))?
                        }
                        None => false,
                    }
                } else {
                    let JsValue::String(r) = reference else {
                        return Err(env("ref.startsWith is not a function"));
                    };
                    if starts_with(r, &js("contract:")) {
                        contract_ok(r)
                    } else if starts_with(r, &js("source:")) {
                        match captures(&line_re, &JsString(r.0[7..].to_vec())) {
                            Some(g) => source_ok(
                                &g[1].clone().unwrap_or_default(),
                                num(&g[2]),
                                num(&g[3]),
                            )?,
                            None => false,
                        }
                    } else if starts_with(r, &js("decision:")) {
                        decisions.contains(&JsString(r.0[9..].to_vec()))
                    } else {
                        false
                    }
                };
                if !ok {
                    out.push(d(
                        "REFS_UNRESOLVED",
                        at,
                        m!(
                            tostr(Some(reference)),
                            " does not resolve in the reviewed revision"
                        ),
                        issue_id,
                    ));
                }
            }
        }
        let Some(diff) = &o.diff else { continue };
        let revision_ref = get(iv, "revision_ref");
        let origin_counts = is(get(iv, "origin"), "REVISION_REGRESSION")
            || is(get(iv, "origin"), "NEWLY_EXPOSED_BY_REVISION");
        if reviewer || is(revision_ref, "") || !origin_counts {
            continue;
        }
        let shown = tostr(revision_ref);
        let groups = captures(&contract_re, &shown);
        let hit = groups.as_ref().is_some_and(|g| {
            let id = g[1].clone().unwrap_or_default();
            let field = g[2].clone().unwrap_or_default();
            list(Some(diff)).iter().any(|x| {
                let path = tostr(get(Some(x), "path"));
                text(get(Some(x), "id")) == Some(&id)
                    && (path.is_empty()
                        || field.is_empty()
                        || field == path
                        || starts_with(&field, &m!(path, "/"))
                        || starts_with(&path, &m!(field, "/")))
            })
        });
        if !hit {
            out.push(d(
                "REFS_REVISION_NOT_IN_DIFF",
                m!("/blocking_issues/", i, "/revision_ref"),
                m!(shown, " is not a record or field changed in the round diff"),
                issue_id,
            ));
        }
    }
    Ok(out)
}
