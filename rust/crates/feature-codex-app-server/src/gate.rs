//! Handshake and the zero-model-call policy gates: initialize, verifyAgentsPolicy,
//! requiredHookStaticCheck, hookFileHashes and verifyRequiredHook.

use feature_runtime_core::{JsObject, JsString, JsValue, sha256_hex};

use crate::js::{
    clip_v, get, is, js, js_trim, json, jstr, now_v, obj, or_null, path_join, same, same_real,
    text, tostr, truthy,
};
use crate::server::{Handler, RpcFailure, Server};

const SUBAGENT_FEATURES: [&str; 2] = ["multi_agent_v2", "multi_agent"];

fn s(v: Option<&JsValue>) -> String {
    tostr(v).to_utf8_lossy()
}

fn list(v: Option<&JsValue>) -> &[JsValue] {
    match v {
        Some(JsValue::Array(items)) => items,
        _ => &[],
    }
}

pub async fn initialize(
    srv: &mut Server,
    h: &mut dyn Handler,
    opt_out: JsValue,
    rpc_ms: f64,
) -> Result<(), RpcFailure> {
    let params = obj(vec![
        (
            "clientInfo",
            obj(vec![
                ("name", jstr("feature-skill")),
                ("title", JsValue::Null),
                ("version", jstr(crate::RUNTIME_VERSION)),
            ]),
        ),
        (
            "capabilities",
            obj(vec![
                ("experimentalApi", JsValue::Bool(false)),
                ("optOutNotificationMethods", opt_out),
            ]),
        ),
    ]);
    srv.request(h, "initialize", params, rpc_ms).await?;
    srv.notify("initialized")
}

pub struct Verdict {
    pub ok: bool,
    pub code: &'static str,
    pub detail: String,
    pub value: JsValue,
}

/// verifyAgentsPolicy: effective config and experimental features show the sub-agent ban.
pub async fn verify_agents_policy(
    srv: &mut Server,
    h: &mut dyn Handler,
    rec: &JsValue,
    rpc_ms: f64,
    thread_id: Option<&JsString>,
) -> Verdict {
    let mut observed: Vec<(&str, JsValue)> = vec![
        (
            "thread_id",
            thread_id.map_or(JsValue::Null, |t| JsValue::String(t.clone())),
        ),
        ("config", JsValue::Null),
        ("features", JsValue::Null),
    ];
    let finish = |ok: bool, code: &'static str, detail: String, observed: Vec<(&str, JsValue)>| {
        let value = obj(vec![
            ("ok", JsValue::Bool(ok)),
            ("code", jstr(code)),
            ("detail", jstr(&detail)),
            ("observed", obj(observed)),
        ]);
        Verdict {
            ok,
            code,
            detail,
            value,
        }
    };
    const UNVERIFIED: &str = "CODEX_APP_SERVER_AGENTS_POLICY_UNVERIFIED";
    const NOT_ENFORCED: &str = "CODEX_APP_SERVER_AGENTS_POLICY_NOT_ENFORCED";
    let params = obj(vec![
        ("includeLayers", JsValue::Bool(false)),
        ("cwd", or_null(get(Some(rec), "project_root"))),
    ]);
    let cfg = match srv.request(h, "config/read", params, rpc_ms).await {
        Ok(v) => v,
        Err(e) => {
            return finish(
                false,
                UNVERIFIED,
                format!("config/read: {}", e.message.to_utf8_lossy()),
                observed,
            );
        }
    };
    let c = get(cfg.as_ref(), "config");
    if !matches!(c, Some(JsValue::Object(_)) | Some(JsValue::Array(_))) {
        return finish(
            false,
            UNVERIFIED,
            "config/read 응답에 config 가 없다".into(),
            observed,
        );
    }
    let mut config = vec![(
        "agents.enabled".to_string(),
        or_null(get(get(c, "agents"), "enabled")),
    )];
    for f in SUBAGENT_FEATURES {
        config.push((format!("features.{f}"), or_null(get(get(c, "features"), f))));
    }
    let mut cfg_obj = JsObject::new();
    for (k, v) in &config {
        cfg_obj.insert(js(k), v.clone());
    }
    observed[1].1 = JsValue::Object(cfg_obj);
    let bad: Vec<String> = config
        .iter()
        .filter(|(_, v)| !matches!(v, JsValue::Bool(false)))
        .map(|(k, v)| format!("{k}={}", json(Some(v)).to_utf8_lossy()))
        .collect();
    if !bad.is_empty() {
        return finish(
            false,
            NOT_ENFORCED,
            format!("유효 설정이 false 가 아니다: {}", bad.join(", ")),
            observed,
        );
    }
    let mut seen: Vec<(String, Option<JsValue>)> = Vec::new();
    let mut cursor = JsValue::Null;
    let mut done = false;
    let mut page = 0;
    while page < 50 && !done {
        let mut p = vec![
            ("cursor", cursor.clone()),
            ("limit", JsValue::Number(200.0)),
        ];
        if let Some(t) = thread_id {
            p.push(("threadId", JsValue::String(t.clone())));
        }
        let r = match srv
            .request(h, "experimentalFeature/list", obj(p), rpc_ms)
            .await
        {
            Ok(v) => v,
            Err(e) => {
                return finish(
                    false,
                    UNVERIFIED,
                    format!("experimentalFeature/list: {}", e.message.to_utf8_lossy()),
                    observed,
                );
            }
        };
        let Some(JsValue::Array(data)) = get(r.as_ref(), "data") else {
            return finish(
                false,
                UNVERIFIED,
                "experimentalFeature/list 응답에 data 가 없다".into(),
                observed,
            );
        };
        for f in data {
            let Some(name) = text(get(Some(f), "name")).map(JsString::to_utf8_lossy) else {
                continue;
            };
            if !SUBAGENT_FEATURES.contains(&name.as_str()) {
                continue;
            }
            let enabled = get(Some(f), "enabled").cloned();
            match seen.iter_mut().find(|(n, _)| *n == name) {
                Some(slot) => slot.1 = enabled,
                None => seen.push((name, enabled)),
            }
        }
        cursor = or_null(get(r.as_ref(), "nextCursor"));
        done = matches!(cursor, JsValue::Null);
        page += 1;
    }
    if !done {
        return finish(
            false,
            UNVERIFIED,
            "experimentalFeature/list 를 끝 페이지까지 읽지 못했다".into(),
            observed,
        );
    }
    let mut features = JsObject::new();
    for (k, v) in &seen {
        if let Some(v) = v {
            features.insert(js(k), v.clone());
        }
    }
    observed[2].1 = JsValue::Object(features);
    let on: Vec<String> = seen
        .iter()
        .filter(|(_, v)| !matches!(v, Some(JsValue::Bool(false))))
        .map(|(k, v)| format!("{k}={}", json(v.as_ref()).to_utf8_lossy()))
        .collect();
    if !on.is_empty() {
        return finish(
            false,
            NOT_ENFORCED,
            format!("기능 상태가 꺼져 있지 않다: {}", on.join(", ")),
            observed,
        );
    }
    finish(true, "OK", String::new(), observed)
}

fn spec_error(spec: Option<&JsValue>) -> Option<&'static str> {
    if !matches!(spec, Some(JsValue::Object(_))) {
        return Some("기록에 필수 훅 사양(required_hook)이 없다");
    }
    if !text(get(spec, "event")).is_some_and(|e| !e.is_empty()) {
        return Some("required_hook.event 가 없다");
    }
    let script_ok = text(get(spec, "script")).is_some_and(|p| {
        let p = p.to_utf8_lossy();
        !p.is_empty() && !p.starts_with('/') && !p.split('/').any(|x| x == "..")
    });
    if !script_ok {
        return Some("required_hook.script 가 작업 루트 기준 상대 경로가 아니다");
    }
    let sources_ok = matches!(get(spec, "source_paths"), Some(JsValue::Array(items))
        if !items.is_empty() && items.iter().all(|p| text(Some(p)).is_some_and(|p| p.0.first() == Some(&u16::from(b'/')))));
    if !sources_ok {
        return Some("required_hook.source_paths 가 절대 경로 목록이 아니다");
    }
    let contract_ok = text(get(spec, "script_contract")).is_some_and(|c| {
        let c = c.to_utf8_lossy();
        c.split_once('=').is_some_and(|(a, b)| {
            !a.is_empty()
                && a.bytes().all(|x| x.is_ascii_uppercase() || x == b'_')
                && !b.is_empty()
                && b.bytes().all(|x| x.is_ascii_digit())
        })
    });
    if !contract_ok {
        return Some("required_hook.script_contract 가 없다");
    }
    if !text(get(spec, "command")).is_some_and(|c| !js_trim(c).is_empty()) {
        return Some("required_hook.command 가 없다");
    }
    let shas_ok = matches!(get(spec, "reviewed_sha256"), Some(JsValue::Array(items))
    if !items.is_empty() && items.iter().all(|h| text(Some(h)).is_some_and(|h| {
        h.len() == 64 && h.0.iter().all(|&u| (0x30..=0x39).contains(&u) || (0x61..=0x66).contains(&u))
    })));
    if !shas_ok {
        return Some("required_hook.reviewed_sha256 가 sha256 지문 목록이 아니다");
    }
    None
}

fn gate_value(ok: bool, code: &str, reason: &str, detail: &str, observed: JsValue) -> JsValue {
    obj(vec![
        ("ok", JsValue::Bool(ok)),
        ("code", jstr(code)),
        ("reason", jstr(reason)),
        ("detail", jstr(detail)),
        ("observed", observed),
        ("checked_at", now_v()),
    ])
}

/// `line.replace(/\s+#.*$/, '')`: the first whitespace run before a `#` whose rest has no line terminator.
fn strip_comment(line: &JsString) -> JsString {
    let u = &line.0;
    let lt = |c: u16| matches!(c, 0x0a | 0x0d | 0x2028 | 0x2029);
    for i in 0..u.len() {
        if !crate::js::is_js_space(u[i]) {
            continue;
        }
        let j = (i..u.len())
            .find(|&k| !crate::js::is_js_space(u[k]))
            .unwrap_or(u.len());
        if j < u.len() && u[j] == u16::from(b'#') && !u[j + 1..].iter().any(|&c| lt(c)) {
            return JsString(u[..i].to_vec());
        }
    }
    line.clone()
}

/// requiredHookStaticCheck: spec, hooks/list support, script presence, contract generation and reviewed SHA.
pub fn required_hook_static_check(rec: &JsValue) -> Option<(String, &'static str, JsValue)> {
    let fail = |code: &'static str, reason: &str, detail: String| {
        let v = gate_value(false, code, reason, &detail, JsValue::Null);
        Some((detail, code, v))
    };
    let spec = get(Some(rec), "required_hook");
    if let Some(e) = spec_error(spec) {
        return fail(
            "CODEX_APP_SERVER_HOOK_GATE_UNVERIFIED",
            "spec_missing",
            format!("{e} — 필수 훅 확인 없이 편집 역할을 띄우지 않는다"),
        );
    }
    if !matches!(get(spec, "list_supported"), Some(JsValue::Bool(true))) {
        return fail(
            "CODEX_APP_SERVER_HOOK_GATE_UNVERIFIABLE",
            "list_unsupported",
            "설치된 codex 의 app-server 에 hooks/list 가 없어 필수 훅의 등록·활성·신뢰 상태를 확인할 수 없다".into(),
        );
    }
    let script = path_join(&s(get(Some(rec), "project_root")), &s(get(spec, "script")));
    if !std::fs::metadata(&script).is_ok_and(|m| m.is_file()) {
        return fail(
            "CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE",
            "script_missing",
            format!("훅이 부를 스크립트가 작업 루트에 없다: {script}"),
        );
    }
    let raw = std::fs::read(&script).ok();
    let body = js(&raw
        .as_deref()
        .map(String::from_utf8_lossy)
        .unwrap_or_default());
    let contract = text(get(spec, "script_contract"))
        .cloned()
        .unwrap_or_default();
    let prefix = {
        let c = contract.to_utf8_lossy();
        let mut p = js(c.split('=').next().unwrap_or(""));
        p.push_str("=");
        p
    };
    let declared: Vec<JsString> = body
        .0
        .split(|&u| u == u16::from(b'\n'))
        .map(|l| js_trim(&strip_comment(&JsString(l.to_vec()))))
        .filter(|l| l.0.starts_with(&prefix.0))
        .collect();
    if !declared.contains(&contract) {
        let shown = if declared.is_empty() {
            "없음".to_string()
        } else {
            declared
                .iter()
                .map(JsString::to_utf8_lossy)
                .collect::<Vec<_>>()
                .join(", ")
        };
        return fail(
            "CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE",
            "script_outdated",
            format!(
                "훅 스크립트({script})가 요구하는 가드 계약 세대({})를 선언하지 않는다(선언: {shown}) — 우회 가능한 옛 가드로는 편집 역할을 실행하지 않는다",
                contract.to_utf8_lossy()
            ),
        );
    }
    let digest = sha256_hex(raw.as_deref().unwrap_or_default());
    if !list(get(spec, "reviewed_sha256"))
        .iter()
        .any(|h| is(Some(h), &digest))
    {
        return fail(
            "CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE",
            "script_unreviewed",
            format!(
                "훅 스크립트({script})의 지문(sha256 {digest})이 검토된 지문 목록에 없다 — 배포본과 다르고 사용자가 등록하지도 않은 가드로는 편집 역할을 실행하지 않는다(이 검사는 스크립트를 실행하지 않는다)"
            ),
        );
    }
    None
}

/// hookFileHashes: guard script and hook definition files, null when unreadable.
pub fn hook_file_hashes(rec: &JsValue) -> Vec<(String, JsValue)> {
    let spec = get(Some(rec), "required_hook");
    let mut files = vec![path_join(
        &s(get(Some(rec), "project_root")),
        &s(get(spec, "script")),
    )];
    files.extend(list(get(spec, "source_paths")).iter().map(|p| s(Some(p))));
    let mut out: Vec<(String, JsValue)> = Vec::new();
    for f in files {
        let v = std::fs::read(&f).map_or(JsValue::Null, |b| jstr(&sha256_hex(&b)));
        match out.iter_mut().find(|(k, _)| *k == f) {
            Some(slot) => slot.1 = v,
            None => out.push((f, v)),
        }
    }
    out
}

fn calls(command: &JsString, name: &JsString) -> bool {
    let (c, n) = (&command.0, &name.0);
    if n.is_empty() || n.len() > c.len() {
        return false;
    }
    let before = |u: u16| crate::js::is_js_space(u) || b"/'\"=".iter().any(|&b| u == u16::from(b));
    let after = |u: u16| crate::js::is_js_space(u) || b"'\"".iter().any(|&b| u == u16::from(b));
    (0..=c.len() - n.len()).any(|i| {
        c[i..i + n.len()] == n[..]
            && (i == 0 || before(c[i - 1]))
            && c.get(i + n.len()).is_none_or(|&u| after(u))
    })
}

fn has_matcher(h: &JsValue) -> bool {
    !matches!(get(Some(h), "matcher"), None | Some(JsValue::Null))
}

/// verifyRequiredHook: hooks/list by cwd or thread must show the exact trusted project hook.
pub async fn verify_required_hook(
    srv: &mut Server,
    h: &mut dyn Handler,
    rec: &JsValue,
    rpc_ms: f64,
    thread_id: Option<&JsString>,
) -> (bool, &'static str, String, JsValue) {
    let spec = get(Some(rec), "required_hook");
    let root = s(get(Some(rec), "project_root"));
    let mut observed: Vec<(&str, JsValue)> = vec![
        (
            "mode",
            jstr(if thread_id.is_some() { "thread" } else { "cwd" }),
        ),
        (
            "thread_id",
            thread_id.map_or(JsValue::Null, |t| JsValue::String(t.clone())),
        ),
        ("entry_cwd", JsValue::Null),
        ("hooks_total", JsValue::Null),
        ("warnings", JsValue::Null),
        ("errors", JsValue::Array(vec![])),
        ("candidates", JsValue::Array(vec![])),
    ];
    let res = |ok: bool,
               code: &'static str,
               reason: &str,
               detail: String,
               observed: &Vec<(&str, JsValue)>| {
        let v = gate_value(ok, code, reason, &detail, obj(observed.clone()));
        (ok, code, detail, v)
    };
    const UNVERIFIED: &str = "CODEX_APP_SERVER_HOOK_GATE_UNVERIFIED";
    const INACTIVE: &str = "CODEX_APP_SERVER_HOOK_GATE_NOT_ACTIVE";
    let script = s(get(spec, "script"));
    let name = js(script.rsplit('/').find(|x| !x.is_empty()).unwrap_or(""));
    let name_s = name.to_utf8_lossy();
    let event = get(spec, "event");
    let params = match thread_id {
        Some(t) => obj(vec![("threadId", JsValue::String(t.clone()))]),
        None => obj(vec![("cwds", JsValue::Array(vec![jstr(&root)]))]),
    };
    let r = match srv.request(h, "hooks/list", params, rpc_ms).await {
        Ok(v) => v,
        Err(e) => {
            return res(
                false,
                UNVERIFIED,
                "query_failed",
                format!("hooks/list: {}", e.message.to_utf8_lossy()),
                &observed,
            );
        }
    };
    let Some(JsValue::Array(data)) = get(r.as_ref(), "data").filter(|_| truthy(r.as_ref())) else {
        return res(
            false,
            UNVERIFIED,
            "bad_shape",
            "hooks/list 응답에 data 가 없다".into(),
            &observed,
        );
    };
    let entries: Vec<&JsValue> = data
        .iter()
        .filter(|e| {
            truthy(Some(e))
                && text(get(Some(e), "cwd")).is_some_and(|c| same_real(&c.to_utf8_lossy(), &root))
        })
        .collect();
    if entries.len() != 1 {
        let cwds = data
            .iter()
            .map(|e| match get(Some(e), "cwd") {
                None | Some(JsValue::Null) => String::new(),
                v => s(v),
            })
            .collect::<Vec<_>>()
            .join(", ");
        let cwds = if cwds.is_empty() {
            "없음".to_string()
        } else {
            cwds
        };
        return res(
            false,
            UNVERIFIED,
            "bad_shape",
            format!(
                "hooks/list 응답에 작업 루트({root})의 항목이 {}개다(받은 cwd: {cwds})",
                entries.len()
            ),
            &observed,
        );
    }
    let entry = entries[0];
    let Some(JsValue::Array(hooks)) = get(Some(entry), "hooks") else {
        return res(
            false,
            UNVERIFIED,
            "bad_shape",
            "hooks/list 항목에 hooks 가 없다".into(),
            &observed,
        );
    };
    observed[2].1 = or_null(get(Some(entry), "cwd"));
    observed[3].1 = JsValue::Number(hooks.len() as f64);
    observed[4].1 = match get(Some(entry), "warnings") {
        Some(JsValue::Array(w)) => JsValue::Number(w.len() as f64),
        _ => JsValue::Null,
    };
    let errors: Vec<(JsString, JsString)> = list(get(Some(entry), "errors"))
        .iter()
        .take(4)
        .map(|e| {
            (
                clip_v(get(Some(e), "path"), 200),
                clip_v(get(Some(e), "message"), 200),
            )
        })
        .collect();
    observed[5].1 = JsValue::Array(
        errors
            .iter()
            .map(|(p, m)| {
                obj(vec![
                    ("path", JsValue::String(p.clone())),
                    ("message", JsValue::String(m.clone())),
                ])
            })
            .collect(),
    );
    let named: Vec<&JsValue> = hooks
        .iter()
        .filter(|x| {
            truthy(Some(x))
                && is(get(Some(x), "handlerType"), "command")
                && text(get(Some(x), "command")).is_some_and(|c| calls(c, &name))
        })
        .collect();
    observed[6].1 = JsValue::Array(
        named
            .iter()
            .take(8)
            .map(|x| {
                let f = |k: &str| or_null(get(Some(x), k));
                obj(vec![
                    ("key", f("key")),
                    ("event", f("eventName")),
                    ("source", f("source")),
                    ("source_path", f("sourcePath")),
                    ("enabled", f("enabled")),
                    ("async", f("async")),
                    ("trust_status", f("trustStatus")),
                    ("is_managed", f("isManaged")),
                    ("matcher", f("matcher")),
                    (
                        "command",
                        JsValue::String(clip_v(get(Some(x), "command"), 200)),
                    ),
                ])
            })
            .collect(),
    );
    let for_event: Vec<&JsValue> = named
        .iter()
        .copied()
        .filter(|x| same(get(Some(x), "eventName"), event))
        .collect();
    let event_s = s(event);
    if for_event.is_empty() {
        let errs = if errors.is_empty() {
            String::new()
        } else {
            format!(
                ", 로드 오류 {}",
                errors
                    .iter()
                    .map(|(p, m)| format!("{}: {}", p.to_utf8_lossy(), m.to_utf8_lossy()))
                    .collect::<Vec<_>>()
                    .join(" / ")
            )
        };
        return res(
            false,
            INACTIVE,
            "missing",
            format!(
                "작업 루트에 적용되는 {event_s} 훅 중 {name_s} 을 부르는 command 훅이 없다(그 cwd 의 훅 {}개{errs}) — 프로젝트가 codex 에 신뢰되지 않았으면 프로젝트 훅은 목록에 나오지 않는다",
                hooks.len()
            ),
            &observed,
        );
    }
    let sources: Vec<String> = list(get(spec, "source_paths"))
        .iter()
        .map(|p| s(Some(p)))
        .collect();
    let from_project: Vec<&JsValue> = for_event
        .iter()
        .copied()
        .filter(|x| {
            is(get(Some(x), "source"), "project")
                && text(get(Some(x), "sourcePath"))
                    .is_some_and(|sp| sources.iter().any(|p| same_real(p, &sp.to_utf8_lossy())))
        })
        .collect();
    if from_project.is_empty() {
        let got = for_event
            .iter()
            .map(|x| {
                format!(
                    "{}:{}",
                    s(get(Some(x), "source")),
                    s(get(Some(x), "sourcePath"))
                )
            })
            .collect::<Vec<_>>()
            .join(", ");
        return res(
            false,
            INACTIVE,
            "source_mismatch",
            format!(
                "{name_s} 훅이 이 프로젝트의 hooks.json 에서 온 것이 아니다(받은 source/sourcePath: {got} / 허용: {})",
                sources.join(", ")
            ),
            &observed,
        );
    }
    let spec_cmd = js_trim(text(get(spec, "command")).unwrap_or(&JsString::default()));
    let why = |x: &JsValue| -> Option<&'static str> {
        let cmd = js_trim(text(get(Some(x), "command")).unwrap_or(&JsString::default()));
        if cmd != spec_cmd {
            Some("command_mismatch")
        } else if has_matcher(x) {
            Some("matcher_scoped")
        } else if !matches!(get(Some(x), "enabled"), Some(JsValue::Bool(true))) {
            Some("disabled")
        } else if matches!(get(Some(x), "async"), Some(JsValue::Bool(true))) {
            Some("async")
        } else if is(get(Some(x), "trustStatus"), "trusted")
            || is(get(Some(x), "trustStatus"), "managed")
        {
            None
        } else if is(get(Some(x), "trustStatus"), "untrusted") {
            Some("untrusted")
        } else if is(get(Some(x), "trustStatus"), "modified") {
            Some("modified")
        } else {
            Some("trust_unknown")
        }
    };
    if from_project.iter().any(|x| why(x).is_none()) {
        return res(true, "OK", "ok", String::new(), &observed);
    }
    let x = from_project[0];
    let reason = why(x).unwrap_or("trust_unknown");
    let text_for = match reason {
        "command_mismatch" => format!(
            "훅 명령이 요구하는 명령({})과 글자 그대로 같지 않다 — 받은 명령: {}",
            s(get(spec, "command")),
            clip_v(get(Some(x), "command"), 200).to_utf8_lossy()
        ),
        "matcher_scoped" => format!(
            "훅에 matcher({})가 있다 — 일부 도구 호출에만 걸리는 훅은 모든 도구 호출을 검사하지 못한다. matcher 없이 등록한다",
            json(get(Some(x), "matcher")).to_utf8_lossy()
        ),
        "disabled" => "훅이 꺼져 있다(enabled 가 true 가 아니다)".into(),
        "async" => "훅이 async 다 — 도구 호출을 막지 못한다".into(),
        "untrusted" => "훅 정의가 codex 에서 신뢰(검토)되지 않았다 — 프로젝트가 신뢰돼 있어도 검토되지 않은 훅은 돌지 않는다".into(),
        "modified" => "훅 정의가 신뢰한 뒤에 바뀌었다 — 다시 검토하기 전에는 돌지 않는다".into(),
        _ => "알 수 없는 신뢰 상태다".into(),
    };
    let matcher = or_null(get(Some(x), "matcher"));
    let detail = format!(
        "{name_s} {event_s} 훅({}): {text_for} — enabled={} trustStatus={} async={} matcher={}",
        s(get(Some(x), "key")),
        json(get(Some(x), "enabled")).to_utf8_lossy(),
        json(get(Some(x), "trustStatus")).to_utf8_lossy(),
        json(get(Some(x), "async")).to_utf8_lossy(),
        json(Some(&matcher)).to_utf8_lossy()
    );
    res(false, INACTIVE, reason, detail, &observed)
}
