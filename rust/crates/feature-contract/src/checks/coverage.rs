//! Version-2 trace connectivity, not proof that prose, code or assertions have matching semantics.
//! Existing implementation evidence is checked for files/lines by relation_diags and for meaning by
//! the independent validator/reviewer. No test obligation is added for internal INVARIANT records.

use super::*;

pub(super) fn coverage_diags(c: &JsValue, journal: &[JsValue]) -> Vec<Diag> {
    let contracts = section_records(c, "design", Some("contracts"));
    let acceptance = section_records(c, "design", Some("acceptance"));
    let points = section_records(c, "implementation", Some("points"));
    let tests = section_records(c, "implementation", Some("tests"));
    let implemented = ids_of(points.iter(), "design_refs");
    let invariants: HashSet<JsString> = contracts
        .iter()
        .filter(|x| is(get(Some(x), "kind"), "INVARIANT"))
        .map(id_of)
        .collect();
    let mut out = Vec::new();
    let mut existing_only = HashSet::new();
    for (i, contract) in contracts.iter().enumerate() {
        let id = id_of(contract);
        // A dependency is context, not an implementation owner. An already implemented behavior
        // need not acquire a fictional edit: require a FACT citation rather than a precedent.
        let existing = list(get(Some(contract), "evidence"))
            .iter()
            .any(|e| is(get(Some(e), "kind"), "FACT"));
        // An unchanged behavior may already have an adequate automated test. A test must
        // belong to a unit and reference an IMP, but we must not invent a product edit solely
        // to attach the existing behavior. If any IMP actually realizes this DES, normal
        // AC-to-IMP connectivity remains mandatory even in the presence of FACT evidence.
        if existing && !implemented.contains(&id) {
            existing_only.insert(id.clone());
        }
        let user_action = get(Some(contract), "user_action_ref");
        let action_acs: Vec<&JsValue> = acceptance
            .iter()
            .filter(|ac| ids_of(std::iter::once(*ac), "design_refs").contains(&id))
            .collect();
        let manual_action = !action_acs.is_empty()
            && action_acs
                .iter()
                .all(|ac| is(get(Some(ac), "mode"), "MANUAL"));
        if user_action.is_some() && !manual_action {
            out.push(d(
                "TRACE_DES_USER_ACTION_ACCEPTANCE",
                m!("/design/contracts/", i, "/user_action_ref"),
                js("user-owned execution requires at least one acceptance criterion, all MANUAL; it is not completed by agent implementation or automated tests"),
                get(Some(contract), "id"),
            ));
        }
        // The journal reader validates answered decisions; refs_of checks the exact link and
        // design scope. Its applicability to this action remains an independent semantic check.
        let user_owned = manual_action
            && user_action.is_some()
            && journal.iter().any(|decision| {
                is(get(Some(decision), "type"), "USER_DECISION")
                    && is(get(Some(decision), "scope"), "design")
                    && get(Some(decision), "id") == user_action
            });
        if !invariants.contains(&id) && !implemented.contains(&id) && !existing && !user_owned {
            out.push(d(
                "TRACE_DES_NO_IMPLEMENTATION",
                m!("/design/contracts/", i),
                js("design behavior has no implementation point, FACT evidence of existing implementation or explicitly authorized user_action_ref; a unit dependency or MANUAL acceptance alone does not implement it"),
                get(Some(contract), "id"),
            ));
        }
    }
    for (i, ac) in acceptance.iter().enumerate() {
        if !is(get(Some(ac), "mode"), "AUTOMATED") {
            continue;
        }
        let ac_id = id_of(ac);
        let linked: Vec<&JsValue> = tests
            .iter()
            .filter(|t| ids_of(std::iter::once(*t), "acceptance_refs").contains(&ac_id))
            .collect();
        // TRACE_AC_UNTESTED already reports the absence of any test. A multi-part criterion may
        // be verified by the union of multiple tests, including tests in later units.
        if linked.is_empty() {
            continue;
        }
        let tested_imps = ids_of(linked.into_iter(), "implementation_refs");
        let tested_des = ids_of(
            points.iter().filter(|p| tested_imps.contains(&id_of(p))),
            "design_refs",
        );
        for (j, design_ref) in list(get(Some(ac), "design_refs")).iter().enumerate() {
            let des_id = tostr(Some(design_ref));
            if !invariants.contains(&des_id)
                && !existing_only.contains(&des_id)
                && !tested_des.contains(&des_id)
            {
                out.push(d(
                    "TRACE_AC_DISCONNECTED",
                    m!("/design/acceptance/", i, "/design_refs/", j),
                    m!(des_id, " is not realized by any implementation point referenced by this acceptance criterion's tests"),
                    get(Some(ac), "id"),
                ));
            }
        }
    }
    out
}
