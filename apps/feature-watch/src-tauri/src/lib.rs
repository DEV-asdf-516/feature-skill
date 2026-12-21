//! Feature Watch menu bar app: tray, popover window, menu, refresh loop, notifications and settings.
//! Every observation comes from feature-watch-core; the app never runs, answers, resumes or stops features.

pub mod mobile;

use std::collections::HashMap;
use std::fs;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime};

use feature_watch_core::attention::{AttentionEvent, AttentionTracker};
use feature_watch_core::detail::{LogTail, feature_cost};
use feature_watch_core::home::resolve_home;
use feature_watch_core::observe::{Observer, Snapshot};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::format_local;
use objc2::MainThreadMarker;
use objc2_app_kit::NSScreen;
use serde_json::{Value, json};
use tauri::image::Image;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{
    AppHandle, Emitter as _, LogicalPosition, Manager as _, State, WebviewWindow, WindowEvent, Wry,
};
use tauri_plugin_dialog::{DialogExt as _, FilePath, MessageDialogKind};
use tauri_plugin_notification::{NotificationExt as _, PermissionState};

use crate::mobile::hub::Hub;
use crate::mobile::settings::{StartError, read_status};
use crate::mobile::{Limits, Switch};

const VISIBLE_INTERVAL: Duration = Duration::from_secs(2);
const HIDDEN_INTERVAL: Duration = Duration::from_secs(10);
const DISCOVERY_INTERVAL: Duration = Duration::from_secs(60);
/// How long the opening at start waits for the menu bar to place the icon.
const PLACEMENT_WAIT: Duration = Duration::from_secs(3);
const PLACEMENT_POLL: Duration = Duration::from_millis(50);
const PLACEMENT_SAME_POLLS: usize = 5;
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
    tracker: AttentionTracker,
    primed: bool,
    notify: bool,
    log: LogTail,
    /// Observations of this run; outlasts a switch of the storage location.
    observations: u64,
    /// Number of the latest registration the current observation state has read; 0 before any.
    registration: u64,
    /// Successful registrations of this run; outlasts a switch of the storage location.
    registered: u64,
    /// Number of the latest registration written to each storage location; outlasts a switch too.
    latest: HashMap<PathBuf, u64>,
}

impl Inner {
    fn new(home: PathBuf) -> Inner {
        Inner {
            observer: Observer::new(home.clone()),
            home,
            tracker: AttentionTracker::default(),
            primed: false,
            notify: true,
            log: LogTail::default(),
            observations: 0,
            registration: 0,
            registered: 0,
            latest: HashMap::new(),
        }
    }

    fn observe(&mut self, now: SystemTime) -> Snapshot {
        let snapshot = self.observer.observe(now);
        self.observations += 1;
        self.log.retain(&snapshot);
        if self.observer.registry_read() {
            let latest = self.latest.get(&self.home);
            self.registration = latest.copied().unwrap_or(0);
        }
        snapshot
    }
}

/// A finished observation with its number in the order of this run.
#[derive(Clone)]
pub struct Observed {
    pub number: u64,
    pub snapshot: Arc<Snapshot>,
}

/// Observation state shared by the refresh thread and the commands. Unknown keys and ids fail
/// before any file is read.
pub struct Watch {
    /// Held while an observation reads files and runs git.
    inner: Mutex<Inner>,
    /// The latest finished observation. Written with `inner` held and locked only for an instant, so
    /// that a reader never waits for an observation.
    latest: Mutex<Option<Observed>>,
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
    let phrase = match event.category {
        "ERROR" => "오류",
        "USER_QUESTION" => "새 질문 · 답변 필요",
        _ => "답변 필요",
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
            latest: Mutex::default(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn shown(&self) -> MutexGuard<'_, Option<Observed>> {
        self.latest.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Observes at `now` and makes the result the latest one.
    fn renew(&self, inner: &mut Inner, now: SystemTime) -> Arc<Snapshot> {
        let snapshot = Arc::new(inner.observe(now));
        *self.shown() = Some(Observed {
            number: inner.observations,
            snapshot: snapshot.clone(),
        });
        snapshot
    }

    /// The latest snapshot as the CLI document; observes once when none exists yet.
    fn document(&self, inner: &mut Inner) -> Value {
        let snapshot = self.latest();
        let snapshot = snapshot.unwrap_or_else(|| self.renew(inner, SystemTime::now()));
        snapshot.to_json()
    }

    /// Keys from the WebView are accepted only when the latest snapshot issued them.
    fn issued(&self, key: &str) -> Result<Arc<Snapshot>, String> {
        self.latest()
            .filter(|s| s.features.iter().any(|f| f.key == key))
            .ok_or_else(|| format!("unknown feature key {key}"))
    }

    /// Switches to another storage location; the next observation reads it and primes again.
    pub fn set_home(&self, home: PathBuf) {
        let mut inner = self.lock();
        let observations = inner.observations;
        let registered = inner.registered;
        let latest = std::mem::take(&mut inner.latest);
        *inner = Inner {
            observations,
            registered,
            latest,
            ..Inner::new(home)
        };
        *self.shown() = None;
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
        let snapshot = self.renew(&mut inner, now);
        inner.tracker.prime(&snapshot);
        inner.primed = true;
    }

    /// Observes at `now` and returns the attention count for the tray.
    pub fn observe(&self, now: SystemTime) -> usize {
        let snapshot = self.renew(&mut self.lock(), now);
        let attention = snapshot.features.iter().filter(|f| f.state.attention);
        attention.count()
    }

    /// The latest finished observation. Never observes and never waits for one.
    pub fn latest_observed(&self) -> Option<Observed> {
        self.shown().clone()
    }

    /// The snapshot of `latest_observed`.
    pub fn latest(&self) -> Option<Arc<Snapshot>> {
        self.latest_observed().map(|observed| observed.snapshot)
    }

    /// Consumes the new attention events of the latest observation. The first call after start only
    /// primes the tracker; later ones turn new events into notices when notifications are on and
    /// the system `permitted` them.
    pub fn notices(&self, permitted: bool) -> Vec<Notice> {
        let mut inner = self.lock();
        let deliver = permitted && inner.notify;
        let Some(snapshot) = self.latest() else {
            return Vec::new();
        };
        let events = if inner.primed {
            inner.tracker.new_events(&snapshot)
        } else {
            inner.tracker.prime(&snapshot);
            inner.primed = true;
            Vec::new()
        };
        if !deliver {
            return Vec::new();
        }
        events.iter().map(|e| notice(&snapshot, e)).collect()
    }

    pub fn attention_fingerprint(&self) -> u64 {
        self.lock().observer.attention_fingerprint()
    }

    /// The latest snapshot as the DES-011 document; observes once when none exists yet.
    pub fn snapshot_json(&self) -> Value {
        self.document(&mut self.lock())
    }

    /// snapshot_json plus `observation`, its number in the order of this run, and `registration`, the
    /// number of the latest registration it has read.
    pub fn page_json(&self) -> Value {
        let mut inner = self.lock();
        let mut page = self.document(&mut inner);
        page["observation"] = json!(inner.observations);
        page["registration"] = json!(inner.registration);
        page
    }

    /// Observes at `now` and returns the page document, so a repeated query does not depend on the
    /// refresh loop.
    pub fn query(&self, now: SystemTime) -> Value {
        self.observe(now);
        self.page_json()
    }

    /// Cost and last good observation time of the feature whose detail is open.
    pub fn detail(&self, key: &str) -> Result<Value, String> {
        let snapshot = self.issued(key)?;
        let last_good_at = snapshot
            .features
            .iter()
            .find(|f| f.key == key)
            .and_then(|f| f.last_good_at)
            .map(format_local);
        Ok(
            json!({ "key": key, "cost": feature_cost(&snapshot, key), "last_good_at": last_good_at }),
        )
    }

    /// Recent live.log text of the feature whose detail is open; null when there is no log.
    pub fn log(&self, key: &str) -> Result<Value, String> {
        let mut inner = self.lock();
        let snapshot = self.issued(key)?;
        let chunk = inner.log.read(&snapshot, key);
        Ok(chunk.map_or(Value::Null, |c| json!({ "text": c.text, "reset": c.reset })))
    }

    /// Registers the repository holding a folder the user picked in the native dialog and observes
    /// it. The number stays with the location written to, even when set_home ran in between.
    pub fn add_project(&self, folder: &Path) -> Result<Value, String> {
        let home = self.lock().home.clone();
        let registered = registry::register(&home, folder, AddedVia::App, None)
            .map_err(|e| e.code().to_string())?;
        let mut inner = self.lock();
        inner.registered += 1;
        let registration = inner.registered;
        inner.latest.insert(home, registration);
        self.renew(&mut inner, SystemTime::now());
        Ok(json!({
            "outcome": registered.outcome.as_str(),
            "id": registered.id,
            "registration": registration,
        }))
    }

    /// Disconnects a project id the latest snapshot issued and observes the result.
    pub fn disconnect(&self, id: &str) -> Result<(), String> {
        let home = {
            let inner = self.lock();
            let issued = self
                .latest()
                .is_some_and(|s| s.projects.iter().any(|p| p.id == id));
            if !issued {
                return Err(format!("unknown project id {id}"));
            }
            inner.home.clone()
        };
        registry::disconnect(&home, id)?;
        self.renew(&mut self.lock(), SystemTime::now());
        Ok(())
    }
}

/// Top-left corner of a `window` sized popover centred below the tray `icon` and clamped into `area`.
/// Rectangles are (x, y, width, height) in desktop points from the top left.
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

/// (x, y, width, height) in desktop points.
type Frame = (f64, f64, f64, f64);

/// AppKit measures y from the bottom of the primary display; the window position from its top.
fn from_top_left((x, y, width, height): Frame, primary_height: f64) -> Frame {
    (x, primary_height - (y + height), width, height)
}

/// Frame of the status item and work area of its display from the top left, given the AppKit frames
/// of the item, its screen and the visible part of that screen. None when the icon is not placed yet:
/// it has no height or lies outside the screen.
pub fn icon_spot(
    icon: Frame,
    screen: Frame,
    visible: Frame,
    primary_height: f64,
) -> Option<(Frame, Frame)> {
    let (x, y, width, height) = icon;
    let (sx, sy, sw, sh) = screen;
    let on_screen = x < sx + sw && x + width > sx && y < sy + sh && y + height > sy;
    if height <= 0.0 || !on_screen {
        return None;
    }
    Some((
        from_top_left(icon, primary_height),
        from_top_left(visible, primary_height),
    ))
}

/// Whether the popover is shown and whether an event may hide it. A method that returns true has
/// recorded the popover as hidden and its caller must hide the window.
#[derive(Default)]
pub struct PopoverState {
    visible: bool,
    ever_shown: bool,
    picking: bool,
    /// The folder picker has closed and the popover has not gained the focus since.
    awaiting_focus: bool,
    /// Whether the popover was visible when the current tray click went down, before focus loss hid it.
    visible_at_press: bool,
}

impl PopoverState {
    pub fn visible(&self) -> bool {
        self.visible
    }

    pub fn ever_shown(&self) -> bool {
        self.ever_shown
    }

    pub fn picking(&self) -> bool {
        self.picking
    }

    pub fn shown(&mut self) {
        self.visible = true;
        self.ever_shown = true;
    }

    pub fn focus_gained(&mut self) {
        self.awaiting_focus = false;
    }

    pub fn focus_lost(&mut self) -> bool {
        !self.awaiting_focus && self.leave()
    }

    pub fn escape_pressed(&mut self) -> bool {
        self.leave()
    }

    pub fn close_requested(&mut self) -> bool {
        self.leave()
    }

    pub fn tray_pressed(&mut self) {
        self.visible_at_press = self.visible;
    }

    /// A click that went down on a visible popover closes it even when focus loss hid it first.
    pub fn tray_released(&mut self) -> bool {
        std::mem::take(&mut self.visible_at_press) && self.leave()
    }

    fn begin_pick(&mut self) {
        self.picking = true;
    }

    fn end_pick(&mut self) {
        self.picking = false;
        self.awaiting_focus = true;
    }

    fn leave(&mut self) -> bool {
        if self.picking {
            return false;
        }
        self.visible = false;
        true
    }
}

fn lock_popover(popover: &Mutex<PopoverState>) -> MutexGuard<'_, PopoverState> {
    popover.lock().unwrap_or_else(|e| e.into_inner())
}

struct PickGuard<'a>(&'a Mutex<PopoverState>);

impl Drop for PickGuard<'_> {
    fn drop(&mut self) {
        lock_popover(self.0).end_pick();
    }
}

/// Runs one pick: `open` opens the picker and sends its answer. Ok(None) is a cancel; Err is the
/// stable code, PICKER_OPEN_FAILED when the sender is dropped without an answer, also by a panic in
/// `open`.
pub fn pick_folder(
    popover: &Mutex<PopoverState>,
    open: impl FnOnce(Sender<Option<FilePath>>),
) -> Result<Option<PathBuf>, String> {
    lock_popover(popover).begin_pick();
    let _pick = PickGuard(popover);
    let (sender, answer) = mpsc::channel();
    let _ = catch_unwind(AssertUnwindSafe(|| open(sender)));
    let picked = answer
        .recv()
        .map_err(|_| "PICKER_OPEN_FAILED".to_string())?;
    picked
        .map(FilePath::into_path)
        .transpose()
        .map_err(|_| "PROJECT_ADD_FAILED".to_string())
}

/// Lets one add command run at a time.
#[derive(Default)]
pub struct AddGate {
    entered: AtomicBool,
}

/// Holds the gate until it is dropped.
pub struct AddGuard<'a>(&'a AddGate);

impl AddGate {
    pub fn enter(&self) -> Option<AddGuard<'_>> {
        if self.entered.swap(true, Ordering::SeqCst) {
            return None;
        }
        Some(AddGuard(self))
    }
}

impl Drop for AddGuard<'_> {
    fn drop(&mut self) {
        self.0.entered.store(false, Ordering::SeqCst);
    }
}

/// Runs the steps of an add and answers a panic in them with PROJECT_ADD_FAILED: a command that
/// unwinds sends the page no answer, and the page would wait with its add buttons disabled.
pub fn answered(add: impl FnOnce() -> Result<Value, String>) -> Result<Value, String> {
    catch_unwind(AssertUnwindSafe(add)).unwrap_or_else(|_| Err("PROJECT_ADD_FAILED".into()))
}

struct AppState {
    watch: Arc<Watch>,
    hub: Arc<Hub>,
    mobile: Switch,
    popover: Mutex<PopoverState>,
    adding: AddGate,
    wake: Mutex<Sender<()>>,
    config_dir: PathBuf,
}

impl AppState {
    fn popover(&self) -> MutexGuard<'_, PopoverState> {
        lock_popover(&self.popover)
    }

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

/// Runs a change of the phone access off the main thread, then shows its real state and a failure.
fn change_mobile(
    app: &AppHandle,
    item: &CheckMenuItem<Wry>,
    change: impl Future<Output = Result<(), StartError>> + Send + 'static,
) {
    let (app, item) = (app.clone(), item.clone());
    tauri::async_runtime::spawn(async move {
        let changed = change.await;
        let state = app.state::<Arc<AppState>>().inner().clone();
        let _ = item.set_checked(state.mobile.is_on().await);
        if let Err(e) = changed {
            tell(&app, e.to_string());
        }
    });
}

/// Hides the window; the caller has asked PopoverState, which recorded it.
fn hide(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(POPOVER) {
        let _ = window.hide();
    }
}

/// Icon frame and work area of its display, read from the status item; None until it is placed.
fn placed_icon(app: &AppHandle) -> Option<(Frame, Frame)> {
    let spot = app.tray_by_id(TRAY)?.with_inner_tray_icon(|tray| {
        let mtm = MainThreadMarker::new()?;
        let window = tray.ns_status_item()?.button(mtm)?.window()?;
        let screen = window.screen()?;
        let primary = NSScreen::screens(mtm).firstObject()?;
        let [icon, full, visible] = [window.frame(), screen.frame(), screen.visibleFrame()]
            .map(|r| (r.origin.x, r.origin.y, r.size.width, r.size.height));
        icon_spot(icon, full, visible, primary.frame().size.height)
    });
    spot.ok().flatten()
}

/// The top right corner of the work area of the primary display, as an icon without a size.
fn primary_corner() -> Option<(Frame, Frame)> {
    let primary = NSScreen::screens(MainThreadMarker::new()?).firstObject()?;
    let visible = primary.visibleFrame();
    let area = from_top_left(
        (
            visible.origin.x,
            visible.origin.y,
            visible.size.width,
            visible.size.height,
        ),
        primary.frame().size.height,
    );
    Some(((area.0 + area.2, area.1, 0.0, 0.0), area))
}

fn place(app: &AppHandle, window: &WebviewWindow) -> Option<()> {
    let (icon, area) = placed_icon(app).or_else(primary_corner)?;
    let scale = window.scale_factor().ok()?;
    let size = window.outer_size().ok()?.to_logical::<f64>(scale);
    let (x, y) = popover_position(icon, (size.width, size.height), area);
    window.set_position(LogicalPosition::new(x, y)).ok()
}

/// Shows and focuses the popover on the main thread, where window events arrive, so the recorded
/// visibility cannot cross a hide.
fn show(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || present(&handle));
}

/// Like `show`, and returns only after the popover has been presented, so the caller goes on with
/// the popover in front.
fn show_and_wait(app: &AppHandle) {
    let (done, presented) = mpsc::channel();
    let handle = app.clone();
    let queued = app.run_on_main_thread(move || {
        present(&handle);
        let _ = done.send(());
    });
    if queued.is_ok() {
        let _ = presented.recv();
    }
}

/// Whether the latest polls all gave the same placed icon. macOS parks a new status item at other
/// corners of a display for a moment before it moves it to its place.
pub fn icon_settled(polls: &[Option<Frame>]) -> bool {
    let Some(start) = polls.len().checked_sub(PLACEMENT_SAME_POLLS) else {
        return false;
    };
    let latest = &polls[start..];
    latest[0].is_some() && latest.iter().all(|frame| *frame == latest[0])
}

fn icon_frame(app: &AppHandle) -> Option<Frame> {
    let (reply, placed) = mpsc::channel();
    let handle = app.clone();
    app.run_on_main_thread(move || {
        let _ = reply.send(placed_icon(&handle).map(|(icon, _)| icon));
    })
    .ok()?;
    placed.recv().ok().flatten()
}

/// Opens the popover at start once the icon has settled or PLACEMENT_WAIT has passed, unless something
/// else has shown it by then.
fn show_at_start(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        let deadline = Instant::now() + PLACEMENT_WAIT;
        let mut polls = vec![icon_frame(&app)];
        while !icon_settled(&polls) && Instant::now() < deadline {
            std::thread::sleep(PLACEMENT_POLL);
            polls.push(icon_frame(&app));
        }
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            let ever_shown = handle.state::<Arc<AppState>>().popover().ever_shown();
            if !ever_shown {
                present(&handle);
            }
        });
    });
}

fn present(app: &AppHandle) {
    let Some(window) = app.get_webview_window(POPOVER) else {
        return;
    };
    if place(app, &window).is_none() {
        return;
    }
    let state = app.state::<Arc<AppState>>();
    state.popover().shown();
    // A window that already has the focus gets no further focus event.
    if window.is_focused().unwrap_or(false) {
        state.popover().focus_gained();
    }
    let _ = window.show();
    let _ = window.set_focus();
    state.wake();
}

fn press(app: &AppHandle) {
    app.state::<Arc<AppState>>().popover().tray_pressed();
}

/// A click on a visible popover closes it, one on a hidden popover opens it, and one during a pick
/// changes nothing.
fn toggle(app: &AppHandle) {
    let state = app.state::<Arc<AppState>>();
    if state.popover().tray_released() {
        hide(app);
        return;
    }
    if state.popover().picking() {
        return;
    }
    show(app);
}

/// Time until the next pass of the refresh loop unless a wake comes first.
pub fn refresh_interval(visible: bool) -> Duration {
    if visible {
        VISIBLE_INTERVAL
    } else {
        HIDDEN_INTERVAL
    }
}

/// Decides on every pass of the refresh loop whether an observation is due.
#[derive(Default)]
pub struct RefreshCycle {
    observed_at: Option<SystemTime>,
    fingerprint: Option<u64>,
}

impl RefreshCycle {
    /// Observes while visible, on a wake, when the attention fingerprint changed or when discovery is
    /// due, and returns the attention count; otherwise reads only the fingerprint.
    pub fn observe_if_due(
        &mut self,
        watch: &Watch,
        visible: bool,
        woke: bool,
        now: SystemTime,
    ) -> Option<usize> {
        let discovery_due = self.observed_at.is_none_or(|at| {
            now.duration_since(at)
                .map_or(true, |since| since >= DISCOVERY_INTERVAL)
        });
        let changed = self.fingerprint != Some(watch.attention_fingerprint());
        if !(visible || woke || discovery_due || changed) {
            return None;
        }
        let attention = watch.observe(now);
        self.observed_at = Some(now);
        self.fingerprint = Some(watch.attention_fingerprint());
        Some(attention)
    }
}

/// Takes every wake that is left after the wait and tells whether there was one. One may arrive after
/// the wait has timed out.
pub fn take_wakes(woken: bool, wake: &Receiver<()>) -> bool {
    wake.try_iter().count() > 0 || woken
}

/// The only periodic observer: shows each observation in the tray, the notifications and the visible
/// popover, then hands it to the hub.
fn refresh_loop(app: AppHandle, state: Arc<AppState>, wake: Receiver<()>) {
    let mut cycle = RefreshCycle::default();
    let mut woke = true;
    loop {
        let now = SystemTime::now();
        let visible = state.popover().visible();
        if let Some(attention) = cycle.observe_if_due(&state.watch, visible, woke, now) {
            if let Some(tray) = app.tray_by_id(TRAY) {
                let title = (attention > 0).then(|| attention.to_string());
                let _ = tray.set_title(title);
            }
            let permitted = matches!(
                app.notification().permission_state(),
                Ok(PermissionState::Granted)
            );
            for notice in state.watch.notices(permitted) {
                let _ = app
                    .notification()
                    .builder()
                    .title(notice.title)
                    .body(notice.body)
                    .show();
            }
            if state.popover().visible() {
                let _ = app.emit_to(POPOVER, "snapshot", state.watch.page_json());
            }
            state.hub.publish(now);
        }
        state.hub.check(now);
        let interval = refresh_interval(state.popover().visible());
        let waited = wake.recv_timeout(interval);
        if waited == Err(RecvTimeoutError::Disconnected) {
            return;
        }
        woke = take_wakes(waited.is_ok(), &wake);
    }
}

#[tauri::command]
async fn get_snapshot(state: State<'_, Arc<AppState>>) -> Result<Value, String> {
    Ok(state.watch.query(SystemTime::now()))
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
async fn add_project(
    app: AppHandle,
    window: tauri::WebviewWindow,
    state: State<'_, Arc<AppState>>,
) -> Result<Value, String> {
    let Some(_adding) = state.adding.enter() else {
        return Ok(Value::Null);
    };
    answered(|| {
        let picked = pick_folder(&state.popover, |answer| {
            if !state.popover().visible() {
                show_and_wait(&app);
            }
            app.dialog()
                .file()
                .set_parent(&window)
                .set_title("원본 저장소 선택")
                .set_can_create_directories(false)
                .pick_folder(move |folder| {
                    let _ = answer.send(folder);
                });
        });
        show_and_wait(&app);
        let Some(folder) = picked? else {
            return Ok(Value::Null);
        };
        let added = state.watch.add_project(&folder)?;
        state.wake();
        Ok(added)
    })
}

#[tauri::command]
fn disconnect_project(state: State<'_, Arc<AppState>>, id: String) -> Result<(), String> {
    state.watch.disconnect(&id)?;
    state.wake();
    Ok(())
}

#[tauri::command]
fn hide_popover(app: AppHandle, state: State<'_, Arc<AppState>>) {
    if state.popover().escape_pressed() {
        hide(&app);
    }
}

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            show(app);
        }))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            get_detail,
            read_log,
            add_project,
            disconnect_project,
            hide_popover
        ])
        .on_window_event(|window, event| {
            let state = window.state::<Arc<AppState>>();
            let hides = match event {
                WindowEvent::Focused(true) => {
                    state.popover().focus_gained();
                    false
                }
                WindowEvent::Focused(false) => state.popover().focus_lost(),
                WindowEvent::CloseRequested { api, .. } => {
                    api.prevent_close();
                    state.popover().close_requested()
                }
                _ => false,
            };
            if hides {
                hide(window.app_handle());
            }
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
            let watch = Arc::new(Watch::new(home));
            watch.set_notify(notify, SystemTime::now());
            let hub_wake = sender.clone();
            let hub = Hub::new(
                watch.clone(),
                move || {
                    let _ = hub_wake.send(());
                },
                Limits::default(),
            );
            let state = Arc::new(AppState {
                watch,
                mobile: Switch::new(config_dir.clone(), hub.clone()),
                hub,
                popover: Mutex::default(),
                adding: AddGate::default(),
                wake: Mutex::new(sender),
                config_dir,
            });
            app.manage(state.clone());

            let notify_item =
                CheckMenuItem::with_id(app, "notify", "알림 받기", true, notify, None::<&str>)?;
            let mobile_item =
                CheckMenuItem::with_id(app, "mobile", "모바일 조회", true, false, None::<&str>)?;
            let home_item = MenuItem::with_id(app, "home", "저장 위치 지정…", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "종료", true, None::<&str>)?;
            let separator = PredefinedMenuItem::separator(app)?;
            let menu = Menu::with_items(app, &[&notify_item, &mobile_item, &home_item, &separator, &quit_item])?;
            let checkbox = notify_item.clone();
            let mobile_checkbox = mobile_item.clone();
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
                        "mobile" => {
                            let on = mobile_checkbox.is_checked().unwrap_or(false);
                            change_mobile(app, &mobile_checkbox, async move {
                                if on {
                                    state.mobile.turn_on(read_status()).await
                                } else {
                                    state.mobile.turn_off().await
                                }
                            });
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
                                    state.hub.close_all();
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
                        ..
                    } = event
                    {
                        match button_state {
                            MouseButtonState::Down => press(tray.app_handle()),
                            MouseButtonState::Up => toggle(tray.app_handle()),
                        }
                    }
                })
                .build(app)?;

            let resumed = state.clone();
            change_mobile(app.handle(), &mobile_item, async move {
                resumed.mobile.resume().await.map(|_| ())
            });

            let handle = app.handle().clone();
            std::thread::spawn(move || refresh_loop(handle, state, receiver));
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("Feature Watch could not start")
        .run(|app, event| match event {
            tauri::RunEvent::Ready => show_at_start(app),
            #[cfg(target_os = "macos")]
            tauri::RunEvent::Reopen { .. } => show(app),
            tauri::RunEvent::Exit => app.state::<Arc<AppState>>().hub.close_all(),
            _ => {}
        });
}
