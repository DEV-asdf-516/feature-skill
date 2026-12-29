#!/usr/bin/env bash
# Read the stable files that bind an instruction to its current event.

runner_progress_files() {
  local path
  for path in "$@"; do
    [ ! -L "$path" ] || return 1
    [ -e "$path" ] || continue
    [ -f "$path" ] || return 1
    printf '%s\0' "$path"
    cat "$path" || return 1
    printf '\0'
  done
}

# --record-decision intentionally preserves the last stop. After a partial
# answer its old questions must not be delivered again by a delayed hook.
runner_action_binding() (
  cd "$1" || exit 1
  set -o pipefail
  {
    # Worktree and session are checked by the reader. Creation times and
    # installation paths are not a change to the user's pending decision.
    for file in feature.json runtime.json; do
      [ ! -L "$file" ] || exit 1
      [ ! -e "$file" ] || jq -ceS '{feature,runtime_id,manifest_sha256}' "$file" || exit 1
    done
    runner_progress_files feature-contract.json decisions.jsonl \
      contract-draft.toon contract-draft.base doc-gap-resume.json doc-gap-scope-extension.json \
      user-escalation-resume-{design,impl}.json review-escalation-resume.json review-resolutions.jsonl unit-contract-impact.json
  } | git hash-object --stdin
)
