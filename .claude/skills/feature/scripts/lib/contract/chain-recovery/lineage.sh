#!/usr/bin/env bash
# Sealed tree ancestry, removal proofs and preserved-result reuse decisions.
# Loaded by ../chain-recovery.sh; definitions and scope predicate only. See README.md.

# Why a unit is not a reuse candidate, for the caller that records the verdict.
chain_recovery_why() { # verdict, reason, evidence... ; returns the candidacy code: 1 rerun, 2 not decidable
  CHAIN_RECOVERY_WHY="$1" CHAIN_RECOVERY_WHY_REASON="$2"
  shift 2
  CHAIN_RECOVERY_WHY_EVIDENCE=("$@")
  [ "$CHAIN_RECOVERY_WHY" != RERUN_REQUIRED ] || return 1
  return 2
}

# Recorded trees live in the repository; the sealed pack is the second store.
chain_recovery_tree_required() { # tree id, the record naming it; 0 stored, 2 otherwise
  local rc=0
  git cat-file -e "$1" 2>/dev/null || rc=$?
  if [ "$rc" = 1 ]; then
    rc=0; chain_recovery_bare_git "$(chain_recovery_result_dir)/repo" cat-file -e "$1" 2>/dev/null || rc=$?
  fi
  case "$rc" in
    0) return 0;;
    1) chain_recovery_why BLOCKED_UNSAFE EVIDENCE_OBJECT_MISSING "$2";;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$2";;
  esac
}

# Read-only git over both stores; nothing is copied between them.
chain_recovery_both_stores_git() {
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$PWD/$(chain_recovery_result_dir)/repo/objects" git "$@"
}

chain_recovery_tree_delta() { # before, after, [diff filter] → JSON array of paths
  (set -o pipefail
    chain_recovery_both_stores_git diff --name-only -z --no-renames ${3:+"--diff-filter=$3"} "$1" "$2" -- |
      jq -Rsc 'split("\u0000") | map(select(length > 0))')
}

# A failed tree read is unsafe only when an object below a recorded tree is
# provably in neither store. Anything else gave no answer.
chain_recovery_tree_read_failed() { # evidence, tree ids...
  local evidence="$1" tree listing
  shift
  for tree in "$@"; do
    listing="$(chain_recovery_both_stores_git rev-list --objects --missing=print --no-object-names "$tree" 2>/dev/null)" || continue
    if grep -q '^?' <<< "$listing"; then chain_recovery_why BLOCKED_UNSAFE EVIDENCE_OBJECT_MISSING "$evidence"; return; fi
  done
  chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$evidence"
}

# The change a completed unit delivered, as "<before tree> <DONE tree>" in
# CHAIN_RECOVERY_CHANGE. Only the sealed records that the approved plan bound count:
# their digest is the plan's prior_evidence, computed as chain_recovery_done_evidence does.
# The archive hash was verified on entry, so a proven change is kept for the rest of the run.
chain_recovery_sealed_change() { # completed unit; 0 accepted, 1 not proven, 2 not decidable
  local id="$1" archive members name digest digests=() planned done_record done_tree before
  archive="$(chain_recovery_result_dir)/unit-evidence.tar"
  CHAIN_RECOVERY_CHANGE="$(sed -n "s/^$CHAIN_RECOVERY_ID $id //p" <<< "${CHAIN_RECOVERY_CHANGES:-}")"
  [ -z "$CHAIN_RECOVERY_CHANGE" ] || return 0
  planned="$(jq -r --arg u "$id" '.units[] | select(.id == $u and .prior_done != null) | .prior_evidence // ""' <<< "$CHAIN_RECOVERY_PLAN")" &&
    members="$(tar -tf "$archive")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  for name in done.json done-tree.json before.tree worker-result.json context-updates.json worker-rerun-owed.json scope.json; do
    digest=missing
    if grep -qxF -- "units/$id/$name" <<< "$members"; then
      digest="$(set -o pipefail; tar -xOf "$archive" "units/$id/$name" | sha256_stdin)" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    else
      case "$name" in done.json|done-tree.json|before.tree) chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$name"; return;; esac
    fi
    digests+=("$digest")
  done
  [ -n "$planned" ] && [ "$planned" = "$(printf '%s\0' "${digests[@]}" | sha256_stdin)" ] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/done.json"; return; }
  done_record="$(tar -xOf "$archive" "units/$id/done.json")" && done_tree="$(tar -xOf "$archive" "units/$id/done-tree.json")" &&
    before="$(tar -xOf "$archive" "units/$id/before.tree")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  done_tree="$(jq -ern --arg u "$id" --argjson d "$done_record" --argjson t "$done_tree" '
    select($d.worker_status == "DONE" and $d.targeted_test_status == "PASS" and $d.unit_id == $u
      and ($d.completed_at | type == "string" and length > 0)
      and $t.version == 1 and $t.unit_id == $u and $t.completed_at == $d.completed_at) | $t.tree | strings' 2>/dev/null)" &&
    [[ "$before" =~ ^[0-9a-f]{40,64}$ && "$done_tree" =~ ^[0-9a-f]{40,64}$ ]] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/done-tree.json"; return; }
  chain_recovery_tree_required "$before" "$WORK_DIR/units/$id/before.tree" &&
    chain_recovery_tree_required "$done_tree" "$WORK_DIR/units/$id/done-tree.json" || return "$?"
  CHAIN_RECOVERY_CHANGE="$before $done_tree"
  CHAIN_RECOVERY_CHANGES="${CHAIN_RECOVERY_CHANGES:-}$CHAIN_RECOVERY_ID $id $CHAIN_RECOVERY_CHANGE"$'\n'
}

# Follow a unit that was in progress at approval through its recorded attempts.
# An attempt that changed nothing adds no link; one that changed the tree needs a DONE result.
chain_recovery_sealed_attempts() { # unit, tree before it; the tree after it is left in CHAIN_RECOVERY_CHANGE
  local id="$1" end="$2" archive members tag before="" after result
  archive="$(chain_recovery_result_dir)/unit-evidence.tar"
  members="$(tar -tf "$archive")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  if grep -qxF -- "units/$id/before.tree" <<< "$members"; then
    before="$(tar -xOf "$archive" "units/$id/before.tree")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
  fi
  [ "$before" = "$end" ] || { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/before.tree"; return; }
  for tag in worker $(sed -nE "s#^units/$id/(test-fix-[0-9][0-9])-after[.]tree\$#\1#p" <<< "$members" | LC_ALL=C sort); do
    grep -qxF -- "units/$id/$tag-after.tree" <<< "$members" || continue
    grep -qxF -- "units/$id/$tag-before.tree" <<< "$members" ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-before.tree"; return; }
    before="$(tar -xOf "$archive" "units/$id/$tag-before.tree")" && after="$(tar -xOf "$archive" "units/$id/$tag-after.tree")" ||
      { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    [[ "$after" =~ ^[0-9a-f]{40,64}$ ]] && [ "$before" = "$end" ] ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-before.tree"; return; }
    [ "$after" != "$before" ] || continue
    result=""
    if grep -qxF -- "units/$id/$tag-result.json" <<< "$members"; then
      result="$(tar -xOf "$archive" "units/$id/$tag-result.json")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$archive"; return; }
    fi
    jq -es 'length == 1 and .[0].status == "DONE"' <<< "$result" >/dev/null 2>&1 ||
      { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$archive" "$WORK_DIR/units/$id/$tag-result.json"; return; }
    chain_recovery_tree_required "$after" "$WORK_DIR/units/$id/$tag-after.tree" || return "$?"
    end="$after"
  done
  CHAIN_RECOVERY_CHANGE="$end"
}

# Every change after this unit's DONE must be an accepted one, linked by equal
# tree ids from that DONE through the approved tree to the current progress.
# Logs, commit messages, rename detection and patch shape never fill a gap.
chain_recovery_lineage_proven() { # unit, current tree; 0 proven, 1 not proven, 2 not decidable
  local id="$1" current="$2" dir unit state end="" progress
  dir="$(chain_recovery_result_dir)"
  # Missing history permits a rerun only on a source this generation accounts
  # for, so an unexplained change after approval is refused before history is read.
  if [ -f "$dir/progress.json" ] && [ ! -L "$dir/progress.json" ] && ! cat "$dir/progress.json" >/dev/null 2>&1; then
    chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$dir/progress.json"; return
  fi
  progress="$(chain_recovery_progress_tree)" && [ "$progress" = "$current" ] ||
    { chain_recovery_why BLOCKED_UNSAFE SOURCE_CHANGED_AFTER_APPROVAL "$dir/plan.json" "$dir/progress.json"; return; }
  for unit in $(unit_ids); do
    [ -n "$end" ] || [ "$unit" = "$id" ] || continue
    state="$(jq -er --arg u "$unit" '.units[] | select(.id == $u) | if .prior_done != null then "completed" elif .prior_evidence != null then "open" else "untouched" end' <<< "$CHAIN_RECOVERY_PLAN")" ||
      { chain_recovery_why BLOCKED_UNSAFE EVIDENCE_MISMATCH "$dir/plan.json"; return; }
    case "$state" in
      completed)
        chain_recovery_sealed_change "$unit" || return "$?"
        [ -z "$end" ] || [ "${CHAIN_RECOVERY_CHANGE% *}" = "$end" ] ||
          { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$dir/unit-evidence.tar" "$WORK_DIR/units/$unit/before.tree"; return; }
        end="${CHAIN_RECOVERY_CHANGE#* }";;
      open)
        chain_recovery_sealed_attempts "$unit" "$end" || return "$?"
        end="$CHAIN_RECOVERY_CHANGE";;
    esac
  done
  [ -n "$end" ] && [ "$end" = "$(jq -r .tree <<< "$CHAIN_RECOVERY_PLAN")" ] ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$dir/unit-evidence.tar" "$dir/plan.json"; return; }
}

CHAIN_RECOVERY_IN_SCOPE_JQ='def in_scope($s): . as $p | (($s.files // []) | index($p)) != null
  or any(($s.new_file_roots // [])[]; (sub("/+$"; "") + "/") as $r | $p | startswith($r)); '

# Removal is confirmed only by a delivered path that is gone or by a later
# unit's contract. Any other loss is left to the checks and the final review.
chain_recovery_result_removed() { # unit, current tree; 0 confirmed, 1 not confirmed, 2 not decidable
  local id="$1" current="$2" scope refs delivered gone rc=0 before done_tree record="$WORK_DIR/units/$1/done-tree.json"
  chain_recovery_sealed_change "$id" || return 2
  before="${CHAIN_RECOVERY_CHANGE% *}" done_tree="${CHAIN_RECOVERY_CHANGE#* }"
  chain_recovery_tree_required "$current" "$record" || return 2
  delivered="$(chain_recovery_tree_delta "$before" "$done_tree" AM)" || { chain_recovery_tree_read_failed "$record" "$before" "$done_tree"; return 2; }
  scope="$(unit_json "$id" | jq -ce '.scope')" &&
    delivered="$(jq -c --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'map(select(in_scope($s)))' <<< "$delivered")" ||
    { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return 2; }
  gone="$(set -o pipefail; chain_recovery_both_stores_git ls-tree -r --name-only -z "$current" | jq -Rsc --argjson d "$delivered" '$d - split("\u0000")')" ||
    { chain_recovery_tree_read_failed "$record" "$current"; return 2; }
  if [ "$gone" != '[]' ]; then
    chain_recovery_why RERUN_REQUIRED RESULT_REMOVED "$record" "$(jq -r '.[0]' <<< "$gone")" || :
    return 0
  fi
  refs="$(jq -ce --arg u "$id" '(.units | map(.id) | index($u)) as $i | {own:.units[$i].implementation_refs, later:[.units[$i + 1:][].implementation_refs[]]}' "$UNITS_MANIFEST_LOCK")" ||
    { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return 2; }
  jq -e --argjson r "$refs" '
    def symbols($ids; $actions): [.implementation.points[] | select(.id as $p | $ids | index($p)) | .symbols[]? | select(.action as $a | $actions | index($a)) | {path, name}];
    symbols($r.own; ["ADD","MODIFY"]) as $own | any(symbols($r.later; ["REMOVE"])[]; . as $s | any($own[]; . == $s))' "$CONTRACT_FILE" >/dev/null || rc=$?
  case "$rc" in
    0) chain_recovery_why RERUN_REQUIRED RESULT_REMOVED "$CONTRACT_FILE" || :; return 0;;
    1) return 1;;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return 2;;
  esac
}

# Stronger than a pathname comparison: retain a checkpoint only when the
# sealed lineage, the existing contract, scope inputs, declared dependency
# references, and preceding rolling context still support it. A candidate still
# has to pass the normal deterministic checks on the current tree.
chain_recovery_reuse_candidate() { # id, current tree; 0 candidate, 1 not a candidate, 2 not decidable; the cause is in chain_recovery_why
  local id="$1" current="$2" old dir scope delta deps changed_refs prev action live historic rc=0 record="$WORK_DIR/units/$1/done-tree.json"
  dir="$(chain_recovery_result_dir)"
  old="$(jq -ers --arg u "$id" 'select(length == 2) | .[0] as $d | .[1]
    | select(.version == 1 and .unit_id == $u and .completed_at == $d.completed_at) | .tree | strings | select(test("^[0-9a-f]{40,64}$"))' "$WORK_DIR/units/$id/done.json" "$record" 2>/dev/null)" ||
    { chain_recovery_why RERUN_REQUIRED LINEAGE_UNPROVEN "$record"; return; }
  scope="$(unit_json "$id" | jq -ce '.scope')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
  chain_recovery_tree_required "$old" "$record" || return "$?"
  delta="$(chain_recovery_tree_delta "$old" "$current")" || { chain_recovery_tree_read_failed "$record" "$old" "$current"; return; }
  jq -e --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'any(.[]; in_scope($s))' <<< "$delta" >/dev/null || rc=$?
  case "$rc" in
    1) ;; # Byte-identical in its scope: the recorded trees themselves are the proof.
    0)
      chain_recovery_lineage_proven "$id" "$current" || return "$?"
      chain_recovery_result_removed "$id" "$current" || rc=$?
      case "$rc" in 0) return 1;; 1) ;; *) return 2;; esac;;
    *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return;;
  esac
  deps="$(jq -ce --argjson unit "$(unit_json "$id")" '
    $unit.test_refs as $owned |
    [$unit.implementation_refs[], (.implementation.tests[]? |
      .id as $id | select($owned | index($id)) | .implementation_refs[])] | unique' "$CONTRACT_FILE")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return; }
  for prev in $(unit_ids); do
    [ "$prev" != "$id" ] || break
    action="$(chain_recovery_action "$prev")" || { chain_recovery_why BLOCKED_UNSAFE EVIDENCE_MISMATCH "$dir/plan.json"; return; }
    case "$action" in rerun|revalidate|continue|resume) ;; *) continue;; esac
    [ -f "$dir/results/$prev/attempt.ready" ] || continue
    changed_refs="$(unit_json "$prev" | jq -ce '.implementation_refs + .test_refs')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
    rc=0
    jq -en --argjson deps "$deps" --argjson refs "$changed_refs" \
      'all($refs[]; . as $r | ($deps | index($r)) == null)' >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_why RERUN_REQUIRED DEPENDENCY_CHANGED "$CONTRACT_FILE" "$dir/results/$prev/attempt.ready"; return;;
      *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$CONTRACT_FILE"; return;;
    esac
    [ "$action" != continue ] || continue
    record="$WORK_DIR/units/$prev/context-updates.json"
    historic="$(tar -tf "$dir/unit-evidence.tar")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$dir/unit-evidence.tar"; return; }
    grep -qxF -- "units/$prev/context-updates.json" <<< "$historic" && [ -f "$record" ] ||
      { chain_recovery_why RERUN_REQUIRED CONTEXT_CHANGED "$record"; return; }
    historic="$(set -o pipefail; tar -xOf "$dir/unit-evidence.tar" "units/$prev/context-updates.json" | jq -ceS '[.updates[] | {upsert,remove}]')" &&
      live="$(jq -ceS '[.updates[] | {upsert,remove}]' "$record")" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$record"; return; }
    if [ "$historic" != "$live" ]; then
      local previous_scope
      previous_scope="$(unit_json "$prev" | jq -ce '.scope')" || { chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$UNITS_MANIFEST_LOCK"; return; }
      # A path-scoped REUSE note on a preceding unit's own file is not
      # an interface/constraint change on this unit. Preserve other kinds,
      # ambiguous subjects and notes on overlapping scope as dependencies.
      rc=0
      jq -en --argjson old "$historic" --argjson new "$live" --argjson a "$previous_scope" --argjson b "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'
        def relevant: . as $x | ($x.kind != "REUSE") or ($x.subject | in_scope($a) | not) or ($x.subject | in_scope($b));
        # Keep turn order: upsert then remove and remove then upsert have different effects.
        # Empty projected turns only contained irrelevant path-local REUSE notes.
        def projection: map({upsert:[.upsert[] | select(relevant)],remove:[.remove[] | select(relevant)]})
          | map(select((.upsert | length) + (.remove | length) > 0));
        ($old | projection) == ($new | projection)' >/dev/null || rc=$?
      case "$rc" in
        0) ;;
        1) chain_recovery_why RERUN_REQUIRED CONTEXT_CHANGED "$record"; return;;
        *) chain_recovery_why RETRY_CHECK GIT_EXEC_ERROR "$record"; return;;
      esac
    fi
  done
}

# What a rerun worker must keep working: later completed units whose accepted
# change touched this unit's scope, from the sealed trees and the contract.
chain_recovery_later_changes_block() { # unit → block text or none; 1 a recorded object is in neither store, 2 not readable
  local id="$1" unit scope paths refs seen=0 rc lines=""
  case "$(chain_recovery_action "$id")" in revalidate|rerun) ;; *) echo none; return 0;; esac
  scope="$(unit_json "$id" | jq -ce '.scope')" || return 2
  for unit in $(unit_ids); do
    if [ "$seen" = 0 ]; then [ "$unit" != "$id" ] || seen=1; continue; fi
    jq -e --arg u "$unit" 'any(.units[]; .id == $u and .prior_done != null)' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null || continue
    rc=0; chain_recovery_sealed_change "$unit" || rc=$?
    [ "$rc" != 1 ] || continue
    if [ "$rc" = 0 ]; then
      paths="$(chain_recovery_tree_delta "${CHAIN_RECOVERY_CHANGE% *}" "${CHAIN_RECOVERY_CHANGE#* }")" ||
        { rc=2; chain_recovery_tree_read_failed "$unit" "${CHAIN_RECOVERY_CHANGE% *}" "${CHAIN_RECOVERY_CHANGE#* }" || :; }
    fi
    if [ "$rc" != 0 ]; then
      [ "$CHAIN_RECOVERY_WHY" != BLOCKED_UNSAFE ] || return 1
      return 2
    fi
    paths="$(jq -r --argjson s "$scope" "$CHAIN_RECOVERY_IN_SCOPE_JQ"'map(select(in_scope($s))) | join(",")' <<< "$paths")" &&
      refs="$(unit_json "$unit" | jq -r '.implementation_refs | join(",")')" || return 2
    [ -z "$paths" ] || lines="$lines${lines:+$'\n'}unit=$unit implementation_refs=$refs paths=$paths"
  done
  printf '%s\n' "${lines:-none}"
}
