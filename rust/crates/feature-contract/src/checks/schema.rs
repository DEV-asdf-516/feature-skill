//! Contract schema: loading, the version 1 view, and validation of a value against a schema node.

use super::*;

pub(super) struct Schema {
    pub(super) root: JsValue,
    regex: Vec<(JsString, Regex)>,
    /// The version-1 view of the same file; None on the view itself.
    version_one: Option<Box<Schema>>,
}

impl Schema {
    /// The schema a contract document is validated against: the version-1 view for a version-1 document, the file otherwise.
    pub(super) fn for_contract(&self, c: &JsValue) -> &Schema {
        match &self.version_one {
            Some(view) if is_version(c, 1.0) => view,
            _ => self,
        }
    }
}

pub(super) fn is_version(c: &JsValue, version: f64) -> bool {
    matches!(get(Some(c), "schema_version"), Some(JsValue::Number(n)) if *n == version)
}

/// Rebuilds `v` with the value at `path` replaced by `edit`, or dropped when it returns None. A missing path changes nothing.
pub(super) fn edit_at(
    v: &JsValue,
    path: &[&str],
    edit: &dyn Fn(&JsValue) -> Option<JsValue>,
) -> JsValue {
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
pub(super) fn version_one_view(root: &JsValue) -> JsValue {
    let dropped: [&[&str]; 6] = [
        &["$defs", "change_ref"],
        &["$defs", "design_contract", "properties", "user_action_ref"],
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
pub(super) fn load_schema(skill_dir: &Path) -> Result<Schema, Failure> {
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

pub(super) fn walk_schema(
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

pub(super) fn type_ok(v: &JsValue, t: &str) -> bool {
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

pub(super) fn type_of(v: &JsValue) -> &'static str {
    match v {
        JsValue::Null => "null",
        JsValue::Array(_) => "array",
        JsValue::Object(_) => "object",
        JsValue::String(_) => "string",
        JsValue::Number(_) => "number",
        JsValue::Bool(_) => "boolean",
    }
}

pub(super) fn short_value(v: &JsValue) -> JsString {
    let s = canonical(v);
    if s.len() > 60 {
        m!(JsString(s.0[..57].to_vec()), "...")
    } else {
        s
    }
}

pub(super) fn validate(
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

pub(super) fn def<'a>(sc: &'a Schema, name: &str) -> &'a JsValue {
    get(get(Some(&sc.root), "$defs"), name).unwrap_or(&JsValue::Null)
}
