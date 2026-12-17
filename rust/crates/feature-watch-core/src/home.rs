use std::env;
use std::path::PathBuf;

/// Same rule as release_home in scripts/lib/release.sh: FEATURE_SKILL_HOME, else
/// ${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill. Empty values count as unset.
pub fn resolve_home() -> PathBuf {
    let set = |name: &str| env::var_os(name).filter(|v| !v.is_empty());
    if let Some(home) = set("FEATURE_SKILL_HOME") {
        return PathBuf::from(home);
    }
    let data = set("XDG_DATA_HOME").map(PathBuf::from).unwrap_or_else(|| {
        PathBuf::from(env::var_os("HOME").unwrap_or_default()).join(".local/share")
    });
    data.join("feature-skill")
}
