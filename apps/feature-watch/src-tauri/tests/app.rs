use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use feature_watch_app::{Notice, Watch, popover_position};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::parse_rfc3339;
use serde_json::{Value, json};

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
    assert_eq!(commands.len(), 7);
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
