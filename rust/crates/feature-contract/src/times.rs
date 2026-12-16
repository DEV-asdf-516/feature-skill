use std::ffi::OsString;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::MetadataExt as _;

use crate::{Failure, parse_args};

const USAGE: &str = "usage: times [--pid <pid>] [<file>...]";

/// `times [--pid <pid>] [<file>...]`: raw kernel start time of the pid and modification time of each file.
pub(crate) fn run(args: &[OsString]) -> Result<Vec<u8>, Failure> {
    let (opts, files) = parse_args(args, &[("pid", false)])?;
    let pid = opts.value("pid").map(parse_pid).transpose()?;
    if pid.is_none() && files.is_empty() {
        return Err(Failure::Env(USAGE.to_string()));
    }
    let mut out = Vec::new();
    if let Some(pid) = pid {
        match process_start(pid) {
            Some((sec, usec)) => {
                out.extend_from_slice(format!("start\t{sec}\t{usec}\n").as_bytes())
            }
            None => out.extend_from_slice(b"start\tunavailable\n"),
        }
    }
    for file in &files {
        match std::fs::metadata(file) {
            Ok(meta) => out.extend_from_slice(
                format!("mtime\t{}\t{}\t", meta.mtime(), meta.mtime_nsec()).as_bytes(),
            ),
            Err(_) => out.extend_from_slice(b"mtime\tunreadable\t"),
        }
        out.extend_from_slice(file.as_bytes());
        out.push(b'\n');
    }
    Ok(out)
}

fn parse_pid(text: &OsString) -> Result<i32, Failure> {
    let text = text.to_string_lossy();
    let pid = text
        .bytes()
        .all(|b| b.is_ascii_digit())
        .then(|| text.parse::<i32>().ok())
        .flatten()
        .filter(|pid| *pid >= 1);
    pid.ok_or_else(|| Failure::Env(format!("invalid --pid {text} ({USAGE})")))
}

#[cfg(target_os = "macos")]
fn process_start(pid: i32) -> Option<(u64, u64)> {
    let size = std::mem::size_of::<libc::proc_bsdinfo>();
    // SAFETY: proc_bsdinfo is plain old data, so the all-zero value is valid.
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    // SAFETY: the buffer points at one proc_bsdinfo and the size passed is exactly its size.
    let written = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            (&raw mut info).cast(),
            libc::c_int::try_from(size).ok()?,
        )
    };
    let complete = usize::try_from(written).is_ok_and(|n| n == size);
    (complete && info.pbi_start_tvsec > 0 && info.pbi_start_tvusec < 1_000_000)
        .then_some((info.pbi_start_tvsec, info.pbi_start_tvusec))
}

#[cfg(not(target_os = "macos"))]
fn process_start(_pid: i32) -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, SystemTime};

    fn output(args: &[&str]) -> String {
        let args: Vec<OsString> = args.iter().map(OsString::from).collect();
        match run(&args) {
            Ok(out) => String::from_utf8(out).expect("utf-8"),
            Err(_) => panic!("times failed for {args:?}"),
        }
    }

    #[test]
    fn own_pid_has_a_start_and_a_reaped_pid_has_none() {
        let own = output(&["--pid", &std::process::id().to_string()]);
        let mut child = std::process::Command::new("true").spawn().expect("spawn");
        let reaped_pid = child.id().to_string();
        child.wait().expect("wait");
        let reaped = output(&["--pid", &reaped_pid]);
        assert_eq!(reaped, "start\tunavailable\n");
        if !cfg!(target_os = "macos") {
            assert_eq!(own, "start\tunavailable\n");
            return;
        }
        let fields: Vec<&str> = own.trim_end_matches('\n').split('\t').collect();
        let [label, sec, usec] = fields.as_slice() else {
            panic!("unexpected start line {own:?}");
        };
        assert_eq!(*label, "start");
        assert!(sec.parse::<u64>().expect("sec") > 0);
        assert!(usec.parse::<u64>().expect("usec") < 1_000_000);
    }

    #[test]
    fn file_times_are_exact_and_a_missing_file_is_unreadable() {
        let dir = std::env::temp_dir();
        let file = dir.join(format!("feature-contract-times-{}", std::process::id()));
        let missing = dir.join(format!(
            "feature-contract-times-missing-{}",
            std::process::id()
        ));
        let handle = std::fs::File::create(&file).expect("create");
        let set = SystemTime::UNIX_EPOCH + Duration::new(1_700_000_000, 123_456_789);
        handle.set_modified(set).expect("set mtime");
        let file_text = file.to_str().expect("utf-8 path");
        let missing_text = missing.to_str().expect("utf-8 path");
        let out = output(&[file_text, missing_text]);
        std::fs::remove_file(&file).expect("remove");
        assert_eq!(
            out,
            format!(
                "mtime\t1700000000\t123456789\t{file_text}\nmtime\tunreadable\t{missing_text}\n"
            )
        );
    }

    #[test]
    fn malformed_pid_and_no_arguments_are_usage_errors() {
        for args in [
            &["--pid", "abc"][..],
            &["--pid", "0"],
            &["--pid", "+1"],
            &[],
        ] {
            let args: Vec<OsString> = args.iter().map(OsString::from).collect();
            assert!(matches!(run(&args), Err(Failure::Env(_))), "{args:?}");
        }
    }
}
