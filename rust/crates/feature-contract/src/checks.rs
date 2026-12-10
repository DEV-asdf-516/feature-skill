//! check, ownership, refs, journal and diff of feature-contract.mjs: schema validation against
//! schemas/feature-contract.schema.json, the decisions.jsonl reader and every relation, evidence,
//! ownership and reference rule, with the same rules, pointers, ids, stale marks and order.
//! The rules that only version-2 contracts have live in checks/structure.rs.

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Command;

use feature_runtime_core::{
    JsObject, JsString, JsValue, JsonRules, canonical, number_text, parse_strict, pointer_escape,
    sha256_hex, stringify,
};
use regress::Regex;

use crate::{Diag, Failure, one_path, parse_args, read_bytes, read_contract_json};

const TIMEOUT_MAX_SEC: f64 = 86400.0;
const REQUIRED_CATEGORIES: [&str; 14] = [
    "EXTERNAL_BEHAVIOR",
    "API_CONTRACT",
    "PERSISTENCE",
    "RESPONSIBILITY_PLACEMENT",
    "REUSE",
    "SECURITY",
    "CONCURRENCY",
    "TRANSACTION_LOCK",
    "EXECUTION_MODEL",
    "ERROR_SEMANTICS",
    "IO_COST",
    "ABSTRACTION",
    "CONTROL_FLOW",
    "USER_OR_CONVENTION",
];
const SCHEMA_KEYWORDS: [&str; 17] = [
    "type",
    "properties",
    "required",
    "additionalProperties",
    "enum",
    "const",
    "pattern",
    "items",
    "minItems",
    "$ref",
    "$defs",
    "if",
    "then",
    "allOf",
    "$schema",
    "title",
    "description",
];
const SCHEMA_TYPES: [&str; 7] = [
    "object", "array", "string", "integer", "number", "boolean", "null",
];
const DOWNSTREAM: [&str; 3] = ["implementation", "approach", "units"];
const DIFF_SECTIONS: [(&str, &[&str]); 5] = [
    ("request", &["sources", "requirements", "amendments"]),
    ("design", &["contracts", "acceptance"]),
    ("implementation", &["points", "tests"]),
    ("approach", &["decisions"]),
    ("units", &[]),
];

// --- JS value access ---

fn js(s: &str) -> JsString {
    JsString::from(s)
}

/// Builds a message from parts the way a JS template literal concatenates them.
trait Put {
    fn put(&self, out: &mut JsString);
}

impl Put for &str {
    fn put(&self, out: &mut JsString) {
        out.push_str(self);
    }
}

impl Put for String {
    fn put(&self, out: &mut JsString) {
        out.push_str(self);
    }
}

impl Put for JsString {
    fn put(&self, out: &mut JsString) {
        out.push_js(self);
    }
}

impl Put for &JsString {
    fn put(&self, out: &mut JsString) {
        out.push_js(self);
    }
}

impl Put for usize {
    fn put(&self, out: &mut JsString) {
        out.push_str(&self.to_string());
    }
}

macro_rules! m {
    ($($part:expr),* $(,)?) => {{
        let mut out = JsString::default();
        $( Put::put(&$part, &mut out); )*
        out
    }};
}

fn d(rule: &'static str, pointer: JsString, message: JsString, id: Option<&JsValue>) -> Diag {
    Diag {
        rule,
        pointer,
        message,
        id: id.cloned(),
        ..Diag::default()
    }
}

fn get<'a>(v: Option<&'a JsValue>, key: &str) -> Option<&'a JsValue> {
    match v {
        Some(JsValue::Object(o)) => o.get(&js(key)),
        _ => None,
    }
}

fn has(v: Option<&JsValue>, key: &str) -> bool {
    get(v, key).is_some()
}

/// The canonical array index a key names, if any.
fn index_of(key: &JsString) -> Option<usize> {
    let units = &key.0;
    if units.is_empty()
        || (units.len() > 1 && units[0] == u16::from(b'0'))
        || !units.iter().all(|u| (0x30..=0x39).contains(u))
    {
        return None;
    }
    String::from_utf16_lossy(units).parse().ok()
}

/// JS member access `v?.[key]` for objects and arrays.
fn member<'a>(v: Option<&'a JsValue>, key: &JsString) -> Option<&'a JsValue> {
    match v {
        Some(JsValue::Object(o)) => o.get(key),
        Some(JsValue::Array(items)) => index_of(key).and_then(|i| items.get(i)),
        _ => None,
    }
}

fn list(v: Option<&JsValue>) -> &[JsValue] {
    match v {
        Some(JsValue::Array(items)) => items,
        _ => &[],
    }
}

fn text(v: Option<&JsValue>) -> Option<&JsString> {
    match v {
        Some(JsValue::String(s)) => Some(s),
        _ => None,
    }
}

fn is(v: Option<&JsValue>, lit: &str) -> bool {
    text(v).is_some_and(|s| *s == js(lit))
}

fn is_object(v: Option<&JsValue>) -> bool {
    matches!(v, Some(JsValue::Object(_)))
}

/// String(v) as a template literal renders it; None is `undefined`.
fn tostr(v: Option<&JsValue>) -> JsString {
    match v {
        None => js("undefined"),
        Some(JsValue::Null) => js("null"),
        Some(JsValue::Bool(b)) => js(if *b { "true" } else { "false" }),
        Some(JsValue::Number(n)) => js(&number_text(*n)),
        Some(JsValue::String(s)) => s.clone(),
        Some(JsValue::Object(_)) => js("[object Object]"),
        Some(JsValue::Array(items)) => {
            let mut out = JsString::default();
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push_str(",");
                }
                if !matches!(item, JsValue::Null) {
                    out.push_js(&tostr(Some(item)));
                }
            }
            out
        }
    }
}

fn quoted(s: &JsString) -> JsString {
    stringify(&JsValue::String(s.clone()), None)
}

fn canon_opt(v: Option<&JsValue>) -> JsString {
    canonical(v.unwrap_or(&JsValue::Null))
}

fn starts_with(s: &JsString, prefix: &JsString) -> bool {
    s.0.starts_with(&prefix.0)
}

fn contains(s: &JsString, needle: &JsString) -> bool {
    needle.0.is_empty()
        || s.0
            .windows(needle.0.len())
            .any(|w| w == needle.0.as_slice())
}

fn split(s: &JsString, sep: u16) -> Vec<JsString> {
    s.0.split(|&u| u == sep)
        .map(|p| JsString(p.to_vec()))
        .collect()
}

fn is_js_space(u: u16) -> bool {
    matches!(u, 0x09..=0x0d | 0x20 | 0xa0 | 0x1680 | 0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff)
}

fn js_trim(s: &JsString) -> JsString {
    let units = &s.0;
    let start = units
        .iter()
        .position(|&u| !is_js_space(u))
        .unwrap_or(units.len());
    let end = units
        .iter()
        .rposition(|&u| !is_js_space(u))
        .map_or(start, |e| e + 1);
    JsString(units[start..end.max(start)].to_vec())
}

fn regex(pattern: &str, flags: &str) -> Regex {
    Regex::with_flags(pattern, flags).expect("built-in pattern compiles")
}

/// RegExp.prototype.test; Unicode-mode patterns read surrogate pairs as one code point.
fn test(re: &Regex, unicode: bool, s: &JsString) -> bool {
    if unicode {
        re.find_from_utf16(&s.0, 0).next().is_some()
    } else {
        re.find_from_ucs2(&s.0, 0).next().is_some()
    }
}

/// RegExp.prototype.exec capture groups (non-Unicode mode).
fn captures(re: &Regex, s: &JsString) -> Option<Vec<Option<JsString>>> {
    let found = re.find_from_ucs2(&s.0, 0).next()?;
    Some(
        found
            .groups()
            .map(|g| g.map(|r| JsString(s.0[r].to_vec())))
            .collect(),
    )
}

fn env(message: impl Into<String>) -> Failure {
    Failure::Env(message.into())
}

// --- schema ---

struct Schema {
    root: JsValue,
    regex: Vec<(JsString, Regex)>,
    /// The version-1 view of the same file; None on the view itself.
    version_one: Option<Box<Schema>>,
}

impl Schema {
    /// The schema a contract document is validated against: the version-1 view for a version-1 document, the file otherwise.
    fn for_contract(&self, c: &JsValue) -> &Schema {
        match &self.version_one {
            Some(view) if is_version(c, 1.0) => view,
            _ => self,
        }
    }
}

fn is_version(c: &JsValue, version: f64) -> bool {
    matches!(get(Some(c), "schema_version"), Some(JsValue::Number(n)) if *n == version)
}

/// Rebuilds `v` with the value at `path` replaced by `edit`, or dropped when it returns None. A missing path changes nothing.
fn edit_at(v: &JsValue, path: &[&str], edit: &dyn Fn(&JsValue) -> Option<JsValue>) -> JsValue {
    let (JsValue::Object(o), [key, rest @ ..]) = (v, path) else {
        return v.clone();
    };
    let mut out = JsObject::new();
    for (k, item) in o.iter() {
        let next = if *k != js(key) {
            Some(item.clone())
        } else if rest.is_empty() {
            edit(item)
        } else {
            Some(edit_at(item, rest, edit))
        };
        if let Some(next) = next {
            out.insert(k.clone(), next);
        }
    }
    JsValue::Object(out)
}

/// The version-1 contract schema: the file without the fields, definitions and conditions that only version 2 has.
fn version_one_view(root: &JsValue) -> JsValue {
    let dropped: [&[&str]; 5] = [
        &["$defs", "change_ref"],
        &["$defs", "change", "properties", "operation"],
        &["$defs", "decision", "properties", "change_refs"],
        &["$defs", "decision", "if"],
        &["$defs", "decision", "then"],
    ];
    let base = dropped
        .iter()
        .fold(root.clone(), |v, path| edit_at(&v, path, &|_| None));
    let base = edit_at(&base, &["$defs", "change", "required"], &|v| {
        let kept = list(Some(v)).iter().filter(|f| !is(Some(f), "operation"));
        Some(JsValue::Array(kept.cloned().collect()))
    });
    edit_at(&base, &["properties", "schema_version", "const"], &|_| {
        Some(JsValue::Number(1.0))
    })
}

/// loadSchema: the run-time schema file with the supported keyword subset; anything else is an environment error.
fn load_schema(skill_dir: &Path) -> Result<Schema, Failure> {
    let file = skill_dir.join("schemas/feature-contract.schema.json");
    let shown = file.display().to_string();
    let bytes = std::fs::read(&file).map_err(|e| env(format!("schema {shown}: {e}")))?;
    let rules = JsonRules {
        syntax: "",
        duplicate: "",
        range: "",
    };
    let root = parse_strict(&bytes, &rules)
        .map_err(|r| env(format!("schema {shown}: {}", r.message.to_utf8_lossy())))?;
    let mut regexes = Vec::new();
    walk_schema(&root, &root, &js(""), &shown, &mut regexes)?;
    let version_one = Schema {
        root: version_one_view(&root),
        regex: regexes.clone(),
        version_one: None,
    };
    Ok(Schema {
        root,
        regex: regexes,
        version_one: Some(Box::new(version_one)),
    })
}

fn walk_schema(
    root: &JsValue,
    s: &JsValue,
    at: &JsString,
    shown: &str,
    regexes: &mut Vec<(JsString, Regex)>,
) -> Result<(), Failure> {
    let bad = |p: &JsString, message: &str| {
        let p = if p.is_empty() {
            "/".to_string()
        } else {
            p.to_utf8_lossy()
        };
        env(format!("schema {shown} {p}: {message}"))
    };
    let JsValue::Object(o) = s else {
        return Err(bad(at, "a schema must be an object"));
    };
    for (k, v) in o.iter() {
        let p = m!(at, "/", pointer_escape(k));
        let key = k.to_utf8_lossy();
        if !SCHEMA_KEYWORDS.contains(&key.as_str()) {
            return Err(bad(
                &p,
                &format!("unsupported keyword {}", quoted(k).to_utf8_lossy()),
            ));
        }
        let type_name =
            |t: &JsValue| text(Some(t)).is_some_and(|t| SCHEMA_TYPES.iter().any(|n| *t == js(n)));
        match key.as_str() {
            "type"
                if !(type_name(v)
                    || matches!(v, JsValue::Array(ts) if !ts.is_empty() && ts.iter().all(type_name))) =>
            {
                return Err(bad(&p, "invalid type"));
            }
            "properties" | "$defs" => {
                let JsValue::Object(props) = v else {
                    return Err(bad(&p, &format!("{key} must be an object")));
                };
                for (n, sub) in props.iter() {
                    walk_schema(root, sub, &m!(p, "/", pointer_escape(n)), shown, regexes)?;
                }
            }
            "additionalProperties" if *v != JsValue::Bool(false) => {
                walk_schema(root, v, &p, shown, regexes)?
            }
            "items" | "if" | "then" => walk_schema(root, v, &p, shown, regexes)?,
            "allOf" => {
                let items = list(Some(v));
                if items.is_empty() {
                    return Err(bad(&p, "allOf must be a non-empty array"));
                }
                for (i, sub) in items.iter().enumerate() {
                    walk_schema(root, sub, &m!(p, "/", i), shown, regexes)?;
                }
            }
            "required" if !matches!(v, JsValue::Array(r) if r.iter().all(|x| matches!(x, JsValue::String(_)))) =>
            {
                return Err(bad(&p, "required must be an array of strings"));
            }
            "enum" if list(Some(v)).is_empty() => {
                return Err(bad(&p, "enum must be a non-empty array"));
            }
            "minItems" if !matches!(v, JsValue::Number(n) if n.fract() == 0.0 && *n >= 0.0) => {
                return Err(bad(&p, "minItems must be a non-negative integer"));
            }
            "pattern" => {
                let Some(pattern) = text(Some(v)) else {
                    return Err(bad(&p, "pattern must be a string"));
                };
                let compiled = Regex::with_flags(&pattern.to_utf8_lossy(), "u")
                    .map_err(|e| bad(&p, &e.to_string()))?;
                regexes.push((pattern.clone(), compiled));
            }
            "$ref" => {
                let target = text(Some(v)).filter(|r| starts_with(r, &js("#/$defs/")));
                let defs = get(Some(root), "$defs");
                let resolved = target.is_some_and(|r| {
                    is_object(defs) && member(defs, &JsString(r.0[8..].to_vec())).is_some()
                });
                if !resolved {
                    return Err(bad(
                        &p,
                        &format!("unresolvable $ref {}", tostr(Some(v)).to_utf8_lossy()),
                    ));
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn type_ok(v: &JsValue, t: &str) -> bool {
    match t {
        "object" => matches!(v, JsValue::Object(_)),
        "array" => matches!(v, JsValue::Array(_)),
        "integer" => matches!(v, JsValue::Number(n) if n.is_finite() && n.fract() == 0.0),
        "null" => matches!(v, JsValue::Null),
        "string" => matches!(v, JsValue::String(_)),
        "number" => matches!(v, JsValue::Number(_)),
        "boolean" => matches!(v, JsValue::Bool(_)),
        _ => false,
    }
}

fn type_of(v: &JsValue) -> &'static str {
    match v {
        JsValue::Null => "null",
        JsValue::Array(_) => "array",
        JsValue::Object(_) => "object",
        JsValue::String(_) => "string",
        JsValue::Number(_) => "number",
        JsValue::Bool(_) => "boolean",
    }
}

fn short_value(v: &JsValue) -> JsString {
    let s = canonical(v);
    if s.len() > 60 {
        m!(JsString(s.0[..57].to_vec()), "...")
    } else {
        s
    }
}

fn validate(
    sc: &Schema,
    v: &JsValue,
    s: &JsValue,
    at: &JsString,
    out: &mut Vec<Diag>,
    rule: &'static str,
) {
    let s_opt = Some(s);
    if let Some(r) = text(get(s_opt, "$ref"))
        && let Some(target) = member(get(Some(&sc.root), "$defs"), &JsString(r.0[8..].to_vec()))
    {
        validate(sc, v, target, at, out, rule);
    }
    if let Some(t) = get(s_opt, "type") {
        let types: Vec<String> = match t {
            JsValue::Array(ts) => ts.iter().map(|x| tostr(Some(x)).to_utf8_lossy()).collect(),
            other => vec![tostr(Some(other)).to_utf8_lossy()],
        };
        if !types.iter().any(|t| type_ok(v, t)) {
            out.push(d(
                rule,
                at.clone(),
                m!("expected type ", types.join("|"), ", got ", type_of(v)),
                None,
            ));
            return;
        }
    }
    if let Some(choices) = get(s_opt, "enum") {
        let cv = canonical(v);
        if !list(Some(choices)).iter().any(|e| canonical(e) == cv) {
            out.push(d(
                rule,
                at.clone(),
                m!(short_value(v), " is not one of ", canonical(choices)),
                None,
            ));
        }
    }
    if let Some(c) = get(s_opt, "const")
        && canonical(c) != canonical(v)
    {
        out.push(d(
            rule,
            at.clone(),
            m!("expected ", canonical(c), ", got ", short_value(v)),
            None,
        ));
    }
    if let (Some(pattern), JsValue::String(sv)) = (text(get(s_opt, "pattern")), v) {
        let re = &sc
            .regex
            .iter()
            .find(|(p, _)| p == pattern)
            .expect("pattern compiled by load_schema")
            .1;
        if !test(re, true, sv) {
            out.push(d(
                rule,
                at.clone(),
                m!(short_value(v), " does not match ", pattern),
                None,
            ));
        }
    }
    if let JsValue::Array(items) = v {
        if let Some(JsValue::Number(min)) = get(s_opt, "minItems")
            && (items.len() as f64) < *min
        {
            out.push(d(
                rule,
                at.clone(),
                m!(
                    "expected at least ",
                    number_text(*min),
                    " items, got ",
                    items.len()
                ),
                None,
            ));
        }
        if let Some(item_schema) = get(s_opt, "items") {
            for (i, item) in items.iter().enumerate() {
                validate(sc, item, item_schema, &m!(at, "/", i), out, rule);
            }
        }
    }
    if let JsValue::Object(o) = v {
        for k in list(get(s_opt, "required")) {
            let k = tostr(Some(k));
            if !o.contains_key(&k) {
                out.push(d(
                    rule,
                    m!(at, "/", pointer_escape(&k)),
                    js("missing required field"),
                    None,
                ));
            }
        }
        let props = get(s_opt, "properties");
        let additional = get(s_opt, "additionalProperties");
        for (k, item) in o.iter() {
            let child = m!(at, "/", pointer_escape(k));
            if let Some(prop) =
                member(props, k).filter(|_| matches!(props, Some(JsValue::Object(_))))
            {
                validate(sc, item, prop, &child, out, rule);
            } else if additional == Some(&JsValue::Bool(false)) {
                out.push(d(rule, child, js("unexpected field"), None));
            } else if let Some(extra @ JsValue::Object(_)) = additional {
                validate(sc, item, extra, &child, out, rule);
            }
        }
    }
    if let (Some(cond), Some(then)) = (get(s_opt, "if"), get(s_opt, "then")) {
        let mut probe = Vec::new();
        validate(sc, v, cond, at, &mut probe, rule);
        if probe.is_empty() {
            validate(sc, v, then, at, out, rule);
        }
    }
    for sub in list(get(s_opt, "allOf")) {
        validate(sc, v, sub, at, out, rule);
    }
}

fn def<'a>(sc: &'a Schema, name: &str) -> &'a JsValue {
    get(get(Some(&sc.root), "$defs"), name).unwrap_or(&JsValue::Null)
}

// --- decisions.jsonl ---

struct Journal {
    records: Vec<JsValue>,
    diags: Vec<Diag>,
}

/// readJournal: optional ledger prefix check, then one strict JSON record per line, validated against the schema.
fn read_journal(buf: &[u8], sc: &Schema, ledger: Option<(usize, String)>) -> Journal {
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
fn read_journal_file(file: Option<&OsString>, sc: &Schema) -> Result<Vec<JsValue>, Failure> {
    let Some(file) = file.filter(|f| !f.is_empty() && Path::new(f).exists()) else {
        return Ok(Vec::new());
    };
    let journal = read_journal(&read_bytes(file)?, sc, None);
    if !journal.diags.is_empty() {
        return Err(Failure::Rejected(journal.diags));
    }
    Ok(journal.records)
}

fn scoped_decisions<'a>(records: &'a [JsValue], target: &str) -> Vec<&'a JsValue> {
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

// --- files of the worktree or the baseline tree ---

#[derive(Clone)]
enum FileState {
    Ok(Vec<u8>),
    Missing,
    Outside,
}

/// What a path names in the worktree or the baseline tree. A symlink is a file, as in a git tree.
#[derive(Clone, Copy, PartialEq)]
enum TreeEntry {
    Absent,
    File,
    Other,
}

struct Files {
    root: PathBuf,
    baseline: Option<String>,
    cache: HashMap<String, FileState>,
}

impl Files {
    fn new(worktree: &OsString, baseline: Option<String>) -> Result<Files, Failure> {
        let root = std::fs::canonicalize(worktree)
            .map_err(|e| env(format!("worktree {}: {e}", worktree.to_string_lossy())))?;
        Ok(Files {
            root,
            baseline,
            cache: HashMap::new(),
        })
    }

    fn git(&self, args: &[&str]) -> Result<Vec<u8>, Failure> {
        let out = Command::new("git")
            .arg("-C")
            .arg(&self.root)
            .args(args)
            .stdin(std::process::Stdio::null())
            .output()
            .map_err(|e| env(format!("git {}: {e}", args.join(" "))))?;
        if !out.status.success() {
            return Err(env(format!(
                "git {}: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            )));
        }
        Ok(out.stdout)
    }

    fn state(&mut self, rel: &str) -> Result<FileState, Failure> {
        if let Some(s) = self.cache.get(rel) {
            return Ok(s.clone());
        }
        let abs = self.root.join(rel);
        let mut probe = abs.clone();
        while probe != self.root && std::fs::symlink_metadata(&probe).is_err() {
            probe = probe.parent().map(Path::to_path_buf).unwrap_or_default();
        }
        let real = std::fs::canonicalize(&probe).ok();
        let result = if real.as_ref().is_some_and(|r| !r.starts_with(&self.root)) {
            FileState::Outside
        } else if let Some(base) = self.baseline.clone() {
            let listing = self.git(&["ls-tree", "-z", &base, "--", rel])?;
            let mode = listing.split(|&b| b == b' ').next().unwrap_or_default();
            let entry_ok = regex(r"^([0-9]+) [a-z]+ [0-9a-f]+\t", "")
                .find(&String::from_utf8_lossy(&listing))
                .is_some();
            if entry_ok && (mode == b"100644" || mode == b"100755") {
                FileState::Ok(self.git(&["cat-file", "-p", &format!("{base}:{rel}")])?)
            } else {
                FileState::Missing
            }
        } else {
            match real {
                Some(r) if probe == abs && r.is_file() => {
                    std::fs::read(&r).map_or(FileState::Missing, FileState::Ok)
                }
                _ => FileState::Missing,
            }
        };
        self.cache.insert(rel.to_string(), result.clone());
        Ok(result)
    }

    /// The entry of any type at `rel`; state() reports only regular files.
    fn entry(&self, rel: &str) -> Result<TreeEntry, Failure> {
        let Some(base) = &self.baseline else {
            return Ok(match std::fs::symlink_metadata(self.root.join(rel)) {
                Err(_) => TreeEntry::Absent,
                Ok(m) if m.is_dir() => TreeEntry::Other,
                Ok(_) => TreeEntry::File,
            });
        };
        let listing = self.git(&["ls-tree", "-z", base, "--", &format!(":(literal){rel}")])?;
        let mode = listing.split(|&b| b == b' ').next().unwrap_or_default();
        Ok(match mode {
            b"" => TreeEntry::Absent,
            b"100644" | b"100755" | b"120000" => TreeEntry::File,
            _ => TreeEntry::Other,
        })
    }
}

fn canonical_path(p: &JsString, allow_trailing_slash: bool) -> bool {
    let mut q = p.0.as_slice();
    if allow_trailing_slash && q.last() == Some(&u16::from(b'/')) {
        q = &q[..q.len() - 1];
    }
    !q.is_empty()
        && q.split(|&u| u == u16::from(b'/'))
            .all(|seg| !seg.is_empty() && seg != [0x2e] && seg != [0x2e, 0x2e])
}

fn line_count(bytes: &[u8]) -> usize {
    let n = bytes.iter().filter(|&&b| b == b'\n').count();
    if bytes.last().is_some_and(|&b| b != b'\n') {
        n + 1
    } else {
        n
    }
}

// --- check ---

struct CheckOpts {
    stage: String,
    feature_id: JsString,
    worktree: OsString,
    baseline_tree: Option<String>,
    journal: Option<OsString>,
    request_text: JsString,
    /// The stored contract a candidate replaces, Null for a first contract; None leaves the version transition rule off.
    before: Option<JsValue>,
    /// Base tree of change operations; None falls back to baseline_tree, then the worktree.
    operations_tree: Option<String>,
}

fn record_id_at(c: &JsValue, pointer: &JsString) -> Option<JsValue> {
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

fn placeholder_diags(v: &JsValue, at: &JsString, re: &Regex, out: &mut Vec<Diag>) {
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

fn under(pointer: &JsString, section: &str) -> bool {
    *pointer == m!("/", section) || starts_with(pointer, &m!("/", section, "/"))
}

fn shape_diags(c: &JsValue, stage: &str, sc: &Schema) -> Vec<Diag> {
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
fn refs_of(rec: &JsValue) -> Vec<(JsString, JsString)> {
    let mut found = Vec::new();
    let r = Some(rec);
    for f in [
        "source_refs",
        "user_decision_refs",
        "user_decision_ref",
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

fn ids_of<'a>(records: impl Iterator<Item = &'a JsValue>, field: &str) -> HashSet<JsString> {
    records
        .flat_map(|r| list(get(Some(r), field)).iter().map(|v| tostr(Some(v))))
        .collect()
}

fn id_of(r: &JsValue) -> JsString {
    tostr(get(Some(r), "id"))
}

/// Indexes of the units that list each id in `field`, in unit order.
fn owners(units: &[JsValue], field: &str) -> HashMap<JsString, Vec<usize>> {
    let mut owned: HashMap<JsString, Vec<usize>> = HashMap::new();
    for (ui, u) in units.iter().enumerate() {
        for id in list(get(Some(u), field)) {
            owned.entry(tostr(Some(id))).or_default().push(ui);
        }
    }
    owned
}

/// Whether a change covers `path`: the EXACT_FILE path itself, or a path below the NEW_FILE_ROOT.
fn change_covers(ch: &JsValue, path: &JsString) -> bool {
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

struct Rec<'a> {
    kind: &'static str,
    rec: &'a JsValue,
    at: JsString,
    id: JsString,
}

#[allow(clippy::too_many_lines)]
fn relation_diags(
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
fn check_contract(c: &JsValue, o: &CheckOpts, sc: &Schema) -> Result<Vec<Diag>, Failure> {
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
fn mark_stale(diags: &mut [Diag], c: &JsValue, base: &JsValue) {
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

// --- diff ---

/// One diff entry; `id` is Some(None) for a record whose id is undefined, None for a section-level entry.
struct Change {
    id: Option<Option<JsValue>>,
    path: JsString,
    op: &'static str,
}

fn record_key(r: &JsValue) -> Result<Option<JsValue>, Failure> {
    match r {
        JsValue::Null => Err(env("Cannot read properties of null (reading 'id')")),
        _ => Ok(get(Some(r), "id").cloned()),
    }
}

/// SameValueZero of two ids as Map keys (objects never match another value).
fn same_key(a: &Option<JsValue>, b: &Option<JsValue>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(JsValue::Object(_) | JsValue::Array(_)), _)
        | (_, Some(JsValue::Object(_) | JsValue::Array(_))) => false,
        (Some(x), Some(y)) => canonical(x) == canonical(y),
        _ => false,
    }
}

fn own_keys(r: &JsValue) -> Vec<JsString> {
    match r {
        JsValue::Object(o) => o.iter().map(|(k, _)| k.clone()).collect(),
        _ => Vec::new(),
    }
}

/// diffRecordArrays: REMOVE/MODIFY in before order, ADD in after order.
fn diff_record_arrays(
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

fn require_has_target(v: &JsValue) -> Result<(), Failure> {
    match v {
        JsValue::Null => Err(env("Cannot convert undefined or null to object")),
        _ => Ok(()),
    }
}

fn section_records<'a>(x: &'a JsValue, sec: &str, arr: Option<&str>) -> &'a [JsValue] {
    let v = get(Some(x), sec);
    list(match arr {
        Some(a) => get(v, a),
        None => v,
    })
}

/// diffContracts: root fields, section presence and per-record field changes.
fn diff_contracts(a: &JsValue, b: &JsValue) -> Result<Vec<Change>, Failure> {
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
fn changes_canon(changes: &[Change]) -> JsString {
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

fn diff_closures(a: &JsValue, b: &JsValue) -> Result<JsString, Failure> {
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

// --- ownership ---

struct Location {
    sec: &'static str,
    at: JsString,
}

/// recordLocations: id → section and pointer; a later record with the same id wins.
fn record_locations(c: &JsValue) -> Result<Vec<(Option<JsValue>, Location)>, Failure> {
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

fn locate<'a>(
    locations: &'a [(Option<JsValue>, Location)],
    key: &Option<JsValue>,
) -> Option<&'a Location> {
    locations
        .iter()
        .find(|(k, _)| same_key(k, key))
        .map(|(_, l)| l)
}

struct Item {
    id: Option<JsValue>,
    sec: Option<JsString>,
    pointer: JsString,
    op: &'static str,
}

fn diff_items(before: &JsValue, after: &JsValue) -> Result<Vec<Item>, Failure> {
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

fn derived_scope(c: Option<&JsValue>) -> JsString {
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

struct OwnershipOpts {
    role: String,
    target: String,
    design_accepted: bool,
    request_frozen: Option<JsValue>,
    doc_gap_base: Option<JsValue>,
    gap_keys: Vec<JsString>,
}

fn request_frozen_diags(frozen: &JsValue, request: Option<&JsValue>, out: &mut Vec<Diag>) {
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

fn ownership_diags(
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

// --- refs ---

fn resolve_field_path(rec: &JsValue, field_path: &JsString) -> bool {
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

struct RefsOpts {
    worktree: OsString,
    journal: Option<OsString>,
    diff: Option<JsValue>,
}

#[allow(clippy::too_many_lines)]
fn refs_diags(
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

// --- CLI ---

fn lines_of(diags: &[Diag]) -> Vec<u8> {
    diags
        .iter()
        .flat_map(|x| x.line().to_utf8_lossy().into_bytes())
        .collect()
}

fn usage(text: &str) -> Failure {
    env(format!("usage: {text}"))
}

/// The installed skill directory: <skill>/bin/feature-contract → <skill> (the JS read ../schemas next to itself).
fn skill_dir() -> PathBuf {
    let exe = std::env::current_exe()
        .and_then(std::fs::canonicalize)
        .unwrap_or_default();
    exe.parent()
        .and_then(Path::parent)
        .map(Path::to_path_buf)
        .unwrap_or_default()
}

fn lossy(v: Option<&OsString>) -> Option<String> {
    v.map(|s| s.to_string_lossy().into_owned())
}

pub(crate) fn run(command: &str, args: &[OsString]) -> Result<Vec<u8>, Failure> {
    match command {
        "check" => {
            let text = "check --stage DESIGN|IMPL --feature-id <id> --worktree <dir> [--baseline-tree <sha>] [--journal <file>] [--request-txt <file>] [--stale-base <current.json>] [--before <stored.json|->] [--operations-tree <tree>] <contract.json>";
            let (opts, rest) = parse_args(
                args,
                &[
                    ("stage", false),
                    ("feature-id", false),
                    ("worktree", false),
                    ("baseline-tree", false),
                    ("journal", false),
                    ("request-txt", false),
                    ("stale-base", false),
                    ("before", false),
                    ("operations-tree", false),
                ],
            )?;
            let file = one_path(rest, text)?;
            let stage = opts.text("stage").unwrap_or_default();
            if !(stage == "DESIGN" || stage == "IMPL")
                || opts.truthy("feature-id").is_none()
                || opts.truthy("worktree").is_none()
            {
                return Err(usage(text));
            }
            let mut request_text = JsString::default();
            if let Some(req) = opts.truthy("request-txt") {
                let bytes = read_bytes(req)?;
                match std::str::from_utf8(&bytes) {
                    Ok(t) => request_text = js(t),
                    Err(_) => {
                        return Err(Failure::Rejected(vec![d(
                            "EVIDENCE_REQUEST_TXT",
                            js(""),
                            js("request.txt is not valid UTF-8"),
                            None,
                        )]));
                    }
                }
            }
            let c = read_contract_json(&file)?;
            let sc = load_schema(&skill_dir())?;
            let o = CheckOpts {
                stage,
                feature_id: js(&opts.text("feature-id").unwrap_or_default()),
                worktree: opts.truthy("worktree").cloned().unwrap_or_default(),
                baseline_tree: lossy(opts.truthy("baseline-tree")),
                journal: opts.truthy("journal").cloned(),
                request_text,
                before: match opts.truthy("before") {
                    Some(f) if f == "-" => Some(JsValue::Null),
                    f => f.map(read_contract_json).transpose()?,
                },
                operations_tree: lossy(opts.truthy("operations-tree")),
            };
            let mut diags = check_contract(&c, &o, &sc)?;
            if let Some(base) = opts.truthy("stale-base") {
                mark_stale(&mut diags, &c, &read_contract_json(base)?);
            }
            if diags.iter().any(|x| !x.stale) {
                return Err(Failure::Rejected(diags));
            }
            Ok(lines_of(&diags))
        }
        "ownership" => {
            let text = "ownership --role ORCHESTRATOR|DESIGNER --target design|impl [--request-frozen <file>] [--design-accepted 0|1] [--doc-gap-base <file> --gap-keys <k,...>] <before.json|-> <after.json>";
            let (opts, rest) = parse_args(
                args,
                &[
                    ("role", false),
                    ("target", false),
                    ("request-frozen", false),
                    ("design-accepted", false),
                    ("doc-gap-base", false),
                    ("gap-keys", false),
                ],
            )?;
            let role = opts.text("role").unwrap_or_default();
            let target = opts.text("target").unwrap_or_default();
            let accepted = opts.text("design-accepted");
            let dash = rest.first().is_some_and(|r| r == "-");
            if rest.len() != 2
                || !(role == "ORCHESTRATOR" || role == "DESIGNER")
                || !(target == "design" || target == "impl")
                || !matches!(accepted.as_deref(), None | Some("0" | "1"))
                || opts.value("doc-gap-base").is_none() != opts.value("gap-keys").is_none()
                || (role == "DESIGNER" && dash)
            {
                return Err(usage(text));
            }
            let before = if dash {
                None
            } else {
                Some(read_contract_json(&rest[0])?)
            };
            let after = read_contract_json(&rest[1])?;
            let o = OwnershipOpts {
                role,
                target,
                design_accepted: accepted.as_deref() == Some("1"),
                request_frozen: opts
                    .truthy("request-frozen")
                    .map(read_contract_json)
                    .transpose()?,
                doc_gap_base: opts
                    .truthy("doc-gap-base")
                    .map(read_contract_json)
                    .transpose()?,
                gap_keys: opts
                    .text("gap-keys")
                    .unwrap_or_default()
                    .split(',')
                    .filter(|k| !k.is_empty())
                    .map(js)
                    .collect(),
            };
            let diags = ownership_diags(before.as_ref(), &after, &o)?;
            if !diags.is_empty() {
                return Err(Failure::Rejected(diags));
            }
            Ok(Vec::new())
        }
        "diff" => {
            let (opts, rest) = parse_args(args, &[("closure", true)])?;
            if rest.len() != 2 {
                return Err(env(
                    "usage: diff <a.json> <b.json> | diff --closure <a-dir> <b-dir>",
                ));
            }
            let out = if opts.flag("closure") {
                let read = |dir: &OsString| -> Result<JsValue, Failure> {
                    let mut o = JsObject::new();
                    o.insert(
                        js("local"),
                        read_contract_json(&Path::new(dir).join("local.json").into_os_string())?,
                    );
                    o.insert(
                        js("global"),
                        read_contract_json(&Path::new(dir).join("global.json").into_os_string())?,
                    );
                    Ok(JsValue::Object(o))
                };
                diff_closures(&read(&rest[0])?, &read(&rest[1])?)?
            } else {
                changes_canon(&diff_contracts(
                    &read_contract_json(&rest[0])?,
                    &read_contract_json(&rest[1])?,
                )?)
            };
            Ok(format!("{}\n", out.to_utf8_lossy()).into_bytes())
        }
        "refs" => {
            let text = "refs --stage design|impl|review --worktree <dir> [--journal <f>] [--request-txt <f>] [--diff <diff.json>] <contract.json> <spec-review.json|impl-review.json>";
            let (opts, rest) = parse_args(
                args,
                &[
                    ("stage", false),
                    ("worktree", false),
                    ("journal", false),
                    ("request-txt", false),
                    ("diff", false),
                ],
            )?;
            let stage = opts.text("stage").unwrap_or_default();
            if rest.len() != 2
                || !["design", "impl", "review"].contains(&stage.as_str())
                || opts.truthy("worktree").is_none()
            {
                return Err(usage(text));
            }
            let c = read_contract_json(&rest[0])?;
            let review = read_contract_json(&rest[1])?;
            let o = RefsOpts {
                worktree: opts.truthy("worktree").cloned().unwrap_or_default(),
                journal: opts.value("journal").cloned(),
                diff: opts.truthy("diff").map(read_contract_json).transpose()?,
            };
            let sc = load_schema(&skill_dir())?;
            let diags = refs_diags(&stage, &c, &review, &o, &sc)?;
            if !diags.is_empty() {
                return Err(Failure::Rejected(diags));
            }
            Ok(Vec::new())
        }
        _ => journal_command(args),
    }
}

fn journal_command(args: &[OsString]) -> Result<Vec<u8>, Failure> {
    let text = "journal --view all|design|impl [--ledger-lines N --ledger-sha S] <decisions.jsonl>";
    let (opts, rest) = parse_args(
        args,
        &[
            ("view", false),
            ("ledger-lines", false),
            ("ledger-sha", false),
        ],
    )?;
    let file = one_path(rest, text)?;
    let view = opts.text("view").unwrap_or_default();
    if !["all", "design", "impl"].contains(&view.as_str()) {
        return Err(usage(text));
    }
    let lines = opts.text("ledger-lines");
    if lines.is_none() != opts.value("ledger-sha").is_none()
        || lines
            .as_ref()
            .is_some_and(|n| n.is_empty() || !n.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err(usage(text));
    }
    let ledger = lines.map(|n| {
        (
            n.parse::<usize>().unwrap_or(usize::MAX),
            opts.text("ledger-sha").unwrap_or_default(),
        )
    });
    let bytes = read_bytes(&file)?;
    let sc = load_schema(&skill_dir())?;
    let journal = read_journal(&bytes, &sc, ledger);
    if !journal.diags.is_empty() {
        return Err(Failure::Rejected(journal.diags));
    }
    let view: Vec<JsValue> = if view == "all" {
        journal.records
    } else {
        scoped_decisions(&journal.records, &view)
            .into_iter()
            .cloned()
            .collect()
    };
    Ok(format!("{}\n", canonical(&JsValue::Array(view)).to_utf8_lossy()).into_bytes())
}

// Declared after the m! macro so the derived outputs can use it.
pub(crate) mod derive;
mod structure;

#[cfg(test)]
mod tests {
    use super::*;

    fn without_descriptions(v: &JsValue) -> JsValue {
        match v {
            JsValue::Object(o) => {
                let mut out = JsObject::new();
                for (k, item) in o.iter() {
                    if !(*k == js("description") && matches!(item, JsValue::String(_))) {
                        out.insert(k.clone(), without_descriptions(item));
                    }
                }
                JsValue::Object(out)
            }
            JsValue::Array(items) => {
                JsValue::Array(items.iter().map(without_descriptions).collect())
            }
            _ => v.clone(),
        }
    }

    /// Version-1 documents keep the frozen schema, including the order validation walks it in.
    #[test]
    fn version_one_view_equals_the_frozen_schema() {
        let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let read = |rel: &str| {
            let file = repo.join(rel).join("schemas/feature-contract.schema.json");
            let bytes = std::fs::read(&file).expect("schema file");
            let rules = JsonRules {
                syntax: "",
                duplicate: "",
                range: "",
            };
            let Ok(root) = parse_strict(&bytes, &rules) else {
                panic!("{} does not parse", file.display());
            };
            root
        };
        let view = version_one_view(&read(".claude/skills/feature"));
        let frozen = read("tests/reference-js/e596faf");
        assert_eq!(
            stringify(&without_descriptions(&view), None).to_utf8_lossy(),
            stringify(&without_descriptions(&frozen), None).to_utf8_lossy()
        );
    }
}
