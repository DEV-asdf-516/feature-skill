#!/usr/bin/env bash
# Renewal is a test receipt for the *same* previously implemented obligation,
# not a synthetic worker ACK or an edit to old DONE evidence.

HANDOFF_RECOVERY_ROWS_JQ='
  def handoff_rows:
    type=="array" and all(.[]; type=="object"
      and keys==["design_ref","implementation_ref","key","reason","source_fingerprint","source_unit"]
      and (.source_unit|type=="string" and test("^[0-9]{2,}-[a-z0-9]+(-[a-z0-9]+)*$"))
      and (.design_ref|type=="string" and test("^DES-[0-9]{3,}$"))
      and (.implementation_ref|type=="string" and test("^IMP-[0-9]{3,}$"))
      and (.reason|type=="string" and test("[^[:space:]]"))
      and (.source_fingerprint|type=="string" and test("^[a-f0-9]{64}$"))
      and (.key|type=="string" and test(":[a-f0-9]{64}$")))
    and (map(.key) | length==(unique|length))
    and (map([.source_unit,.design_ref,.implementation_ref]) | length==(unique|length)); '

unit_handoff_normalize_rows() ( # JSON array -> canonical sorted rows; check each declaration's actual key
  # A literal canonical empty array has no rows, duplicates or keys to hash.
  [ "$1" != '[]' ] || { printf '[]\n'; return 0; }
  set -o pipefail
  local rows row hash
  rows="$(jq -ceS "$HANDOFF_RECOVERY_ROWS_JQ"'select(handoff_rows) | sort_by(.key)' <<< "$1")" || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    hash="$(jq -Sc '{source_unit,design_ref,implementation_ref,reason,source_fingerprint}' <<< "$row" | sha256_stdin)" || return 1
    jq -e --arg hash "$hash" '.key==(.source_unit+":"+ .design_ref+":"+ .implementation_ref+":"+ $hash)' <<< "$row" >/dev/null || return 1
  done < <(jq -c '.[]' <<< "$rows")
  printf '%s\n' "$rows"
)

# Positive proof only. A nonempty graph, unreadable/malformed/empty file,
# unexpected record count, or failed jq is *not* absence. Callers retain their
# original ordered checking path on any unsuccessful proof. No cross-call cache.
unit_handoff_graph_empty() { # candidate DONE paths (possibly absent) -> 0 only if proven empty
  local f n=0
  local files=()
  for f in "$@"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -f "$f" ] || return 1   # do not attempt a batch read of a directory/dangling link/special file
    files+=("$f")
    n=$((n+1))
  done
  [ "$n" -gt 0 ] || return 0  # guard empty array expansion under Bash 3.2 nounset
  jq -ne --argjson n "$n" '
    def empty_or_absent($k): if has($k) then (.[$k]|type=="array" and length==0) else true end;
    (reduce inputs as $row ({}; .[input_filename] += [$row])) as $records
    | ($records|length)==$n and all($records[];
        length==1 and (.[0]|type=="object" and empty_or_absent("handoffs")
          and empty_or_absent("incoming_handoffs") and empty_or_absent("completed_handoffs")))' \
    -- "${files[@]}" >/dev/null 2>&1
}

unit_handoff_recovery_context() { # unit -> exact current incoming rows; legacy features have none
  local f rc incoming
  # Legacy direct recovery readers/fixtures may not load the unit graph.
  # No graph metadata = no invented handoff. Malformed metadata is not absence.
  unit_handoff_graph_empty "$WORK_DIR"/units/*/done.json && { printf '[]\n'; return 0; }
  # Keep the original ordered path when the positive proof cannot establish
  # absence (including an early graph followed by unrelated bad metadata).
  for f in "$WORK_DIR"/units/*/done.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rc=0
    jq -es 'length == 1 and (.[0] | type=="object")' "$f" >/dev/null || return 1
    jq -e '(. as $r | all(["handoffs","incoming_handoffs","completed_handoffs"][]; . as $k | ($r|has($k)|not) or ($r[$k]|type=="array")))' "$f" >/dev/null || return 1
    jq -e '((.handoffs//[])|length)+((.incoming_handoffs//[])|length)+((.completed_handoffs//[])|length)>0' "$f" >/dev/null || rc=$?
    case "$rc" in
      0) incoming="$(unit_incoming_handoffs "$1")" || return 1
         unit_handoff_normalize_rows "$incoming"; return;;
      1) ;;
      *) return 1;;
    esac
  done
  printf '[]\n'
}

unit_handoff_revalidation_eligible() { # unit, [current rows] -> same obligation and exact old ACKs
  local id="$1" current="${2:-}" done="$WORK_DIR/units/$1/done.json" old
  [ -n "$current" ] || current="$(unit_handoff_recovery_context "$id")" || return 1
  current="$(unit_handoff_normalize_rows "$current")" || return 1
  # Ordinary recovery already requires intrinsic DONE. No handoffs in
  # legacy fixtures/readers don't add a new requirement to their checks.
  if [ ! -e "$done" ] && [ ! -L "$done" ]; then [ "$current" = '[]' ]; return; fi
  [ -f "$done" ] && [ ! -L "$done" ] || return 1
  old="$(jq -ces 'select(length==1) | .[0] | if has("incoming_handoffs") then .incoming_handoffs else [] end' "$done")" || return 1
  old="$(unit_handoff_normalize_rows "$old")" || return 1
  jq -e --argjson old "$old" --argjson current "$current" '
    def declarations: map({source_unit,design_ref,implementation_ref,reason}) | sort_by(.source_unit,.design_ref,.implementation_ref,.reason);
    (if has("completed_handoffs") then .completed_handoffs else [] end) as $ack
    | ($ack|type=="array") and (($ack|sort) == ($old|map(.key)|sort))
      and ($old|declarations)==($current|declarations)' "$done" >/dev/null
}

unit_handoff_receipt_current() { # unit, receipt, [current rows]
  local incoming="${3:-}" recorded
  [ -n "$incoming" ] || incoming="$(unit_handoff_recovery_context "$1")" || return 1
  incoming="$(unit_handoff_normalize_rows "$incoming")" || return 1
  unit_handoff_revalidation_eligible "$1" "$incoming" || return 1
  if [ "$incoming" = '[]' ]; then
    jq -e '(has("incoming_handoffs")|not) or .incoming_handoffs==[]' "$2" >/dev/null
    return
  fi
  recorded="$(jq -ceS 'select(.version==2 and .lineage_version==2 and .test_executed==true) | .incoming_handoffs | arrays' "$2")" || return 1
  recorded="$(unit_handoff_normalize_rows "$recorded")" || return 1
  [ "$recorded" = "$incoming" ]
}

unit_handoff_revalidation_valid() { # unit, current rows; only accepted actual PASS, active or finished
  local id="$1" incoming dir generation active prior rec result_dir base
  incoming="$(unit_handoff_normalize_rows "$2")" || return 1
  [ "$incoming" != '[]' ] && unit_handoff_revalidation_eligible "$id" "$incoming" || return 1
  # Can be called at post-recovery finalization, not only inside the runner.
  declare -F chain_recovery_receipt_integrity >/dev/null ||
    source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery.sh" || return 1
  declare -F unit_check_configured >/dev/null ||
    source "$(dirname "${BASH_SOURCE[0]}")/../../fast-check.sh" || return 1
  declare -F unit_check_configured >/dev/null || return 1
  prior="$(chain_recovery_done_evidence "$id")" || return 1
  active="$(chain_recovery_active_id 2>/dev/null)" || active=""
  base="$WORK_DIR/recovery/approved"
  [ ! -L "$WORK_DIR/recovery" ] && [ ! -L "$base" ] || return 1
  for dir in "$base"/*; do
    generation="${dir##*/}"
    [[ "$generation" =~ ^[a-f0-9]{64}$ ]] && [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    chain_recovery_bound_plan "$generation" >/dev/null || continue
    if [ "$generation" != "$active" ]; then
      [ -f "$dir/finished" ] && [ ! -L "$dir/finished" ] &&
        jq -es --arg id "$generation" 'length==1 and (.[0] | .version==1 and .approval_id==$id)' "$dir/finished" >/dev/null || continue
    fi
    result_dir="$dir/results/$id"
    [ -d "$result_dir" ] && [ ! -L "$dir/results" ] && [ ! -L "$result_dir" ] || continue
    for rec in "$result_dir"/revalidate*.json "$result_dir"/*/revalidate*.json; do
      [ -f "$rec" ] && [ ! -L "$rec" ] && [ ! -L "${rec%/*}" ] || continue
      case "${rec##*/}" in
        revalidate.json) ;;
        revalidate-prior-*.json)
          [ "${rec##*/}" = "revalidate-prior-$(sha256_stdin < "$rec").json" ] || continue;;
        *) continue;;
      esac
      ! chain_recovery_receipt_legacy "$rec" &&
        unit_handoff_receipt_current "$id" "$rec" "$incoming" &&
        chain_recovery_receipt_integrity "$id" "$rec" "$prior" "$generation" &&
        chain_recovery_receipt_check_current "$id" "$rec" || continue
      return 0
    done
  done
  return 1
}
