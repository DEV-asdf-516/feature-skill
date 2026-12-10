//! Code shared by the feature-skill runtime binaries: the JavaScript-semantics JSON value model
//! (strict and lenient parse, JSON.stringify, canonical v1, ECMAScript number text), SHA-256 hex
//! and the runtime self-description.

use std::fmt::Write as _;
use std::io::Write as _;

/// Runtime ABI the Shell adapters expect (scripts/lib/runtime-artifact.sh FEATURE_RUNTIME_ABI).
pub const ABI: u32 = 1;
/// Feature generation the Shell adapters expect (scripts/lib/runtime-artifact.sh FEATURE_RUNTIME_GENERATION).
pub const GENERATION: u32 = 2;

/// A JavaScript string: a sequence of UTF-16 code units (lone surrogates allowed).
#[derive(Clone, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct JsString(pub Vec<u16>);

impl JsString {
    /// UTF-8 bytes as Node writes them to stdout and files: lone surrogates become U+FFFD.
    pub fn to_utf8_lossy(&self) -> String {
        String::from_utf16_lossy(&self.0)
    }

    pub fn push_str(&mut self, s: &str) {
        self.0.extend(s.encode_utf16());
    }

    pub fn push_js(&mut self, s: &JsString) {
        self.0.extend_from_slice(&s.0);
    }

    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl From<&str> for JsString {
    fn from(s: &str) -> Self {
        JsString(s.encode_utf16().collect())
    }
}

/// A JSON value with JavaScript semantics.
#[derive(Clone, Debug, PartialEq)]
pub enum JsValue {
    Null,
    Bool(bool),
    Number(f64),
    String(JsString),
    Array(Vec<JsValue>),
    Object(JsObject),
}

/// Object entries in JavaScript own-property enumeration order: canonical array-index keys
/// ascending first, then the other keys in insertion order.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct JsObject {
    entries: Vec<(JsString, JsValue)>,
}

/// The array index a key names ("0" to "4294967294" without leading zeros), if any.
fn array_index(key: &JsString) -> Option<u32> {
    let units = &key.0;
    if units.is_empty() || units.len() > 10 || (units.len() > 1 && units[0] == u16::from(b'0')) {
        return None;
    }
    let mut n: u64 = 0;
    for &u in units {
        if !(u16::from(b'0')..=u16::from(b'9')).contains(&u) {
            return None;
        }
        n = n * 10 + u64::from(u - u16::from(b'0'));
    }
    u32::try_from(n).ok().filter(|&n| n != u32::MAX)
}

impl JsObject {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn get(&self, key: &JsString) -> Option<&JsValue> {
        self.entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
    }

    pub fn contains_key(&self, key: &JsString) -> bool {
        self.get(key).is_some()
    }

    /// Property assignment: an existing key keeps its position, a new key takes its enumeration slot.
    pub fn insert(&mut self, key: JsString, value: JsValue) {
        if let Some(slot) = self.entries.iter_mut().find(|(k, _)| *k == key) {
            slot.1 = value;
            return;
        }
        let position = match array_index(&key) {
            Some(index) => self
                .entries
                .iter()
                .position(|(k, _)| array_index(k).is_none_or(|other| other > index))
                .unwrap_or(self.entries.len()),
            None => self.entries.len(),
        };
        self.entries.insert(position, (key, value));
    }

    pub fn iter(&self) -> impl Iterator<Item = &(JsString, JsValue)> {
        self.entries.iter()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// Diagnostic rule codes the strict reader reports for each failure kind.
#[derive(Clone, Copy, Debug)]
pub struct JsonRules {
    pub syntax: &'static str,
    pub duplicate: &'static str,
    pub range: &'static str,
}

/// A strict-reader rejection: rule code, JSON pointer and message, as parseJsonBytes reports them.
#[derive(Clone, Debug, PartialEq)]
pub struct JsonReject {
    pub rule: &'static str,
    pub pointer: JsString,
    pub message: JsString,
}

enum ParseError {
    Syntax(JsString),
    Duplicate(JsString, JsString),
    Range(JsString, JsString),
}

struct Parser<'a> {
    text: &'a [u16],
    i: usize,
    strict: bool,
}

const fn unit(c: u8) -> u16 {
    c as u16
}

fn message(parts: &[&dyn MessagePart]) -> JsString {
    let mut out = JsString::default();
    for part in parts {
        part.append(&mut out);
    }
    out
}

trait MessagePart {
    fn append(&self, out: &mut JsString);
}

impl MessagePart for &str {
    fn append(&self, out: &mut JsString) {
        out.push_str(self);
    }
}

impl MessagePart for JsString {
    fn append(&self, out: &mut JsString) {
        out.push_js(self);
    }
}

impl MessagePart for usize {
    fn append(&self, out: &mut JsString) {
        out.push_str(&self.to_string());
    }
}

/// `esc` of feature-contract.mjs: JSON pointer escaping of one reference token.
pub fn pointer_escape(key: &JsString) -> JsString {
    let mut out = JsString::default();
    for &u in &key.0 {
        match u {
            0x7e => out.push_str("~0"),
            0x2f => out.push_str("~1"),
            _ => out.0.push(u),
        }
    }
    out
}

impl Parser<'_> {
    fn ws(&mut self) {
        while self.i < self.text.len() && matches!(self.text[self.i], 0x20 | 0x09 | 0x0a | 0x0d) {
            self.i += 1;
        }
    }

    fn at(&self, i: usize) -> Option<u16> {
        self.text.get(i).copied()
    }

    fn unexpected(&self) -> ParseError {
        match self.at(self.i) {
            Some(c) => ParseError::Syntax(message(&[
                &"unexpected ",
                &stringify(&JsValue::String(JsString(vec![c])), None),
                &" at offset ",
                &self.i,
            ])),
            None => ParseError::Syntax(JsString::from("unexpected end of input")),
        }
    }

    fn string(&mut self) -> Result<JsString, ParseError> {
        let mut out = JsString::default();
        self.i += 1;
        loop {
            let Some(c) = self.at(self.i) else {
                return Err(ParseError::Syntax(JsString::from("unterminated string")));
            };
            if c == unit(b'"') {
                self.i += 1;
                return Ok(out);
            }
            if c < 0x20 {
                return Err(ParseError::Syntax(message(&[
                    &"unescaped control character at offset ",
                    &self.i,
                ])));
            }
            if c != unit(b'\\') {
                out.0.push(c);
                self.i += 1;
                continue;
            }
            let simple = match self.at(self.i + 1).and_then(|e| u8::try_from(e).ok()) {
                Some(b'"') => Some(unit(b'"')),
                Some(b'\\') => Some(unit(b'\\')),
                Some(b'/') => Some(unit(b'/')),
                Some(b'b') => Some(0x08),
                Some(b'f') => Some(0x0c),
                Some(b'n') => Some(0x0a),
                Some(b'r') => Some(0x0d),
                Some(b't') => Some(0x09),
                _ => None,
            };
            if let Some(s) = simple {
                out.0.push(s);
                self.i += 2;
                continue;
            }
            if self.at(self.i + 1) == Some(unit(b'u')) && self.i + 6 <= self.text.len() {
                let hex = &self.text[self.i + 2..self.i + 6];
                if hex
                    .iter()
                    .all(|&h| u8::try_from(h).is_ok_and(|b| b.is_ascii_hexdigit()))
                {
                    let code = hex.iter().fold(0u16, |acc, &h| {
                        acc * 16 + (char::from(h as u8).to_digit(16).unwrap_or(0) as u16)
                    });
                    out.0.push(code);
                    self.i += 6;
                    continue;
                }
            }
            return Err(ParseError::Syntax(message(&[
                &"invalid escape at offset ",
                &self.i,
            ])));
        }
    }

    fn digits(&self, mut j: usize) -> usize {
        while self
            .at(j)
            .is_some_and(|c| (unit(b'0')..=unit(b'9')).contains(&c))
        {
            j += 1;
        }
        j
    }

    /// The sticky number pattern of parseJson: -?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?
    fn number(&mut self, ptr: &JsString) -> Result<f64, ParseError> {
        let start = self.i;
        let mut j = start;
        if self.at(j) == Some(unit(b'-')) {
            j += 1;
        }
        match self.at(j) {
            Some(c) if c == unit(b'0') => j += 1,
            Some(c) if (unit(b'1')..=unit(b'9')).contains(&c) => j = self.digits(j + 1),
            _ => return Err(self.unexpected()),
        }
        if self.at(j) == Some(unit(b'.')) && self.digits(j + 1) > j + 1 {
            j = self.digits(j + 1);
        }
        if matches!(self.at(j), Some(c) if c == unit(b'e') || c == unit(b'E')) {
            let mut k = j + 1;
            if matches!(self.at(k), Some(c) if c == unit(b'+') || c == unit(b'-')) {
                k += 1;
            }
            if self.digits(k) > k {
                j = self.digits(k);
            }
        }
        let token: String = self.text[start..j]
            .iter()
            .map(|&u| char::from(u as u8))
            .collect();
        self.i = j;
        let v: f64 = token.parse().unwrap_or(f64::NAN);
        if self.strict && !is_in_range(v) {
            return Err(ParseError::Range(
                ptr.clone(),
                message(&[
                    &"number ",
                    &JsString::from(token.as_str()),
                    &" is outside ±(2^53-1)",
                ]),
            ));
        }
        Ok(v)
    }

    fn value(&mut self, ptr: &JsString) -> Result<JsValue, ParseError> {
        self.ws();
        let Some(c) = self.at(self.i) else {
            return Err(self.unexpected());
        };
        if c == unit(b'{') {
            let mut out = JsObject::new();
            self.i += 1;
            self.ws();
            if self.at(self.i) == Some(unit(b'}')) {
                self.i += 1;
                return Ok(JsValue::Object(out));
            }
            loop {
                self.ws();
                if self.at(self.i) != Some(unit(b'"')) {
                    return Err(self.unexpected());
                }
                let key = self.string()?;
                if self.strict && out.contains_key(&key) {
                    return Err(ParseError::Duplicate(
                        ptr.clone(),
                        message(&[&"duplicate key ", &stringify(&JsValue::String(key), None)]),
                    ));
                }
                self.ws();
                if self.at(self.i) != Some(unit(b':')) {
                    return Err(self.unexpected());
                }
                self.i += 1;
                let mut child = ptr.clone();
                child.push_str("/");
                child.push_js(&pointer_escape(&key));
                let v = self.value(&child)?;
                out.insert(key, v);
                self.ws();
                match self.at(self.i) {
                    Some(c) if c == unit(b',') => self.i += 1,
                    Some(c) if c == unit(b'}') => {
                        self.i += 1;
                        return Ok(JsValue::Object(out));
                    }
                    _ => return Err(self.unexpected()),
                }
            }
        }
        if c == unit(b'[') {
            let mut out = Vec::new();
            self.i += 1;
            self.ws();
            if self.at(self.i) == Some(unit(b']')) {
                self.i += 1;
                return Ok(JsValue::Array(out));
            }
            loop {
                let mut child = ptr.clone();
                child.push_str(&format!("/{}", out.len()));
                out.push(self.value(&child)?);
                self.ws();
                match self.at(self.i) {
                    Some(c) if c == unit(b',') => self.i += 1,
                    Some(c) if c == unit(b']') => {
                        self.i += 1;
                        return Ok(JsValue::Array(out));
                    }
                    _ => return Err(self.unexpected()),
                }
            }
        }
        if c == unit(b'"') {
            return self.string().map(JsValue::String);
        }
        if c == unit(b'-') || (unit(b'0')..=unit(b'9')).contains(&c) {
            return self.number(ptr).map(JsValue::Number);
        }
        for (lit, v) in [
            ("true", JsValue::Bool(true)),
            ("false", JsValue::Bool(false)),
            ("null", JsValue::Null),
        ] {
            let lit: Vec<u16> = lit.encode_utf16().collect();
            if self.text[self.i..].starts_with(&lit) {
                self.i += lit.len();
                return Ok(v);
            }
        }
        Err(self.unexpected())
    }

    fn document(&mut self) -> Result<JsValue, ParseError> {
        let v = self.value(&JsString::default())?;
        self.ws();
        if self.i < self.text.len() {
            return Err(ParseError::Syntax(message(&[
                &"trailing data at offset ",
                &self.i,
            ])));
        }
        Ok(v)
    }
}

/// True when a number is finite and, if integral, within ±(2^53-1).
pub fn is_in_range(v: f64) -> bool {
    v.is_finite() && (v.fract() != 0.0 || v.abs() <= 9_007_199_254_740_991.0)
}

/// parseJsonBytes of feature-contract.mjs: fatal UTF-8, then the strict reader (duplicate keys,
/// trailing data and numbers outside ±(2^53-1) rejected; offsets in UTF-16 code units).
pub fn parse_strict(bytes: &[u8], rules: &JsonRules) -> Result<JsValue, JsonReject> {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return Err(JsonReject {
            rule: rules.syntax,
            pointer: JsString::default(),
            message: JsString::from("input is not valid UTF-8"),
        });
    };
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut parser = Parser {
        text: &units,
        i: 0,
        strict: true,
    };
    parser.document().map_err(|e| match e {
        ParseError::Syntax(message) => JsonReject {
            rule: rules.syntax,
            pointer: JsString::default(),
            message,
        },
        ParseError::Duplicate(pointer, message) => JsonReject {
            rule: rules.duplicate,
            pointer,
            message,
        },
        ParseError::Range(pointer, message) => JsonReject {
            rule: rules.range,
            pointer,
            message,
        },
    })
}

/// JSON.parse semantics: a later duplicate key wins at the first key's position, numbers are not range-checked.
#[allow(clippy::result_unit_err)]
pub fn parse_lenient(text: &str) -> Result<JsValue, ()> {
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut parser = Parser {
        text: &units,
        i: 0,
        strict: false,
    };
    parser.document().map_err(|_| ())
}

/// ECMAScript Number::toString (so -0 prints "0").
pub fn number_text(v: f64) -> String {
    if v == 0.0 {
        return "0".to_string();
    }
    ryu_js::Buffer::new().format(v).to_string()
}

fn quote_into(s: &JsString, out: &mut JsString) {
    out.0.push(unit(b'"'));
    let units = &s.0;
    for (i, &u) in units.iter().enumerate() {
        match u {
            0x22 => out.push_str("\\\""),
            0x5c => out.push_str("\\\\"),
            0x08 => out.push_str("\\b"),
            0x0c => out.push_str("\\f"),
            0x0a => out.push_str("\\n"),
            0x0d => out.push_str("\\r"),
            0x09 => out.push_str("\\t"),
            0x00..=0x1f => out.push_str(&format!("\\u{u:04x}")),
            0xd800..=0xdbff
                if !units
                    .get(i + 1)
                    .is_some_and(|n| (0xdc00..=0xdfff).contains(n)) =>
            {
                out.push_str(&format!("\\u{u:04x}"))
            }
            0xdc00..=0xdfff if !(i > 0 && (0xd800..=0xdbff).contains(&units[i - 1])) => {
                out.push_str(&format!("\\u{u:04x}"))
            }
            _ => out.0.push(u),
        }
    }
    out.0.push(unit(b'"'));
}

fn scalar_into(v: &JsValue, out: &mut JsString) -> bool {
    match v {
        JsValue::Null => out.push_str("null"),
        JsValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        JsValue::Number(n) if n.is_finite() => out.push_str(&number_text(*n)),
        JsValue::Number(_) => out.push_str("null"),
        JsValue::String(s) => quote_into(s, out),
        JsValue::Array(_) | JsValue::Object(_) => return false,
    }
    true
}

fn stringify_into(v: &JsValue, gap: &str, depth: usize, out: &mut JsString) {
    if scalar_into(v, out) {
        return;
    }
    let (open, close, len) = match v {
        JsValue::Array(a) => ('[', ']', a.len()),
        JsValue::Object(o) => ('{', '}', o.len()),
        _ => unreachable!("scalars are written above"),
    };
    out.0.push(open as u16);
    if len == 0 {
        out.0.push(close as u16);
        return;
    }
    let inner = gap.repeat(depth + 1);
    let item_start = |out: &mut JsString, first: bool| {
        if !first {
            out.push_str(",");
        }
        if !gap.is_empty() {
            out.push_str("\n");
            out.push_str(&inner);
        }
    };
    match v {
        JsValue::Array(items) => {
            for (i, item) in items.iter().enumerate() {
                item_start(out, i == 0);
                stringify_into(item, gap, depth + 1, out);
            }
        }
        JsValue::Object(o) => {
            for (i, (k, item)) in o.iter().enumerate() {
                item_start(out, i == 0);
                quote_into(k, out);
                out.push_str(if gap.is_empty() { ":" } else { ": " });
                stringify_into(item, gap, depth + 1, out);
            }
        }
        _ => {}
    }
    if !gap.is_empty() {
        out.push_str("\n");
        out.push_str(&gap.repeat(depth));
    }
    out.0.push(close as u16);
}

/// JSON.stringify(value, null, indent).
pub fn stringify(v: &JsValue, indent: Option<usize>) -> JsString {
    let gap = " ".repeat(indent.unwrap_or(0).min(10));
    let mut out = JsString::default();
    stringify_into(v, &gap, 0, &mut out);
    out
}

fn canonical_into(v: &JsValue, out: &mut JsString) {
    if scalar_into(v, out) {
        return;
    }
    match v {
        JsValue::Array(items) => {
            out.push_str("[");
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push_str(",");
                }
                canonical_into(item, out);
            }
            out.push_str("]");
        }
        JsValue::Object(o) => {
            let mut entries: Vec<&(JsString, JsValue)> = o.iter().collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            out.push_str("{");
            for (i, (k, item)) in entries.into_iter().enumerate() {
                if i > 0 {
                    out.push_str(",");
                }
                quote_into(k, out);
                out.push_str(":");
                canonical_into(item, out);
            }
            out.push_str("}");
        }
        _ => {}
    }
}

/// Canonical v1: keys sorted by UTF-16 code units, no whitespace, JSON.stringify scalars, no final LF.
pub fn canonical(v: &JsValue) -> JsString {
    let mut out = JsString::default();
    canonical_into(v, &mut out);
    out
}

/// Lowercase hex SHA-256 of bytes.
pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest as _;
    let digest = sha2::Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest.iter() {
        let _ = write!(out, "{b:02x}");
    }
    out
}

/// One compact JSON line: kind, abi and generation, then `extra` as (key, raw JSON value) pairs in order.
pub fn runtime_info_line(kind: &str, extra: &[(&str, &str)]) -> String {
    let mut line = format!(r#"{{"kind":"{kind}","abi":{ABI},"generation":{GENERATION}"#);
    for (key, value) in extra {
        let _ = write!(line, r#","{key}":{value}"#);
    }
    line.push_str("}\n");
    line
}

/// Prints the runtime self-description on stdout.
pub fn print_runtime_info(kind: &str, extra: &[(&str, &str)]) -> std::io::Result<()> {
    let mut out = std::io::stdout().lock();
    out.write_all(runtime_info_line(kind, extra).as_bytes())?;
    out.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    const RULES: JsonRules = JsonRules {
        syntax: "S",
        duplicate: "D",
        range: "R",
    };

    fn canon_of(text: &str) -> String {
        canonical(&parse_strict(text.as_bytes(), &RULES).expect("valid")).to_utf8_lossy()
    }

    fn reject_of(text: &[u8]) -> (String, String, String) {
        let r = parse_strict(text, &RULES).expect_err("rejected");
        (
            r.rule.to_string(),
            r.pointer.to_utf8_lossy(),
            r.message.to_utf8_lossy(),
        )
    }

    #[test]
    fn runtime_info_line_is_one_compact_json_line() {
        assert_eq!(
            runtime_info_line("k", &[("n", "1"), ("s", "\"x\"")]),
            "{\"kind\":\"k\",\"abi\":1,\"generation\":2,\"n\":1,\"s\":\"x\"}\n"
        );
    }

    #[test]
    fn canonical_sorts_by_utf16_and_formats_numbers_like_js() {
        assert_eq!(
            canon_of(
                r#"{"b":1,"a":[-0,1e-6,1e-7,0.1,9007199254740991],"😀":2,"￿":3,"2":4,"10":5}"#
            ),
            "{\"10\":5,\"2\":4,\"a\":[0,0.000001,1e-7,0.1,9007199254740991],\"b\":1,\"😀\":2,\"\u{ffff}\":3}"
        );
        assert_eq!(
            canon_of(r#""\ud800x\u001f\u007f""#),
            "\"\\ud800x\\u001f\u{7f}\""
        );
    }

    #[test]
    fn strict_reader_rejects_like_parse_json() {
        assert_eq!(
            reject_of(br#"{"a":1,"a":2}"#),
            ("D".into(), "".into(), "duplicate key \"a\"".into())
        );
        assert_eq!(
            reject_of(br#"{"x":{"a/b":9007199254740992}}"#),
            (
                "R".into(),
                "/x/a~1b".into(),
                "number 9007199254740992 is outside ±(2^53-1)".into()
            )
        );
        assert_eq!(
            reject_of(b"{} x"),
            ("S".into(), "".into(), "trailing data at offset 3".into())
        );
        assert_eq!(
            reject_of(b"[1,]"),
            ("S".into(), "".into(), "unexpected \"]\" at offset 3".into())
        );
        assert_eq!(
            reject_of(b"\xff"),
            ("S".into(), "".into(), "input is not valid UTF-8".into())
        );
    }

    #[test]
    fn object_keeps_js_enumeration_order() {
        let v = parse_lenient(r#"{"b":1,"1":2,"a":3,"0":4,"b":5}"#).expect("valid");
        assert_eq!(
            stringify(&v, None).to_utf8_lossy(),
            r#"{"0":4,"1":2,"b":5,"a":3}"#
        );
        assert_eq!(
            stringify(&v, Some(2)).to_utf8_lossy(),
            "{\n  \"0\": 4,\n  \"1\": 2,\n  \"b\": 5,\n  \"a\": 3\n}"
        );
    }
}
