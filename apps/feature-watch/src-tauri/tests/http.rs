mod support;

use std::fs;
use std::io::{Read as _, Write as _};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use feature_watch_app::mobile::Limits;
use feature_watch_app::mobile::http::{Access, Server, StallGuard, serve};
use feature_watch_app::mobile::hub::{Hub, Stats};
use feature_watch_app::watch::Watch;
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::{format_local, parse_local};
use serde_json::{Value, json};
use support::{
    Client, HOST, LOGIN, MARK, OWNER, QUESTION, broken_project, fixture, marked, owner_get,
    owner_stream, run_state,
};
use tauri::async_runtime::{block_on, spawn};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, duplex};
use tokio::sync::Semaphore;

struct App {
    watch: Arc<Watch>,
    hub: Arc<Hub>,
    server: Server,
    port: u16,
}

impl App {
    /// A server on a free port whose wake does what `woken` does.
    fn start(home: PathBuf, limits: Limits, woken: fn(&Watch, &Hub)) -> App {
        let watch = Arc::new(Watch::new(home));
        let own = Arc::new(OnceLock::<Arc<Hub>>::new());
        let (watching, waking) = (watch.clone(), own.clone());
        let wake = move || woken(&watching, waking.get().unwrap());
        let hub = Hub::new(watch.clone(), wake, limits);
        assert!(own.set(hub.clone()).is_ok());
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let access = Access {
            host: HOST.into(),
            login: LOGIN.into(),
        };
        let server = serve(listener, hub.clone(), access).unwrap();
        App {
            watch,
            hub,
            server,
            port,
        }
    }

    fn observe(&self, now: SystemTime) {
        observe(&self.watch, &self.hub, now);
    }
}

fn observe(watch: &Watch, hub: &Hub, now: SystemTime) {
    watch.observe(now);
    hub.publish(now);
}

fn unanswered(_: &Watch, _: &Hub) {}

fn json(body: &str) -> Value {
    serde_json::from_str(body).unwrap()
}

/// Key and run tag of the feature whose WORK_DIR is `dir`, as the latest list has them.
fn issued(app: &App, dir: &Path) -> (String, Value) {
    let latest = app.watch.latest().unwrap();
    let worktree = dir.parent().unwrap();
    let feature = latest.features.iter().find(|f| f.worktree == worktree);
    let key = feature.unwrap().key.clone();
    let list = json(&app.hub.current().unwrap().text);
    let rows = list["features"].as_array().unwrap();
    let row = rows.iter().find(|r| r["key"] == key.as_str()).unwrap();
    (key, row["run"].clone())
}

fn detail_path(key: &str, run: &str) -> String {
    format!("/api/detail?key={key}&run={run}")
}

fn old() -> SystemTime {
    SystemTime::now() - Duration::from_secs(11)
}

#[test]
fn only_requests_of_the_owner_from_the_own_origin_pass_the_gate() {
    let (root, home, _) = fixture("gate");
    let limits = Limits {
        refresh_wait: Duration::from_millis(50),
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    // A subscription would build a list now and a refresh would send a wake.
    app.observe(old());

    let [host, login] = OWNER;
    let foreign = [("Origin", "https://evil.example")];
    let refused: [(&str, Vec<(&str, &str)>); 17] = [
        ("GET", vec![login]),
        ("GET", vec![("Host", "127.0.0.1"), login]),
        (
            "GET",
            vec![("Host", "mac.tail1234.ts.net.evil.example"), login],
        ),
        ("GET", vec![host, host, login]),
        ("GET", vec![host]),
        (
            "GET",
            vec![host, ("Tailscale-User-Login", "other@example.com")],
        ),
        ("GET", vec![host, login, login]),
        (
            "GET",
            vec![host, login, ("Tailscale-User-Login", "other@example.com")],
        ),
        ("GET", vec![host, login, ("Tailscale-Funnel-Request", "?1")]),
        ("GET", vec![host, login, foreign[0]]),
        ("GET", vec![host, login, ("Origin", "null")]),
        (
            "GET",
            vec![host, login, ("Origin", "http://mac.tail1234.ts.net")],
        ),
        ("GET", vec![host, login, ("Sec-Fetch-Site", "cross-site")]),
        (
            "GET",
            vec![
                host,
                login,
                ("Sec-Fetch-Site", "cross-site"),
                ("Sec-Fetch-Mode", "navigate"),
                ("Sec-Fetch-Dest", "document"),
            ],
        ),
        ("GET", vec![host, login, ("Sec-Fetch-Site", "same-site")]),
        ("POST", vec![host, login, ("Content-Length", "0")]),
        ("OPTIONS", vec![host, login]),
    ];
    let paths = [
        "/",
        "/api/detail?key=k&run=r",
        "/api/events",
        "/api/snapshot",
        "/api/snapshot?fresh=1",
        "/unknown",
    ];
    let secured = |head: &str| {
        for header in [
            "x-content-type-options: nosniff",
            "referrer-policy: no-referrer",
            "content-security-policy: default-src 'self';",
            "frame-ancestors 'none'",
        ] {
            assert!(head.contains(header), "{header} in {head}");
        }
    };
    for path in paths {
        for (method, headers) in &refused {
            let mut client = Client::connect(app.port);
            client.send(method, path, headers);
            let answer = client.answer();
            let answered = (answer.status, answer.body.as_str());
            assert_eq!(answered, (403, "forbidden"), "{method} {path} {headers:?}");
            secured(&answer.head);
        }
    }
    assert_eq!(app.hub.stats(), Stats::default());

    let unknown = owner_get(app.port, "/unknown");
    assert_eq!((unknown.status, unknown.body.as_str()), (404, "not found"));
    secured(&unknown.head);
    assert_eq!(app.hub.stats(), Stats::default());

    let own_origin = format!("https://{HOST}");
    for extra in [
        ("Origin", own_origin.as_str()),
        ("Sec-Fetch-Site", "same-origin"),
        ("Sec-Fetch-Site", "none"),
    ] {
        let mut client = Client::connect(app.port);
        client.send("GET", "/api/snapshot", &[host, login, extra]);
        assert_eq!(client.answer().status, 200, "{extra:?}");
    }
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn streams_get_the_list_first_then_changes_and_checks_until_they_leave() {
    let (root, home, dirs) = fixture("events");
    let app = App::start(home, Limits::default(), unanswered);
    let mut early = owner_stream(app.port);
    let first = SystemTime::now() - Duration::from_secs(60);
    app.observe(first);
    let mut late = owner_stream(app.port);
    for phone in [&mut early, &mut late] {
        let (name, data) = phone.event().unwrap();
        assert_eq!(name, "list");
        assert_eq!(data["observed_at"], format_local(first));
        assert_ne!(data["sent_at"], data["observed_at"]);
        assert_eq!(data["list"]["features"].as_array().unwrap().len(), 2);
        assert_eq!(phone.event_id(), format!("{}/1", app.hub.epoch()));
        assert_eq!(data.as_object().unwrap().len(), 3);
    }

    // Only a changed list and a due check are sent.
    app.observe(first + Duration::from_secs(10));
    run_state(&dirs[0], "ENV_ERROR", "TOOL_MISSING", "2026-12-17 10:30:00");
    let changed = first + Duration::from_secs(20);
    app.observe(changed);
    for phone in [&mut early, &mut late] {
        let (name, data) = phone.event().unwrap();
        assert_eq!(
            (name.as_str(), &data["observed_at"]),
            ("list", &json!(format_local(changed)))
        );
        assert!(data["list"].to_string().contains("ENV_ERROR"));
    }
    app.hub.check(changed + Duration::from_secs(30));
    for phone in [&mut early, &mut late] {
        let check = (
            "check".to_string(),
            json!({ "observed_at": format_local(changed) }),
        );
        assert_eq!(phone.event().unwrap(), check);
        assert_eq!(phone.event_id(), format!("{}/3", app.hub.epoch()));
    }
    assert_eq!(app.hub.stats().lists_serialized, 2);

    // After the last disconnect an observation costs nothing again.
    drop(early);
    drop(late);
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let before = app.hub.stats();
        app.observe(SystemTime::now());
        if app.hub.stats() == before {
            break;
        }
        assert!(Instant::now() < deadline, "a subscription is left");
        std::thread::sleep(Duration::from_millis(20));
    }
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_refresh_is_shared_and_says_when_nobody_answered() {
    let (root, home, _) = fixture("fresh");
    let app = App::start(home.clone(), Limits::default(), |watch, hub| {
        std::thread::sleep(Duration::from_millis(100));
        observe(watch, hub, SystemTime::now());
    });
    let none = json(&owner_get(app.port, "/api/snapshot").body);
    assert_eq!(
        (&none["observed_at"], &none["list"], &none["pending"]),
        (&Value::Null, &Value::Null, &json!(false))
    );
    assert_eq!(none["id"], format!("{}/0", app.hub.epoch()));
    app.observe(old());
    let port = app.port;
    let both = [0, 1].map(|_| {
        std::thread::spawn(move || {
            let answer = owner_get(port, "/api/snapshot?fresh=1");
            assert!(answer.head.contains("cache-control: no-store\r\n"));
            json(&answer.body)
        })
    });
    let [one, two] = both.map(|request| request.join().unwrap());
    assert_eq!(one["pending"], false);
    assert_eq!(
        (&one["observed_at"], &one["list"]),
        (&two["observed_at"], &two["list"])
    );
    let recent = json(&owner_get(port, "/api/snapshot?fresh=1").body);
    assert_eq!(recent["observed_at"], one["observed_at"]);
    for answer in [&one, &two, &recent] {
        assert_eq!(answer["id"], format!("{}/2", app.hub.epoch()));
    }
    assert_eq!(app.hub.stats().wakes_sent, 1);
    block_on(app.server.stop());

    let limits = Limits {
        refresh_wait: Duration::from_millis(100),
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    let previous = old();
    app.observe(previous);
    let read = json(&owner_get(app.port, "/api/snapshot").body);
    assert_eq!(
        (&read["pending"], app.hub.stats().wakes_sent),
        (&json!(false), 0)
    );
    let late = json(&owner_get(app.port, "/api/snapshot?fresh=1").body);
    assert_eq!(late["pending"], true);
    assert_eq!(late["observed_at"], format_local(previous));
    assert_eq!(late["list"], read["list"]);
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn the_ninth_stream_ends_the_oldest_and_stop_ends_all_and_releases_the_port() {
    let (root, home, _) = fixture("nine");
    let app = App::start(home, Limits::default(), unanswered);
    app.observe(SystemTime::now());
    let mut phones: Vec<Client> = (0..9)
        .map(|_| {
            let mut phone = owner_stream(app.port);
            assert_eq!(phone.event().unwrap().0, "list");
            phone
        })
        .collect();
    assert_eq!(phones[0].event(), None);

    let began = Instant::now();
    block_on(app.server.stop());
    assert!(
        began.elapsed() < Duration::from_secs(5),
        "{:?}",
        began.elapsed()
    );
    assert!(TcpStream::connect(("127.0.0.1", app.port)).is_err());
    for phone in &mut phones[1..] {
        assert_eq!(phone.event(), None);
    }
    fs::remove_dir_all(root).unwrap();
}

/// An observation that waits in the read of a record until the returned pipe is dropped.
fn held_observation(app: &App, dir: &Path) -> (fs::File, std::thread::JoinHandle<usize>) {
    let record = dir.join("run-state.json");
    fs::remove_file(&record).unwrap();
    let made = Command::new("mkfifo").arg(&record).status().unwrap();
    assert!(made.success());
    let watch = app.watch.clone();
    let observing = std::thread::spawn(move || watch.observe(SystemTime::now()));
    // Opens only when the observation has opened the other end.
    let pipe = fs::OpenOptions::new().write(true).open(&record).unwrap();
    (pipe, observing)
}

#[test]
fn a_slow_observation_delays_no_answer_and_no_stop() {
    let (root, home, dirs) = fixture("slow");
    let limits = Limits {
        refresh_wait: Duration::from_millis(300),
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    let previous = old();
    app.observe(previous);
    let (_, run) = issued(&app, &dirs[1]);
    let mut open = owner_stream(app.port);
    open.event().unwrap();
    let (pipe, observing) = held_observation(&app, &dirs[0]);

    let began = Instant::now();
    let late = json(&owner_get(app.port, "/api/snapshot?fresh=1").body);
    assert_eq!(
        (&late["pending"], &late["observed_at"]),
        (&json!(true), &json!(format_local(previous)))
    );
    let read = json(&owner_get(app.port, "/api/snapshot").body);
    assert_eq!(read["list"], late["list"]);
    let mut second = owner_stream(app.port);
    assert_eq!(second.event().unwrap().1["list"], late["list"]);
    let (key, _) = issued(&app, &dirs[1]);
    let path = detail_path(&key, run.as_str().unwrap());
    assert_eq!(owner_get(app.port, &path).status, 200);

    block_on(app.server.stop());
    assert!(TcpStream::connect(("127.0.0.1", app.port)).is_err());
    assert_eq!((open.event(), second.event()), (None, None));
    let took = began.elapsed();
    assert!(took < Duration::from_secs(5), "{took:?}");
    assert!(!observing.is_finished());
    drop(pipe);
    observing.join().unwrap();
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn stop_cuts_a_held_connection_at_the_limit() {
    let (root, home, _) = fixture("held");
    let limits = Limits {
        write_stall: Duration::from_millis(400),
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    let mut held = Client::connect(app.port);
    held.raw(&format!("GET /api/snapshot HTTP/1.1\r\nHost: {HOST}\r\n"));
    // Answered after the held connection was accepted.
    assert_eq!(owner_get(app.port, "/api/snapshot").status, 200);
    std::thread::sleep(Duration::from_millis(50));
    let began = Instant::now();
    block_on(app.server.stop());
    let took = began.elapsed();
    assert!(took >= Duration::from_millis(390), "{took:?}");
    assert!(took < Duration::from_millis(700), "{took:?}");
    assert!(TcpStream::connect(("127.0.0.1", app.port)).is_err());
    assert_eq!(held.drained(), 0);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn connections_above_the_limit_wait_for_a_free_one() {
    let (root, home, _) = fixture("permits");
    let limits = Limits {
        connections: 1,
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    let mut first = Client::connect(app.port);
    first.send("GET", "/api/snapshot", &OWNER);
    assert_eq!(first.answer().status, 200);
    let port = app.port;
    let second = std::thread::spawn(move || owner_get(port, "/api/snapshot").status);
    std::thread::sleep(Duration::from_millis(200));
    assert!(!second.is_finished());
    drop(first);
    assert_eq!(second.join().unwrap(), 200);
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_phone_that_stops_reading_is_cut_while_another_gets_every_latest_list() {
    let (root, home, dirs) = fixture("stall");
    // A long name fills the socket buffers with few lists.
    let long = json!({ "version": 2, "feature": "x".repeat(200_000) });
    fs::write(dirs[0].join("feature.json"), long.to_string()).unwrap();
    let limits = Limits {
        write_stall: Duration::from_millis(500),
        ..Limits::default()
    };
    let app = App::start(home, limits, unanswered);
    app.observe(SystemTime::now());
    let mut reading = owner_stream(app.port);
    let stalled = owner_stream(app.port);
    reading.event().unwrap();
    let mut sent = 0;
    for second in 0..50 {
        let at = format!("2026-12-17 10:30:{second:02}");
        run_state(&dirs[1], "ENV_ERROR", "R", &at);
        let now = SystemTime::now();
        app.watch.observe(now);
        let began = Instant::now();
        app.hub.publish(now);
        assert!(
            began.elapsed() < Duration::from_millis(250),
            "{:?}",
            began.elapsed()
        );
        let (_, data) = reading.event().unwrap();
        assert!(
            data["list"].to_string().contains(&at.replace(' ', "T")),
            "{at}"
        );
        sent += data.to_string().len();
    }
    std::thread::sleep(Duration::from_millis(800));
    assert!(stalled.drained() < sent);
    // The reading phone is still served.
    run_state(&dirs[1], "NEED_DOCS", "R", "2026-12-17 10:40:00");
    app.observe(SystemTime::now());
    assert!(
        reading.event().unwrap().1["list"]
            .to_string()
            .contains("NEED_DOCS")
    );
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_write_fails_after_the_limit_without_progress_only() {
    let limit = Duration::from_millis(300);
    let guard = |io| {
        let permits = Arc::new(Semaphore::new(1));
        StallGuard::new(io, limit, permits.try_acquire_owned().unwrap())
    };
    let (io, _unread) = duplex(8);
    let mut stalled = guard(io);
    let began = Instant::now();
    let error = block_on(stalled.write_all(&[0; 9])).unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::TimedOut);
    assert!(began.elapsed() >= limit);

    // Slower than the limit as a whole, but never without progress for it.
    let (io, mut reader) = duplex(8);
    let mut slow = guard(io);
    let reading = spawn(async move {
        let mut buffer = [0; 8];
        for _ in 0..6 {
            tokio::time::sleep(Duration::from_millis(100)).await;
            reader.read_exact(&mut buffer).await.unwrap();
        }
    });
    let began = Instant::now();
    block_on(slow.write_all(&[0; 48])).unwrap();
    assert!(began.elapsed() > limit);
    block_on(reading).unwrap();
}

#[test]
fn a_detail_is_given_only_for_the_run_the_latest_observation_shows() {
    let (root, home, dirs) = fixture("detail");
    let dir = &dirs[0];
    marked(dir);
    let app = App::start(home, Limits::default(), unanswered);
    assert_eq!(owner_get(app.port, "/api/detail?key=k&run=r").status, 404);
    app.observe(SystemTime::now());
    let (key, run) = issued(&app, dir);
    let run = run.as_str().unwrap().to_string();
    let path = detail_path(&key, &run);

    // The popover has the log open.
    let first = app.watch.log(&key).unwrap();
    assert_eq!(first["reset"], true);

    let answer = owner_get(app.port, &path);
    assert_eq!(answer.status, 200);
    assert!(answer.head.contains("cache-control: no-store\r\n"));
    let detail = json(&answer.body);
    assert_eq!(detail.as_object().unwrap().len(), 4);
    assert_eq!((&detail["key"], &detail["run"]), (&json!(key), &json!(run)));
    // The popover also gets fields the phone does not show.
    let full = app.watch.detail(&key).unwrap();
    for (name, value) in detail["cost"].as_object().unwrap() {
        if !["main_orchestrator", "feature_total", "explore"].contains(&name.as_str()) {
            assert_eq!(value, &full["cost"][name], "{name}");
        }
    }
    assert_eq!(
        detail["cost"]["main_orchestrator"]["estimated_cost_usd"],
        2.5
    );
    let (total, full_total) = (
        &detail["cost"]["feature_total"],
        &full["cost"]["feature_total"],
    );
    assert_eq!(
        (&total["confirmed_cost_usd"], &total["complete"]),
        (&json!(15), &json!(false))
    );
    for (name, value) in total.as_object().unwrap() {
        if name != "excluded" {
            assert_eq!(value, &full_total[name], "{name}");
        }
    }
    let excluded = total["excluded"].as_object().unwrap();
    assert_eq!(excluded.len(), 4);
    for (name, block) in excluded {
        let block = block.as_object().unwrap();
        assert_eq!(block.len(), 3, "{name}");
        for (field, value) in block {
            assert_eq!(
                value, &full_total["excluded"][name][field],
                "{name} {field}"
            );
        }
    }
    assert_eq!(
        detail["cost"]["explore"],
        json!({ "status": "observed", "agents": { "linked": 3 } })
    );
    assert_eq!(full["cost"]["explore"]["agents"]["linked"], 3);
    assert!(detail["cost"].get("cost_unknown_reasons").is_none());
    assert_eq!(detail["cost"]["reported_cost_usd"], 1.5);
    let history = detail["history"].as_array().unwrap();
    assert_eq!(history.len(), 10);
    let at = |second: &str| {
        let at = parse_local(&format!("2026-12-17 10:00:{second}")).unwrap();
        format_local(at)
    };
    assert_eq!(
        history[0],
        json!({ "at": at("11"), "stage": "worker", "status": "RUNNING" })
    );
    assert_eq!(
        history[1],
        json!({ "at": at("10"), "stage": null, "status": "RUNNING" })
    );
    assert_eq!(history[9]["at"], at("02"));
    assert_eq!(app.hub.stats().details_read, 1);

    let mut log = fs::OpenOptions::new()
        .append(true)
        .open(dir.join("live.log"))
        .unwrap();
    log.write_all(b"appended\n").unwrap();
    let next = app.watch.log(&key).unwrap();
    assert_eq!(next, json!({ "text": "appended\n", "reset": false }));

    // Nothing is read for another key or tag.
    let (other_key, other_run) = issued(&app, &dirs[1]);
    let other_run = other_run.as_str().unwrap();
    let refused = [
        "/api/detail".to_string(),
        format!("/api/detail?key={key}"),
        format!("/api/detail?run={run}"),
        detail_path(&key, ""),
        detail_path(&key, "null"),
        detail_path(&key, other_run),
        detail_path(&other_key, &run),
        detail_path("unknown", &run),
    ];
    for path in &refused {
        let answer = owner_get(app.port, path);
        let answered = (answer.status, answer.body.as_str());
        assert_eq!(answered, (404, "not found"), "{path}");
    }
    assert_eq!(app.hub.stats().details_read, 1);

    // A file above the limit costs only the history.
    let run_state_file = dir.join("run-state.json");
    let mut padded = fs::read(&run_state_file).unwrap();
    padded.resize(1024 * 1024 + 1, b' ');
    fs::write(&run_state_file, padded).unwrap();
    app.observe(SystemTime::now());
    let large = json(&owner_get(app.port, &path).body);
    assert_eq!(
        (&large["history"], &large["cost"]),
        (&Value::Null, &detail["cost"])
    );
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn an_earlier_run_gets_no_detail_any_more() {
    let (root, home, dirs) = fixture("earlier");
    let dir = &dirs[0];
    let app = App::start(home.clone(), Limits::default(), unanswered);
    let status = |path: &str| owner_get(app.port, path).status;
    app.observe(SystemTime::now());
    let (key, first) = issued(&app, dir);
    let first = detail_path(&key, first.as_str().unwrap());
    assert_eq!(status(&first), 200);

    // A new run in the same worktree.
    run_state(dir, "NEED_DOCS", "R", "2026-12-17 11:00:00");
    app.observe(SystemTime::now());
    let (_, second) = issued(&app, dir);
    let second = detail_path(&key, second.as_str().unwrap());
    assert_eq!((status(&first), status(&second)), (404, 200));

    // A third run no observation has seen yet: its records are not given for the second one.
    run_state(dir, "NEED_DOCS", "R", "2026-12-17 12:00:00");
    fs::write(dir.join("usage-summary.json"), "{}").unwrap();
    assert_eq!((status(&first), status(&second)), (404, 404));
    app.observe(SystemTime::now());
    let (_, third) = issued(&app, dir);
    let third = detail_path(&key, third.as_str().unwrap());
    assert_eq!((status(&second), status(&third)), (404, 200));

    // The first observation that cannot read the record already takes the run away, and the next good
    // one gives the same run back.
    let good = fs::read(dir.join("run-state.json")).unwrap();
    fs::write(dir.join("run-state.json"), "{").unwrap();
    assert_eq!(status(&third), 404);
    app.observe(SystemTime::now());
    assert_eq!(issued(&app, dir), (key.clone(), Value::Null));
    let read = app.hub.stats().details_read;
    assert_eq!(status(&third), 404);
    assert_eq!(app.hub.stats().details_read, read);
    fs::write(dir.join("run-state.json"), good).unwrap();
    app.observe(SystemTime::now());
    assert_eq!(status(&third), 200);

    // Two successive runs with a broken record cannot be told apart, so neither has a detail.
    for broken in ["{\"version\":1,", "{\"version\":1,\"history\":"] {
        fs::write(dir.join("run-state.json"), broken).unwrap();
        app.observe(SystemTime::now());
        app.observe(SystemTime::now());
        assert_eq!(issued(&app, dir), (key.clone(), Value::Null));
        let read = app.hub.stats().details_read;
        for path in [&third, &detail_path(&key, ""), &detail_path(&key, "null")] {
            assert_eq!(status(path), 404, "{path}");
        }
        assert_eq!(app.hub.stats().details_read, read);
    }

    let (key, run) = issued(&app, &dirs[1]);
    let kept = detail_path(&key, run.as_str().unwrap());
    assert_eq!(status(&kept), 200);
    let project = app.watch.latest().unwrap().projects[0].id.clone();
    app.watch.disconnect(&project).unwrap();
    assert_eq!(status(&kept), 404);

    // The same worktree under another storage location has another tag.
    let other_home = root.join("other-home");
    registry::register(&other_home, &root.join("repo"), AddedVia::App, None).unwrap();
    app.watch.set_home(other_home);
    assert_eq!(status(&kept), 404);
    app.observe(SystemTime::now());
    assert_eq!(status(&kept), 404);
    let (same_key, run) = issued(&app, &dirs[1]);
    assert_eq!(same_key, key);
    assert_eq!(status(&detail_path(&key, run.as_str().unwrap())), 200);
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_run_replaced_while_its_files_are_read_gets_no_answer() {
    let (root, home, dirs) = fixture("late");
    let app = App::start(home, Limits::default(), unanswered);
    app.observe(SystemTime::now());
    let (key, run) = issued(&app, &dirs[0]);
    // Reading the cost waits until something is written into the pipe.
    let pipe = dirs[0].join("usage-summary.json");
    let made = Command::new("mkfifo").arg(&pipe).status().unwrap();
    assert!(made.success());
    let hub = app.hub.clone();
    let read = {
        let (key, run) = (key.clone(), run.as_str().unwrap().to_string());
        std::thread::spawn(move || hub.detail(&key, &run))
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    while app.hub.stats().details_read == 0 {
        assert!(Instant::now() < deadline, "no read has begun");
        std::thread::sleep(Duration::from_millis(5));
    }
    // The observation goes on during the read.
    run_state(&dirs[0], "NEED_DOCS", "R", "2026-12-17 11:00:00");
    app.observe(SystemTime::now());
    assert_ne!(issued(&app, &dirs[0]).1, run);
    fs::write(&pipe, "{}").unwrap();
    assert_eq!(read.join().unwrap(), None);
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn no_answer_holds_a_path_a_branch_a_message_a_question_or_a_log_line() {
    let (root, home, dirs) = fixture("exposure");
    marked(&dirs[0]);
    broken_project(&root, &home);
    let app = App::start(home, Limits::default(), unanswered);
    app.observe(SystemTime::now());
    let latest = app.watch.latest().unwrap();
    // The marked texts are in the observation.
    let message = &latest.projects[1].diagnostics[0].message;
    assert!(message.contains(MARK), "{message}");
    let (key, run) = issued(&app, &dirs[0]);
    let feature = latest.features.iter().find(|f| f.key == key).unwrap();
    assert_eq!(feature.state.pending_questions, [QUESTION]);
    assert!(feature.branch.as_ref().unwrap().contains(MARK));

    let mut stream = owner_stream(app.port);
    let (_, first) = stream.event().unwrap();
    let mut answers = vec![first.to_string()];
    for path in [
        "/",
        "/unknown",
        "/api/snapshot",
        "/api/snapshot?fresh=1",
        "/api/detail",
        &detail_path(&key, run.as_str().unwrap()),
        &detail_path(&key, "other"),
    ] {
        let answer = owner_get(app.port, path);
        answers.push(answer.head + &answer.body);
    }
    assert!(answers[0].contains("GIT_FAILED") && answers[6].contains("history"));
    let root_text = root.to_str().unwrap();
    for answer in answers {
        for private in [MARK, QUESTION, root_text, "/Users"] {
            let private = private.to_lowercase();
            assert!(
                !answer.to_lowercase().contains(&private),
                "{private} in {answer}"
            );
        }
    }
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}

/// Status line and headers in lower case and the body, which may be an image.
fn fetched(port: u16, path: &str) -> (String, Vec<u8>) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    let headers = OWNER
        .map(|(name, value)| format!("{name}: {value}\r\n"))
        .concat();
    let request = format!("GET {path} HTTP/1.1\r\n{headers}Connection: close\r\n\r\n");
    stream.write_all(request.as_bytes()).unwrap();
    let mut answer = Vec::new();
    stream.read_to_end(&mut answer).unwrap();
    let end = answer.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = String::from_utf8_lossy(&answer[..end + 2]).to_ascii_lowercase();
    (head, answer[end + 4..].to_vec())
}

#[test]
fn the_page_is_revalidated_and_its_assets_are_cached_by_version() {
    let (root, home, _) = fixture("assets");
    let app = App::start(home, Limits::default(), unanswered);
    app.observe(SystemTime::now());
    let admitted = |path: &str, headers: &[&str]| {
        let (head, body) = fetched(app.port, path);
        assert!(head.starts_with("http/1.1 200 "), "{path}: {head}");
        let policy = "content-security-policy: default-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
        for header in headers.iter().chain(&[policy]) {
            assert!(
                head.contains(&format!("{header}\r\n")),
                "{path}: {header} in {head}"
            );
        }
        body
    };
    let page = admitted(
        "/",
        &[
            "cache-control: no-cache",
            "content-type: text/html; charset=utf-8",
        ],
    );
    let page = String::from_utf8(page).unwrap();
    assert!(!page.contains("{version}"));

    let named: Vec<&str> = page
        .split('"')
        .filter(|text| text.starts_with("/assets/"))
        .collect();
    assert_eq!(named.len(), 7);
    let long = "cache-control: public, max-age=31536000, immutable";
    for path in &named {
        let kind = match path.rsplit('.').next().unwrap() {
            "css" => "text/css; charset=utf-8",
            "js" => "text/javascript; charset=utf-8",
            "png" => "image/png",
            "webmanifest" => "application/manifest+json",
            other => panic!("{other}"),
        };
        let body = admitted(path, &[long, &format!("content-type: {kind}")]);
        assert!(!body.is_empty(), "{path}");
    }

    let manifest_path = named.iter().find(|p| p.ends_with("webmanifest")).unwrap();
    let base = manifest_path.rsplit_once('/').unwrap().0;
    let manifest: Value = serde_json::from_slice(&admitted(manifest_path, &[])).unwrap();
    let places = ["id", "start_url", "scope"].map(|name| manifest[name].as_str().unwrap());
    assert_eq!(places, ["/"; 3]);
    assert_eq!(manifest["display"], "standalone");
    for icon in manifest["icons"].as_array().unwrap() {
        let path = format!("{base}/{}", icon["src"].as_str().unwrap());
        let image = admitted(&path, &[long, "content-type: image/png"]);
        // Width and height of the PNG header.
        let side = |at: usize| u32::from_be_bytes(image[at..at + 4].try_into().unwrap());
        assert_eq!(icon["sizes"], format!("{}x{}", side(16), side(20)));
    }

    let missing = [
        "/assets/0000000000000000/mobile.js".to_string(),
        "/assets/mobile.js".to_string(),
        "/assets/".to_string(),
        format!("{base}/index.html"),
        format!("{base}/../mobile.js"),
        format!("{base}/%FF"),
        "/index.html".to_string(),
        "/mobile.js".to_string(),
    ];
    for path in &missing {
        let (head, body) = fetched(app.port, path);
        assert!(head.starts_with("http/1.1 404 "), "{path}: {head}");
        assert_eq!(body, b"not found", "{path}");
    }
    admitted("/api/snapshot", &["cache-control: no-store"]);
    block_on(app.server.stop());
    fs::remove_dir_all(root).unwrap();
}
