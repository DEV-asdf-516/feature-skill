//! AppServer: the `codex app-server` child, JSONL framing, pending RPCs, logs and shutdown.
//! One owner (the caller of `pump`) handles every line, timer, exit and signal in order; the
//! reader, stderr and stdin tasks only move bytes.

use std::cell::RefCell;
use std::collections::HashMap;
use std::fs::File;
use std::io::Write as _;
use std::os::unix::fs::OpenOptionsExt as _;
use std::os::unix::process::ExitStatusExt as _;
use std::process::Stdio;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc as std_mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use feature_runtime_core::{JsObject, JsString, JsValue, number_text, parse_lenient, stringify};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::signal::unix::{Signal, SignalKind, signal};
use tokio::sync::mpsc;

use crate::js::{clip, get, js, jstr, now_iso, obj, text};

mod log;
use log::{LogFailure, LogQueue, spawn_log_writer, stop_log_writers};

const MAX_LINE_BYTES: usize = 64 * 1024 * 1024;
const READ_CHUNK: usize = 64 * 1024;
const EXIT_PIPE_GRACE: Duration = Duration::from_secs(3);
const LOG_POLL: Duration = Duration::from_millis(10);
/// How long before the end of the shutdown budget the log writers are told to stop, so that observing the stop and joining them ends inside it.
const LOG_STOP_MARGIN: Duration = Duration::from_millis(500);
/// Fallback poll for the child's exit in case a SIGCHLD wakeup is missed.
const CHILD_POLL: Duration = Duration::from_millis(50);

#[derive(Clone, Debug)]
pub struct RpcFailure {
    pub kind: &'static str,
    pub message: JsString,
}

impl RpcFailure {
    fn new(kind: &'static str, method: &JsString, detail: &JsString) -> Self {
        let mut message = js(kind);
        message.push_str(" ");
        message.push_js(method);
        message.push_str(": ");
        message.push_js(&clip(detail, 300));
        RpcFailure { kind, message }
    }
}

pub type RpcResult = Result<Option<JsValue>, RpcFailure>;

/// What to do with an RPC result nobody awaits.
#[derive(Clone, Debug)]
pub enum Detached {
    Interrupt(String),
    TurnStart,
}

enum Waiter {
    Await,
    Detached(Detached),
}

struct Pending {
    method: JsString,
    deadline: Option<Instant>,
    timeout_text: String,
    waiter: Waiter,
}

/// Event counters kept in the turn record (`events`).
#[derive(Default)]
pub struct Stats {
    pub lines: u64,
    pub parse_errors: u64,
    pub unmatched_responses: u64,
    pub by_method: JsObject,
}

impl Stats {
    pub fn value(&self) -> JsValue {
        obj(vec![
            ("lines", JsValue::Number(self.lines as f64)),
            ("parse_errors", JsValue::Number(self.parse_errors as f64)),
            (
                "unmatched_responses",
                JsValue::Number(self.unmatched_responses as f64),
            ),
            ("by_method", JsValue::Object(self.by_method.clone())),
        ])
    }
}

/// Callbacks of the owner: AppServer's onNotification/onServerRequest/onParseError/onExit plus
/// detached RPC results, owner timers and runner signals.
pub trait Handler {
    fn on_notification(&mut self, _srv: &mut Server, _msg: &JsValue) {}
    fn on_server_request(&mut self, srv: &mut Server, msg: &JsValue) {
        let (body, _) = denial(msg);
        srv.respond(get(Some(msg), "id"), body);
    }
    fn on_parse_error(&mut self) {}
    fn on_exit(&mut self) {}
    fn on_detached(&mut self, _srv: &mut Server, _tag: Detached, _res: RpcResult) {}
    fn deadline(&self) -> Option<Instant> {
        None
    }
    fn on_timer(&mut self, _now: Instant) {}
    fn on_signal(&mut self, _srv: &mut Server, _name: &str) {}
}

/// serverRequestDenial: the method-specific denial body and the ledger entry fields.
pub fn denial(msg: &JsValue) -> (JsValue, &'static str) {
    let method = text(get(Some(msg), "method")).map(JsString::to_utf8_lossy);
    let result = match method.as_deref() {
        Some("item/commandExecution/requestApproval" | "item/fileChange/requestApproval") => {
            Some(obj(vec![("decision", jstr("decline"))]))
        }
        Some("item/permissions/requestApproval") => Some(obj(vec![
            ("permissions", obj(vec![])),
            ("scope", jstr("turn")),
        ])),
        Some("item/tool/requestUserInput") => Some(obj(vec![("answers", obj(vec![]))])),
        Some("mcpServer/elicitation/request") => Some(obj(vec![("action", jstr("decline"))])),
        Some("item/tool/call") => Some(obj(vec![
            ("success", JsValue::Bool(false)),
            ("contentItems", JsValue::Array(vec![])),
        ])),
        Some("applyPatchApproval" | "execCommandApproval") => {
            Some(obj(vec![("decision", jstr("denied"))]))
        }
        _ => None,
    };
    match result {
        Some(r) => (obj(vec![("result", r)]), "denied"),
        None => (
            obj(vec![(
                "error",
                obj(vec![
                    ("code", JsValue::Number(-32601.0)),
                    (
                        "message",
                        jstr("feature-skill runtime does not handle this server request"),
                    ),
                ]),
            )]),
            "error",
        ),
    }
}

enum Line {
    Bytes(Vec<u8>),
    Oversize,
}

enum Event {
    Lines(Vec<Line>),
    StdoutEof,
    StderrEof,
    Exit(Option<i32>, Option<i32>),
}

pub struct Signals(Signal, Signal, Signal);

impl Signals {
    pub fn install() -> Option<Signals> {
        Some(Signals(
            signal(SignalKind::interrupt()).ok()?,
            signal(SignalKind::terminate()).ok()?,
            signal(SignalKind::hangup()).ok()?,
        ))
    }
}

pub fn signal_name(n: i32) -> String {
    match n {
        libc::SIGHUP => "SIGHUP",
        libc::SIGINT => "SIGINT",
        libc::SIGQUIT => "SIGQUIT",
        libc::SIGILL => "SIGILL",
        libc::SIGABRT => "SIGABRT",
        libc::SIGKILL => "SIGKILL",
        libc::SIGSEGV => "SIGSEGV",
        libc::SIGPIPE => "SIGPIPE",
        libc::SIGALRM => "SIGALRM",
        libc::SIGTERM => "SIGTERM",
        libc::SIGUSR1 => "SIGUSR1",
        libc::SIGUSR2 => "SIGUSR2",
        libc::SIGBUS => "SIGBUS",
        _ => return format!("SIG{n}"),
    }
    .to_string()
}

pub struct Server {
    bin: String,
    args: Vec<String>,
    cwd: String,
    events: Option<LogQueue>,
    sent: Option<LogQueue>,
    log_writers: Vec<std::thread::JoinHandle<()>>,
    log_saturated: Arc<LogFailure>,
    log_stop: Arc<AtomicBool>,
    stderr_path: String,
    pub stats: Rc<RefCell<Stats>>,
    seq: u64,
    pending: HashMap<u64, Pending>,
    done: HashMap<u64, RpcResult>,
    stdin: Option<mpsc::UnboundedSender<Vec<u8>>>,
    stdin_broken: Arc<AtomicBool>,
    rx: Option<mpsc::Receiver<Event>>,
    /// Shared with the wait task, which reaps only while holding the lock, so `kill_with` never signals a reused PID.
    child: Option<Arc<Mutex<tokio::process::Child>>>,
    process_exit: Option<(Option<i32>, Option<i32>)>,
    exit_drop_at: Option<Instant>,
    stdout_closed: bool,
    stderr_closed: bool,
    tasks: Vec<tokio::task::JoinHandle<()>>,
    signals: Option<Signals>,
    /// `{exit_code, signal}` once the process ended and its pipes closed ('close').
    pub exited: Option<(JsValue, JsValue)>,
}

impl Server {
    pub fn new(
        bin: String,
        args: Vec<String>,
        cwd: String,
        logs: [&str; 3],
        signals: Option<Signals>,
    ) -> Server {
        let mut log_writers = Vec::new();
        let log_saturated = Arc::new(LogFailure::default());
        let log_stop = Arc::new(AtomicBool::new(false));
        let mut open = |name: &'static str, path: &str| {
            spawn_log_writer(name, path, &log_saturated, &log_stop).map(|(queue, writer)| {
                log_writers.push(writer);
                queue
            })
        };
        let events = open("events", logs[0]);
        let sent = open("sent", logs[1]);
        Server {
            bin,
            args,
            cwd,
            events,
            sent,
            log_writers,
            log_saturated,
            log_stop,
            stderr_path: logs[2].to_string(),
            stats: Rc::new(RefCell::new(Stats::default())),
            seq: 0,
            pending: HashMap::new(),
            done: HashMap::new(),
            stdin: None,
            stdin_broken: Arc::new(AtomicBool::new(false)),
            rx: None,
            child: None,
            process_exit: None,
            exit_drop_at: None,
            stdout_closed: false,
            stderr_closed: false,
            tasks: Vec::new(),
            signals,
            exited: None,
        }
    }

    /// Spawns the child; the error text follows Node's "spawn <file> <CODE>".
    pub fn start(&mut self) -> Result<(), String> {
        let stderr_log = spawn_log_writer(
            "stderr",
            &self.stderr_path,
            &self.log_saturated,
            &self.log_stop,
        )
        .map(|(queue, writer)| {
            self.log_writers.push(writer);
            queue
        });
        let mut child = tokio::process::Command::new(&self.bin)
            .args(&self.args)
            .current_dir(&self.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("spawn {} {}", self.bin, crate::js::errno_name(&e)))?;
        let (tx, rx) = mpsc::channel::<Event>(64);
        self.rx = Some(rx);
        let mut stdout = child.stdout.take().expect("piped stdout");
        let mut stderr = child.stderr.take().expect("piped stderr");
        let mut stdin = child.stdin.take().expect("piped stdin");
        let out_tx = tx.clone();
        self.tasks.push(tokio::spawn(async move {
            let mut partial: Vec<u8> = Vec::new();
            let mut discarding = false;
            let mut buf = vec![0u8; READ_CHUNK];
            loop {
                let n = match stdout.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                let chunk = &buf[..n];
                let mut lines = Vec::new();
                let mut start = 0;
                while let Some(nl) = chunk[start..].iter().position(|&b| b == b'\n') {
                    let piece = &chunk[start..start + nl];
                    start += nl + 1;
                    if discarding {
                        discarding = false;
                        continue;
                    }
                    let line = if partial.len() + piece.len() > MAX_LINE_BYTES {
                        partial = Vec::new();
                        Line::Oversize
                    } else if partial.is_empty() {
                        Line::Bytes(piece.to_vec())
                    } else {
                        let mut l = std::mem::take(&mut partial);
                        l.extend_from_slice(piece);
                        Line::Bytes(l)
                    };
                    lines.push(line);
                }
                if !discarding && start < chunk.len() {
                    let rest = &chunk[start..];
                    if partial.len() + rest.len() > MAX_LINE_BYTES {
                        partial = Vec::new();
                        // Dropping a frame also drops its remainder up to the delimiter.
                        discarding = true;
                        lines.push(Line::Oversize);
                    } else {
                        partial.extend_from_slice(rest);
                    }
                }
                if !lines.is_empty() && out_tx.send(Event::Lines(lines)).await.is_err() {
                    return;
                }
            }
            if !partial.is_empty() {
                let _ = out_tx.send(Event::Lines(vec![Line::Bytes(partial)])).await;
            }
            let _ = out_tx.send(Event::StdoutEof).await;
        }));
        let err_tx = tx.clone();
        self.tasks.push(tokio::spawn(async move {
            let mut buf = vec![0u8; READ_CHUNK];
            loop {
                match stderr.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if let Some(log) = &stderr_log {
                            log.send(buf[..n].to_vec());
                        }
                    }
                }
            }
            let _ = err_tx.send(Event::StderrEof).await;
        }));
        let (in_tx, mut in_rx) = mpsc::unbounded_channel::<Vec<u8>>();
        self.stdin = Some(in_tx);
        let broken = self.stdin_broken.clone();
        self.tasks.push(tokio::spawn(async move {
            while let Some(bytes) = in_rx.recv().await {
                if stdin.write_all(&bytes).await.is_err() || stdin.flush().await.is_err() {
                    broken.store(true, Ordering::SeqCst);
                    return;
                }
            }
        }));
        let exit_tx = tx;
        let child = Arc::new(Mutex::new(child));
        self.child = Some(child.clone());
        tokio::spawn(async move {
            let mut sigchld = signal(SignalKind::child()).ok();
            let status = loop {
                let polled = match child.lock() {
                    Ok(mut c) => c.try_wait(),
                    Err(_) => break None,
                };
                match polled {
                    Ok(Some(s)) => break Some(s),
                    Ok(None) => {}
                    Err(_) => break None,
                }
                let tick = tokio::time::sleep(CHILD_POLL);
                match sigchld.as_mut() {
                    Some(s) => {
                        tokio::select! {
                            _ = s.recv() => {}
                            _ = tick => {}
                        }
                    }
                    None => tick.await,
                }
            };
            let (code, sig) = status.map_or((None, None), |s| (s.code(), s.signal()));
            let _ = exit_tx.send(Event::Exit(code, sig)).await;
        });
        Ok(())
    }

    fn log_events(&mut self, text: &str) {
        if let Some(log) = &self.events {
            log.send(format!("{text}\n").into_bytes());
        }
    }

    /// The first log failure of this call: a saturated queue (which log, how many bytes pending) or a log open/write error (DEC-024).
    pub fn log_saturation(&self) -> Option<String> {
        self.log_saturated.get()
    }

    /// note(obj): one `{"feature_skill_note": ...}` events line.
    pub fn note(&mut self, v: JsValue) {
        let line = stringify(&obj(vec![("feature_skill_note", v)]), None).to_utf8_lossy();
        self.log_events(&line);
    }

    /// write(obj, logObj): the sent log first, then the child's stdin.
    fn write(&mut self, msg: &JsValue, log: &JsValue, method: &JsString) -> Result<(), RpcFailure> {
        if self.exited.is_some() || self.stdin_broken.load(Ordering::SeqCst) {
            return Err(RpcFailure::new(
                "SERVER_EXITED",
                method,
                &js("stdin closed"),
            ));
        }
        let mut entry = JsObject::new();
        entry.insert(js("at"), jstr(&now_iso()));
        if let JsValue::Object(o) = log {
            for (k, v) in o.iter() {
                entry.insert(k.clone(), v.clone());
            }
        }
        if let Some(log) = &self.sent {
            let line = stringify(&JsValue::Object(entry), None).to_utf8_lossy();
            log.send(format!("{line}\n").into_bytes());
        }
        let line = format!("{}\n", stringify(msg, None).to_utf8_lossy());
        if let Some(tx) = &self.stdin {
            let _ = tx.send(line.into_bytes());
        }
        Ok(())
    }

    /// Sends a request; its result goes to `done` (Await) or to the handler (Detached).
    fn send(
        &mut self,
        method: &str,
        params: JsValue,
        timeout_ms: f64,
        log_params: Option<JsValue>,
        waiter: Waiter,
    ) -> Result<u64, RpcFailure> {
        self.seq += 1;
        let id = self.seq;
        let m = js(method);
        let deadline = (timeout_ms > 0.0).then(|| Instant::now() + node_delay(timeout_ms));
        self.pending.insert(
            id,
            Pending {
                method: m.clone(),
                deadline,
                timeout_text: format!("{}ms", number_text(timeout_ms)),
                waiter,
            },
        );
        let idv = JsValue::Number(id as f64);
        let msg = obj(vec![
            ("id", idv.clone()),
            ("method", jstr(method)),
            ("params", params.clone()),
        ]);
        let log = obj(vec![
            ("id", idv),
            ("method", jstr(method)),
            ("params", log_params.unwrap_or(params)),
        ]);
        if let Err(e) = self.write(&msg, &log, &m) {
            self.pending.remove(&id);
            return Err(e);
        }
        Ok(id)
    }

    pub fn send_detached(
        &mut self,
        method: &str,
        params: JsValue,
        timeout_ms: f64,
        log_params: Option<JsValue>,
        tag: Detached,
    ) -> Result<(), RpcFailure> {
        self.send(
            method,
            params,
            timeout_ms,
            log_params,
            Waiter::Detached(tag),
        )
        .map(|_| ())
    }

    pub async fn request(
        &mut self,
        h: &mut dyn Handler,
        method: &str,
        params: JsValue,
        timeout_ms: f64,
    ) -> RpcResult {
        let id = self.send(method, params, timeout_ms, None, Waiter::Await)?;
        loop {
            if let Some(res) = self.done.remove(&id) {
                return res;
            }
            if let Some(detail) = self.log_saturation() {
                self.pending.remove(&id);
                return Err(RpcFailure::new("LOG_FAILED", &js(method), &js(&detail)));
            }
            self.pump(h, None).await;
        }
    }

    pub fn notify(&mut self, method: &str) -> Result<(), RpcFailure> {
        let msg = obj(vec![("method", jstr(method))]);
        self.write(&msg, &msg, &js(method))
    }

    /// respond(id, body): a write failure is ignored (nobody left to answer).
    pub fn respond(&mut self, id: Option<&JsValue>, body: JsValue) {
        let mut o = JsObject::new();
        if let Some(id) = id {
            o.insert(js("id"), id.clone());
        }
        if let JsValue::Object(b) = body {
            for (k, v) in b.iter() {
                o.insert(k.clone(), v.clone());
            }
        }
        let msg = JsValue::Object(o);
        let _ = self.write(&msg, &msg, &js("response"));
    }

    fn settle(&mut self, h: &mut dyn Handler, id: u64, res: RpcResult) {
        let Some(p) = self.pending.remove(&id) else {
            return;
        };
        match p.waiter {
            Waiter::Await => {
                self.done.insert(id, res);
            }
            Waiter::Detached(tag) => h.on_detached(self, tag, res),
        }
    }

    fn on_line(&mut self, h: &mut dyn Handler, bytes: &[u8]) {
        let mut text = String::from_utf8_lossy(bytes).into_owned();
        if text.ends_with('\r') {
            text.pop();
        }
        if crate::js::is_blank(&js(&text)) {
            return;
        }
        self.stats.borrow_mut().lines += 1;
        let msg = match parse_lenient(&text) {
            Ok(v @ JsValue::Object(_)) => v,
            _ => {
                self.stats.borrow_mut().parse_errors += 1;
                self.log_events(&text);
                h.on_parse_error();
                return;
            }
        };
        let m = Some(&msg);
        if !crate::js::is(get(m, "method"), "item/agentMessage/delta") {
            match redact(&msg) {
                Some(out) => {
                    let line = stringify(&out, None).to_utf8_lossy();
                    self.log_events(&line);
                }
                None => self.log_events(&text),
            }
        }
        let has_id = !matches!(get(m, "id"), None | Some(JsValue::Null));
        if let Some(method) = text_of(get(m, "method")) {
            {
                let mut stats = self.stats.borrow_mut();
                let n = match stats.by_method.get(&method) {
                    Some(JsValue::Number(n)) => *n,
                    _ => 0.0,
                };
                stats.by_method.insert(method, JsValue::Number(n + 1.0));
            }
            if has_id {
                h.on_server_request(self, &msg);
            } else {
                h.on_notification(self, &msg);
            }
            return;
        }
        if has_id {
            let id = match get(m, "id") {
                Some(JsValue::Number(n)) if *n >= 1.0 && n.fract() == 0.0 => Some(*n as u64),
                _ => None,
            };
            let Some(id) = id.filter(|id| self.pending.contains_key(id)) else {
                self.stats.borrow_mut().unmatched_responses += 1;
                return;
            };
            let method = self.pending[&id].method.clone();
            let res = match get(m, "error") {
                None | Some(JsValue::Null) => Ok(get(m, "result").cloned()),
                Some(JsValue::String(s)) => Err(RpcFailure::new("RPC_ERROR", &method, s)),
                Some(e) => Err(RpcFailure::new("RPC_ERROR", &method, &stringify(e, None))),
            };
            self.settle(h, id, res);
            return;
        }
        self.stats.borrow_mut().parse_errors += 1;
        h.on_parse_error();
    }

    fn close(&mut self, h: &mut dyn Handler) {
        if self.exited.is_some() {
            return;
        }
        let (code, sig) = self.process_exit.unwrap_or((None, None));
        let code_v = code.map_or(JsValue::Null, |c| JsValue::Number(f64::from(c)));
        let sig_v = sig.map_or(JsValue::Null, |s| jstr(&signal_name(s)));
        self.exited = Some((code_v.clone(), sig_v.clone()));
        let detail = js(&format!(
            "exit {} signal {}",
            crate::js::tostr(Some(&code_v)).to_utf8_lossy(),
            crate::js::tostr(Some(&sig_v)).to_utf8_lossy()
        ));
        let mut ids: Vec<u64> = self.pending.keys().copied().collect();
        ids.sort_unstable();
        for id in ids {
            let method = self.pending[&id].method.clone();
            self.settle(
                h,
                id,
                Err(RpcFailure::new("SERVER_EXITED", &method, &detail)),
            );
        }
        h.on_exit();
    }

    fn maybe_close(&mut self, h: &mut dyn Handler) {
        if self.process_exit.is_some() && self.stdout_closed && self.stderr_closed {
            self.close(h);
        }
    }

    fn next_deadline(&self, h: &dyn Handler, extra: Option<Instant>) -> Option<Instant> {
        self.pending
            .values()
            .filter_map(|p| p.deadline)
            .chain(self.exit_drop_at)
            .chain(h.deadline())
            .chain(extra)
            .min()
    }

    /// Timers due at or before the deadline the owner slept on, in deadline order (later ones wait for the next turn).
    fn on_deadline(&mut self, h: &mut dyn Handler, now: Instant) {
        let mut expired: Vec<(Instant, u64)> = self
            .pending
            .iter()
            .filter_map(|(id, p)| p.deadline.filter(|d| *d <= now).map(|d| (d, *id)))
            .collect();
        expired.sort_unstable();
        for (_, id) in expired {
            let p = &self.pending[&id];
            let (method, t) = (p.method.clone(), js(&p.timeout_text));
            self.settle(h, id, Err(RpcFailure::new("RPC_TIMEOUT", &method, &t)));
        }
        if self.exit_drop_at.is_some_and(|d| d <= now) {
            self.exit_drop_at = None;
            if self.exited.is_none() {
                for t in &self.tasks[..2] {
                    t.abort();
                }
                self.drain_buffered(h);
                self.stdout_closed = true;
                self.stderr_closed = true;
                self.close(h);
            }
        }
        h.on_timer(now);
    }

    /// Lines already read before the pipes were dropped are still handled, like Node data events.
    fn drain_buffered(&mut self, h: &mut dyn Handler) {
        let mut rest = Vec::new();
        if let Some(rx) = self.rx.as_mut() {
            while let Ok(ev) = rx.try_recv() {
                rest.push(ev);
            }
        }
        for ev in rest {
            if let Event::Lines(lines) = ev {
                self.handle_lines(h, lines);
            }
        }
    }

    fn handle_lines(&mut self, h: &mut dyn Handler, lines: Vec<Line>) {
        for line in lines {
            match line {
                Line::Bytes(b) => self.on_line(h, &b),
                Line::Oversize => {
                    self.stats.borrow_mut().parse_errors += 1;
                    self.log_events("{\"feature_skill_note\":\"line over size limit dropped\"}");
                    h.on_parse_error();
                }
            }
        }
    }

    /// Handles one event (a read chunk, EOF, exit, timer or signal), or returns at `extra` or on a log failure.
    pub async fn pump(&mut self, h: &mut dyn Handler, extra: Option<Instant>) {
        let deadline = self.next_deadline(h, extra);
        // A server that keeps the event queue ready would otherwise starve timeouts forever.
        if let Some(due) = deadline.filter(|d| *d <= Instant::now()) {
            self.on_deadline(h, due);
            return;
        }
        let failure = self.log_saturated.clone();
        let log_failed = async move { failure.wake.notified().await };
        let sleep = async {
            match deadline {
                Some(d) => tokio::time::sleep_until(d.into()).await,
                None => std::future::pending().await,
            }
        };
        let open = self.exited.is_none();
        let rx = self.rx.as_mut().filter(|_| open);
        let signals = self.signals.as_mut();
        let recv = async {
            match rx {
                Some(rx) => rx.recv().await,
                None => std::future::pending().await,
            }
        };
        let sig = async {
            match signals {
                Some(Signals(i, t, hup)) => tokio::select! {
                    _ = i.recv() => "SIGINT",
                    _ = t.recv() => "SIGTERM",
                    _ = hup.recv() => "SIGHUP",
                },
                None => std::future::pending().await,
            }
        };
        enum Got {
            Ev(Option<Event>),
            Timer,
            Signal(&'static str),
            LogFailed,
        }
        let got = tokio::select! {
            biased;
            s = sig => Got::Signal(s),
            _ = log_failed => Got::LogFailed,
            ev = recv => Got::Ev(ev),
            _ = sleep => Got::Timer,
        };
        match got {
            Got::Signal(name) => h.on_signal(self, name),
            Got::LogFailed => {}
            Got::Timer => self.on_deadline(h, deadline.unwrap_or_else(Instant::now)),
            Got::Ev(None) => {
                self.stdout_closed = true;
                self.stderr_closed = true;
                self.maybe_close(h);
            }
            Got::Ev(Some(ev)) => match ev {
                Event::Lines(lines) => self.handle_lines(h, lines),
                Event::StdoutEof => {
                    self.stdout_closed = true;
                    self.maybe_close(h);
                }
                Event::StderrEof => {
                    self.stderr_closed = true;
                    self.maybe_close(h);
                }
                Event::Exit(code, sig) => {
                    self.process_exit = Some((code, sig));
                    self.exit_drop_at = Some(Instant::now() + EXIT_PIPE_GRACE);
                    self.maybe_close(h);
                }
            },
        }
    }

    /// true when the signal was sent.
    fn kill_with(&self, sig: i32) -> bool {
        let Some(child) = &self.child else {
            return false;
        };
        let Ok(child) = child.lock() else {
            return false;
        };
        let Some(pid) = child.id() else {
            return false;
        };
        // SAFETY: plain kill(2) on the child this call spawned; the lock keeps it unreaped, so the PID is still its own.
        unsafe {
            libc::kill(pid as i32, sig);
        }
        true
    }

    pub fn kill(&self) {
        if self.exited.is_none() {
            self.kill_with(libc::SIGKILL);
        }
    }

    async fn wait_exit(&mut self, h: &mut dyn Handler, ms: u64) -> bool {
        let until = Instant::now() + Duration::from_millis(ms);
        while self.exited.is_none() && Instant::now() < until {
            self.pump(h, Some(until)).await;
        }
        self.exited.is_some()
    }

    /// shutdown(graceMs): close stdin, wait, TERM, 2 s, KILL, 2 s; returns {exit_code, signal, forced}.
    /// The log writers drain within the same grace + 2 s + 2 s budget: LOG_STOP_MARGIN before it ends they are told to stop writing (what is
    /// left is a log failure) and are joined before the budget ends; no wait follows the budget.
    pub async fn shutdown(&mut self, h: &mut dyn Handler, grace_ms: f64) -> JsValue {
        let mut forced = JsValue::Null;
        let budget_end = Instant::now() + node_delay(grace_ms) + Duration::from_secs(4);
        if self.child.is_some() && self.exited.is_none() {
            self.stdin = None;
            let grace = node_delay(grace_ms).as_millis() as u64;
            if !self.wait_exit(h, grace).await {
                forced = jstr("SIGTERM");
                self.kill_with(libc::SIGTERM);
                if !self.wait_exit(h, 2000).await {
                    forced = jstr("SIGKILL");
                    self.kill_with(libc::SIGKILL);
                    self.wait_exit(h, 2000).await;
                }
            }
        }
        let (code, sig) = self
            .exited
            .clone()
            .unwrap_or((JsValue::Null, JsValue::Null));
        self.events = None;
        self.sent = None;
        if self.exited.is_none() {
            for t in &self.tasks {
                t.abort();
            }
        }
        let writers = std::mem::take(&mut self.log_writers);
        let stop_at = budget_end
            .checked_sub(LOG_STOP_MARGIN)
            .unwrap_or(budget_end);
        while Instant::now() < stop_at && writers.iter().any(|w| !w.is_finished()) {
            tokio::time::sleep(LOG_POLL).await;
        }
        stop_log_writers(writers, &self.log_stop, &self.log_saturated, budget_end);
        obj(vec![
            ("exit_code", code),
            ("signal", sig),
            ("forced", forced),
        ])
    }
}

fn text_of(v: Option<&JsValue>) -> Option<JsString> {
    text(v).cloned()
}

/// setTimeout delay: Node runs a delay outside 1..=2^31-1 ms after 1 ms.
pub fn node_delay(ms: f64) -> Duration {
    if (1.0..=2_147_483_647.0).contains(&ms) {
        Duration::from_millis(ms as u64)
    } else {
        Duration::from_millis(1)
    }
}

fn secret_key(k: &JsString) -> bool {
    let lower: String = k
        .to_utf8_lossy()
        .chars()
        .map(|c| c.to_ascii_lowercase())
        .collect();
    let base = lower.strip_suffix('s').map_or(lower.as_str(), |b| b);
    let words = [
        "token",
        "secret",
        "apikey",
        "api_key",
        "api-key",
        "authorization",
        "password",
        "credential",
    ];
    [lower.as_str(), base]
        .iter()
        .any(|s| words.iter().any(|w| s.ends_with(w)))
}

/// redact: non-empty string values under secret-looking keys; None when nothing changed.
fn redact(v: &JsValue) -> Option<JsValue> {
    fn walk(v: &JsValue, changed: &mut bool) -> JsValue {
        match v {
            JsValue::Array(items) => {
                JsValue::Array(items.iter().map(|x| walk(x, changed)).collect())
            }
            JsValue::Object(o) => {
                let mut out = JsObject::new();
                for (k, x) in o.iter() {
                    if matches!(x, JsValue::String(s) if !s.is_empty()) && secret_key(k) {
                        out.insert(k.clone(), jstr("[REDACTED]"));
                        *changed = true;
                    } else {
                        out.insert(k.clone(), walk(x, changed));
                    }
                }
                JsValue::Object(out)
            }
            other => other.clone(),
        }
    }
    let mut changed = false;
    let out = walk(v, &mut changed);
    changed.then_some(out)
}

#[cfg(test)]
mod tests;
