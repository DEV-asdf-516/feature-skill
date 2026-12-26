//! project, closure, evidence, payload, fingerprint-input, gap-sync and gap-keys-taken of
//! feature-contract.mjs: the derived unit inputs and consensus inputs, byte for byte, over the
//! journal reader, record locations and diff of the parent module. decision-spread has no JS
//! counterpart: it reports the same closure traversal per decision.

use std::collections::VecDeque;
use std::io::Read as _;

use super::*;
use crate::encode_toon;

mod closure;
use closure::{
    closure_global, closure_local, decision_spread, evidence_candidates, is_user_decision,
    link_kind, require_impl, unit_closure, worker_unit_payload,
};

const VERSIONS: [&str; 3] = ["schema_version", "canon_version", "checker_version"];
const GAP_LINKS: [&str; 2] = ["WORKER_GAP", "REVIEW_ISSUE"];
const RECORD_SECTIONS: [(&str, &str); 7] = [
    ("request", "sources"),
    ("request", "requirements"),
    ("request", "amendments"),
    ("design", "contracts"),
    ("design", "acceptance"),
    ("implementation", "points"),
    ("implementation", "tests"),
];
const FINGERPRINT_PARTS: [(&str, &[&str]); 10] = [
    (
        "design-upstream",
        &["request", "request_txt", "sources", "decisions:design"],
    ),
    ("design-editable", &["design", "journal"]),
    (
        "design-pass",
        &["request", "design", "sources", "decisions:design"],
    ),
    (
        "impl-upstream",
        &["request", "design", "sources", "decisions:impl"],
    ),
    (
        "impl-editable",
        &["implementation", "approach", "units", "journal"],
    ),
    (
        "impl-pass",
        &[
            "request",
            "design",
            "implementation",
            "approach",
            "units",
            "sources",
            "decisions:impl",
        ],
    ),
    ("escalation-frozen-design", &["request", "sources"]),
    (
        "escalation-frozen-impl",
        &["request", "design", "units", "scope", "decisions:design"],
    ),
    ("stage-docs-design", &["design"]),
    ("stage-docs-impl", &["implementation", "approach"]),
];

// --- JS value helpers ---

fn obj(entries: Vec<(&str, JsValue)>) -> JsValue {
    let mut o = JsObject::new();
    for (k, v) in entries {
        o.insert(js(k), v);
    }
    JsValue::Object(o)
}

/// Copies `key` of `from` into `o` unless it is undefined (JSON.stringify omits undefined).
fn copy_key(o: &mut JsObject, from: &JsValue, key: &str) {
    if let Some(v) = get(Some(from), key) {
        o.insert(js(key), v.clone());
    }
}

fn strings(items: Vec<JsString>) -> JsValue {
    JsValue::Array(items.into_iter().map(JsValue::String).collect())
}

fn truthy(v: Option<&JsValue>) -> bool {
    match v {
        None | Some(JsValue::Null) => false,
        Some(JsValue::Bool(b)) => *b,
        Some(JsValue::Number(n)) => *n != 0.0 && !n.is_nan(),
        Some(JsValue::String(s)) => !s.is_empty(),
        Some(_) => true,
    }
}

/// `v || []` followed by an array method: a truthy non-array throws like `.filter`/`.flatMap` on it.
fn array_or_empty<'a>(v: Option<&'a JsValue>, what: &str) -> Result<&'a [JsValue], Failure> {
    match v {
        Some(JsValue::Array(items)) => Ok(items),
        v if !truthy(v) => Ok(&[]),
        _ => Err(env(format!("{what} is not an array"))),
    }
}

fn sorted_unique(mut items: Vec<JsString>) -> Vec<JsString> {
    items.sort();
    items.dedup();
    items
}

fn versions() -> JsValue {
    obj(VERSIONS
        .iter()
        .map(|k| (*k, JsValue::Number(1.0)))
        .collect())
}

fn diag_value(x: &Diag) -> JsValue {
    let mut o = JsObject::new();
    o.insert(js("rule"), JsValue::String(js(x.rule)));
    o.insert(js("pointer"), JsValue::String(x.pointer.clone()));
    if let Some(id) = &x.id {
        o.insert(js("id"), id.clone());
    }
    o.insert(js("message"), JsValue::String(x.message.clone()));
    JsValue::Object(o)
}

fn canon_line(v: &JsValue) -> Vec<u8> {
    format!("{}\n", canonical(v).to_utf8_lossy()).into_bytes()
}

fn utf8_text(bytes: &[u8]) -> Result<JsString, Failure> {
    std::str::from_utf8(bytes)
        .map(js)
        .map_err(|_| env("The encoded data was not valid for encoding utf-8"))
}

fn null_read(c: &JsValue, key: &str) -> Result<(), Failure> {
    match c {
        JsValue::Null => Err(env(format!(
            "Cannot read properties of null (reading '{key}')"
        ))),
        _ => Ok(()),
    }
}

// --- projection ---

/// projectContract: the feature scope and per-unit projection from the unit's own IMP changes plus approved extensions.
fn project_contract(c: &JsValue, extensions: &[JsValue]) -> Result<(JsValue, JsValue), Failure> {
    let point_by_id: HashMap<JsString, &JsValue> =
        section_records(c, "implementation", Some("points"))
            .iter()
            .map(|p| (id_of(p), p))
            .collect();
    let des_by_id: HashMap<JsString, &JsValue> = section_records(c, "design", Some("contracts"))
        .iter()
        .map(|x| (id_of(x), x))
        .collect();
    let ext_for = |unit: Option<&JsString>| -> Vec<JsString> {
        extensions
            .iter()
            .filter(|e| unit.is_none() || text(get(Some(e), "unit")) == unit)
            .flat_map(|e| list(get(Some(e), "paths")).iter().map(|p| tostr(Some(p))))
            .collect()
    };
    let changes_of = |points: &[&JsValue], kind: &str| -> Vec<JsString> {
        points
            .iter()
            .flat_map(|p| list(get(Some(p), "changes")))
            .filter(|ch| is(get(Some(ch), "kind"), kind))
            .map(|ch| tostr(get(Some(ch), "path")))
            .collect()
    };
    let all: Vec<&JsValue> = section_records(c, "implementation", Some("points"))
        .iter()
        .collect();
    let mut files = changes_of(&all, "EXACT_FILE");
    files.extend(ext_for(None));
    let scope = obj(vec![
        ("version", JsValue::Number(1.0)),
        ("files", strings(sorted_unique(files))),
        (
            "new_file_roots",
            strings(sorted_unique(changes_of(&all, "NEW_FILE_ROOT"))),
        ),
    ]);
    let mut units = Vec::new();
    for u in list(get(Some(c), "units")) {
        let points: Vec<&JsValue> = list(get(Some(u), "implementation_refs"))
            .iter()
            .map(|id| {
                point_by_id.get(&tostr(Some(id))).copied().ok_or_else(|| {
                    env("Cannot read properties of undefined (reading 'design_refs')")
                })
            })
            .collect::<Result<_, _>>()?;
        let mut des_ids: Vec<JsString> = points
            .iter()
            .flat_map(|p| {
                list(get(Some(p), "design_refs"))
                    .iter()
                    .map(|v| tostr(Some(v)))
            })
            .collect();
        des_ids.extend(
            list(get(Some(u), "dependency_refs"))
                .iter()
                .map(|v| tostr(Some(v)))
                .filter(|id| des_by_id.contains_key(id)),
        );
        let mut requirements = Vec::new();
        for id in &des_ids {
            let des = des_by_id.get(id).ok_or_else(|| {
                env("Cannot read properties of undefined (reading 'requirement_refs')")
            })?;
            requirements.extend(
                list(get(Some(des), "requirement_refs"))
                    .iter()
                    .map(|v| tostr(Some(v))),
            );
        }
        let mut out = JsObject::new();
        for k in [
            "id",
            "title",
            "goal",
            "implementation_refs",
            "test_refs",
            "dependency_refs",
        ] {
            copy_key(&mut out, u, k);
        }
        out.insert(js("requirements"), strings(sorted_unique(requirements)));
        let mut unit_files = changes_of(&points, "EXACT_FILE");
        unit_files.extend(ext_for(text(get(Some(u), "id"))));
        out.insert(
            js("scope"),
            obj(vec![
                ("files", strings(sorted_unique(unit_files))),
                (
                    "new_file_roots",
                    strings(sorted_unique(changes_of(&points, "NEW_FILE_ROOT"))),
                ),
            ]),
        );
        copy_key(&mut out, u, "targeted_test");
        units.push(JsValue::Object(out));
    }
    let units = obj(vec![
        ("version", JsValue::Number(2.0)),
        ("units", JsValue::Array(units)),
    ]);
    Ok((scope, units))
}

fn scope_extensions_ok(ext: &JsValue) -> bool {
    let JsValue::Array(items) = ext else {
        return false;
    };
    items.iter().all(|e| {
        is_object(Some(e))
            && text(get(Some(e), "unit")).is_some()
            && matches!(get(Some(e), "paths"), Some(JsValue::Array(paths))
                if paths.iter().all(|p| text(Some(p)).is_some_and(|p| canonical_path(p, false))))
    })
}

// --- consensus inputs ---

/// Node path.join(root, p): lexical normalization that keeps a trailing slash.
fn node_join(root: &Path, p: &str) -> PathBuf {
    let root = root.to_string_lossy();
    let full = if p.is_empty() {
        root.into_owned()
    } else {
        format!("{root}/{p}")
    };
    let mut segs: Vec<&str> = Vec::new();
    for seg in full.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                segs.pop();
            }
            s => segs.push(s),
        }
    }
    let mut out = format!("/{}", segs.join("/"));
    if full.ends_with('/') && !segs.is_empty() {
        out.push('/');
    }
    PathBuf::from(out)
}

/// sourceShas: SHA-256 of every path source's file, null when it does not resolve to a file.
fn source_shas(c: &JsValue, worktree: &OsString) -> Result<JsValue, Failure> {
    let root = std::fs::canonicalize(worktree)
        .map_err(|e| env(format!("worktree {}: {e}", worktree.to_string_lossy())))?;
    let sources = match get(get(Some(c), "request"), "sources") {
        Some(JsValue::String(_)) => &[][..],
        v => array_or_empty(v, "request.sources")?,
    };
    let mut out = JsObject::new();
    for s in sources {
        null_read(s, "path")?;
        if !has(Some(s), "path") {
            continue;
        }
        let sha = text(get(Some(s), "path"))
            .and_then(|p| std::fs::canonicalize(node_join(&root, &p.to_utf8_lossy())).ok())
            .filter(|real| real.is_file())
            .and_then(|real| std::fs::read(real).ok())
            .map_or(JsValue::Null, |bytes| {
                JsValue::String(js(&sha256_hex(&bytes)))
            });
        let key = tostr(get(Some(s), "id"));
        if key != js("__proto__") {
            out.insert(key, sha);
        }
    }
    Ok(JsValue::Object(out))
}

struct ConsensusOpts {
    worktree: OsString,
    journal: Option<OsString>,
    request_txt: Option<OsString>,
}

fn request_txt_bytes(o: &ConsensusOpts) -> Result<Option<Vec<u8>>, Failure> {
    match o.request_txt.as_ref().filter(|f| !f.is_empty()) {
        Some(f) if Path::new(f).exists() => read_bytes(f).map(Some),
        _ => Ok(None),
    }
}

/// fingerprintInput: `feature-contract-v1:<part>\0<canonical>\0` per part of the kind.
fn fingerprint_input(
    parts: &[&str],
    c: &JsValue,
    o: &ConsensusOpts,
    sc: &Schema,
) -> Result<Vec<u8>, Failure> {
    let records = read_journal_file(o.journal.as_ref(), sc)?;
    let mut out = Vec::new();
    for part in parts {
        let value = match *part {
            "request_txt" => request_txt_bytes(o)?
                .map_or(JsValue::Null, |b| JsValue::String(js(&sha256_hex(&b)))),
            "sources" => source_shas(c, &o.worktree)?,
            "journal" => JsValue::Array(records.clone()),
            "scope" => JsValue::Null,
            p => match p.strip_prefix("decisions:") {
                Some(target) => JsValue::Array(
                    scoped_decisions(&records, target)
                        .into_iter()
                        .cloned()
                        .collect(),
                ),
                None => {
                    null_read(c, p)?;
                    get(Some(c), p).cloned().unwrap_or(JsValue::Null)
                }
            },
        };
        let canon = if *part == "scope" {
            derived_scope(Some(c))
        } else {
            canonical(&value)
        };
        out.extend_from_slice(format!("feature-contract-v1:{part}\0").as_bytes());
        out.extend_from_slice(canon.to_utf8_lossy().as_bytes());
        out.push(0);
    }
    Ok(out)
}

/// validatorPayload: the marked contract, request sources and scoped decisions blocks.
fn validator_payload(target: &str, c: &JsValue, o: &ConsensusOpts) -> Result<Vec<u8>, Failure> {
    let shown = if target == "design" {
        null_read(c, "schema_version")?;
        let mut o = JsObject::new();
        for k in ["schema_version", "feature_id", "stage", "request", "design"] {
            copy_key(&mut o, c, k);
        }
        JsValue::Object(o)
    } else {
        c.clone()
    };
    let request_text = match request_txt_bytes(o)? {
        Some(bytes) => utf8_text(&bytes)?,
        None => JsString::default(),
    };
    null_read(c, "request")?;
    let mut paths = Vec::new();
    for s in array_or_empty(get(get(Some(c), "request"), "sources"), "request.sources")? {
        null_read(s, "path")?;
        if has(Some(s), "path") {
            paths.push(m!(
                "- ",
                tostr(get(Some(s), "id")),
                ": ",
                tostr(get(Some(s), "path"))
            ));
        }
    }
    let sc = load_schema(&skill_dir())?;
    let records = read_journal_file(o.journal.as_ref(), &sc)?;
    let decisions: Vec<JsString> = scoped_decisions(&records, target)
        .into_iter()
        .map(canonical)
        .collect();
    let contract = String::from_utf8(encode_toon(&shown)?).unwrap_or_default();
    let mut verbatim = request_text;
    if verbatim.0.last() == Some(&u16::from(b'\n')) {
        verbatim.0.pop();
    }
    let join = |items: &[JsString]| {
        let mut out = JsString::default();
        for (i, x) in items.iter().enumerate() {
            if i > 0 {
                out.push_str("\n");
            }
            out.push_js(x);
        }
        out
    };
    let blocks = [
        js("<<<FEATURE_CONTRACT>>>"),
        js(&contract),
        js("<<<REQUEST_SOURCES>>>"),
        m!("request.txt (verbatim):\n", verbatim),
        if paths.is_empty() {
            js("Path sources: none")
        } else {
            m!("Path sources (open them directly):\n", join(&paths))
        },
        js("<<<USER_DECISIONS>>>"),
        if decisions.is_empty() {
            js("none")
        } else {
            join(&decisions)
        },
    ];
    let mut out = join(&blocks);
    out.push_str("\n");
    Ok(out.to_utf8_lossy().into_bytes())
}

// --- reviewer, fixer and unit-less worker inputs, DOC_GAP sync ---

fn feature_payload(c: &JsValue, journal: &[JsValue]) -> Result<Vec<u8>, Failure> {
    let mut o = JsObject::new();
    for k in ["schema_version", "feature_id", "stage", "request", "design"]
        .into_iter()
        .chain(DOWNSTREAM)
    {
        o.insert(js(k), get(Some(c), k).cloned().unwrap_or(JsValue::Null));
    }
    o.insert(
        js("user_decisions"),
        JsValue::Array(
            scoped_decisions(journal, "impl")
                .into_iter()
                .cloned()
                .collect(),
        ),
    );
    let mut out = encode_toon(&JsValue::Object(o))?;
    out.push(b'\n');
    Ok(out)
}

fn gap_keys_taken(c: &JsValue, journal: &[JsValue]) -> Result<JsValue, Failure> {
    let mut all: Vec<JsValue> = journal
        .iter()
        .filter(|j| is_user_decision(j) && GAP_LINKS.iter().any(|k| is(link_kind(j), k)))
        .filter_map(|j| get(get(Some(j), "link"), "key").cloned())
        .collect();
    null_read(c, "approach")?;
    for dec in array_or_empty(get(get(Some(c), "approach"), "decisions"), "decisions")? {
        null_read(dec, "resolved_gap_refs")?;
        match get(Some(dec), "resolved_gap_refs") {
            Some(JsValue::Array(items)) => all.extend(items.iter().cloned()),
            v if truthy(v) => all.extend(v.cloned()),
            _ => {}
        }
    }
    let mut unique: Vec<JsValue> = Vec::new();
    for v in all {
        let key = Some(v.clone());
        if !unique.iter().any(|u| same_key(&Some(u.clone()), &key)) {
            unique.push(v);
        }
    }
    unique.sort_by_key(|v| tostr(Some(v)));
    Ok(JsValue::Array(unique))
}

/// gapSync: every change from base is an added or changed DEC with a current gap key, and every gap key is covered.
fn gap_sync(base: &JsValue, c: &JsValue, gap_keys: &[JsString]) -> Result<JsValue, Failure> {
    let mut violations = Vec::new();
    let mut covered: Vec<JsString> = Vec::new();
    let loc_after = record_locations(c)?;
    for item in diff_items(base, c)? {
        let approach = item.sec.as_ref().is_some_and(|s| *s == js("approach"));
        let Some(id) = item.id.as_ref().filter(|_| approach && item.op != "REMOVE") else {
            let suffix = item
                .id
                .as_ref()
                .map_or_else(JsString::default, |id| m!(" — ", tostr(Some(id))));
            violations.push(d(
                "DOC_GAP_SCOPE_EXCEEDED",
                item.pointer.clone(),
                m!(
                    "only decisions may be added or changed while resolving a gap (",
                    item.op,
                    " ",
                    item.pointer,
                    suffix,
                    ")"
                ),
                item.id.as_ref(),
            ));
            continue;
        };
        let at = locate(&loc_after, &item.id)
            .map(|l| l.at.clone())
            .ok_or_else(|| env("Cannot read properties of undefined (reading 'ptr')"))?;
        let index = split(&at, u16::from(b'/'))
            .get(3)
            .and_then(index_of)
            .unwrap_or(usize::MAX);
        let dec = section_records(c, "approach", Some("decisions"))
            .get(index)
            .ok_or_else(|| {
                env("Cannot read properties of undefined (reading 'resolved_gap_refs')")
            })?;
        let keys: Vec<JsString> =
            array_or_empty(get(Some(dec), "resolved_gap_refs"), "resolved_gap_refs")?
                .iter()
                .filter_map(|k| text(Some(k)))
                .filter(|k| gap_keys.contains(k))
                .cloned()
                .collect();
        if keys.is_empty() {
            violations.push(d(
                "DOC_GAP_SCOPE_EXCEEDED",
                item.pointer.clone(),
                m!(
                    tostr(Some(id)),
                    " changed without a current gap key in resolved_gap_refs"
                ),
                Some(id),
            ));
        }
        covered.extend(keys);
    }
    for k in gap_keys {
        if !covered.contains(k) {
            violations.push(d(
                "DOC_GAP_UNSYNCED",
                js("/approach/decisions"),
                m!(
                    "no added or changed decision carries gap key ",
                    k,
                    " in resolved_gap_refs"
                ),
                None,
            ));
        }
    }
    Ok(obj(vec![
        ("synced", JsValue::Bool(violations.is_empty())),
        (
            "violations",
            JsValue::Array(violations.iter().map(diag_value).collect()),
        ),
    ]))
}

// --- CLI ---

fn unit_arg(opts: &crate::Opts) -> JsString {
    js(&opts.text("unit").unwrap_or_default())
}

pub(crate) fn run(command: &str, args: &[OsString]) -> Result<Vec<u8>, Failure> {
    match command {
        "project" => {
            let text = "project --out <dir> [--scope-extensions <applied.json>] <contract.json>";
            let (opts, rest) = parse_args(args, &[("out", false), ("scope-extensions", false)])?;
            let file = one_path(rest, text)?;
            let Some(out_dir) = opts.truthy("out").cloned() else {
                return Err(usage(text));
            };
            let c = read_contract_json(&file)?;
            require_impl(&c, &load_schema(&skill_dir())?)?;
            let ext = match opts.truthy("scope-extensions") {
                Some(f) => read_contract_json(f)?,
                None => JsValue::Array(Vec::new()),
            };
            if !scope_extensions_ok(&ext) {
                return Err(Failure::Rejected(vec![d(
                    "SCOPE_EXTENSION_SHAPE",
                    js(""),
                    js("scope extensions must be [{unit, paths[]}] with canonical paths"),
                    None,
                )]));
            }
            let (scope, units) = project_contract(&c, list(Some(&ext)))?;
            let dir = Path::new(&out_dir);
            std::fs::create_dir_all(dir)
                .map_err(|e| env(format!("mkdir {}: {e}", dir.display())))?;
            for (name, v) in [
                ("feature-scope.json", &scope),
                ("implementation-units.json", &units),
            ] {
                let bytes = format!("{}\n", stringify(v, Some(2)).to_utf8_lossy());
                std::fs::write(dir.join(name), bytes)
                    .map_err(|e| env(format!("write {name}: {e}")))?;
            }
            Ok(Vec::new())
        }
        "closure" => {
            let text = "closure --unit <id> --conventions <file|-> [--journal <f>] [--out <dir>] <contract.json>";
            let (opts, rest) = parse_args(
                args,
                &[
                    ("unit", false),
                    ("checkpoint-specs", false),
                    ("journal", false),
                    ("conventions", false),
                    ("out", false),
                ],
            )?;
            let file = one_path(rest, text)?;
            let Some(conv) = opts.value("conventions").cloned() else {
                return Err(usage(text));
            };
            let specs = opts.truthy("checkpoint-specs");
            if opts.truthy("unit").is_some() == specs.is_some()
                || (specs.is_some() && opts.value("out").is_some())
            {
                return Err(usage(text));
            }
            let c = read_contract_json(&file)?;
            let sc = load_schema(&skill_dir())?;
            require_impl(&c, &sc)?;
            let conv_bytes = if conv == "-" {
                let mut buf = Vec::new();
                std::io::stdin()
                    .read_to_end(&mut buf)
                    .map_err(|e| env(format!("cannot read stdin: {e}")))?;
                buf
            } else {
                read_bytes(&conv)?
            };
            let conventions = JsValue::String(utf8_text(&conv_bytes)?);
            let journal = read_journal_file(opts.value("journal"), &sc)?;
            if let Some(path) = specs {
                return closure::checkpoint_hashes(&c, &journal, conventions, &read_bytes(path)?)
                    .map(|v| canon_line(&v));
            }
            let cl = unit_closure(&c, &unit_arg(&opts), &journal)?;
            let local = closure_local(&cl);
            let global = closure_global(&cl, conventions);
            let Some(out_dir) = opts.truthy("out") else {
                return Ok(canon_line(&obj(vec![("local", local), ("global", global)])));
            };
            let dir = Path::new(out_dir);
            std::fs::create_dir_all(dir)
                .map_err(|e| env(format!("mkdir {}: {e}", dir.display())))?;
            for (name, v) in [("local.json", &local), ("global.json", &global)] {
                std::fs::write(dir.join(name), canonical(v).to_utf8_lossy())
                    .map_err(|e| env(format!("write {name}: {e}")))?;
            }
            Ok(Vec::new())
        }
        "evidence" => {
            let text = "evidence --unit <id>|--all <contract.json>";
            let (opts, rest) = parse_args(args, &[("unit", false), ("all", true)])?;
            let file = one_path(rest, text)?;
            if opts.value("unit").is_none() != opts.flag("all") {
                return Err(usage(text));
            }
            let c = read_contract_json(&file)?;
            require_impl(&c, &load_schema(&skill_dir())?)?;
            let unit = (!opts.flag("all")).then(|| unit_arg(&opts));
            let found = evidence_candidates(&c, unit.as_ref())?;
            Ok(format!("{}\n", stringify(&found, None).to_utf8_lossy()).into_bytes())
        }
        "decision-spread" => {
            let file = one_path(parse_args(args, &[])?.1, "decision-spread <contract.json>")?;
            let c = read_contract_json(&file)?;
            require_impl(&c, &load_schema(&skill_dir())?)?;
            Ok(format!(
                "{}\n",
                stringify(&decision_spread(&c), None).to_utf8_lossy()
            )
            .into_bytes())
        }
        "gap-sync" => {
            let text = "gap-sync --base <doc-gap-contract-base.json> --gap-keys <k,...> [--journal <f>] <contract.json>";
            let (opts, rest) = parse_args(
                args,
                &[("base", false), ("gap-keys", false), ("journal", false)],
            )?;
            let file = one_path(rest, text)?;
            let (Some(base), Some(_)) = (opts.truthy("base"), opts.truthy("gap-keys")) else {
                return Err(usage(text));
            };
            let base = read_contract_json(base)?;
            let c = read_contract_json(&file)?;
            let keys: Vec<JsString> = opts
                .text("gap-keys")
                .unwrap_or_default()
                .split(',')
                .filter(|k| !k.is_empty())
                .map(js)
                .collect();
            Ok(canon_line(&gap_sync(&base, &c, &keys)?))
        }
        "gap-keys-taken" => {
            let (opts, rest) = parse_args(args, &[("journal", false)])?;
            let c = read_contract_json(&one_path(
                rest,
                "gap-keys-taken [--journal <f>] <contract.json>",
            )?)?;
            let journal = read_journal_file(opts.value("journal"), &load_schema(&skill_dir())?)?;
            Ok(canon_line(&gap_keys_taken(&c, &journal)?))
        }
        "fingerprint-input" => consensus_input(true, args),
        _ => payload(args),
    }
}

/// payload dispatch: the role after the first raw `--role` (or the first argument) picks the branch, as in the JS.
fn payload(args: &[OsString]) -> Result<Vec<u8>, Failure> {
    let role_at = args.iter().position(|a| a == "--role").map_or(0, |i| i + 1);
    match args.get(role_at).map(|a| a.to_string_lossy()).as_deref() {
        Some("worker-unit") => {
            let text = "payload --role worker-unit --unit <id> [--journal <f>] <contract.json>";
            let (opts, rest) = parse_args(
                args,
                &[("role", false), ("unit", false), ("journal", false)],
            )?;
            let file = one_path(rest, text)?;
            if opts.text("role").as_deref() != Some("worker-unit") || opts.truthy("unit").is_none()
            {
                return Err(usage(text));
            }
            let c = read_contract_json(&file)?;
            let sc = load_schema(&skill_dir())?;
            require_impl(&c, &sc)?;
            let journal = read_journal_file(opts.value("journal"), &sc)?;
            worker_unit_payload(&c, &unit_arg(&opts), &journal)
        }
        Some("reviewer" | "fixer" | "worker-feature") => {
            let text =
                "payload --role reviewer|fixer|worker-feature [--journal <f>] <contract.json>";
            let (opts, rest) = parse_args(args, &[("role", false), ("journal", false)])?;
            let c = read_contract_json(&one_path(rest, text)?)?;
            let sc = load_schema(&skill_dir())?;
            require_impl(&c, &sc)?;
            feature_payload(&c, &read_journal_file(opts.value("journal"), &sc)?)
        }
        _ => consensus_input(false, args),
    }
}

/// fingerprint-input and the validator payloads share one option spec and one usage check.
fn consensus_input(is_fp: bool, args: &[OsString]) -> Result<Vec<u8>, Failure> {
    let kinds: Vec<&str> = FINGERPRINT_PARTS.iter().map(|(k, _)| *k).collect();
    let text = if is_fp {
        format!(
            "fingerprint-input --kind {} --worktree <dir> [--journal <f>] [--request-txt <f>] [--with-versions] <contract.json>",
            kinds.join("|")
        )
    } else {
        "payload --role validator-design|validator-impl --worktree <dir> [--journal <f>] [--request-txt <f>] <contract.json>".to_string()
    };
    let (opts, rest) = parse_args(
        args,
        &[
            ("kind", false),
            ("role", false),
            ("worktree", false),
            ("journal", false),
            ("request-txt", false),
            ("with-versions", true),
        ],
    )?;
    let file = one_path(rest, &text)?;
    let kind = opts.text("kind").unwrap_or_default();
    let role = opts.text("role").unwrap_or_default();
    let parts = FINGERPRINT_PARTS
        .iter()
        .find(|(k, _)| *k == kind)
        .map(|(_, p)| *p);
    let valid = if is_fp {
        parts.is_some()
    } else {
        (role == "validator-design" || role == "validator-impl") && !opts.flag("with-versions")
    };
    if !valid || opts.truthy("worktree").is_none() {
        return Err(usage(&text));
    }
    let o = ConsensusOpts {
        worktree: opts.truthy("worktree").cloned().unwrap_or_default(),
        journal: opts.value("journal").cloned(),
        request_txt: opts.value("request-txt").cloned(),
    };
    let c = read_contract_json(&file)?;
    let Some(parts) = parts.filter(|_| is_fp) else {
        return validator_payload(&role["validator-".len()..], &c, &o);
    };
    let mut out = fingerprint_input(parts, &c, &o, &load_schema(&skill_dir())?)?;
    if opts.flag("with-versions") {
        out.extend_from_slice(b"feature-contract-v1:versions\0");
        out.extend_from_slice(stringify(&versions(), None).to_utf8_lossy().as_bytes());
        out.push(0);
    }
    Ok(out)
}
