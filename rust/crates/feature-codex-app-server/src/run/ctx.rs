//! Context of one run call: the record state with its server, and how a call ends early or finishes.

use super::*;

pub(super) struct Ctx {
    pub(super) st: RunState,
    pub(super) server: Option<Server>,
    pub(super) opened_thread: Option<JsString>,
    pub(super) grace_ms: f64,
}

impl Ctx {
    /// finish: the terminal transition, then archive and shutdown that never change it.
    pub(super) async fn finish(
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

    pub(super) async fn fail_early(&mut self, code: &str, detail: &str) -> u8 {
        self.finish("FAILED_BEFORE_SEND", code, detail, EXIT_NOT_SENT, vec![])
            .await
    }

    pub(super) async fn unknown(&mut self, code: &str, detail: &str, patch: Vec<(&str, Pv)>) -> u8 {
        self.finish("UNKNOWN", code, detail, EXIT_UNKNOWN, patch)
            .await
    }

    pub(super) async fn request(&mut self, method: &str, params: JsValue, ms: f64) -> RpcResult {
        let srv = self.server.as_mut().expect("server started");
        srv.request(&mut self.st, method, params, ms).await
    }

    pub(super) async fn pump(&mut self) {
        let srv = self.server.as_mut().expect("server started");
        srv.pump(&mut self.st, None).await;
    }

    /// DEC-024: a saturated log queue ends the call through run()'s internal-failure path.
    pub(super) fn logs_ok(&self) -> Result<(), String> {
        match self.server.as_ref().and_then(Server::log_saturation) {
            Some(detail) => Err(detail),
            None => Ok(()),
        }
    }
}
