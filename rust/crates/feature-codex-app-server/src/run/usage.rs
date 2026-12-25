//! Token usage of a turn: the accumulated breakdowns and the usage summary written to the record.

use super::*;

pub(super) const USAGE_REQUIRED: [&str; 5] = [
    "inputTokens",
    "cachedInputTokens",
    "outputTokens",
    "reasoningOutputTokens",
    "totalTokens",
];
pub(super) const USAGE_FIELDS: [&str; 6] = [
    "inputTokens",
    "cachedInputTokens",
    "outputTokens",
    "reasoningOutputTokens",
    "totalTokens",
    "cacheWriteInputTokens",
];

pub(super) type Breakdown = Vec<(&'static str, f64)>;

pub(super) fn norm_breakdown(b: Option<&JsValue>) -> Option<Breakdown> {
    if !matches!(b, Some(JsValue::Object(_) | JsValue::Array(_))) {
        return None;
    }
    let mut out = Vec::new();
    for k in USAGE_REQUIRED {
        let v = finite(get(b, k)).filter(|v| *v >= 0.0)?;
        out.push((k, v));
    }
    let w = match get(b, "cacheWriteInputTokens") {
        None | Some(JsValue::Null) => 0.0,
        v => finite(v).filter(|v| *v >= 0.0)?,
    };
    out.push(("cacheWriteInputTokens", w));
    Some(out)
}

pub(super) fn bd_value(b: &Breakdown) -> JsValue {
    let mut o = JsObject::new();
    for (k, v) in b {
        o.insert(js(k), JsValue::Number(*v));
    }
    JsValue::Object(o)
}

pub(super) fn bd(b: &Breakdown, k: &str) -> f64 {
    b.iter().find(|(n, _)| *n == k).map_or(0.0, |(_, v)| *v)
}

#[derive(Default)]
pub(super) struct UsageAcc {
    pub(super) count: u64,
    pub(super) dups: u64,
    pub(super) final_total: Option<Breakdown>,
    pub(super) invalid: bool,
    pub(super) non_monotonic: bool,
    pub(super) first: Option<(Breakdown, Breakdown)>,
    pub(super) observed: Option<(JsValue, JsValue)>,
}

pub(super) fn summarize_usage(acc: Option<&UsageAcc>, rec: &JsValue, corrupt: bool) -> JsValue {
    let observed = acc.and_then(|a| a.observed.clone());
    let mut out: Vec<(&str, JsValue)> = vec![
        ("source", jstr("thread/tokenUsage/updated")),
        (
            "updates",
            JsValue::Number(acc.map_or(0, |a| a.count) as f64),
        ),
        (
            "duplicates",
            JsValue::Number(acc.map_or(0, |a| a.dups) as f64),
        ),
        ("baseline_total", JsValue::Null),
        ("baseline_provenance", JsValue::Null),
        (
            "final_total",
            acc.and_then(|a| a.final_total.as_ref())
                .map_or(JsValue::Null, bd_value),
        ),
        ("delta", JsValue::Null),
        (
            "context_last_turn",
            observed.as_ref().map_or(JsValue::Null, |o| o.0.clone()),
        ),
        (
            "context_window",
            observed.as_ref().map_or(JsValue::Null, |o| o.1.clone()),
        ),
        ("status", jstr("complete")),
        ("error", JsValue::Null),
    ];
    let bad = |mut out: Vec<(&str, JsValue)>, status: &str, error: &str| {
        out[9].1 = jstr(status);
        out[10].1 = jstr(error);
        obj(out)
    };
    let Some(acc) = acc.filter(|a| a.count > 0) else {
        return bad(out, "unavailable", "USAGE_EVENTS_MISSING");
    };
    if corrupt {
        return bad(out, "partial", "USAGE_EVENTS_CORRUPT");
    }
    if acc.invalid {
        return bad(out, "partial", "USAGE_FIELDS_INCOMPLETE");
    }
    if acc.non_monotonic {
        return bad(out, "partial", "USAGE_NON_MONOTONIC");
    }
    let r = Some(rec);
    let new_mode = is(get(r, "mode"), "new");
    let baseline: Breakdown = if new_mode {
        out[4].1 = jstr("new_thread");
        USAGE_FIELDS.iter().map(|k| (*k, 0.0)).collect()
    } else {
        let ub = get(r, "usage_baseline");
        match norm_breakdown(get(ub, "total"))
            .filter(|_| truthy(ub) && same(get(ub, "thread_id"), get(r, "thread_id")))
        {
            Some(b) => {
                let inv = get(ub, "invocation_id");
                let inv = if truthy(inv) {
                    tostr(inv).to_utf8_lossy()
                } else {
                    "?".into()
                };
                out[4].1 = jstr(&format!("previous_invocation_record:{inv}"));
                b
            }
            None => return bad(out, "partial", "USAGE_BASELINE_UNAVAILABLE"),
        }
    };
    out[3].1 = bd_value(&baseline);
    if !new_mode
        && !acc.first.as_ref().is_some_and(|(t, l)| {
            USAGE_FIELDS
                .iter()
                .all(|k| bd(t, k) - bd(l, k) == bd(&baseline, k))
        })
    {
        return bad(out, "partial", "USAGE_BASELINE_MISMATCH");
    }
    let fin = acc.final_total.clone().unwrap_or_default();
    let mut delta = JsObject::new();
    for k in USAGE_FIELDS {
        let d = bd(&fin, k) - bd(&baseline, k);
        if d < 0.0 {
            return bad(out, "partial", "USAGE_BASELINE_MISMATCH");
        }
        delta.insert(js(k), JsValue::Number(d));
    }
    out[6].1 = JsValue::Object(delta);
    obj(out)
}
