use std::process::ExitCode;

use feature_runtime_core::{JsObject, JsString, JsValue, parse_lenient, sha256_hex, stringify};

mod gate;
mod journal;
mod js;
mod run;
mod server;

const KIND: &str = "feature-codex-app-server";
pub const RUNTIME_VERSION: &str = "1";
pub const EXIT_OK: u8 = 0;
pub const EXIT_USAGE: u8 = 2;
pub const EXIT_NOT_SENT: u8 = 10;
pub const EXIT_TURN_FAILED: u8 = 20;
pub const EXIT_UNKNOWN: u8 = 30;

pub fn diag(m: &str) {
    eprintln!("[codex-app-server] {m}");
}

struct Deny;
impl server::Handler for Deny {}

/// hooksCheck: initialize and hooks/list by cwd only; one verdict line on stdout.
async fn hooks(file: &str) -> u8 {
    let rec = match std::fs::read(file) {
        Ok(b) => match parse_lenient(&String::from_utf8_lossy(&b)) {
            Ok(v) => v,
            Err(()) => {
                diag("사양 파일을 읽을 수 없다: Unexpected token in JSON");
                return EXIT_USAGE;
            }
        },
        Err(e) => {
            diag(&format!(
                "사양 파일을 읽을 수 없다: {}",
                js::fs_message(&e, "open", file)
            ));
            return EXIT_USAGE;
        }
    };
    let r = Some(&rec);
    let say = |v: JsValue| {
        let mut o = JsObject::new();
        for k in ["project_root", "required_hook"] {
            if let Some(x) = js::get(r, k) {
                o.insert(js::js(k), x.clone());
            }
        }
        let ok = matches!(js::get(Some(&v), "ok"), Some(JsValue::Bool(true)));
        if let JsValue::Object(vo) = v {
            for (k, x) in vo.iter() {
                o.insert(k.clone(), x.clone());
            }
        }
        println!("{}", stringify(&JsValue::Object(o), None).to_utf8_lossy());
        if ok { EXIT_OK } else { EXIT_NOT_SENT }
    };
    if let Some((_, _, v)) = gate::required_hook_static_check(&rec) {
        return say(v);
    }
    let s = |k: &str| js::tostr(js::get(r, k)).to_utf8_lossy();
    let unverified = |detail: String| {
        js::obj(vec![
            ("ok", JsValue::Bool(false)),
            ("code", js::jstr("CODEX_APP_SERVER_HOOK_GATE_UNVERIFIED")),
            ("reason", js::jstr("query_failed")),
            ("detail", js::jstr(&detail)),
            ("observed", JsValue::Null),
            ("checked_at", js::now_v()),
        ])
    };
    let args = [
        "app-server",
        "-c",
        "sandbox_mode=\"read-only\"",
        "-c",
        "approval_policy=\"never\"",
        "--listen",
        "stdio://",
    ]
    .map(String::from)
    .to_vec();
    let mut srv = server::Server::new(
        s("codex_bin"),
        args,
        s("project_root"),
        ["/dev/null", "/dev/null", "/dev/null"],
        None,
    );
    let rpc_ms = match js::get(r, "rpc_ms") {
        None | Some(JsValue::Null) => 120000.0,
        v => js::number(v).unwrap_or(f64::NAN),
    };
    if let Err(m) = srv.start() {
        return say(unverified(format!("spawn {}: {m}", s("codex_bin"))));
    }
    let mut h = Deny;
    let verdict = match gate::initialize(&mut srv, &mut h, JsValue::Array(vec![]), rpc_ms).await {
        Ok(()) => {
            gate::verify_required_hook(&mut srv, &mut h, &rec, rpc_ms, None)
                .await
                .3
        }
        Err(e) => unverified(format!("initialize: {}", e.message.to_utf8_lossy())),
    };
    srv.shutdown(&mut h, 5000.0).await;
    srv.kill();
    say(verdict)
}

type Verdict = (&'static str, String, Vec<(&'static str, JsValue)>);

/// `for (const e of v || [])`: arrays by element, strings by code point, other truthy values throw.
fn iterate(v: Option<&JsValue>) -> Result<Vec<JsValue>, String> {
    match v {
        _ if !js::truthy(v) => Ok(Vec::new()),
        Some(JsValue::Array(items)) => Ok(items.clone()),
        Some(JsValue::String(s)) => {
            let (u, mut out, mut i) = (&s.0, Vec::new(), 0);
            while i < u.len() {
                let pair = (0xd800..0xdc00).contains(&u[i])
                    && u.get(i + 1).is_some_and(|n| (0xdc00..0xe000).contains(n));
                let n = if pair { 2 } else { 1 };
                out.push(JsValue::String(JsString(u[i..i + n].to_vec())));
                i += n;
            }
            Ok(out)
        }
        Some(JsValue::Number(n)) => Err(format!(
            "number {} is not iterable (cannot read property Symbol(Symbol.iterator))",
            feature_runtime_core::number_text(*n)
        )),
        Some(JsValue::Bool(b)) => Err(format!(
            "boolean {b} is not iterable (cannot read property Symbol(Symbol.iterator))"
        )),
        _ => Err("object is not iterable (cannot read property Symbol(Symbol.iterator))".into()),
    }
}

/// `v.<key>` that throws on null like JS.
fn prop<'a>(v: &'a JsValue, key: &str) -> Result<Option<&'a JsValue>, String> {
    match v {
        JsValue::Null => Err(format!("Cannot read properties of null (reading '{key}')")),
        v => Ok(js::get(Some(v), key)),
    }
}

/// Object.prototype.hasOwnProperty.call(o, key) && o[key].
fn own<'a>(o: &'a JsValue, key: &JsString) -> Option<&'a JsValue> {
    match o {
        JsValue::Object(m) => m.get(key),
        JsValue::Array(items) => {
            let k = key.to_utf8_lossy();
            k.parse::<usize>()
                .ok()
                .filter(|i| i.to_string() == k)
                .and_then(|i| items.get(i))
        }
        _ => None,
    }
}

/// Object.assign of one possibly undefined value (undefined drops the key from the saved JSON).
fn put(j: &mut journal::Journal, key: &str, v: Option<JsValue>) {
    match v {
        Some(v) => j.set(key, v),
        None => {
            let mut o = JsObject::new();
            for (k, x) in j.rec.iter() {
                if *k != js::js(key) {
                    o.insert(k.clone(), x.clone());
                }
            }
            j.rec = o;
        }
    }
}

/// eventsLogHasServerRequest: Some(true) on the first server request line, None when the log
/// cannot be read, has no line or more unreadable lines than the run counted.
fn events_log_has_server_request(file: Option<&JsValue>, allowance: f64) -> Option<bool> {
    use std::io::BufRead as _;
    let path = js::text(file)?.to_utf8_lossy();
    let mut input = std::io::BufReader::new(std::fs::File::open(path).ok()?);
    let (mut lines, mut unreadable) = (0u64, 0u64);
    let mut buf = Vec::new();
    loop {
        buf.clear();
        if input.read_until(b'\n', &mut buf).ok()? == 0 {
            break;
        }
        let seg = buf.strip_suffix(b"\n").unwrap_or(&buf);
        let seg = seg.strip_suffix(b"\r").unwrap_or(seg);
        for part in seg.split(|b| *b == b'\r') {
            let line = String::from_utf8_lossy(part);
            if js::is_blank(&js::js(&line)) {
                continue;
            }
            lines += 1;
            let msg = match parse_lenient(&line) {
                Ok(m @ JsValue::Object(_)) => m,
                _ => {
                    unreadable += 1;
                    continue;
                }
            };
            let m = Some(&msg);
            if js::text(js::get(m, "method")).is_some()
                && !matches!(js::get(m, "id"), None | Some(JsValue::Null))
            {
                return Some(true);
            }
        }
    }
    (lines > 0 && unreadable as f64 <= allowance).then_some(false)
}

async fn items_of(
    srv: &mut server::Server,
    h: &mut Deny,
    thread_id: &JsValue,
    turn_id: Option<&JsValue>,
    rpc_ms: f64,
) -> Result<Vec<JsValue>, String> {
    let mut all = Vec::new();
    let mut cursor = JsValue::Null;
    for _ in 0..20 {
        let mut params = vec![("threadId", thread_id.clone())];
        if let Some(t) = turn_id {
            params.push(("turnId", t.clone()));
        }
        params.push(("limit", JsValue::Number(100.0)));
        params.push(("cursor", cursor));
        let r = srv
            .request(h, "thread/items/list", js::obj(params), rpc_ms)
            .await
            .map_err(|e| e.message.to_utf8_lossy())?;
        for e in iterate(js::get(r.as_ref(), "data"))? {
            if js::same(prop(&e, "turnId")?, turn_id) {
                all.push(js::or_null(js::get(Some(&e), "item")));
            }
        }
        cursor = js::or_null(js::get(r.as_ref(), "nextCursor"));
        if !js::truthy(Some(&cursor)) {
            break;
        }
    }
    Ok(all)
}

/// The try block of reconcile(): thread queries and, with full evidence, the record transition.
async fn query(
    j: &mut journal::Journal,
    srv: &mut server::Server,
    h: &mut Deny,
    rpc_ms: f64,
) -> Result<Verdict, String> {
    let rec = j.value();
    let r = Some(&rec);
    let thread_id = js::or_null(js::get(r, "thread_id"));
    let opt_out = match js::get(r, "opt_out_notifications") {
        v if js::truthy(v) => js::or_null(v),
        _ => JsValue::Array(vec![]),
    };
    gate::initialize(srv, h, opt_out, rpc_ms)
        .await
        .map_err(|e| e.message.to_utf8_lossy())?;
    let params = js::obj(vec![
        ("threadId", thread_id.clone()),
        ("includeTurns", JsValue::Bool(false)),
    ]);
    let meta = srv
        .request(h, "thread/read", params, rpc_ms)
        .await
        .map_err(|e| e.message.to_utf8_lossy())?;
    let meta_id = js::get(js::get(meta.as_ref(), "thread"), "id");
    if !js::same(meta_id, Some(&thread_id)) {
        let d = format!(
            "thread/read 가 다른 thread 를 돌려줬다({})",
            js::tostr(meta_id).to_utf8_lossy()
        );
        return Ok(("INSUFFICIENT_EVIDENCE", d, vec![]));
    }
    let invocation = js::get(r, "invocation_id");
    let has_client = |items: &[JsValue]| {
        items.iter().any(|it| {
            js::is(js::get(Some(it), "type"), "userMessage")
                && js::same(js::get(Some(it), "clientId"), invocation)
        })
    };
    let rec_turn = js::get(r, "turn_id").filter(|t| js::truthy(Some(t)));
    let (mut target, mut items, mut cursor, mut scanned) = (None, None, JsValue::Null, 0u64);
    'outer: for _ in 0..5 {
        let params = js::obj(vec![
            ("threadId", thread_id.clone()),
            ("limit", JsValue::Number(20.0)),
            ("sortDirection", js::jstr("desc")),
            ("itemsView", js::jstr("notLoaded")),
            ("cursor", cursor),
        ]);
        let res = srv
            .request(h, "thread/turns/list", params, rpc_ms)
            .await
            .map_err(|e| e.message.to_utf8_lossy())?;
        for t in iterate(js::get(res.as_ref(), "data"))? {
            scanned += 1;
            let tid = prop(&t, "id")?.cloned();
            if let Some(want) = rec_turn {
                if js::same(tid.as_ref(), Some(want)) {
                    target = Some(t);
                    break 'outer;
                }
                continue;
            }
            let its = items_of(srv, h, &thread_id, tid.as_ref(), rpc_ms).await?;
            if has_client(&its) {
                target = Some(t);
                items = Some(its);
                break 'outer;
            }
        }
        cursor = js::or_null(js::get(res.as_ref(), "nextCursor"));
        if !js::truthy(Some(&cursor)) {
            break;
        }
    }
    let Some(target) = target else {
        let d = format!(
            "thread 의 turn {scanned}개 중 이 호출에 결속된 turn 을 찾지 못했다 — 미실행으로 단정하지 않는다(기록 그대로)"
        );
        return Ok(("NOT_FOUND", d, vec![]));
    };
    let t = Some(&target);
    let target_id = js::get(t, "id").cloned();
    let status = js::get(t, "status").cloned();
    let items = match items {
        Some(items) => items,
        None => items_of(srv, h, &thread_id, target_id.as_ref(), rpc_ms).await?,
    };
    let mut user_text = JsString::default();
    for it in &items {
        if !js::is(js::get(Some(it), "type"), "userMessage") {
            continue;
        }
        let content = match js::get(Some(it), "content") {
            v if !js::truthy(v) => Vec::new(),
            Some(JsValue::Array(c)) => c.clone(),
            _ => return Err("(it.content || []).filter is not a function".into()),
        };
        for c in &content {
            if js::is(prop(c, "type")?, "text") {
                user_text.push_js(&js::tostr_or_empty(js::get(Some(c), "text")));
            }
        }
    }
    let user_bytes = user_text.to_utf8_lossy();
    let mut evidence = JsObject::new();
    let mut ev = |k: &str, v: Option<JsValue>| {
        if let Some(v) = v {
            evidence.insert(js::js(k), v);
        }
    };
    ev("thread_id", Some(thread_id.clone()));
    ev("turn_id", target_id.clone());
    ev("turn_status", status.clone());
    let client_match = has_client(&items);
    ev("client_id_match", Some(JsValue::Bool(client_match)));
    let prompt_match = !user_text.is_empty()
        && js::is(
            js::get(r, "prompt_sha256"),
            &sha256_hex(user_bytes.as_bytes()),
        );
    ev("prompt_sha256_match", Some(JsValue::Bool(prompt_match)));
    let evidence_v = JsValue::Object(evidence.clone());
    let with_ev = || vec![("evidence", evidence_v.clone())];
    if !client_match && !prompt_match {
        return Ok((
            "INSUFFICIENT_EVIDENCE",
            "그 turn 의 사용자 메시지가 이 호출의 prompt 라는 증거(clientId·내용 지문)가 없다"
                .into(),
            with_ev(),
        ));
    }
    let status_t = js::tostr(status.as_ref()).to_utf8_lossy();
    let st = status.as_ref();
    if js::is(st, "inProgress") {
        return Ok((
            "STILL_RUNNING",
            "turn 이 아직 진행 중으로 기록돼 있다".into(),
            with_ev(),
        ));
    }
    if js::is(st, "failed") || js::is(st, "interrupted") {
        put(j, "turn_id", target_id.clone());
        put(j, "turn_status", status.clone());
        j.set("recovered", JsValue::Bool(true));
        j.set("evidence", evidence_v.clone());
        j.set(
            "outcome",
            js::obj(vec![
                ("code", js::jstr("CODEX_APP_SERVER_TURN_FAILED")),
                ("detail", js::jstr(&format!("reconcile: turn {status_t}"))),
            ]),
        );
        j.mark("TURN_FAILED").map_err(|e| e.message)?;
        j.save().map_err(|e| e.message)?;
        let d = format!("turn 이 {status_t} 로 끝났다 — 결과 없음");
        return Ok(("TURN_FAILED", d, with_ev()));
    }
    if !js::is(st, "completed") {
        return Ok((
            "INSUFFICIENT_EVIDENCE",
            format!("turn.status={status_t}"),
            with_ev(),
        ));
    }
    let tid_key = js::tostr(target_id.as_ref());
    let tid_t = tid_key.to_utf8_lossy();
    let by_turn = js::get(r, "output_degenerate_turns")
        .filter(|v| matches!(v, JsValue::Object(_) | JsValue::Array(_)));
    let summary = js::get(r, "output_degenerate");
    let degen = by_turn
        .and_then(|o| own(o, &tid_key))
        .filter(|v| js::truthy(Some(v)))
        .or_else(|| {
            let st = js::get(summary, "turn_id");
            (js::truthy(summary) && (!js::truthy(st) || js::same(st, target_id.as_ref())))
                .then_some(summary)
                .flatten()
        });
    if let Some(dg) = degen {
        let d = format!(
            "이 호출의 turn({tid_t})은 최종 메시지가 공백만 {}자 이어져(한도 {}) 중단됐다 — 완료로 기록돼 있어도 결과로 복구하지 않는다(기록 그대로)",
            js::tostr(js::get(Some(dg), "whitespace_run_chars")).to_utf8_lossy(),
            js::tostr(js::get(Some(dg), "limit")).to_utf8_lossy()
        );
        return Ok(("OUTPUT_DEGENERATE", d, with_ev()));
    }
    let journal_requests: &[JsValue] = match js::get(r, "server_requests") {
        Some(JsValue::Array(a)) => a,
        _ => &[],
    };
    let mut denial_fields: Vec<&str> = Vec::new();
    if journal_requests.iter().any(|q| {
        let t = js::get(Some(q), "turn_id");
        matches!(t, None | Some(JsValue::Null)) || js::same(t, target_id.as_ref())
    }) {
        denial_fields.push("server_requests");
    }
    if matches!(
        js::get(r, "request_denial"),
        Some(JsValue::Object(_) | JsValue::Array(_))
    ) {
        denial_fields.push("request_denial");
    }
    if let Some(JsValue::Array(a)) = js::get(r, "turn_interrupts")
        && a.iter()
            .any(|q| js::is(js::get(Some(q), "reason"), "request_denied"))
    {
        denial_fields.push("turn_interrupts");
    }
    let code = js::get(js::get(r, "outcome"), "code");
    if js::is(code, "CODEX_APP_SERVER_REQUEST_DENIED")
        || js::is(code, "CODEX_APP_SERVER_REQUEST_DENIED_TIMEOUT")
    {
        denial_fields.push("outcome");
    }
    let mut denial_source = (!denial_fields.is_empty()).then_some("journal");
    // A runtime that writes log_state journals every server request before answering it, so a missing or cut-off events log is no evidence against it; a request line found there still is.
    let journal_is_complete = js::get(r, "log_state").is_some();
    if denial_source.is_none() && journal_requests.is_empty() {
        let allowance = js::integer(js::get(js::get(r, "events"), "parse_errors")).unwrap_or(0.0);
        match events_log_has_server_request(js::get(r, "events_log"), allowance) {
            None if journal_is_complete => {}
            None => {
                let mut e = evidence.clone();
                e.insert(js::js("events_log_checked"), JsValue::Bool(false));
                return Ok((
                    "INSUFFICIENT_EVIDENCE",
                    "호출 기록에 거절 흔적이 없고 이 호출의 이벤트 로그를 열 수 없거나 손상됐다(빈 로그 · 실행 중 센 parse_errors 보다 많은 읽을 수 없는 줄) — 서버 요청을 거절하지 않았다는 증거가 없어 결과로 복구하지 않는다(기록 그대로)".into(),
                    vec![("evidence", JsValue::Object(e))],
                ));
            }
            Some(true) => denial_source = Some("events_log"),
            Some(false) => {}
        }
    }
    if let Some(src) = denial_source {
        let basis = if src == "journal" {
            format!("호출 기록의 {}", denial_fields.join("·"))
        } else {
            "이 호출의 이벤트 로그".into()
        };
        let mut e = evidence.clone();
        e.insert(js::js("denial_source"), js::jstr(src));
        if src == "journal" {
            let fields = denial_fields.iter().map(|f| js::jstr(f)).collect();
            e.insert(js::js("denial_fields"), JsValue::Array(fields));
        }
        let d = format!(
            "이 호출은 서버 요청을 거절했다(근거: {basis}) — turn({tid_t})이 완료로 기록돼 있어도 결과로 복구하지 않는다(기록 그대로)"
        );
        return Ok(("REQUEST_DENIED", d, vec![("evidence", JsValue::Object(e))]));
    }
    let mut acc = run::TurnAcc::default();
    for it in &items {
        let i = Some(it);
        if let (true, Some(text)) = (
            js::is(js::get(i, "type"), "agentMessage"),
            js::text(js::get(i, "text")),
        ) {
            let m = run::Msg {
                id: js::get(i, "id").cloned(),
                text: text.clone(),
                phase: js::or_null(js::get(i, "phase")),
            };
            acc.messages += 1;
            if js::is(Some(&m.phase), "final_answer") {
                acc.last_final = Some(m.clone());
            }
            acc.last_any = Some(m);
        }
    }
    let Some(fin) = run::pick_final(&acc).filter(|f| !js::js_trim(&f.text).is_empty()) else {
        return Ok((
            "INSUFFICIENT_EVIDENCE",
            "완료 turn 에 최종 agentMessage 가 없다".into(),
            with_ev(),
        ));
    };
    let text_out = fin.text.to_utf8_lossy();
    if js::truthy(js::get(r, "schema_file"))
        && !matches!(parse_lenient(&text_out), Ok(JsValue::Object(_)))
    {
        return Ok((
            "INSUFFICIENT_EVIDENCE",
            "최종 메시지가 JSON 객체가 아니다".into(),
            with_ev(),
        ));
    }
    let result_tmp = js::tostr(js::get(r, "result_tmp")).to_utf8_lossy();
    journal::write_atomic(&result_tmp, text_out.as_bytes()).map_err(|e| e.message)?;
    let mut fm = JsObject::new();
    if let Some(id) = &fin.id {
        fm.insert(js::js("item_id"), id.clone());
    }
    fm.insert(js::js("phase"), fin.phase.clone());
    fm.insert(js::js("bytes"), JsValue::Number(text_out.len() as f64));
    fm.insert(js::js("sha256"), js::jstr(&sha256_hex(text_out.as_bytes())));
    fm.insert(
        js::js("agent_messages"),
        JsValue::Number(acc.messages as f64),
    );
    put(j, "turn_id", target_id);
    j.set("turn_status", js::jstr("completed"));
    j.set("recovered", JsValue::Bool(true));
    j.set("evidence", evidence_v.clone());
    j.set("final_message", JsValue::Object(fm));
    j.set(
        "usage",
        js::obj(vec![
            ("source", js::jstr("reconcile")),
            ("updates", JsValue::Number(0.0)),
            ("duplicates", JsValue::Number(0.0)),
            ("baseline_total", JsValue::Null),
            ("baseline_provenance", JsValue::Null),
            ("final_total", JsValue::Null),
            ("delta", JsValue::Null),
            ("context_last_turn", JsValue::Null),
            ("context_window", JsValue::Null),
            ("status", js::jstr("unavailable")),
            ("error", js::jstr("USAGE_RECOVERED_NO_EVENTS")),
        ]),
    );
    j.set(
        "outcome",
        js::obj(vec![
            ("code", js::jstr("OK")),
            (
                "detail",
                js::jstr("reconcile: 저장된 thread 기록에서 완료 결과를 복구했다(새 turn 없음)"),
            ),
        ]),
    );
    if j.field("log_state").is_some() {
        j.set("log_state", js::jstr("recovered"));
    }
    j.mark("RESULT_READY").map_err(|e| e.message)?;
    j.save().map_err(|e| e.message)?;
    Ok((
        "RECOVERED",
        "완료 결과를 복구했다 — 재실행하면 새 turn 없이 이 결과가 호출자의 게이트로 간다".into(),
        with_ev(),
    ))
}

/// reconcile: read-only recovery from the stored record and thread queries; never sends
/// turn/start. One verdict line on stdout, exit 0 (2 when the record cannot be read).
async fn reconcile(file: &str) -> u8 {
    let mut j = match journal::Journal::load(file) {
        Ok(j) => Some(j),
        Err(journal::LoadError::Fatal(m)) => {
            diag(&format!("치명적 오류: {m}"));
            return EXIT_USAGE;
        }
        Err(journal::LoadError::NotObject) => None,
    };
    let say = |rec: &JsObject, (verdict, detail, extra): Verdict| {
        let mut o = JsObject::new();
        o.insert(js::js("verdict"), js::jstr(verdict));
        o.insert(js::js("detail"), js::jstr(&detail));
        let rv = JsValue::Object(rec.clone());
        let r = Some(&rv);
        for k in ["key", "invocation_id"] {
            if let Some(v) = js::get(r, k) {
                o.insert(js::js(k), v.clone());
            }
        }
        o.insert(js::js("thread_id"), js::or_null(js::get(r, "thread_id")));
        o.insert(js::js("turn_id"), js::or_null(js::get(r, "turn_id")));
        if let Some(v) = js::get(r, "state") {
            o.insert(js::js("state"), v.clone());
        }
        for (k, v) in extra {
            o.insert(js::js(k), v);
        }
        println!("{}", stringify(&JsValue::Object(o), None).to_utf8_lossy());
        EXIT_OK
    };
    let Some(j) = j.as_mut() else {
        return say(
            &JsObject::new(),
            (
                "NOT_APPLICABLE",
                "상태 undefined 는 불명 상태가 아니다".into(),
                vec![],
            ),
        );
    };
    let state = j.field("state");
    // RESULT_READY with open logs: the runtime died between the terminal transition and closing its logs, so the result is neither accepted nor reused.
    let unclosed_result = js::is(state, "RESULT_READY") && js::is(j.field("log_state"), "open");
    if !unclosed_result
        && !["SEND_UNCONFIRMED", "RUNNING", "UNKNOWN"]
            .iter()
            .any(|s| js::is(state, s))
    {
        let d = format!(
            "상태 {} 는 불명 상태가 아니다",
            js::tostr(state).to_utf8_lossy()
        );
        return say(&j.rec, ("NOT_APPLICABLE", d, vec![]));
    }
    let log_failure = j.field("log_failure").filter(|v| js::truthy(Some(v)));
    if log_failure.is_some() || js::is(j.field("log_state"), "failed") {
        let d = format!(
            "이 호출은 로그 기록 실패({})로 끝났다 — 이벤트 로그가 온전하다는 증거가 없어 결과로 복구하지 않는다(기록 그대로)",
            log_failure.map_or("log_state=failed".into(), |lf| js::tostr(js::get(
                Some(lf),
                "detail"
            ))
            .to_utf8_lossy())
        );
        return say(&j.rec, ("LOG_FAILED", d, vec![]));
    }
    if !js::truthy(j.field("thread_id")) {
        return say(
            &j.rec,
            (
                "INSUFFICIENT_EVIDENCE",
                "기록에 thread id 가 없다".into(),
                vec![],
            ),
        );
    }
    let rec = j.value();
    let r = Some(&rec);
    let s = |k: &str| js::tostr(js::get(r, k)).to_utf8_lossy();
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis());
    let base = format!("{}.reconcile-{now_ms}", s("events_log"));
    let args = [
        "app-server",
        "-c",
        "sandbox_mode=\"read-only\"",
        "-c",
        "approval_policy=\"never\"",
        "--listen",
        "stdio://",
    ]
    .map(String::from)
    .to_vec();
    let mut srv = server::Server::new(
        s("codex_bin"),
        args,
        s("project_root"),
        [
            &format!("{base}.jsonl"),
            &format!("{base}.sent.jsonl"),
            &format!("{base}.stderr.log"),
        ],
        None,
    );
    let timeouts = js::get(r, "timeouts");
    let num_or = |v: Option<&JsValue>, d: f64| match v {
        None | Some(JsValue::Null) => d,
        v => js::number(v).unwrap_or(f64::NAN),
    };
    let rpc_ms = num_or(js::get(timeouts, "rpc_ms"), 120000.0);
    let grace_ms = num_or(js::get(timeouts, "shutdown_ms"), 5000.0);
    if let Err(m) = srv.start() {
        srv.kill();
        return say(&j.rec, ("QUERY_FAILED", format!("spawn: {m}"), vec![]));
    }
    let mut h = Deny;
    let verdict = query(j, &mut srv, &mut h, rpc_ms)
        .await
        .unwrap_or_else(|m| ("QUERY_FAILED", m, vec![]));
    let code = say(&j.rec, verdict);
    srv.shutdown(&mut h, grace_ms).await;
    srv.kill();
    code
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    if let [flag] = args.as_slice()
        && flag == "--runtime-info"
    {
        return match feature_runtime_core::print_runtime_info(
            KIND,
            &[
                ("hook_gate", "3"),
                ("record_version", "1"),
                ("runtime_version", r#""1""#),
            ],
        ) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("[codex-app-server] {e}");
                ExitCode::from(EXIT_USAGE)
            }
        };
    }
    let cmd = args.first().map(String::as_str);
    let file = args.get(1).filter(|f| !f.is_empty());
    let (Some(cmd @ ("run" | "reconcile" | "hooks")), Some(file)) = (cmd, file) else {
        diag(&format!(
            "사용: {KIND} --runtime-info | run|reconcile <turn-record.json> | hooks <spec.json>"
        ));
        return ExitCode::from(EXIT_USAGE);
    };
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            diag(&format!("치명적 오류: {e}"));
            return ExitCode::from(EXIT_USAGE);
        }
    };
    let code = rt.block_on(async {
        match cmd {
            "run" => run::run(file).await,
            "reconcile" => reconcile(file).await,
            _ => hooks(file).await,
        }
    });
    std::process::exit(i32::from(code));
}
