use std::fs;
use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use feature_watch_app::{
    AddGate, Notice, PopoverState, Watch, answered, icon_settled, icon_spot, pick_folder,
    popover_position,
};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::parse_rfc3339;
use serde_json::{Value, json};
use tauri::PhysicalSize;

const MANIFEST: &str = env!("CARGO_MANIFEST_DIR");

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("feature-watch-app-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
}

fn git(dir: &Path, args: &[&str]) {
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

fn run_state(dir: &Path, status: &str, reason: &str, at: &str) {
    let entry = json!({ "stage": "worker", "status": status, "reason": reason, "at": at });
    fs::write(
        dir.join("run-state.json"),
        json!({ "version": 1, "stage": "worker", "status": status, "reason": reason, "updated_at": at, "history": [entry] })
            .to_string(),
    )
    .unwrap();
}

/// A fixture home with one registered repository "repo" and feature worktrees f1 and f2 in NEED_DOCS.
fn fixture(name: &str) -> (PathBuf, PathBuf, Vec<PathBuf>) {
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

/// One refresh cycle in the app's order: observe for the tray count, then consume attention events.
fn refresh(watch: &Watch, now: SystemTime, deliver: bool) -> (usize, Vec<Notice>) {
    let attention = watch.observe(now);
    (attention, watch.notices(deliver))
}

fn clock() -> SystemTime {
    parse_rfc3339("2026-12-17T03:00:00Z").unwrap()
}

#[test]
fn every_command_rejects_unknown_keys_before_reading_files() {
    let (root, home, dirs) = fixture("keys");
    let watch = Watch::new(home.clone());
    // Nothing is issued before the first snapshot.
    assert!(watch.detail("anything").is_err());
    assert!(watch.log("anything").is_err());
    assert!(watch.disconnect("anything").is_err());

    refresh(&watch, clock(), false);
    let registry_before = fs::read(home.join("watch/projects.json")).unwrap();
    fs::write(dirs[0].join("live.log"), "line\n").unwrap();
    for key in ["unknown", "../repo-f1", dirs[0].to_str().unwrap(), ""] {
        assert!(watch.detail(key).unwrap_err().contains("unknown"), "{key}");
        assert!(watch.log(key).unwrap_err().contains("unknown"), "{key}");
        assert!(
            watch.disconnect(key).unwrap_err().contains("unknown"),
            "{key}"
        );
    }
    assert_eq!(
        fs::read(home.join("watch/projects.json")).unwrap(),
        registry_before
    );

    // Issued keys work.
    let snapshot = watch.snapshot_json();
    let key = snapshot["features"][0]["key"].as_str().unwrap().to_string();
    assert_eq!(
        watch.detail(&key).unwrap()["cost"],
        json!({ "status": "NOT_AGGREGATED" })
    );
    assert!(watch.log(&key).is_ok());
    fs::remove_dir_all(root).unwrap();
}

fn read(path: &str) -> String {
    fs::read_to_string(Path::new(MANIFEST).join(path)).unwrap()
}

#[test]
fn configuration_exposes_no_shell_fs_or_http_and_no_command_takes_a_path() {
    let conf: Value = serde_json::from_str(&read("tauri.conf.json")).unwrap();
    assert_eq!(conf["identifier"], "dev.feature-skill.watch");
    assert_eq!(conf["productName"], "Feature Watch");
    assert_eq!(conf["build"], json!({ "frontendDist": "../ui" }));
    assert_eq!(conf["app"]["withGlobalTauri"], true);
    assert_eq!(
        conf["app"]["security"]["csp"],
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:"
    );
    let windows = conf["app"]["windows"].as_array().unwrap();
    assert_eq!(windows.len(), 1);
    assert_eq!(windows[0]["label"], "popover");
    assert_eq!(windows[0]["width"], 516);
    assert_eq!(windows[0]["visible"], false);
    assert_eq!(windows[0]["decorations"], false);
    assert!(
        conf.get("plugins")
            .is_none_or(|p| p.as_object().is_some_and(|o| o.is_empty()))
    );

    for entry in fs::read_dir(Path::new(MANIFEST).join("capabilities")).unwrap() {
        let capability: Value =
            serde_json::from_slice(&fs::read(entry.unwrap().path()).unwrap()).unwrap();
        assert_eq!(capability["windows"], json!(["popover"]));
        for permission in capability["permissions"].as_array().unwrap() {
            let name = permission.as_str().unwrap();
            assert!(
                name.starts_with("core:window:") || name.starts_with("core:event:"),
                "{name}"
            );
        }
    }

    let manifest = read("Cargo.toml");
    for plugin in ["shell", "fs", "http", "opener", "updater"] {
        assert!(
            !manifest.contains(&format!("tauri-plugin-{plugin}")),
            "{plugin}"
        );
    }

    let source = read("src/lib.rs");
    let commands: Vec<&str> = source
        .split("#[tauri::command]")
        .skip(1)
        .map(|rest| rest.split('{').next().unwrap())
        .collect();
    assert_eq!(commands.len(), 6);
    for signature in commands {
        assert!(
            !signature.contains("Path") && !signature.contains("path"),
            "{signature}"
        );
    }
}

/// The rust/ feature-watch binary the check script built (FEATURE_WATCH_BIN), else the release build.
fn feature_watch_bin() -> PathBuf {
    let bin = std::env::var_os("FEATURE_WATCH_BIN").map_or_else(
        || Path::new(MANIFEST).join("../../../rust/target/release/feature-watch"),
        PathBuf::from,
    );
    assert!(
        bin.is_file(),
        "feature-watch binary missing: {}",
        bin.display()
    );
    bin
}

#[test]
fn the_app_snapshot_equals_the_cli_json_for_the_same_fixture_and_clock() {
    let (root, home, dirs) = fixture("parity");
    run_state(&dirs[1], "NEED_USER", "ASK_USER", "2026-12-17 10:30:00");
    let out = Command::new(feature_watch_bin())
        .args(["snapshot", "--json"])
        .env("FEATURE_SKILL_HOME", &home)
        .env("FEATURE_WATCH_NOW", "2026-12-17T03:00:00Z")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let cli: Value = serde_json::from_slice(&out.stdout).unwrap();

    let watch = Watch::new(home);
    refresh(&watch, clock(), false);
    assert_eq!(watch.snapshot_json(), cli);
    assert_eq!(cli["features"].as_array().unwrap().len(), 2);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn new_events_notify_once_only_when_delivered_and_denial_leaves_the_snapshot_unchanged() {
    let (root, home, dirs) = fixture("notify");
    run_state(&dirs[0], "NEED_USER", "ASK_USER", "2026-12-17 09:00:00");
    let granted = Watch::new(home.clone());
    let denied = Watch::new(home.clone());
    let now = clock();

    // The first observation primes: the existing wait is not sent.
    for watch in [&granted, &denied] {
        let first = refresh(watch, now, true);
        assert_eq!((first.0, first.1.len()), (1, 0));
    }

    run_state(&dirs[1], "ENV_ERROR", "TOOL_MISSING", "2026-12-17 10:40:00");
    let later = now + Duration::from_secs(2);
    let sent = refresh(&granted, later, true);
    assert_eq!(sent.0, 2);
    assert_eq!(
        sent.1,
        [Notice {
            title: "Feature Watch".into(),
            body: "f2 (repo) 오류".into()
        }]
    );
    let withheld = refresh(&denied, later, false);
    assert_eq!((withheld.0, withheld.1.len()), (2, 0));
    assert_eq!(granted.snapshot_json(), denied.snapshot_json());

    // Re-reading the same events sends nothing.
    assert!(
        refresh(&granted, later + Duration::from_secs(2), true)
            .1
            .is_empty()
    );

    // A restarted app primes on the existing waits.
    let restarted = Watch::new(home.clone());
    assert!(refresh(&restarted, later, true).1.is_empty());
    assert!(
        refresh(&restarted, later + Duration::from_secs(2), true)
            .1
            .is_empty()
    );

    // While notifications are off nothing is sent, even with the system's permission.
    denied.set_notify(false, later);
    run_state(&dirs[0], "ENV_ERROR", "TOOL_MISSING", "2026-12-17 11:00:00");
    assert!(
        refresh(&denied, later + Duration::from_secs(2), true)
            .1
            .is_empty()
    );

    // Switching them on marks what exists as seen, and sends what happens from then on, even
    // before the next refresh observes it.
    run_state(&dirs[1], "NEED_USER", "ASK_USER", "2026-12-17 11:01:00");
    denied.set_notify(true, later + Duration::from_secs(4));
    run_state(&dirs[0], "NEED_USER", "ASK_USER", "2026-12-17 11:02:00");
    let after = refresh(&denied, later + Duration::from_secs(6), true);
    assert_eq!(
        after.1,
        [Notice {
            title: "Feature Watch".into(),
            body: "f1 (repo) 답변 필요".into()
        }]
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn the_popover_sits_below_the_icon_and_stays_inside_the_work_area() {
    let area = (0.0, 50.0, 2000.0, 1200.0);
    assert_eq!(
        popover_position((1000.0, 0.0, 40.0, 50.0), (1032.0, 1000.0), area),
        (504, 50)
    );
    // Near the right edge the popover is clamped left.
    assert_eq!(
        popover_position((1980.0, 0.0, 40.0, 50.0), (1032.0, 1000.0), area),
        (968, 50)
    );
    // On a second monitor to the left the popover stays inside that monitor.
    let left = (-1440.0, 25.0, 1440.0, 875.0);
    assert_eq!(
        popover_position((-1430.0, 0.0, 30.0, 25.0), (1032.0, 1000.0), left),
        (-1440, 25)
    );
}

#[test]
fn the_popover_opens_under_the_icon_of_every_display_whatever_their_scale_factors() {
    // AppKit frames in points from the bottom left; the middle display is the primary one. The
    // menu bar takes the top 30 points of each.
    let displays = [
        (-1512.0, 98.0, 1512.0, 982.0),
        (0.0, 0.0, 1920.0, 1080.0),
        (1920.0, -120.0, 1920.0, 1200.0),
    ];
    for (sx, sy, sw, sh) in displays {
        let visible = (sx, sy, sw, sh - 30.0);
        let top = 1080.0 - (sy + sh);
        let centred = sx + 1000.0 + 19.0 - 258.0;
        let clamped = sx + sw - 516.0;
        for (offset, left) in [(1000.0, centred), (sw - 60.0, clamped)] {
            let icon = (sx + offset, sy + sh - 30.0, 38.0, 30.0);
            let (spot, area) = icon_spot(icon, (sx, sy, sw, sh), visible, 1080.0).unwrap();
            assert_eq!(spot, (sx + offset, top, 38.0, 30.0));
            assert_eq!(area, (sx, top + 30.0, sw, sh - 30.0));
            // The hidden popover was last on a display of either scale factor.
            for scale in [1.0, 2.0] {
                let pixels = PhysicalSize::new(516.0 * scale, 560.0 * scale);
                let size = pixels.to_logical::<f64>(scale);
                let (x, y) = popover_position(spot, (size.width, size.height), area);
                let (x, y) = (f64::from(x), f64::from(y));
                assert_eq!((x, y), (left, top + 30.0));
                assert!(x >= area.0 && x + 516.0 <= area.0 + area.2);
                assert!(y >= area.1 && y + 560.0 <= area.1 + area.3);
            }
        }
    }
}

#[test]
fn an_icon_without_height_or_outside_its_display_is_not_placed() {
    let screen = (0.0, 0.0, 1920.0, 1080.0);
    let visible = (0.0, 0.0, 1920.0, 1050.0);
    // Reported by the menu bar before it places the icon: y 2160 in pixels at scale 2.
    assert_eq!(
        icon_spot((0.0, 0.0, 38.0, 0.0), screen, visible, 1080.0),
        None
    );
    assert_eq!(
        icon_spot((900.0, 500.0, 38.0, 0.0), screen, visible, 1080.0),
        None
    );
    for outside in [
        (-38.0, 1050.0, 38.0, 30.0),
        (1920.0, 1050.0, 38.0, 30.0),
        (900.0, 1080.0, 38.0, 30.0),
        (900.0, -30.0, 38.0, 30.0),
    ] {
        assert_eq!(icon_spot(outside, screen, visible, 1080.0), None);
    }
}

#[test]
fn the_popover_remembers_that_it_was_shown_after_it_is_hidden() {
    let mut popover = PopoverState::default();
    assert!(!popover.ever_shown());
    popover.shown();
    assert!(popover.escape_pressed());
    assert!(!popover.visible() && popover.ever_shown());
}

fn repo(dir: &Path) -> PathBuf {
    fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q", "-b", "main"]);
    git(dir, &["commit", "-q", "--allow-empty", "-m", "init"]);
    dir.to_path_buf()
}

fn project<'a>(page: &'a Value, id: &Value) -> &'a Value {
    let projects = page["projects"].as_array().unwrap();
    projects.iter().find(|p| p["id"] == *id).unwrap()
}

fn active(page: &Value) -> usize {
    let projects = page["projects"].as_array().unwrap();
    projects.iter().filter(|p| p["status"] == "ACTIVE").count()
}

#[test]
fn every_add_and_disconnect_is_in_the_next_snapshot_without_the_refresh_loop() {
    let root = scratch("sequence");
    let (a, b) = (repo(&root.join("a")), repo(&root.join("b")));
    let watch = Watch::new(root.join("home"));
    let start = watch.page_json();
    assert_eq!((active(&start), &start["registration"]), (0, &json!(0)));

    let add = |folder: &Path, outcome: &str, number: u64, count: usize| {
        let added = watch.add_project(folder).unwrap();
        assert_eq!(added["outcome"], outcome);
        assert_eq!(added["registration"], number);
        let page = watch.page_json();
        assert_eq!(page["registration"], number);
        assert_eq!(active(&page), count);
        assert_eq!(project(&page, &added["id"])["status"], "ACTIVE");
        added["id"].as_str().unwrap().to_string()
    };
    let id_a = add(&a, "ADDED", 1, 1);
    let id_b = add(&b, "ADDED", 2, 2);
    assert_eq!(add(&b, "REFRESHED", 3, 2), id_b);
    watch.disconnect(&id_b).unwrap();
    assert_eq!(active(&watch.page_json()), 1);
    assert_eq!(add(&b, "REACTIVATED", 4, 2), id_b);
    watch.disconnect(&id_a).unwrap();
    watch.disconnect(&id_b).unwrap();
    let end = watch.page_json();
    assert_eq!((active(&end), &end["registration"]), (0, &json!(4)));
    assert!(a.join(".git").is_dir() && b.join(".git").is_dir());

    let mut document = end;
    for number in ["observation", "registration"] {
        document.as_object_mut().unwrap().remove(number);
    }
    assert_eq!(watch.snapshot_json(), document);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_failed_add_rejects_with_its_code_only_and_takes_no_number() {
    let root = scratch("add-codes");
    let home = root.join("home");
    let valid = repo(&root.join("valid"));
    let plain = root.join("plain");
    fs::create_dir_all(&plain).unwrap();
    let watch = Watch::new(home.clone());
    let code = |folder: &Path| watch.add_project(folder).unwrap_err();
    assert_eq!(code(&plain), "NOT_GIT_REPOSITORY");
    assert_eq!(code(&root.join("missing")), "PROJECT_PATH_MISSING");

    let store = home.join("watch");
    fs::create_dir_all(&store).unwrap();
    fs::set_permissions(&store, fs::Permissions::from_mode(0o555)).unwrap();
    assert_eq!(code(&valid), "PROJECT_SAVE_FAILED");
    fs::set_permissions(&store, fs::Permissions::from_mode(0o755)).unwrap();

    let file = store.join("projects.json");
    fs::write(&file, r#"{"version":2,"projects":[]}"#).unwrap();
    assert_eq!(code(&valid), "PROJECT_ADD_FAILED");
    fs::remove_file(&file).unwrap();

    let added = watch.add_project(&valid).unwrap();
    assert_eq!(added["outcome"], "ADDED");
    assert_eq!(added["registration"], 1);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn an_observation_that_cannot_read_the_registry_keeps_the_earlier_number_and_path() {
    let root = scratch("unread");
    let home = root.join("home");
    let main = repo(&root.join("main"));
    let tree = root.join("tree");
    git(
        &main,
        &["worktree", "add", "-q", "-b", "t", tree.to_str().unwrap()],
    );
    let watch = Watch::new(home.clone());
    let id = watch.add_project(&main).unwrap()["id"].clone();

    // publish truncates this file, writes it and renames it, so the new registry is write-only.
    let file = home.join("watch/projects.json");
    let staged = home.join(format!("watch/projects.json.tmp.{}", std::process::id()));
    fs::write(&staged, "").unwrap();
    fs::set_permissions(&staged, fs::Permissions::from_mode(0o200)).unwrap();
    let added = watch.add_project(&tree).unwrap();
    assert_eq!(
        added,
        json!({ "outcome": "REFRESHED", "id": id, "registration": 2 })
    );
    let page = watch.page_json();
    assert_eq!(page["registration"], 1);
    assert_eq!(project(&page, &id)["status"], "ACTIVE");
    assert_eq!(project(&page, &id)["path"], main.to_str().unwrap());

    assert_eq!(watch.query(SystemTime::now())["registration"], 1);
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(watch.page_json()["registration"], 1);
    let page = watch.query(SystemTime::now());
    assert_eq!(page["registration"], 2);
    assert_eq!(project(&page, &id)["path"], tree.to_str().unwrap());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_number_is_stated_only_by_snapshots_of_the_location_it_was_registered_in() {
    let root = scratch("locations");
    let (first, second) = (root.join("first"), root.join("second"));
    let dir = repo(&root.join("repo"));
    let registered = registry::register(&second, &dir, AddedVia::App, None).unwrap();
    let id = json!(registered.id);
    let watch = Watch::new(first.clone());
    assert_eq!(watch.add_project(&dir).unwrap()["registration"], 1);
    assert_eq!(watch.add_project(&dir).unwrap()["registration"], 2);

    watch.set_home(second.clone());
    let page = watch.page_json();
    assert_eq!(project(&page, &id)["status"], "ACTIVE");
    assert_eq!(page["registration"], 0);
    assert_eq!(watch.add_project(&dir).unwrap()["registration"], 3);
    assert_eq!(watch.page_json()["registration"], 3);

    watch.set_home(first.clone());
    assert_eq!(watch.page_json()["registration"], 2);

    // The registration reads its registry from a pipe, so the switch happens while it waits there.
    let file = first.join("watch/projects.json");
    let text = fs::read(&file).unwrap();
    fs::remove_file(&file).unwrap();
    assert!(
        Command::new("mkfifo")
            .arg(&file)
            .status()
            .unwrap()
            .success()
    );
    std::thread::scope(|s| {
        let adding = s.spawn(|| watch.add_project(&dir).unwrap());
        let mut pipe = fs::OpenOptions::new().write(true).open(&file).unwrap();
        watch.set_home(second.clone());
        pipe.write_all(&text).unwrap();
        drop(pipe);
        let added = adding.join().unwrap();
        assert_eq!(
            added,
            json!({ "outcome": "REFRESHED", "id": id, "registration": 4 })
        );
    });
    let page = watch.page_json();
    assert_eq!(page["home"], second.to_str().unwrap());
    assert_eq!(page["registration"], 3);
    watch.set_home(first);
    assert_eq!(watch.page_json()["registration"], 4);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn every_observation_has_a_higher_number_than_the_ones_before_whatever_the_clock_says() {
    let root = scratch("observations");
    let dir = repo(&root.join("repo"));
    let watch = Watch::new(root.join("first"));
    let number = || watch.page_json()["observation"].as_u64().unwrap();
    let mut last = number();
    assert_eq!(number(), last, "the same observation");
    let mut later = |step: &str| {
        let now = number();
        assert!(now > last, "{step}: {now} after {last}");
        last = now;
    };
    watch.query(clock() - Duration::from_secs(3600));
    later("query with an earlier clock");
    let id = watch.add_project(&dir).unwrap()["id"].clone();
    later("add");
    watch.disconnect(id.as_str().unwrap()).unwrap();
    later("disconnect");
    watch.set_home(root.join("second"));
    later("switch of the storage location");
    watch.set_home(root.join("first"));
    later("switch back");
    fs::remove_dir_all(root).unwrap();
}

type HideEvent = (&'static str, fn(&mut PopoverState) -> bool);

/// Every input that can hide the popover; the bool says whether it must be hidden.
const HIDE_EVENTS: [HideEvent; 4] = [
    ("focus loss", PopoverState::focus_lost),
    ("Esc", PopoverState::escape_pressed),
    ("close request", PopoverState::close_requested),
    ("tray click", |popover| {
        popover.tray_pressed();
        popover.tray_released()
    }),
];

fn opened() -> Mutex<PopoverState> {
    let mut popover = PopoverState::default();
    popover.shown();
    popover.focus_gained();
    Mutex::new(popover)
}

#[test]
fn nothing_hides_the_popover_during_a_pick_and_every_input_hides_it_otherwise() {
    for (name, event) in HIDE_EVENTS {
        let popover = opened();
        assert!(event(&mut popover.lock().unwrap()), "{name}");
        assert!(!popover.lock().unwrap().visible(), "{name}");

        // The pick starts from the popover this event has hidden; the opener shows it first.
        pick_folder(&popover, |answer| {
            let mut popover = popover.lock().unwrap();
            assert!(popover.picking() && !popover.visible());
            popover.shown();
            for (during, event) in HIDE_EVENTS {
                assert!(!event(&mut popover), "{during}");
                assert!(popover.visible(), "{during}");
            }
            answer.send(None).unwrap();
        })
        .unwrap();
        let mut popover = popover.lock().unwrap();
        assert!(popover.visible() && !popover.picking());

        // Focus losses of the closing picker are ignored until the popover has the focus again.
        assert!(!popover.focus_lost());
        assert!(!popover.focus_lost());
        assert!(popover.visible());
        popover.focus_gained();
        assert!(event(&mut popover), "{name}");
        assert!(!popover.visible(), "{name}");
    }
}

#[test]
fn escape_close_and_tray_click_work_right_after_a_pick_without_a_regained_focus() {
    for (name, event) in &HIDE_EVENTS[1..] {
        let popover = opened();
        pick_folder(&popover, |answer| answer.send(None).unwrap()).unwrap();
        assert!(event(&mut popover.lock().unwrap()), "{name}");
        assert!(!popover.lock().unwrap().visible(), "{name}");
    }
}

#[test]
fn a_tray_click_closes_the_popover_its_press_has_hidden_and_opens_a_hidden_one() {
    let popover = opened();
    let mut popover = popover.lock().unwrap();
    popover.tray_pressed();
    assert!(popover.focus_lost());
    assert!(popover.tray_released());
    assert!(!popover.visible());

    popover.tray_pressed();
    assert!(!popover.tray_released());
}

#[test]
fn a_pick_gives_the_folder_the_cancel_or_the_code_and_ends_on_every_path() {
    let popover = opened();
    let folder = PathBuf::from("/some/folder");
    let picked = pick_folder(&popover, |answer| {
        answer.send(Some(folder.clone().into())).unwrap();
    });
    assert_eq!(picked, Ok(Some(folder)));
    assert!(!popover.lock().unwrap().picking());

    let cancelled = pick_folder(&popover, |answer| answer.send(None).unwrap());
    assert_eq!(cancelled, Ok(None));
    assert!(!popover.lock().unwrap().picking());

    let unanswered = pick_folder(&popover, drop);
    assert_eq!(unanswered, Err("PICKER_OPEN_FAILED".to_string()));
    assert!(!popover.lock().unwrap().picking());

    let panicked = pick_folder(&popover, |_| panic!("the picker could not be opened"));
    assert_eq!(panicked, Err("PICKER_OPEN_FAILED".to_string()));
    let mut popover = popover.lock().unwrap();
    assert!(popover.visible() && !popover.picking());
    // The add command presents the popover after every pick, which reports the focus it has kept.
    popover.focus_gained();
    assert!(popover.focus_lost());
    assert!(!popover.visible());
}

#[test]
fn a_second_add_is_refused_until_the_first_has_returned_however_it_ends() {
    let popover = opened();
    let gate = AddGate::default();
    let opens = Mutex::new(0);
    // The steps of the add command, with the registration given by the case.
    let add = |register: &dyn Fn() -> Result<(), String>| {
        let Some(_adding) = gate.enter() else {
            return Ok(None);
        };
        let picked = pick_folder(&popover, |answer| {
            *opens.lock().unwrap() += 1;
            assert!(gate.enter().is_none(), "a second add entered in the pick");
            answer.send(Some(PathBuf::from("/repo").into())).unwrap();
        })?;
        assert!(!popover.lock().unwrap().picking());
        register().map(|()| picked)
    };
    let unexpected = || -> Result<(), String> { panic!("a refused add registered") };
    let refused = || {
        let before = *opens.lock().unwrap();
        assert_eq!(add(&unexpected), Ok(None));
        assert_eq!(*opens.lock().unwrap(), before);
    };

    let done = add(&|| {
        refused();
        Ok(())
    });
    assert_eq!(done, Ok(Some(PathBuf::from("/repo"))));

    let failed = add(&|| {
        refused();
        Err("PROJECT_SAVE_FAILED".into())
    });
    assert_eq!(failed, Err("PROJECT_SAVE_FAILED".to_string()));

    let panicked = answered(|| {
        add(&|| {
            refused();
            panic!("the registration panicked")
        })
        .map(|_| Value::Null)
    });
    assert_eq!(panicked, Err("PROJECT_ADD_FAILED".to_string()));

    assert!(add(&|| Ok(())).unwrap().is_some());
    assert_eq!(*opens.lock().unwrap(), 4);
}

#[test]
fn the_start_waits_until_the_icon_has_left_its_parking_places() {
    // Frames a new status item had on the reported Mac before it reached x 819.
    let corner = Some((0.0, 1065.0, 38.0, 30.0));
    let edge = Some((1882.0, 0.0, 38.0, 30.0));
    let left = Some((-1512.0, 0.0, 38.0, 33.0));
    let place = Some((819.0, 0.0, 38.0, 30.0));
    let mut polls = Vec::new();
    for frame in [None, edge, corner, None, left, left] {
        polls.push(frame);
        assert!(!icon_settled(&polls), "{polls:?}");
    }
    for _ in 0..4 {
        polls.push(place);
        assert!(!icon_settled(&polls), "{polls:?}");
    }
    polls.push(place);
    assert!(icon_settled(&polls));
    assert!(!icon_settled(&[None; 10]));
}
