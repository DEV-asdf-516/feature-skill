use super::*;

struct Quiet;
impl Handler for Quiet {}

fn scratch(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("fcas-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[tokio::test]
async fn log_write_failure_wakes_an_idle_pump() {
    let dir = scratch("log-wake");
    let mut srv = Server::new(
        "sleep".into(),
        vec!["30".into()],
        dir.to_str().unwrap().into(),
        ["/dev/null", "/dev/null", "/dev/null"],
        None,
    );
    srv.start().unwrap();
    // The failure is latched off the owner thread while pump already waits, as a writer thread does.
    let failure = srv.log_saturated.clone();
    let writer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(200));
        failure.latch("events log write failed: injected".to_string());
    });
    let woke = tokio::time::timeout(Duration::from_secs(5), srv.pump(&mut Quiet, None)).await;
    writer.join().unwrap();
    let failure = srv.log_saturation();
    srv.shutdown(&mut Quiet, 1.0).await;
    let _ = std::fs::remove_dir_all(&dir);
    assert!(woke.is_ok(), "pump kept waiting after the log failed");
    assert_eq!(
        failure.as_deref(),
        Some("events log write failed: injected")
    );
}

#[tokio::test]
async fn expired_rpc_deadline_wins_over_a_ready_event_queue() {
    let mut srv = Server::new(
        "unused".into(),
        vec![],
        ".".into(),
        ["/dev/null", "/dev/null", "/dev/null"],
        None,
    );
    let (tx, rx) = mpsc::channel::<Event>(64);
    for _ in 0..64 {
        tx.try_send(Event::Lines(vec![Line::Bytes(b"not json".to_vec())]))
            .unwrap();
    }
    srv.rx = Some(rx);
    let id = srv
        .send("never/answered", JsValue::Null, 1.0, None, Waiter::Await)
        .unwrap();
    tokio::time::sleep(Duration::from_millis(5)).await;
    srv.pump(&mut Quiet, None).await;
    let res = srv
        .done
        .remove(&id)
        .expect("the RPC deadline waited behind ready events");
    assert_eq!(res.unwrap_err().kind, "RPC_TIMEOUT");
}

#[tokio::test]
async fn child_reaped_before_its_exit_event_is_not_signalled() {
    let dir = scratch("reaped");
    let mut srv = Server::new(
        "true".into(),
        vec![],
        dir.to_str().unwrap().into(),
        ["/dev/null", "/dev/null", "/dev/null"],
        None,
    );
    srv.start().unwrap();
    // No pump runs, so the wait task reaps the child but the owner never sees its Exit event: the window where a stored PID could be reused.
    let until = Instant::now() + Duration::from_secs(10);
    let child = srv.child.clone().expect("child kept");
    while child.lock().unwrap().id().is_some() && Instant::now() < until {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let _ = std::fs::remove_dir_all(&dir);
    assert!(child.lock().unwrap().id().is_none(), "child was not reaped");
    assert!(srv.process_exit.is_none() && srv.exited.is_none());
    assert!(!srv.kill_with(libc::SIGKILL), "signalled a reaped PID");
}

#[test]
fn log_queue_saturates_at_the_pending_byte_bound() {
    let (tx, rx) = std_mpsc::channel::<Vec<u8>>();
    let saturated = Arc::new(LogFailure::default());
    let queue = LogQueue {
        name: "events",
        tx,
        pending: Arc::new(AtomicUsize::new(0)),
        saturated: saturated.clone(),
    };
    assert!(queue.send(vec![0; MAX_LINE_BYTES - 1]));
    assert!(queue.send(vec![0; 1]));
    assert!(!queue.send(vec![0; 1]));
    assert_eq!(rx.try_iter().count(), 2);
    assert_eq!(
        saturated.get().as_deref(),
        Some(format!("events log saturated: {MAX_LINE_BYTES} bytes pending").as_str())
    );
}

#[test]
fn writer_blocked_on_a_full_pipe_is_stopped_and_joined() {
    let path = std::env::temp_dir().join(format!("fcas-log-fifo-{}", std::process::id()));
    let c_path = std::ffi::CString::new(path.to_str().unwrap()).unwrap();
    // SAFETY: plain mkfifo(2) on a path this test owns.
    assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
    // The reader is open but never read, so the pipe fills and the writer would block in write(2).
    let _reader = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&path)
        .unwrap();
    let failed = Arc::new(LogFailure::default());
    let stop = Arc::new(AtomicBool::new(false));
    let (queue, writer) =
        spawn_log_writer("events", path.to_str().unwrap(), &failed, &stop).unwrap();
    assert!(queue.send(vec![b'x'; 1024 * 1024]));
    std::thread::sleep(Duration::from_millis(200));
    let started = Instant::now();
    stop.store(true, Ordering::SeqCst);
    writer.join().unwrap();
    let _ = std::fs::remove_file(&path);
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(
        failed.get().as_deref(),
        Some("events log did not drain within the shutdown budget")
    );
}

#[test]
fn stop_log_writers_joins_cooperative_writers() {
    let stop = Arc::new(AtomicBool::new(false));
    let failed = LogFailure::default();
    let seen = stop.clone();
    let waiting = std::thread::spawn(move || {
        while !seen.load(Ordering::SeqCst) {
            std::thread::sleep(LOG_POLL);
        }
    });
    stop_log_writers(
        vec![waiting],
        &stop,
        &failed,
        Instant::now() + Duration::from_secs(1),
    );
    assert!(failed.get().is_none());
}

#[test]
fn writer_stuck_in_a_write_is_latched_at_the_deadline() {
    let stop = AtomicBool::new(false);
    let failed = LogFailure::default();
    let stuck = std::thread::spawn(|| std::thread::sleep(Duration::from_secs(3)));
    let started = Instant::now();
    stop_log_writers(
        vec![stuck],
        &stop,
        &failed,
        Instant::now() + Duration::from_millis(200),
    );
    assert!(started.elapsed() < Duration::from_secs(1));
    assert_eq!(
        failed.get().as_deref(),
        Some("log writer did not stop within the shutdown budget")
    );
}

#[test]
fn log_open_failure_is_latched() {
    let failed = Arc::new(LogFailure::default());
    assert!(
        spawn_log_writer(
            "events",
            "/nonexistent-dir/events.log",
            &failed,
            &Arc::new(AtomicBool::new(false))
        )
        .is_none()
    );
    let text = failed.get().unwrap();
    assert!(text.starts_with("events log open failed: "), "{text}");
}

#[test]
fn log_writer_is_joined_after_its_queue_is_dropped() {
    let failed = Arc::new(LogFailure::default());
    let path = std::env::temp_dir().join(format!("feature-log-join-{}", std::process::id()));
    let (queue, writer) = spawn_log_writer(
        "sent",
        path.to_str().unwrap(),
        &failed,
        &Arc::new(AtomicBool::new(false)),
    )
    .expect("log opens");
    assert!(queue.send(b"line\n".to_vec()));
    drop(queue);
    writer.join().expect("writer joins");
    assert_eq!(std::fs::read(&path).unwrap(), b"line\n");
    assert!(failed.get().is_none());
}

#[test]
fn log_writer_stops_with_its_queue_still_open() {
    let failed = Arc::new(LogFailure::default());
    let stop = Arc::new(AtomicBool::new(false));
    let path = std::env::temp_dir().join(format!("feature-log-stop-{}", std::process::id()));
    let (queue, writer) =
        spawn_log_writer("stderr", path.to_str().unwrap(), &failed, &stop).expect("log opens");
    stop.store(true, Ordering::SeqCst);
    writer.join().expect("writer joins while the queue is open");
    drop(queue);
}
