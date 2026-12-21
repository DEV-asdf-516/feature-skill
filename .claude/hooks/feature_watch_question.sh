#!/usr/bin/env bash
# feature-skill-capability: watch-user-questions-v1
# Optional observation only. Do not copy question, result, transcript, or session ID.
set -u
command -v jq >/dev/null 2>&1 || exit 0
payload="$(cat)"
{
  IFS= read -r event
  IFS= read -r tool
  IFS= read -r sid
  IFS= read -r tid
  IFS= read -r cwd
} < <(jq -r '(.hook_event_name,.tool_name,.session_id,.tool_use_id,.cwd) | if type=="string" and (contains("\n")|not) then . else "" end' <<< "$payload" 2>/dev/null)
case "$sid" in ''|*[!a-zA-Z0-9_.-]*) exit 0 ;; esac
case "$event" in
  PreToolUse|PostToolUse|PostToolUseFailure)
    [ "$tool" = AskUserQuestion ] || exit 0
    case "$tid" in ''|*[!a-zA-Z0-9_.-]*) exit 0 ;; esac ;;
  Stop|SessionEnd) ;;
  *) exit 0 ;;
esac

digest() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum
  else shasum -a 256; fi | awk '{print $1}'
}
session="$(printf '%s\n' "$sid" | digest)"
question="$(printf '%s\n%s\n' "$sid" "$tid" | digest)"
[[ "$session" =~ ^[0-9a-f]{64}$ && "$question" =~ ^[0-9a-f]{64}$ ]] || exit 0
# Pre must be attributed to the event's own registered Git root. A completion
# may arrive with a different cwd: only existing exact session/question markers
# in registered repositories are eligible then. No completion creates a marker.
registry="${FEATURE_SKILL_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/feature-skill}/watch/projects.json"
if [ "$event" = PreToolUse ]; then
  project="${cwd:-${CLAUDE_PROJECT_DIR:-}}"
  [ -n "$project" ] || exit 0
  common="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || exit 0
  common="$(cd "$common" && pwd -P)" || exit 0
  actual="$(git -C "$project" rev-parse --show-toplevel 2>/dev/null)" || exit 0
  actual="$(cd "$actual" && pwd -P)" || exit 0
  project_record="$(jq -ces --arg common "$common" '
    select(length == 1) | .[0] | select(.version == 1 and (.projects | type) == "array")
    | [.projects[] | select(.git_common_dir == $common)] | select(length == 1) | .[0]
    | select(.status == "ACTIVE" and ((.work_dir | type) | . == "null" or . == "string")
      and (.work_dir_hints | type) == "object" and all(.work_dir_hints[]; type == "string"))
  ' "$registry" 2>/dev/null)" || exit 0
else
  # Refuse an ambiguous/corrupt registry wholesale. Each candidate is still
  # rechecked against the physical Git common dir before scanning worktrees.
  records="$(jq -ces '
    select(length == 1) | .[0] | select(.version == 1 and (.projects | type) == "array")
    | .projects | select(all(.[]; (.git_common_dir | type) == "string" and (.path | type) == "string")
      and (map(.git_common_dir) | length) == (map(.git_common_dir) | unique | length))
    | .[] | select((.status == "ACTIVE" or .status == "DISCONNECTED")
      and ((.work_dir | type) | . == "null" or . == "string")
      and (.work_dir_hints | type) == "object" and all(.work_dir_hints[]; type == "string"))
  ' "$registry" 2>/dev/null)" || exit 0
fi

bound() { # A real binding, never a guess from status, time or question text.
  local f
  if [ -f "$1/parent-sessions.jsonl" ] && jq -eRn --arg sid "$sid" '
      any(inputs; fromjson? | .session_id == $sid)
    ' "$1/parent-sessions.jsonl" >/dev/null 2>&1; then return 0; fi
  for f in "$1"/native-agent/requests/*.json; do
    [ -f "$f" ] || continue
    if jq -e --arg sid "$sid" '(.owner_session_id == $sid) or (.dispatch_attempt.session_id == $sid)' "$f" >/dev/null 2>&1; then return 0; fi
  done
  return 1
}
publish() {
  local tmp
  tmp="$(mktemp "$1/.question.XXXXXX")" || return 0
  if jq -cn --arg run "$2" --arg s "$session" --arg state "$3" \
      '{version:1, run_id:$run, session:$s, state:$state}' > "$tmp"; then
    if [ "$3" = pending ]; then ln "$tmp" "$4" 2>/dev/null || true
    else mv -f "$tmp" "$4" 2>/dev/null || true; fi
  fi
  [ ! -e "$tmp" ] || rm -f "$tmp"
}
complete() {
  local f run
  for f in "$@"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    run="$(jq -er --arg s "$session" 'select(.version == 1 and .session == $s and .state == "pending") | .run_id | strings' "$f" 2>/dev/null)" || continue
    publish "${f%/*}" "$run" resolved "$f"
  done
}

scan_project() {
project_dir="$(jq -r '.work_dir // empty' <<< "$project_record")"
if [[ "$project_dir" = /* ]]; then
  project_dir="$(cd "$project_dir" 2>/dev/null && pwd -P)" || project_dir=""
fi
candidate=""; candidate_run=""; count=0; exact=""
while IFS= read -r -d '' entry; do
  case "$entry" in 'worktree '*) ;; *) continue ;; esac
  tree="$(cd "${entry#worktree }" 2>/dev/null && pwd -P)" || continue
  wd="$(jq -r --arg tree "$tree" --arg dir "$project_dir" '
    .work_dir_hints[$tree] // ($dir | select(length > 0)
      | select((startswith("/") | not) or startswith($tree + "/"))) // ".agent-work"
  ' <<< "$project_record" 2>/dev/null)" || exit 0
  [ -n "$wd" ] || continue
  [[ "$wd" = /* ]] || wd="$tree/$wd"
  wd="$(cd "$wd" 2>/dev/null && pwd -P)" || continue
  # Never let a work-dir hint or symlink move writes to another worktree.
  [[ "$wd" = "$tree/"* ]] || continue
  [ -f "$wd/feature.json" ] && [ ! -L "$wd/feature.json" ] || continue
  name="$(jq -er 'select(.version == 1 or .version == 2) | .worktree // empty | strings' "$wd/feature.json" 2>/dev/null)" || continue
  [ -n "$name" ] && [ "$(cd "$name" 2>/dev/null && pwd -P)" = "$tree" ] || continue
  dir="$wd/user-questions"
  if [ "$event" != PreToolUse ]; then
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    case "$event" in
      Stop|SessionEnd) complete "$dir"/*.json ;;
      *) complete "$dir/$question.json" ;;
    esac
    continue
  fi
  # An explicitly identified feature never routes its question to a different feature.
  # A shared/original checkout that is not itself a feature may use the unique binding.
  if ! { [ -f "$wd/run-state.json" ] && [ ! -L "$wd/run-state.json" ] &&
      run="$(jq -er 'select(.version == 1 and .status != "FINALIZED") | [.history[]?.at | strings | select(length > 0)] | first // empty' "$wd/run-state.json" 2>/dev/null)" &&
      [ -n "$run" ] && bound "$wd"; }; then
    [ "$actual" != "$tree" ] || exit 0
    continue
  fi
  if [ "$actual" = "$tree" ]; then exact=1; candidate="$dir"; candidate_run="$run"; break; fi
  count=$((count+1)); candidate="$dir"; candidate_run="$run"
done < <(git -C "$project" worktree list --porcelain -z 2>/dev/null)

}

if [ "$event" != PreToolUse ]; then
  while IFS= read -r project_record; do
    [ -n "$project_record" ] || continue
    project="$(jq -r '.path' <<< "$project_record")"
    recorded_common="$(jq -r '.git_common_dir' <<< "$project_record")"
    [[ "$project" = /* && "$recorded_common" = /* ]] || continue
    physical="$(cd "$project" 2>/dev/null && pwd -P)" || continue
    [ "$physical" = "$project" ] || continue
    common="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || continue
    common="$(cd "$common" 2>/dev/null && pwd -P)" || continue
    [ "$common" = "$recorded_common" ] || continue
    scan_project
  done <<< "$records"
  exit 0
fi

candidate=""; candidate_run=""; count=0; exact=""
scan_project

[ "$event" = PreToolUse ] && { [ -n "$exact" ] || [ "$count" -eq 1 ]; } || exit 0
[ ! -L "$candidate" ] || exit 0
umask 077
mkdir -p "$candidate" 2>/dev/null || exit 0
[ ! -L "$candidate" ] || exit 0
publish "$candidate" "$candidate_run" pending "$candidate/$question.json"
exit 0
