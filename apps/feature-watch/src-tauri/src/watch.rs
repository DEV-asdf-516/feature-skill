//! Observation state of the app: one observer per storage location, the latest finished observation,
//! attention notices and the JSON the popover and the phone view read.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::SystemTime;

use feature_watch_core::attention::{AttentionEvent, AttentionTracker};
use feature_watch_core::detail::{LogTail, feature_cost};
use feature_watch_core::observe::{Observer, Snapshot};
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::format_local;
use serde_json::{Value, json};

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
