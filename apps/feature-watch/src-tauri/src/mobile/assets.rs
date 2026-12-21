//! The files of the phone page, built into the app. Nothing outside this list is public.

use std::hash::{DefaultHasher, Hash as _, Hasher as _};
use std::sync::LazyLock;

/// The page names its assets by version, so it is checked on every load and they never are.
pub const PAGE_CACHE: &str = "no-cache";
pub const ASSET_CACHE: &str = "public, max-age=31536000, immutable";

const PAGE_SOURCE: &str = include_str!("../../../ui/mobile/index.html");
const SCRIPT: &str = "text/javascript; charset=utf-8";
const STYLE: &str = "text/css; charset=utf-8";
const PNG: &str = "image/png";

/// Name, content type and content.
const ASSETS: [(&str, &str, &[u8]); 8] = [
    ("style.css", STYLE, include_bytes!("../../../ui/style.css")),
    (
        "mobile.css",
        STYLE,
        include_bytes!("../../../ui/mobile/mobile.css"),
    ),
    ("shared.js", SCRIPT, include_bytes!("../../../ui/shared.js")),
    (
        "mobile.js",
        SCRIPT,
        include_bytes!("../../../ui/mobile/mobile.js"),
    ),
    (
        "manifest.webmanifest",
        "application/manifest+json",
        include_bytes!("../../../ui/mobile/manifest.webmanifest"),
    ),
    (
        "icon-180.png",
        PNG,
        include_bytes!("../../icons/ios/AppIcon-60x60@3x.png"),
    ),
    (
        "icon-192.png",
        PNG,
        include_bytes!("../../icons/android/mipmap-xxxhdpi/ic_launcher.png"),
    ),
    ("icon-512.png", PNG, include_bytes!("../../icons/icon.png")),
];

static VERSION: LazyLock<String> = LazyLock::new(|| {
    let mut hasher = DefaultHasher::new();
    (PAGE_SOURCE, ASSETS).hash(&mut hasher);
    format!("{:016x}", hasher.finish())
});

static PAGE: LazyLock<String> = LazyLock::new(|| PAGE_SOURCE.replace("{version}", &VERSION));

pub fn page() -> &'static str {
    &PAGE
}

/// Content type and content of the asset at `path` below /assets/, which is its version and name.
pub fn asset(path: &str) -> Option<(&'static str, &'static [u8])> {
    let (version, name) = path.split_once('/')?;
    if version != *VERSION {
        return None;
    }
    let (_, kind, content) = ASSETS.into_iter().find(|(asset, ..)| *asset == name)?;
    Some((kind, content))
}
