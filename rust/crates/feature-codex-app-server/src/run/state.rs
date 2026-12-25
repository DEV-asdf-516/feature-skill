//! State of one run call: the call record, its live fields, tracked turns and the notification handler.

use super::*;

/// Record fields that hold a live array or object of this call (JS shares the reference).
#[derive(Clone, Copy, PartialEq)]
pub(super) enum Live {
    Notes,
    ServerRequests,
    TurnInterrupts,
    Stats,
    TurnErrors,
    Rerouted,
    Subagent,
}

pub(super) enum Pv {
    V(JsValue),
    L(Live),
}

pub(super) struct SrvReq {
    pub(super) method: JsValue,
    at: String,
    answered: &'static str,
    pub(super) after_send: bool,
    pub(super) turn_id: JsValue,
}

pub(super) struct RunState {
    pub(super) j: Journal,
    pub(super) live: Vec<(String, Live)>,
    pub(super) stats: Rc<RefCell<Stats>>,
    pub(super) finished: bool,
    pub(super) sent: bool,
    pub(super) notes: Vec<JsValue>,
    pub(super) server_requests: Vec<SrvReq>,
    pub(super) turn_interrupts: Vec<JsValue>,
    pub(super) turn_interrupt_sent: bool,
    pub(super) turns: Vec<(JsValue, TurnAcc)>,
    pub(super) thread_id: Option<JsString>,
    pub(super) turn_id: Option<JsString>,
    pub(super) corrupt: bool,
    pub(super) other_threads: Vec<JsValue>,
    pub(super) foreign: u64,
    pub(super) subagent: Vec<JsValue>,
    pub(super) subagent_interrupted: bool,
    pub(super) disable_agents: bool,
    pub(super) request_denial: Option<JsValue>,
    pub(super) deny_at: Option<Instant>,
    pub(super) deny_timed_out: bool,
    pub(super) degen_at: Option<Instant>,
    pub(super) degen_timed_out: bool,
    pub(super) turn_at: Option<Instant>,
    pub(super) timed_out: bool,
    pub(super) start_res: Option<Option<JsValue>>,
    pub(super) start_err: Option<RpcFailure>,
    pub(super) ws_limit: f64,
    pub(super) deny_grace_ms: f64,
    pub(super) rpc_ms: f64,
}

impl RunState {
    pub(super) fn note(&mut self, s: &JsString) {
        if self.notes.len() < MAX_NOTES {
            self.notes.push(JsValue::String(clip(s, 300)));
        }
    }

    pub(super) fn own_acc(&self) -> Option<&TurnAcc> {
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

    pub(super) fn patch(&mut self, entries: Vec<(&str, Pv)>) -> Result<(), JournalError> {
        self.assign(entries);
        self.j.touch();
        self.save()
    }

    pub(super) fn transition(
        &mut self,
        state: &str,
        entries: Vec<(&str, Pv)>,
    ) -> Result<(), JournalError> {
        self.assign(entries);
        self.j.mark(state)?;
        self.save()
    }

    pub(super) fn rec(&self) -> JsValue {
        self.j.value()
    }

    /// interruptTurn: every reason is recorded; this call's turn gets one turn/interrupt.
    pub(super) fn interrupt_turn(&mut self, srv: &mut Server, reason: &str, wait_ms: f64) {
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
    pub(super) fn interrupt_for_denial(&mut self, srv: &mut Server) {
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

    pub(super) fn acc_for(&mut self, tid: &JsValue) -> Option<usize> {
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
