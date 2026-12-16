use std::ffi::OsString;
use std::io::Write as _;
use std::process::ExitCode;

use feature_runtime_core::{
    JsObject, JsString, JsValue, JsonRules, canonical, is_in_range, number_text, parse_strict,
    pointer_escape, sha256_hex, stringify,
};
use toon_format::{DecodeOptions, Delimiter, EncodeOptions, Indent};

mod checks;
mod times;

const KIND: &str = "feature-contract";
const CONTRACT_JSON_RULES: JsonRules = JsonRules {
    syntax: "SHAPE_JSON_SYNTAX",
    duplicate: "SHAPE_DUPLICATE_KEY",
    range: "SHAPE_NUMBER_RANGE",
};

/// One exit-2 diagnostic line: {rule, pointer, id?, message, path?, units?, stale?}.
#[derive(Default)]
struct Diag {
    rule: &'static str,
    pointer: JsString,
    message: JsString,
    id: Option<JsValue>,
    /// File path and unit ids the diagnostic concerns; only the version-2 rules set them.
    path: Option<JsString>,
    units: Vec<JsString>,
    stale: bool,
}

fn diag(rule: &'static str, pointer: JsString, message: &str) -> Diag {
    Diag {
        rule,
        pointer,
        message: JsString::from(message),
        ..Diag::default()
    }
}

impl Diag {
    fn line(&self) -> JsString {
        let mut o = JsObject::new();
        o.insert(
            JsString::from("rule"),
            JsValue::String(JsString::from(self.rule)),
        );
        o.insert(
            JsString::from("pointer"),
            JsValue::String(self.pointer.clone()),
        );
        if let Some(id) = &self.id {
            o.insert(JsString::from("id"), id.clone());
        }
        o.insert(
            JsString::from("message"),
            JsValue::String(self.message.clone()),
        );
        if let Some(path) = &self.path {
            o.insert(JsString::from("path"), JsValue::String(path.clone()));
        }
        if !self.units.is_empty() {
            let units = self.units.iter().cloned().map(JsValue::String);
            o.insert(JsString::from("units"), JsValue::Array(units.collect()));
        }
        if self.stale {
            o.insert(JsString::from("stale"), JsValue::Bool(true));
        }
        let mut line = stringify(&JsValue::Object(o), None);
        line.push_str("\n");
        line
    }
}

enum Failure {
    /// Exit 2: diagnostics on stdout.
    Rejected(Vec<Diag>),
    /// Exit 1: one "[feature-contract] <message>" line on stderr.
    Env(String),
}

impl From<Vec<Diag>> for Failure {
    fn from(diags: Vec<Diag>) -> Self {
        Failure::Rejected(diags)
    }
}

fn read_bytes(file: &OsString) -> Result<Vec<u8>, Failure> {
    std::fs::read(file)
        .map_err(|e| Failure::Env(format!("cannot read {}: {e}", file.to_string_lossy())))
}

fn read_contract_json(file: &OsString) -> Result<JsValue, Failure> {
    parse_strict(&read_bytes(file)?, &CONTRACT_JSON_RULES).map_err(|r| {
        Failure::Rejected(vec![Diag {
            rule: r.rule,
            pointer: r.pointer,
            message: r.message,
            ..Diag::default()
        }])
    })
}

// --- TOON adapter: one pinned toon-format call per decode/encode plus the JS pre/post checks ---

fn decode_options() -> DecodeOptions {
    DecodeOptions::new()
        .with_strict(true)
        .with_indent(Indent::Spaces(2))
}

fn encode_options() -> EncodeOptions {
    EncodeOptions::new()
        .with_indent(Indent::Spaces(2))
        .with_delimiter(Delimiter::Comma)
}

/// String.prototype.trim whitespace (WhiteSpace and LineTerminator of ECMAScript).
fn is_js_whitespace(c: char) -> bool {
    matches!(
        c,
        '\t' | '\n' | '\u{0b}' | '\u{0c}' | '\r' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200a}'
                | '\u{2028}'
                | '\u{2029}'
                | '\u{202f}'
                | '\u{205f}'
                | '\u{3000}'
                | '\u{feff}'
    )
}

/// Index of the first `target` outside double quotes at or after `from` (quotes honour backslash escapes).
fn find_unquoted(s: &str, target: u8, from: usize) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut in_quotes = false;
    let mut i = from;
    while i < bytes.len() {
        let b = bytes[i];
        if in_quotes && b == b'\\' {
            i += 2;
            continue;
        }
        if b == b'"' {
            in_quotes = !in_quotes;
        } else if b == target && !in_quotes {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Byte ranges (relative to `s`) of the space-trimmed segments of `s` split on unquoted `delim`.
fn split_values(s: &str, delim: u8) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut start = 0;
    loop {
        let end = find_unquoted(s, delim, start).unwrap_or(s.len());
        let seg = &s[start..end];
        let lead = seg.len() - seg.trim_start_matches(' ').len();
        let trail = seg.len() - seg.trim_end_matches(' ').len();
        if lead < seg.len() {
            out.push((start + lead, end - trail));
        }
        if end == s.len() {
            return out;
        }
        start = end + 1;
    }
}

/// Delimiter declared by an array header's bracket segment, `[N]`, `[N|]` or `[N<TAB>]`.
fn header_delimiter(bracket: &str) -> u8 {
    match bracket.as_bytes().last() {
        Some(b'|') => b'|',
        Some(b'\t') => b'\t',
        _ => b',',
    }
}

/// An unquoted integer token that JS reads as a finite number while toon-format keeps it as a string.
/// toon-format 0.7.0 (parse_number_token) keeps an integer token beyond i64/u64 as a string unless
/// its f64 prints back to the same text (format_f64_canonical, which is crate-private).
fn integer_kept_as_string(token: &str) -> bool {
    let digits = token.strip_prefix('-').unwrap_or(token);
    let grammar = !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
        && (digits == "0" || !digits.starts_with('0'));
    if !grammar || token.parse::<i64>().is_ok() || token.parse::<u64>().is_ok() {
        return false;
    }
    let Some(f) = token.parse::<f64>().ok().filter(|f| f.is_finite()) else {
        return false;
    };
    let codec_text = if f >= i64::MIN as f64 && f < i64::MAX as f64 {
        (f as i64).to_string()
    } else {
        format!("{f}")
    };
    codec_text != token
}

/// Value tokens (absolute byte ranges) that the JS decoder reads as numbers but toon-format keeps as strings:
/// after `key: `, inline array items after `]: `, tabular row cells and list items after `- `.
fn js_number_tokens(text: &str) -> Vec<(usize, usize)> {
    let mut found = Vec::new();
    let mut tabular: Option<(usize, u8)> = None;
    let mut line_start = 0;
    for line in text.split('\n') {
        let base = line_start;
        line_start += line.len() + 1;
        let indent = line.len() - line.trim_start_matches(' ').len();
        let mut content = &line[indent..];
        if content.trim_matches(' ').is_empty() {
            continue;
        }
        let depth = indent / 2;
        let mut offset = base + indent;
        let mut values: Vec<(usize, usize)> = Vec::new();
        if let Some((header_depth, delim)) = tabular {
            if depth <= header_depth {
                tabular = None;
            } else {
                let colon = find_unquoted(content, b':', 0);
                let delim_at = find_unquoted(content, delim, 0);
                if colon.is_none() || delim_at.is_some_and(|d| colon.is_some_and(|c| d < c)) {
                    values = split_values(content, delim);
                    found.extend(values.iter().map(|&(s, e)| (offset + s, offset + e)));
                    continue;
                }
            }
        }
        if let Some(rest) = content.strip_prefix("- ") {
            content = rest;
            offset += 2;
        }
        let key_end = if content.starts_with('"') {
            find_unquoted(content, b'"', 1).map_or(0, |q| q + 1)
        } else {
            0
        };
        let colon = find_unquoted(content, b':', key_end);
        let bracket =
            find_unquoted(content, b'[', key_end).filter(|&b| colon.is_some_and(|c| b < c));
        match (colon, bracket) {
            (None, _) => values = split_values(content, b'\n'),
            (Some(_), Some(open)) => {
                let Some(close) = find_unquoted(content, b']', open) else {
                    continue;
                };
                let delim = header_delimiter(&content[open + 1..close]);
                let mut after = close + 1;
                let fields = content[after..].starts_with('{');
                if fields {
                    after = find_unquoted(content, b'}', after).map_or(after, |b| b + 1);
                }
                let Some(colon) = find_unquoted(content, b':', after) else {
                    continue;
                };
                let rest = &content[colon + 1..];
                if rest.trim_matches(' ').is_empty() {
                    if fields {
                        tabular = Some((depth, delim));
                    }
                } else {
                    values = split_values(rest, delim)
                        .into_iter()
                        .map(|(s, e)| (s + colon + 1, e + colon + 1))
                        .collect();
                }
            }
            (Some(colon), None) => {
                values = split_values(&content[colon + 1..], b'\n')
                    .into_iter()
                    .map(|(s, e)| (s + colon + 1, e + colon + 1))
                    .collect();
            }
        }
        found.extend(values.into_iter().map(|(s, e)| (offset + s, offset + e)));
    }
    found.retain(|&(s, e)| integer_kept_as_string(&text[s..e]));
    found
}

/// A sentinel marker that does not occur in `text`: a private-use code point absent from it, or,
/// when every one of them occurs, a run of one code point longer than any run in `text`.
fn sentinel_mark(text: &str) -> String {
    if let Some(c) = ('\u{F0000}'..='\u{10FFFD}').find(|&c| !text.contains(c)) {
        return c.to_string();
    }
    let last = '\u{10FFFD}';
    let mut longest = 0;
    let mut run = 0;
    for c in text.chars() {
        run = if c == last { run + 1 } else { 0 };
        longest = longest.max(run);
    }
    last.to_string().repeat(longest + 1)
}

fn sentinel(mark: &str, index: usize) -> String {
    format!("{mark}{index}{mark}")
}

/// toon-format value → JsValue; strings equal to a sentinel become the JS number of the replaced token.
fn from_serde(v: serde_json::Value, numbers: &[(String, f64)]) -> JsValue {
    match v {
        serde_json::Value::Null => JsValue::Null,
        serde_json::Value::Bool(b) => JsValue::Bool(b),
        serde_json::Value::Number(n) => JsValue::Number(n.as_f64().unwrap_or(f64::NAN)),
        serde_json::Value::String(s) => match numbers.iter().find(|(token, _)| *token == s) {
            Some(&(_, n)) => JsValue::Number(n),
            None => JsValue::String(JsString::from(s.as_str())),
        },
        serde_json::Value::Array(items) => {
            JsValue::Array(items.into_iter().map(|i| from_serde(i, numbers)).collect())
        }
        serde_json::Value::Object(map) => {
            let mut o = JsObject::new();
            for (k, v) in map {
                o.insert(JsString::from(k.as_str()), from_serde(v, numbers));
            }
            JsValue::Object(o)
        }
    }
}

/// JsValue → toon-format value. With `exponents`, numbers whose ECMAScript text uses exponent
/// notation become sentinel strings (recorded with their text) so the output can carry the JS text.
fn to_serde(v: &JsValue, exponents: &mut Option<(String, Vec<String>)>) -> serde_json::Value {
    match v {
        JsValue::Null => serde_json::Value::Null,
        JsValue::Bool(b) => serde_json::Value::Bool(*b),
        JsValue::Number(n) => {
            let text = number_text(*n);
            if let Some((mark, texts)) = exponents.as_mut().filter(|_| text.contains('e')) {
                texts.push(text);
                return serde_json::Value::String(sentinel(mark, texts.len() - 1));
            }
            if n.fract() == 0.0 && n.abs() <= 9_007_199_254_740_991.0 {
                serde_json::Value::Number((*n as i64).into())
            } else {
                serde_json::Number::from_f64(*n)
                    .map_or(serde_json::Value::Null, serde_json::Value::Number)
            }
        }
        JsValue::String(s) => serde_json::Value::String(s.to_utf8_lossy()),
        JsValue::Array(items) => {
            serde_json::Value::Array(items.iter().map(|i| to_serde(i, exponents)).collect())
        }
        JsValue::Object(o) => serde_json::Value::Object(
            o.iter()
                .map(|(k, v)| (k.to_utf8_lossy(), to_serde(v, exponents)))
                .collect(),
        ),
    }
}

/// rangeDiags: every non-finite or unsafe integer number, in JS walk order.
fn range_diags(v: &JsValue, ptr: &JsString, out: &mut Vec<Diag>) {
    match v {
        JsValue::Number(n) if !is_in_range(*n) => out.push(diag(
            "SHAPE_NUMBER_RANGE",
            ptr.clone(),
            &format!("number {} is outside ±(2^53-1)", number_text(*n)),
        )),
        JsValue::Array(items) => {
            for (i, item) in items.iter().enumerate() {
                let mut child = ptr.clone();
                child.push_str(&format!("/{i}"));
                range_diags(item, &child, out);
            }
        }
        JsValue::Object(o) => {
            for (k, item) in o.iter() {
                let mut child = ptr.clone();
                child.push_str("/");
                child.push_js(&pointer_escape(k));
                range_diags(item, &child, out);
            }
        }
        _ => {}
    }
}

/// The JS encoder's normalizeValue refuses strings and keys with an unpaired surrogate.
fn lone_surrogate(v: &JsValue) -> Option<String> {
    let check = |s: &JsString, context: &str| {
        let units = &s.0;
        let mut i = 0;
        while i < units.len() {
            let u = units[i];
            if (0xd800..=0xdbff).contains(&u)
                && units
                    .get(i + 1)
                    .is_some_and(|n| (0xdc00..=0xdfff).contains(n))
            {
                i += 2;
                continue;
            }
            if (0xd800..=0xdfff).contains(&u) {
                return Some(format!(
                    "Cannot encode {context} containing an unpaired surrogate U+{u:X} at index {i}"
                ));
            }
            i += 1;
        }
        None
    };
    match v {
        JsValue::String(s) => check(s, "string value"),
        JsValue::Array(items) => items.iter().find_map(lone_surrogate),
        JsValue::Object(o) => o
            .iter()
            .find_map(|(k, item)| check(k, "object key").or_else(|| lone_surrogate(item))),
        _ => None,
    }
}

/// assertRoundTrip: decode(encode(value)) must be canonically equal to value.
fn assert_round_trip(value: &JsValue) -> Result<(), Vec<Diag>> {
    let encode_error = |m: String| vec![diag("TOON_ENCODE", JsString::default(), &m)];
    if let Some(m) = lone_surrogate(value) {
        return Err(encode_error(m));
    }
    let text = toon_format::encode(&to_serde(value, &mut None), &encode_options())
        .map_err(|e| encode_error(e.to_string()))?;
    let again = toon_format::decode::<serde_json::Value>(&text, &decode_options())
        .map_err(|e| encode_error(e.to_string()))?;
    if canonical(&from_serde(again, &[])) != canonical(value) {
        return Err(vec![diag(
            "TOON_ROUNDTRIP_MISMATCH",
            JsString::default(),
            "decode(encode(value)) differs from the decoded value",
        )]);
    }
    Ok(())
}

fn decode_toon(bytes: &[u8]) -> Result<JsValue, Vec<Diag>> {
    let reject = |rule: &'static str, message: &str| vec![diag(rule, JsString::default(), message)];
    if bytes.starts_with(&[0xef, 0xbb, 0xbf]) {
        return Err(reject("TOON_BOM", "byte order mark is not allowed"));
    }
    if bytes.contains(&0) {
        return Err(reject("TOON_NUL", "NUL byte is not allowed"));
    }
    if bytes.contains(&0x0d) {
        return Err(reject("TOON_CR", "carriage return is not allowed"));
    }
    let Ok(text) = std::str::from_utf8(bytes) else {
        return Err(reject("TOON_ENCODING", "input is not valid UTF-8"));
    };
    if text.chars().all(is_js_whitespace) {
        return Err(reject("TOON_EMPTY", "document is empty"));
    }
    let mark = sentinel_mark(text);
    let mut source = text.to_string();
    let mut numbers = Vec::new();
    for (i, &(s, e)) in js_number_tokens(text).iter().enumerate().rev() {
        let token = &text[s..e];
        numbers.push((sentinel(&mark, i), token.parse::<f64>().unwrap_or(f64::NAN)));
        source.replace_range(s..e, &sentinel(&mark, i));
    }
    let decoded = toon_format::decode::<serde_json::Value>(&source, &decode_options())
        .map_err(|e| reject("TOON_DECODE", &e.to_string()))?;
    let value = from_serde(decoded, &numbers);
    let kind = match &value {
        JsValue::Object(_) => None,
        JsValue::Array(_) => Some("array"),
        JsValue::Null => Some("object"),
        JsValue::Bool(_) => Some("boolean"),
        JsValue::Number(_) => Some("number"),
        JsValue::String(_) => Some("string"),
    };
    if let Some(kind) = kind {
        return Err(reject(
            "TOON_ROOT_NOT_OBJECT",
            &format!("root must be an object, got {kind}"),
        ));
    }
    let mut range = Vec::new();
    range_diags(&value, &JsString::default(), &mut range);
    if !range.is_empty() {
        return Err(range);
    }
    assert_round_trip(&value)?;
    Ok(value)
}

fn encode_toon(value: &JsValue) -> Result<Vec<u8>, Vec<Diag>> {
    if !matches!(value, JsValue::Object(_)) {
        return Err(vec![diag(
            "TOON_ROOT_NOT_OBJECT",
            JsString::default(),
            "root must be an object",
        )]);
    }
    assert_round_trip(value)?;
    let mut exponents = Some((sentinel_mark(&canonical(value).to_utf8_lossy()), Vec::new()));
    let serde_value = to_serde(value, &mut exponents);
    let mut text = toon_format::encode(&serde_value, &encode_options())
        .map_err(|e| vec![diag("TOON_ENCODE", JsString::default(), &e.to_string())])?;
    if let Some((mark, texts)) = exponents {
        for (i, number) in texts.iter().enumerate().rev() {
            text = text.replace(&sentinel(&mark, i), number);
        }
    }
    Ok(text.into_bytes())
}

// --- CLI ---

/// Options parsed by parse_args; a later occurrence of an option wins, a flag has no value.
struct Opts(Vec<(String, Option<OsString>)>);

impl Opts {
    fn get(&self, name: &str) -> Option<&Option<OsString>> {
        self.0.iter().rev().find(|(n, _)| n == name).map(|(_, v)| v)
    }

    fn flag(&self, name: &str) -> bool {
        self.get(name).is_some()
    }

    /// The option value as JS reads `opts[name]` (None when absent).
    fn value(&self, name: &str) -> Option<&OsString> {
        self.get(name).and_then(Option::as_ref)
    }

    /// The option value when JS treats it as truthy (present and non-empty).
    fn truthy(&self, name: &str) -> Option<&OsString> {
        self.value(name).filter(|v| !v.is_empty())
    }

    fn text(&self, name: &str) -> Option<String> {
        self.value(name).map(|v| v.to_string_lossy().into_owned())
    }
}

/// parseArgs: `--name` options from `spec` (name, is_flag), everything else positional.
fn parse_args(args: &[OsString], spec: &[(&str, bool)]) -> Result<(Opts, Vec<OsString>), Failure> {
    let mut opts = Vec::new();
    let mut rest = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        let text = a.to_string_lossy();
        let Some(name) = text.strip_prefix("--") else {
            rest.push(a.clone());
            i += 1;
            continue;
        };
        let Some(&(_, is_flag)) = spec.iter().find(|(n, _)| *n == name) else {
            return Err(Failure::Env(format!("unknown option {text}")));
        };
        if is_flag {
            opts.push((name.to_string(), None));
        } else {
            let Some(value) = args.get(i + 1) else {
                return Err(Failure::Env(format!("option {text} needs a value")));
            };
            opts.push((name.to_string(), Some(value.clone())));
            i += 1;
        }
        i += 1;
    }
    Ok((Opts(opts), rest))
}

fn one_path(rest: Vec<OsString>, usage: &str) -> Result<OsString, Failure> {
    match <[OsString; 1]>::try_from(rest) {
        Ok([path]) => Ok(path),
        Err(_) => Err(Failure::Env(format!("usage: {usage}"))),
    }
}

fn run(args: &[OsString]) -> Result<Vec<u8>, Failure> {
    let command = args.first().map(|c| c.to_string_lossy().into_owned());
    let args = args.get(1..).unwrap_or_default();
    match command.as_deref() {
        Some("version") => Ok(b"{\"schema_version\":1,\"canon_version\":1,\"checker_version\":1,\"toon\":\"4.4.0\"}\n".to_vec()),
        Some("decode") => {
            let file = one_path(parse_args(args, &[])?.1, "decode <file.toon>")?;
            Ok(canonical(&decode_toon(&read_bytes(&file)?)?).to_utf8_lossy().into_bytes())
        }
        Some("encode") => {
            let file = one_path(parse_args(args, &[])?.1, "encode <file.json>")?;
            let mut out = encode_toon(&read_contract_json(&file)?)?;
            out.push(b'\n');
            Ok(out)
        }
        Some("canon") => {
            let (opts, rest) = parse_args(args, &[("sha", true)])?;
            let bytes = canonical(&read_contract_json(&one_path(rest, "canon [--sha] <file.json>")?)?).to_utf8_lossy();
            Ok(if !opts.flag("sha") { bytes.into_bytes() } else { format!("{}\n", sha256_hex(bytes.as_bytes())).into_bytes() })
        }
        Some(command @ ("check" | "ownership" | "diff" | "refs" | "journal")) => checks::run(command, args),
        Some(
            command @ ("project" | "closure" | "evidence" | "payload" | "fingerprint-input"
            | "gap-sync" | "gap-keys-taken" | "decision-spread"),
        ) => checks::derive::run(command, args),
        Some("times") => times::run(args),
        _ => {
            let shown = stringify(&JsValue::String(JsString::from(command.as_deref().unwrap_or(""))), None);
            Err(Failure::Env(format!(
                "unknown command {} (version|decode|encode|canon|check|diff|ownership|fingerprint-input|payload|refs|journal|project|closure|evidence|gap-sync|gap-keys-taken|decision-spread|times)",
                shown.to_utf8_lossy()
            )))
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    if let [flag] = args.as_slice()
        && flag == "--runtime-info"
    {
        return match feature_runtime_core::print_runtime_info(
            KIND,
            &[
                ("schema_version", "1"),
                ("canon_version", "1"),
                ("checker_version", "1"),
                ("toon", r#""4.4.0""#),
                ("codec", r#"{"crate":"toon-format","version":"0.7.0"}"#),
                ("contract_schema_versions", "[1,2]"),
            ],
        ) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("[{KIND}] {e}");
                ExitCode::from(1)
            }
        };
    }
    let (bytes, code) = match run(&args) {
        Ok(out) => (out, 0),
        Err(Failure::Rejected(diags)) => {
            let mut out = Vec::new();
            for d in &diags {
                out.extend_from_slice(d.line().to_utf8_lossy().as_bytes());
            }
            (out, 2)
        }
        Err(Failure::Env(message)) => {
            eprintln!("[{KIND}] {message}");
            (Vec::new(), 1)
        }
    };
    let mut stdout = std::io::stdout().lock();
    if let Err(e) = stdout.write_all(&bytes).and_then(|()| stdout.flush()) {
        eprintln!("[{KIND}] cannot write stdout: {e}");
        return ExitCode::from(1);
    }
    ExitCode::from(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The pre-scan substitutes exactly the integer tokens toon-format itself keeps as strings.
    #[test]
    fn integer_kept_as_string_matches_the_codec() {
        let tokens = [
            "9007199254740993",
            "9223372036854775807",
            "9223372036854775808",
            "18446744073709551615",
            "18446744073709551616",
            "18446744073709551617",
            "-9223372036854775808",
            "-9223372036854775809",
            "100000000000000000000",
            "1000000000000000000000",
            "123456789012345678901234567890",
            "-123456789012345678901234567890",
        ];
        for token in tokens {
            let decoded =
                toon_format::decode::<serde_json::Value>(&format!("v: {token}"), &decode_options())
                    .expect("decodes");
            let codec_string = decoded.get("v").is_some_and(serde_json::Value::is_string);
            assert_eq!(integer_kept_as_string(token), codec_string, "{token}");
        }
    }
}
