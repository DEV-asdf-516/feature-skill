//! Codec-level conformance: every official TOON fixture in tests/toon-conformance/fixtures runs
//! directly against the pinned toon-format codec, with the fixture options, including non-object
//! roots and error expectations.

use std::path::{Path, PathBuf};

use serde_json::Value;
use toon_format::{DecodeOptions, Delimiter, EncodeOptions, Indent};

fn fixtures_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/toon-conformance/fixtures")
}

/// Numbers compare by value: the fixtures write 1.0 and 1 interchangeably.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64(),
        (Value::Array(x), Value::Array(y)) => {
            x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same(p, q))
        }
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len()
                && x.iter()
                    .zip(y)
                    .all(|((kp, p), (kq, q))| kp == kq && same(p, q))
        }
        _ => a == b,
    }
}

fn run_case(category: &str, case: &Value) -> bool {
    let options = case.get("options").cloned().unwrap_or(Value::Null);
    let indent = options
        .get("indentSize")
        .and_then(Value::as_u64)
        .map_or(2, |n| n as usize);
    let should_error = case
        .get("shouldError")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let input = &case["input"];
    let expected = &case["expected"];
    if category == "decode" {
        let strict = options
            .get("strict")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let opts = DecodeOptions::new()
            .with_strict(strict)
            .with_indent(Indent::Spaces(indent));
        match toon_format::decode::<Value>(input.as_str().expect("decode input is a string"), &opts)
        {
            Ok(got) => !should_error && same(&got, expected),
            Err(_) => should_error,
        }
    } else {
        let delimiter = match options.get("delimiter").and_then(Value::as_str) {
            Some("\t") => Delimiter::Tab,
            Some("|") => Delimiter::Pipe,
            _ => Delimiter::Comma,
        };
        let opts = EncodeOptions::new()
            .with_delimiter(delimiter)
            .with_indent(Indent::Spaces(indent));
        match toon_format::encode(input, &opts) {
            Ok(got) => !should_error && expected.as_str() == Some(got.as_str()),
            Err(_) => should_error,
        }
    }
}

#[test]
fn every_official_fixture_passes_against_the_pinned_codec() {
    let mut total = 0;
    let mut failed = Vec::new();
    for category in ["decode", "encode"] {
        let mut files: Vec<PathBuf> = std::fs::read_dir(fixtures_root().join(category))
            .expect("fixture directory")
            .map(|e| e.expect("fixture entry").path())
            .collect();
        files.sort();
        for file in files {
            let fixture: Value =
                serde_json::from_str(&std::fs::read_to_string(&file).expect("fixture file"))
                    .expect("fixture JSON");
            for case in fixture["tests"].as_array().expect("tests array") {
                total += 1;
                if !run_case(category, case) {
                    failed.push(format!("{category}/{}: {}", file.display(), case["name"]));
                }
            }
        }
    }
    assert!(total > 500, "only {total} fixture cases found");
    assert!(
        failed.is_empty(),
        "{} of {total} fixture cases failed:\n{}",
        failed.len(),
        failed.join("\n")
    );
}
