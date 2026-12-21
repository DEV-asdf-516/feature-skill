//! Discovery of feature worktrees of registered projects and the snapshot the CLI and the app share.
//! Read-only: never runs project code, never takes runner locks, never writes inside a repository.

use std::collections::hash_map::DefaultHasher;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs;
use std::hash::{Hash as _, Hasher as _};
use std::io::ErrorKind;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

use serde_json::{Value, json};

use crate::registry::{self, Project, Registry, Status};
use crate::state::{FeatureState, classify, unreadable};
use crate::time::format_local;

const SCHEMA_VERSION: u64 = 1;
const DEFAULT_WORK_DIR: &str = ".agent-work";
/// feature.json versions the runner writes (feature-worktree.sh FEATURE_BOOTSTRAP_VERSION and its predecessor).
const FEATURE_VERSIONS: &[u64] = &[1, 2];
/// runtime.json version the runner writes (lib/binding.sh BINDING_VERSION).
const RUNTIME_VERSIONS: &[u64] = &[1];
const GIT_MAX_AGE: Duration = Duration::from_secs(60);
const CLOCK_JUMP: Duration = Duration::from_secs(30);
/// Files under a WORK_DIR that decide attention and notifications (DES-014 hidden mode).
const ATTENTION_FILES: [&str; 9] = [
    "run-state.json",
    "watch-superseded.json",
    "contract-state.json",
    "contract-change/applied.jsonl",
    "decisions.jsonl",
    "user-escalation-resume-design.json",
    "user-escalation-resume-impl.json",
    "doc-gap-resume.json",
    "review-escalation-resume.json",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Diagnostic {
    pub code: &'static str,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProjectView {
    pub id: String,
    pub path: PathBuf,
    pub status: Status,
    pub diagnostics: Vec<Diagnostic>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuntimeRef {
    pub runtime_id: String,
    pub commit: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FeatureView {
    pub key: String,
    pub project_id: String,
    pub feature_id: Option<String>,
    pub worktree: PathBuf,
    pub work_dir: String,
    pub branch: Option<String>,
    pub runtime: Option<RuntimeRef>,
    pub state: FeatureState,
    /// When the shown state was last read successfully; None when it never was.
    pub last_good_at: Option<SystemTime>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Snapshot {
    pub observed_at: SystemTime,
    pub home: PathBuf,
    pub projects: Vec<ProjectView>,
    pub features: Vec<FeatureView>,
}

struct Listed {
    path: PathBuf,
    branch: Option<String>,
}

struct Discovery {
    path: PathBuf,
    ran_at: SystemTime,
    worktrees_mtime: Option<SystemTime>,
    worktrees: Result<Vec<Listed>, String>,
}

pub struct Observer {
    home: PathBuf,
    registry: Registry,
    registry_read: bool,
    last_tick: Option<SystemTime>,
    discoveries: HashMap<String, Discovery>,
    remembered: HashMap<String, Remembered>,
    /// WORK_DIRs of the features of the latest observation.
    known: Vec<PathBuf>,
}

/// A feature's last good classification and whether the read after it already failed once.
struct Remembered {
    state: FeatureState,
    at: SystemTime,
    failed: bool,
}

/// Classifies the feature; a read failure (`broken` is the reason of an unreadable or unknown-version
/// feature or runtime record) reuses the last good result for one cycle and only the second
/// consecutive failure (or one without any good result) shows UNREADABLE.
fn settle(
    remembered: &mut HashMap<String, Remembered>,
    feature: &mut FeatureView,
    broken: Option<&'static str>,
    now: SystemTime,
) {
    let classified = match broken {
        Some(reason) => Err(reason),
        None => classify(&feature.worktree.join(&feature.work_dir), now),
    };
    match classified {
        Ok(state) => {
            feature.state = state.clone();
            feature.last_good_at = Some(now);
            remembered.insert(
                feature.key.clone(),
                Remembered {
                    state,
                    at: now,
                    failed: false,
                },
            );
        }
        Err(reason) => match remembered.get_mut(&feature.key) {
            Some(last) if !last.failed => {
                last.failed = true;
                feature.state = last.state.clone();
                feature.last_good_at = Some(last.at);
            }
            last => {
                feature.last_good_at = last.map(|l| l.at);
                feature.state = unreadable(reason);
            }
        },
    }
}

impl Observer {
    pub fn new(home: PathBuf) -> Observer {
        Observer {
            home,
            registry: Registry::default(),
            registry_read: false,
            last_tick: None,
            discoveries: HashMap::new(),
            remembered: HashMap::new(),
            known: Vec::new(),
        }
    }

    /// One observation at `now`. A registry that cannot be read keeps the last good one.
    pub fn observe(&mut self, now: SystemTime) -> Snapshot {
        let mut registry_changed = false;
        let loaded = registry::load(&self.home);
        self.registry_read = loaded.is_ok();
        if let Ok(registry) = loaded
            && registry != self.registry
        {
            self.registry = registry;
            registry_changed = true;
        }
        let jumped = self.last_tick.is_some_and(|last| {
            now.duration_since(last)
                .map_or(true, |since| since > CLOCK_JUMP)
        });
        self.last_tick = Some(now);

        let mut projects = Vec::new();
        let mut features = Vec::new();
        let mut seen = HashSet::new();
        for project in &self.registry.projects {
            let mut diagnostics = Vec::new();
            if project.status == Status::Active {
                match reachable(&project.path) {
                    Err(diagnostic) => diagnostics.push(diagnostic),
                    Ok(()) => {
                        let mtime = fs::metadata(project.git_common_dir.join("worktrees"))
                            .and_then(|m| m.modified())
                            .ok();
                        let stale = match self.discoveries.get(&project.id) {
                            None => true,
                            Some(d) => {
                                d.path != project.path
                                    || d.worktrees_mtime != mtime
                                    || now
                                        .duration_since(d.ran_at)
                                        .map_or(true, |age| age >= GIT_MAX_AGE)
                            }
                        };
                        if registry_changed || jumped || stale {
                            self.discoveries.insert(
                                project.id.clone(),
                                Discovery {
                                    path: project.path.clone(),
                                    ran_at: now,
                                    worktrees_mtime: mtime,
                                    worktrees: list_worktrees(&project.path),
                                },
                            );
                        }
                        match &self.discoveries[&project.id].worktrees {
                            Err(message) => diagnostics.push(Diagnostic {
                                code: "GIT_FAILED",
                                message: message.clone(),
                            }),
                            Ok(listed) => {
                                for tree in listed {
                                    if let Some((mut feature, has_feature, broken)) =
                                        detect(project, tree, listed)
                                        && seen.insert(feature.key.clone())
                                    {
                                        if has_feature || broken.is_some() {
                                            settle(&mut self.remembered, &mut feature, broken, now);
                                        }
                                        features.push(feature);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            projects.push(ProjectView {
                id: project.id.clone(),
                path: project.path.clone(),
                status: project.status,
                diagnostics,
            });
        }
        self.remembered.retain(|key, _| seen.contains(key));
        self.known = features
            .iter()
            .map(|f| f.worktree.join(&f.work_dir))
            .collect();
        Snapshot {
            observed_at: now,
            home: self.home.clone(),
            projects,
            features,
        }
    }
}

impl Observer {
    /// Whether the latest observe call loaded the registry instead of keeping the last good one.
    pub fn registry_read(&self) -> bool {
        self.registry_read
    }

    /// Hash of size, mtime and inode of the registry file, the worktree metadata of the active
    /// projects and the attention files of the known features; contents are not read, so a registry
    /// or worktree change makes hidden watching observe and run discovery.
    pub fn attention_fingerprint(&self) -> u64 {
        let mut hasher = DefaultHasher::new();
        let mut watched = vec![self.home.join("watch").join("projects.json")];
        watched.extend(
            self.registry
                .projects
                .iter()
                .filter(|p| p.status == Status::Active)
                .map(|p| p.git_common_dir.join("worktrees")),
        );
        for path in watched {
            path.hash(&mut hasher);
            fs::metadata(&path)
                .ok()
                .map(|m| (m.len(), m.modified().ok(), m.dev(), m.ino()))
                .hash(&mut hasher);
        }
        for dir in &self.known {
            let native = dir.join("native-agent");
            let mut files: Vec<PathBuf> = ATTENTION_FILES.iter().map(|n| dir.join(n)).collect();
            files.push(native.join("pending.json"));
            let mut questions: Vec<PathBuf> = fs::read_dir(dir.join("user-questions"))
                .map(|entries| {
                    entries
                        .flatten()
                        .map(|e| e.path())
                        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
                        .collect()
                })
                .unwrap_or_default();
            questions.sort_unstable();
            files.extend(questions);
            for sub in ["requests", "continuation"] {
                let mut listed: Vec<PathBuf> = fs::read_dir(native.join(sub))
                    .map(|entries| entries.flatten().map(|e| e.path()).collect())
                    .unwrap_or_default();
                listed.sort();
                files.extend(listed);
            }
            for file in files {
                file.hash(&mut hasher);
                fs::metadata(&file)
                    .ok()
                    .map(|m| (m.len(), m.modified().ok(), m.dev(), m.ino()))
                    .hash(&mut hasher);
            }
        }
        hasher.finish()
    }
}

fn reachable(path: &Path) -> Result<(), Diagnostic> {
    match fs::metadata(path) {
        Err(e) if e.kind() == ErrorKind::NotFound => {
            return Err(Diagnostic {
                code: "PROJECT_PATH_MISSING",
                message: format!("{} does not exist", path.display()),
            });
        }
        Err(e) => {
            return Err(Diagnostic {
                code: "PROJECT_UNREADABLE",
                message: format!("{}: {e}", path.display()),
            });
        }
        Ok(_) => {}
    }
    fs::read_dir(path).map(|_| ()).map_err(|e| Diagnostic {
        code: "PROJECT_UNREADABLE",
        message: format!("{}: {e}", path.display()),
    })
}

/// git worktree list --porcelain -z, worktree paths taken as raw bytes and canonicalized.
/// Worktrees whose directory is gone are left out.
fn list_worktrees(path: &Path) -> Result<Vec<Listed>, String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(path)
        .args(["worktree", "list", "--porcelain", "-z"])
        .output()
        .map_err(|e| format!("cannot run git: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "git worktree list failed in {}: {}",
            path.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let mut listed = Vec::new();
    let mut current: Option<Listed> = None;
    for field in out.stdout.split(|b| *b == 0) {
        if let Some(raw) = field.strip_prefix(b"worktree ") {
            listed.extend(current.take());
            current = fs::canonicalize(OsStr::from_bytes(raw))
                .ok()
                .map(|path| Listed { path, branch: None });
        } else if let Some(raw) = field.strip_prefix(b"branch ")
            && let Some(tree) = current.as_mut()
        {
            let name = String::from_utf8_lossy(raw);
            tree.branch = Some(
                name.strip_prefix("refs/heads/")
                    .unwrap_or(&name)
                    .to_string(),
            );
        }
    }
    listed.extend(current);
    Ok(listed)
}

fn text(value: Option<&Value>, key: &str) -> Option<String> {
    value?.get(key)?.as_str().map(str::to_string)
}

/// Reads a feature.json or runtime.json that exists: Err(true) when it is not a JSON object, has no
/// version or lacks one of the identity fields the runner always writes; Err(false) when its version
/// is present but not one the runner writes.
fn read_record(path: &Path, versions: &[u64], identity: &[&str]) -> Result<Value, bool> {
    let value: Value = fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .filter(Value::is_object)
        .ok_or(true)?;
    let version = value.get("version").ok_or(true)?;
    if !version.is_u64() {
        return Err(true);
    }
    if !identity
        .iter()
        .all(|key| text(Some(&value), key).is_some_and(|v| !v.is_empty()))
    {
        return Err(true);
    }
    if version.as_u64().is_some_and(|n| versions.contains(&n)) {
        Ok(value)
    } else {
        Err(false)
    }
}

/// A worktree is a feature worktree when <WORK_DIR>/feature.json or .agent-work/runtime.json exists.
/// The third value is the reason code when one of those records is unreadable or of an unknown version.
/// A project-wide WORK_DIR belongs to one worktree only: a relative one that stays inside each
/// worktree, an absolute one to the deepest listed worktree that holds it.
/// The feature record in `work_dir` names another worktree, or one whose path cannot be resolved
/// (removed or inaccessible), so nothing in it is known to be this worktree's.
pub(crate) fn foreign_work_dir(worktree: &Path, work_dir: &str) -> bool {
    fs::read(worktree.join(work_dir).join("feature.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|record| text(Some(&record), "worktree"))
        .is_some_and(|named| fs::canonicalize(named).map_or(true, |named| named != worktree))
}

fn detect(
    project: &Project,
    tree: &Listed,
    listed: &[Listed],
) -> Option<(FeatureView, bool, Option<&'static str>)> {
    let chosen = project.work_dir.as_deref().filter(|dir| {
        let dir = Path::new(dir);
        if dir.is_relative() {
            return dir.components().all(|c| {
                matches!(
                    c,
                    std::path::Component::Normal(_) | std::path::Component::CurDir
                )
            });
        }
        let dir = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
        listed
            .iter()
            .filter(|other| dir.starts_with(&other.path))
            .max_by_key(|other| other.path.components().count())
            .is_some_and(|owner| owner.path == tree.path)
    });
    let work_dir = project
        .work_dir_hints
        .get(&tree.path)
        .cloned()
        .or_else(|| chosen.map(str::to_string))
        .unwrap_or_else(|| DEFAULT_WORK_DIR.to_string());
    // A feature record names the worktree it was made for: a WORK_DIR holding another worktree's
    // record is not this row's, so its state, log and cost are read from this worktree's own one.
    let elsewhere = |work_dir: &str| foreign_work_dir(&tree.path, work_dir);
    let work_dir = if elsewhere(&work_dir) {
        DEFAULT_WORK_DIR.to_string()
    } else {
        work_dir
    };
    let foreign = elsewhere(&work_dir);
    let feature_file = tree.path.join(&work_dir).join("feature.json");
    let runtime_file = tree.path.join(DEFAULT_WORK_DIR).join("runtime.json");
    let has_feature = feature_file.is_file() && !foreign;
    let has_runtime = runtime_file.is_file();
    if !has_feature && !has_runtime {
        return None;
    }
    let mut broken = foreign.then_some("WORK_DIR_UNRESOLVED");
    let feature = if has_feature {
        read_record(&feature_file, FEATURE_VERSIONS, &["feature"])
            .map_err(|corrupt| {
                broken = Some(if corrupt {
                    "FEATURE_RECORD_UNREADABLE"
                } else {
                    "FEATURE_RECORD_UNKNOWN_VERSION"
                });
            })
            .ok()
    } else {
        None
    };
    let runtime = if has_runtime {
        read_record(&runtime_file, RUNTIME_VERSIONS, &["runtime_id", "commit"])
            .map_err(|corrupt| {
                broken = Some(if corrupt {
                    "RUNTIME_RECORD_UNREADABLE"
                } else {
                    "RUNTIME_RECORD_UNKNOWN_VERSION"
                });
            })
            .ok()
    } else {
        None
    };
    let runtime = match (
        text(runtime.as_ref(), "runtime_id"),
        text(runtime.as_ref(), "commit"),
    ) {
        (Some(runtime_id), Some(commit)) => Some(RuntimeRef { runtime_id, commit }),
        _ => None,
    };
    let feature = FeatureView {
        key: registry::project_id(&tree.path),
        project_id: project.id.clone(),
        feature_id: text(feature.as_ref(), "feature"),
        worktree: tree.path.clone(),
        work_dir,
        branch: tree
            .branch
            .clone()
            .or_else(|| text(feature.as_ref(), "branch")),
        runtime,
        state: unreadable("WORK_DIR_UNRESOLVED"),
        last_good_at: None,
    };
    Some((feature, has_feature, broken))
}

fn path_text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

impl Snapshot {
    /// The DES-011 document; absent values are null.
    pub fn to_json(&self) -> Value {
        let projects: Vec<Value> = self
            .projects
            .iter()
            .map(|p| {
                let diagnostics: Vec<Value> = p
                    .diagnostics
                    .iter()
                    .map(|d| json!({ "code": d.code, "message": d.message }))
                    .collect();
                json!({
                    "id": p.id,
                    "path": path_text(&p.path),
                    "status": p.status.as_str(),
                    "diagnostics": diagnostics,
                })
            })
            .collect();
        let features: Vec<Value> = self
            .features
            .iter()
            .map(|f| {
                json!({
                    "key": f.key,
                    "project_id": f.project_id,
                    "feature_id": f.feature_id,
                    "worktree": path_text(&f.worktree),
                    "work_dir": f.work_dir,
                    "branch": f.branch,
                    "runtime": f.runtime.as_ref().map(|r| json!({ "runtime_id": r.runtime_id, "commit": r.commit })),
                    "category": f.state.category,
                    "status": f.state.status,
                    "stage": f.state.stage,
                    "reason": f.state.reason,
                    "native": f.state.native.as_ref().map(|n| json!({ "request_id": n.request_id, "role": n.role, "state": n.state })),
                    "label": f.state.label,
                    "attention": f.state.attention,
                    "times": {
                        "run_started_at": f.state.times.run_started_at.map(format_local),
                        "state_since": f.state.times.state_since.map(format_local),
                        "last_activity_at": f.state.times.last_activity_at.map(format_local),
                        "total_elapsed_sec": f.state.times.total_elapsed_sec,
                        "state_elapsed_sec": f.state.times.state_elapsed_sec,
                    },
                    "progress": f.state.progress.map(|p| json!({ "done": p.done, "total": p.total })),
                    "finished": f.state.finished.as_ref().map(|d| json!({ "result": d.result, "at": d.at.map(format_local), "source_applied": d.source_applied })),
                })
            })
            .collect();
        json!({
            "schema_version": SCHEMA_VERSION,
            "observed_at": format_local(self.observed_at),
            "home": path_text(&self.home),
            "projects": projects,
            "features": features,
        })
    }
}
