//! JavaScript value access and formatting helpers that reproduce the reference runtime's
//! property reads, template-literal strings, Date.toISOString and Node error wording.

use std::path::Path;

use feature_runtime_core::{JsObject, JsString, JsValue, number_text, stringify};

pub fn js(s: &str) -> JsString {
    JsString::from(s)
}

pub fn jstr(s: &str) -> JsValue {
    JsValue::String(js(s))
}

pub fn obj(entries: Vec<(&str, JsValue)>) -> JsValue {
    let mut o = JsObject::new();
    for (k, v) in entries {
        o.insert(js(k), v);
    }
    JsValue::Object(o)
}

/// `v?.[key]` for plain objects (arrays and primitives have no such own data here).
pub fn get<'a>(v: Option<&'a JsValue>, key: &str) -> Option<&'a JsValue> {
    match v {
        Some(JsValue::Object(o)) => o.get(&js(key)),
        _ => None,
    }
}

/// `v ?? null`.
pub fn or_null(v: Option<&JsValue>) -> JsValue {
    v.cloned().unwrap_or(JsValue::Null)
}

pub fn text(v: Option<&JsValue>) -> Option<&JsString> {
    match v {
        Some(JsValue::String(s)) => Some(s),
        _ => None,
    }
}

pub fn is(v: Option<&JsValue>, lit: &str) -> bool {
    text(v).is_some_and(|s| *s == js(lit))
}

pub fn truthy(v: Option<&JsValue>) -> bool {
    match v {
        None | Some(JsValue::Null) => false,
        Some(JsValue::Bool(b)) => *b,
        Some(JsValue::Number(n)) => *n != 0.0 && !n.is_nan(),
        Some(JsValue::String(s)) => !s.is_empty(),
        Some(_) => true,
    }
}

pub fn number(v: Option<&JsValue>) -> Option<f64> {
    match v {
        Some(JsValue::Number(n)) => Some(*n),
        _ => None,
    }
}

/// Number.isFinite.
pub fn finite(v: Option<&JsValue>) -> Option<f64> {
    number(v).filter(|n| n.is_finite())
}

/// Number.isInteger.
pub fn integer(v: Option<&JsValue>) -> Option<f64> {
    finite(v).filter(|n| n.fract() == 0.0)
}

/// Strict equality of two possibly undefined values (objects and arrays never equal another value).
pub fn same(a: Option<&JsValue>, b: Option<&JsValue>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(JsValue::Null), Some(JsValue::Null)) => true,
        (Some(JsValue::Bool(x)), Some(JsValue::Bool(y))) => x == y,
        (Some(JsValue::Number(x)), Some(JsValue::Number(y))) => x == y,
        (Some(JsValue::String(x)), Some(JsValue::String(y))) => x == y,
        _ => false,
    }
}

/// String(v) as a template literal renders it; None is `undefined`.
pub fn tostr(v: Option<&JsValue>) -> JsString {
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

/// String(v ?? '').
pub fn tostr_or_empty(v: Option<&JsValue>) -> JsString {
    match v {
        None | Some(JsValue::Null) => JsString::default(),
        v => tostr(v),
    }
}

/// clip(s, n): at most n UTF-16 units plus a `…(+rest)` marker.
pub fn clip(s: &JsString, n: usize) -> JsString {
    if s.len() <= n {
        return s.clone();
    }
    let mut out = JsString(s.0[..n].to_vec());
    out.push_str(&format!("…(+{})", s.len() - n));
    out
}

pub fn clip_v(v: Option<&JsValue>, n: usize) -> JsString {
    clip(&tostr_or_empty(v), n)
}

/// JSON.stringify(v) as text; undefined renders as `undefined` in a template.
pub fn json(v: Option<&JsValue>) -> JsString {
    match v {
        None => js("undefined"),
        Some(v) => stringify(v, None),
    }
}

pub fn is_js_space(u: u16) -> bool {
    matches!(u, 0x09..=0x0d | 0x20 | 0xa0 | 0x1680 | 0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff)
}

pub fn js_trim(s: &JsString) -> JsString {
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

pub fn is_blank(s: &JsString) -> bool {
    s.0.iter().all(|&u| is_js_space(u))
}

/// Date.prototype.toISOString of the current time.
pub fn now_iso() -> String {
    let d = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    let ms = d.as_millis() as i64;
    let (days, rem) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        rem / 3_600_000,
        rem / 60_000 % 60,
        rem / 1000 % 60,
        rem % 1000
    )
}

pub fn now_v() -> JsValue {
    jstr(&now_iso())
}

pub fn errno_name(e: &std::io::Error) -> String {
    let name = match e.raw_os_error() {
        Some(libc::ENOENT) => "ENOENT",
        Some(libc::EACCES) => "EACCES",
        Some(libc::EPERM) => "EPERM",
        Some(libc::EISDIR) => "EISDIR",
        Some(libc::ENOTDIR) => "ENOTDIR",
        Some(libc::EEXIST) => "EEXIST",
        Some(libc::ENOSPC) => "ENOSPC",
        Some(libc::EROFS) => "EROFS",
        Some(libc::EMFILE) => "EMFILE",
        Some(libc::ELOOP) => "ELOOP",
        Some(libc::ENAMETOOLONG) => "ENAMETOOLONG",
        Some(libc::ENOEXEC) => "ENOEXEC",
        _ => return format!("E{}", e.raw_os_error().unwrap_or(0)),
    };
    name.to_string()
}

/// Node's fs error message: "<CODE>: <description>, <syscall> '<path>'".
pub fn fs_message(e: &std::io::Error, syscall: &str, path: &str) -> String {
    let desc = match e.raw_os_error() {
        Some(libc::ENOENT) => "no such file or directory",
        Some(libc::EACCES) => "permission denied",
        Some(libc::EISDIR) => "illegal operation on a directory",
        Some(libc::ENOTDIR) => "not a directory",
        _ => return format!("{}: {e}, {syscall} '{path}'", errno_name(e)),
    };
    format!("{}: {desc}, {syscall} '{path}'", errno_name(e))
}

/// Node path.join(a, b): lexical normalization keeping a trailing slash.
pub fn path_join(a: &str, b: &str) -> String {
    let full = match (a.is_empty(), b.is_empty()) {
        (true, true) => return ".".to_string(),
        (false, true) => a.to_string(),
        (true, false) => b.to_string(),
        (false, false) => format!("{a}/{b}"),
    };
    let absolute = full.starts_with('/');
    let mut segs: Vec<&str> = Vec::new();
    for seg in full.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                if segs.last().is_some_and(|s| *s != "..") {
                    segs.pop();
                } else if !absolute {
                    segs.push("..");
                }
            }
            s => segs.push(s),
        }
    }
    let mut out = segs.join("/");
    if absolute {
        out.insert(0, '/');
    } else if out.is_empty() {
        out.push('.');
    }
    if full.ends_with('/') && !out.ends_with('/') {
        out.push('/');
    }
    out
}

/// sameReal: realpath of both (the path itself when it does not resolve), compared as text.
pub fn same_real(a: &str, b: &str) -> bool {
    let r = |p: &str| {
        std::fs::canonicalize(Path::new(p))
            .map(|x| x.to_string_lossy().into_owned())
            .unwrap_or_else(|_| p.to_string())
    };
    r(a) == r(b)
}
