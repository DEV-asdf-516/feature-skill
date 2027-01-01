//! The check command: shape, placeholder and relation diagnostics of a contract.

use super::*;

pub(super) struct CheckOpts {
    pub(super) stage: String,
    pub(super) feature_id: JsString,
    pub(super) worktree: OsString,
    pub(super) baseline_tree: Option<String>,
    pub(super) journal: Option<OsString>,
    pub(super) request_text: JsString,
    /// The stored contract a candidate replaces, Null for a first contract; None leaves the version transition rule off.
    pub(super) before: Option<JsValue>,
    /// Base tree of change operations; None falls back to baseline_tree, then the worktree.
    pub(super) operations_tree: Option<String>,
}

pub(super) fn record_id_at(c: &JsValue, pointer: &JsString) -> Option<JsValue> {
    let parts = split(pointer, u16::from(b'/'));
    let part = |i: usize| parts.get(i).cloned().unwrap_or_else(|| js("undefined"));
    let rec = if part(1) == js("units") {
        member(member(Some(c), &js("units")), &part(2))
    } else {
        member(member(member(Some(c), &part(1)), &part(2)), &part(3))
    };
    get(rec.filter(|r| is_object(Some(r))), "id")
        .filter(|id| matches!(id, JsValue::String(_)))
        .cloned()
}

pub(super) fn placeholder_diags(v: &JsValue, at: &JsString, re: &Regex, out: &mut Vec<Diag>) {
    match v {
        JsValue::String(s) if test(re, false, &js_trim(s)) => {
            out.push(d(
                "SHAPE_PLACEHOLDER",
                at.clone(),
                m!("placeholder value ", quoted(s)),
                None,
            ));
        }
        JsValue::Array(items) => {
            for (i, x) in items.iter().enumerate() {
                placeholder_diags(x, &m!(at, "/", i), re, out);
            }
        }
        JsValue::Object(o) => {
            for (k, x) in o.iter() {
                placeholder_diags(x, &m!(at, "/", pointer_escape(k)), re, out);
            }
        }
        _ => {}
    }
}

pub(super) fn under(pointer: &JsString, section: &str) -> bool {
    *pointer == m!("/", section) || starts_with(pointer, &m!("/", section, "/"))
}

pub(super) fn shape_diags(c: &JsValue, stage: &str, sc: &Schema) -> Vec<Diag> {
    let sc = sc.for_contract(c);
    let mut content = Vec::new();
    validate(sc, c, &sc.root, &js(""), &mut content, "SHAPE_SCHEMA");
    placeholder_diags(
        c,
        &js(""),
        &regex(r"^(?:TODO|TBD|TBA|FIXME|N\/A|\.{3,}|…|<[^<>]*>)$", "i"),
        &mut content,
    );
    let mut out: Vec<Diag> = if stage == "DESIGN" {
        content
            .into_iter()
            .filter(|x| !DOWNSTREAM.iter().any(|k| under(&x.pointer, k)))
            .collect()
    } else {
        content
    };
    let cv = Some(c);
    if is_object(cv) {
        for k in DOWNSTREAM {
            if is(get(cv, "stage"), "DESIGN") && has(cv, k) {
                out.push(d(
                    "SHAPE_STAGE_KEYS",
                    m!("/", k),
                    m!("stage DESIGN must not have ", k),
                    None,
                ));
            }
            if is(get(cv, "stage"), "IMPL") && stage == "IMPL" && !has(cv, k) {
                out.push(d(
                    "SHAPE_STAGE_KEYS",
                    m!("/", k),
                    m!("stage IMPL requires ", k),
                    None,
                ));
            }
        }
        if stage == "IMPL" && !is(get(cv, "stage"), "IMPL") {
            out.push(d(
                "SHAPE_STAGE_KEYS",
                js("/stage"),
                js("IMPL check requires stage IMPL"),
                None,
            ));
        }
        let request = get(cv, "request");
        let sources = if is_object(request) {
            list(get(request, "sources"))
        } else {
            &[]
        };
        for (i, s) in sources.iter().enumerate() {
            let s = Some(s);
            if is_object(s) && has(s, "path") == has(s, "verbatim") {
                out.push(d(
                    "SHAPE_SOURCE_LOCATOR",
                    m!("/request/sources/", i),
                    js("exactly one of path or verbatim is required"),
                    None,
                ));
            }
        }
    }
    for x in &mut out {
        if x.id.is_none() {
            x.id = record_id_at(c, &x.pointer);
        }
    }
    out
}

/// refsOf: every reference field of a record with its sub-pointer.
pub(super) fn refs_of(rec: &JsValue) -> Vec<(JsString, JsString)> {
    let mut found = Vec::new();
    let r = Some(rec);
    for f in [
        "source_refs",
        "user_decision_refs",
        "user_decision_ref",
        "user_action_ref",
        "supersedes",
        "adds",
        "requirement_refs",
        "basis_refs",
        "design_refs",
        "acceptance_refs",
        "implementation_refs",
        "test_refs",
        "dependency_refs",
    ] {
        match get(r, f) {
            Some(JsValue::Array(items)) => {
                for (i, v) in items.iter().enumerate() {
                    found.push((m!("/", f, "/", i), tostr(Some(v))));
                }
            }
            Some(JsValue::String(s)) => found.push((m!("/", f), s.clone())),
            _ => {}
        }
    }
    for (bi, b) in list(get(get(r, "control_flow"), "branches"))
        .iter()
        .enumerate()
    {
        for (i, v) in list(get(Some(b), "design_refs")).iter().enumerate() {
            found.push((
                m!("/control_flow/branches/", bi, "/design_refs/", i),
                tostr(Some(v)),
            ));
        }
    }
    found
}

pub(super) fn ids_of<'a>(
    records: impl Iterator<Item = &'a JsValue>,
    field: &str,
) -> HashSet<JsString> {
    records
        .flat_map(|r| list(get(Some(r), field)).iter().map(|v| tostr(Some(v))))
        .collect()
}

pub(super) fn id_of(r: &JsValue) -> JsString {
    tostr(get(Some(r), "id"))
}

/// Indexes of the units that list each id in `field`, in unit order.
pub(super) fn owners(units: &[JsValue], field: &str) -> HashMap<JsString, Vec<usize>> {
    let mut owned: HashMap<JsString, Vec<usize>> = HashMap::new();
    for (ui, u) in units.iter().enumerate() {
        for id in list(get(Some(u), field)) {
            owned.entry(tostr(Some(id))).or_default().push(ui);
        }
    }
    owned
}

/// Whether a change covers `path`: the EXACT_FILE path itself, or a path below the NEW_FILE_ROOT.
pub(super) fn change_covers(ch: &JsValue, path: &JsString) -> bool {
    let own = tostr(get(Some(ch), "path"));
    if is(get(Some(ch), "kind"), "EXACT_FILE") {
        return own == *path;
    }
    let base = if own.0.last() == Some(&u16::from(b'/')) {
        JsString(own.0[..own.len() - 1].to_vec())
    } else {
        own
    };
    starts_with(path, &m!(base, "/"))
}

pub(super) struct Rec<'a> {
    kind: &'static str,
    rec: &'a JsValue,
    at: JsString,
    id: JsString,
}

#[allow(clippy::too_many_lines)]
pub(super) fn relation_diags(
    c: &JsValue,
    o: &CheckOpts,
    journal: &[JsValue],
    files: &mut Files,
    input_files: Option<&mut Files>,
) -> Result<Vec<Diag>, Failure> {
    let mut out = Vec::new();
    let impl_stage = o.stage == "IMPL";
    let cv = Some(c);
    let request = get(cv, "request");
    let design = get(cv, "design");
    let implementation = get(cv, "implementation");
    let approach = get(cv, "approach");
    let mut groups: Vec<(&'static str, &str, &[JsValue])> = vec![
        ("SRC", "/request/sources", list(get(request, "sources"))),
        (
            "REQ",
            "/request/requirements",
            list(get(request, "requirements")),
        ),
        (
            "AMD",
            "/request/amendments",
            list(get(request, "amendments")),
        ),
        ("DES", "/design/contracts", list(get(design, "contracts"))),
        ("AC", "/design/acceptance", list(get(design, "acceptance"))),
    ];
    if impl_stage {
        groups.push((
            "IMP",
            "/implementation/points",
            list(get(implementation, "points")),
        ));
        groups.push((
            "TST",
            "/implementation/tests",
            list(get(implementation, "tests")),
        ));
        groups.push((
            "DEC",
            "/approach/decisions",
            list(get(approach, "decisions")),
        ));
        groups.push(("UNIT", "/units", list(get(cv, "units"))));
    }
    let recs: Vec<Rec> = groups
        .iter()
        .flat_map(|(kind, base, arr)| {
            arr.iter().enumerate().map(move |(i, rec)| Rec {
                kind,
                rec,
                at: m!(*base, "/", i),
                id: id_of(rec),
            })
        })
        .collect();
    let mut by_id: HashMap<JsString, usize> = HashMap::new();
    for (n, r) in recs.iter().enumerate() {
        if let Some(&first) = by_id.get(&r.id) {
            out.push(d(
                "ID_DUPLICATE",
                m!(r.at, "/id"),
                m!("duplicate id ", r.id, " (first at ", recs[first].at, ")"),
                get(Some(r.rec), "id"),
            ));
        } else {
            by_id.insert(r.id.clone(), n);
        }
    }
    let mut uds: HashMap<JsString, &JsValue> = HashMap::new();
    for j in journal
        .iter()
        .filter(|j| is(get(Some(j), "type"), "USER_DECISION"))
    {
        uds.insert(id_of(j), j);
    }
    let upstream = ["SRC", "REQ", "AMD", "DES", "AC"];
    for r in &recs {
        let rid = get(Some(r.rec), "id");
        for (sub, reference) in refs_of(r.rec) {
            let is_ud = starts_with(&reference, &js("UD-"));
            let exists = if is_ud {
                uds.contains_key(&reference)
            } else {
                by_id.contains_key(&reference)
            };
            if !exists {
                out.push(d(
                    "ID_DANGLING_REF",
                    m!(r.at, sub),
                    m!(reference, " does not exist"),
                    rid,
                ));
                continue;
            }
            if !is_ud || is(get(Some(uds[&reference]), "scope"), "design") {
                continue;
            }
            if r.kind == "AMD" {
                out.push(d(
                    "DECISION_AMENDMENT_SCOPE",
                    m!(r.at, sub),
                    m!(
                        "amendment must be backed by a scope=design decision, ",
                        reference,
                        " is scope=impl"
                    ),
                    rid,
                ));
            } else if upstream.contains(&r.kind) {
                out.push(d(
                    "DECISION_UD_SCOPE",
                    m!(r.at, sub),
                    m!(
                        r.kind,
                        " record cannot reference scope=impl decision ",
                        reference
                    ),
                    rid,
                ));
            }
        }
    }

    let requirements = list(get(request, "requirements"));
    let amendments = list(get(request, "amendments"));
    let contracts = list(get(design, "contracts"));
    let acceptance = list(get(design, "acceptance"));
    let superseded = ids_of(amendments.iter(), "supersedes");
    let added = ids_of(amendments.iter(), "adds");
    let realized = ids_of(contracts.iter(), "requirement_refs");
    if !requirements
        .iter()
        .any(|q| !is(get(Some(q), "kind"), "NON_GOAL") && !superseded.contains(&id_of(q)))
    {
        out.push(d(
            "TRACE_REQ_NONE_ACTIVE",
            js("/request/requirements"),
            js("at least one BEHAVIOR or CONSTRAINT requirement must remain unsuperseded"),
            None,
        ));
    }
    for (i, q) in requirements.iter().enumerate() {
        let qid = id_of(q);
        let qv = Some(q);
        if !is(get(qv, "kind"), "NON_GOAL")
            && !superseded.contains(&qid)
            && !realized.contains(&qid)
        {
            out.push(d(
                "TRACE_REQ_UNREALIZED",
                m!("/request/requirements/", i),
                m!(
                    tostr(get(qv, "kind")),
                    " requirement is not realized by any design contract"
                ),
                get(qv, "id"),
            ));
        }
        if !added.contains(&qid) && list(get(qv, "source_refs")).is_empty() {
            out.push(d(
                "TRACE_REQ_NO_SOURCE",
                m!("/request/requirements/", i, "/source_refs"),
                js("requirement needs a source unless an amendment adds it"),
                get(qv, "id"),
            ));
        }
    }

    let mut planned: HashSet<JsString> = HashSet::new();
    let mut roots: Vec<JsString> = Vec::new();
    let points = list(get(implementation, "points"));
    let tests = list(get(implementation, "tests"));
    let decisions = list(get(approach, "decisions"));
    let units = list(get(cv, "units"));
    if impl_stage {
        let mut reached = ids_of(points.iter(), "design_refs");
        reached.extend(ids_of(units.iter(), "dependency_refs"));
        for (i, x) in contracts.iter().enumerate() {
            if !reached.contains(&id_of(x)) {
                out.push(d(
                    "TRACE_DES_UNREACHED",
                    m!("/design/contracts/", i),
                    js("design contract is not reached by an implementation point or unit dependency"),
                    get(Some(x), "id"),
                ));
            }
        }
        let tested = ids_of(tests.iter(), "acceptance_refs");
        for (i, a) in acceptance.iter().enumerate() {
            if is(get(Some(a), "mode"), "AUTOMATED") && !tested.contains(&id_of(a)) {
                out.push(d(
                    "TRACE_AC_UNTESTED",
                    m!("/design/acceptance/", i),
                    js("AUTOMATED acceptance has no test"),
                    get(Some(a), "id"),
                ));
            }
        }
        let accepted = ids_of(acceptance.iter(), "design_refs");
        let tested_imps = ids_of(tests.iter(), "implementation_refs");
        let tested_des = ids_of(
            points.iter().filter(|p| tested_imps.contains(&id_of(p))),
            "design_refs",
        );
        for (i, x) in contracts.iter().enumerate() {
            let xid = id_of(x);
            if !is(get(Some(x), "kind"), "INVARIANT")
                && !accepted.contains(&xid)
                && !tested_des.contains(&xid)
            {
                out.push(d(
                    "TRACE_DES_UNVERIFIED",
                    m!("/design/contracts/", i),
                    js("design contract has no acceptance criterion and no test of an implementation point that realizes it"),
                    get(Some(x), "id"),
                ));
            }
        }
        let decided = ids_of(decisions.iter(), "implementation_refs");
        for (i, p) in points.iter().enumerate() {
            if !decided.contains(&id_of(p)) {
                out.push(d(
                    "TRACE_IMP_NO_DECISION",
                    m!("/implementation/points/", i),
                    js("implementation point is not covered by a decision"),
                    get(Some(p), "id"),
                ));
            }
        }
        let imp_owners = owners(units, "implementation_refs");
        let tst_owners = owners(units, "test_refs");
        for (unowned, multi, base, arr, own) in [
            (
                "TRACE_IMP_UNOWNED",
                "TRACE_IMP_MULTI_OWNED",
                "/implementation/points",
                points,
                &imp_owners,
            ),
            (
                "TRACE_TST_UNOWNED",
                "TRACE_TST_MULTI_OWNED",
                "/implementation/tests",
                tests,
                &tst_owners,
            ),
        ] {
            for (i, r) in arr.iter().enumerate() {
                let n = own.get(&id_of(r)).map_or(0, Vec::len);
                if n == 0 {
                    out.push(d(
                        unowned,
                        m!(base, "/", i),
                        js("not owned by any unit"),
                        get(Some(r), "id"),
                    ));
                }
                if n > 1 {
                    out.push(d(
                        multi,
                        m!(base, "/", i),
                        m!("owned by ", n, " units"),
                        get(Some(r), "id"),
                    ));
                }
            }
        }
        for (i, t) in tests.iter().enumerate() {
            let mine = tst_owners.get(&id_of(t)).cloned().unwrap_or_default();
            if mine.len() != 1 {
                continue;
            }
            for (j, reference) in list(get(Some(t), "implementation_refs")).iter().enumerate() {
                let reference = tostr(Some(reference));
                let theirs = imp_owners.get(&reference).cloned().unwrap_or_default();
                if theirs.len() == 1 && theirs[0] > mine[0] {
                    out.push(d(
                        "TRACE_TST_FORWARD_REF",
                        m!("/implementation/tests/", i, "/implementation_refs/", j),
                        m!(reference, " is owned by a later unit"),
                        get(Some(t), "id"),
                    ));
                }
            }
        }
        let mut prev = -1.0f64;
        for (i, u) in units.iter().enumerate() {
            let uid = id_of(u);
            let head = split(&uid, u16::from(b'-')).swap_remove(0).to_utf8_lossy();
            let trimmed = head.trim_matches(|c: char| c.is_ascii_whitespace());
            let n = if trimmed.is_empty() {
                0.0
            } else {
                trimmed.parse::<f64>().unwrap_or(f64::NAN)
            };
            if n <= prev {
                out.push(d(
                    "ID_UNIT_ORDER",
                    m!("/units/", i, "/id"),
                    js("unit number must increase in array order"),
                    get(Some(u), "id"),
                ));
            }
            prev = n;
        }

        for (i, p) in points.iter().enumerate() {
            let pid = get(Some(p), "id");
            for (j, ch) in list(get(Some(p), "changes")).iter().enumerate() {
                let at = m!("/implementation/points/", i, "/changes/", j, "/path");
                let path = tostr(get(Some(ch), "path"));
                let is_root = is(get(Some(ch), "kind"), "NEW_FILE_ROOT");
                if !canonical_path(&path, is_root) {
                    out.push(d(
                        "SCOPE_PATH_NONCANONICAL",
                        at,
                        m!(path, " is not a canonical worktree-relative path"),
                        pid,
                    ));
                    continue;
                }
                let rel = if is_root && path.0.last() == Some(&u16::from(b'/')) {
                    JsString(path.0[..path.len() - 1].to_vec())
                } else {
                    path.clone()
                };
                if rel == js(".agent-work") || starts_with(&rel, &js(".agent-work/")) {
                    out.push(d(
                        "SCOPE_AGENT_WORK",
                        at,
                        js(".agent-work cannot be in scope"),
                        pid,
                    ));
                    continue;
                }
                if matches!(files.state(&rel.to_utf8_lossy())?, FileState::Outside) {
                    out.push(d(
                        "SCOPE_OUTSIDE_WORKTREE",
                        at,
                        m!(path, " resolves outside the worktree"),
                        pid,
                    ));
                    continue;
                }
                if is_root {
                    roots.push(rel);
                } else {
                    planned.insert(rel);
                }
            }
        }
    }

    let is_planned = |rel: &JsString| {
        planned.contains(rel) || roots.iter().any(|r| starts_with(rel, &m!(r, "/")))
    };
    let file_diag = |rel: &JsString,
                     at: JsString,
                     id: Option<&JsValue>,
                     resolve: &mut Files|
     -> Result<Result<Vec<u8>, Diag>, Failure> {
        if !canonical_path(rel, false) {
            return Ok(Err(d(
                "EVIDENCE_PATH_NONCANONICAL",
                at,
                m!(rel, " is not a canonical worktree-relative path"),
                id,
            )));
        }
        Ok(match resolve.state(&rel.to_utf8_lossy())? {
            FileState::Outside => Err(d(
                "EVIDENCE_OUTSIDE_WORKTREE",
                at,
                m!(rel, " resolves outside the worktree"),
                id,
            )),
            FileState::Missing if is_planned(rel) => Err(d(
                "EVIDENCE_PLANNED_FILE",
                at,
                m!(rel, " is created by this feature and cannot be evidence"),
                id,
            )),
            FileState::Missing => Err(d(
                "EVIDENCE_MISSING_FILE",
                at,
                m!(rel, " is not an existing regular file"),
                id,
            )),
            FileState::Ok(bytes) => Ok(bytes),
        })
    };
    let mut input_files = input_files;
    for (i, s) in list(get(request, "sources")).iter().enumerate() {
        let sv = Some(s);
        if let Some(verbatim) = get(sv, "verbatim") {
            if !contains(&o.request_text, &tostr(Some(verbatim))) {
                out.push(d(
                    "EVIDENCE_VERBATIM_MISMATCH",
                    m!("/request/sources/", i, "/verbatim"),
                    js("verbatim is not an exact substring of request.txt"),
                    get(sv, "id"),
                ));
            }
            continue;
        }
        let resolve: &mut Files = match input_files.as_mut() {
            Some(f) => f,
            None => &mut *files,
        };
        if let Err(x) = file_diag(
            &tostr(get(sv, "path")),
            m!("/request/sources/", i, "/path"),
            get(sv, "id"),
            resolve,
        )? {
            out.push(x);
        }
    }
    let mut owners: Vec<(&str, &[JsValue])> = vec![("/design/contracts", contracts)];
    if impl_stage {
        owners.push(("/implementation/points", points));
        owners.push(("/approach/decisions", decisions));
    }
    for (base, arr) in owners {
        for (i, r) in arr.iter().enumerate() {
            let rid = get(Some(r), "id");
            for (j, e) in list(get(Some(r), "evidence")).iter().enumerate() {
                let at = m!(base, "/", i, "/evidence/", j);
                let ev = Some(e);
                let bytes = match file_diag(&tostr(get(ev, "path")), m!(at, "/path"), rid, files)? {
                    Ok(bytes) => bytes,
                    Err(x) => {
                        out.push(x);
                        continue;
                    }
                };
                let lines = line_count(&bytes) as f64;
                let num = |k: &str| match get(ev, k) {
                    Some(JsValue::Number(n)) => *n,
                    _ => f64::NAN,
                };
                let (start, end) = (num("start_line"), num("end_line"));
                if !(start >= 1.0 && start <= end && end <= lines) {
                    out.push(d(
                        "EVIDENCE_LINE_RANGE",
                        at,
                        m!(
                            "lines ",
                            tostr(get(ev, "start_line")),
                            "-",
                            tostr(get(ev, "end_line")),
                            " are outside 1-",
                            number_text(lines),
                            " of ",
                            tostr(get(ev, "path"))
                        ),
                        rid,
                    ));
                }
            }
        }
    }

    if !impl_stage {
        return Ok(out);
    }

    let gap_keys: HashSet<JsString> = journal
        .iter()
        .filter(|j| {
            let link_kind = get(get(Some(j), "link"), "kind");
            is(get(Some(j), "type"), "USER_DECISION")
                && (is(link_kind, "WORKER_GAP") || is(link_kind, "REVIEW_ISSUE"))
        })
        .map(|j| tostr(get(get(Some(j), "link"), "key")))
        .collect();
    for (i, x) in decisions.iter().enumerate() {
        let xv = Some(x);
        let xid = get(xv, "id");
        let at = m!("/approach/decisions/", i);
        let required_category = REQUIRED_CATEGORIES
            .iter()
            .any(|c| is(get(xv, "category"), c));
        if is(get(xv, "mode"), "REQUIRED") != required_category {
            out.push(d(
                "DECISION_CATEGORY_MODE",
                m!(at, "/category"),
                m!(
                    tostr(get(xv, "mode")),
                    " decision cannot use category ",
                    tostr(get(xv, "category"))
                ),
                xid,
            ));
        }
        for (j, k) in list(get(xv, "resolved_gap_refs")).iter().enumerate() {
            let k = tostr(Some(k));
            if !gap_keys.contains(&k) {
                out.push(d(
                    "DECISION_GAP_REF",
                    m!(at, "/resolved_gap_refs/", j),
                    m!(
                        k,
                        " is not a WORKER_GAP or REVIEW_ISSUE link key of a user decision"
                    ),
                    xid,
                ));
            }
        }
        for (j, f) in list(get(get(xv, "control_flow"), "forbidden"))
            .iter()
            .enumerate()
        {
            if !has(Some(f), "invariant") && !has(Some(f), "allowed_alternative") {
                out.push(d(
                    "DECISION_FORBIDDEN_UNGUARDED",
                    m!(at, "/control_flow/forbidden/", j),
                    js("forbidden alternative needs invariant or allowed_alternative"),
                    xid,
                ));
            }
        }
    }

    let mut imp_unit: HashMap<JsString, usize> = HashMap::new();
    for (ui, u) in units.iter().enumerate() {
        for id in list(get(Some(u), "implementation_refs")) {
            imp_unit.insert(tostr(Some(id)), ui);
        }
    }
    for (ui, u) in units.iter().enumerate() {
        let uid = get(Some(u), "id");
        let at = m!("/units/", ui, "/targeted_test");
        let t = get(Some(u), "targeted_test");
        let argv = list(get(t, "argv"));
        for (j, a) in argv.iter().enumerate() {
            let a = tostr(Some(a));
            if a.is_empty() {
                out.push(d(
                    "TEST_ARGV_EMPTY",
                    m!(at, "/argv/", j),
                    js("argv element is empty"),
                    uid,
                ));
            }
            if a.0.contains(&0) {
                out.push(d(
                    "TEST_ARGV_NUL",
                    m!(at, "/argv/", j),
                    js("argv element contains NUL"),
                    uid,
                ));
            }
        }
        let cmd = tostr(argv.first());
        if starts_with(&cmd, &js("/")) {
            out.push(d(
                "TEST_ARGV_ABSOLUTE",
                m!(at, "/argv/0"),
                js("argv[0] must not be an absolute path"),
                uid,
            ));
        } else if cmd.0.contains(&u16::from(b'/')) {
            if !canonical_path(&cmd, false) {
                out.push(d(
                    "TEST_ARGV_NONCANONICAL",
                    m!(at, "/argv/0"),
                    m!(cmd, " is not a canonical worktree-relative path"),
                    uid,
                ));
            } else {
                let earlier = points
                    .iter()
                    .filter(|p| imp_unit.get(&id_of(p)).is_some_and(|&owner| owner < ui))
                    .flat_map(|p| list(get(Some(p), "changes")).iter())
                    .any(|ch| change_covers(ch, &cmd));
                if !earlier && !matches!(files.state(&cmd.to_utf8_lossy())?, FileState::Ok(_)) {
                    out.push(d(
                        "TEST_ARGV_PATH",
                        m!(at, "/argv/0"),
                        m!(cmd, " neither exists nor is created by an earlier unit"),
                        uid,
                    ));
                }
            }
        }
        if let Some(timeout) = get(t, "timeout_sec") {
            let ok = matches!(timeout, JsValue::Number(n) if *n >= 1.0 && *n <= TIMEOUT_MAX_SEC);
            if !ok {
                out.push(d(
                    "TEST_TIMEOUT_RANGE",
                    m!(at, "/timeout_sec"),
                    js("timeout_sec must be 1-86400"),
                    uid,
                ));
            }
        }
    }
    Ok(out)
}

/// checkContract: journal diagnostics, feature id, shape (stops here when any), relation rules, then the
/// version transition and version-2 structural rules.
pub(super) fn check_contract(
    c: &JsValue,
    o: &CheckOpts,
    sc: &Schema,
) -> Result<Vec<Diag>, Failure> {
    let journal = match &o.journal {
        Some(file) => read_journal(&read_bytes(file)?, sc, None),
        None => Journal {
            records: Vec::new(),
            diags: Vec::new(),
        },
    };
    let mut out = journal.diags;
    if let Some(JsValue::String(fid)) = get(Some(c), "feature_id")
        && *fid != o.feature_id
    {
        out.push(d(
            "ID_FEATURE_MISMATCH",
            js("/feature_id"),
            m!(
                "feature_id ",
                quoted(fid),
                " differs from ",
                quoted(&o.feature_id)
            ),
            None,
        ));
    }
    let shape = shape_diags(c, &o.stage, sc);
    if !shape.is_empty() {
        out.extend(shape);
        return Ok(out);
    }
    let mut files = Files::new(&o.worktree, o.baseline_tree.clone())?;
    let mut input_files = match o.baseline_tree {
        Some(_) => Some(Files::new(&o.worktree, None)?),
        None => None,
    };
    out.extend(relation_diags(
        c,
        o,
        &journal.records,
        &mut files,
        input_files.as_mut(),
    )?);
    if let Some(before) = &o.before {
        out.extend(structure::version_diags(before, c));
    }
    if o.stage == "IMPL" && is_version(c, 2.0) {
        let found = structure::structure_diags(c, o, &journal.records, &out)?;
        out.extend(found);
    }
    Ok(out)
}

/// markStale: when implementation, approach and units equal the current contract, their diagnostics do not block.
pub(super) fn mark_stale(diags: &mut [Diag], c: &JsValue, base: &JsValue) {
    if !DOWNSTREAM
        .iter()
        .all(|k| canon_opt(get(Some(c), k)) == canon_opt(get(Some(base), k)))
    {
        return;
    }
    for x in diags {
        if DOWNSTREAM.iter().any(|k| under(&x.pointer, k)) {
            x.stale = true;
        }
    }
}
