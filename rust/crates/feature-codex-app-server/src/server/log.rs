//! Log writers of the server: a bounded queue per log file, written on its own thread so a full
//! pipe never blocks the owner, with the first failure latched for the caller to report.

use super::*;

const LOG_WRITE_SLICE: usize = 64 * 1024;

/// Non-blocking, so a log that is a full pipe returns WouldBlock instead of parking the writer thread in the kernel (the join at shutdown stays bounded).
fn open_log(path: &str) -> std::io::Result<File> {
    std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)
}

/// Writes all of `data`, polling while the file cannot take more; Ok(false) = a stop arrived while it was still waiting.
fn write_polling(file: &mut File, mut data: &[u8], stop: &AtomicBool) -> std::io::Result<bool> {
    while !data.is_empty() {
        match file.write(data) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(n) => data = &data[n..],
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if stop.load(Ordering::SeqCst) {
                    return Ok(false);
                }
                std::thread::sleep(LOG_POLL);
            }
            Err(e) => return Err(e),
        }
    }
    Ok(true)
}

/// The first log failure of this call (saturation, open or write error); the owner ends the call on it (DEC-024).
#[derive(Default)]
pub(super) struct LogFailure {
    first: Mutex<Option<String>>,
    /// Writer threads latch failures off the owner loop; this wakes a `pump` that would otherwise wait for a server event that may never come.
    pub(super) wake: tokio::sync::Notify,
}

impl LogFailure {
    pub(super) fn latch(&self, text: String) {
        if let Ok(mut s) = self.first.lock()
            && s.is_none()
        {
            *s = Some(text);
            self.wake.notify_one();
        }
    }

    pub(super) fn get(&self) -> Option<String> {
        self.first.lock().ok().and_then(|s| s.clone())
    }
}

/// The queue of one log writer thread, bounded to MAX_LINE_BYTES pending bytes (DEC-024).
pub(super) struct LogQueue {
    pub(super) name: &'static str,
    pub(super) tx: std_mpsc::Sender<Vec<u8>>,
    pub(super) pending: Arc<AtomicUsize>,
    pub(super) saturated: Arc<LogFailure>,
}

impl LogQueue {
    /// Queues the bytes, or latches the first saturation and drops them when the bound would be exceeded.
    pub(super) fn send(&self, bytes: Vec<u8>) -> bool {
        let pending = self.pending.load(Ordering::SeqCst);
        if pending + bytes.len() > MAX_LINE_BYTES {
            self.saturated.latch(format!(
                "{} log saturated: {pending} bytes pending",
                self.name
            ));
            return false;
        }
        self.pending.fetch_add(bytes.len(), Ordering::SeqCst);
        let _ = self.tx.send(bytes);
        true
    }
}

/// A log file written on its own thread: a slow disk never stalls the owner loop, and chunks keep their order.
pub(super) fn spawn_log_writer(
    name: &'static str,
    path: &str,
    saturated: &Arc<LogFailure>,
    stop: &Arc<AtomicBool>,
) -> Option<(LogQueue, std::thread::JoinHandle<()>)> {
    let mut file = match open_log(path) {
        Ok(file) => file,
        Err(e) => {
            saturated.latch(format!("{name} log open failed: {e}"));
            return None;
        }
    };
    let (tx, rx) = std_mpsc::channel::<Vec<u8>>();
    let pending = Arc::new(AtomicUsize::new(0));
    let written = pending.clone();
    let failed = saturated.clone();
    let stop = stop.clone();
    let writer = std::thread::spawn(move || {
        let mut broken = false;
        loop {
            // Polling lets a stop end the writer even while a sender (an aborted task's queue) is still open.
            let chunk = match rx.recv_timeout(LOG_POLL) {
                Ok(chunk) => chunk,
                Err(std_mpsc::RecvTimeoutError::Timeout) if !stop.load(Ordering::SeqCst) => {
                    continue;
                }
                Err(_) => break,
            };
            // Small slices bound how long one write can run past a stop.
            for slice in chunk.chunks(LOG_WRITE_SLICE) {
                if broken {
                    continue;
                }
                let drained = if stop.load(Ordering::SeqCst) {
                    Ok(false)
                } else {
                    write_polling(&mut file, slice, &stop)
                };
                match drained {
                    Ok(true) => {}
                    Ok(false) => {
                        broken = true;
                        failed.latch(format!(
                            "{name} log did not drain within the shutdown budget"
                        ));
                    }
                    Err(e) => {
                        broken = true;
                        failed.latch(format!("{name} log write failed: {e}"));
                    }
                }
            }
            written.fetch_sub(chunk.len(), Ordering::SeqCst);
        }
    });
    let queue = LogQueue {
        name,
        tx,
        pending,
        saturated: saturated.clone(),
    };
    Some((queue, writer))
}

/// Tells every writer to stop and joins them, waiting only until `deadline` (the end of the shutdown budget; nothing is waited for after it).
/// Writers check the stop flag every LOG_POLL and between LOG_WRITE_SLICE writes, so one still running at the deadline is parked inside a
/// write(2) that cannot be interrupted (a regular file on a stalled filesystem). Joining it would keep the runner waiting past the budget
/// (DES-013), so it is latched as a log failure and left to the process exit.
pub(super) fn stop_log_writers(
    writers: Vec<std::thread::JoinHandle<()>>,
    stop: &AtomicBool,
    failed: &LogFailure,
    deadline: Instant,
) {
    stop.store(true, Ordering::SeqCst);
    while Instant::now() < deadline && writers.iter().any(|w| !w.is_finished()) {
        std::thread::sleep(Duration::from_millis(1));
    }
    for writer in writers {
        if !writer.is_finished() {
            failed.latch("log writer did not stop within the shutdown budget".to_string());
        } else if writer.join().is_err() {
            failed.latch("log writer panicked".to_string());
        }
    }
}
