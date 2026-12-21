#!/usr/bin/env bash
# Regression: an answer or session end from a different registered repository
# closes only already-created markers for the same session/question.
set -eu
SRC="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$SRC/.claude/hooks/feature_watch_question.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
TMP="$(cd "$TMP" && pwd -P)"
export FEATURE_SKILL_HOME="$TMP/home"
mkdir -p "$FEATURE_SKILL_HOME/watch"
for name in a b c; do
  git init -q -b main "$TMP/$name"
  mkdir -p "$TMP/$name/.agent-work/user-questions"
  jq -nc --arg tree "$TMP/$name" '{version:1,worktree:$tree}' > "$TMP/$name/.agent-work/feature.json"
  jq -nc '{version:1,status:"RUNNING",history:[{at:"run-1"}]}' > "$TMP/$name/.agent-work/run-state.json"
  printf '%s\n' '{"session_id":"session-1"}' > "$TMP/$name/.agent-work/parent-sessions.jsonl"
done
jq -nc --arg a "$TMP/a" --arg b "$TMP/b" '{version:1,projects:([ $a, $b ] | map({path:.,git_common_dir:(.+"/.git"),status:"ACTIVE",work_dir:null,work_dir_hints:{}}))}' > "$FEATURE_SKILL_HOME/watch/projects.json"
fire() { local root="$1" event="$2" session="$3" tool="$4"; jq -nc --arg cwd "$TMP/$root" --arg event "$event" --arg session "$session" --arg tool "$tool" '{cwd:$cwd,hook_event_name:$event,tool_name:"AskUserQuestion",tool_use_id:$tool,session_id:$session}' | CLAUDE_PROJECT_DIR="$TMP/$root" bash "$HOOK"; }
digest() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
marker() { printf '%s/%s/.agent-work/user-questions/%s.json' "$TMP" "$1" "$(printf '%s\n%s\n' "$2" "$3" | digest | cut -d' ' -f1)"; }
state() { jq -r '.state' "$1"; }
check() { [ "$(state "$1")" = "$2" ] || { echo "[FAIL] $3: expected $2 at $1" >&2; exit 1; }; }
fire b PreToolUse session-1 q1
m="$(marker b session-1 q1)"; check "$m" pending 'B pre'
fire a PostToolUse session-1 q1; check "$m" resolved 'A post closes B'
[ ! -e "$(marker a session-1 q1)" ] || { echo '[FAIL] completion created a new marker' >&2; exit 1; }
fire a PreToolUse session-1 q2; m="$(marker a session-1 q2)"; check "$m" pending 'A pre'
fire b PostToolUseFailure session-1 q2; check "$m" resolved 'B failure closes A'
fire a PreToolUse session-1 q3; m3="$(marker a session-1 q3)"
fire b PreToolUse session-1 q4; m4="$(marker b session-1 q4)"
fire a Stop session-1 ignored; check "$m3" resolved 'stop closes A'; check "$m4" resolved 'stop closes B'
fire a PreToolUse session-1 q5; m5="$(marker a session-1 q5)"
fire b PreToolUse session-1 q6; m6="$(marker b session-1 q6)"
fire b SessionEnd session-1 ignored; check "$m5" resolved 'end closes A'; check "$m6" resolved 'end closes B'
fire a PreToolUse session-1 keep; keep="$(marker a session-1 keep)"; check "$keep" pending 'new pre'
fire b PostToolUse session-1 other; check "$keep" pending 'wrong tool cannot close'
fire b PostToolUse session-2 keep; check "$keep" pending 'wrong session cannot close'
fire c PreToolUse session-1 outside
[ "$(find "$TMP/c/.agent-work/user-questions" -type f | wc -l)" -eq 0 ] || { echo '[FAIL] unregistered Pre wrote a marker' >&2; exit 1; }
fire b PostToolUse session-1 keep; check "$keep" resolved 'correct tuple closes existing marker'
fire b PreToolUse session-1 disconnect; disconnected="$(marker b session-1 disconnect)"
check "$disconnected" pending 'pre before disconnect'
new_registry="$TMP/new-registry.json"
jq '(.projects[] | select(.path == "'"$TMP/b"'")).status = "DISCONNECTED"' "$FEATURE_SKILL_HOME/watch/projects.json" > "$new_registry"
mv "$new_registry" "$FEATURE_SKILL_HOME/watch/projects.json"
fire b PreToolUse session-1 must-not-create
[ ! -e "$(marker b session-1 must-not-create)" ] || { echo '[FAIL] disconnected Pre wrote a marker' >&2; exit 1; }
fire a Stop session-1 ignored; check "$disconnected" resolved 'stop closes existing disconnected marker'
echo '[PASS] cross-project closes existing exact markers, never creates foreign Pre'
