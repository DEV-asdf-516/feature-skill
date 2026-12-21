//! mobile.json and the identity of this Mac from tailscale status --json: outside input becomes
//! complete settings or the reason why the phone access stays off.

use std::fmt;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::process::Command;
use tokio::time::timeout;

use crate::write_setting;

const FILE: &str = "mobile.json";
pub const DEFAULT_PORT: u16 = 47615;
/// An app opened from Finder has no shell PATH.
const TAILSCALE: [&str; 3] = [
    "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
];
const STATUS_LIMIT: Duration = Duration::from_secs(5);

/// Why the phone access is off.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StartError {
    TailscaleMissing,
    TailscaleNotRunning,
    TailscaleTooSlow,
    NoDnsName,
    NoLogin,
    PortUnavailable(u16),
    SettingsUnreadable,
    SettingsNotSaved(String),
}

impl StartError {
    pub fn code(&self) -> &'static str {
        match self {
            StartError::TailscaleMissing => "TAILSCALE_MISSING",
            StartError::TailscaleNotRunning => "TAILSCALE_NOT_RUNNING",
            StartError::TailscaleTooSlow => "TAILSCALE_TOO_SLOW",
            StartError::NoDnsName => "TAILSCALE_NO_DNS_NAME",
            StartError::NoLogin => "TAILSCALE_NO_LOGIN",
            StartError::PortUnavailable(_) => "PORT_UNAVAILABLE",
            StartError::SettingsUnreadable => "SETTINGS_UNREADABLE",
            StartError::SettingsNotSaved(_) => "SETTINGS_NOT_SAVED",
        }
    }
}

impl fmt::Display for StartError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] ", self.code())?;
        match self {
            StartError::TailscaleMissing => {
                f.write_str("Tailscale 을 찾지 못했어요. 설치한 뒤 다시 켜 주세요.")
            }
            StartError::TailscaleNotRunning => {
                f.write_str("Tailscale 이 연결돼 있지 않아요. Tailscale 을 켜고 로그인한 뒤 다시 켜 주세요.")
            }
            StartError::TailscaleTooSlow => {
                f.write_str("Tailscale 이 제때 답하지 않았어요. 잠시 후 다시 켜 주세요.")
            }
            StartError::NoDnsName => f.write_str(
                "이 맥의 Tailscale 이름을 읽지 못했어요. Tailscale 관리 화면에서 MagicDNS 를 켠 뒤 다시 켜 주세요.",
            ),
            StartError::NoLogin => f.write_str(
                "Tailscale 로그인 이름을 읽지 못했어요. 이 맥에서 본인 계정으로 로그인했는지 확인해 주세요.",
            ),
            StartError::PortUnavailable(port) => write!(
                f,
                "127.0.0.1:{port} 포트를 열지 못했어요. 이 포트를 쓰는 프로그램을 끝내거나 {FILE} 의 port 를 바꿔 주세요."
            ),
            StartError::SettingsUnreadable => write!(
                f,
                "모바일 조회 설정({FILE})을 읽지 못했어요. 파일을 고치거나 지운 뒤 다시 켜 주세요."
            ),
            StartError::SettingsNotSaved(cause) => write!(
                f,
                "모바일 조회 설정({FILE})을 저장하지 못했어요. 파일은 이전 그대로예요.\n{cause}"
            ),
        }
    }
}

/// The content of mobile.json.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Settings {
    pub enabled: bool,
    pub port: u16,
    /// DNS name of this Mac in the tailnet.
    pub host: String,
    /// Tailscale login of the owner.
    pub login: String,
}

/// None without a file; a file that does not hold complete settings is an error.
pub fn load(dir: &Path) -> Result<Option<Settings>, StartError> {
    let text = match fs::read(dir.join(FILE)) {
        Ok(text) => text,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(StartError::SettingsUnreadable),
    };
    let value = serde_json::from_slice(&text).map_err(|_| StartError::SettingsUnreadable)?;
    parse(&value)
        .map(Some)
        .ok_or(StartError::SettingsUnreadable)
}

fn parse(value: &Value) -> Option<Settings> {
    let port = u16::try_from(value["port"].as_u64()?).ok()?;
    Some(Settings {
        enabled: value["enabled"].as_bool()?,
        // Port 0 would mean any free port.
        port: (port != 0).then_some(port)?,
        host: filled(&value["host"])?.into(),
        login: filled(&value["login"])?.into(),
    })
}

fn filled(value: &Value) -> Option<&str> {
    value.as_str().filter(|text| !text.is_empty())
}

impl Settings {
    pub fn store(&self, dir: &Path) -> Result<(), StartError> {
        let value = json!({
            "enabled": self.enabled,
            "port": self.port,
            "host": self.host,
            "login": self.login,
        });
        write_setting(dir, FILE, &value).map_err(StartError::SettingsNotSaved)
    }
}

/// The answer of tailscale status --json, the only tailscale command the app runs.
pub async fn read_status() -> Result<Vec<u8>, StartError> {
    let program = TAILSCALE
        .into_iter()
        .find(|path| Path::new(path).is_file())
        .ok_or(StartError::TailscaleMissing)?;
    let answer = Command::new(program)
        .args(["status", "--json"])
        // Without a terminal in the environment the program inside Tailscale.app opens its window.
        .env("TAILSCALE_BE_CLI", "true")
        .stdin(Stdio::null())
        .kill_on_drop(true)
        .output();
    let output = timeout(STATUS_LIMIT, answer)
        .await
        .map_err(|_| StartError::TailscaleTooSlow)?
        .map_err(|_| StartError::TailscaleMissing)?;
    Ok(output.stdout)
}

/// DNS name and login of this Mac from the answer of tailscale status --json. An answer that is not
/// a status counts as not running, because the program prints none without its service.
pub fn identity(status: &[u8]) -> Result<(String, String), StartError> {
    let status: Value =
        serde_json::from_slice(status).map_err(|_| StartError::TailscaleNotRunning)?;
    if status["BackendState"] != "Running" {
        return Err(StartError::TailscaleNotRunning);
    }
    let this = &status["Self"];
    let name = this["DNSName"].as_str().unwrap_or_default();
    let host = name.strip_suffix('.').unwrap_or(name).to_lowercase();
    if host.is_empty() {
        return Err(StartError::NoDnsName);
    }
    let user = &status["User"][this["UserID"].to_string()];
    let login = filled(&user["LoginName"]).ok_or(StartError::NoLogin)?;
    Ok((host, login.into()))
}
