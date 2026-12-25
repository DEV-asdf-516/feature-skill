//! The fields of a snapshot that may leave this Mac. A new snapshot field stays here until it is named.

use std::collections::HashMap;
use std::ffi::OsStr;
use std::hash::{DefaultHasher, Hash as _, Hasher as _};
use std::path::Path;
use std::time::SystemTime;

use feature_watch_core::detail::HistoryEntry;
use feature_watch_core::observe::{FeatureView, Snapshot};
use feature_watch_core::registry::Status;
use feature_watch_core::time::format_local;
use serde_json::{Map, Value, json};

const CODE_MAX: usize = 64;

/// The list every phone gets, without the observation time.
#[derive(Debug, PartialEq)]
pub struct List(Value);

impl List {
    pub fn of(snapshot: &Snapshot) -> List {
        let order: HashMap<&str, usize> = snapshot
            .projects
            .iter()
            .enumerate()
            .map(|(i, p)| (p.id.as_str(), i))
            .collect();
        let mut features: Vec<&FeatureView> = snapshot.features.iter().collect();
        features.sort_by_key(|f| {
            let project = order.get(f.project_id.as_str()).copied();
            let started = f.state.times.run_started_at;
            (
                project.unwrap_or(usize::MAX),
                started.is_none(),
                started,
                f.key.as_str(),
            )
        });
        let rows: Vec<Value> = features.into_iter().map(|f| row(snapshot, f)).collect();
        let connected = || {
            snapshot
                .projects
                .iter()
                .filter(|p| p.status == Status::Active)
        };
        let notices: Vec<Value> = connected()
            .flat_map(|p| {
                p.diagnostics
                    .iter()
                    .map(|d| json!({ "project": last_component(&p.path), "code": d.code }))
            })
            .collect();
        List(json!({
            "connected": connected().next().is_some(),
            "notices": notices,
            "features": rows,
        }))
    }

    pub fn to_text(&self) -> String {
        self.0.to_string()
    }
}

fn row(snapshot: &Snapshot, feature: &FeatureView) -> Value {
    let state = &feature.state;
    let project = snapshot
        .projects
        .iter()
        .find(|p| p.id == feature.project_id);
    let name = feature.feature_id.clone().filter(|id| is_feature_id(id));
    json!({
        "key": feature.key,
        "run": run_tag(snapshot, feature),
        "project": project.and_then(|p| last_component(&p.path)),
        "name": name.or_else(|| last_component(&feature.worktree)),
        "category": state.category,
        "label": state.label,
        "status": code_word(state.status.as_deref()),
        "stage": code_word(state.stage.as_deref()),
        "code": code_word(state.reason.as_deref()),
        "attention": state.attention,
        "question": !state.pending_questions.is_empty(),
        "progress": state.progress.map(|p| json!({ "done": p.done, "total": p.total })),
        "times": {
            "run_started_at": time(state.times.run_started_at),
            "state_since": time(state.times.state_since),
            "last_activity_at": time(state.times.last_activity_at),
        },
        "finished": state.finished.as_ref().map(|f| json!({
            "result": f.result,
            "at": time(f.at),
            "source_applied": f.source_applied,
        })),
    })
}

/// The answer to a detail request for the run `run` of the feature `key`.
pub fn detail_text(key: &str, run: &str, cost: &Value, history: Option<&[HistoryEntry]>) -> String {
    let entry = |e: &HistoryEntry| {
        json!({
            "at": time(e.at),
            "stage": code_word(e.stage.as_deref()),
            "status": code_word(e.status.as_deref()),
        })
    };
    let history = history.map(|entries| entries.iter().map(entry).collect::<Vec<_>>());
    json!({ "key": key, "run": run, "cost": shown_cost(cost), "history": history }).to_string()
}

/// The cost fields the phone page shows, each only in its own type.
fn shown_cost(cost: &Value) -> Value {
    let word = |value: &Value| json!(code_word(value.as_str()));
    let numbers = |from: &Value, names: &[&str]| -> Map<String, Value> {
        let number = |name: &&str| {
            let value = from.get(*name).filter(|v| v.is_number())?;
            Some((name.to_string(), value.clone()))
        };
        names.iter().filter_map(number).collect()
    };
    let main = &cost["main_orchestrator"];
    let mut shown_main = numbers(
        main,
        &[
            "estimated_cost_usd",
            "estimated_observed_requests",
            "cost_unknown_requests",
        ],
    );
    shown_main.insert("status".into(), word(&main["status"]));
    let mut shown = numbers(
        cost,
        &[
            "reported_cost_usd",
            "estimated_cost_usd",
            "cost_unknown_invocations",
            "incomplete_invocations",
            "partial_cost_invocations",
            "usage_unobserved_invocations",
            "reported_observed_invocations",
            "estimated_observed_invocations",
        ],
    );
    shown.insert("status".into(), word(&cost["status"]));
    shown.insert("main_orchestrator".into(), shown_main.into());
    // Both come from file times, not from the text of a record.
    shown.insert("aggregated_at".into(), cost["aggregated_at"].clone());
    shown.insert("stale".into(), cost["stale"].clone());
    if let Some(total) = cost.get("feature_total") {
        let mut shown_total = numbers(
            total,
            &[
                "confirmed_cost_usd",
                "child_confirmed_cost_usd",
                "parent_confirmed_cost_usd",
                "explore_confirmed_cost_usd",
            ],
        );
        if let Some(complete) = total["complete"].as_bool() {
            shown_total.insert("complete".into(), complete.into());
        }
        let reasons = total["incomplete_reasons"].as_array().into_iter().flatten();
        let reasons: Vec<&str> = reasons.filter_map(|r| code_word(r.as_str())).collect();
        shown_total.insert("incomplete_reasons".into(), json!(reasons));
        let excluded: Map<String, Value> = [
            "parent_shared",
            "parent_unattributed_in_window",
            "explore_shared",
            "explore_unattributed",
        ]
        .into_iter()
        .map(|name| {
            let block = numbers(
                &total["excluded"][name],
                &["requests", "estimated_cost_usd", "cost_unknown_requests"],
            );
            (name.to_string(), block.into())
        })
        .collect();
        shown_total.insert("excluded".into(), excluded.into());
        shown.insert("feature_total".into(), shown_total.into());
    }
    if let Some(explore) = cost.get("explore") {
        let agents = numbers(&explore["agents"], &["linked"]);
        shown.insert(
            "explore".into(),
            json!({ "status": word(&explore["status"]), "agents": agents }),
        );
    }
    shown.into()
}

fn time(at: Option<SystemTime>) -> Option<String> {
    at.map(format_local)
}

fn last_component(path: &Path) -> Option<String> {
    path.file_name()
        .map(OsStr::to_string_lossy)
        .map(|n| n.into_owned())
}

/// The characters the runner allows in a feature id, so no path passes.
fn is_feature_id(text: &str) -> bool {
    text.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

/// Records are free text; only a short code word passes.
fn code_word(text: Option<&str>) -> Option<&str> {
    text.filter(|t| (1..=CODE_MAX).contains(&t.len()) && is_feature_id(t))
}

/// Opaque identity of the run a feature shows; None when its records do not identify the run or this
/// observation could not read them and shows the state of an earlier one.
pub fn run_tag(snapshot: &Snapshot, feature: &FeatureView) -> Option<String> {
    let run_id = feature.state.run_id.as_ref()?;
    if feature.last_good_at != Some(snapshot.observed_at) {
        return None;
    }
    let mut hasher = DefaultHasher::new();
    (&snapshot.home, &feature.key, run_id).hash(&mut hasher);
    Some(format!("{:016x}", hasher.finish()))
}
