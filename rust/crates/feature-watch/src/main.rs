use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::SystemTime;

use feature_watch_core::home::resolve_home;
use feature_watch_core::observe::Observer;
use feature_watch_core::registry::{self, AddedVia};
use feature_watch_core::time::parse_rfc3339;

const KIND: &str = "feature-watch";
const EXIT_FAILED: u8 = 1;
const EXIT_USAGE: u8 = 2;
const USAGE: &str = "사용: feature-watch --runtime-info | register --via INIT|RUN|APP (--path <dir> | --worktree <dir> --work-dir <dir>) | set-work-dir --project <dir> --work-dir <dir> | snapshot --json";

fn diag(m: &str) {
    eprintln!("[feature-watch] {m}");
}

#[derive(Default)]
struct Options {
    via: Option<String>,
    path: Option<PathBuf>,
    project: Option<PathBuf>,
    worktree: Option<PathBuf>,
    work_dir: Option<String>,
}

fn options(args: &[OsString]) -> Option<Options> {
    let mut opts = Options::default();
    let mut rest = args.iter();
    while let Some(flag) = rest.next() {
        let value = rest.next()?;
        match flag.to_str()? {
            "--via" => opts.via = Some(value.to_str()?.to_string()),
            "--path" => opts.path = Some(PathBuf::from(value)),
            "--project" => opts.project = Some(PathBuf::from(value)),
            "--worktree" => opts.worktree = Some(PathBuf::from(value)),
            "--work-dir" => opts.work_dir = Some(value.to_str()?.to_string()),
            _ => return None,
        }
    }
    Some(opts)
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    if let [flag] = args.as_slice()
        && flag == "--runtime-info"
    {
        return match feature_runtime_core::print_runtime_info(KIND, &[]) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                diag(&e.to_string());
                ExitCode::from(EXIT_FAILED)
            }
        };
    }
    let home = resolve_home();
    if let [command, flag] = args.as_slice()
        && command == "snapshot"
        && flag == "--json"
    {
        // FEATURE_WATCH_NOW (RFC 3339) fixes the observation clock for tests.
        let now = std::env::var("FEATURE_WATCH_NOW")
            .ok()
            .and_then(|text| parse_rfc3339(&text))
            .unwrap_or_else(SystemTime::now);
        if let Err(e) = registry::load(&home) {
            diag(&e);
            return ExitCode::from(EXIT_FAILED);
        }
        println!("{}", Observer::new(home).observe(now).to_json());
        return ExitCode::SUCCESS;
    }
    let command = args.first().and_then(|a| a.to_str());
    let opts = options(args.get(1..).unwrap_or_default());
    let result = match (command, opts) {
        (
            Some("register"),
            Some(Options {
                via: Some(via),
                path,
                project: None,
                worktree,
                work_dir,
            }),
        ) => {
            let Some(via) = AddedVia::parse(&via) else {
                diag(USAGE);
                return ExitCode::from(EXIT_USAGE);
            };
            let hint = worktree.zip(work_dir);
            let path = match (path, &hint) {
                (Some(path), _) => path,
                (None, Some((worktree, work_dir))) => registry::origin_root(worktree, work_dir),
                (None, None) => {
                    diag(USAGE);
                    return ExitCode::from(EXIT_USAGE);
                }
            };
            registry::register(&home, &path, via, hint)
                .map(|registered| println!("{}", registered.outcome.as_str()))
                .map_err(|e| e.to_string())
        }
        (
            Some("set-work-dir"),
            Some(Options {
                via: None,
                path: None,
                project: Some(path),
                worktree: None,
                work_dir: Some(work_dir),
            }),
        ) => registry::set_work_dir(&home, &path, &work_dir),
        _ => {
            diag(USAGE);
            return ExitCode::from(EXIT_USAGE);
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            diag(&e);
            ExitCode::from(EXIT_FAILED)
        }
    }
}
