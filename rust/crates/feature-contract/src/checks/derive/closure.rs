//! Unit closure of the derived inputs: the records a unit reaches, their origins, the decisions bound
//! to it, and the worker payload and evidence candidates built from that closure.

use super::*;

pub(super) fn require_impl(c: &JsValue, sc: &Schema) -> Result<(), Failure> {
    let diags = shape_diags(c, "IMPL", sc);
    if diags.is_empty() {
        Ok(())
    } else {
        Err(Failure::Rejected(diags))
    }
}

fn unit_of<'a>(c: &'a JsValue, id: &JsString) -> Result<&'a JsValue, Failure> {
    list(get(Some(c), "units"))
        .iter()
        .find(|u| text(get(Some(u), "id")) == Some(id))
        .ok_or_else(|| {
            Failure::Rejected(vec![d(
                "ID_DANGLING_REF",
                js("/units"),
                m!("unit ", id, " does not exist"),
                None,
            )])
        })
}

/// contractRecordsById: every non-unit record by id; a later record with the same id wins.
fn records_by_id(c: &JsValue) -> HashMap<JsString, &JsValue> {
    let mut by_id = HashMap::new();
    for (sec, arr) in RECORD_SECTIONS
        .iter()
        .copied()
        .chain([("approach", "decisions")])
    {
        for r in section_records(c, sec, Some(arr)) {
            by_id.insert(id_of(r), r);
        }
    }
    by_id
}

/// The closure traversal: the unit's IMP, TST, dependency_refs and DECs over its IMPs, followed breadth-first
/// through every reference, plus the amendments that supersede or add a REQ of the closure. Each reached
/// record maps to the record (or the unit) it was first reached from.
fn closure_origins(c: &JsValue, u: &JsValue) -> HashMap<JsString, JsString> {
    let by_id = records_by_id(c);
    let own = ids_of(std::iter::once(u), "implementation_refs");
    let mut queue: VecDeque<(JsString, JsString)> =
        ["implementation_refs", "test_refs", "dependency_refs"]
            .iter()
            .flat_map(|f| list(get(Some(u), f)))
            .map(|v| (tostr(Some(v)), id_of(u)))
            .collect();
    for dec in section_records(c, "approach", Some("decisions")) {
        let covered = list(get(Some(dec), "implementation_refs"))
            .iter()
            .map(|id| tostr(Some(id)))
            .find(|id| own.contains(id));
        queue.extend(covered.map(|imp| (id_of(dec), imp)));
    }
    let mut origins: HashMap<JsString, JsString> = HashMap::new();
    while let Some((id, from)) = queue.pop_front() {
        if !origins.contains_key(&id)
            && let Some(r) = by_id.get(&id)
        {
            queue.extend(refs_of(r).into_iter().map(|(_, x)| (x, id.clone())));
            origins.insert(id, from);
        }
        if queue.is_empty() {
            for a in section_records(c, "request", Some("amendments")) {
                let touched = ["supersedes", "adds"]
                    .iter()
                    .flat_map(|f| list(get(Some(a), f)))
                    .map(|r| tostr(Some(r)))
                    .find(|r| origins.contains_key(r));
                if !origins.contains_key(&id_of(a)) {
                    queue.extend(touched.map(|req| (id_of(a), req)));
                }
            }
        }
    }
    origins
}

/// closureIds: the records of the closure traversal.
fn closure_ids(c: &JsValue, u: &JsValue) -> HashSet<JsString> {
    closure_origins(c, u).into_keys().collect()
}

/// decision-spread: per decision the units that own one of its IMPs (direct), the other units whose closure
/// holds it with one reference path (transitive), and the IMPs of other units it links to each direct unit.
pub(super) fn decision_spread(c: &JsValue) -> JsValue {
    let units = list(get(Some(c), "units"));
    let closures: Vec<HashMap<JsString, JsString>> =
        units.iter().map(|u| closure_origins(c, u)).collect();
    let spread_of = |dec: &JsValue| {
        let did = id_of(dec);
        let refs: Vec<JsString> = list(get(Some(dec), "implementation_refs"))
            .iter()
            .map(|id| tostr(Some(id)))
            .collect();
        let (mut direct, mut transitive, mut linked) = (Vec::new(), Vec::new(), Vec::new());
        for (u, origins) in units.iter().zip(&closures) {
            let uid = id_of(u);
            let own = ids_of(std::iter::once(u), "implementation_refs");
            if refs.iter().any(|r| own.contains(r)) {
                let foreign: Vec<JsString> =
                    refs.iter().filter(|r| !own.contains(r)).cloned().collect();
                if !foreign.is_empty() {
                    linked.push(obj(vec![
                        ("unit", JsValue::String(uid.clone())),
                        ("ids", strings(foreign)),
                    ]));
                }
                direct.push(uid);
            } else if origins.contains_key(&did) {
                let mut path = vec![did.clone()];
                while let Some(from) = path.last().and_then(|id| origins.get(id)) {
                    path.push(from.clone());
                }
                path.reverse();
                transitive.push(obj(vec![
                    ("unit", JsValue::String(uid)),
                    ("path", strings(path)),
                ]));
            }
        }
        obj(vec![
            ("id", JsValue::String(did)),
            ("mode", JsValue::String(tostr(get(Some(dec), "mode")))),
            ("direct_units", strings(direct)),
            ("transitive_units", JsValue::Array(transitive)),
            ("linked_points", JsValue::Array(linked)),
        ])
    };
    let decisions = section_records(c, "approach", Some("decisions"));
    obj(vec![(
        "decisions",
        JsValue::Array(decisions.iter().map(spread_of).collect()),
    )])
}

/// closureRecords: closure records in contract order with the section array each comes from.
fn closure_records<'a>(
    c: &'a JsValue,
    ids: &HashSet<JsString>,
) -> Vec<(&'static str, &'static str, &'a JsValue)> {
    let mut out = Vec::new();
    for (sec, arr) in RECORD_SECTIONS
        .iter()
        .copied()
        .chain([("approach", "decisions")])
    {
        for r in section_records(c, sec, Some(arr)) {
            if ids.contains(&id_of(r)) {
                out.push((sec, arr, r));
            }
        }
    }
    out
}

pub(super) fn link_kind(j: &JsValue) -> Option<&JsValue> {
    get(get(Some(j), "link"), "kind")
}

pub(super) fn is_user_decision(j: &JsValue) -> bool {
    is(get(Some(j), "type"), "USER_DECISION")
}

/// boundDecisionIds: UDs the closure references, `<unit>#` WORKER_GAP answers and gap answers of closure DEC resolved_gap_refs.
fn bound_decision_ids(
    u: &JsValue,
    records: &[(&str, &str, &JsValue)],
    journal: &[JsValue],
) -> HashSet<JsString> {
    let refs: HashSet<JsString> = records
        .iter()
        .flat_map(|(_, _, r)| refs_of(r))
        .map(|(_, x)| x)
        .filter(|x| starts_with(x, &js("UD-")))
        .collect();
    let gap_keys = ids_of(records.iter().map(|(_, _, r)| *r), "resolved_gap_refs");
    let unit_prefix = m!(tostr(get(Some(u), "id")), "#");
    journal
        .iter()
        .filter(|j| {
            let key = text(get(get(Some(j), "link"), "key"));
            is_user_decision(j)
                && (refs.contains(&id_of(j))
                    || (is(link_kind(j), "WORKER_GAP")
                        && key.is_some_and(|k| starts_with(k, &unit_prefix)))
                    || (GAP_LINKS.iter().any(|k| is(link_kind(j), k))
                        && key.is_some_and(|k| gap_keys.contains(k))))
        })
        .map(id_of)
        .collect()
}

pub(super) struct Closure<'a> {
    unit: &'a JsValue,
    records: Vec<(&'static str, &'static str, &'a JsValue)>,
    decisions: Vec<&'a JsValue>,
    unbound: Vec<&'a JsValue>,
}

fn bound_closure<'a>(c: &'a JsValue, u: &'a JsValue, journal: &'a [JsValue]) -> Closure<'a> {
    let records = closure_records(c, &closure_ids(c, u));
    let mut decisions = Vec::new();
    if journal.iter().any(is_user_decision) {
        let bound = bound_decision_ids(u, &records, journal);
        decisions.extend(
            journal
                .iter()
                .filter(|j| is_user_decision(j) && bound.contains(&id_of(j))),
        );
    }
    Closure {
        unit: u,
        records,
        decisions,
        unbound: vec![],
    }
}

fn unbound_decisions<'a>(
    journal: &'a [JsValue],
    bound_anywhere: &HashSet<JsString>,
) -> Vec<&'a JsValue> {
    journal
        .iter()
        .filter(|j| {
            is_user_decision(j)
                && !bound_anywhere.contains(&id_of(j))
                && !GAP_LINKS.iter().any(|k| is(link_kind(j), k))
        })
        .collect()
}

pub(super) fn unit_closure<'a>(
    c: &'a JsValue,
    unit_id: &JsString,
    journal: &'a [JsValue],
) -> Result<Closure<'a>, Failure> {
    let u = unit_of(c, unit_id)?;
    let mut cl = bound_closure(c, u, journal);
    // No unbound decisions can exist in a journal containing only dispositions.
    if journal.iter().any(is_user_decision) {
        let bound_anywhere = list(get(Some(c), "units"))
            .iter()
            .flat_map(|x| bound_decision_ids(x, &closure_records(c, &closure_ids(c, x)), journal))
            .collect();
        cl.unbound = unbound_decisions(journal, &bound_anywhere);
    }
    Ok(cl)
}

/// Inspect an immutable group of checkpoints. The spec bytes come from exactly
/// the same jq -Sc projection (including its final LF) as unit_spec_hash.
/// The ordered list must agree with the contract before any result is exposed.
pub(super) fn checkpoint_hashes(
    c: &JsValue,
    journal: &[JsValue],
    conventions: JsValue,
    specs: &[u8],
) -> Result<JsValue, Failure> {
    let units = list(get(Some(c), "units"));
    let lines = specs.split_inclusive(|b| *b == b'\n');
    let mut ids = HashSet::new();
    let mut local = Vec::with_capacity(units.len());
    let mut bound = HashSet::new();
    for (unit, line) in units.iter().zip(lines) {
        let spec = parse_strict(line, &crate::CONTRACT_JSON_RULES)
            .map_err(|_| env("malformed checkpoint spec"))?;
        let id = id_of(unit);
        if !line.ends_with(b"\n") || id_of(&spec) != id || !ids.insert(id.clone()) {
            return Err(env("invalid checkpoint order"));
        }
        let cl = bound_closure(c, unit, journal);
        bound.extend(cl.decisions.iter().map(|j| id_of(j)));
        let bytes = canonical(&closure_local(&cl)).to_utf8_lossy();
        local.push(obj(vec![
            ("id", JsValue::String(id)),
            ("spec", JsValue::String(js(&sha256_hex(line)))),
            ("local", JsValue::String(js(&sha256_hex(bytes.as_bytes())))),
        ]));
    }
    if specs.iter().filter(|b| **b == b'\n').count() != units.len() || !specs.ends_with(b"\n") {
        return Err(env("wrong checkpoint spec count"));
    }
    let unbound = unbound_decisions(journal, &bound);
    let bytes = canonical(&global_fields(&unbound, conventions)).to_utf8_lossy();
    Ok(obj(vec![
        ("global", JsValue::String(js(&sha256_hex(bytes.as_bytes())))),
        ("units", JsValue::Array(local)),
    ]))
}

pub(super) fn closure_local(cl: &Closure) -> JsValue {
    obj(vec![
        ("unit", cl.unit.clone()),
        (
            "records",
            JsValue::Array(cl.records.iter().map(|(_, _, r)| (*r).clone()).collect()),
        ),
        (
            "decisions",
            JsValue::Array(cl.decisions.iter().map(|j| (*j).clone()).collect()),
        ),
    ])
}

pub(super) fn closure_global(cl: &Closure, conventions: JsValue) -> JsValue {
    global_fields(&cl.unbound, conventions)
}

fn global_fields(unbound: &[&JsValue], conventions: JsValue) -> JsValue {
    obj(vec![
        ("conventions", conventions),
        (
            "unbound_decisions",
            JsValue::Array(unbound.iter().map(|j| (*j).clone()).collect()),
        ),
        ("versions", versions()),
    ])
}

/// workerUnitPayload: the unit closure split into own IMP/DEC and read-only dependencies, as TOON.
pub(super) fn worker_unit_payload(
    c: &JsValue,
    unit_id: &JsString,
    journal: &[JsValue],
) -> Result<Vec<u8>, Failure> {
    let cl = unit_closure(c, unit_id, journal)?;
    let own_imps = ids_of(std::iter::once(cl.unit), "implementation_refs");
    let own_dec = |r: &JsValue| {
        list(get(Some(r), "implementation_refs"))
            .iter()
            .any(|id| own_imps.contains(&tostr(Some(id))))
    };
    let pick = |sec: &str, arr: &str, keep: &dyn Fn(&JsValue) -> bool| {
        JsValue::Array(
            cl.records
                .iter()
                .filter(|(s, a, r)| *s == sec && *a == arr && keep(r))
                .map(|(_, _, r)| (*r).clone())
                .collect(),
        )
    };
    let all = |_: &JsValue| true;
    let own_imp = |r: &JsValue| own_imps.contains(&id_of(r));
    let shown: Vec<JsValue> = journal
        .iter()
        .filter(|j| {
            cl.decisions
                .iter()
                .chain(&cl.unbound)
                .any(|x| std::ptr::eq(*x, *j))
        })
        .cloned()
        .collect();
    let payload = obj(vec![
        ("unit", cl.unit.clone()),
        (
            "request",
            obj(vec![
                ("sources", pick("request", "sources", &all)),
                ("requirements", pick("request", "requirements", &all)),
                ("amendments", pick("request", "amendments", &all)),
            ]),
        ),
        (
            "design",
            obj(vec![
                ("contracts", pick("design", "contracts", &all)),
                ("acceptance", pick("design", "acceptance", &all)),
            ]),
        ),
        (
            "implementation",
            obj(vec![
                ("points", pick("implementation", "points", &own_imp)),
                ("tests", pick("implementation", "tests", &all)),
            ]),
        ),
        (
            "approach",
            obj(vec![("decisions", pick("approach", "decisions", &own_dec))]),
        ),
        (
            "dependencies",
            obj(vec![
                ("points", pick("implementation", "points", &|r| !own_imp(r))),
                ("decisions", pick("approach", "decisions", &|r| !own_dec(r))),
            ]),
        ),
        ("user_decisions", JsValue::Array(shown)),
    ]);
    let mut out = encode_toon(&payload)?;
    out.push(b'\n');
    Ok(out)
}

pub(super) fn evidence_candidates(
    c: &JsValue,
    unit_id: Option<&JsString>,
) -> Result<JsValue, Failure> {
    let decs: Vec<&JsValue> = match unit_id {
        None => section_records(c, "approach", Some("decisions"))
            .iter()
            .collect(),
        Some(id) => closure_records(c, &closure_ids(c, unit_of(c, id)?))
            .into_iter()
            .map(|(_, _, r)| r)
            .filter(|r| starts_with(&id_of(r), &js("DEC-")))
            .collect(),
    };
    let mut out = Vec::new();
    for dec in decs {
        for e in list(get(Some(dec), "evidence")) {
            let mut o = JsObject::new();
            for k in ["path", "start_line", "end_line"] {
                copy_key(&mut o, e, k);
            }
            o.insert(
                js("label"),
                JsValue::String(m!(id_of(dec), " ", tostr(get(Some(e), "kind")))),
            );
            out.push(JsValue::Object(o));
        }
    }
    Ok(JsValue::Array(out))
}
