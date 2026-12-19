//! Feature Watch menu bar app: tray, popover window, menu, refresh loop, notifications and settings.
//! Every observation comes from feature-watch-core; the app never runs, answers, resumes or stops features.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime};

use feature_watch_core::attention::{AttentionEvent, AttentionTracker};
use feature_watch_core::detail::{LogTail, feature_cost};
use feature_watch_core::home::resolve_home;
use feature_watch_core::observe::{Observer, Snapshot};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::format_local;
use serde_json::{Value, json};
use tauri::image::Image;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter as _, Manager as _, PhysicalPosition, Rect, State, WindowEvent};
use tauri_plugin_dialog::{DialogExt as _, MessageDialogKind};
use tauri_plugin_notification::{NotificationExt as _, PermissionState};

const VISIBLE_INTERVAL: Duration = Duration::from_secs(2);
const HIDDEN_INTERVAL: Duration = Duration::from_secs(10);
const DISCOVERY_INTERVAL: Duration = Duration::from_secs(60);
const POPOVER: &str = "popover";
const TRAY: &str = "feature-watch";
const HOME_SETTINGS: &str = "settings.json";

/// A notification to show: title and body hold only the feature name, project and a fixed phrase.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notice {
    pub title: String,
    pub body: String,
}

struct Inner {
    home: PathBuf,
    observer: Observer,
    snapshot: Option<Snapshot>,
    tracker: AttentionTracker,
    primed: bool,
    notify: bool,
    log: LogTail,
}

impl Inner {
    fn new(home: PathBuf) -> Inner {
        Inner {
            observer: Observer::new(home.clone()),
            home,
            snapshot: None,
            tracker: AttentionTracker::default(),
            primed: false,
            notify: true,
            log: LogTail::default(),
        }
    }

    /// Keys from the WebView are accepted only when the latest snapshot issued them.
    fn issued(&self, key: &str) -> Result<&Snapshot, String> {
        self.snapshot
            .as_ref()
            .filter(|s| s.features.iter().any(|f| f.key == key))
            .ok_or_else(|| format!("unknown feature key {key}"))
    }
}

/// Observation state shared by the refresh thread and the commands. Unknown keys and ids fail
/// before any file is read.
pub struct Watch {
    inner: Mutex<Inner>,
}

fn notice(snapshot: &Snapshot, event: &AttentionEvent) -> Notice {
    let feature = event.feature_id.as_deref().unwrap_or(&event.feature_key);
    let project = snapshot
        .projects
        .iter()
        .find(|p| p.id == event.project_id)
        .and_then(|p| p.path.file_name())
        .map_or_else(
            || event.project_id.clone(),
            |n| n.to_string_lossy().into_owned(),
        );
    let phrase = if event.category == "ERROR" {
        "오류"
    } else {
        "답변 필요"
    };
    Notice {
        title: "Feature Watch".into(),
        body: format!("{feature} ({project}) {phrase}"),
    }
}

impl Watch {
    pub fn new(home: PathBuf) -> Watch {
        Watch {
            inner: Mutex::new(Inner::new(home)),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Switches to another storage location; the next observation reads it and primes again.
    pub fn set_home(&self, home: PathBuf) {
        *self.lock() = Inner::new(home);
    }

    pub fn home(&self) -> PathBuf {
        self.lock().home.clone()
    }

    /// Turns notifications on or off. Turning them on observes at `now` and marks every event
    /// seen so far, under the same lock, so only events after this call are sent.
    pub fn set_notify(&self, on: bool, now: SystemTime) {
        let mut inner = self.lock();
        inner.notify = on;
        if !on {
            return;
        }
        let snapshot = inner.observer.observe(now);
        inner.log.retain(&snapshot);
        inner.tracker.prime(&snapshot);
        inner.primed = true;
        inner.snapshot = Some(snapshot);
    }

    /// Observes at `now` and returns the attention count for the tray.
    pub fn observe(&self, now: SystemTime) -> usize {
        let mut inner = self.lock();
        let snapshot = inner.observer.observe(now);
        inner.log.retain(&snapshot);
        let attention = snapshot
            .features
            .iter()
            .filter(|f| f.state.attention)
            .count();
        inner.snapshot = Some(snapshot);
        attention
    }

    /// Consumes the new attention events of the latest observation. The first call after start only
    /// primes the tracker; later ones turn new events into notices when notifications are on and
    /// the system `permitted` them.
    pub fn notices(&self, permitted: bool) -> Vec<Notice> {
        let mut inner = self.lock();
        let deliver = permitted && inner.notify;
        let Some(snapshot) = inner.snapshot.take() else {
            return Vec::new();
        };
        let events = if inner.primed {
            inner.tracker.new_events(&snapshot)
        } else {
            inner.tracker.prime(&snapshot);
            inner.primed = true;
            Vec::new()
        };
        let notices = if deliver {
            events.iter().map(|e| notice(&snapshot, e)).collect()
        } else {
            Vec::new()
        };
        inner.snapshot = Some(snapshot);
        notices
    }

    pub fn attention_fingerprint(&self) -> u64 {
        self.lock().observer.attention_fingerprint()
    }

    /// The latest snapshot as the DES-011 document; observes once when none exists yet.
    pub fn snapshot_json(&self) -> Value {
        let mut inner = self.lock();
        if inner.snapshot.is_none() {
            let snapshot = inner.observer.observe(SystemTime::now());
            inner.log.retain(&snapshot);
            inner.snapshot = Some(snapshot);
        }
        inner
            .snapshot
            .as_ref()
            .map_or(Value::Null, Snapshot::to_json)
    }

    /// Cost and last good observation time of the feature whose detail is open.
    pub fn detail(&self, key: &str) -> Result<Value, String> {
        let inner = self.lock();
        let snapshot = inner.issued(key)?;
        let last_good_at = snapshot
            .features
            .iter()
            .find(|f| f.key == key)
            .and_then(|f| f.last_good_at)
            .map(format_local);
        Ok(json!({ "key": key, "cost": feature_cost(snapshot, key), "last_good_at": last_good_at }))
    }

    /// Recent live.log text of the feature whose detail is open; null when there is no log.
    pub fn log(&self, key: &str) -> Result<Value, String> {
        let mut inner = self.lock();
        inner.issued(key)?;
        let Inner { snapshot, log, .. } = &mut *inner;
        let chunk = snapshot.as_ref().and_then(|s| log.read(s, key));
        Ok(chunk.map_or(Value::Null, |c| json!({ "text": c.text, "reset": c.reset })))
    }

    /// Registered projects of the latest snapshot.
    pub fn projects(&self) -> Value {
        self.snapshot_json()
            .get("projects")
            .cloned()
            .unwrap_or(Value::Null)
    }

    /// Registers the repository holding a folder the user picked in the native dialog.
    pub fn add_project(&self, folder: &Path) -> Result<Value, String> {
        let home = self.lock().home.clone();
        let outcome = registry::register(&home, folder, AddedVia::App, None)?;
        Ok(json!({ "outcome": outcome.as_str() }))
    }

    /// Disconnects a project id the latest snapshot issued.
    pub fn disconnect(&self, id: &str) -> Result<(), String> {
        let home = {
            let inner = self.lock();
            let issued = inner
                .snapshot
                .as_ref()
                .is_some_and(|s| s.projects.iter().any(|p| p.id == id));
            if !issued {
                return Err(format!("unknown project id {id}"));
            }
            inner.home.clone()
        };
        registry::disconnect(&home, id)
    }
}

/// Top-left corner of a `window` sized popover centred below the tray `icon` and clamped into `area`.
/// Rectangles are (x, y, width, height) in physical pixels.
pub fn popover_position(
    icon: (f64, f64, f64, f64),
    window: (f64, f64),
    area: (f64, f64, f64, f64),
) -> (i32, i32) {
    let (ix, iy, iw, ih) = icon;
    let (ww, wh) = window;
    let (ax, ay, aw, ah) = area;
    let x = (ix + iw / 2.0 - ww / 2.0).min(ax + aw - ww).max(ax);
    let y = (iy + ih).min(ay + ah - wh).max(ay);
    (x.round() as i32, y.round() as i32)
}

struct AppState {
    watch: Watch,
    visible: AtomicBool,
    wake: Mutex<Sender<()>>,
    /// Whether the popover was visible when the current tray click went down, before focus loss hid it.
    visible_at_press: AtomicBool,
    config_dir: PathBuf,
}

impl AppState {
    fn wake(&self) {
        let _ = self.wake.lock().unwrap_or_else(|e| e.into_inner()).send(());
    }
}

fn read_setting(path: &Path, name: &str) -> Option<Value> {
    let value: Value = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    value.get(name).cloned()
}

fn write_setting(dir: &Path, file: &str, value: &Value) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    registry::publish(dir, file, value.to_string().as_bytes())
}

fn tell(app: &AppHandle, message: String) {
    app.dialog()
        .message(message)
        .title("Feature Watch")
        .kind(MessageDialogKind::Error)
        .show(|_| {});
}

fn hide(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(POPOVER) {
        let _ = window.hide();
    }
    let state = app.state::<Arc<AppState>>();
    state.visible.store(false, Ordering::SeqCst);
}

fn show(app: &AppHandle, rect: Option<Rect>) {
    let Some(window) = app.get_webview_window(POPOVER) else {
        return;
    };
    let rect = rect.or_else(|| app.tray_by_id(TRAY).and_then(|t| t.rect().ok().flatten()));
    if let (Some(rect), Ok(scale), Ok(size)) = (rect, window.scale_factor(), window.outer_size()) {
        let pos = rect.position.to_physical::<f64>(scale);
        let dim = rect.size.to_physical::<f64>(scale);
        if let Ok(Some(monitor)) =
            app.monitor_from_point(pos.x + dim.width / 2.0, pos.y + dim.height / 2.0)
        {
            let area = monitor.work_area();
            let (x, y) = popover_position(
                (pos.x, pos.y, dim.width, dim.height),
                (f64::from(size.width), f64::from(size.height)),
                (
                    f64::from(area.position.x),
                    f64::from(area.position.y),
                    f64::from(area.size.width),
                    f64::from(area.size.height),
                ),
            );
            let _ = window.set_position(PhysicalPosition::new(x, y));
        }
    }
    let _ = window.show();
    let _ = window.set_focus();
    let state = app.state::<Arc<AppState>>();
    state.visible.store(true, Ordering::SeqCst);
    state.wake();
}

fn press(app: &AppHandle) {
    let state = app.state::<Arc<AppState>>();
    let visible = state.visible.load(Ordering::SeqCst);
    state.visible_at_press.store(visible, Ordering::SeqCst);
}

/// A click that went down on a visible popover closes it even when focus loss hid it first; a click
/// on a hidden popover opens it.
fn toggle(app: &AppHandle, rect: Rect) {
    let state = app.state::<Arc<AppState>>();
    if state.visible_at_press.swap(false, Ordering::SeqCst) {
        hide(app);
        return;
    }
    show(app, Some(rect));
}

/// Observes every 2 seconds while visible; while hidden checks the attention fingerprint every 10
/// seconds and observes only when it changed or discovery is due.
fn refresh_loop(app: AppHandle, state: Arc<AppState>, wake: Receiver<()>) {
    let mut observed_at: Option<SystemTime> = None;
    let mut fingerprint: Option<u64> = None;
    let mut woke = true;
    loop {
        let now = SystemTime::now();
        let discovery_due = observed_at.is_none_or(|at| {
            now.duration_since(at)
                .map_or(true, |since| since >= DISCOVERY_INTERVAL)
        });
        let changed = fingerprint != Some(state.watch.attention_fingerprint());
        if state.visible.load(Ordering::SeqCst) || woke || discovery_due || changed {
            let permitted = matches!(
                app.notification().permission_state(),
                Ok(PermissionState::Granted)
            );
            let attention = state.watch.observe(now);
            observed_at = Some(now);
            fingerprint = Some(state.watch.attention_fingerprint());
            if let Some(tray) = app.tray_by_id(TRAY) {
                let title = (attention > 0).then(|| attention.to_string());
                let _ = tray.set_title(title);
            }
            for notice in state.watch.notices(permitted) {
                let _ = app
                    .notification()
                    .builder()
                    .title(notice.title)
                    .body(notice.body)
                    .show();
            }
            if state.visible.load(Ordering::SeqCst) {
                let _ = app.emit_to(POPOVER, "snapshot", state.watch.snapshot_json());
            }
        }
        let interval = if state.visible.load(Ordering::SeqCst) {
            VISIBLE_INTERVAL
        } else {
            HIDDEN_INTERVAL
        };
        woke = match wake.recv_timeout(interval) {
            Ok(()) => true,
            Err(RecvTimeoutError::Timeout) => false,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        while wake.try_recv().is_ok() {}
    }
}

#[tauri::command]
fn get_snapshot(state: State<'_, Arc<AppState>>) -> Value {
    state.watch.snapshot_json()
}

#[tauri::command]
fn get_detail(state: State<'_, Arc<AppState>>, key: String) -> Result<Value, String> {
    state.watch.detail(&key)
}

#[tauri::command]
fn read_log(state: State<'_, Arc<AppState>>, key: String) -> Result<Value, String> {
    state.watch.log(&key)
}

#[tauri::command]
fn list_projects(state: State<'_, Arc<AppState>>) -> Value {
    state.watch.projects()
}

#[tauri::command]
async fn add_project(app: AppHandle, state: State<'_, Arc<AppState>>) -> Result<Value, String> {
    let Some(picked) = app.dialog().file().blocking_pick_folder() else {
        return Ok(Value::Null);
    };
    let folder = picked.into_path().map_err(|e| e.to_string())?;
    let added = state.watch.add_project(&folder)?;
    state.wake();
    Ok(added)
}

#[tauri::command]
fn disconnect_project(state: State<'_, Arc<AppState>>, id: String) -> Result<(), String> {
    state.watch.disconnect(&id)?;
    state.wake();
    Ok(())
}

#[tauri::command]
fn hide_popover(app: AppHandle) {
    hide(&app);
}

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            show(app, None);
        }))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            get_detail,
            read_log,
            list_projects,
            add_project,
            disconnect_project,
            hide_popover
        ])
        .on_window_event(|window, event| match event {
            WindowEvent::Focused(false) => hide(window.app_handle()),
            WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                hide(window.app_handle());
            }
            _ => {}
        })
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);
            let config_dir = app.path().app_config_dir()?;
            let home = read_setting(&config_dir.join(HOME_SETTINGS), "home")
                .and_then(|v| v.as_str().map(PathBuf::from))
                .unwrap_or_else(resolve_home);
            let notify = registry::notifications(&home);
            let (sender, receiver) = mpsc::channel();
            let watch = Watch::new(home);
            watch.set_notify(notify, SystemTime::now());
            let state = Arc::new(AppState {
                watch,
                visible: AtomicBool::new(false),
                wake: Mutex::new(sender),
                visible_at_press: AtomicBool::new(false),
                config_dir,
            });
            app.manage(state.clone());

            let notify_item =
                CheckMenuItem::with_id(app, "notify", "알림 받기", true, notify, None::<&str>)?;
            let home_item = MenuItem::with_id(app, "home", "저장 위치 지정…", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "종료", true, None::<&str>)?;
            let separator = PredefinedMenuItem::separator(app)?;
            let menu = Menu::with_items(app, &[&notify_item, &home_item, &separator, &quit_item])?;
            let checkbox = notify_item.clone();
            TrayIconBuilder::with_id(TRAY)
                .icon_templated(Image::from_bytes(include_bytes!("../icons/tray-icon.png"))?)
                .tooltip("Feature Watch")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(move |app, event| {
                    let state = app.state::<Arc<AppState>>().inner().clone();
                    match event.id().as_ref() {
                        "notify" => {
                            let on = checkbox.is_checked().unwrap_or(false);
                            if let Err(e) = registry::set_notifications(&state.watch.home(), on) {
                                let _ = checkbox.set_checked(!on);
                                tell(app, format!("알림 설정을 저장하지 못했어요. 이전 설정을 유지합니다.\n{e}"));
                                return;
                            }
                            state.watch.set_notify(on, SystemTime::now());
                        }
                        "home" => {
                            let checkbox = checkbox.clone();
                            let app = app.clone();
                            app.clone().dialog().file().pick_folder(move |picked| {
                                if let Some(Ok(folder)) = picked.map(|p| p.into_path()) {
                                    let setting = json!({ "home": folder.to_string_lossy() });
                                    if let Err(e) =
                                        write_setting(&state.config_dir, HOME_SETTINGS, &setting)
                                    {
                                        tell(&app, format!("저장 위치를 저장하지 못했어요. 이전 위치를 계속 봅니다.\n{e}"));
                                        return;
                                    }
                                    let on = registry::notifications(&folder);
                                    let _ = checkbox.set_checked(on);
                                    state.watch.set_home(folder);
                                    state.watch.set_notify(on, SystemTime::now());
                                    state.wake();
                                }
                            });
                        }
                        "quit" => app.exit(0),
                        _ => {}
                    }
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state,
                        rect,
                        ..
                    } = event
                    {
                        match button_state {
                            MouseButtonState::Down => press(tray.app_handle()),
                            MouseButtonState::Up => toggle(tray.app_handle(), rect),
                        }
                    }
                })
                .build(app)?;

            let handle = app.handle().clone();
            std::thread::spawn(move || refresh_loop(handle, state, receiver));
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("Feature Watch could not start");
}
