//! The structural rules that only version-2 contracts have (change operations, change_refs of decisions,
//! unit ownership of DELEGATED decisions, behavior/test connectivity) and the version transition rule.

use super::*;

const DELETE_DENIED: &str = "file deletion is outside the permission of every editing role, whatever the path kind or the feature scope; the user must decide who deletes the file, when and how it is verified. Leave the deletion out of implementation changes, record the agreed plan as a user decision with a MANUAL acceptance record, and report it as not yet performed until the user has done it";

/// The version transition rule: whether a candidate must be version 2 follows from the stored contract
/// (Null when there is none), never from the candidate's own schema_version.
pub(super) fn version_diags(before: &JsValue, c: &JsValue) -> Option<Diag> {
    if is_version(c, 2.0) {
        return None;
    }
    let reason = if matches!(before, JsValue::Null) {
        "a feature without a stored contract starts with version 2"
    } else if is_version(before, 2.0) {
        "the stored contract is version 2 and cannot go back"
    } else if is(get(Some(before), "stage"), "DESIGN") && is(get(Some(c), "stage"), "IMPL") {
        "the first IMPL contract of a feature uses version 2, whatever version its design was accepted in"
    } else {
        return None;
    };
    Some(d(
        "CONTRACT_VERSION_REQUIRED",
        js("/schema_version"),
        m!("schema_version 2 is required: ", reason),
        None,
    ))
}

fn units_at(units: &[JsValue], indexes: &[usize]) -> Vec<JsString> {
    indexes.iter().map(|&ui| id_of(&units[ui])).collect()
}

/// Structural rules of a shape-valid version-2 IMPL contract. `found` holds the relation diagnostics: a change
/// whose path they reject gets no operation diagnostic.
pub(super) fn structure_diags(
    c: &JsValue,
    o: &CheckOpts,
    journal: &[JsValue],
    found: &[Diag],
) -> Result<Vec<Diag>, Failure> {
    let units = list(get(Some(c), "units"));
    let imp_owners = owners(units, "implementation_refs");
    let mut out = operation_diags(c, o, units, &imp_owners, found)?;
    out.extend(decision_diags(c, units, &imp_owners, journal));
    out.extend(coverage::coverage_diags(c, journal));
    Ok(out)
}

fn operation_diags(
    c: &JsValue,
    o: &CheckOpts,
    units: &[JsValue],
    imp_owners: &HashMap<JsString, Vec<usize>>,
    found: &[Diag],
) -> Result<Vec<Diag>, Failure> {
    let base = Files::new(
        &o.worktree,
        o.operations_tree
            .clone()
            .or_else(|| o.baseline_tree.clone()),
    )?;
    let owners_of = |p: &JsValue| imp_owners.get(&id_of(p)).map_or(&[][..], Vec::as_slice);
    let order = |p: &JsValue| owners_of(p).first().copied().unwrap_or(usize::MAX);
    let mut changes = Vec::new();
    for (i, p) in section_records(c, "implementation", Some("points"))
        .iter()
        .enumerate()
    {
        for (j, ch) in list(get(Some(p), "changes")).iter().enumerate() {
            let at = m!("/implementation/points/", i, "/changes/", j);
            let path_pointer = m!(at, "/path");
            if !found.iter().any(|x| x.pointer == path_pointer) {
                changes.push((p, ch, at));
            }
        }
    }
    let mut out = Vec::new();
    for (p, ch, at) in &changes {
        let path = tostr(get(Some(ch), "path"));
        let operation = get(Some(ch), "operation");
        let mut reject = |rule: &'static str, message: JsString| {
            out.push(Diag {
                path: Some(path.clone()),
                units: units_at(units, owners_of(p)),
                ..d(rule, m!(at, "/operation"), message, get(Some(p), "id"))
            });
        };
        if is(operation, "DELETE") {
            reject("CHANGE_DELETE_DENIED", m!(path, ": ", DELETE_DENIED));
            continue;
        }
        if is(get(Some(ch), "kind"), "NEW_FILE_ROOT") {
            if !is(operation, "CREATE") {
                reject(
                    "CHANGE_OPERATION_KIND",
                    m!(
                        "NEW_FILE_ROOT ",
                        path,
                        " accepts only CREATE, got ",
                        tostr(operation)
                    ),
                );
            }
            continue;
        }
        let entry = base.entry(&path.to_utf8_lossy())?;
        if is(operation, "CREATE") {
            if entry != TreeEntry::Absent {
                reject(
                    "CHANGE_OPERATION_MISMATCH",
                    m!("CREATE needs an absent path, but ", path, " already exists"),
                );
            }
            continue;
        }
        let created = changes.iter().any(|(q, other, _)| {
            is(get(Some(other), "operation"), "CREATE")
                && order(q) <= order(p)
                && change_covers(other, &path)
        });
        if entry != TreeEntry::File && !created {
            let state = if entry == TreeEntry::Absent {
                " is absent or ignored by git"
            } else {
                " is not a file"
            };
            reject(
                "CHANGE_OPERATION_MISMATCH",
                m!(
                    "MODIFY needs an existing file, but ",
                    path,
                    state,
                    " and no CREATE of the same or an earlier unit covers it"
                ),
            );
        }
    }
    Ok(out)
}

/// Whether the latest user decision of a WORKER_GAP key that `dec` resolves approves `path` for one of `units`.
fn gap_approves(dec: &JsValue, units: &[JsString], path: &JsString, journal: &[JsValue]) -> bool {
    list(get(Some(dec), "resolved_gap_refs"))
        .iter()
        .filter_map(|key| {
            journal.iter().rev().find(|j| {
                let link = get(Some(j), "link");
                is(get(Some(j), "type"), "USER_DECISION")
                    && is(get(link, "kind"), "WORKER_GAP")
                    && get(link, "key") == Some(key)
            })
        })
        .flat_map(|j| list(get(Some(j), "scope_extension")))
        .filter(|entry| units.contains(&tostr(get(Some(entry), "unit"))))
        .flat_map(|entry| list(get(Some(entry), "paths")))
        .any(|p| tostr(Some(p)) == *path)
}

fn decision_diags(
    c: &JsValue,
    units: &[JsValue],
    imp_owners: &HashMap<JsString, Vec<usize>>,
    journal: &[JsValue],
) -> Vec<Diag> {
    let points = section_records(c, "implementation", Some("points"));
    let owning = |imp: &JsString| {
        imp_owners
            .get(imp)
            .map_or_else(Vec::new, |ix| units_at(units, ix))
    };
    let mut out = Vec::new();
    for (i, dec) in section_records(c, "approach", Some("decisions"))
        .iter()
        .enumerate()
    {
        let dv = Some(dec);
        let did = get(dv, "id");
        let at = m!("/approach/decisions/", i);
        let refs: Vec<JsString> = list(get(dv, "implementation_refs"))
            .iter()
            .map(|id| tostr(Some(id)))
            .collect();
        if is(get(dv, "mode"), "DELEGATED") {
            let direct: HashSet<usize> = refs
                .iter()
                .filter_map(|imp| imp_owners.get(imp))
                .flatten()
                .copied()
                .collect();
            let mut direct: Vec<usize> = direct.into_iter().collect();
            direct.sort_unstable();
            let direct = units_at(units, &direct);
            if has(dv, "change_refs") {
                out.push(Diag {
                    units: direct.clone(),
                    ..d(
                        "DECISION_CHANGE_REF_MODE",
                        m!(at, "/change_refs"),
                        js("a DELEGATED decision requires no file change and must not carry change_refs"),
                        did,
                    )
                });
            }
            if direct.len() > 1 {
                out.push(Diag {
                    units: direct,
                    ..d(
                        "DECISION_DELEGATED_MULTI_UNIT",
                        m!(at, "/implementation_refs"),
                        js("a DELEGATED decision covers implementation points of one unit; split it per owning unit and keep in each only what that unit may express freely (local expression belongs to the worker of every unit without a decision)"),
                        did,
                    )
                });
            }
            continue;
        }
        for (j, change) in list(get(dv, "change_refs")).iter().enumerate() {
            let imp = tostr(get(Some(change), "implementation_ref"));
            let path = tostr(get(Some(change), "path"));
            let related = owning(&imp);
            let at = m!(at, "/change_refs/", j);
            let (rule, field, message) = if !refs.contains(&imp) {
                (
                    "DECISION_CHANGE_REF_UNLINKED",
                    "/implementation_ref",
                    m!(imp, " is not one of this decision's implementation_refs"),
                )
            } else if !(canonical_path(&path, false)
                && (points
                    .iter()
                    .filter(|p| id_of(p) == imp)
                    .flat_map(|p| list(get(Some(p), "changes")))
                    .any(|ch| change_covers(ch, &path))
                    || gap_approves(dec, &related, &path, journal)))
            {
                (
                    "DECISION_CHANGE_REF_OUT_OF_SCOPE",
                    "/path",
                    m!(
                        path,
                        " is not covered by the changes of ",
                        imp,
                        "; reference the implementation point that changes this file, or add the file to the changes of ",
                        imp
                    ),
                )
            } else {
                continue;
            };
            out.push(Diag {
                path: Some(path),
                units: related,
                ..d(rule, m!(at, field), message, did)
            });
        }
    }
    out
}
