//! Verdict of a finished turn: what the call record and the result file say once the turn of this call
//! has completed, judged only from observations bound to that turn.

use super::*;

pub(super) async fn verdict(
    cx: &mut Ctx,
    rec0: &JsValue,
    echo_model: JsValue,
    hook_before: Option<Vec<(String, JsValue)>>,
    schema_given: bool,
) -> Result<u8, String> {
    let r = Some(rec0);
    let s = |k: &str| tostr(get(r, k)).to_utf8_lossy();
    let ts = |v: &JsValue| tostr(Some(v)).to_utf8_lossy();
    let rec = cx.st.rec();
    let acc = cx.st.own_acc().expect("completed turn");
    let turn = acc.completed.clone();
    let status = get(turn.as_ref(), "status").cloned();
    let st_v = status.clone().unwrap_or(JsValue::Null);
    let usage = summarize_usage(Some(&acc.usage), &rec, cx.st.corrupt);
    let rerouted_to = acc.rerouted.last().map(|x| get(Some(x), "to").cloned());
    let mut observed = vec![
        ("requested", or_null(get(r, "model"))),
        ("thread_echo", echo_model),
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
    if schema_given && !matches!(parse_lenient(&text_out), Ok(JsValue::Object(_))) {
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
