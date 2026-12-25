//! The diff command: record changes between two contracts and between two closures.

use super::*;

/// One diff entry; `id` is Some(None) for a record whose id is undefined, None for a section-level entry.
pub(super) struct Change {
    pub(super) id: Option<Option<JsValue>>,
    pub(super) path: JsString,
    pub(super) op: &'static str,
}

pub(super) fn record_key(r: &JsValue) -> Result<Option<JsValue>, Failure> {
    match r {
        JsValue::Null => Err(env("Cannot read properties of null (reading 'id')")),
        _ => Ok(get(Some(r), "id").cloned()),
    }
}

/// SameValueZero of two ids as Map keys (objects never match another value).
pub(super) fn same_key(a: &Option<JsValue>, b: &Option<JsValue>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(JsValue::Object(_) | JsValue::Array(_)), _)
        | (_, Some(JsValue::Object(_) | JsValue::Array(_))) => false,
        (Some(x), Some(y)) => canonical(x) == canonical(y),
        _ => false,
    }
}

pub(super) fn own_keys(r: &JsValue) -> Vec<JsString> {
    match r {
        JsValue::Object(o) => o.iter().map(|(k, _)| k.clone()).collect(),
        _ => Vec::new(),
    }
}

/// diffRecordArrays: REMOVE/MODIFY in before order, ADD in after order.
pub(super) fn diff_record_arrays(
    before: &[JsValue],
    after: &[JsValue],
    out: &mut Vec<Change>,
) -> Result<(), Failure> {
    let after_keys: Vec<Option<JsValue>> =
        after.iter().map(record_key).collect::<Result<_, _>>()?;
    let before_keys: Vec<Option<JsValue>> =
        before.iter().map(record_key).collect::<Result<_, _>>()?;
    for (r, key) in before.iter().zip(&before_keys) {
        let Some(pos) = after_keys.iter().rposition(|k| same_key(k, key)) else {
            out.push(Change {
                id: Some(key.clone()),
                path: js(""),
                op: "REMOVE",
            });
            continue;
        };
        let other = &after[pos];
        let mut fields = own_keys(r);
        for k in own_keys(other) {
            if !fields.contains(&k) {
                fields.push(k);
            }
        }
        fields.sort();
        for f in fields {
            let (x, y) = (member(Some(r), &f), member(Some(other), &f));
            let changed = x.is_some() != y.is_some()
                || x.is_some_and(|x| y.is_some_and(|y| canonical(x) != canonical(y)));
            if changed {
                out.push(Change {
                    id: Some(key.clone()),
                    path: m!("/", pointer_escape(&f)),
                    op: "MODIFY",
                });
            }
        }
    }
    for key in &after_keys {
        if !before_keys.iter().any(|k| same_key(k, key)) {
            out.push(Change {
                id: Some(key.clone()),
                path: js(""),
                op: "ADD",
            });
        }
    }
    Ok(())
}

pub(super) fn require_has_target(v: &JsValue) -> Result<(), Failure> {
    match v {
        JsValue::Null => Err(env("Cannot convert undefined or null to object")),
        _ => Ok(()),
    }
}

pub(super) fn section_records<'a>(x: &'a JsValue, sec: &str, arr: Option<&str>) -> &'a [JsValue] {
    let v = get(Some(x), sec);
    list(match arr {
        Some(a) => get(v, a),
        None => v,
    })
}

/// diffContracts: root fields, section presence and per-record field changes.
pub(super) fn diff_contracts(a: &JsValue, b: &JsValue) -> Result<Vec<Change>, Failure> {
    require_has_target(a)?;
    require_has_target(b)?;
    let mut out = Vec::new();
    let presence = |out: &mut Vec<Change>, k: &str| {
        let (x, y) = (get(Some(a), k), get(Some(b), k));
        if x.is_some() != y.is_some() {
            out.push(Change {
                id: None,
                path: m!("/", k),
                op: if x.is_some() { "REMOVE" } else { "ADD" },
            });
            false
        } else {
            x.is_some()
        }
    };
    for k in ["schema_version", "feature_id", "stage"] {
        if presence(&mut out, k) && canon_opt(get(Some(a), k)) != canon_opt(get(Some(b), k)) {
            out.push(Change {
                id: None,
                path: m!("/", k),
                op: "MODIFY",
            });
        }
    }
    for (sec, arrays) in DIFF_SECTIONS {
        presence(&mut out, sec);
        if arrays.is_empty() {
            diff_record_arrays(
                section_records(a, sec, None),
                section_records(b, sec, None),
                &mut out,
            )?;
        }
        for arr in arrays {
            diff_record_arrays(
                section_records(a, sec, Some(arr)),
                section_records(b, sec, Some(arr)),
                &mut out,
            )?;
        }
    }
    Ok(out)
}

/// canon() of diff entries; an undefined id prints as `undefined` like the JS template.
pub(super) fn changes_canon(changes: &[Change]) -> JsString {
    let mut out = js("[");
    for (i, c) in changes.iter().enumerate() {
        if i > 0 {
            out.push_str(",");
        }
        out.push_str("{");
        if let Some(id) = &c.id {
            out.push_str("\"id\":");
            match id {
                Some(v) => out.push_js(&canonical(v)),
                None => out.push_str("undefined"),
            }
            out.push_str(",");
        }
        out.push_str("\"op\":\"");
        out.push_str(c.op);
        out.push_str("\",\"path\":");
        out.push_js(&quoted(&c.path));
        out.push_str("}");
    }
    out.push_str("]");
    out
}

pub(super) fn diff_closures(a: &JsValue, b: &JsValue) -> Result<JsString, Failure> {
    let la = get(Some(a), "local");
    let lb = get(Some(b), "local");
    let unit = |l: Option<&JsValue>| vec![get(l, "unit").cloned().unwrap_or(JsValue::Null)];
    let mut local = Vec::new();
    diff_record_arrays(&unit(la), &unit(lb), &mut local)?;
    diff_record_arrays(
        list(get(la, "records")),
        list(get(lb, "records")),
        &mut local,
    )?;
    diff_record_arrays(
        list(get(la, "decisions")),
        list(get(lb, "decisions")),
        &mut local,
    )?;
    let ga = get(Some(a), "global");
    let gb = get(Some(b), "global");
    let mut keys: Vec<JsString> = own_keys(ga.unwrap_or(&JsValue::Null));
    for k in own_keys(gb.unwrap_or(&JsValue::Null)) {
        if !keys.contains(&k) {
            keys.push(k);
        }
    }
    keys.sort();
    keys.retain(|k| canon_opt(member(ga, k)) != canon_opt(member(gb, k)));
    let global = canonical(&JsValue::Array(
        keys.into_iter().map(JsValue::String).collect(),
    ));
    Ok(m!(
        "{\"global\":",
        global,
        ",\"local\":",
        changes_canon(&local),
        "}"
    ))
}
