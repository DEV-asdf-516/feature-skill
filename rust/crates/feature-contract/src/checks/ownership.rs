//! The ownership command: who may change which record of a frozen contract.

use super::*;

pub(super) struct Location {
    pub(super) sec: &'static str,
    pub(super) at: JsString,
}

/// recordLocations: id → section and pointer; a later record with the same id wins.
pub(super) fn record_locations(c: &JsValue) -> Result<Vec<(Option<JsValue>, Location)>, Failure> {
    let mut found: Vec<(Option<JsValue>, Location)> = Vec::new();
    for (sec, arrays) in DIFF_SECTIONS {
        let targets: Vec<Option<&str>> = if arrays.is_empty() {
            vec![None]
        } else {
            arrays.iter().map(|a| Some(*a)).collect()
        };
        for arr in targets {
            let v = match arr {
                Some(a) => get(get(Some(c), sec), a),
                None => get(Some(c), sec),
            };
            if let Some(JsValue::Array(items)) = v {
                for (i, r) in items.iter().enumerate() {
                    let key = record_key(r)?;
                    let at = match arr {
                        Some(a) => m!("/", sec, "/", a, "/", i),
                        None => m!("/", sec, "/", i),
                    };
                    found.retain(|(k, _)| !same_key(k, &key));
                    found.push((key, Location { sec, at }));
                }
            }
        }
    }
    Ok(found)
}

pub(super) fn locate<'a>(
    locations: &'a [(Option<JsValue>, Location)],
    key: &Option<JsValue>,
) -> Option<&'a Location> {
    locations
        .iter()
        .find(|(k, _)| same_key(k, key))
        .map(|(_, l)| l)
}

pub(super) struct Item {
    pub(super) id: Option<JsValue>,
    pub(super) sec: Option<JsString>,
    pub(super) pointer: JsString,
    pub(super) op: &'static str,
}

pub(super) fn diff_items(before: &JsValue, after: &JsValue) -> Result<Vec<Item>, Failure> {
    let loc_before = record_locations(before)?;
    let loc_after = record_locations(after)?;
    diff_contracts(before, after)?
        .into_iter()
        .map(|c| match c.id.flatten() {
            None => Ok(Item {
                id: None,
                sec: split(&c.path, u16::from(b'/')).get(1).cloned(),
                pointer: c.path,
                op: c.op,
            }),
            Some(id) => {
                let key = Some(id.clone());
                let loc = locate(&loc_after, &key)
                    .or_else(|| locate(&loc_before, &key))
                    .ok_or_else(|| env("Cannot read properties of undefined (reading 'sec')"))?;
                Ok(Item {
                    id: Some(id),
                    sec: Some(js(loc.sec)),
                    pointer: m!(loc.at, c.path),
                    op: c.op,
                })
            }
        })
        .collect()
}

pub(super) fn derived_scope(c: Option<&JsValue>) -> JsString {
    let mut set: Vec<JsString> = Vec::new();
    for p in list(get(get(c, "implementation"), "points")) {
        for ch in list(get(Some(p), "changes")) {
            let kind = tostr(get(Some(ch), "kind"));
            let mut path = tostr(get(Some(ch), "path"));
            if kind == js("NEW_FILE_ROOT") && path.0.last() == Some(&u16::from(b'/')) {
                path.0.pop();
            }
            let entry = m!(kind, ":", path);
            if !set.contains(&entry) {
                set.push(entry);
            }
        }
    }
    set.sort();
    canonical(&JsValue::Array(
        set.into_iter().map(JsValue::String).collect(),
    ))
}

pub(super) struct OwnershipOpts {
    pub(super) role: String,
    pub(super) target: String,
    pub(super) design_accepted: bool,
    pub(super) request_frozen: Option<JsValue>,
    pub(super) doc_gap_base: Option<JsValue>,
    pub(super) gap_keys: Vec<JsString>,
}

pub(super) fn request_frozen_diags(
    frozen: &JsValue,
    request: Option<&JsValue>,
    out: &mut Vec<Diag>,
) {
    for arr in ["sources", "requirements", "amendments"] {
        let now: Vec<(JsString, usize, &JsValue)> = list(get(request, arr))
            .iter()
            .enumerate()
            .map(|(i, r)| (id_of(r), i, r))
            .collect();
        for r in list(get(Some(frozen), arr)) {
            let rid = id_of(r);
            let cur = now.iter().rev().find(|(id, _, _)| *id == rid);
            if cur.is_none_or(|(_, _, cr)| canonical(cr) != canonical(r)) {
                let at = match cur {
                    Some((_, i, _)) => m!("/request/", arr, "/", *i),
                    None => m!("/request/", arr),
                };
                out.push(d(
                    "OWNERSHIP_REQUEST_FROZEN",
                    at,
                    m!("frozen ", rid, " must stay byte-identical"),
                    get(Some(r), "id"),
                ));
            }
        }
    }
    let frozen_ids: HashSet<JsString> = ["requirements", "amendments"]
        .iter()
        .flat_map(|arr| list(get(Some(frozen), arr)).iter().map(id_of))
        .collect();
    let added_by_new = ids_of(
        list(get(request, "amendments"))
            .iter()
            .filter(|a| !frozen_ids.contains(&id_of(a))),
        "adds",
    );
    for (i, q) in list(get(request, "requirements")).iter().enumerate() {
        let qid = id_of(q);
        if !frozen_ids.contains(&qid) && !added_by_new.contains(&qid) {
            out.push(d(
                "OWNERSHIP_REQUEST_FROZEN",
                m!("/request/requirements/", i),
                js("a new requirement after the request freeze must be added by a new amendment"),
                get(Some(q), "id"),
            ));
        }
    }
}

pub(super) fn ownership_diags(
    before: Option<&JsValue>,
    after: &JsValue,
    o: &OwnershipOpts,
) -> Result<Vec<Diag>, Failure> {
    let mut out = Vec::new();
    if o.role == "DESIGNER" {
        let before = before.unwrap_or(&JsValue::Null);
        let allowed: &[&str] = if o.target == "design" {
            &["design"]
        } else {
            &DOWNSTREAM
        };
        for item in diff_items(before, after)? {
            let sec = item.sec.clone().unwrap_or_else(|| js("undefined"));
            if !allowed.iter().any(|a| sec == js(a)) {
                out.push(d(
                    "OWNERSHIP_ROLE",
                    item.pointer,
                    m!("the ", o.target.clone(), " designer cannot change /", sec),
                    item.id.as_ref(),
                ));
            }
        }
        if o.target == "impl" && derived_scope(Some(before)) != derived_scope(Some(after)) {
            out.push(d(
                "OWNERSHIP_SCOPE_CHANGED",
                js("/implementation/points"),
                js("the impl designer cannot change the derived feature scope (files and new_file_roots)"),
                None,
            ));
        }
        return Ok(out);
    }
    if matches!(after, JsValue::Null) {
        return Err(env("Cannot read properties of null (reading 'stage')"));
    }
    let before_impl = is(get(before, "stage"), "IMPL");
    let after_impl = is(get(Some(after), "stage"), "IMPL");
    if before_impl && !after_impl {
        out.push(d(
            "OWNERSHIP_STAGE",
            js("/stage"),
            js("stage cannot go back from IMPL to DESIGN"),
            None,
        ));
    }
    if after_impl && !before_impl && !o.design_accepted {
        out.push(d(
            "OWNERSHIP_STAGE",
            js("/stage"),
            js("stage IMPL needs an accepted design"),
            None,
        ));
    }
    if let Some(frozen) = &o.request_frozen {
        let request = get(Some(after), "request")
            .filter(|r| !matches!(r, JsValue::Null | JsValue::Bool(false)));
        request_frozen_diags(frozen, request, &mut out);
    }
    if let Some(base) = &o.doc_gap_base {
        let loc_after = record_locations(after)?;
        for item in diff_items(base, after)? {
            let refs: Vec<JsString> = if item.op == "REMOVE" || item.sec != Some(js("approach")) {
                Vec::new()
            } else {
                let loc = locate(&loc_after, &item.id)
                    .ok_or_else(|| env("Cannot read properties of undefined (reading 'ptr')"))?;
                let index = split(&loc.at, u16::from(b'/')).get(3).and_then(index_of);
                let decision =
                    index.and_then(|i| list(get(get(Some(after), "approach"), "decisions")).get(i));
                list(get(decision, "resolved_gap_refs"))
                    .iter()
                    .map(|k| tostr(Some(k)))
                    .collect()
            };
            if !refs.iter().any(|k| o.gap_keys.contains(k)) {
                out.push(d(
                    "OWNERSHIP_DOC_GAP",
                    item.pointer,
                    js("while a DOC_GAP is open only decisions carrying a current gap key in resolved_gap_refs may be added or changed"),
                    item.id.as_ref(),
                ));
            }
        }
    }
    Ok(out)
}
