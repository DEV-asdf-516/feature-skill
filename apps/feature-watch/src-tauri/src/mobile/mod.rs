//! Read-only view of the observations for phones: what may leave this Mac and when it is sent.

use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use tokio::net::TcpListener;
use tokio::sync::Mutex;

use self::http::{Access, Server};
use self::hub::Hub;
use self::settings::{DEFAULT_PORT, Settings, StartError};

pub mod assets;
pub mod http;
pub mod hub;
pub mod settings;
pub mod view;

/// Time and count limits of the phone access. The app uses the default.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    /// Age up to which a refresh reuses the latest observation.
    pub reuse: Duration,
    /// Shortest time between two wakes for refreshes.
    pub wake_interval: Duration,
    /// Longest wait of a refresh for a new observation.
    pub refresh_wait: Duration,
    /// Time without a message to all after which a check follows.
    pub check_after: Duration,
    pub streams: usize,
    pub connections: usize,
    /// Longest time a write may make no progress.
    pub write_stall: Duration,
}

impl Default for Limits {
    fn default() -> Limits {
        Limits {
            reuse: Duration::from_secs(10),
            wake_interval: Duration::from_secs(10),
            refresh_wait: Duration::from_secs(8),
            check_after: Duration::from_secs(30),
            streams: 8,
            connections: 32,
            write_stall: Duration::from_secs(10),
        }
    }
}

/// Turns the phone access on and off and owns the running server. The operations run one after another.
pub struct Switch {
    /// Directory of mobile.json.
    dir: PathBuf,
    hub: Arc<Hub>,
    server: Mutex<Option<Server>>,
}

impl Switch {
    pub fn new(dir: PathBuf, hub: Arc<Hub>) -> Switch {
        Switch {
            dir,
            hub,
            server: Mutex::default(),
        }
    }

    pub async fn is_on(&self) -> bool {
        self.server.lock().await.is_some()
    }

    /// Takes the identity from `status`, the answer of tailscale status --json, and serves with it. A
    /// failure leaves the stored settings as they were.
    pub async fn turn_on(
        &self,
        status: impl Future<Output = Result<Vec<u8>, StartError>>,
    ) -> Result<(), StartError> {
        let mut server = self.server.lock().await;
        if server.is_some() {
            return Ok(());
        }
        let (host, login) = settings::identity(&status.await?)?;
        let port = settings::load(&self.dir)?.map_or(DEFAULT_PORT, |stored| stored.port);
        let listener = bind(port).await?;
        let settings = Settings {
            enabled: true,
            port,
            host,
            login,
        };
        settings.store(&self.dir)?;
        *server = Some(self.serve(listener, settings));
        Ok(())
    }

    /// Serves with the stored settings; false when they say off or do not exist.
    pub async fn resume(&self) -> Result<bool, StartError> {
        let mut server = self.server.lock().await;
        let Some(settings) = settings::load(&self.dir)?.filter(|stored| stored.enabled) else {
            return Ok(false);
        };
        let listener = bind(settings.port).await?;
        *server = Some(self.serve(listener, settings));
        Ok(true)
    }

    /// Stops the server, then stores the switch, so that it is off even when it cannot be stored.
    pub async fn turn_off(&self) -> Result<(), StartError> {
        let mut server = self.server.lock().await;
        if let Some(running) = server.take() {
            running.stop().await;
        }
        let Some(stored) = settings::load(&self.dir)? else {
            return Ok(());
        };
        let settings = Settings {
            enabled: false,
            ..stored
        };
        settings.store(&self.dir)
    }

    fn serve(&self, listener: TcpListener, settings: Settings) -> Server {
        let Settings { host, login, .. } = settings;
        http::run(listener, self.hub.clone(), Access { host, login })
    }
}

async fn bind(port: u16) -> Result<TcpListener, StartError> {
    TcpListener::bind((Ipv4Addr::LOCALHOST, port))
        .await
        .map_err(|_| StartError::PortUnavailable(port))
}
