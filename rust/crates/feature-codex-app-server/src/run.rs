//! run: one turn per call. The owner (RunState plus the Server it drives) holds the record,
//! the turn accumulators, every watchdog and the termination decision.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Instant;

use feature_runtime_core::{JsObject, JsString, JsValue, parse_lenient, sha256_hex};

use crate::gate::{
    hook_file_hashes, initialize, required_hook_static_check, verify_agents_policy,
    verify_required_hook,
};
use crate::journal::{Journal, JournalError, LoadError, write_atomic};
use crate::js::{
    clip, clip_v, finite, get, integer, is, is_js_space, js, js_trim, jstr, now_iso, now_v, number,
    obj, or_null, same, same_real, text, tostr, truthy,
};
use crate::server::{Detached, Handler, RpcFailure, RpcResult, Server, Signals, Stats, node_delay};
use crate::{EXIT_NOT_SENT, EXIT_OK, EXIT_TURN_FAILED, EXIT_UNKNOWN, EXIT_USAGE, diag};

const MAX_TRACKED_TURNS: usize = 16;
const MAX_NOTES: usize = 8;
const ARCHIVE_RPC_MS: f64 = 30000.0;
const USAGE_REQUIRED: [&str; 5] = [
    "inputTokens",
    "cachedInputTokens",
    "outputTokens",
    "reasoningOutputTokens",
    "totalTokens",
];
const USAGE_FIELDS: [&str; 6] = [
    "inputTokens",
    "cachedInputTokens",
    "outputTokens",
    "reasoningOutputTokens",
    "totalTokens",
    "cacheWriteInputTokens",
];

type Breakdown = Vec<(&'static str, f64)>;

fn norm_breakdown(b: Option<&JsValue>) -> Option<Breakdown> {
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

fn bd_value(b: &Breakdown) -> JsValue {
    let mut o = JsObject::new();
    for (k, v) in b {
        o.insert(js(k), JsValue::Number(*v));
    }
    JsValue::Object(o)
}

fn bd(b: &Breakdown, k: &str) -> f64 {
    b.iter().find(|(n, _)| *n == k).map_or(0.0, |(_, v)| *v)
}

#[derive(Default)]
struct UsageAcc {
    count: u64,
    dups: u64,
    final_total: Option<Breakdown>,
    invalid: bool,
    non_monotonic: bool,
    first: Option<(Breakdown, Breakdown)>,
    observed: Option<(JsValue, JsValue)>,
}

#[derive(Clone)]
pub(crate) struct Msg {
    pub(crate) id: Option<JsValue>,
    pub(crate) text: JsString,
    pub(crate) phase: JsValue,
}

#[derive(Default)]
pub(crate) struct TurnAcc {
    pub(crate) last_final: Option<Msg>,
    pub(crate) last_any: Option<Msg>,
    pub(crate) messages: u64,
    ids: Vec<(Option<JsValue>, String)>,
    conflict: bool,
    usage: UsageAcc,
    completed: Option<JsValue>,
    rerouted: Vec<JsValue>,
    errors: Vec<JsValue>,
    degenerate: Option<JsValue>,
    ws_runs: Option<Vec<(JsString, usize)>>,
}

pub(crate) fn pick_final(acc: &TurnAcc) -> Option<Msg> {
    acc.last_final.clone().or_else(|| {
        acc.last_any
            .clone()
            .filter(|m| matches!(m.phase, JsValue::Null))
    })
}

fn summarize_usage(acc: Option<&UsageAcc>, rec: &JsValue, corrupt: bool) -> JsValue {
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

fn server_args(rec: &JsValue) -> Vec<String> {
    let r = Some(rec);
    let s = |k: &str| tostr(get(r, k)).to_utf8_lossy();
    let mut args = vec![
        "app-server".to_string(),
        "-c".into(),
        format!("sandbox_mode=\"{}\"", s("sandbox")),
        "-c".into(),
        "approval_policy=\"never\"".into(),
        "-c".into(),
        format!("model=\"{}\"", s("model")),
        "-c".into(),
        format!("model_reasoning_effort=\"{}\"", s("effort")),
    ];
    if get(r, "service_tier").is_some() {
        args.push("-c".into());
        args.push(format!("service_tier=\"{}\"", s("service_tier")));
    }
    if truthy(get(r, "disable_agents"))
        && let Some(JsValue::Array(items)) = get(r, "agents_policy_overrides")
    {
        for o in items {
            args.push("-c".into());
            args.push(tostr(Some(o)).to_utf8_lossy());
        }
    }
    args.push("--listen".into());
    args.push("stdio://".into());
    args
}

/// Record fields that hold a live array or object of this call (JS shares the reference).
#[derive(Clone, Copy, PartialEq)]
enum Live {
    Notes,
    ServerRequests,
    TurnInterrupts,
    Stats,
    TurnErrors,
    Rerouted,
    Subagent,
}

enum Pv {
    V(JsValue),
    L(Live),
}

struct SrvReq {
    method: JsValue,
    at: String,
    answered: &'static str,
    after_send: bool,
    turn_id: JsValue,
}

struct RunState {
    j: Journal,
    live: Vec<(String, Live)>,
    stats: Rc<RefCell<Stats>>,
    finished: bool,
    sent: bool,
    notes: Vec<JsValue>,
    server_requests: Vec<SrvReq>,
    turn_interrupts: Vec<JsValue>,
    turn_interrupt_sent: bool,
    turns: Vec<(JsValue, TurnAcc)>,
    thread_id: Option<JsString>,
    turn_id: Option<JsString>,
    corrupt: bool,
    other_threads: Vec<JsValue>,
    foreign: u64,
    subagent: Vec<JsValue>,
    subagent_interrupted: bool,
    disable_agents: bool,
    request_denial: Option<JsValue>,
    deny_at: Option<Instant>,
    deny_timed_out: bool,
    degen_at: Option<Instant>,
    degen_timed_out: bool,
    turn_at: Option<Instant>,
    timed_out: bool,
    start_res: Option<Option<JsValue>>,
    start_err: Option<RpcFailure>,
    ws_limit: f64,
    deny_grace_ms: f64,
    rpc_ms: f64,
}

impl RunState {
    fn note(&mut self, s: &JsString) {
        if self.notes.len() < MAX_NOTES {
            self.notes.push(JsValue::String(clip(s, 300)));
        }
    }

    fn own_acc(&self) -> Option<&TurnAcc> {
        let tid = JsValue::String(self.turn_id.clone()?);
        self.turns
            .iter()
            .find(|(k, _)| same(Some(k), Some(&tid)))
            .map(|(_, a)| a)
    }

    fn acc_index(&self, tid: &JsValue) -> Option<usize> {
        self.turns
            .iter()
            .position(|(k, _)| same(Some(k), Some(tid)))
    }

    fn live_value(&self, l: Live) -> JsValue {
        match l {
            Live::Notes => JsValue::Array(self.notes.clone()),
            Live::ServerRequests => JsValue::Array(
                self.server_requests
                    .iter()
                    .map(|r| {
                        obj(vec![
                            ("method", r.method.clone()),
                            ("at", jstr(&r.at)),
                            ("answered", jstr(r.answered)),
                            ("after_send", JsValue::Bool(r.after_send)),
                            ("turn_id", r.turn_id.clone()),
                        ])
                    })
                    .collect(),
            ),
            Live::TurnInterrupts => JsValue::Array(self.turn_interrupts.clone()),
            Live::Stats => self.stats.borrow().value(),
            Live::TurnErrors => {
                JsValue::Array(self.own_acc().map(|a| a.errors.clone()).unwrap_or_default())
            }
            Live::Rerouted => JsValue::Array(
                self.own_acc()
                    .map(|a| a.rerouted.clone())
                    .unwrap_or_default(),
            ),
            Live::Subagent => JsValue::Array(self.subagent.clone()),
        }
    }

    /// Object.assign(rec, patch) with live bindings for shared arrays.
    fn assign(&mut self, entries: Vec<(&str, Pv)>) {
        for (k, v) in entries {
            self.live.retain(|(key, _)| key != k);
            match v {
                Pv::V(v) => self.j.set(k, v),
                Pv::L(l) => {
                    let v = self.live_value(l);
                    self.j.set(k, v);
                    self.live.push((k.to_string(), l));
                }
            }
        }
    }

    fn save(&mut self) -> Result<(), JournalError> {
        for (k, l) in self.live.clone() {
            let v = self.live_value(l);
            self.j.set(&k, v);
        }
        self.j.save()
    }

    fn patch(&mut self, entries: Vec<(&str, Pv)>) -> Result<(), JournalError> {
        self.assign(entries);
        self.j.touch();
        self.save()
    }

    fn transition(&mut self, state: &str, entries: Vec<(&str, Pv)>) -> Result<(), JournalError> {
        self.assign(entries);
        self.j.mark(state)?;
        self.save()
    }

    fn rec(&self) -> JsValue {
        self.j.value()
    }

    /// interruptTurn: every reason is recorded; this call's turn gets one turn/interrupt.
    fn interrupt_turn(&mut self, srv: &mut Server, reason: &str, wait_ms: f64) {
        let send = !self.turn_interrupt_sent;
        self.turn_interrupt_sent = true;
        self.turn_interrupts.push(obj(vec![
            ("reason", jstr(reason)),
            ("at", now_v()),
            ("sent", JsValue::Bool(send)),
        ]));
        if !send {
            return;
        }
        let params = obj(vec![
            (
                "threadId",
                self.thread_id
                    .clone()
                    .map_or(JsValue::Null, JsValue::String),
            ),
            (
                "turnId",
                self.turn_id.clone().map_or(JsValue::Null, JsValue::String),
            ),
        ]);
        if let Err(e) = srv.send_detached(
            "turn/interrupt",
            params,
            wait_ms,
            None,
            Detached::Interrupt(reason.to_string()),
        ) {
            self.interrupt_failed(reason, &e);
        }
    }

    fn interrupt_failed(&mut self, reason: &str, e: &RpcFailure) {
        let mut m = js(&format!("turn/interrupt({reason}) 실패: "));
        m.push_js(&e.message);
        self.note(&m);
    }

    fn subagent_seen(&mut self, srv: &mut Server, what: &JsString) {
        if !self.disable_agents {
            return;
        }
        if self.subagent.len() < 8 {
            self.subagent.push(obj(vec![
                ("what", JsValue::String(clip(what, 200))),
                ("at", now_v()),
            ]));
        }
        if self.sent
            && self.thread_id.is_some()
            && self.turn_id.is_some()
            && !self.subagent_interrupted
        {
            self.subagent_interrupted = true;
            let rpc = self.rpc_ms;
            self.interrupt_turn(srv, "subagent", rpc);
        }
    }

    /// interruptForDenial: one interrupt and the grace timer once a post-send denial meets a known turn.
    fn interrupt_for_denial(&mut self, srv: &mut Server) {
        if self.finished
            || self.request_denial.is_some()
            || self.thread_id.is_none()
            || self.turn_id.is_none()
            || self.own_acc().is_some_and(|a| a.completed.is_some())
            || !self.server_requests.iter().any(|r| r.after_send)
        {
            return;
        }
        let rd = obj(vec![
            (
                "thread_id",
                JsValue::String(self.thread_id.clone().unwrap_or_default()),
            ),
            (
                "turn_id",
                JsValue::String(self.turn_id.clone().unwrap_or_default()),
            ),
            ("interrupt_at", now_v()),
            ("grace_ms", JsValue::Number(self.deny_grace_ms)),
        ]);
        self.request_denial = Some(rd.clone());
        if let Err(e) = self.patch(vec![("request_denial", Pv::V(rd))]) {
            self.note(&js(&format!("request_denial 기록 실패: {}", e.short())));
        }
        let rpc = self.rpc_ms;
        self.interrupt_turn(srv, "request_denied", rpc);
        self.deny_at = Some(Instant::now() + node_delay(self.deny_grace_ms));
    }

    fn acc_for(&mut self, tid: &JsValue) -> Option<usize> {
        if let Some(i) = self.acc_index(tid) {
            return Some(i);
        }
        if self.turns.len() >= MAX_TRACKED_TURNS {
            return None;
        }
        self.turns.push((tid.clone(), TurnAcc::default()));
        Some(self.turns.len() - 1)
    }

    fn on_delta(&mut self, srv: &mut Server, i: usize, p: Option<&JsValue>, tid: &JsValue) {
        let ws_limit = self.ws_limit;
        let acc = &mut self.turns[i].1;
        let (Some(d), Some(item)) = (text(get(p, "delta")), text(get(p, "itemId"))) else {
            return;
        };
        if ws_limit <= 0.0 || acc.degenerate.is_some() || d.is_empty() {
            return;
        }
        let runs = acc.ws_runs.get_or_insert_with(Vec::new);
        let carry = runs.iter().find(|(k, _)| k == item).map_or(0, |(_, v)| *v);
        let (mut peak, mut next) = (0usize, 0usize);
        let u = &d.0;
        let mut i0 = 0;
        while i0 < u.len() {
            if !is_js_space(u[i0]) {
                i0 += 1;
                continue;
            }
            let end = (i0..u.len())
                .find(|&k| !is_js_space(u[k]))
                .unwrap_or(u.len());
            let len = end - i0 + if i0 == 0 { carry } else { 0 };
            peak = peak.max(len);
            if end == u.len() {
                next = len;
            }
            i0 = end;
        }
        let known = runs.iter().position(|(k, _)| k == item);
        match known {
            Some(k) => runs[k].1 = next,
            None if runs.len() < 4096 => runs.push((item.clone(), next)),
            None => {}
        }
        if (peak as f64) < ws_limit {
            return;
        }
        let deg = obj(vec![
            ("item_id", JsValue::String(item.clone())),
            ("turn_id", tid.clone()),
            ("whitespace_run_chars", JsValue::Number(peak as f64)),
            ("limit", JsValue::Number(ws_limit)),
            ("at", now_v()),
        ]);
        acc.degenerate = Some(deg.clone());
        srv.note(obj(vec![("output_degenerate", deg.clone())]));
        if self.sent && !self.finished {
            let mut turns_obj = match self.j.field("output_degenerate_turns") {
                Some(JsValue::Object(o)) => o.clone(),
                _ => JsObject::new(),
            };
            turns_obj.insert(tostr(Some(tid)), deg.clone());
            let mut entries = vec![("output_degenerate_turns", Pv::V(JsValue::Object(turns_obj)))];
            if !truthy(self.j.field("output_degenerate")) {
                entries.push(("output_degenerate", Pv::V(deg)));
            }
            if let Err(e) = self.patch(entries) {
                self.note(&js(&format!("output_degenerate 기록 실패: {}", e.short())));
            }
        }
    }
}

impl Handler for RunState {
    fn on_parse_error(&mut self) {
        self.corrupt = true;
    }

    fn on_server_request(&mut self, srv: &mut Server, msg: &JsValue) {
        let (body, answered) = crate::server::denial(msg);
        self.server_requests.push(SrvReq {
            method: or_null(get(Some(msg), "method")),
            at: now_iso(),
            answered,
            after_send: self.sent,
            turn_id: self.turn_id.clone().map_or(JsValue::Null, JsValue::String),
        });
        if !self.finished
            && let Err(e) = self.patch(vec![("server_requests", Pv::L(Live::ServerRequests))])
        {
            self.note(&js(&format!("server_requests 기록 실패: {}", e.short())));
        }
        srv.respond(get(Some(msg), "id"), body);
        self.interrupt_for_denial(srv);
    }

    fn on_notification(&mut self, srv: &mut Server, msg: &JsValue) {
        let m = Some(msg);
        let method = text(get(m, "method"))
            .map(JsString::to_utf8_lossy)
            .unwrap_or_default();
        let params = get(m, "params");
        let empty = obj(vec![]);
        let p = if truthy(params) { params } else { Some(&empty) };
        if method == "thread/started" {
            let id = get(get(p, "thread"), "id");
            let mine = self.thread_id.clone().map(JsValue::String);
            if truthy(id) && !same(id, mine.as_ref()) {
                if !self.sent {
                    self.other_threads
                        .push(id.cloned().unwrap_or(JsValue::Null));
                } else {
                    let mut w = js("thread/started ");
                    w.push_js(&tostr(id));
                    self.subagent_seen(srv, &w);
                }
            }
            return;
        }
        if method == "item/started" || method == "item/completed" {
            let t = get(get(p, "item"), "type");
            if is(t, "collabAgentToolCall") || is(t, "subAgentActivity") {
                let mut w = js(&format!("{method} "));
                w.push_js(&tostr(t));
                self.subagent_seen(srv, &w);
            }
        }
        if ["configWarning", "warning", "deprecationNotice"].contains(&method.as_str()) {
            let s = get(p, "summary");
            let body = if truthy(s) {
                tostr(s)
            } else if truthy(get(p, "message")) {
                tostr(get(p, "message"))
            } else {
                JsString::default()
            };
            let mut n = js(&format!("{method}: "));
            n.push_js(&body);
            self.note(&n);
            return;
        }
        if method == "thread/archived" || method == "thread/unarchived" {
            return;
        }
        let pt = get(p, "threadId");
        if !truthy(pt) {
            return;
        }
        let mine = self.thread_id.clone().map(JsValue::String);
        if mine.is_none() || !same(pt, mine.as_ref()) {
            self.foreign += 1;
            return;
        }
        let tid = if method == "turn/completed" || method == "turn/started" {
            get(get(p, "turn"), "id")
        } else {
            get(p, "turnId")
        };
        if !truthy(tid) {
            return;
        }
        let tid = tid.cloned().unwrap_or(JsValue::Null);
        if let Some(own) = &self.turn_id
            && !same(Some(&tid), Some(&JsValue::String(own.clone())))
        {
            self.foreign += 1;
            return;
        }
        let Some(i) = self.acc_for(&tid) else {
            self.corrupt = true;
            return;
        };
        match method.as_str() {
            "item/completed" => {
                let it = get(p, "item");
                let acc = &mut self.turns[i].1;
                let Some(t) = text(get(it, "text"))
                    .filter(|_| truthy(it) && is(get(it, "type"), "agentMessage"))
                else {
                    return;
                };
                let h = sha256_hex(t.to_utf8_lossy().as_bytes());
                let id = get(it, "id").cloned();
                if let Some((_, prev)) = acc.ids.iter().find(|(k, _)| same(k.as_ref(), id.as_ref()))
                {
                    if *prev != h {
                        acc.conflict = true;
                    }
                    return;
                }
                if acc.ids.len() < 4096 {
                    acc.ids.push((id.clone(), h));
                }
                acc.messages += 1;
                let msg = Msg {
                    id,
                    text: t.clone(),
                    phase: or_null(get(it, "phase")),
                };
                if is(Some(&msg.phase), "final_answer") {
                    acc.last_final = Some(msg.clone());
                }
                acc.last_any = Some(msg);
            }
            "thread/tokenUsage/updated" => {
                let tu = get(p, "tokenUsage");
                let total = norm_breakdown(get(tu, "total"));
                let last = norm_breakdown(get(tu, "last"));
                let u = &mut self.turns[i].1.usage;
                let ctx = finite(get(get(tu, "last"), "inputTokens")).filter(|v| *v >= 0.0);
                let win = finite(get(tu, "modelContextWindow")).filter(|v| *v > 0.0);
                u.observed = Some((
                    ctx.map_or(JsValue::Null, JsValue::Number),
                    win.map_or(JsValue::Null, JsValue::Number),
                ));
                let (Some(total), Some(last)) = (total, last) else {
                    u.invalid = true;
                    u.count += 1;
                    return;
                };
                if let Some(f) = &u.final_total {
                    if USAGE_FIELDS.iter().all(|k| bd(f, k) == bd(&total, k)) {
                        u.dups += 1;
                        return;
                    }
                    if USAGE_FIELDS.iter().any(|k| bd(&total, k) < bd(f, k)) {
                        u.non_monotonic = true;
                    }
                }
                if u.first.is_none() {
                    u.first = Some((total.clone(), last));
                }
                u.count += 1;
                u.final_total = Some(total);
            }
            "item/agentMessage/delta" => self.on_delta(srv, i, p, &tid),
            "turn/completed" => {
                let acc = &mut self.turns[i].1;
                if acc.completed.is_none() && truthy(get(p, "turn")) {
                    acc.completed = get(p, "turn").cloned();
                }
            }
            "model/rerouted" => {
                let mut o = JsObject::new();
                for (to, from) in [
                    ("from", "fromModel"),
                    ("to", "toModel"),
                    ("reason", "reason"),
                ] {
                    if let Some(v) = get(p, from) {
                        o.insert(js(to), v.clone());
                    }
                }
                self.turns[i].1.rerouted.push(JsValue::Object(o));
            }
            "error" => {
                let acc = &mut self.turns[i].1;
                if acc.errors.len() < 4 {
                    acc.errors.push(obj(vec![
                        (
                            "message",
                            JsValue::String(clip_v(get(get(p, "error"), "message"), 300)),
                        ),
                        (
                            "will_retry",
                            JsValue::Bool(matches!(get(p, "willRetry"), Some(JsValue::Bool(true)))),
                        ),
                    ]));
                }
            }
            _ => {}
        }
    }

    fn on_detached(&mut self, _srv: &mut Server, tag: Detached, res: RpcResult) {
        match (tag, res) {
            (Detached::TurnStart, Ok(v)) => self.start_res = Some(v),
            (Detached::TurnStart, Err(e)) => self.start_err = Some(e),
            (Detached::Interrupt(reason), Err(e)) => self.interrupt_failed(&reason, &e),
            (Detached::Interrupt(_), Ok(_)) => {}
        }
    }

    fn deadline(&self) -> Option<Instant> {
        [self.deny_at, self.degen_at, self.turn_at]
            .into_iter()
            .flatten()
            .min()
    }

    fn on_timer(&mut self, now: Instant) {
        if self.turn_at.is_some_and(|d| d <= now) {
            self.turn_at = None;
            self.timed_out = true;
        }
        if self.degen_at.is_some_and(|d| d <= now) {
            self.degen_at = None;
            self.degen_timed_out = true;
        }
        if self.deny_at.is_some_and(|d| d <= now) {
            self.deny_at = None;
            self.deny_timed_out = true;
        }
    }

    fn on_signal(&mut self, srv: &mut Server, name: &str) {
        if self.finished {
            return;
        }
        let s = if self.sent {
            "UNKNOWN"
        } else {
            "FAILED_BEFORE_SEND"
        };
        self.finished = true;
        self.deny_at = None;
        let _ = self.transition(
            s,
            vec![
                (
                    "outcome",
                    Pv::V(obj(vec![
                        ("code", jstr("CODEX_APP_SERVER_RUNNER_SIGNAL")),
                        ("detail", jstr(name)),
                    ])),
                ),
                ("notes", Pv::L(Live::Notes)),
                ("server_requests", Pv::L(Live::ServerRequests)),
                ("turn_interrupts", Pv::L(Live::TurnInterrupts)),
            ]
            .into_iter()
            .chain(
                srv.log_saturation()
                    .map(|d| ("log_failure", Pv::V(log_failure_value(&d)))),
            )
            .collect(),
        );
        srv.kill();
        std::process::exit(i32::from(if self.sent {
            EXIT_UNKNOWN
        } else {
            EXIT_NOT_SENT
        }));
    }
}

struct Ctx {
    st: RunState,
    server: Option<Server>,
    opened_thread: Option<JsString>,
    grace_ms: f64,
}

impl Ctx {
    /// finish: the terminal transition, then archive and shutdown that never change it.
    async fn finish(
        &mut self,
        state: &str,
        code: &str,
        detail: &str,
        exit: u8,
        patch: Vec<(&str, Pv)>,
    ) -> u8 {
        let st = &mut self.st;
        if st.finished {
            return exit;
        }
        st.finished = true;
        st.deny_at = None;
        let mut entries = vec![
            (
                "outcome",
                Pv::V(obj(vec![
                    ("code", jstr(code)),
                    ("detail", JsValue::String(clip(&js(detail), 600))),
                ])),
            ),
            ("notes", Pv::L(Live::Notes)),
            ("server_requests", Pv::L(Live::ServerRequests)),
            ("turn_interrupts", Pv::L(Live::TurnInterrupts)),
            (
                "events",
                if self.server.is_some() {
                    Pv::L(Live::Stats)
                } else {
                    Pv::V(JsValue::Null)
                },
            ),
        ];
        entries.extend(patch);
        if let Some(d) = self.server.as_ref().and_then(Server::log_saturation) {
            entries.push(("log_failure", Pv::V(log_failure_value(&d))));
        }
        if let Err(e) = st.transition(state, entries) {
            diag(&format!(
                "기록을 쓰지 못했다({}) — 결과를 넘기지 않는다",
                e.short()
            ));
            if let Some(srv) = self.server.as_mut() {
                srv.shutdown(st, self.grace_ms).await;
            }
            return if st.sent { EXIT_UNKNOWN } else { EXIT_NOT_SENT };
        }
        let rpc_ms = st.rpc_ms;
        if let (Some(thread), Some(srv)) = (self.opened_thread.clone(), self.server.as_mut())
            && state != "UNKNOWN"
            && srv.exited.is_none()
        {
            let wait = rpc_ms.min(ARCHIVE_RPC_MS);
            let params = obj(vec![("threadId", JsValue::String(thread.clone()))]);
            let ta: Vec<(&str, JsValue)> = match srv
                .request(st, "thread/archive", params, wait)
                .await
            {
                Ok(_) => vec![("status", jstr("archived"))],
                Err(e) => {
                    diag(&format!(
                        "[WARN] thread {} 보관(thread/archive) 실패 — 판정·결과에는 영향 없음(Codex 스레드 목록에 남는다): {}",
                        thread.to_utf8_lossy(),
                        clip(&e.message, 200).to_utf8_lossy()
                    ));
                    vec![
                        ("status", jstr("failed")),
                        ("detail", JsValue::String(clip(&e.message, 300))),
                    ]
                }
            };
            let mut o = match st.j.field("thread_archive") {
                Some(JsValue::Object(o)) => o.clone(),
                _ => JsObject::new(),
            };
            o.insert(js("thread_id"), JsValue::String(thread));
            for (k, v) in ta {
                o.insert(js(k), v);
            }
            o.insert(js("at"), now_v());
            if let Err(e) = st.patch(vec![("thread_archive", Pv::V(JsValue::Object(o)))]) {
                diag(&format!("보관 결과 기록 실패: {}", e.short()));
            }
        }
        if let Some(srv) = self.server.as_mut() {
            let info = srv.shutdown(st, self.grace_ms).await;
            let i = Some(&info);
            let anomaly = state == "RESULT_READY"
                && !truthy(get(i, "forced"))
                && (!matches!(get(i, "signal"), Some(JsValue::Null))
                    || !matches!(
                        get(i, "exit_code"),
                        Some(JsValue::Null) | Some(JsValue::Number(0.0))
                    ));
            let mut o = match info {
                JsValue::Object(o) => o,
                _ => JsObject::new(),
            };
            o.insert(js("exit_anomaly"), JsValue::Bool(anomaly));
            if let Err(e) = st.patch(vec![("server", Pv::V(JsValue::Object(o)))]) {
                diag(&format!("서버 종료 정보 기록 실패: {}", e.short()));
            }
        }
        // Archive and shutdown (which joins the log writers) can saturate or break a log after the terminal transition (DEC-024).
        let late_log_failure = self
            .server
            .as_ref()
            .and_then(Server::log_saturation)
            .filter(|d| !detail.contains(d.as_str()));
        let (state, code, detail, exit) = match late_log_failure {
            None => (state, code, detail.to_string(), exit),
            Some(d) => {
                let (state, exit) = if st.sent {
                    ("UNKNOWN", EXIT_UNKNOWN)
                } else {
                    ("FAILED_BEFORE_SEND", EXIT_NOT_SENT)
                };
                let code = "CODEX_APP_SERVER_INTERNAL_ERROR";
                let detail = format!("Error: {d}");
                let outcome = obj(vec![
                    ("code", jstr(code)),
                    ("detail", JsValue::String(clip(&js(&detail), 600))),
                ]);
                let entries = vec![
                    ("outcome", Pv::V(outcome)),
                    ("log_failure", Pv::V(log_failure_value(&d))),
                ];
                if let Err(e) = st.transition(state, entries) {
                    diag(&format!("로그 실패 기록을 쓰지 못했다: {}", e.short()));
                }
                (state, code, detail, exit)
            }
        };
        // Until this patch the logs of a sent call are unconfirmed, so the Shell neither accepts nor reuses its result.
        let exit = if st.j.field("log_state").is_some() {
            let closed = match self.server.as_ref().and_then(Server::log_saturation) {
                Some(_) => "failed",
                None => "closed",
            };
            match st.patch(vec![("log_state", Pv::V(jstr(closed)))]) {
                Ok(()) => exit,
                Err(e) => {
                    diag(&format!("로그 마감 기록 실패: {}", e.short()));
                    if exit == EXIT_OK { EXIT_UNKNOWN } else { exit }
                }
            }
        } else {
            exit
        };
        let r = st.rec();
        let tail = if detail.is_empty() {
            String::new()
        } else {
            format!(" — {}", clip(&js(&detail), 300).to_utf8_lossy())
        };
        diag(&format!(
            "{}/{} {}: {state} {code}{tail}",
            tostr(get(Some(&r), "role")).to_utf8_lossy(),
            tostr(get(Some(&r), "key")).to_utf8_lossy(),
            tostr(get(Some(&r), "invocation_id")).to_utf8_lossy()
        ));
        exit
    }

    async fn fail_early(&mut self, code: &str, detail: &str) -> u8 {
        self.finish("FAILED_BEFORE_SEND", code, detail, EXIT_NOT_SENT, vec![])
            .await
    }

    async fn unknown(&mut self, code: &str, detail: &str, patch: Vec<(&str, Pv)>) -> u8 {
        self.finish("UNKNOWN", code, detail, EXIT_UNKNOWN, patch)
            .await
    }

    async fn request(&mut self, method: &str, params: JsValue, ms: f64) -> RpcResult {
        let srv = self.server.as_mut().expect("server started");
        srv.request(&mut self.st, method, params, ms).await
    }

    async fn pump(&mut self) {
        let srv = self.server.as_mut().expect("server started");
        srv.pump(&mut self.st, None).await;
    }

    /// DEC-024: a saturated log queue ends the call through run()'s internal-failure path.
    fn logs_ok(&self) -> Result<(), String> {
        match self.server.as_ref().and_then(Server::log_saturation) {
            Some(detail) => Err(detail),
            None => Ok(()),
        }
    }
}

/// `log_state` of a sent call: open from SEND_UNCONFIRMED until finish has joined the log writers (then closed or failed).
const LOG_STATE_OPEN: &str = "open";

/// Kept apart from `outcome` so reconcile can refuse to recover the call however it ended (DEC-024).
fn log_failure_value(detail: &str) -> JsValue {
    obj(vec![
        ("detail", JsValue::String(clip(&js(detail), 600))),
        ("at", now_v()),
    ])
}

fn kind_code(e: &RpcFailure, other: &str) -> String {
    match e.kind {
        "RPC_TIMEOUT" => "CODEX_APP_SERVER_RPC_TIMEOUT".into(),
        "SERVER_EXITED" => "CODEX_APP_SERVER_EXITED".into(),
        _ => other.into(),
    }
}

fn read_text(path: Option<&JsValue>) -> Result<String, String> {
    let Some(JsValue::String(p)) = path else {
        return Err(format!(
            "The \"path\" argument must be of type string or an instance of Buffer or URL. Received {}",
            tostr(path).to_utf8_lossy()
        ));
    };
    let p = p.to_utf8_lossy();
    std::fs::read(&p)
        .map(|b| String::from_utf8_lossy(&b).into_owned())
        .map_err(|e| crate::js::fs_message(&e, "open", &p))
}

pub async fn run(file: &str) -> u8 {
    let j = match Journal::load(file) {
        Ok(j) => j,
        Err(LoadError::Fatal(m)) => {
            diag(&format!("치명적 오류: {m}"));
            return EXIT_USAGE;
        }
        Err(LoadError::NotObject) => {
            diag(&format!(
                "기록 상태가 PREPARED 가 아님(undefined) — 실행하지 않는다: {file}"
            ));
            return EXIT_USAGE;
        }
    };
    let state = j.field("state").cloned();
    if !is(state.as_ref(), "PREPARED") {
        diag(&format!(
            "기록 상태가 PREPARED 가 아님({}) — 실행하지 않는다: {file}",
            tostr(state.as_ref()).to_utf8_lossy()
        ));
        return EXIT_USAGE;
    }
    let rec0 = j.value();
    let r = Some(&rec0);
    let timeouts = get(r, "timeouts");
    let num_or = |v: Option<&JsValue>, d: f64| match v {
        None | Some(JsValue::Null) => d,
        v => number(v).unwrap_or(f64::NAN),
    };
    let rpc_ms = num_or(get(timeouts, "rpc_ms"), 120000.0);
    let turn_ms = num_or(get(timeouts, "turn_ms"), 0.0);
    let grace_ms = num_or(get(timeouts, "shutdown_ms"), 5000.0);
    let wd = get(r, "watchdog");
    let ws_limit = if matches!(get(wd, "active"), Some(JsValue::Bool(true))) {
        integer(get(wd, "whitespace_run_chars")).unwrap_or(0.0)
    } else {
        0.0
    };
    let ws_grace_ms = integer(get(wd, "grace_ms")).unwrap_or(30000.0);
    let deny_grace_ms = integer(get(timeouts, "deny_grace_ms"))
        .filter(|v| *v > 0.0)
        .unwrap_or(30000.0);
    let signals = Signals::install();
    let st = RunState {
        stats: Rc::new(RefCell::new(Stats::default())),
        j,
        live: Vec::new(),
        finished: false,
        sent: false,
        notes: Vec::new(),
        server_requests: Vec::new(),
        turn_interrupts: Vec::new(),
        turn_interrupt_sent: false,
        turns: Vec::new(),
        thread_id: None,
        turn_id: None,
        corrupt: false,
        other_threads: Vec::new(),
        foreign: 0,
        subagent: Vec::new(),
        subagent_interrupted: false,
        disable_agents: truthy(get(r, "disable_agents")),
        request_denial: None,
        deny_at: None,
        deny_timed_out: false,
        degen_at: None,
        degen_timed_out: false,
        turn_at: None,
        timed_out: false,
        start_res: None,
        start_err: None,
        ws_limit,
        deny_grace_ms,
        rpc_ms,
    };
    let mut cx = Ctx {
        st,
        server: None,
        opened_thread: None,
        grace_ms,
    };
    let code = match body(&mut cx, &rec0, signals, turn_ms, ws_grace_ms).await {
        Ok(code) => code,
        Err(msg) => {
            let sent = cx.st.sent;
            let state = if sent {
                "UNKNOWN"
            } else {
                "FAILED_BEFORE_SEND"
            };
            cx.finish(
                state,
                "CODEX_APP_SERVER_INTERNAL_ERROR",
                &format!("Error: {msg}"),
                if sent { EXIT_UNKNOWN } else { EXIT_NOT_SENT },
                vec![],
            )
            .await
        }
    };
    if let Some(srv) = cx.server.as_ref() {
        srv.kill();
    }
    code
}

/// The try block of run(); an Err is a thrown record or result write failure.
async fn body(
    cx: &mut Ctx,
    rec0: &JsValue,
    signals: Option<Signals>,
    turn_ms: f64,
    ws_grace_ms: f64,
) -> Result<u8, String> {
    let r = Some(rec0);
    let rpc_ms = cx.st.rpc_ms;
    let s = |k: &str| tostr(get(r, k)).to_utf8_lossy();
    cx.st
        .patch(vec![(
            "runtime_pid",
            Pv::V(JsValue::Number(f64::from(std::process::id()))),
        )])
        .map_err(|e| e.message)?;
    let prompt = match read_text(get(r, "prompt_file")) {
        Ok(p) => p,
        Err(m) => {
            return Ok(cx
                .fail_early("CODEX_APP_SERVER_PROMPT_UNREADABLE", &m)
                .await);
        }
    };
    if !is(get(r, "prompt_sha256"), &sha256_hex(prompt.as_bytes())) {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_PROMPT_CHANGED",
                "기록한 prompt 지문과 파일 내용이 다르다",
            )
            .await);
    }
    let mut schema: Option<JsValue> = None;
    if truthy(get(r, "schema_file")) {
        let raw = match read_text(get(r, "schema_file")) {
            Ok(raw) => raw,
            Err(m) => {
                return Ok(cx
                    .fail_early("CODEX_APP_SERVER_SCHEMA_UNREADABLE", &m)
                    .await);
            }
        };
        if !is(get(r, "schema_sha256"), &sha256_hex(raw.as_bytes())) {
            return Ok(cx
                .fail_early(
                    "CODEX_APP_SERVER_SCHEMA_CHANGED",
                    "기록한 schema 지문과 파일 내용이 다르다",
                )
                .await);
        }
        match parse_lenient(&raw) {
            Ok(v @ JsValue::Object(_)) => schema = Some(v),
            Ok(_) => {
                return Ok(cx
                    .fail_early(
                        "CODEX_APP_SERVER_SCHEMA_UNREADABLE",
                        "schema 가 JSON 객체가 아니다",
                    )
                    .await);
            }
            Err(()) => {
                return Ok(cx
                    .fail_early(
                        "CODEX_APP_SERVER_SCHEMA_UNREADABLE",
                        "Unexpected token in JSON",
                    )
                    .await);
            }
        }
    }
    let disable_agents = cx.st.disable_agents;
    if disable_agents
        && !matches!(get(r, "agents_policy_overrides"), Some(JsValue::Array(a)) if !a.is_empty())
    {
        return Ok(cx
            .fail_early("CODEX_APP_SERVER_AGENTS_POLICY_UNVERIFIED", "기록에 하위 Agent 금지 설정(agents_policy_overrides)이 없다 — 금지 없이 워커를 띄우지 않는다")
            .await);
    }
    let needs_hook = is(get(r, "role_kind"), "edit");
    if needs_hook && let Some((detail, code, gate)) = required_hook_static_check(rec0) {
        cx.st
            .patch(vec![("hook_gate", Pv::V(gate))])
            .map_err(|e| e.message)?;
        return Ok(cx.fail_early(code, &detail).await);
    }
    let hook_before = needs_hook.then(|| hook_file_hashes(rec0));
    let mut srv = Server::new(
        s("codex_bin"),
        server_args(rec0),
        s("project_root"),
        [&s("events_log"), &s("sent_log"), &s("stderr_log")],
        signals,
    );
    srv.stats = cx.st.stats.clone();
    if let Err(m) = srv.start() {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_SPAWN_FAILED",
                &format!("{}: {m}", s("codex_bin")),
            )
            .await);
    }
    cx.server = Some(srv);

    let opt_out = match get(r, "opt_out_notifications") {
        v if truthy(v) => v.cloned().unwrap_or(JsValue::Null),
        _ => JsValue::Array(vec![]),
    };
    let init = {
        let srv = cx.server.as_mut().expect("server started");
        initialize(srv, &mut cx.st, opt_out, rpc_ms).await
    };
    cx.logs_ok()?;
    if let Err(e) = init {
        let code = kind_code(&e, "CODEX_APP_SERVER_INIT_FAILED");
        return Ok(cx
            .fail_early(&code, &format!("initialize: {}", e.message.to_utf8_lossy()))
            .await);
    }
    if cx.st.corrupt {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_EVENT_PARSE",
                "handshake 중 JSON 으로 읽을 수 없는 출력",
            )
            .await);
    }
    if disable_agents {
        let v = {
            let srv = cx.server.as_mut().expect("server started");
            verify_agents_policy(srv, &mut cx.st, rec0, rpc_ms, None).await
        };
        cx.logs_ok()?;
        cx.st
            .patch(vec![("agents_policy", Pv::V(v.value))])
            .map_err(|e| e.message)?;
        if !v.ok {
            return Ok(cx.fail_early(v.code, &v.detail).await);
        }
    }
    if needs_hook {
        let (ok, code, detail, value) = {
            let srv = cx.server.as_mut().expect("server started");
            verify_required_hook(srv, &mut cx.st, rec0, rpc_ms, None).await
        };
        cx.logs_ok()?;
        cx.st
            .patch(vec![("hook_gate", Pv::V(value))])
            .map_err(|e| e.message)?;
        if !ok {
            return Ok(cx.fail_early(code, &detail).await);
        }
        if cx.st.corrupt {
            return Ok(cx
                .fail_early(
                    "CODEX_APP_SERVER_EVENT_PARSE",
                    "필수 훅 확인 중 JSON 으로 읽을 수 없는 출력",
                )
                .await);
        }
    }

    let resume = is(get(r, "mode"), "resume");
    let rec_thread = or_null(get(r, "thread_id"));
    let common = |extra: Vec<(&str, JsValue)>, front: Vec<(&str, JsValue)>| {
        let mut v = front;
        v.extend([
            ("model", or_null(get(r, "model"))),
            ("cwd", or_null(get(r, "project_root"))),
            ("approvalPolicy", jstr("never")),
            ("sandbox", or_null(get(r, "sandbox"))),
        ]);
        v.extend(extra);
        let mut o = JsObject::new();
        for (k, x) in v {
            if get(
                r,
                match k {
                    "model" => "model",
                    "cwd" => "project_root",
                    "sandbox" => "sandbox",
                    _ => "",
                },
            )
            .is_some()
                || !["model", "cwd", "sandbox"].contains(&k)
            {
                o.insert(js(k), x);
            }
        }
        JsValue::Object(o)
    };
    if resume {
        let res = cx
            .request(
                "thread/unarchive",
                obj(vec![("threadId", rec_thread.clone())]),
                rpc_ms,
            )
            .await;
        cx.logs_ok()?;
        let thread_s = tostr(Some(&rec_thread)).to_utf8_lossy();
        match &res {
            Err(e) if e.kind == "RPC_TIMEOUT" => {
                return Ok(cx
                    .fail_early(
                        "CODEX_APP_SERVER_RPC_TIMEOUT",
                        &format!("thread/unarchive {thread_s}: {}", e.message.to_utf8_lossy()),
                    )
                    .await);
            }
            Err(e) if e.kind == "SERVER_EXITED" => {
                return Ok(cx
                    .fail_early(
                        "CODEX_APP_SERVER_EXITED",
                        &format!("thread/unarchive {thread_s}: {}", e.message.to_utf8_lossy()),
                    )
                    .await);
            }
            Err(e) => {
                let mut n =
                    js("thread/unarchive(보관돼 있지 않거나 되살리지 못함 — 재개를 시도한다): ");
                n.push_js(&e.message);
                cx.st.note(&n);
            }
            Ok(_) => cx.opened_thread = Some(tostr(Some(&rec_thread))),
        }
        cx.st
            .patch(vec![(
                "thread_archive",
                Pv::V(obj(vec![(
                    "unarchived_before_resume",
                    JsValue::Bool(res.is_ok()),
                )])),
            )])
            .map_err(|e| e.message)?;
    }
    let th = if resume {
        let mut extra = vec![("excludeTurns", JsValue::Bool(true))];
        if let Some(tier) = get(r, "service_tier") {
            extra.push(("serviceTier", tier.clone()));
        }
        let p = common(extra, vec![("threadId", rec_thread.clone())]);
        cx.request("thread/resume", p, rpc_ms).await
    } else {
        let p = common(vec![("ephemeral", JsValue::Bool(false))], vec![]);
        cx.request("thread/start", p, rpc_ms).await
    };
    cx.logs_ok()?;
    let th = match th {
        Ok(v) => v.unwrap_or(JsValue::Null),
        Err(e) => {
            let code = kind_code(&e, "CODEX_APP_SERVER_THREAD_ERROR");
            let m = if resume {
                "thread/resume"
            } else {
                "thread/start"
            };
            return Ok(cx
                .fail_early(&code, &format!("{m}: {}", e.message.to_utf8_lossy()))
                .await);
        }
    };
    let t = Some(&th);
    let tid = text(get(get(t, "thread"), "id"))
        .filter(|x| !x.is_empty())
        .cloned();
    if let Some(tid) = &tid {
        cx.opened_thread = Some(if resume {
            tostr(Some(&rec_thread))
        } else {
            tid.clone()
        });
    }
    let Some(tid) = tid else {
        return Ok(cx
            .fail_early("CODEX_APP_SERVER_THREAD_ERROR", "응답에 thread.id 가 없다")
            .await);
    };
    if resume && !same(Some(&JsValue::String(tid.clone())), Some(&rec_thread)) {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_THREAD_MISMATCH",
                &format!(
                    "요청 {} / 응답 {}",
                    tostr(Some(&rec_thread)).to_utf8_lossy(),
                    tid.to_utf8_lossy()
                ),
            )
            .await);
    }
    let mut echo_vals = vec![
        ("model", or_null(get(t, "model"))),
        ("model_provider", or_null(get(t, "modelProvider"))),
        ("reasoning_effort", or_null(get(t, "reasoningEffort"))),
        ("approval_policy", or_null(get(t, "approvalPolicy"))),
        ("sandbox_type", or_null(get(get(t, "sandbox"), "type"))),
        ("cwd", or_null(get(t, "cwd"))),
        ("ephemeral", or_null(get(get(t, "thread"), "ephemeral"))),
        ("cli_version", or_null(get(get(t, "thread"), "cliVersion"))),
    ];
    let answered_tier = or_null(get(t, "serviceTier"));
    if !matches!(answered_tier, JsValue::Null) {
        echo_vals.push(("service_tier", answered_tier));
    }
    let e = |k: &str| {
        echo_vals
            .iter()
            .find(|(n, _)| *n == k)
            .map(|(_, v)| v.clone())
            .unwrap_or(JsValue::Null)
    };
    let ts = |v: &JsValue| tostr(Some(v)).to_utf8_lossy();
    let mut mism = Vec::new();
    if !same(Some(&e("model")), get(r, "model")) {
        mism.push(format!("model {}≠{}", ts(&e("model")), s("model")));
    }
    if !is(Some(&e("approval_policy")), "never") {
        mism.push(format!(
            "approvalPolicy {}≠never",
            crate::js::json(Some(&e("approval_policy"))).to_utf8_lossy()
        ));
    }
    let want_sandbox = match s("sandbox").as_str() {
        "read-only" => Some("readOnly"),
        "workspace-write" => Some("workspaceWrite"),
        _ => None,
    };
    let sandbox_ok = match want_sandbox {
        Some(w) => is(Some(&e("sandbox_type")), w),
        None => false,
    };
    if !sandbox_ok {
        mism.push(format!(
            "sandbox {}≠{}",
            ts(&e("sandbox_type")),
            want_sandbox.unwrap_or("undefined")
        ));
    }
    if !matches!(e("reasoning_effort"), JsValue::Null)
        && !same(Some(&e("reasoning_effort")), get(r, "effort"))
    {
        mism.push(format!(
            "effort {}≠{}",
            ts(&e("reasoning_effort")),
            s("effort")
        ));
    }
    let requested_tier = get(r, "service_tier");
    if requested_tier.is_some() && !same(Some(&e("service_tier")), requested_tier) {
        mism.push(format!(
            "serviceTier {}≠{}",
            ts(&e("service_tier")),
            s("service_tier")
        ));
    }
    let cwd_ok = matches!(e("cwd"), JsValue::String(ref c) if same_real(&c.to_utf8_lossy(), &s("project_root")));
    if !cwd_ok {
        mism.push(format!("cwd {}≠{}", ts(&e("cwd")), s("project_root")));
    }
    if !matches!(e("ephemeral"), JsValue::Bool(false)) {
        mism.push(format!("ephemeral {}≠false", ts(&e("ephemeral"))));
    }
    let echo = obj(echo_vals.clone());
    cx.st
        .patch(vec![
            ("thread_id", Pv::V(JsValue::String(tid.clone()))),
            ("settings_echo", Pv::V(echo)),
        ])
        .map_err(|e| e.message)?;
    if !mism.is_empty() {
        return Ok(cx
            .fail_early("CODEX_APP_SERVER_SETTINGS_MISMATCH", &mism.join(", "))
            .await);
    }
    cx.st.thread_id = Some(tid.clone());
    let tidv = JsValue::String(tid.clone());
    let strangers: Vec<String> = cx
        .st
        .other_threads
        .iter()
        .filter(|x| !same(Some(x), Some(&tidv)))
        .map(|x| tostr(Some(x)).to_utf8_lossy())
        .collect();
    if !strangers.is_empty() {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_THREAD_NOT_UNIQUE",
                &format!(
                    "이 호출의 thread({}) 외에 thread/started {}",
                    tid.to_utf8_lossy(),
                    strangers.join(",")
                ),
            )
            .await);
    }
    if cx.st.corrupt {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_EVENT_PARSE",
                "thread 준비 중 JSON 으로 읽을 수 없는 출력",
            )
            .await);
    }
    if disable_agents {
        let v = {
            let srv = cx.server.as_mut().expect("server started");
            verify_agents_policy(srv, &mut cx.st, rec0, rpc_ms, Some(&tid)).await
        };
        cx.logs_ok()?;
        cx.st
            .patch(vec![("agents_policy", Pv::V(v.value))])
            .map_err(|e| e.message)?;
        if !v.ok {
            return Ok(cx
                .fail_early(
                    v.code,
                    &format!("thread {}: {}", tid.to_utf8_lossy(), v.detail),
                )
                .await);
        }
        if cx.st.corrupt {
            return Ok(cx
                .fail_early(
                    "CODEX_APP_SERVER_EVENT_PARSE",
                    "하위 Agent 금지 확인 중 JSON 으로 읽을 수 없는 출력",
                )
                .await);
        }
    }
    if needs_hook {
        let (ok, code, detail, value) = {
            let srv = cx.server.as_mut().expect("server started");
            verify_required_hook(srv, &mut cx.st, rec0, rpc_ms, Some(&tid)).await
        };
        cx.logs_ok()?;
        cx.st
            .patch(vec![("hook_gate", Pv::V(value))])
            .map_err(|e| e.message)?;
        if !ok {
            return Ok(cx
                .fail_early(code, &format!("thread {}: {detail}", tid.to_utf8_lossy()))
                .await);
        }
        if cx.st.corrupt {
            return Ok(cx
                .fail_early(
                    "CODEX_APP_SERVER_EVENT_PARSE",
                    "필수 훅 확인 중 JSON 으로 읽을 수 없는 출력",
                )
                .await);
        }
    }
    if let Some((code, _)) = cx.server.as_ref().and_then(|x| x.exited.clone()) {
        return Ok(cx
            .fail_early(
                "CODEX_APP_SERVER_EXITED",
                &format!("thread 준비 뒤 서버 종료(exit {})", ts(&code)),
            )
            .await);
    }
    cx.st
        .transition("THREAD_READY", vec![])
        .map_err(|e| e.message)?;

    // ---- turn/start: the intent is on disk before the request bytes are written ----
    let prompt_js = js(&prompt);
    let mut params: Vec<(&str, JsValue)> = vec![
        ("threadId", tidv.clone()),
        (
            "input",
            JsValue::Array(vec![obj(vec![
                ("type", jstr("text")),
                ("text", JsValue::String(prompt_js)),
                ("text_elements", JsValue::Array(vec![])),
            ])]),
        ),
        ("cwd", or_null(get(r, "project_root"))),
        ("approvalPolicy", jstr("never")),
        ("model", or_null(get(r, "model"))),
        ("effort", or_null(get(r, "effort"))),
        ("serviceTier", or_null(get(r, "service_tier"))),
        ("clientUserMessageId", or_null(get(r, "invocation_id"))),
    ];
    let mut log_params = params.clone();
    log_params[1].1 = JsValue::Array(vec![obj(vec![
        ("type", jstr("text")),
        ("text_sha256", or_null(get(r, "prompt_sha256"))),
        ("text_bytes", JsValue::Number(prompt.len() as f64)),
    ])]);
    if let Some(sc) = &schema {
        params.push(("outputSchema", sc.clone()));
        log_params.push((
            "outputSchema",
            obj(vec![("sha256", or_null(get(r, "schema_sha256")))]),
        ));
    }
    let strip_undefined = |v: Vec<(&str, JsValue)>, keys: &[&str]| {
        let mut o = JsObject::new();
        for (k, x) in v {
            let src = match k {
                "cwd" => "project_root",
                "clientUserMessageId" => "invocation_id",
                "serviceTier" => "service_tier",
                "model" | "effort" => k,
                _ => "",
            };
            if keys.contains(&k) && get(r, src).is_none() {
                continue;
            }
            o.insert(js(k), x);
        }
        JsValue::Object(o)
    };
    let optional = [
        "cwd",
        "model",
        "effort",
        "serviceTier",
        "clientUserMessageId",
    ];
    let params = strip_undefined(params, &optional);
    let log_params = strip_undefined(log_params, &optional);
    cx.st
        .transition(
            "SEND_UNCONFIRMED",
            vec![("log_state", Pv::V(jstr(LOG_STATE_OPEN)))],
        )
        .map_err(|e| e.message)?;
    cx.st.sent = true;
    {
        let srv = cx.server.as_mut().expect("server started");
        if let Err(e) = srv.send_detached(
            "turn/start",
            params,
            rpc_ms,
            Some(log_params),
            Detached::TurnStart,
        ) {
            cx.st.start_err = Some(e);
        }
    }
    if turn_ms > 0.0 {
        cx.st.turn_at = Some(Instant::now() + node_delay(turn_ms));
    }
    let mut exit_seen = false;
    let mut degen_interrupted = false;
    let turn_ms_s = crate::js::tostr(Some(&JsValue::Number(turn_ms))).to_utf8_lossy();
    loop {
        cx.logs_ok()?;
        if let Some(e) = cx.st.start_err.clone() {
            cx.st.turn_at = None;
            cx.st.deny_at = None;
            if e.kind == "RPC_ERROR" {
                return Ok(cx
                    .finish(
                        "TURN_FAILED",
                        "CODEX_APP_SERVER_TURN_START_ERROR",
                        &e.message.to_utf8_lossy(),
                        EXIT_TURN_FAILED,
                        vec![],
                    )
                    .await);
            }
            let code = if e.kind == "RPC_TIMEOUT" {
                "CODEX_APP_SERVER_RPC_TIMEOUT"
            } else {
                "CODEX_APP_SERVER_EXITED"
            };
            return Ok(cx
                .unknown(
                    code,
                    &format!("turn/start 응답 미확인: {}", e.message.to_utf8_lossy()),
                    vec![],
                )
                .await);
        }
        let start_ok = cx.st.start_res.as_ref().is_some_and(|r| truthy(r.as_ref()));
        if start_ok && cx.st.turn_id.is_none() {
            let res = cx.st.start_res.clone().flatten();
            let Some(id) = text(get(get(res.as_ref(), "turn"), "id"))
                .filter(|x| !x.is_empty())
                .cloned()
            else {
                cx.st.turn_at = None;
                cx.st.deny_at = None;
                return Ok(cx
                    .unknown(
                        "CODEX_APP_SERVER_TURN_ID_MISSING",
                        "turn/start 응답에 turn.id 가 없다",
                        vec![],
                    )
                    .await);
            };
            let idv = JsValue::String(id.clone());
            cx.st.turn_id = Some(id.clone());
            let before = cx.st.turns.len();
            cx.st.turns.retain(|(k, _)| same(Some(k), Some(&idv)));
            cx.st.foreign += (before - cx.st.turns.len()) as u64;
            let own_degenerate = cx.st.own_acc().and_then(|a| a.degenerate.clone());
            for rq in &mut cx.st.server_requests {
                if rq.after_send && matches!(rq.turn_id, JsValue::Null) {
                    rq.turn_id = idv.clone();
                }
            }
            let mut entries = vec![
                ("turn_id", Pv::V(idv.clone())),
                ("server_requests", Pv::L(Live::ServerRequests)),
            ];
            if own_degenerate.is_some() || truthy(cx.st.j.field("output_degenerate")) {
                entries.push((
                    "output_degenerate",
                    Pv::V(own_degenerate.unwrap_or(JsValue::Null)),
                ));
            }
            cx.st
                .transition("RUNNING", entries)
                .map_err(|e| e.message)?;
            let srv = cx.server.as_mut().expect("server started");
            if !cx.st.subagent.is_empty() && !cx.st.subagent_interrupted {
                cx.st.subagent_interrupted = true;
                cx.st.interrupt_turn(srv, "subagent", rpc_ms);
            }
            let turn = get(res.as_ref(), "turn").cloned();
            let status = get(turn.as_ref(), "status");
            if (is(status, "failed") || is(status, "interrupted"))
                && !cx.st.own_acc().is_some_and(|a| a.completed.is_some())
                && let Some(i) = cx.st.acc_for(&idv)
            {
                cx.st.turns[i].1.completed = turn.clone();
            }
            cx.st.interrupt_for_denial(srv);
        }
        let completed = cx.st.own_acc().is_some_and(|a| a.completed.is_some());
        if completed {
            break;
        }
        let degenerate = cx.st.own_acc().and_then(|a| a.degenerate.clone());
        if degenerate.is_some() && !degen_interrupted {
            degen_interrupted = true;
            let srv = cx.server.as_mut().expect("server started");
            cx.st.interrupt_turn(srv, "output_degenerate", rpc_ms);
            cx.st.degen_at = Some(Instant::now() + node_delay(ws_grace_ms));
        }
        if cx.st.degen_timed_out {
            cx.st.turn_at = None;
            cx.st.deny_at = None;
            let d = degenerate.unwrap_or(JsValue::Null);
            let detail = format!(
                "최종 메시지가 공백만 {}자 이어져(한도 {}) turn/interrupt 를 보냈지만 {}ms 안에 turn/completed 가 없다",
                ts(&or_null(get(Some(&d), "whitespace_run_chars"))),
                ts(&JsValue::Number(cx.st.ws_limit)),
                ts(&JsValue::Number(ws_grace_ms))
            );
            return Ok(cx
                .unknown(
                    "CODEX_APP_SERVER_OUTPUT_DEGENERATE",
                    &detail,
                    vec![("output_degenerate", Pv::V(d))],
                )
                .await);
        }
        if cx.st.deny_timed_out {
            cx.st.turn_at = None;
            cx.st.degen_at = None;
            let methods: Vec<String> = cx
                .st
                .server_requests
                .iter()
                .map(|q| ts(&q.method))
                .collect();
            let detail = format!(
                "서버 요청 {} 을 거절하고 thread {} turn {} 에 turn/interrupt 를 보냈지만 승인 거절 유예 {}ms 안에 turn 이 끝나지 않았다",
                methods.join(","),
                tid.to_utf8_lossy(),
                cx.st.turn_id.clone().unwrap_or_default().to_utf8_lossy(),
                ts(&JsValue::Number(cx.st.deny_grace_ms))
            );
            let mut rd = match cx.st.request_denial.clone() {
                Some(JsValue::Object(o)) => o,
                _ => JsObject::new(),
            };
            rd.insert(js("timed_out"), JsValue::Bool(true));
            rd.insert(js("timed_out_at"), now_v());
            return Ok(cx
                .unknown(
                    "CODEX_APP_SERVER_REQUEST_DENIED_TIMEOUT",
                    &detail,
                    vec![("request_denial", Pv::V(JsValue::Object(rd)))],
                )
                .await);
        }
        if cx.st.timed_out {
            cx.st.degen_at = None;
            cx.st.deny_at = None;
            if cx.st.turn_id.is_some() {
                let srv = cx.server.as_mut().expect("server started");
                cx.st.interrupt_turn(srv, "turn_timeout", 3000.0);
            }
            return Ok(cx
                .unknown(
                    "CODEX_APP_SERVER_TURN_TIMEOUT",
                    &format!("{turn_ms_s}ms 안에 turn/completed 없음"),
                    vec![],
                )
                .await);
        }
        if let Some((code, sig)) = cx.server.as_ref().and_then(|x| x.exited.clone()) {
            if !exit_seen {
                exit_seen = true;
                continue;
            }
            cx.st.turn_at = None;
            cx.st.degen_at = None;
            cx.st.deny_at = None;
            let rec = cx.st.rec();
            let usage = summarize_usage(cx.st.own_acc().map(|a| &a.usage), &rec, true);
            return Ok(cx
                .unknown(
                    "CODEX_APP_SERVER_EXITED",
                    &format!(
                        "turn 완료 전 서버 종료(exit {}, signal {})",
                        ts(&code),
                        ts(&sig)
                    ),
                    vec![("usage", Pv::V(usage))],
                )
                .await);
        }
        cx.pump().await;
    }
    cx.st.turn_at = None;
    cx.st.degen_at = None;
    cx.st.deny_at = None;

    // ---- verdict from observations bound to this call's turn ----
    let rec = cx.st.rec();
    let acc = cx.st.own_acc().expect("completed turn");
    let turn = acc.completed.clone();
    let status = get(turn.as_ref(), "status").cloned();
    let st_v = status.clone().unwrap_or(JsValue::Null);
    let usage = summarize_usage(Some(&acc.usage), &rec, cx.st.corrupt);
    let rerouted_to = acc.rerouted.last().map(|x| get(Some(x), "to").cloned());
    let mut observed = vec![
        ("requested", or_null(get(r, "model"))),
        ("thread_echo", e("model")),
    ];
    match &rerouted_to {
        None => observed.push(("rerouted_to", JsValue::Null)),
        Some(Some(v)) => observed.push(("rerouted_to", v.clone())),
        Some(None) => {}
    }
    let rerouted_text = match &rerouted_to {
        Some(Some(v)) => ts(v),
        Some(None) => "undefined".into(),
        None => "null".into(),
    };
    let degenerate = acc.degenerate.clone();
    let messages = acc.messages;
    let conflict = acc.conflict;
    let rerouted_any = !acc.rerouted.is_empty();
    let fin = pick_final(acc);
    let mut base: Vec<(&str, Pv)> = vec![
        ("turn_status", Pv::V(st_v.clone())),
        ("usage", Pv::V(usage)),
        (
            "foreign_events",
            Pv::V(JsValue::Number(cx.st.foreign as f64)),
        ),
        ("turn_errors", Pv::L(Live::TurnErrors)),
        ("model_rerouted", Pv::L(Live::Rerouted)),
        ("model_observed", Pv::V(obj(observed))),
        ("subagent_activity", Pv::L(Live::Subagent)),
    ];
    let status_s = text(status.as_ref()).map(JsString::to_utf8_lossy);
    let ended = matches!(
        status_s.as_deref(),
        Some("completed" | "failed" | "interrupted")
    );
    if let Some(before) = &hook_before {
        let after = hook_file_hashes(rec0);
        let changed: Vec<String> = before
            .iter()
            .filter(|(f, v)| !same(Some(v), after.iter().find(|(k, _)| k == f).map(|(_, x)| x)))
            .map(|(f, _)| f.clone())
            .collect();
        let to_obj = |v: &Vec<(String, JsValue)>| {
            let mut o = JsObject::new();
            for (k, x) in v {
                o.insert(js(k), x.clone());
            }
            JsValue::Object(o)
        };
        base.push((
            "hook_files",
            Pv::V(obj(vec![
                (
                    "changed",
                    JsValue::Array(changed.iter().map(|c| jstr(c)).collect()),
                ),
                ("before", to_obj(before)),
                ("after", to_obj(&after)),
            ])),
        ));
        if !changed.is_empty() && ended {
            let d = format!(
                "turn 전후로 가드 스크립트 또는 훅 정의가 바뀌었다({}) — 결과를 쓰지 않는다",
                changed.join(", ")
            );
            return Ok(cx
                .finish(
                    "REJECTED",
                    "CODEX_APP_SERVER_HOOK_FILES_CHANGED",
                    &d,
                    EXIT_TURN_FAILED,
                    base,
                )
                .await);
        }
    }
    if !cx.st.subagent.is_empty() && ended {
        let whats: Vec<String> = cx
            .st
            .subagent
            .iter()
            .map(|x| ts(&or_null(get(Some(x), "what"))))
            .collect();
        let d = format!(
            "하위 Agent 금지 확인을 지났는데 turn 중 하위 Agent 활동이 관측됐다({}) — 결과를 쓰지 않는다",
            whats.join("; ")
        );
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_SUBAGENT_OBSERVED",
                &d,
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    }
    let status_t = status.as_ref().map_or_else(|| "undefined".to_string(), ts);
    if let Some(dg) = degenerate {
        base.push(("output_degenerate", Pv::V(dg.clone())));
        let dgv = Some(&dg);
        let why = format!(
            "최종 메시지가 공백만 {}자 이어졌다(한도 {}, item {}) — turn 을 중단했고 결과를 쓰지 않는다(turn.status={status_t})",
            ts(&or_null(get(dgv, "whitespace_run_chars"))),
            ts(&JsValue::Number(cx.st.ws_limit)),
            ts(&or_null(get(dgv, "item_id")))
        );
        return Ok(match status_s.as_deref() {
            Some("completed") => {
                cx.finish(
                    "REJECTED",
                    "CODEX_APP_SERVER_OUTPUT_DEGENERATE",
                    &why,
                    EXIT_TURN_FAILED,
                    base,
                )
                .await
            }
            Some("failed" | "interrupted") => {
                cx.finish(
                    "TURN_FAILED",
                    "CODEX_APP_SERVER_OUTPUT_DEGENERATE",
                    &why,
                    EXIT_TURN_FAILED,
                    base,
                )
                .await
            }
            _ => {
                cx.unknown("CODEX_APP_SERVER_OUTPUT_DEGENERATE", &why, base)
                    .await
            }
        });
    }
    let methods = || {
        cx.st
            .server_requests
            .iter()
            .map(|q| ts(&q.method))
            .collect::<Vec<_>>()
            .join(",")
    };
    match status_s.as_deref() {
        Some("failed") => {
            let m = get(get(turn.as_ref(), "error"), "message");
            let d = if truthy(m) {
                ts(m.unwrap_or(&JsValue::Null))
            } else {
                "turn failed".into()
            };
            return Ok(cx
                .finish(
                    "TURN_FAILED",
                    "CODEX_APP_SERVER_TURN_FAILED",
                    &d,
                    EXIT_TURN_FAILED,
                    base,
                )
                .await);
        }
        Some("interrupted") => {
            let denied = !cx.st.server_requests.is_empty();
            let d = if denied {
                format!("서버 요청 {} 을 수락하지 않고 turn 을 중단했다", methods())
            } else {
                "turn interrupted".into()
            };
            let (state, code) = if denied {
                ("REJECTED", "CODEX_APP_SERVER_REQUEST_DENIED")
            } else {
                ("TURN_FAILED", "CODEX_APP_SERVER_TURN_INTERRUPTED")
            };
            return Ok(cx.finish(state, code, &d, EXIT_TURN_FAILED, base).await);
        }
        Some("completed") => {}
        _ => {
            return Ok(cx
                .unknown(
                    "CODEX_APP_SERVER_TURN_STATUS_UNEXPECTED",
                    &format!("turn.status={status_t}"),
                    base,
                )
                .await);
        }
    }
    if cx.st.corrupt {
        return Ok(cx
            .unknown("CODEX_APP_SERVER_EVENT_PARSE", "turn 은 완료됐지만 이벤트 스트림에 읽을 수 없는 줄이 있어 최종 메시지를 확정할 수 없다(reconcile 로 thread 기록에서 확인)", base)
            .await);
    }
    if !cx.st.server_requests.is_empty() {
        let d = format!("서버 요청 {} — 자동 수락 없음", methods());
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_REQUEST_DENIED",
                &d,
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    }
    if rerouted_any {
        let d = format!("요청 모델 {} → {rerouted_text}", s("model"));
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_MODEL_REROUTED",
                &d,
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    }
    if conflict {
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_ITEM_CONFLICT",
                "같은 agentMessage item 이 서로 다른 내용으로 두 번 완료됐다",
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    }
    let Some(fin) = fin.filter(|f| !js_trim(&f.text).is_empty()) else {
        let d = format!("완료된 최종 agentMessage 없음(완료 메시지 {messages}개)");
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_RESULT_MISSING",
                &d,
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    };
    let text_out = fin.text.to_utf8_lossy();
    if schema.is_some() && !matches!(parse_lenient(&text_out), Ok(JsValue::Object(_))) {
        return Ok(cx
            .finish(
                "REJECTED",
                "CODEX_APP_SERVER_RESULT_NOT_JSON",
                "최종 메시지가 JSON 객체가 아니다(outputSchema 요청)",
                EXIT_TURN_FAILED,
                base,
            )
            .await);
    }
    write_atomic(&s("result_tmp"), text_out.as_bytes()).map_err(|e| e.message)?;
    let mut fm = JsObject::new();
    if let Some(id) = &fin.id {
        fm.insert(js("item_id"), id.clone());
    }
    fm.insert(js("phase"), fin.phase.clone());
    fm.insert(js("bytes"), JsValue::Number(text_out.len() as f64));
    fm.insert(js("sha256"), jstr(&sha256_hex(text_out.as_bytes())));
    fm.insert(js("agent_messages"), JsValue::Number(messages as f64));
    base.push(("final_message", Pv::V(JsValue::Object(fm))));
    Ok(cx.finish("RESULT_READY", "OK", "", EXIT_OK, base).await)
}
