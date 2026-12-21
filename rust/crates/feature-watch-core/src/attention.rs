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

fn question_key(feature: &FeatureView, question: &str) -> String {
    json!([feature.key, feature.state.run_id, "USER_QUESTION", question]).to_string()
}

impl AttentionTracker {
    /// Marks every current attention event seen without reporting it.
    pub fn prime(&mut self, snapshot: &Snapshot) {
        for f in attention(snapshot) {
            if matches!(f.state.category, "ANSWER_NEEDED" | "ERROR") {
                self.seen.insert(event_key(f));
            }
            self.seen
                .extend(f.state.pending_questions.iter().map(|q| question_key(f, q)));
        }
    }

    /// Independent runner and explicit-question events; each identity is reported once.
    pub fn new_events(&mut self, snapshot: &Snapshot) -> Vec<AttentionEvent> {
        let mut events = Vec::new();
        for f in attention(snapshot) {
            let mut push = |category, label| {
                events.push(AttentionEvent {
                    feature_key: f.key.clone(),
                    project_id: f.project_id.clone(),
                    feature_id: f.feature_id.clone(),
                    category,
                    label,
                });
            };
            if matches!(f.state.category, "ANSWER_NEEDED" | "ERROR")
                && self.seen.insert(event_key(f))
                && (f.state.category == "ERROR" || f.state.pending_questions.is_empty())
            {
                push(f.state.category, f.state.label.clone());
            }
            for q in &f.state.pending_questions {
                if self.seen.insert(question_key(f, q)) {
                    push("USER_QUESTION", "새 사용자 질문".into());
                }
            }
        }
        events
    }
}
