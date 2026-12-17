//! Cost and recent log of the one feature whose detail is open (DES-010). Never part of Observer::observe.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read as _, Seek as _, SeekFrom};
use std::os::unix::fs::MetadataExt as _;
use std::path::PathBuf;

use serde_json::{Value, json};

use crate::observe::Snapshot;
use crate::time::format_local;

const MAX_BYTES: u64 = 65536;
const MAX_LINES: usize = 200;

fn state_dir(snapshot: &Snapshot, key: &str) -> Option<PathBuf> {
    let feature = snapshot.features.iter().find(|f| f.key == key)?;
    Some(feature.worktree.join(&feature.work_dir))
}

/// usage-summary.json of that feature; a missing or unreadable file is {status: NOT_AGGREGATED}, never 0 dollars.
/// None for a key the snapshot does not hold.
pub fn feature_cost(snapshot: &Snapshot, key: &str) -> Option<Value> {
    let dir = state_dir(snapshot, key)?;
    let summary_path = dir.join("usage-summary.json");
    let summary = fs::read(&summary_path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .filter(Value::is_object);
    let aggregated = fs::metadata(&summary_path).and_then(|m| m.modified()).ok();
    let (Some(summary), Some(aggregated)) = (summary, aggregated) else {
        return Some(json!({ "status": "NOT_AGGREGATED" }));
    };
    let stale = fs::metadata(dir.join("usage.jsonl"))
        .and_then(|m| m.modified())
        .is_ok_and(|usage| usage > aggregated);
    let field = |value: Option<&Value>, name: &str| {
        value
            .and_then(|v| v.get(name))
            .cloned()
            .unwrap_or(Value::Null)
    };
    let main = summary.get("main_orchestrator");
    let attributed = main.and_then(|m| m.get("attributed"));
    let main_estimate = match field(attributed, "total_estimated_cost_usd") {
        Value::Null => field(attributed, "estimated_cost_usd"),
        total => total,
    };
    Some(json!({
        "status": "AGGREGATED",
        "reported_cost_usd": field(Some(&summary), "reported_cost_usd"),
        "estimated_cost_usd": field(Some(&summary), "estimated_cost_usd"),
        "cost_unknown_invocations": field(Some(&summary), "cost_unknown_invocations"),
        "usage_unobserved_invocations": field(Some(&summary), "usage_unobserved_invocations"),
        "main_orchestrator": {
            "status": field(main, "status"),
            "estimated_cost_usd": main_estimate,
        },
        "aggregated_at": format_local(aggregated),
        "stale": stale,
    }))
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
    /// The first read and any read after a shrink or inode change return at most the last 64 KiB
    /// trimmed to whole lines and at most 200 lines; later reads return only appended bytes, capped at 64 KiB.
    pub fn read(&mut self, snapshot: &Snapshot, key: &str) -> Option<LogChunk> {
        let path = state_dir(snapshot, key)?.join("live.log");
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
