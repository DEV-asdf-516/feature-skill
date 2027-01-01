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
mod check;
mod coverage;
pub(crate) mod derive;
mod diff;
mod files;
mod journal;
mod ownership;
mod refs;
mod schema;
mod structure;
use check::*;
use diff::*;
use files::*;
use journal::*;
use ownership::*;
use refs::*;
use schema::*;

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
