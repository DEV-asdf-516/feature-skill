//! New attention events (DES-016): each ANSWER_NEEDED or ERROR occurrence is reported once.

use std::collections::HashSet;
use std::time::UNIX_EPOCH;

use serde_json::json;

use crate::observe::{FeatureView, Snapshot};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AttentionEvent {
    pub feature_key: String,
    pub project_id: String,
    pub feature_id: Option<String>,
    pub category: &'static str,
    pub label: String,
}

/// The set of attention event keys already seen.
#[derive(Default)]
pub struct AttentionTracker {
    seen: HashSet<String>,
}

/// (feature key, run id, wait identity) for a record-backed ANSWER_NEEDED wait,
/// otherwise (feature key, run id, state_since, status, reason).
fn event_key(feature: &FeatureView) -> String {
    let state = &feature.state;
    match (state.category, &state.wait_identity) {
        ("ANSWER_NEEDED", Some(wait)) => json!([feature.key, state.run_id, wait]).to_string(),
        _ => {
            let since = state
                .times
                .state_since
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs());
            json!([feature.key, state.run_id, since, state.status, state.reason]).to_string()
        }
    }
}

fn attention(snapshot: &Snapshot) -> impl Iterator<Item = &FeatureView> {
    snapshot.features.iter().filter(|f| f.state.attention)
}

impl AttentionTracker {
    /// Marks every current attention event seen without reporting it.
    pub fn prime(&mut self, snapshot: &Snapshot) {
        self.seen.extend(attention(snapshot).map(event_key));
    }

    /// ANSWER_NEEDED and ERROR events not seen yet; they are marked seen.
    pub fn new_events(&mut self, snapshot: &Snapshot) -> Vec<AttentionEvent> {
        attention(snapshot)
            .filter(|f| self.seen.insert(event_key(f)))
            .map(|f| AttentionEvent {
                feature_key: f.key.clone(),
                project_id: f.project_id.clone(),
                feature_id: f.feature_id.clone(),
                category: f.state.category,
                label: f.state.label.clone(),
            })
            .collect()
    }
}
