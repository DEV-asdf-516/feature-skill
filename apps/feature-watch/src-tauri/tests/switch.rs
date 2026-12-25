mod support;

use std::fs;
use std::future::{pending, ready};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use feature_watch_app::mobile::hub::Hub;
use feature_watch_app::mobile::settings::{DEFAULT_PORT, Settings, StartError, identity, load};
use feature_watch_app::mobile::{Limits, Switch};
use feature_watch_app::watch::Watch;
use serde_json::{Value, json};
use support::{HOST, LOGIN, fixture, free_port, owner_get, owner_stream, tailscale_status};
use tauri::async_runtime::{block_on, spawn};
use tokio::sync::oneshot;

struct App {
    root: PathBuf,
    config: PathBuf,
    watch: Arc<Watch>,
    hub: Arc<Hub>,
    switch: Arc<Switch>,
}

impl App {
    fn new(name: &str) -> App {
        let (root, home, _) = fixture(name);
        let watch = Arc::new(Watch::new(home));
        let hub = Hub::new(watch.clone(), || {}, Limits::default());
        let config = root.join("config");
        let switch = Arc::new(Switch::new(config.clone(), hub.clone()));
        let app = App {
            root,
            config,
            watch,
            hub,
            switch,
        };
        app.observe();
        app
    }

    fn observe(&self) {
        let now = SystemTime::now();
        self.watch.observe(now);
        self.hub.publish(now);
        assert_eq!(self.watch.latest().unwrap().observed_at, now);
    }

    fn write(&self, text: &str) {
        fs::create_dir_all(&self.config).unwrap();
        fs::write(self.config.join("mobile.json"), text).unwrap();
    }

    /// Content of mobile.json; None without a file.
    fn stored(&self) -> Option<String> {
        fs::read_to_string(self.config.join("mobile.json")).ok()
    }

    fn is_on(&self) -> bool {
        block_on(self.switch.is_on())
    }

    fn turn_on(&self) -> Result<(), StartError> {
        block_on(self.switch.turn_on(ready(Ok(running()))))
    }

    /// A change that failed: off, the file as before, no port open, and observations go on.
    fn assert_untouched(&self, before: Option<String>, port: u16) {
        assert!(!self.is_on());
        assert_eq!(self.stored(), before);
        assert_closed(port);
        self.observe();
    }
}

fn running() -> Vec<u8> {
    tailscale_status("Running", json!({}))
        .to_string()
        .into_bytes()
}

fn settings(enabled: bool, port: u16) -> Settings {
    Settings {
        enabled,
        port,
        host: HOST.into(),
        login: LOGIN.into(),
    }
}

/// The settings of an earlier login on another Mac name.
fn earlier(enabled: bool, port: u16) -> String {
    json!({ "enabled": enabled, "port": port, "host": "old.ts.net", "login": "old@example.com" })
        .to_string()
}

fn assert_closed(port: u16) {
    assert!(TcpStream::connect(("127.0.0.1", port)).is_err());
}

#[test]
fn the_identity_is_taken_only_from_a_running_and_complete_status() {
    let read = |status: Value| identity(status.to_string().as_bytes());
    assert_eq!(
        read(tailscale_status("Running", json!({}))),
        Ok((HOST.to_string(), LOGIN.to_string()))
    );
    for state in ["Stopped", "NeedsLogin", "Starting"] {
        assert_eq!(
            read(tailscale_status(state, json!({}))),
            Err(StartError::TailscaleNotRunning)
        );
    }
    for name in [json!(""), json!("."), Value::Null] {
        assert_eq!(
            read(tailscale_status("Running", json!({ "DNSName": name }))),
            Err(StartError::NoDnsName)
        );
    }
    // A user that is not listed and one without a login.
    for user in [json!(1), json!(88), Value::Null] {
        assert_eq!(
            read(tailscale_status("Running", json!({ "UserID": user }))),
            Err(StartError::NoLogin)
        );
    }
    for text in ["", "{", "failed to connect to local Tailscale service"] {
        assert_eq!(
            identity(text.as_bytes()),
            Err(StartError::TailscaleNotRunning)
        );
    }
}

#[test]
fn each_reason_has_its_own_code_in_its_message() {
    let reasons = [
        (StartError::TailscaleMissing, "TAILSCALE_MISSING"),
        (StartError::TailscaleNotRunning, "TAILSCALE_NOT_RUNNING"),
        (StartError::TailscaleTooSlow, "TAILSCALE_TOO_SLOW"),
        (StartError::NoDnsName, "TAILSCALE_NO_DNS_NAME"),
        (StartError::NoLogin, "TAILSCALE_NO_LOGIN"),
        (StartError::PortUnavailable(47615), "PORT_UNAVAILABLE"),
        (StartError::SettingsUnreadable, "SETTINGS_UNREADABLE"),
        (
            StartError::SettingsNotSaved("cause".into()),
            "SETTINGS_NOT_SAVED",
        ),
    ];
    let document = include_str!("../../../../docs/feature-watch.md");
    for (reason, code) in reasons {
        assert_eq!(reason.code(), code);
        assert!(reason.to_string().starts_with(&format!("[{code}] ")));
        assert!(document.contains(&format!("| `{code}` |")), "{code}");
    }
}

#[test]
fn settings_are_complete_or_refused() {
    let app = App::new("switch-settings");
    assert_eq!(load(&app.config), Ok(None));
    for (enabled, port) in [(true, 47615), (false, 50000)] {
        let settings = settings(enabled, port);
        settings.store(&app.config).unwrap();
        assert_eq!(load(&app.config), Ok(Some(settings)));
    }
    let complete = json!({ "enabled": true, "port": 47615, "host": HOST, "login": LOGIN });
    let mut broken = vec!["".to_string(), "{".into(), "[]".into(), "null".into()];
    for name in ["enabled", "port", "host", "login"] {
        let mut incomplete = complete.clone();
        incomplete.as_object_mut().unwrap().remove(name);
        broken.push(incomplete.to_string());
    }
    for (name, value) in [
        ("enabled", json!("yes")),
        ("port", json!(0)),
        ("port", json!(65536)),
        ("port", json!("47615")),
        ("host", json!("")),
        ("login", json!("")),
    ] {
        let mut invalid = complete.clone();
        invalid[name] = value;
        broken.push(invalid.to_string());
    }
    for text in broken {
        app.write(&text);
        assert_eq!(
            load(&app.config),
            Err(StartError::SettingsUnreadable),
            "{text}"
        );
        assert_eq!(
            block_on(app.switch.resume()),
            Err(StartError::SettingsUnreadable)
        );
        assert_eq!(app.turn_on(), Err(StartError::SettingsUnreadable));
        app.assert_untouched(Some(text), free_port());
    }
    fs::remove_dir_all(&app.root).unwrap();
}

#[test]
fn without_a_file_the_default_port_is_used() {
    let app = App::new("switch-default");
    assert_eq!(block_on(app.switch.resume()), Ok(false));
    assert_eq!(block_on(app.switch.turn_off()), Ok(()));
    assert_eq!(app.stored(), None);
    match app.turn_on() {
        Ok(()) => {
            assert_eq!(load(&app.config), Ok(Some(settings(true, DEFAULT_PORT))));
            block_on(app.switch.turn_off()).unwrap();
        }
        // The installed app may serve on this Mac.
        Err(e) => {
            assert_eq!(e, StartError::PortUnavailable(DEFAULT_PORT));
            assert_eq!(app.stored(), None);
        }
    }
    fs::remove_dir_all(&app.root).unwrap();
}

#[test]
fn the_switch_serves_the_owner_and_survives_a_restart() {
    let app = App::new("switch-on");
    let port = free_port();
    app.write(&earlier(false, port));
    assert_eq!(block_on(app.switch.resume()), Ok(false));
    assert_closed(port);

    for _ in 0..3 {
        assert_eq!(app.turn_on(), Ok(()));
        assert!(app.is_on());
        assert_eq!(load(&app.config), Ok(Some(settings(true, port))));
        assert_eq!(owner_get(port, "/api/snapshot").status, 200);
        let mut stream = owner_stream(port);
        assert_eq!(stream.event().unwrap().0, "list");

        assert_eq!(block_on(app.switch.turn_off()), Ok(()));
        assert!(!app.is_on());
        assert!(stream.event().is_none());
        assert_closed(port);
        assert_eq!(load(&app.config), Ok(Some(settings(false, port))));
        app.observe();
    }

    app.turn_on().unwrap();
    // Already on: nothing is asked again.
    let unasked = async { panic!("status read again") };
    assert_eq!(block_on(app.switch.turn_on(unasked)), Ok(()));
    let before = app.stored();
    let next_start = Switch::new(app.config.clone(), app.hub.clone());
    // The port is still taken by the first one, as by another program.
    assert_eq!(
        block_on(next_start.resume()),
        Err(StartError::PortUnavailable(port))
    );
    assert!(!block_on(next_start.is_on()));
    assert_eq!(app.stored(), before);
    app.observe();

    block_on(app.switch.turn_off()).unwrap();
    settings(true, port).store(&app.config).unwrap();
    assert_eq!(block_on(next_start.resume()), Ok(true));
    assert_eq!(owner_get(port, "/api/snapshot").status, 200);
    assert_eq!(app.stored(), before);
    block_on(next_start.turn_off()).unwrap();
    assert_closed(port);
    fs::remove_dir_all(&app.root).unwrap();
}

#[test]
fn a_failed_start_changes_nothing() {
    let app = App::new("switch-failed");
    let port = free_port();
    app.write(&earlier(false, port));
    let before = app.stored();
    let refused = [
        Err(StartError::TailscaleMissing),
        Err(StartError::TailscaleTooSlow),
        Ok(tailscale_status("Stopped", json!({}))),
        Ok(tailscale_status("Running", json!({ "DNSName": "" }))),
        Ok(tailscale_status("Running", json!({ "UserID": 88 }))),
    ];
    let reasons = [
        StartError::TailscaleMissing,
        StartError::TailscaleTooSlow,
        StartError::TailscaleNotRunning,
        StartError::NoDnsName,
        StartError::NoLogin,
    ];
    for (status, reason) in refused.into_iter().zip(reasons) {
        let status = ready(status.map(|s| s.to_string().into_bytes()));
        assert_eq!(block_on(app.switch.turn_on(status)), Err(reason));
        app.assert_untouched(before.clone(), port);
    }

    let taken = TcpListener::bind(("127.0.0.1", port)).unwrap();
    assert_eq!(app.turn_on(), Err(StartError::PortUnavailable(port)));
    assert!(!app.is_on());
    assert_eq!(app.stored(), before);
    app.observe();
    drop(taken);

    let writable = |mode| fs::set_permissions(&app.config, fs::Permissions::from_mode(mode));
    writable(0o500).unwrap();
    let failed = app.turn_on();
    assert!(
        matches!(failed, Err(StartError::SettingsNotSaved(_))),
        "{failed:?}"
    );
    app.assert_untouched(before, port);
    writable(0o700).unwrap();

    // Switching off closes the port even when it cannot be stored.
    app.turn_on().unwrap();
    let on = app.stored();
    writable(0o500).unwrap();
    let failed = block_on(app.switch.turn_off());
    assert!(
        matches!(failed, Err(StartError::SettingsNotSaved(_))),
        "{failed:?}"
    );
    app.assert_untouched(on, port);
    writable(0o700).unwrap();
    fs::remove_dir_all(&app.root).unwrap();
}

#[test]
fn changes_run_one_after_another() {
    let app = App::new("switch-order");
    let port = free_port();
    app.write(&earlier(false, port));
    let before = app.stored();
    let (asked, was_asked) = oneshot::channel();
    let (answer, answered) = oneshot::channel();
    let switch = app.switch.clone();
    let on = spawn(async move {
        let status = async {
            asked.send(()).unwrap();
            Ok(answered.await.unwrap())
        };
        switch.turn_on(status).await
    });
    block_on(was_asked).unwrap();
    let switch = app.switch.clone();
    let off = spawn(async move { switch.turn_off().await });
    std::thread::sleep(Duration::from_millis(100));
    // The second change waits, so nothing has been stored.
    assert_eq!(app.stored(), before);
    answer.send(running()).unwrap();
    assert_eq!(block_on(on).unwrap(), Ok(()));
    assert_eq!(block_on(off).unwrap(), Ok(()));
    assert!(!app.is_on());
    assert_closed(port);
    assert_eq!(load(&app.config), Ok(Some(settings(false, port))));

    // Observations do not wait for a status that never comes.
    let switch = app.switch.clone();
    let stuck = spawn(async move { switch.turn_on(pending()).await });
    app.observe();
    stuck.abort();
    fs::remove_dir_all(&app.root).unwrap();
}

#[test]
fn a_storage_location_change_ends_the_streams_and_keeps_the_server() {
    let app = App::new("switch-home");
    let (other_root, other_home, _) = fixture("switch-other-home");
    let port = free_port();
    app.write(&earlier(false, port));
    app.turn_on().unwrap();
    let mut old = owner_stream(port);
    let (_, first) = old.event().unwrap();

    app.watch.set_home(other_home);
    app.hub.close_all();
    assert!(old.event().is_none());
    assert!(app.is_on());
    app.observe();
    let (_, next) = owner_stream(port).event().unwrap();
    assert_ne!(
        next["list"]["features"][0]["key"],
        first["list"]["features"][0]["key"]
    );
    block_on(app.switch.turn_off()).unwrap();
    fs::remove_dir_all(&app.root).unwrap();
    fs::remove_dir_all(other_root).unwrap();
}
