//! Fixtures the app tests share.
// Every test file compiles this module and uses its own part of it.
#![allow(dead_code)]

use std::fs;
use std::io::{BufRead as _, BufReader, ErrorKind, Read as _, Write as _};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use feature_watch_core::registry::{self, AddedVia};
use serde_json::{Value, json};

pub fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("feature-watch-app-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
}

pub fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.email=t@t", "-c", "user.name=t"])
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} in {}", dir.display());
}

pub fn run_state(dir: &Path, status: &str, reason: &str, at: &str) {
    let entry = json!({ "stage": "worker", "status": status, "reason": reason, "at": at });
    fs::write(
        dir.join("run-state.json"),
        json!({ "version": 1, "stage": "worker", "status": status, "reason": reason, "updated_at": at, "history": [entry] })
            .to_string(),
    )
    .unwrap();
}

/// A fixture home with one registered repository "repo" and feature worktrees f1 and f2 in NEED_DOCS.
pub fn fixture(name: &str) -> (PathBuf, PathBuf, Vec<PathBuf>) {
    let root = scratch(name);
    let home = root.join("home");
    let repo = root.join("repo");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    git(&repo, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let dirs = ["f1", "f2"]
        .iter()
        .map(|id| {
            let tree = root.join(format!("repo-{id}"));
            git(
                &repo,
                &["worktree", "add", "-q", "-b", id, tree.to_str().unwrap()],
            );
            let dir = tree.join(".agent-work");
            fs::create_dir_all(&dir).unwrap();
            fs::write(
                dir.join("feature.json"),
                json!({ "version": 2, "feature": id }).to_string(),
            )
            .unwrap();
            run_state(&dir, "NEED_DOCS", "DESIGN_MISSING", "2026-12-17 10:00:00");
            dir
        })
        .collect();
    registry::register(&home, &repo, AddedVia::App, None).unwrap();
    (root, home, dirs)
}

/// Text no phone may get.
pub const MARK: &str = "MARKED";
/// Id of the question `marked` leaves open.
pub const QUESTION: &str = "c0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0de";

/// Gives a feature a cost, a history of 12 entries, an open question, a log and a branch, with MARK in
/// every place that must stay on this Mac. The run started at 2026-12-17 10:00:00.
pub fn marked(dir: &Path) {
    let branch = format!("{MARK}-branch");
    git(dir.parent().unwrap(), &["checkout", "-q", "-b", &branch]);
    let private = format!("/Users/{MARK}/secret");
    let mut history: Vec<Value> = (0..12)
        .map(|i| {
            json!({
                "stage": "worker", "status": "RUNNING", "reason": private,
                "at": format!("2026-12-17 10:00:{i:02}"), "session_id": MARK,
            })
        })
        .collect();
    history[10]["stage"] = json!(private);
    let run_state = json!({
        "version": 1, "stage": "worker", "status": "RUNNING", "reason": private,
        "updated_at": "2026-12-17 10:00:11", "history": history,
    });
    let block = |requests: u64, cost: u64, unknown: u64| {
        json!({
            "requests": requests, "estimated_cost_usd": cost, "cost_unknown_requests": unknown,
            "session_id": MARK,
        })
    };
    let cost = json!({
        "reported_cost_usd": 1.5, "estimated_cost_usd": 0.5, "session_id": MARK, "path": private,
        "main_orchestrator": {
            "status": "observed", "session_id": MARK,
            "attributed": { "estimated_cost_usd": 2.5, "transcript": private },
        },
        "feature_total": {
            "confirmed_cost_usd": 15, "child_confirmed_cost_usd": 10,
            "parent_confirmed_cost_usd": 2, "explore_confirmed_cost_usd": 3,
            "complete": false, "incomplete_reasons": ["parent_shared_cost_unknown"], "path": private,
            "excluded": {
                "parent_shared": block(2, 1, 1), "parent_unattributed_in_window": block(1, 2, 0),
                "explore_shared": block(1, 3, 0), "explore_unattributed": block(1, 3, 0),
                "unobserved_parent_sessions": 0,
            },
        },
        "explore": {
            "status": "observed", "agents": { "linked": 3, "feature": 1 }, "transcript": private,
        },
    });
    let question = json!({
        "version": 1, "state": "pending", "run_id": "2026-12-17 10:00:00", "question": MARK,
    });
    fs::create_dir_all(dir.join("user-questions")).unwrap();
    for (file, value) in [
        ("run-state.json", run_state),
        ("usage-summary.json", cost),
        (&format!("user-questions/{QUESTION}.json"), question),
    ] {
        fs::write(dir.join(file), value.to_string()).unwrap();
    }
    fs::write(dir.join("live.log"), format!("{MARK} log\n")).unwrap();
}

/// Registers a repository in a marked folder whose git calls fail with that path in the message.
pub fn broken_project(root: &Path, home: &Path) {
    let repo = root.join(format!("{MARK}-folder")).join("broken");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    registry::register(home, &repo, AddedVia::App, None).unwrap();
    fs::write(repo.join(".git/config"), "[core\n").unwrap();
}

pub const HOST: &str = "mac.tail1234.ts.net";
pub const LOGIN: &str = "owner@example.com";
/// The headers Tailscale Serve gives a request of the owner.
pub const OWNER: [(&str, &str); 2] = [("Host", HOST), ("Tailscale-User-Login", LOGIN)];

/// A phone on a raw HTTP/1.1 connection. A read that waits for 20 seconds fails.
pub struct Client(BufReader<TcpStream>, String);

pub struct Answer {
    pub status: u16,
    /// Status line and headers in lower case.
    pub head: String,
    pub body: String,
}

impl Client {
    pub fn connect(port: u16) -> Client {
        let stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let wait = Some(Duration::from_secs(20));
        stream.set_read_timeout(wait).unwrap();
        Client(BufReader::new(stream), String::new())
    }

    pub fn send(&mut self, method: &str, path: &str, headers: &[(&str, &str)]) {
        let headers: String = headers
            .iter()
            .map(|(n, v)| format!("{n}: {v}\r\n"))
            .collect();
        self.raw(&format!("{method} {path} HTTP/1.1\r\n{headers}\r\n"));
    }

    pub fn raw(&mut self, text: &str) {
        self.0.get_mut().write_all(text.as_bytes()).unwrap();
    }

    fn line(&mut self) -> String {
        let mut line = String::new();
        self.0.read_line(&mut line).unwrap();
        line
    }

    /// Status line and headers of the next answer.
    pub fn head(&mut self) -> (u16, String) {
        let mut head = String::new();
        loop {
            let line = self.line();
            assert!(!line.is_empty(), "connection closed in the head: {head}");
            if line == "\r\n" {
                break;
            }
            head += &line.to_ascii_lowercase();
        }
        let status = head.split(' ').nth(1).unwrap().parse().unwrap();
        (status, head)
    }

    pub fn answer(&mut self) -> Answer {
        let (status, head) = self.head();
        let length = head
            .lines()
            .find_map(|l| l.strip_prefix("content-length: "))
            .unwrap_or_else(|| panic!("no length: {head}"));
        let mut body = vec![0; length.trim().parse().unwrap()];
        self.0.read_exact(&mut body).unwrap();
        let body = String::from_utf8(body).unwrap();
        Answer { status, head, body }
    }

    /// Id of the event last returned.
    pub fn event_id(&self) -> &str {
        &self.1
    }

    /// Name and data of the next event of a stream; None when the stream has ended.
    pub fn event(&mut self) -> Option<(String, Value)> {
        let mut name = None;
        loop {
            let line = self.line();
            // The last chunk is empty.
            if line.is_empty() || line == "0\r\n" {
                return None;
            }
            if let Some(id) = line.strip_prefix("id: ") {
                self.1 = id.trim_end().to_string();
            } else if let Some(event) = line.strip_prefix("event: ") {
                name = Some(event.trim_end().to_string());
            } else if let Some(data) = line.strip_prefix("data: ") {
                return Some((name.unwrap(), serde_json::from_str(data).unwrap()));
            }
        }
    }

    /// Reads until the server has closed the connection and returns how many bytes were left.
    pub fn drained(mut self) -> usize {
        let mut rest = Vec::new();
        match self.0.read_to_end(&mut rest) {
            Err(e) if e.kind() != std::io::ErrorKind::ConnectionReset => panic!("still open: {e}"),
            _ => rest.len(),
        }
    }
}

/// One request of the owner on its own connection.
pub fn owner_get(port: u16, path: &str) -> Answer {
    let mut client = Client::connect(port);
    client.send("GET", path, &OWNER);
    client.answer()
}

/// The event stream of the owner after its head.
pub fn owner_stream(port: u16) -> Client {
    let mut client = Client::connect(port);
    client.send("GET", "/api/events", &OWNER);
    let (status, head) = client.head();
    assert_eq!(status, 200, "{head}");
    assert!(head.contains("content-type: text/event-stream"), "{head}");
    assert!(head.contains("cache-control: no-store\r\n"), "{head}");
    client
}

/// An answer of tailscale status --json for HOST and LOGIN with `Self` changed by `this`.
pub fn tailscale_status(state: &str, this: Value) -> Value {
    let mut status = json!({
        "Version": "1.106.4",
        "BackendState": state,
        "Self": { "DNSName": "Mac.tail1234.ts.net.", "UserID": 5123, "Online": true },
        "User": {
            "5123": { "ID": 5123, "LoginName": LOGIN, "DisplayName": "Owner" },
            "77": { "ID": 77, "LoginName": "other@example.com", "DisplayName": "Other" },
            "88": { "ID": 88, "LoginName": "", "DisplayName": "Tagged" },
        },
    });
    for (name, value) in this.as_object().unwrap() {
        status["Self"][name] = value.clone();
    }
    status
}

/// A loopback port nothing listens on.
pub fn free_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap().port()
}

/// A dropped listener can still accept connections briefly during concurrent process launches.
/// Only a refusal proves that the port closed. A timeout or permission error must fail the test.
#[track_caller]
pub fn assert_closed(port: u16) {
    let addr = ([127, 0, 0, 1], port).into();
    let deadline = Instant::now() + Duration::from_secs(1);
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        assert!(
            !remaining.is_zero(),
            "port {port} still accepts connections"
        );
        match TcpStream::connect_timeout(&addr, remaining) {
            Err(e) if e.kind() == ErrorKind::ConnectionRefused => return,
            // The listener may close during the handshake. Check again for refusal.
            Err(e) if e.kind() == ErrorKind::ConnectionReset => {}
            Err(e) => panic!("could not check port {port}: {e}"),
            Ok(_) => {}
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}
