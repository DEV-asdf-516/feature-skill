//! Cost and recent log of the one feature whose detail is open (DES-010). Never part of Observer::observe.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read as _, Seek as _, SeekFrom};
use std::os::unix::fs::MetadataExt as _;
use std::path::PathBuf;

use serde_json::{Value, json};

use crate::observe::{Snapshot, foreign_work_dir};
use crate::time::format_local;

const MAX_BYTES: u64 = 65536;
const MAX_LINES: usize = 200;

/// The feature's WORK_DIR; None for a key the snapshot does not hold and Some(None) for a WORK_DIR
/// whose feature record names another worktree, whose cost and log are not this feature's.
fn state_dir(snapshot: &Snapshot, key: &str) -> Option<Option<PathBuf>> {
    let feature = snapshot.features.iter().find(|f| f.key == key)?;
    let foreign = foreign_work_dir(&feature.worktree, &feature.work_dir);
    Some((!foreign).then(|| feature.worktree.join(&feature.work_dir)))
}

/// usage-summary.json of that feature; a missing or unreadable file is {status: NOT_AGGREGATED}, never 0 dollars.
/// None for a key the snapshot does not hold.
pub fn feature_cost(snapshot: &Snapshot, key: &str) -> Option<Value> {
    let Some(dir) = state_dir(snapshot, key)? else {
        return Some(json!({ "status": "NOT_AGGREGATED" }));
    };
    let summary_path = dir.join("usage-summary.json");
    let summary = fs::read(&summary_path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .filter(Value::is_object);
    let aggregated = fs::metadata(&summary_path).and_then(|m| m.modified()).ok();
    let (Some(summary), Some(aggregated)) = (summary, aggregated) else {
        return Some(json!({ "status": "NOT_AGGREGATED" }));
    };
    let stale = ["usage.jsonl", "parent-usage.jsonl"].iter().any(|ledger| {
        fs::metadata(dir.join(ledger))
            .and_then(|m| m.modified())
            .is_ok_and(|usage| usage > aggregated)
    });
    let field = |value: Option<&Value>, name: &str| {
        value
            .and_then(|v| v.get(name))
            .cloned()
            .unwrap_or(Value::Null)
    };
    let main = summary.get("main_orchestrator");
    let attributed = main.and_then(|m| m.get("attributed"));
    // Attributed parent requests (and, in the total, side iterations) with an estimated amount; a
    // 0 total of none is no observation.
    let observed = |block: Option<&Value>, all: &str, unknown: &str| {
        Some(
            field(block, all)
                .as_u64()?
                .saturating_sub(field(block, unknown).as_u64()?),
        )
    };
    let requests = observed(attributed, "requests", "cost_unknown_requests");
    let (main_estimate, observed_requests) = match field(attributed, "total_estimated_cost_usd") {
        Value::Null => (field(attributed, "estimated_cost_usd"), requests),
        total => {
            let auxiliary = attributed.and_then(|a| a.get("auxiliary"));
            let side = observed(auxiliary, "iterations", "cost_unknown_iterations");
            (total, requests.zip(side).map(|(r, s)| r + s))
        }
    };
    let observed_requests = field(attributed, "known_cost_requests")
        .as_u64()
        .or(observed_requests);
    let mut cost = json!({
        "status": "AGGREGATED",
        "reported_cost_usd": field(Some(&summary), "reported_cost_usd"),
        "estimated_cost_usd": field(Some(&summary), "estimated_cost_usd"),
        "cost_unknown_invocations": field(Some(&summary), "cost_unknown_invocations"),
        "incomplete_invocations": field(Some(&summary), "incomplete_invocations"),
        "partial_cost_invocations": field(Some(&summary), "partial_cost_invocations"),
        "cost_unknown_reasons": field(Some(&summary), "cost_unknown_reasons"),
        "usage_unobserved_invocations": field(Some(&summary), "usage_unobserved_invocations"),
        "reported_observed_invocations": field(Some(&summary), "reported_observed_invocations"),
        "estimated_observed_invocations": field(Some(&summary), "estimated_observed_invocations"),
        "main_orchestrator": {
            "status": field(main, "status"),
            "estimated_cost_usd": main_estimate,
            "estimated_observed_requests": observed_requests,
        },
        "aggregated_at": format_local(aggregated),
        "stale": stale,
    });
    if let Some(unknown) = field(attributed, "cost_unknown_requests_including_auxiliary").as_u64() {
        cost["main_orchestrator"]["cost_unknown_requests"] = json!(unknown);
    }
    Some(cost)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogChunk {
    pub text: String,
    /// True when the text replaces what was shown before (first read, shrink or replaced file).
    pub reset: bool,
}

struct Cursor {
    dev: u64,
    ino: u64,
    offset: u64,
}

/// Bounded reader of live.log per feature key.
#[derive(Default)]
pub struct LogTail {
    cursors: HashMap<String, Cursor>,
}

impl LogTail {
    /// Forgets the cursors of features the snapshot no longer shows, so a row that comes back
    /// starts again from the recent tail.
    pub fn retain(&mut self, snapshot: &Snapshot) {
        self.cursors
            .retain(|key, _| snapshot.features.iter().any(|f| f.key == *key));
    }

    /// The first read and any read after a shrink or inode change return at most the last 64 KiB
    /// trimmed to whole lines and at most 200 lines; later reads return only appended bytes, capped at 64 KiB.
    pub fn read(&mut self, snapshot: &Snapshot, key: &str) -> Option<LogChunk> {
        let path = state_dir(snapshot, key)??.join("live.log");
        let Some((mut file, meta)) = File::open(&path)
            .ok()
            .and_then(|f| f.metadata().ok().map(|m| (f, m)))
        else {
            self.cursors.remove(key);
            return None;
        };
        let (dev, ino, size) = (meta.dev(), meta.ino(), meta.len());
        let resume = self
            .cursors
            .get(key)
            .filter(|c| c.dev == dev && c.ino == ino && c.offset <= size)
            .map(|c| c.offset);
        let start = resume.unwrap_or(size.saturating_sub(MAX_BYTES));
        let mut bytes = Vec::new();
        file.seek(SeekFrom::Start(start)).ok()?;
        file.take(MAX_BYTES).read_to_end(&mut bytes).ok()?;
        self.cursors.insert(
            key.to_string(),
            Cursor {
                dev,
                ino,
                offset: start + bytes.len() as u64,
            },
        );
        if resume.is_some() {
            return Some(LogChunk {
                text: String::from_utf8_lossy(&bytes).into_owned(),
                reset: false,
            });
        }
        let whole = if start == 0 {
            &bytes[..]
        } else {
            bytes
                .iter()
                .position(|b| *b == b'\n')
                .map_or(&[][..], |i| &bytes[i + 1..])
        };
        let lines: Vec<&[u8]> = whole.split_inclusive(|b| *b == b'\n').collect();
        let kept = lines[lines.len().saturating_sub(MAX_LINES)..].concat();
        Some(LogChunk {
            text: String::from_utf8_lossy(&kept).into_owned(),
            reset: true,
        })
    }
}
