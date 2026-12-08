//! Journal: the turn record owner — load, ownership check, transition, patch and atomic save.

use std::io::Write as _;
use std::os::unix::fs::OpenOptionsExt as _;

use feature_runtime_core::{JsObject, JsValue, parse_lenient, stringify};

use crate::js::{get, js, jstr, now_iso, obj, same, tostr};

pub struct JournalError {
    pub code: Option<String>,
    pub message: String,
}

impl JournalError {
    /// `e.code || e.message`.
    pub fn short(&self) -> String {
        self.code.clone().unwrap_or_else(|| self.message.clone())
    }
}

fn io_error(e: &std::io::Error, syscall: &str, path: &str) -> JournalError {
    JournalError {
        code: Some(crate::js::errno_name(e)),
        message: crate::js::fs_message(e, syscall, path),
    }
}

/// writeAtomic: "<file>.tmp-<pid>" created 0600, written, fsynced and renamed.
pub fn write_atomic(file: &str, bytes: &[u8]) -> Result<(), JournalError> {
    let tmp = format!("{file}.tmp-{}", std::process::id());
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .map_err(|e| io_error(&e, "open", &tmp))?;
    f.write_all(bytes)
        .and_then(|()| f.sync_all())
        .map_err(|e| io_error(&e, "write", &tmp))?;
    drop(f);
    std::fs::rename(&tmp, file).map_err(|e| io_error(&e, "rename", &tmp))
}

pub struct Journal {
    file: String,
    pub rec: JsObject,
}

pub enum LoadError {
    /// JSON.parse or the read failed; the text is the fatal diagnostic.
    Fatal(String),
    /// The record is valid JSON but not an object; it is never PREPARED.
    NotObject,
}

impl Journal {
    pub fn load(file: &str) -> Result<Journal, LoadError> {
        let bytes = std::fs::read(file).map_err(|e| {
            LoadError::Fatal(format!(
                "Error: {}",
                crate::js::fs_message(&e, "open", file)
            ))
        })?;
        let text = String::from_utf8_lossy(&bytes);
        match parse_lenient(&text) {
            Ok(JsValue::Object(rec)) => Ok(Journal {
                file: file.to_string(),
                rec,
            }),
            Ok(JsValue::Null) => Err(LoadError::Fatal(
                "TypeError: Cannot read properties of null (reading 'state')".into(),
            )),
            Ok(_) => Err(LoadError::NotObject),
            Err(()) => Err(LoadError::Fatal(format!(
                "SyntaxError: {file}: Unexpected token in JSON"
            ))),
        }
    }

    pub fn value(&self) -> JsValue {
        JsValue::Object(self.rec.clone())
    }

    pub fn field(&self, key: &str) -> Option<&JsValue> {
        self.rec.get(&js(key))
    }

    pub fn set(&mut self, key: &str, v: JsValue) {
        self.rec.insert(js(key), v);
    }

    /// save: the on-disk invocation_id must still be this call's, then an atomic rewrite.
    pub fn save(&self) -> Result<(), JournalError> {
        let on_disk = std::fs::read(&self.file)
            .ok()
            .and_then(|b| parse_lenient(&String::from_utf8_lossy(&b)).ok())
            .map_or(Some(JsValue::Null), |v| match v {
                JsValue::Null => Some(JsValue::Null),
                v => get(Some(&v), "invocation_id").cloned(),
            });
        let mine = self.field("invocation_id");
        if !same(on_disk.as_ref(), mine) {
            return Err(JournalError {
                code: Some("JOURNAL_OWNERSHIP_LOST".into()),
                message: format!(
                    "호출 기록의 소유가 바뀌었다(디스크 {} / 이 호출 {})",
                    tostr(on_disk.as_ref()).to_utf8_lossy(),
                    tostr(mine).to_utf8_lossy()
                ),
            });
        }
        let text = format!("{}\n", stringify(&self.value(), Some(2)).to_utf8_lossy());
        write_atomic(&self.file, text.as_bytes())
    }

    /// The in-memory part of transition: state, updated_at and the history entry.
    pub fn mark(&mut self, state: &str) -> Result<(), JournalError> {
        let at = now_iso();
        self.set("state", jstr(state));
        self.set("updated_at", jstr(&at));
        let entry = obj(vec![("state", jstr(state)), ("at", jstr(&at))]);
        match self.rec.get(&js("history")) {
            Some(JsValue::Array(items)) => {
                let mut items = items.clone();
                items.push(entry);
                self.set("history", JsValue::Array(items));
            }
            v if crate::js::truthy(v) => {
                return Err(JournalError {
                    code: None,
                    message: "this.rec.history.push is not a function".into(),
                });
            }
            _ => self.set("history", JsValue::Array(vec![entry])),
        }
        Ok(())
    }

    pub fn touch(&mut self) {
        self.set("updated_at", jstr(&now_iso()));
    }
}
