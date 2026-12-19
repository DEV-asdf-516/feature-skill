use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use feature_watch_core::registry::{self, AddedVia, RegisterOutcome, Status};

const BIN: &str = env!("CARGO_BIN_EXE_feature-watch");

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("feature-watch-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    fs::canonicalize(dir).unwrap()
}

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?} in {}", dir.display());
}

fn repo(dir: &Path) -> PathBuf {
    fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q", "-b", "main"]);
    git(
        dir,
        &[
            "-c",
            "user.email=t@t",
            "-c",
            "user.name=t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "init",
        ],
    );
    dir.to_path_buf()
}

fn register_cli(home: &Path, args: &[&str]) -> (bool, String) {
    let out = Command::new(BIN)
        .env("FEATURE_SKILL_HOME", home)
        .arg("register")
        .args(args)
        .output()
        .unwrap();
    (
        out.status.success(),
        String::from_utf8_lossy(&out.stdout).trim().to_string(),
    )
}

#[test]
fn concurrent_registrations_keep_every_entry_and_never_publish_a_partial_file() {
    let root = scratch("concurrent");
    let home = root.join("home");
    let repos: Vec<PathBuf> = (0..8)
        .map(|i| repo(&root.join(format!("저장소 {i}"))))
        .collect();
    let done = AtomicBool::new(false);
    thread::scope(|s| {
        let reader = s.spawn(|| {
            let mut reads = 0;
            while !done.load(Ordering::SeqCst) {
                registry::load(&home).expect("a reader saw a partial projects.json");
                reads += 1;
            }
            reads
        });
        let writers: Vec<_> = repos
            .iter()
            .chain(repos.iter())
            .map(|dir| {
                Command::new(BIN)
                    .env("FEATURE_SKILL_HOME", &home)
                    .args(["register", "--via", "RUN", "--path"])
                    .arg(dir)
                    .stdout(Stdio::null())
                    .spawn()
                    .unwrap()
            })
            .collect();
        for mut writer in writers {
            assert!(writer.wait().unwrap().success());
        }
        done.store(true, Ordering::SeqCst);
        assert!(reader.join().unwrap() > 0);
    });
    let loaded = registry::load(&home).unwrap();
    assert_eq!(loaded.projects.len(), repos.len());
    for dir in &repos {
        assert!(
            loaded.projects.iter().any(|p| p.path == *dir
                && p.git_common_dir == dir.join(".git")
                && p.status == Status::Active
                && p.added_via == AddedVia::Run),
            "missing {}",
            dir.display()
        );
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn run_keeps_a_disconnected_entry_and_app_reactivates_it() {
    let root = scratch("disconnect");
    let home = root.join("home");
    let dir = repo(&root.join("project"));
    assert_eq!(
        registry::register(&home, &dir, AddedVia::Init, None),
        Ok(RegisterOutcome::Added)
    );
    let id = registry::load(&home).unwrap().projects[0].id.clone();
    assert_eq!(id.len(), 16);
    registry::disconnect(&home, &id).unwrap();
    let before = fs::read(home.join("watch/projects.json")).unwrap();

    let (ok, out) = register_cli(&home, &["--via", "RUN", "--path", dir.to_str().unwrap()]);
    assert!(ok);
    assert_eq!(out, "KEPT_DISCONNECTED");
    assert_eq!(
        registry::register(&home, &dir, AddedVia::Init, None),
        Ok(RegisterOutcome::KeptDisconnected)
    );
    assert_eq!(fs::read(home.join("watch/projects.json")).unwrap(), before);

    assert_eq!(
        registry::register(&home, &dir, AddedVia::App, None),
        Ok(RegisterOutcome::Reactivated)
    );
    let loaded = registry::load(&home).unwrap();
    assert_eq!(loaded.projects.len(), 1);
    assert_eq!(loaded.projects[0].status, Status::Active);
    assert_eq!(loaded.projects[0].id, id);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn aliases_and_linked_worktrees_map_to_the_registered_entry() {
    let root = scratch("alias");
    let home = root.join("home");
    let dir = repo(&root.join("project"));
    registry::register(&home, &dir, AddedVia::Init, None).unwrap();

    let link = root.join("link to project");
    std::os::unix::fs::symlink(&dir, &link).unwrap();
    assert_eq!(
        registry::register(&home, &link, AddedVia::Run, None),
        Ok(RegisterOutcome::Refreshed)
    );

    let tree = root.join("피처 트리");
    git(
        &dir,
        &["worktree", "add", "-q", "-b", "f1", tree.to_str().unwrap()],
    );
    fs::create_dir_all(tree.join(".agent-work")).unwrap();
    fs::write(
        tree.join(".agent-work/runtime.json"),
        format!("{{\"origin_root\":{:?}}}", link.to_str().unwrap()),
    )
    .unwrap();
    let (ok, out) = register_cli(
        &home,
        &[
            "--via",
            "RUN",
            "--worktree",
            tree.to_str().unwrap(),
            "--work-dir",
            ".agent-work",
        ],
    );
    assert!(ok);
    assert_eq!(out, "REFRESHED");

    let loaded = registry::load(&home).unwrap();
    assert_eq!(loaded.projects.len(), 1);
    let project = &loaded.projects[0];
    assert_eq!(project.path, dir);
    assert_eq!(project.added_via, AddedVia::Init);
    assert_eq!(
        project.work_dir_hints.get(&tree).map(String::as_str),
        Some(".agent-work")
    );

    registry::set_work_dir(&home, &tree, "custom-work").unwrap();
    assert_eq!(
        registry::load(&home).unwrap().projects[0]
            .work_dir
            .as_deref(),
        Some("custom-work")
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn failures_exit_non_zero_with_one_stderr_line() {
    let root = scratch("failure");
    let home = root.join("home");
    let out = Command::new(BIN)
        .env("FEATURE_SKILL_HOME", &home)
        .args(["register", "--via", "INIT", "--path"])
        .arg(root.join("missing"))
        .output()
        .unwrap();
    assert!(!out.status.success());
    assert!(out.stdout.is_empty());
    assert_eq!(String::from_utf8_lossy(&out.stderr).lines().count(), 1);
    assert!(!home.exists());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn runtime_info_is_the_runtime_self_description() {
    let out = Command::new(BIN).arg("--runtime-info").output().unwrap();
    assert!(out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        "{\"kind\":\"feature-watch\",\"abi\":1,\"generation\":2}\n"
    );
}

#[test]
fn registration_gives_up_on_a_held_lock_instead_of_blocking_the_command() {
    let root = scratch("held-lock");
    let home = root.join("home");
    let dir = repo(&root);
    fs::create_dir_all(home.join("watch")).unwrap();
    let held = fs::File::create(home.join("watch/projects.lock")).unwrap();
    held.lock().unwrap();
    let started = std::time::Instant::now();
    let (ok, _) = register_cli(&home, &["--via", "RUN", "--path", dir.to_str().unwrap()]);
    assert!(!ok);
    assert!(started.elapsed() < std::time::Duration::from_secs(10));
    assert!(!home.join("watch/projects.json").exists());
    held.unlock().unwrap();
    let (ok, out) = register_cli(&home, &["--via", "RUN", "--path", dir.to_str().unwrap()]);
    assert!(ok, "{out}");
    fs::remove_dir_all(root).unwrap();
}
