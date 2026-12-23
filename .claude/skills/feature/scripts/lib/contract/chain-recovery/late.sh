#!/usr/bin/env bash
# Late-repair budget, dispatch authorization, archived attempts and resumption.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# A late deterministic failure on a unit whose approved action already
# allows worker repair receives one more scoped attempt. Preserve both the
# old source tree and its entire attempt record before moving any of it.
chain_recovery_late_repair_unused() { # unit whose action authorizes a worker and whose single final repair is left
  local late="$(chain_recovery_result_dir)/results/$1/late.json"
  case "$(chain_recovery_action "$1")" in rerun|revalidate|resume|continue) ;; *) return 1;; esac
  jq -e --arg u "$1" 'if .version == 2 then .grants[$u].final_repair == 1 else .final_repair_limit == 1 end' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null &&
    [ ! -e "$late" ] && [ ! -L "$late" ]
}

# Worker and test-fix turns of the unit's current attempt. A delivered answer reuses
# the worker slot, so its dispatch record counts as a turn of its own.
chain_recovery_attempt_turns() { # unit
  local id="$1" dir f turns=0 event earlier='{}' discarded previous='[]'
  dir="$(chain_recovery_result_dir)"
  for f in "$WORK_DIR/units/$id"/worker-before.tree "$WORK_DIR/units/$id"/test-fix-[0-9][0-9]-before.tree; do
    [ ! -e "$f" ] || turns=$((turns + 1))
  done
  discarded="$(chain_recovery_discarded_calls "$id")" || return 1
  if chain_recovery_attempt_phase "$id" late.ready; then
    earlier="$(jq -c '.previous_gap_witnesses // {}' "$dir/results/$id/late.json")" &&
      previous="$(jq -ce --argjson calls "$discarded" '.previous_discarded_requests // $calls | arrays' "$dir/results/$id/late.json")" || return 1
    # Older late receipts predate this counter; all archived first-call discards
    # precede late authorization (retirement is forbidden once late.json exists).
    jq -e --argjson current "$discarded" '(. - $current)==[]' <<< "$previous" >/dev/null || return 1
  fi
  turns=$((turns + $(jq --argjson prior "$previous" '(. - $prior) | length' <<< "$discarded")))
  for f in "$dir"/dispatched-gap-*; do
    [ -f "$f" ] || continue
    [[ "$(cat "$f")" == "$CHAIN_RECOVERY_ID:$id:"* ]] || continue
    event="gap-${f##*/dispatched-gap-}.json"
    jq -e --arg e "$event" 'has($e)' <<< "$earlier" >/dev/null || turns=$((turns + 1))
  done
  printf '%s\n' "$turns"
}

chain_recovery_budget_exhausted() { # unit, test_executed, test_result or '', evidence...; records the verdict for the stop that follows
  local id="$1"
  shift
  chain_recovery_decide "$id" initial REPLAN_REQUIRED BUDGET_EXHAUSTED "$@" || :
  FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
}

chain_recovery_dispatch_permitted() { # as chain_recovery_budget_exhausted; 0 one more turn is granted
  local grant turns
  jq -e '.version == 2' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null || return 0
  if ! grant="$(jq -er --arg u "$1" '.grants[$u].worker_calls' <<< "$CHAIN_RECOVERY_PLAN")" || ! turns="$(chain_recovery_attempt_turns "$1")"; then
    chain_recovery_decide "$1" initial BLOCKED_UNSAFE ATTEMPT_BUDGET_UNREADABLE "${@:2}" || :
    FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
    return 1
  fi
  [ "$turns" -ge "$grant" ] || return 0
  chain_recovery_budget_exhausted "$@"
  return 1
}

chain_recovery_authorize_late() { # id, failure directory, final source tree
  local id="$1" failed="$2/revalidate-failed.json" tree="$3" dest old temp inputs old_worker="" had_attempt=false witnesses='{}' witness digest discarded
  dest="$(chain_recovery_result_dir)/results/$id"
  chain_recovery_late_repair_unused "$id" && [ -f "$failed" ] && [ ! -L "$failed" ] || return 1
  old="$(chain_recovery_done_evidence "$id")" && inputs="$(chain_recovery_live_ignored_sha "$id")" || return 1
  if chain_recovery_attempt_phase "$id" attempt.ready; then had_attempt=true; fi
  jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg e "$old" --arg t "$tree" --arg i "$inputs" '
    length==1 and (.[0] | .id==$p and .unit==$u and .prior_evidence==$e and .tree==$t and .ignored_inputs_sha256==$i and
    (.reason=="unit-check" or .reason=="targeted-test"))' "$failed" >/dev/null || return 1
  [ ! -L "$dest/accepted-worker" ] || return 1
  if [ -f "$dest/accepted-worker" ]; then old_worker="$(sha256_stdin < "$dest/accepted-worker")" || return 1; fi
  for witness in "$(chain_recovery_result_dir)"/gap-*.json; do
    chain_recovery_current_gap_witness "$id" "$witness" || continue
    digest="$(sha256_stdin < "$witness")" &&
      witnesses="$(jq -c --arg k "${witness##*/}" --arg h "$digest" '.+{($k):$h}' <<< "$witnesses")" || return 1
  done
  discarded="$(chain_recovery_discarded_calls "$id")" || return 1
  temp="$(mktemp -d "$dest/late-prepare.XXXXXX")" || return 1
  tar -cf "$temp/units.tar" -C "$WORK_DIR" "units/$id" || return 1
  [ "$old" = "$(chain_recovery_done_evidence "$id")" ] &&
    [ "$tree" = "$(snapshot_worktree_tree)" ] && [ "$inputs" = "$(chain_recovery_live_ignored_sha "$id")" ] || return 1
  [ ! -e "$dest/late-evidence.tar" ] && [ ! -L "$dest/late-evidence.tar" ] ||
    mv "$dest/late-evidence.tar" "$temp/unpublished.tar" || return 1
  mv "$temp/units.tar" "$dest/late-evidence.tar" || return 1
  jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg t "$tree" --arg e "$old" \
    --arg s "$(sha256_stdin < "$dest/late-evidence.tar")" --arg i "$inputs" --argjson had "$had_attempt" --arg wr "$old_worker" --argjson gw "$witnesses" --argjson discarded "$discarded" \
    '{id:$p,unit:$u,tree:$t,done_evidence:$e,archive_sha:$s,ignored_inputs_sha256:$i,previous_attempt_ready:$had,previous_worker_receipt:$wr,previous_gap_witnesses:$gw,previous_discarded_requests:$discarded}' > "$temp/receipt" &&
    ln "$temp/receipt" "$dest/late.json"
}

chain_recovery_late_archive_valid() {
  local id="$1" dest archive sha
  dest="$(chain_recovery_result_dir)/results/$id"
  archive="$dest/late-evidence.tar"
  [ -f "$dest/late.json" ] && [ ! -L "$dest/late.json" ] &&
    [ -f "$archive" ] && [ ! -L "$archive" ] || return 1
  sha="$(sha256_stdin < "$archive")" || return 1
  jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg s "$sha" '
    length==1 and (.[0] | .id==$p and .unit==$u and .archive_sha==$s)' "$dest/late.json" >/dev/null
}

# An ignored file may change after we recorded the failure but before old
# attempt files are touched. Do not use that failure as worker authority.
# A current PASS resolves the obligation for this exact source/input snapshot
# while leaving every former observation and the old DONE intact.
chain_recovery_late_pass_receipt() { # unit, file, expected tree, expected inputs, done evidence
  chain_recovery_receipt_integrity "$1" "$2" "$5" &&
    jq -e --arg t "$3" --arg i "$4" '.tree==$t and .ignored_inputs_sha256==$i' "$2" >/dev/null
}

chain_recovery_late_pass_current() { # id, result directory
  local id="$1" tree inputs prior
  tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$id")" &&
    prior="$(chain_recovery_done_evidence "$id")" || return 1
  ! chain_recovery_receipt_legacy "$2/late-recheck-$tree-$inputs/revalidate.json" &&
    chain_recovery_late_pass_receipt "$id" "$2/late-recheck-$tree-$inputs/revalidate.json" "$tree" "$inputs" "$prior"
}

# A recovered baseline can be provisional again after subsequent authorized
# work. Use its durable PASS to traverse only proven progress/accepted output.
# New calls and final completion still need a PASS on the current context.
chain_recovery_late_pass_provisional() { # id, result directory; 1 no usable PASS, 2 a snapshot or read failed without an answer
  local id="$1" dest="$2" file phase tree inputs prior current progress next found=0
  current="$(snapshot_worktree_tree)" || return 2
  progress="$(chain_recovery_progress_tree)" || return "$?"
  prior="$(chain_recovery_done_evidence "$id")" || return 1
  if [ "$current" != "$progress" ]; then
    for next in $(unit_ids); do
      [ "$next" != "$id" ] || { found=1; continue; }
      if [ "$found" = 1 ] &&
         { chain_recovery_accepted_successor "$next" "$progress" "$current" ||
           chain_recovery_worker_gap_current "$next"; }; then found=2; break; fi
    done
    [ "$found" = 2 ] || return 1
  fi
  for file in "$dest"/late-recheck-*/revalidate.json; do
    phase="${file%/*}"; phase="${phase##*/}"
    [[ "$phase" =~ ^late-recheck-([a-f0-9]{40,64})-([a-f0-9]{64})$ ]] || continue
    tree="${BASH_REMATCH[1]}"; inputs="${BASH_REMATCH[2]}"
    [ "$tree" != "$current" ] || chain_recovery_receipt_legacy "$file" || continue
    chain_recovery_late_pass_receipt "$id" "$file" "$tree" "$inputs" "$prior" &&
      chain_recovery_receipt_inputs "$id" "$file" && return 0
  done
  return 1
}

# The new-call receipt binds both the checked tree and ignored inputs. A
# repair selected earlier in the chain can legitimately advance the tree.
chain_recovery_late_dispatch_tree() { # unit
  local id="$1" proof="$(chain_recovery_result_dir)/results/$1/late-dispatch"
  [ -f "$proof" ] && [ ! -L "$proof" ] &&
    jq -esr --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" '
      select(length==1) | .[0] | select(.id==$p and .unit==$u) |
      .tree | select(type=="string" and test("^[a-f0-9]{40,64}$"))' "$proof"
}

chain_recovery_late_dispatch_current() { # unit[, already-sampled tree]
  local id="$1" tree="${2:-}" proof inputs authorized
  proof="$(chain_recovery_result_dir)/results/$id/late-dispatch"
  authorized="$(chain_recovery_late_dispatch_tree "$id")" || return 1
  [ -n "$tree" ] || tree="$(snapshot_worktree_tree)" || return 1
  [ "$authorized" = "$tree" ] && inputs="$(chain_recovery_live_ignored_sha "$id")" &&
    jq -es --arg i "$inputs" 'length==1 and .[0].ignored_inputs_sha256==$i' "$proof" >/dev/null
}

chain_recovery_late_source_current() { # allow only the current verified progress tree; 1 mismatch, 2 no answer
  local tree="$1" progress live
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  progress="$(chain_recovery_progress_tree)" || return "$?"
  live="$(snapshot_worktree_tree)" || return 2
  [ "$tree" = "$progress" ] && [ "$tree" = "$live" ]
}

# An interrupted retirement is reversible metadata, unlike a dispatched
# worker. Restore only the sealed old records before testing changed inputs.
# Every original byte remains in the archive; never rewrite worktree or index.
chain_recovery_unretire_late() { # id, late result directory, unit dir
  local id="$1" dest="$2" ud="$3" old="$2/late-retired" f dst
  chain_recovery_late_archive_valid "$id" || return 1
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  [ ! -L "$old" ] || return 1
  local tree discard
  tree="$(snapshot_worktree_tree)" && chain_recovery_late_source_current "$tree" || return 1
  if ! chain_recovery_attempt_phase "$id" late-unretiring; then
    if chain_recovery_attempt_phase "$id" late.ready; then
      # Once retirement committed, any live pre-call marker belongs to
      # the new attempt and can mean it already dispatched.
      for f in "$ud"/worker-before.tree "$ud"/test-fix-*-before.tree; do
        [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
      done
    fi
    chain_recovery_attempt_mark "$id" late-unretiring || return 1
  fi
  if chain_recovery_attempt_phase "$id" late.ready &&
     { [ -e "$old/before.tree" ] || [ -L "$old/before.tree" ]; } &&
     { [ -e "$ud/before.tree" ] || [ -L "$ud/before.tree" ]; }; then
    # run_unit may have written its new starting tree without making a
    # request. Archive that exact generated marker, not the old proof.
    local dispatch_tree
    dispatch_tree="$(chain_recovery_late_dispatch_tree "$id")" &&
      [ ! -L "$ud/before.tree" ] && [ -f "$ud/before.tree" ] &&
      cmp -s "$ud/before.tree" <(printf '%s\n' "$dispatch_tree") || return 1
    discard="$(mktemp -d "$dest/late-unused.XXXXXX")" &&
      mv "$ud/before.tree" "$discard/before.tree" || return 1
  fi
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$old" "$dest/late-evidence.tar" || return 1
  for f in "$old"/*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    case "${f##*/}" in
      accepted-worker|accepted-test-fix-*) dst="$dest/${f##*/}";;
      before.tree|done.json|done-tree.json|worker-before.tree|worker-after.tree|worker-result.json|test-fix-*-before.tree|test-fix-*-after.tree|test-fix-*-result.json)
        dst="$ud/${f##*/}";;
      *) return 1;;
    esac
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -e "$dst" ] && [ ! -L "$dst" ] && mv "$f" "$dst" || return 1
  done
  if jq -e '.previous_attempt_ready==false' "$dest/late.json" >/dev/null; then
    rm -f -- "$dest/attempt.ready" || return 1
  else
    jq -e '.previous_attempt_ready==true' "$dest/late.json" >/dev/null || return 1
  fi
  rm -f -- "$dest/late.ready" "$dest/late-dispatch" &&
    { [ ! -d "$old" ] || rmdir "$old"; } && rm -f -- "$dest/late-unretiring"
}

# 0 the repair may start, 3 a recheck on new inputs passed, 1 mismatch, 2 no answer or a recorded stop verdict
chain_recovery_start_late() { # restartable archive of an explicitly authorized late attempt
  local id="$1" ud="$WORK_DIR/units/$1" dest retired f target tree inputs proof rc=0
  dest="$(chain_recovery_result_dir)/results/$id"
  retired="$dest/late-retired"
  chain_recovery_late_archive_valid "$id" || return 1
  if chain_recovery_attempt_phase "$id" late-unretiring; then
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  elif chain_recovery_attempt_phase "$id" late.ready; then
    # Existing accepted output, unlike a new call, must be resumed into
    # checks with the inputs named by that output, not the pre-call set.
    native_worker_pending "$id" && return 0
    chain_recovery_worker_gap_current "$id" && return 0
    local before current
    before="$(chain_recovery_progress_tree)" || return "$?"
    current="$(snapshot_worktree_tree)" || return 2
    if chain_recovery_accepted_successor "$id" "$before" "$current" ||
       chain_recovery_late_dispatch_current "$id"; then return 0; fi
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  elif { [ -e "$dest/late-dispatch" ] || [ -L "$dest/late-dispatch" ]; } &&
      ! chain_recovery_late_dispatch_current "$id"; then
    # Retirement might have moved only part of its inventory.
    chain_recovery_unretire_late "$id" "$dest" "$ud" || return 1
  fi
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  tree="$(snapshot_worktree_tree)" || return 2
  chain_recovery_late_source_current "$tree" || return "$?"
  inputs="$(chain_recovery_live_ignored_sha "$id")" || return 2
  if [ -e "$dest/late-dispatch" ] || [ -L "$dest/late-dispatch" ]; then
    chain_recovery_late_dispatch_current "$id" "$tree" || return 1
  else
    if ! jq -e --arg t "$tree" --arg i "$inputs" '.tree==$t and .ignored_inputs_sha256==$i' "$dest/late.json" >/dev/null ||
       chain_recovery_receipt_legacy "$dest/late-recheck-$tree-$inputs/revalidate.json"; then
      [ ! -e "$retired" ] && [ ! -L "$retired" ] || return 1
      chain_recovery_revalidate "$id" "late-recheck-$tree-$inputs" || rc=$?
      case "$rc" in
        0) chain_recovery_late_pass_current "$id" "$dest" && return 3; return 1;;
        1) :;; # A fresh failure can use the same scoped one-attempt authority.
        *) return 2;;
      esac
    fi
    chain_recovery_late_source_current "$tree" &&
      [ "$inputs" = "$(chain_recovery_live_ignored_sha "$id")" ] || return 1
    proof="$(mktemp "$dest/dispatch.XXXXXX")" &&
      jq -nc --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg t "$tree" --arg i "$inputs" \
        '{id:$p,unit:$u,tree:$t,ignored_inputs_sha256:$i}' > "$proof" &&
      ln "$proof" "$dest/late-dispatch" || return 1
  fi
  [ ! -L "$retired" ] && mkdir -p "$retired" || return 1
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$retired" "$dest/late-evidence.tar" || return 1
  for f in "$ud"/before.tree "$ud"/done.json "$ud"/done-tree.json "$ud"/worker-before.tree "$ud"/worker-after.tree \
      "$ud"/worker-result.json "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json \
      "$dest"/accepted-worker "$dest"/accepted-test-fix-*; do
    [ ! -L "$f" ] || return 1
    [ -e "$f" ] || continue
    target="$retired/${f##*/}"
    [ -f "$f" ] && [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$f" "$target" || return 1
  done
  chain_recovery_retirement_inventory_valid "$id" "$ud" "$retired" "$dest/late-evidence.tar" &&
    chain_recovery_attempt_mark "$id" attempt.ready && chain_recovery_attempt_mark "$id" late.ready
}
