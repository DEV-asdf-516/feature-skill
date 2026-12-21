//! <home>/watch/projects.json: one entry per repository keyed by its canonical git common dir.
//! Every write holds an exclusive lock on <home>/watch/projects.lock, re-reads the file, applies one
//! change and publishes it through a temporary file renamed over projects.json.

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write as _};
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime};

use serde_json::{Map, Value, json};
use sha2::{Digest as _, Sha256};

const VERSION: u64 = 1;
/// How long a writer waits for another holder of projects.lock before it gives up.
const LOCK_WAIT: Duration = Duration::from_secs(3);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Active,
    Disconnected,
}

impl Status {
    pub fn as_str(self) -> &'static str {
        match self {
            Status::Active => "ACTIVE",
            Status::Disconnected => "DISCONNECTED",
        }
    }

    fn parse(text: &str) -> Option<Self> {
        match text {
            "ACTIVE" => Some(Status::Active),
            "DISCONNECTED" => Some(Status::Disconnected),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AddedVia {
    Init,
    Run,
    App,
}

impl AddedVia {
    pub fn as_str(self) -> &'static str {
        match self {
            AddedVia::Init => "INIT",
            AddedVia::Run => "RUN",
            AddedVia::App => "APP",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "INIT" => Some(AddedVia::Init),
            "RUN" => Some(AddedVia::Run),
            "APP" => Some(AddedVia::App),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Project {
    pub id: String,
    pub git_common_dir: PathBuf,
    pub path: PathBuf,
    pub status: Status,
    pub added_via: AddedVia,
    pub work_dir: Option<String>,
    pub work_dir_hints: BTreeMap<PathBuf, String>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Registry {
    pub projects: Vec<Project>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RegisterOutcome {
    Added,
    Refreshed,
    Reactivated,
    KeptDisconnected,
}

impl RegisterOutcome {
    pub fn as_str(self) -> &'static str {
        match self {
            RegisterOutcome::Added => "ADDED",
            RegisterOutcome::Refreshed => "REFRESHED",
            RegisterOutcome::Reactivated => "REACTIVATED",
            RegisterOutcome::KeptDisconnected => "KEPT_DISCONNECTED",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Registered {
    pub id: String,
    pub outcome: RegisterOutcome,
}

/// Why a registration failed; every variant holds the message the CLI prints.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RegisterError {
    NotRepository(String),
    PathMissing(String),
    PathUnreadable(String),
    StoreNotWritable(String),
    Other(String),
}

impl RegisterError {
    pub fn code(&self) -> &'static str {
        match self {
            RegisterError::NotRepository(_) => "NOT_GIT_REPOSITORY",
            RegisterError::PathMissing(_) => "PROJECT_PATH_MISSING",
            RegisterError::PathUnreadable(_) => "PROJECT_UNREADABLE",
            RegisterError::StoreNotWritable(_) => "PROJECT_SAVE_FAILED",
            RegisterError::Other(_) => "PROJECT_ADD_FAILED",
        }
    }
}

impl fmt::Display for RegisterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RegisterError::NotRepository(message)
            | RegisterError::PathMissing(message)
            | RegisterError::PathUnreadable(message)
            | RegisterError::StoreNotWritable(message)
            | RegisterError::Other(message) => f.write_str(message),
        }
    }
}

/// Adds or refreshes the entry of the repository containing `path`. RUN and INIT never reactivate a
/// DISCONNECTED entry (it is left untouched); APP does. `hint` is (worktree, WORK_DIR) reported by a run.
pub fn register(
    home: &Path,
    path: &Path,
    via: AddedVia,
    hint: Option<(PathBuf, String)>,
) -> Result<Registered, RegisterError> {
    let (git_common_dir, top) = repository(path)?;
    let id = project_id(&git_common_dir);
    let hint = match hint {
        Some((worktree, work_dir)) => Some((
            canonical(&worktree).map_err(RegisterError::Other)?,
            work_dir,
        )),
        None => None,
    };
    let outcome = update(home, |registry| {
        let now = now_utc();
        let Some(project) = registry.projects.iter_mut().find(|p| p.id == id) else {
            registry.projects.push(Project {
                id: id.clone(),
                git_common_dir: git_common_dir.clone(),
                path: top.clone(),
                status: Status::Active,
                added_via: via,
                work_dir: None,
                work_dir_hints: hint.clone().into_iter().collect(),
                created_at: now.clone(),
                updated_at: now,
            });
            return Ok(RegisterOutcome::Added);
        };
        let reactivated = project.status == Status::Disconnected;
        if reactivated && via != AddedVia::App {
            return Ok(RegisterOutcome::KeptDisconnected);
        }
        project.status = Status::Active;
        if via == AddedVia::App {
            project.path = top.clone();
        }
        if let Some((worktree, work_dir)) = hint.clone() {
            project.work_dir_hints.insert(worktree, work_dir);
        }
        project.updated_at = now;
        Ok(if reactivated {
            RegisterOutcome::Reactivated
        } else {
            RegisterOutcome::Refreshed
        })
    })?;
    Ok(Registered { id, outcome })
}

/// Marks the entry DISCONNECTED; only the watch list changes.
pub fn disconnect(home: &Path, project_id: &str) -> Result<(), String> {
    update(home, |registry| {
        let project = registry
            .projects
            .iter_mut()
            .find(|p| p.id == project_id)
            .ok_or_else(|| format!("no registered project with id {project_id}"))?;
        project.status = Status::Disconnected;
        project.updated_at = now_utc();
        Ok(())
    })
    .map_err(|e| e.to_string())
}

/// Sets the user-chosen WORK_DIR of the registered repository containing `path`. The value must be
/// non-empty; no call clears a stored one.
pub fn set_work_dir(home: &Path, path: &Path, work_dir: &str) -> Result<(), String> {
    if work_dir.is_empty() {
        return Err("WORK_DIR must not be empty".into());
    }
    let (git_common_dir, top) = repository(path).map_err(|e| e.to_string())?;
    let id = project_id(&git_common_dir);
    update(home, |registry| {
        let project = registry
            .projects
            .iter_mut()
            .find(|p| p.id == id)
            .ok_or_else(|| format!("{} is not a registered project", top.display()))?;
        project.work_dir = Some(work_dir.to_string());
        project.updated_at = now_utc();
        Ok(())
    })
    .map_err(|e| e.to_string())
}

/// Reads projects.json; a missing file is an empty registry.
pub fn load(home: &Path) -> Result<Registry, String> {
    let file = home.join("watch").join("projects.json");
    let bytes = match fs::read(&file) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Registry::default()),
        Err(e) => return Err(format!("cannot read {}: {e}", file.display())),
    };
    let value: Value = serde_json::from_slice(&bytes)
        .map_err(|e| format!("{} is not valid JSON: {e}", file.display()))?;
    parse_registry(&value).map_err(|e| format!("{}: {e}", file.display()))
}

/// Origin root a run reports: runtime.json origin_root, else <WORK_DIR>/feature.json source_root,
/// else the worktree itself.
pub fn origin_root(worktree: &Path, work_dir: &str) -> PathBuf {
    let field = |file: PathBuf, key: &str| {
        let value: Value = serde_json::from_slice(&fs::read(file).ok()?).ok()?;
        let text = value.get(key)?.as_str()?;
        (!text.is_empty()).then(|| PathBuf::from(text))
    };
    field(
        worktree.join(".agent-work").join("runtime.json"),
        "origin_root",
    )
    .or_else(|| field(worktree.join(work_dir).join("feature.json"), "source_root"))
    .unwrap_or_else(|| worktree.to_path_buf())
}

fn update<T>(
    home: &Path,
    change: impl FnOnce(&mut Registry) -> Result<T, String>,
) -> Result<T, RegisterError> {
    let (dir, _lock) = lock_watch_dir(home)?;
    let mut registry = load(home).map_err(RegisterError::Other)?;
    let result = change(&mut registry).map_err(RegisterError::Other)?;
    let mut text = serde_json::to_vec_pretty(&registry_value(&registry))
        .map_err(|e| RegisterError::Other(format!("cannot encode the registry: {e}")))?;
    text.push(b'\n');
    publish(&dir, "projects.json", &text).map_err(RegisterError::StoreNotWritable)?;
    Ok(result)
}

/// Reads the notification switch of <home>/watch/app-settings.json; missing, unreadable or
/// unknown-version settings read as off.
pub fn notifications(home: &Path) -> bool {
    let Ok(bytes) = fs::read(home.join("watch").join("app-settings.json")) else {
        return false;
    };
    let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
        return false;
    };
    value.get("version").and_then(Value::as_u64) == Some(1)
        && value
            .get("notifications")
            .and_then(Value::as_bool)
            .unwrap_or(false)
}

/// Stores the notification switch in <home>/watch/app-settings.json under the same lock and
/// temporary-file-plus-rename publication as the registry.
pub fn set_notifications(home: &Path, on: bool) -> Result<(), String> {
    let (dir, _lock) = lock_watch_dir(home).map_err(|e| e.to_string())?;
    let mut text = serde_json::to_vec_pretty(&json!({ "version": 1, "notifications": on }))
        .map_err(|e| format!("cannot encode the app settings: {e}"))?;
    text.push(b'\n');
    publish(&dir, "app-settings.json", &text)
}

/// Creates <home>/watch and takes the exclusive writer lock, waiting at most LOCK_WAIT; the lock
/// lasts while the file lives.
fn lock_watch_dir(home: &Path) -> Result<(PathBuf, fs::File), RegisterError> {
    let dir = home.join("watch");
    fs::create_dir_all(&dir).map_err(|e| {
        RegisterError::StoreNotWritable(format!("cannot create {}: {e}", dir.display()))
    })?;
    let lock_path = dir.join("projects.lock");
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(&lock_path)
        .map_err(|e| {
            RegisterError::StoreNotWritable(format!("cannot open {}: {e}", lock_path.display()))
        })?;
    let deadline = Instant::now() + LOCK_WAIT;
    loop {
        match lock.try_lock() {
            Ok(()) => return Ok((dir, lock)),
            Err(fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(fs::TryLockError::WouldBlock) => {
                return Err(RegisterError::Other(format!(
                    "{} is held by another process",
                    lock_path.display()
                )));
            }
            Err(fs::TryLockError::Error(e)) => {
                return Err(RegisterError::Other(format!(
                    "cannot lock {}: {e}",
                    lock_path.display()
                )));
            }
        }
    }
}

/// Writes <dir>/<name> through a synced temporary file and a rename, so readers see the old or the
/// new content only.
pub fn publish(dir: &Path, name: &str, text: &[u8]) -> Result<(), String> {
    let file = dir.join(name);
    let tmp = dir.join(format!("{name}.tmp.{}", std::process::id()));
    let written = fs::File::create(&tmp)
        .and_then(|mut f| f.write_all(text).and_then(|()| f.sync_all()))
        .and_then(|()| fs::rename(&tmp, &file));
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(format!("cannot write {}: {e}", file.display()));
    }
    Ok(())
}

/// (canonical git common dir, canonical top-level working tree) of the repository containing `path`.
fn repository(path: &Path) -> Result<(PathBuf, PathBuf), RegisterError> {
    let dir = fs::canonicalize(path).map_err(|e| {
        let message = format!("cannot resolve {}: {e}", path.display());
        if e.kind() == ErrorKind::NotFound {
            RegisterError::PathMissing(message)
        } else {
            RegisterError::PathUnreadable(message)
        }
    })?;
    let unlistable = || fs::read_dir(&dir).is_err();
    let out = Command::new("git")
        .env("LC_ALL", "C")
        .arg("-C")
        .arg(&dir)
        .args([
            "rev-parse",
            "--path-format=absolute",
            "--git-common-dir",
            "--show-toplevel",
        ])
        .output()
        .map_err(|e| {
            let message = format!("cannot run git: {e}");
            if unlistable() {
                RegisterError::PathUnreadable(message)
            } else {
                RegisterError::Other(message)
            }
        })?;
    if !out.status.success() {
        let message = format!("{} is not inside a git working tree", dir.display());
        if unlistable() {
            return Err(RegisterError::PathUnreadable(message));
        }
        // A broken .git file gives "not a git repository: <path>" about another path.
        let outside = out
            .stderr
            .split(|b| *b == b'\n')
            .any(|line| line.starts_with(b"fatal: not a git repository (or any "));
        return Err(if outside {
            RegisterError::NotRepository(message)
        } else {
            RegisterError::Other(message)
        });
    }
    let mut lines = out.stdout.split(|b| *b == b'\n').filter(|l| !l.is_empty());
    let (Some(common), Some(top)) = (lines.next(), lines.next()) else {
        return Err(RegisterError::Other(format!(
            "git rev-parse gave no paths for {}",
            dir.display()
        )));
    };
    Ok((
        canonical(Path::new(OsStr::from_bytes(common))).map_err(RegisterError::Other)?,
        canonical(Path::new(OsStr::from_bytes(top))).map_err(RegisterError::Other)?,
    ))
}

fn canonical(path: &Path) -> Result<PathBuf, String> {
    fs::canonicalize(path).map_err(|e| format!("cannot resolve {}: {e}", path.display()))
}

pub(crate) fn project_id(git_common_dir: &Path) -> String {
    let digest = Sha256::digest(git_common_dir.as_os_str().as_bytes());
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

fn path_text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn registry_value(registry: &Registry) -> Value {
    let projects: Vec<Value> = registry
        .projects
        .iter()
        .map(|p| {
            let hints: Map<String, Value> = p
                .work_dir_hints
                .iter()
                .map(|(worktree, work_dir)| (path_text(worktree), Value::from(work_dir.as_str())))
                .collect();
            json!({
                "id": p.id,
                "git_common_dir": path_text(&p.git_common_dir),
                "path": path_text(&p.path),
                "status": p.status.as_str(),
                "added_via": p.added_via.as_str(),
                "work_dir": p.work_dir,
                "work_dir_hints": hints,
                "created_at": p.created_at,
                "updated_at": p.updated_at,
            })
        })
        .collect();
    json!({ "version": VERSION, "projects": projects })
}

fn parse_registry(value: &Value) -> Result<Registry, String> {
    if value.get("version").and_then(Value::as_u64) != Some(VERSION) {
        return Err(format!("unknown registry version (expected {VERSION})"));
    }
    let projects = value
        .get("projects")
        .and_then(Value::as_array)
        .ok_or("projects is not an array")?;
    let projects = projects
        .iter()
        .map(parse_project)
        .collect::<Result<Vec<_>, String>>()?;
    Ok(Registry { projects })
}

fn parse_project(value: &Value) -> Result<Project, String> {
    let text = |key: &str| {
        value
            .get(key)
            .and_then(Value::as_str)
            .ok_or_else(|| format!("project field {key} is not a string"))
    };
    let status = text("status")?;
    let added_via = text("added_via")?;
    let work_dir = match value.get("work_dir") {
        None | Some(Value::Null) => None,
        Some(Value::String(dir)) => Some(dir.clone()),
        Some(_) => return Err("project field work_dir is not a string or null".into()),
    };
    let hints = value
        .get("work_dir_hints")
        .and_then(Value::as_object)
        .ok_or("project field work_dir_hints is not an object")?;
    let work_dir_hints = hints
        .iter()
        .map(|(worktree, work_dir)| {
            work_dir
                .as_str()
                .map(|dir| (PathBuf::from(worktree), dir.to_string()))
                .ok_or_else(|| format!("work_dir_hints[{worktree}] is not a string"))
        })
        .collect::<Result<BTreeMap<_, _>, String>>()?;
    Ok(Project {
        id: text("id")?.to_string(),
        git_common_dir: PathBuf::from(text("git_common_dir")?),
        path: PathBuf::from(text("path")?),
        status: Status::parse(status).ok_or_else(|| format!("unknown status {status}"))?,
        added_via: AddedVia::parse(added_via)
            .ok_or_else(|| format!("unknown added_via {added_via}"))?,
        work_dir,
        work_dir_hints,
        created_at: text("created_at")?.to_string(),
        updated_at: text("updated_at")?.to_string(),
    })
}

fn now_utc() -> String {
    crate::time::format_utc(SystemTime::now())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_registry_reads_empty_and_unknown_version_is_kept() {
        let home = std::env::temp_dir().join(format!("fw-core-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        assert_eq!(load(&home), Ok(Registry::default()));
        fs::create_dir_all(home.join("watch")).unwrap();
        let file = home.join("watch/projects.json");
        fs::write(&file, b"{\"version\":2,\"projects\":[]}").unwrap();
        assert!(load(&home).is_err());
        assert!(disconnect(&home, "x").is_err());
        assert_eq!(
            fs::read(&file).unwrap(),
            b"{\"version\":2,\"projects\":[]}".to_vec()
        );
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn the_notification_switch_is_stored_under_the_watch_directory() {
        let home = std::env::temp_dir().join(format!("fw-core-notify-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        assert!(!notifications(&home));
        set_notifications(&home, true).unwrap();
        assert!(home.join("watch/app-settings.json").is_file());
        assert!(notifications(&home));
        set_notifications(&home, false).unwrap();
        assert!(!notifications(&home));
        fs::remove_dir_all(&home).unwrap();
    }
}
