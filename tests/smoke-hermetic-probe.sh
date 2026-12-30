#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROBE="$ROOT/.claude/skills/feature/scripts/feature-probe.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home" "$tmp/config" "$tmp/data" "$tmp/work" "$tmp/tmp"
printf 'actual user data\n' > "$tmp/data/live"
printf 'actual user config\n' > "$tmp/config/live"
printf 'actual user home\n' > "$tmp/home/live"
export HOME="$tmp/home" XDG_DATA_HOME="$tmp/data" XDG_CONFIG_HOME="$tmp/config" TMPDIR="$tmp/tmp" TEST_AUTH_SECRET=not-a-real-secret
cd "$tmp/work"
captured="$(bash "$PROBE" -- bash -c '
  set -eu
  [ -z "${TEST_AUTH_SECRET:-}" ]
  [ ! -f "$HOME/live" ] && [ ! -f "$XDG_DATA_HOME/live" ] && [ ! -f "$XDG_CONFIG_HOME/live" ]
  printf fixture > "$HOME/live"; printf fixture > "$XDG_DATA_HOME/live"; printf fixture > "$XDG_CONFIG_HOME/live"
  printf fixture > ./probe-state
  printf "%s\n" "$PWD"
')"
[ "$captured" != "$PWD" ] && [ ! -e "$captured" ] && [ ! -e "$PWD/probe-state" ]
[ "$(cat "$HOME/live")" = 'actual user home' ]
[ "$(cat "$XDG_DATA_HOME/live")" = 'actual user data' ]
[ "$(cat "$XDG_CONFIG_HOME/live")" = 'actual user config' ]
rc=0; bash "$PROBE" -- bash -c 'exit 7' || rc=$?
[ "$rc" = 7 ] && [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
echo "[SMOKE PASS] probe uses private HOME, XDG paths and cwd, no inherited credential variable, cleanup and exit propagation"
