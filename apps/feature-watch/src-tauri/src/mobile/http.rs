//! The loopback server of the phone page: one gate for every request, the event stream and the
//! snapshot answer. It observes nothing itself and leaves what is sent to the hub.

use std::collections::HashMap;
use std::convert::Infallible;
use std::future::{pending, poll_fn};
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::task::{Context, Poll, Waker, ready};
use std::time::{Duration, SystemTime};

use axum::Router;
use axum::extract::{Query, Request, State};
use axum::http::header::{
    CACHE_CONTROL, CONTENT_SECURITY_POLICY, CONTENT_TYPE, HOST, ORIGIN, REFERRER_POLICY,
    X_CONTENT_TYPE_OPTIONS,
};
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode, Uri};
use axum::middleware::{Next, from_fn_with_state};
use axum::response::sse::{Event, Sse};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::get;
use axum::serve::Listener;
use feature_watch_core::time::format_local;
use futures_util::stream;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot};
use tokio::time::{Instant, Sleep, sleep, timeout_at};

use super::assets;
use super::hub::{Hub, Message, Refreshed, Seen};

const LOGIN_HEADER: &str = "Tailscale-User-Login";
const FUNNEL_HEADER: &str = "Tailscale-Funnel-Request";
const FETCH_SITE_HEADER: &str = "Sec-Fetch-Site";
const POLICY: &str =
    "default-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
/// Pause after a failed accept, for example without a free file descriptor.
const ACCEPT_RETRY: Duration = Duration::from_secs(1);

/// Whom the server answers: the DNS name of this Mac and the Tailscale login of its owner.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Access {
    pub host: String,
    pub login: String,
}

impl Access {
    pub fn admits(&self, method: &Method, headers: &HeaderMap) -> bool {
        let is_only = |name: &str, expected: &str| {
            let mut values = headers.get_all(name).iter();
            values.next().is_some_and(|v| v == expected) && values.next().is_none()
        };
        let origin = format!("https://{}", self.host);
        method == Method::GET
            && is_only(HOST.as_str(), &self.host)
            && is_only(LOGIN_HEADER, &self.login)
            && !headers.contains_key(FUNNEL_HEADER)
            && headers.get_all(ORIGIN).iter().all(|v| v == origin.as_str())
            && headers
                .get_all(FETCH_SITE_HEADER)
                .iter()
                .all(|v| v == "same-origin" || v == "none")
    }
}

async fn gate(State(access): State<Arc<Access>>, request: Request, next: Next) -> Response {
    let mut response = if access.admits(request.method(), request.headers()) {
        next.run(request).await
    } else {
        (
            StatusCode::FORBIDDEN,
            [(CACHE_CONTROL, "no-store")],
            "forbidden",
        )
            .into_response()
    };
    let headers = response.headers_mut();
    headers.insert(X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    headers.insert(REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    headers.insert(CONTENT_SECURITY_POLICY, HeaderValue::from_static(POLICY));
    response
}

fn router(hub: Arc<Hub>, access: Access) -> Router {
    Router::new()
        .route("/", get(page))
        .route("/assets/{*path}", get(asset))
        .route("/api/events", get(events))
        .route("/api/snapshot", get(snapshot))
        .route("/api/detail", get(detail))
        .fallback(unknown)
        .with_state(hub)
        .layer(from_fn_with_state(Arc::new(access), gate))
}

async fn unknown() -> Response {
    (
        StatusCode::NOT_FOUND,
        [(CACHE_CONTROL, "no-store")],
        "not found",
    )
        .into_response()
}

async fn page() -> Response {
    ([(CACHE_CONTROL, assets::PAGE_CACHE)], Html(assets::page())).into_response()
}

async fn asset(uri: Uri) -> Response {
    let found = uri.path().strip_prefix("/assets/").and_then(assets::asset);
    let Some((kind, content)) = found else {
        return unknown().await;
    };
    let headers = [(CACHE_CONTROL, assets::ASSET_CACHE), (CONTENT_TYPE, kind)];
    (headers, content).into_response()
}

async fn events(State(hub): State<Arc<Hub>>) -> Response {
    let epoch = hub.epoch();
    let subscription = hub.subscribe(SystemTime::now());
    let events = stream::unfold(subscription, move |mut subscription| async move {
        let message = subscription.next().await?;
        Some((Ok::<_, Infallible>(event(epoch, message)), subscription))
    });
    ([(CACHE_CONTROL, "no-store")], Sse::new(events)).into_response()
}

/// Run of the app and number of the observation, which a phone needs to drop a late answer. 0 is before
/// the first observation.
fn place(epoch: u64, seen: Option<Seen>) -> String {
    format!("{epoch}/{}", seen.map_or(0, |seen| seen.number))
}

/// The place is the event id, so that a check holds only the observation time.
fn event(epoch: u64, message: Message) -> Event {
    match message {
        Message::List { seen, text } => {
            let (observed_at, sent_at) = (format_local(seen.observed_at), now());
            Event::default()
                .id(place(epoch, Some(seen)))
                .event("list")
                .data(format!(
                    r#"{{"observed_at":"{observed_at}","sent_at":"{sent_at}","list":{text}}}"#
                ))
        }
        Message::Check { seen } => {
            let observed_at = format_local(seen.observed_at);
            Event::default()
                .id(place(epoch, Some(seen)))
                .event("check")
                .data(format!(r#"{{"observed_at":"{observed_at}"}}"#))
        }
    }
}

fn now() -> String {
    format_local(SystemTime::now())
}

async fn snapshot(
    State(hub): State<Arc<Hub>>,
    Query(query): Query<HashMap<String, String>>,
) -> Response {
    let Refreshed { current, pending } = if query.get("fresh").is_some_and(|v| v == "1") {
        hub.refresh().await
    } else {
        Refreshed {
            current: hub.current(),
            pending: false,
        }
    };
    let seen = current.as_ref().map(|c| c.seen);
    let id = place(hub.epoch(), seen);
    let observed_at = seen.map_or("null".into(), |seen| {
        format!(r#""{}""#, format_local(seen.observed_at))
    });
    let list = current.as_ref().map_or("null", |c| &*c.text);
    let sent_at = now();
    json(format!(
        r#"{{"id":"{id}","observed_at":{observed_at},"sent_at":"{sent_at}","pending":{pending},"list":{list}}}"#
    ))
}

async fn detail(
    State(hub): State<Arc<Hub>>,
    Query(mut query): Query<HashMap<String, String>>,
) -> Response {
    let (Some(key), Some(run)) = (query.remove("key"), query.remove("run")) else {
        return unknown().await;
    };
    let read = tauri::async_runtime::spawn_blocking(move || hub.detail(&key, &run)).await;
    match read.ok().flatten() {
        Some(text) => json(text),
        None => unknown().await,
    }
}

fn json(text: String) -> Response {
    let headers = [
        (CACHE_CONTROL, "no-store"),
        (CONTENT_TYPE, "application/json"),
    ];
    (headers, text).into_response()
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// A socket the server can close while the HTTP library still owns the connection.
struct Slot<T> {
    io: Option<T>,
    reader: Option<Waker>,
    writer: Option<Waker>,
}

impl<T> Slot<T> {
    fn open(io: T) -> Arc<Mutex<Slot<T>>> {
        Arc::new(Mutex::new(Slot {
            io: Some(io),
            reader: None,
            writer: None,
        }))
    }
}

fn closed() -> io::Error {
    io::Error::new(io::ErrorKind::ConnectionAborted, "closed by the server")
}

/// Closes the socket and wakes its connection, which fails with the next read or write.
fn close<T>(slot: &Mutex<Slot<T>>) {
    let (io, wakers) = {
        let mut slot = lock(slot);
        (slot.io.take(), [slot.reader.take(), slot.writer.take()])
    };
    drop(io);
    wakers.into_iter().flatten().for_each(Waker::wake);
}

/// Bounds how long a write or flush of `T` may make no progress and holds the permit of the
/// connection. The timer exists only while one is pending.
pub struct StallGuard<T> {
    slot: Arc<Mutex<Slot<T>>>,
    limit: Duration,
    stalled: Option<Pin<Box<Sleep>>>,
    _permit: OwnedSemaphorePermit,
}

impl<T> StallGuard<T> {
    pub fn new(io: T, limit: Duration, permit: OwnedSemaphorePermit) -> StallGuard<T> {
        StallGuard {
            slot: Slot::open(io),
            limit,
            stalled: None,
            _permit: permit,
        }
    }
}

impl<T: AsyncWrite + Unpin> StallGuard<T> {
    fn poll_bounded<R>(
        &mut self,
        cx: &mut Context<'_>,
        write: impl FnOnce(Pin<&mut T>, &mut Context<'_>) -> Poll<io::Result<R>>,
    ) -> Poll<io::Result<R>> {
        {
            let mut slot = lock(&self.slot);
            let Some(io) = &mut slot.io else {
                return Poll::Ready(Err(closed()));
            };
            if let Poll::Ready(result) = write(Pin::new(io), cx) {
                self.stalled = None;
                return Poll::Ready(result);
            }
            slot.writer = Some(cx.waker().clone());
        }
        let limit = self.limit;
        let stalled = self.stalled.get_or_insert_with(|| Box::pin(sleep(limit)));
        ready!(stalled.as_mut().poll(cx));
        close(&self.slot);
        Poll::Ready(Err(io::ErrorKind::TimedOut.into()))
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for StallGuard<T> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let mut slot = lock(&self.slot);
        let Some(io) = &mut slot.io else {
            return Poll::Ready(Err(closed()));
        };
        let read = Pin::new(io).poll_read(cx, buf);
        if read.is_pending() {
            slot.reader = Some(cx.waker().clone());
        }
        read
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for StallGuard<T> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.poll_bounded(cx, |io, cx| io.poll_write(cx, buf))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.poll_bounded(cx, |io, cx| io.poll_flush(cx))
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.poll_bounded(cx, |io, cx| io.poll_shutdown(cx))
    }
}

/// Every socket of the server. Without the listener no connection is added any more.
struct Sockets {
    listener: Option<TcpListener>,
    connections: Vec<Weak<Mutex<Slot<TcpStream>>>>,
}

/// Accepts a connection only with a free permit.
struct Port {
    sockets: Arc<Mutex<Sockets>>,
    permits: Arc<Semaphore>,
    write_stall: Duration,
}

impl Port {
    /// None when the server has released the port.
    async fn accept_socket(&self) -> Option<io::Result<(StallGuard<TcpStream>, SocketAddr)>> {
        let permit = self.permits.clone().acquire_owned().await.ok()?;
        let accepted = poll_fn(|cx| {
            let mut sockets = lock(&self.sockets);
            let Some(listener) = &sockets.listener else {
                return Poll::Ready(None);
            };
            let accepted = ready!(listener.poll_accept(cx));
            // Under the same lock, so that a stop finds either the listener or the connection.
            Poll::Ready(Some(accepted.map(|(io, address)| {
                let slot = Slot::open(io);
                sockets.connections.retain(|c| c.strong_count() > 0);
                sockets.connections.push(Arc::downgrade(&slot));
                (slot, address)
            })))
        });
        let accepted = accepted.await?;
        Some(accepted.map(|(slot, address)| {
            let guard = StallGuard {
                slot,
                limit: self.write_stall,
                stalled: None,
                _permit: permit,
            };
            (guard, address)
        }))
    }
}

impl Listener for Port {
    type Io = StallGuard<TcpStream>;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        loop {
            match self.accept_socket().await {
                Some(Ok(accepted)) => return accepted,
                Some(Err(_)) => sleep(ACCEPT_RETRY).await,
                None => pending().await,
            }
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        let sockets = lock(&self.sockets);
        sockets.listener.as_ref().ok_or_else(closed)?.local_addr()
    }
}

/// The running server. It serves until `stop`.
pub struct Server {
    hub: Arc<Hub>,
    sockets: Arc<Mutex<Sockets>>,
    permits: Arc<Semaphore>,
    shutdown: oneshot::Sender<()>,
}

/// `run` for a listener of the standard library.
pub fn serve(listener: std::net::TcpListener, hub: Arc<Hub>, access: Access) -> io::Result<Server> {
    let runtime = tauri::async_runtime::handle();
    let _entered = runtime.inner().enter();
    listener.set_nonblocking(true)?;
    Ok(run(TcpListener::from_std(listener)?, hub, access))
}

/// Serves on the async runtime of the app. Nothing can fail once the port is bound.
pub fn run(listener: TcpListener, hub: Arc<Hub>, access: Access) -> Server {
    let limits = hub.limits();
    let sockets = Arc::new(Mutex::new(Sockets {
        listener: Some(listener),
        connections: Vec::new(),
    }));
    let permits = Arc::new(Semaphore::new(limits.connections));
    let port = Port {
        sockets: sockets.clone(),
        permits: permits.clone(),
        write_stall: limits.write_stall,
    };
    let (shutdown, stopping) = oneshot::channel();
    let serving = axum::serve(port, router(hub.clone(), access)).with_graceful_shutdown(async {
        let _ = stopping.await;
    });
    tauri::async_runtime::spawn(async move { serving.await });
    Server {
        hub,
        sockets,
        permits,
        shutdown,
    }
}

impl Server {
    /// Releases the port, ends the streams and lets running answers finish. What is still open after
    /// the write limit, counted from this call, is cut.
    pub async fn stop(self) {
        let limits = self.hub.limits();
        let deadline = Instant::now() + limits.write_stall;
        drop(lock(&self.sockets).listener.take());
        let _ = self.shutdown.send(());
        self.hub.close_all();
        // All permits are back when every connection has been dropped.
        let ended = self.permits.acquire_many(limits.connections as u32);
        let _ = timeout_at(deadline, ended).await;
        let open = std::mem::take(&mut lock(&self.sockets).connections);
        for slot in open.iter().filter_map(Weak::upgrade) {
            close(&slot);
        }
        // A request that was already past the gate may have subscribed after the first call.
        self.hub.close_all();
    }
}
