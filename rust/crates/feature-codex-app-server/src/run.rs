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

mod ctx;
mod state;
mod usage;
mod verdict;
use ctx::*;
use state::*;
use usage::*;
use verdict::verdict;

const MAX_TRACKED_TURNS: usize = 16;
const MAX_NOTES: usize = 8;
const ARCHIVE_RPC_MS: f64 = 30000.0;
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

    verdict(cx, rec0, e("model"), hook_before, schema.is_some()).await
}
