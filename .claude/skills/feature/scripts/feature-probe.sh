#!/usr/bin/env bash
# Local, non-interactive capability probes only. This isolates environment-based
# state; it is not an OS sandbox and cannot contain hard-coded absolute paths.
set -euo pipefail
[ "${1:-}" = -- ] && [ "$#" -gt 1 ] || { echo "usage: feature-probe.sh -- absolute-or-PATH-command [arg ...]" >&2; exit 2; }
shift
probe="$(mktemp -d "${TMPDIR:-/tmp}/feature-probe.XXXXXXXX")"
trap 'rm -rf -- "$probe"' EXIT
# Use only private directories, no inherited provider/account credentials,
# and no project cwd. The caller must verify the program honors these paths.
mkdir -p "$probe/home" "$probe/config" "$probe/data" "$probe/cache" "$probe/state" "$probe/tmp" "$probe/work"
(
  cd "$probe/work"
  env -i PATH="$PATH" HOME="$probe/home" XDG_CONFIG_HOME="$probe/config" XDG_DATA_HOME="$probe/data" \
    XDG_CACHE_HOME="$probe/cache" XDG_STATE_HOME="$probe/state" TMPDIR="$probe/tmp" LANG=C LC_ALL=C "$@"
)
