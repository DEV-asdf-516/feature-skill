//! Files of the worktree or the baseline tree that the checks read.

use super::*;

#[derive(Clone)]
pub(super) enum FileState {
    Ok(Vec<u8>),
    Missing,
    Outside,
}

/// What a path names in the worktree or the baseline tree. A symlink is a file, as in a git tree.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum TreeEntry {
    Absent,
    File,
    Other,
}

pub(super) struct Files {
    root: PathBuf,
    baseline: Option<String>,
    cache: HashMap<String, FileState>,
}

impl Files {
    pub(super) fn new(worktree: &OsString, baseline: Option<String>) -> Result<Files, Failure> {
        let root = std::fs::canonicalize(worktree)
            .map_err(|e| env(format!("worktree {}: {e}", worktree.to_string_lossy())))?;
        Ok(Files {
            root,
            baseline,
            cache: HashMap::new(),
        })
    }

    fn git(&self, args: &[&str]) -> Result<Vec<u8>, Failure> {
        let out = Command::new("git")
            .arg("-C")
            .arg(&self.root)
            .args(args)
            .stdin(std::process::Stdio::null())
            .output()
            .map_err(|e| env(format!("git {}: {e}", args.join(" "))))?;
        if !out.status.success() {
            return Err(env(format!(
                "git {}: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            )));
        }
        Ok(out.stdout)
    }

    pub(super) fn state(&mut self, rel: &str) -> Result<FileState, Failure> {
        if let Some(s) = self.cache.get(rel) {
            return Ok(s.clone());
        }
        let abs = self.root.join(rel);
        let mut probe = abs.clone();
        while probe != self.root && std::fs::symlink_metadata(&probe).is_err() {
            probe = probe.parent().map(Path::to_path_buf).unwrap_or_default();
        }
        let real = std::fs::canonicalize(&probe).ok();
        let result = if real.as_ref().is_some_and(|r| !r.starts_with(&self.root)) {
            FileState::Outside
        } else if let Some(base) = self.baseline.clone() {
            let listing = self.git(&["ls-tree", "-z", &base, "--", rel])?;
            let mode = listing.split(|&b| b == b' ').next().unwrap_or_default();
            let entry_ok = regex(r"^([0-9]+) [a-z]+ [0-9a-f]+\t", "")
                .find(&String::from_utf8_lossy(&listing))
                .is_some();
            if entry_ok && (mode == b"100644" || mode == b"100755") {
                FileState::Ok(self.git(&["cat-file", "-p", &format!("{base}:{rel}")])?)
            } else {
                FileState::Missing
            }
        } else {
            match real {
                Some(r) if probe == abs && r.is_file() => {
                    std::fs::read(&r).map_or(FileState::Missing, FileState::Ok)
                }
                _ => FileState::Missing,
            }
        };
        self.cache.insert(rel.to_string(), result.clone());
        Ok(result)
    }

    /// The entry of any type at `rel`; state() reports only regular files.
    pub(super) fn entry(&self, rel: &str) -> Result<TreeEntry, Failure> {
        let Some(base) = &self.baseline else {
            return Ok(match std::fs::symlink_metadata(self.root.join(rel)) {
                Err(_) => TreeEntry::Absent,
                Ok(m) if m.is_dir() => TreeEntry::Other,
                Ok(_) => TreeEntry::File,
            });
        };
        let listing = self.git(&["ls-tree", "-z", base, "--", &format!(":(literal){rel}")])?;
        let mode = listing.split(|&b| b == b' ').next().unwrap_or_default();
        Ok(match mode {
            b"" => TreeEntry::Absent,
            b"100644" | b"100755" | b"120000" => TreeEntry::File,
            _ => TreeEntry::Other,
        })
    }
}

pub(super) fn canonical_path(p: &JsString, allow_trailing_slash: bool) -> bool {
    let mut q = p.0.as_slice();
    if allow_trailing_slash && q.last() == Some(&u16::from(b'/')) {
        q = &q[..q.len() - 1];
    }
    !q.is_empty()
        && q.split(|&u| u == u16::from(b'/'))
            .all(|seg| !seg.is_empty() && seg != [0x2e] && seg != [0x2e, 0x2e])
}

pub(super) fn line_count(bytes: &[u8]) -> usize {
    let n = bytes.iter().filter(|&&b| b == b'\n').count();
    if bytes.last().is_some_and(|&b| b != b'\n') {
        n + 1
    } else {
        n
    }
}
