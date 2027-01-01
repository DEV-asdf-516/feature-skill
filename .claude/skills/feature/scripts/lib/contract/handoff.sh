#!/usr/bin/env bash
# Tracks explicit cross-unit implementation obligations through existing checkpoints.
# Older worker records have no handoffs. They do not gain invented obligations.
# Keys bind the declaration and relevant completed source implementation, not retry time.
source "$(dirname "${BASH_SOURCE[0]}")/handoff-evidence.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff-recovery.sh" || return $?
unit_handoff_rows() { # [stop-before-unit] -> accepted {key,source_unit,design_ref,implementation_ref,reason}
  local source done row key diagnostics fingerprint
  for source in $(unit_ids); do
    [ "$source" != "${1:-}" ] || break
    done="$WORK_DIR/units/$source/done.json"
    [ -f "$done" ] || continue
    jq -es 'length==1 and (.[0] | type=="object" and (if has("handoffs") then (.handoffs|type=="array") else true end))' "$done" >/dev/null || return 1
    [ "$(jq '(.handoffs // []) | length' "$done")" != 0 ] || continue
    worker_handoffs_shape_valid "$done" || return 1
    unit_done_contract_valid "$source" || return 1
    diagnostics="$(worker_outgoing_handoff_violations "$done" "$source")" || return 1
    [ -z "$diagnostics" ] || return 1
    while IFS= read -r row; do
      fingerprint="$(unit_handoff_source_fingerprint "$source" "$(jq -r .design_ref <<< "$row")")" || return 1
      key="$(jq -Sc --arg source "$source" --arg fp "$fingerprint" '{source_unit:$source,design_ref,implementation_ref,reason,source_fingerprint:$fp}' <<< "$row" | sha256_stdin)" || return 1
      jq -c --arg source "$source" --arg hash "$key" --arg fp "$fingerprint" '. +
        {source_unit:$source,source_fingerprint:$fp,key:($source + ":" + .design_ref + ":" + .implementation_ref + ":" + $hash)}' <<< "$row" || return 1
    done < <(jq -c '(.handoffs // [])[]' "$done")
  done
}

unit_incoming_handoffs() { # unit-id -> JSON array; only accepted earlier unit records
  local rows
  rows="$(unit_handoff_rows "$1")" || return 1
  jq -sc --arg id "$1" --slurpfile c "$CONTRACT_FILE" '
    ($c[0].units | map(select(.id == $id)) | .[0].implementation_refs) as $imps
    | map(select(.implementation_ref as $imp | $imps | index($imp)))' <<< "$rows"
}

worker_outgoing_handoff_violations() { # result-json source-unit -> diagnostics
  jq -r --arg id "$2" --slurpfile cs "$CONTRACT_FILE" '
    $cs[0] as $c
    | ($c.units | map(.id) | index($id)) as $source
    | (($c.units[$source].implementation_refs // []) as $own
       | [$c.implementation.points[] | select(.id as $imp | $own | index($imp)) | .design_refs[]] | unique) as $source_des
    | (.handoffs // [])[] as $h
       | [$c.units | to_entries[] | select(.value.implementation_refs | index($h.implementation_ref))] as $owners
       | [$c.implementation.points[] | select(.id == $h.implementation_ref)] as $targets
       | if $source == null or ($owners|length) != 1 or ($targets|length) != 1 then "HANDOFF_OWNER_MISSING"
         elif $owners[0].key <= $source then "HANDOFF_NOT_LATER"
         elif ($source_des | index($h.design_ref)) == null then "HANDOFF_SOURCE_UNBOUND"
         elif ($targets[0].design_refs | index($h.design_ref)) == null then "HANDOFF_TARGET_UNBOUND"
         elif ([$c.design.acceptance[] | select(.design_refs | index($h.design_ref))]|length) == 0 then "HANDOFF_ACCEPTANCE_MISSING"
         elif (any($c.design.acceptance[]; .mode == "MANUAL" and (.design_refs | index($h.design_ref)))
           or any($c.implementation.tests[]; . as $t
             | ($owners[0].value.test_refs | index($t.id)) and ($t.implementation_refs | index($h.implementation_ref))
             and any($c.design.acceptance[]; (.design_refs | index($h.design_ref)) and (.id as $a | $t.acceptance_refs | index($a))))) | not
         then "HANDOFF_TEST_UNBOUND"
         else empty end' "$1"
}

worker_handoff_violations() { # result-json unit-id -> outgoing routes + incoming completion diagnostics
  local incoming
  worker_outgoing_handoff_violations "$1" "$2" || return 1
  incoming="$(unit_incoming_handoffs "$2")" || return 1
  jq -r --argjson incoming "$incoming" '. as $r |
      (($r.completed_handoffs // [])[] as $key | select(($incoming|map(.key)|index($key)) == null) | "HANDOFF_ACK_UNKNOWN:" + $key),
      (if $r.status == "DONE" then $incoming[] | .key as $key
       | select(($r.completed_handoffs // [] | index($key)) == null) | "HANDOFF_NOT_IMPLEMENTED:" + $key else empty end)' "$1"
}

worker_handoff_context_violations() { # result-json unit-id-or-empty
  worker_handoffs_shape_valid "$1" || { printf '%s\n' HANDOFF_SCHEMA_INVALID; return 0; }
  if [ -n "${2:-}" ]; then
    worker_handoff_violations "$1" "$2" || return 1
  elif jq -e '((.handoffs // [])|length) + ((.completed_handoffs // [])|length) > 0' "$1" >/dev/null; then
    printf '%s\n' HANDOFF_OUTSIDE_UNIT
  fi
  return 0
}

worker_handoff_context_valid() { # identical gate for fresh and resumed output
  local diagnostics
  diagnostics="$(worker_handoff_context_violations "$1" "${2:-}")" || return 1
  [ -z "$diagnostics" ]
}

unit_handoff_checkpoint_valid() { # id; intrinsic checkpoint is validated by the caller
  local incoming done="$WORK_DIR/units/$1/done.json"
  incoming="$(unit_handoff_recovery_context "$1")" || return 1
  if [ "$incoming" = '[]' ] && jq -e '(has("handoffs") or has("completed_handoffs") or has("incoming_handoffs")) | not' "$done" >/dev/null; then return 0; fi
  worker_handoffs_shape_valid "$done" || return 1
  if jq -e --argjson incoming "$incoming" '
    ((.completed_handoffs // []) | sort) == ($incoming | map(.key) | sort)' "$done" >/dev/null; then return 0; fi
  unit_handoff_revalidation_valid "$1" "$incoming"
}

unit_handoffs_settled() { # all obligations have a current receiving checkpoint
  local rows target targets ids source done n=0
  local files=()
  # Match the manifest-ordered rows reader's exact file population. A manifest
  # read failure or unsuccessful empty-graph proof always uses the old path.
  if ids="$(unit_ids 2>/dev/null)"; then
    for source in $ids; do
      done="$WORK_DIR/units/$source/done.json"
      [ -f "$done" ] || continue
      files+=("$done")
      n=$((n+1))
    done
    [ "$n" -gt 0 ] || return 0
    unit_handoff_graph_empty "${files[@]}" && return 0
  fi
  rows="$(unit_handoff_rows)" || return 1
  [ -n "$rows" ] || return 0
  targets="$(jq -sr --slurpfile c "$CONTRACT_FILE" '
    [.[] | .implementation_ref as $imp | $c[0].units[] | select(.implementation_refs | index($imp)) | .id] | unique[]' <<< "$rows")" || return 1
  while IFS= read -r target; do unit_done_valid "$target" || return 1; done <<< "$targets"
}

unit_handoff_summary() { # unit-id result... -> validated obligations, including crash/test-only resume
  local id="$1" tmp diagnostics incoming file rc=0
  shift
  # Validate before reducing. A later well-formed value cannot hide a malformed
  # earlier report, nor can an earlier ACK excuse a later DONE omitting it.
  for file in "$@"; do worker_handoff_context_valid "$file" "$id" || return 1; done
  incoming="$(unit_incoming_handoffs "$id")" || return 1
  tmp="$(mktemp "$WORK_DIR/units/$id/handoffs.XXXXXX")" || return 1
  jq -sc --argjson incoming "$incoming" '{status:"DONE", handoffs:(reduce (.[].handoffs // [] | .[]) as $h ({}; .[($h.design_ref+":"+$h.implementation_ref)]=$h) | [.[]]),
    completed_handoffs:([.[].completed_handoffs // [] | .[]] | unique), incoming_handoffs:$incoming}' "$@" > "$tmp" || rc=1
  if [ "$rc" = 0 ]; then
    worker_handoffs_shape_valid "$tmp" || rc=1
    diagnostics="$(worker_handoff_violations "$tmp" "$id")" || rc=1
    [ -z "$diagnostics" ] || { printf '%s\n' "$diagnostics" >&2; rc=1; }
  fi
  [ "$rc" != 0 ] || jq 'del(.status)' "$tmp" || rc=1
  rm -f "$tmp"
  return "$rc"
}

unit_handoff_finalize_valid() ( # called inside the feature worktree; legacy metadata remains valid
  local done present=0 render rc=0
  for done in "$WORK_DIR"/units/*/done.json; do
    [ -f "$done" ] || continue
    if jq -e '((.handoffs // [])|length) + ((.completed_handoffs // [])|length) + ((.incoming_handoffs // [])|length) > 0' "$done" >/dev/null; then present=1; break; fi
  done
  [ "$present" = 1 ] || return 0
  [ -f "$CONTRACT_FILE" ] && [ -f "$(units_manifest_file)" ] || return 1
  # Finalize --plan is read-only. Contract rendering normally uses a derived
  # work-directory cache; keep this validation's cache outside both checkouts.
  render="$(mktemp -d "${TMPDIR:-/tmp}/feature-handoff-finalize.XXXXXX")" || return 1
  trap 'rm -rf -- "$render"' EXIT
  UNIT_CONTRACT_RENDER_ROOT="$render"
  all_units_done || rc=$?
  return "$rc"
)
