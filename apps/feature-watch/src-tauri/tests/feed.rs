mod support;

use std::fs;
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, SystemTime};

use feature_watch_app::mobile::Limits;
use feature_watch_app::mobile::hub::{Hub, Message, Stats, Subscription};
use feature_watch_app::mobile::view::{List, detail_text, run_tag};
use feature_watch_app::watch::Watch;
use feature_watch_app::{RefreshCycle, refresh_interval};
use feature_watch_core::observe::{Diagnostic, FeatureView, ProjectView, Snapshot};
use feature_watch_core::registry::Status;
use feature_watch_core::state::{
    FeatureState, Finished, Progress, Times, unit_spec_hash, unreadable,
};
use feature_watch_core::time::{format_local, parse_rfc3339};
use serde_json::{Value, json};
use support::{fixture, run_state};
use tauri::async_runtime::{block_on, spawn};

const RUN: &str = "2026-12-17 10:00:00";

fn clock() -> SystemTime {
    parse_rfc3339("2026-12-17T03:00:00Z").unwrap()
}

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

/// The refresh loop without the app: a clock that advances by refresh_interval.
struct Loop {
    watch: Arc<Watch>,
    hub: Arc<Hub>,
    cycle: RefreshCycle,
    visible: bool,
    now: SystemTime,
}

impl Loop {
    fn new(home: PathBuf, visible: bool) -> Loop {
        let watch = Arc::new(Watch::new(home));
        Loop {
            hub: Hub::new(watch.clone(), || {}, Limits::default()),
            watch,
            cycle: RefreshCycle::default(),
            visible,
            now: clock(),
        }
    }

    /// One pass and the wait after it; whether it observed.
    fn pass(&mut self) -> bool {
        let observed = self
            .cycle
            .observe_if_due(&self.watch, self.visible, false, self.now);
        if observed.is_some() {
            self.hub.publish(self.now);
        }
        self.hub.check(self.now);
        self.now += refresh_interval(self.visible);
        observed.is_some()
    }

    /// Passes over more than one discovery interval; the lists `phone` got in them.
    fn lists(&mut self, phone: &mut Subscription) -> Vec<Value> {
        let mut lists = Vec::new();
        for _ in 0..7 {
            self.pass();
            for message in drain(phone) {
                if let Message::List { text, .. } = message {
                    lists.push(serde_json::from_str(&text).unwrap());
                }
            }
        }
        lists
    }
}

/// Polls once: None while there is nothing to send, Some(None) when the subscription has ended.
fn poll(phone: &mut Subscription) -> Option<Option<Message>> {
    match pin!(phone.next()).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(message) => Some(message),
        Poll::Pending => None,
    }
}

fn drain(phone: &mut Subscription) -> Vec<Message> {
    std::iter::from_fn(|| poll(phone).flatten()).collect()
}

fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, value.to_string()).unwrap();
}

/// A run-state.json whose run started at `started` and is now in `status`.
fn run(dir: &Path, started: &str, status: &str, at: &str) {
    let entry = |status: &str, at: &str| json!({ "stage": "worker", "status": status, "reason": "R", "at": at });
    write(
        &dir.join("run-state.json"),
        &json!({
            "version": 1, "stage": "worker", "status": status, "reason": "R", "updated_at": at,
            "history": [entry("RUNNING", started), entry(status, at)],
        }),
    );
}

fn question(dir: &Path, state: &str) {
    write(
        &dir.join(format!("user-questions/{}.json", "a".repeat(64))),
        &json!({ "version": 1, "state": state, "run_id": RUN }),
    );
}

/// One planned unit; `complete_unit` adds the records with which the runner counts it as done.
fn plan_unit(dir: &Path) {
    let worktree = dir.parent().unwrap();
    write(
        &dir.join("feature.json"),
        &json!({ "version": 2, "feature": "f1", "worktree": worktree }),
    );
    write(
        &dir.join("implementation-units.json"),
        &json!({ "version": 1, "units": [{ "id": "u1" }] }),
    );
    write(&dir.join("feature-contract.json"), &json!({ "version": 1 }));
}

fn complete_unit(dir: &Path) {
    let local = json!({ "unit": "u1" });
    let global = json!({ "conventions": "(absent)" });
    for (name, value) in [("local", &local), ("global", &global)] {
        let file = dir.join(format!(".unit-contract/u1/{name}.json"));
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        // unit_spec_hash is the SHA-256 of this text.
        fs::write(file, format!("{value}\n")).unwrap();
    }
    write(
        &dir.join("units/u1/contract/contract.json"),
        &json!({
            "version": 2, "fingerprint": "fp",
            "local_fingerprint": unit_spec_hash(&local),
            "global_fingerprint": unit_spec_hash(&global),
        }),
    );
    write(
        &dir.join("units/u1/done.json"),
        &json!({
            "version": 2, "unit_id": "u1", "spec_hash": unit_spec_hash(&json!({ "id": "u1" })),
            "worker_status": "DONE", "targeted_test_status": "PASS", "unit_contract_fingerprint": "fp",
        }),
    );
}

#[test]
fn phones_do_not_change_the_observation_schedule() {
    let (root, home, dirs) = fixture("hour");
    for phones in 0..=2 {
        let mut app = Loop::new(home.clone(), false);
        let _phones: Vec<_> = (0..phones).map(|_| app.hub.subscribe(app.now)).collect();
        // Hidden for an hour: each minute starts with one observation.
        for tick in 0..360 {
            assert_eq!(app.pass(), tick % 6 == 0, "{phones} phones, tick {tick}");
        }
        assert_eq!(app.now, clock() + secs(3600));

        // Opening the window makes every pass observe, even between discoveries.
        app.visible = true;
        for tick in 1..=3 {
            assert!(app.pass(), "{phones} phones, visible tick {tick}");
            assert_eq!(app.now, clock() + secs(3600 + 2 * tick));
        }
    }

    let mut app = Loop::new(home, false);
    assert!(app.pass());
    assert!(!app.pass());
    run_state(&dirs[0], "ENV_ERROR", "TOOL_MISSING", "2026-12-17 10:30:00");
    assert!(app.pass());
    assert!(!app.pass());
    // A clock that went backwards makes an observation due.
    app.now -= secs(600);
    assert!(app.pass());
    // A wake observes in between.
    let woken = app
        .cycle
        .observe_if_due(&app.watch, false, true, app.now + secs(1));
    assert_eq!(woken, Some(1));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn without_a_phone_nothing_is_built_and_the_last_one_releases_the_list() {
    let (root, home, dirs) = fixture("idle");
    let mut app = Loop::new(home, false);
    for minute in 0..5 {
        run_state(
            &dirs[0],
            "NEED_USER",
            "ASK_USER",
            &format!("2026-12-17 10:0{minute}:00"),
        );
        for _ in 0..6 {
            app.pass();
        }
    }
    assert_eq!(app.hub.stats(), Stats::default());

    let mut phone = app.hub.subscribe(app.now);
    let Some(Some(Message::List { text, .. })) = poll(&mut phone) else {
        panic!("no first list");
    };
    let shared = Arc::downgrade(&text);
    drop(text);
    assert!(shared.upgrade().is_some());
    drop(phone);
    assert!(shared.upgrade().is_none());

    let after = app.hub.stats();
    assert_eq!(
        (after.lists_built, after.lists_serialized, after.events_sent),
        (1, 1, 1)
    );
    run_state(&dirs[0], "ENV_ERROR", "TOOL_MISSING", "2026-12-17 10:30:00");
    for _ in 0..12 {
        app.pass();
    }
    assert_eq!(app.hub.stats(), after);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn the_first_message_is_the_list_and_only_checks_follow_while_time_passes() {
    let (root, home, dirs) = fixture("first");
    let mut app = Loop::new(home, false);
    let mut early = app.hub.subscribe(app.now);
    assert_eq!(poll(&mut early), None);
    assert!(app.hub.current().is_none());
    app.pass();
    let first = drain(&mut early);
    assert!(
        matches!(first[..], [Message::List { seen, .. }] if seen.observed_at == clock()),
        "{first:?}"
    );

    // A later phone gets the same text with the time of the observation, not of its connection.
    app.now += secs(3);
    let mut late = app.hub.subscribe(app.now);
    assert_eq!(drain(&mut late), first);
    assert_eq!(app.hub.stats().lists_serialized, 1);

    let mut sent_at = vec![clock()];
    for _ in 0..30 {
        let now = app.now;
        app.pass();
        let messages = drain(&mut early);
        assert_eq!(drain(&mut late), messages);
        for message in messages {
            let Message::Check { seen } = message else {
                panic!("a list without a change");
            };
            let latest = app.watch.latest_observed().unwrap();
            assert_eq!(
                (seen.number, seen.observed_at),
                (latest.number, latest.snapshot.observed_at)
            );
            sent_at.push(now);
        }
    }
    assert!(sent_at.len() >= 8, "{sent_at:?}");
    for pair in sent_at.windows(2) {
        let gap = pair[1].duration_since(pair[0]).unwrap();
        assert!((secs(30)..=secs(40)).contains(&gap), "{gap:?}");
    }

    // A check never hides a list the phone has not read, and only the latest list is left.
    for (status, at) in [("NEED_USER", "10:30:00"), ("ENV_ERROR", "10:31:00")] {
        run_state(&dirs[0], status, "R", &format!("2026-12-17 {at}"));
        app.pass();
    }
    for _ in 0..4 {
        app.pass();
    }
    let unread = drain(&mut early);
    let [Message::List { text, .. }] = &unread[..] else {
        panic!("{unread:?}");
    };
    assert!(text.contains("ENV_ERROR") && !text.contains("NEED_USER"));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn each_change_gives_every_phone_one_shared_list() {
    let (root, home, dirs) = fixture("changes");
    let dir = &dirs[0];
    plan_unit(dir);
    run(dir, RUN, "NEED_DOCS", "2026-12-17 10:01:00");
    let mut app = Loop::new(home, false);
    let mut phone = app.hub.subscribe(app.now);
    let mut other = app.hub.subscribe(app.now);
    let f1 = |list: &Value| -> Value {
        let rows = list["features"].as_array().unwrap();
        rows.iter().find(|f| f["name"] == "f1").unwrap().clone()
    };
    let mut change = |act: &dyn Fn(&Watch)| -> Value {
        act(&app.watch);
        let lists = app.lists(&mut phone);
        assert_eq!(lists.len(), 1, "{lists:?}");
        lists[0].clone()
    };

    let first = f1(&change(&|_| {}));
    assert_eq!(first["question"], false);
    assert_eq!(first["progress"], json!({ "done": 0, "total": 1 }));
    let raised = f1(&change(&|_| question(dir, "pending")));
    assert_eq!(
        (&raised["question"], &raised["attention"]),
        (&json!(true), &json!(true))
    );
    assert_eq!(raised["category"], first["category"]);
    assert_eq!(
        f1(&change(&|_| question(dir, "answered")))["question"],
        false
    );
    let error = f1(&change(&|_| {
        run(dir, RUN, "ENV_ERROR", "2026-12-17 10:20:00")
    }));
    assert_eq!(error["category"], "ERROR");
    let unit = f1(&change(&|_| complete_unit(dir)));
    assert_eq!(unit["progress"], json!({ "done": 1, "total": 1 }));
    let done = f1(&change(&|_| run(dir, RUN, "DONE", "2026-12-17 10:40:00")));
    assert_eq!(
        (&done["category"], &done["finished"]["result"]),
        (&json!("FINISHED"), &json!("DONE"))
    );
    assert_eq!(done["run"], first["run"]);
    let new_run = f1(&change(&|_| {
        run(
            dir,
            "2026-12-17 11:00:00",
            "NEED_DOCS",
            "2026-12-17 11:01:00",
        );
    }));
    assert_ne!(new_run["run"], first["run"]);
    let gone = change(&|watch| {
        let id = watch.latest().unwrap().projects[0].id.clone();
        watch.disconnect(&id).unwrap();
    });
    assert_eq!(
        gone,
        json!({ "connected": false, "notices": [], "features": [] })
    );

    // The phone that read nothing in between gets the latest list only, and no work of its own.
    assert_eq!(app.hub.stats().lists_serialized, 8);
    let kept = drain(&mut other);
    assert!(matches!(&kept[..], [Message::List { text, .. }] if **text == *gone.to_string()));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn the_ninth_phone_ends_the_oldest_and_close_all_ends_the_rest() {
    let (root, home, _) = fixture("streams");
    let mut app = Loop::new(home, false);
    app.pass();
    let mut phones: Vec<_> = (0..9).map(|_| app.hub.subscribe(app.now)).collect();
    assert_eq!(poll(&mut phones[0]), Some(None));
    for phone in &mut phones[1..] {
        assert_eq!(drain(phone).len(), 1);
    }
    app.hub.close_all();
    for phone in &mut phones {
        assert_eq!(poll(phone), Some(None));
    }

    // Ended phones that go later leave the list of a new one alone.
    let mut next = app.hub.subscribe(app.now);
    let serialized = app.hub.stats().lists_serialized;
    drop(phones);
    let current = app.hub.current().unwrap();
    assert_eq!(app.hub.stats().lists_serialized, serialized);
    let Message::List { seen, text } = drain(&mut next).remove(0) else {
        panic!("no list after close_all");
    };
    assert_eq!((seen, text), (current.seen, current.text));
    fs::remove_dir_all(root).unwrap();
}

/// A hub whose wake observes and publishes on another thread, as the refresh loop does.
fn answering(watch: &Arc<Watch>, limits: Limits) -> Arc<Hub> {
    let own = Arc::new(OnceLock::<Arc<Hub>>::new());
    let (watching, publishing) = (watch.clone(), own.clone());
    let wake = move || {
        let (watch, own) = (watching.clone(), publishing.clone());
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            let now = SystemTime::now();
            watch.observe(now);
            own.get().unwrap().publish(now);
        });
    };
    let hub = Hub::new(watch.clone(), wake, limits);
    assert!(own.set(hub.clone()).is_ok());
    hub
}

#[test]
fn refreshes_share_one_wake_and_reuse_a_recent_observation() {
    let (root, home, _) = fixture("refresh");
    // An old observation, and one from before the clock went backwards.
    let before = SystemTime::now();
    for observed_at in [before - secs(11), before + secs(3600)] {
        let watch = Arc::new(Watch::new(home.clone()));
        watch.observe(observed_at);
        let hub = answering(&watch, Limits::default());
        let both = [0, 1].map(|_| {
            let hub = hub.clone();
            spawn(async move { hub.refresh().await })
        });
        let [first, second] = both.map(|task| block_on(task).unwrap());
        assert_eq!(first, second);
        assert!(!first.pending);
        let current = first.current.unwrap();
        let observed_at = current.seen.observed_at;
        assert!(observed_at >= before && observed_at < before + secs(60));
        assert_eq!(hub.stats().wakes_sent, 1);

        let recent = block_on(hub.refresh());
        assert_eq!((recent.pending, recent.current), (false, Some(current)));
        assert_eq!(hub.stats().wakes_sent, 1);
    }

    // A wake that is answered before it returns is not missed.
    let watch = Arc::new(Watch::new(home));
    let own = Arc::new(OnceLock::<Arc<Hub>>::new());
    let (watching, publishing) = (watch.clone(), own.clone());
    let wake = move || {
        let now = SystemTime::now();
        watching.observe(now);
        publishing.get().unwrap().publish(now);
    };
    let hub = Hub::new(watch, wake, Limits::default());
    assert!(own.set(hub.clone()).is_ok());
    assert!(!block_on(hub.refresh()).pending);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_refresh_nobody_answers_returns_the_previous_observation_as_pending() {
    let (root, home, _) = fixture("pending");
    let watch = Arc::new(Watch::new(home));
    let limits = Limits {
        refresh_wait: Duration::from_millis(200),
        ..Limits::default()
    };
    let hub = Hub::new(watch.clone(), || {}, limits);
    let never = block_on(hub.refresh());
    assert_eq!((never.pending, never.current), (true, None));

    let old = SystemTime::now() - secs(11);
    watch.observe(old);
    let waiting = {
        let hub = hub.clone();
        spawn(async move { hub.refresh().await })
    };
    std::thread::sleep(Duration::from_millis(50));
    // An observation from before the refresh began does not answer it.
    hub.publish(old);
    let late = block_on(waiting).unwrap();
    assert!(late.pending);
    assert_eq!(late.current.unwrap().seen.observed_at, old);
    // Within the interval of the first wake there is no second one.
    assert_eq!(hub.stats().wakes_sent, 1);

    let limits = Limits {
        wake_interval: Duration::ZERO,
        ..limits
    };
    // Also after the interval an unanswered wake is shared, however long its observation takes, and it
    // answers every refresh that waits then.
    let hub = Hub::new(watch.clone(), || {}, limits);
    for _ in 0..2 {
        assert!(block_on(hub.refresh()).pending);
    }
    let began = SystemTime::now();
    let waiting = {
        let hub = hub.clone();
        spawn(async move { hub.refresh().await })
    };
    std::thread::sleep(Duration::from_millis(50));
    watch.observe(began);
    hub.publish(began);
    let answered = block_on(waiting).unwrap();
    assert!(!answered.pending);
    assert_eq!(answered.current.unwrap().seen.observed_at, began);
    assert_eq!(hub.stats().wakes_sent, 1);
    // After the answer the next refresh that finds no recent observation wakes again.
    watch.observe(old);
    assert!(block_on(hub.refresh()).pending);
    assert_eq!(hub.stats().wakes_sent, 2);
    fs::remove_dir_all(root).unwrap();
}

const MARK: &str = "MARKED";

fn project(id: &str, status: Status, code: Option<&'static str>) -> ProjectView {
    let message = format!("fatal: /Users/{MARK}/repo");
    ProjectView {
        id: id.into(),
        path: format!("/Users/{MARK}/repo-{id}").into(),
        status,
        diagnostics: code
            .map(|code| Diagnostic { code, message })
            .into_iter()
            .collect(),
    }
}

fn feature(key: &str, project: &str, category: &'static str, started: Option<u64>) -> FeatureView {
    let started = started.map(|s| clock() + secs(s));
    FeatureView {
        key: key.into(),
        project_id: project.into(),
        feature_id: Some(format!("feature-{key}")),
        worktree: format!("/Users/{MARK}/tree-{key}").into(),
        work_dir: format!("{MARK}-work"),
        branch: Some(format!("{MARK}-branch")),
        runtime: None,
        state: FeatureState {
            category,
            status: Some("RUNNING".into()),
            stage: Some("worker".into()),
            reason: Some(format!("cannot read /Users/{MARK}/x")),
            label: "구현 중".into(),
            times: Times {
                run_started_at: started,
                state_since: started,
                last_activity_at: None,
                total_elapsed_sec: Some(5),
                state_elapsed_sec: Some(5),
            },
            run_id: Some("run-1".into()),
            wait_identity: Some(format!("{MARK}-wait")),
            ..unreadable("")
        },
        last_good_at: Some(clock()),
    }
}

#[test]
fn the_list_holds_only_the_allowed_fields_in_the_stable_order() {
    let mut asked = feature("k5", "b", "RUNNING", Some(10));
    asked.state.attention = true;
    asked.state.pending_questions = vec![format!("{MARK}-question")];
    asked.state.progress = Some(Progress { done: 2, total: 5 });
    let mut finished = feature("k4", "b", "FINISHED", Some(10));
    finished.state.finished = Some(Finished {
        result: "DONE".into(),
        at: Some(clock() + secs(60)),
        source_applied: Some(true),
    });
    finished.state.reason = Some("a.B-c_1".into());
    finished.state.status = Some("x".repeat(65));
    finished.state.stage = Some(String::new());
    let mut nameless = feature("k9", "a", "UNREADABLE", None);
    nameless.feature_id = None;
    nameless.state = unreadable("RUN_STATE_UNREADABLE");
    let mut features = vec![asked, nameless, finished];
    let others = [
        "ANSWER_NEEDED",
        "ERROR",
        "NATIVE",
        "DOCS_WAIT",
        "STOPPED",
        "CHECK_NEEDED",
    ];
    for (i, category) in (0u64..).zip(others) {
        features.push(feature(&format!("a{i}"), "a", category, Some(100 - i)));
    }
    let snapshot = Snapshot {
        observed_at: clock(),
        home: format!("/Users/{MARK}/home").into(),
        projects: vec![
            project("b", Status::Active, Some("GIT_FAILED")),
            project("a", Status::Active, None),
            project("c", Status::Disconnected, Some("PROJECT_PATH_MISSING")),
        ],
        features,
    };

    let list = List::of(&snapshot);
    let text = list.to_text();
    assert!(!text.contains(MARK) && !text.contains("/Users"), "{text}");
    let list: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(list["connected"], true);
    assert_eq!(
        list["notices"],
        json!([{ "project": "repo-b", "code": "GIT_FAILED" }])
    );
    let rows = list["features"].as_array().unwrap();
    let keys: Vec<&str> = rows.iter().map(|r| r["key"].as_str().unwrap()).collect();
    assert_eq!(keys, ["k4", "k5", "a5", "a4", "a3", "a2", "a1", "a0", "k9"]);

    let at = |s: u64| format_local(clock() + secs(s));
    let tag = |i: usize| run_tag(&snapshot, &snapshot.features[i]);
    assert_eq!(
        rows[1],
        json!({
            "key": "k5", "run": tag(0).unwrap(), "project": "repo-b", "name": "feature-k5",
            "category": "RUNNING", "label": "구현 중", "status": "RUNNING", "stage": "worker",
            "code": null, "attention": true, "question": true,
            "progress": { "done": 2, "total": 5 },
            "times": { "run_started_at": at(10), "state_since": at(10), "last_activity_at": null },
            "finished": null,
        })
    );
    assert_eq!(
        rows[0]["finished"],
        json!({ "result": "DONE", "at": at(60), "source_applied": true })
    );
    assert_eq!(rows[0]["code"], "a.B-c_1");
    assert_eq!(
        (&rows[0]["status"], &rows[0]["stage"]),
        (&Value::Null, &Value::Null)
    );
    let last = &rows[8];
    assert_eq!(
        (&last["name"], &last["project"]),
        (&json!("tree-k9"), &json!("repo-a"))
    );
    assert_eq!(
        (&last["run"], &last["progress"]),
        (&Value::Null, &Value::Null)
    );
    assert_eq!(last["code"], "RUN_STATE_UNREADABLE");

    // Elapsed seconds and the observation time are no content.
    let mut later = snapshot.clone();
    later.observed_at += secs(2);
    for feature in &mut later.features {
        feature.last_good_at = Some(later.observed_at);
    }
    later.features[0].state.times.total_elapsed_sec = Some(7);
    assert_eq!(List::of(&later), List::of(&snapshot));

    // A name the runner would not write gives way to the folder name.
    let named = |id: &str| {
        let mut one = snapshot.clone();
        one.features.truncate(1);
        one.features[0].feature_id = Some(id.into());
        let list: Value = serde_json::from_str(&List::of(&one).to_text()).unwrap();
        list["features"][0]["name"].clone()
    };
    assert_eq!(named("Feature_1.a-b"), "Feature_1.a-b");
    for id in ["/Users/x/secret", "a/b", "see /Users/x", "a\\b", "이름"] {
        assert_eq!(named(id), "tree-k5", "{id}");
    }
}

#[test]
fn a_run_tag_differs_by_home_feature_and_run() {
    let snapshot = |home: &str| Snapshot {
        observed_at: clock(),
        home: home.into(),
        projects: Vec::new(),
        features: Vec::new(),
    };
    let home = snapshot("/one");
    let base = feature("k1", "a", "RUNNING", Some(1));
    let tag = run_tag(&home, &base).unwrap();
    assert_eq!(run_tag(&home, &base.clone()), Some(tag.clone()));
    let mut other_key = base.clone();
    other_key.key = "k2".into();
    let mut other_run = base.clone();
    other_run.state.run_id = Some("run-2".into());
    let others = [
        run_tag(&snapshot("/two"), &base),
        run_tag(&home, &other_key),
        run_tag(&home, &other_run),
    ];
    for other in others {
        assert_ne!(other.unwrap(), tag);
    }
    let mut broken = base.clone();
    broken.state.run_id = None;
    // The state of an earlier observation, shown because this one could not read the records.
    let mut reused = base.clone();
    reused.last_good_at = Some(clock() - secs(10));
    let mut never = base;
    never.last_good_at = None;
    for unidentified in [broken, reused, never] {
        assert_eq!(run_tag(&home, &unidentified), None);
    }
}

#[test]
fn a_detail_holds_only_the_shown_cost_fields_in_their_types() {
    let private = json!({ "session_id": MARK, "path": format!("/Users/{MARK}") });
    let numbers = [
        "reported_cost_usd",
        "estimated_cost_usd",
        "cost_unknown_invocations",
        "incomplete_invocations",
        "partial_cost_invocations",
        "usage_unobserved_invocations",
        "reported_observed_invocations",
        "estimated_observed_invocations",
    ];
    let main_numbers = [
        "estimated_cost_usd",
        "estimated_observed_requests",
        "cost_unknown_requests",
    ];
    let shown = |cost: &Value| -> Value {
        let text = detail_text("k", "r", cost, None);
        assert!(!text.contains(MARK), "{text}");
        serde_json::from_str::<Value>(&text).unwrap()["cost"].clone()
    };

    let mut good = json!({
        "status": "AGGREGATED", "aggregated_at": "2026-12-17T10:00:00+09:00", "stale": true,
        "main_orchestrator": { "status": "observed" },
    });
    for (i, name) in numbers.iter().enumerate() {
        good[name] = json!(i as f64 + 0.5);
    }
    for (i, name) in main_numbers.iter().enumerate() {
        good["main_orchestrator"][name] = json!(i);
    }
    let mut more = good.clone();
    more["cost_unknown_reasons"] = private.clone();
    more["extra"] = private.clone();
    more["main_orchestrator"]["extra"] = private.clone();
    assert_eq!(shown(&more), good);

    for wrong in [json!(format!("/Users/{MARK}")), private, json!([MARK])] {
        let mut bad = good.clone();
        for name in numbers {
            bad[name] = wrong.clone();
        }
        for name in main_numbers {
            bad["main_orchestrator"][name] = wrong.clone();
        }
        bad["main_orchestrator"]["status"] = wrong.clone();
        assert_eq!(
            shown(&bad),
            json!({
                "status": "AGGREGATED", "aggregated_at": good["aggregated_at"], "stale": true,
                "main_orchestrator": { "status": null },
            })
        );
    }
    let none = json!({ "status": "NOT_AGGREGATED" });
    assert_eq!(shown(&none)["status"], "NOT_AGGREGATED");
}

#[test]
fn a_detail_holds_only_the_shown_feature_total_fields_in_their_types() {
    let private = json!({ "session_id": MARK, "path": format!("/Users/{MARK}") });
    let shown = |total: &Value, explore: &Value| -> Value {
        let cost = json!({ "status": "AGGREGATED", "feature_total": total, "explore": explore });
        let text = detail_text("k", "r", &cost, None);
        assert!(!text.contains(MARK), "{text}");
        serde_json::from_str::<Value>(&text).unwrap()["cost"].clone()
    };
    let amounts = [
        "confirmed_cost_usd",
        "child_confirmed_cost_usd",
        "parent_confirmed_cost_usd",
        "explore_confirmed_cost_usd",
    ];
    let blocks = [
        "parent_shared",
        "parent_unattributed_in_window",
        "explore_shared",
        "explore_unattributed",
    ];
    let mut total = json!({
        "complete": false, "incomplete_reasons": ["parent_shared_cost_unknown", "explore_not_collected"],
    });
    for (i, name) in amounts.iter().enumerate() {
        total[name] = json!(i as f64 + 0.5);
    }
    for (i, name) in blocks.iter().enumerate() {
        total["excluded"][name] =
            json!({ "requests": i, "estimated_cost_usd": 0.25, "cost_unknown_requests": 1 });
    }
    let explore = json!({ "status": "partial", "agents": { "linked": 3 } });

    let mut more = total.clone();
    more["extra"] = private.clone();
    more["excluded"]["extra"] = private.clone();
    more["excluded"]["parent_shared"]["extra"] = private.clone();
    let reasons = more["incomplete_reasons"].as_array_mut().unwrap();
    reasons.extend([json!(format!("/Users/{MARK}")), private.clone()]);
    let more_explore = json!({
        "status": "partial", "agents": { "linked": 3, "extra": private }, "attributed": private,
    });
    let cost = shown(&more, &more_explore);
    assert_eq!(cost["feature_total"], total);
    assert_eq!(cost["explore"], explore);

    for wrong in [json!(format!("/Users/{MARK}")), private, json!([MARK, {}])] {
        let mut bad = json!({ "complete": wrong, "incomplete_reasons": [wrong] });
        for name in amounts {
            bad[name] = wrong.clone();
        }
        for name in blocks {
            bad["excluded"][name] = json!({ "requests": wrong, "estimated_cost_usd": wrong });
        }
        let bad_explore = json!({ "status": wrong, "agents": { "linked": wrong } });
        let cost = shown(&bad, &bad_explore);
        assert_eq!(
            cost["feature_total"],
            json!({ "incomplete_reasons": [], "excluded": {
                "parent_shared": {}, "parent_unattributed_in_window": {},
                "explore_shared": {}, "explore_unattributed": {},
            } })
        );
        assert_eq!(cost["explore"], json!({ "status": null, "agents": {} }));
    }
}
