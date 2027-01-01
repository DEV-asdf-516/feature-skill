#!/usr/bin/env bash
# Deterministic checks, failure observations, final closure and progress catch-up.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# A confirmed failure is a result of this recovery generation, not a retryable
# timeout. Save it before handing control back to the worker path.
chain_recovery_record_failure() { # unit, planned evidence, checked tree, reason, [result directory]
  local dest tmp
  dest="${5:-$(chain_recovery_result_dir)/results/$1}" || return 1
  [ ! -L "$dest" ] && mkdir -p "$dest" || return 1
  tmp="$(mktemp "$dest/revalidate-failed.XXXXXX")" || return 1
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg unit "$1" --arg evidence "$2" --arg tree "$3" --arg reason "$4" --arg inputs "${6:-}" '{version:1,id:$id,unit:$unit,prior_evidence:$evidence,tree:$tree,reason:$reason,ignored_inputs_sha256:$inputs}' > "$tmp" &&
    mv "$tmp" "$dest/revalidate-failed.json"
}

chain_recovery_observe_failure() { # reserve stable proof independent from final failure publication
  local id="$1" prior="$2" tree="$3" why="$4" dest="$5" nonce="$6" inputs="$7" tmp
  tmp="$(mktemp "$dest/outcome.XXXXXX")" || return 1
  jq -nc --arg g "$CHAIN_RECOVERY_ID" --arg u "$id" --arg e "$prior" --arg t "$tree" --arg r "$why" --arg n "$nonce" --arg inputs "$inputs" \
    '{id:$g,unit:$u,prior_evidence:$e,tree:$t,reason:$r,run_id:$n,ignored_inputs_sha256:$inputs}' > "$tmp" &&
    mv "$tmp" "$dest/revalidate-observed-fail.json"
}

chain_recovery_publish_observed_failure() {
  local dest="$4" witness="$4/revalidate-observed-fail.json" why nonce inputs="$5"
  [ -f "$witness" ] && [ ! -L "$witness" ] &&
    [ -f "$dest/revalidate-running" ] && [ ! -L "$dest/revalidate-running" ] || return 1
  nonce="$(cat "$dest/revalidate-running")" || return 1
  why="$(jq -esr --arg g "$CHAIN_RECOVERY_ID" --arg u "$1" --arg t "$3" --arg e "$2" --arg n "$nonce" --arg inputs "$inputs" '
    select(length==1) | .[0] | select(.id==$g and .unit==$u and .tree==$t and .prior_evidence==$e and .run_id==$n and .ignored_inputs_sha256==$inputs) |
    .reason | select(.=="unit-check" or .=="targeted-test")' "$witness")" || return 1
  chain_recovery_record_failure "$1" "$2" "$3" "$why" "$dest" "$inputs" &&
    rm -f -- "$dest/revalidate-running"
}

# The tree, ignored inputs and plan inputs that a check started from must still hold after it.
chain_recovery_check_source() { # unit, tree, ignored inputs digest; 1 changed, 2 no answer
  local tree inputs
  tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$1")" || return 2
  [ "$tree" = "$2" ] && [ "$inputs" = "$3" ] || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN"
}

# A reservation whose outcome was never recorded is neither PASS nor FAIL.
# Keep it under another name so that the next ordinary run checks again.
chain_recovery_release_reservation() { # pending reservation, its nonce
  local archive="${1%/*}/interrupted-retry-$2"
  [[ "$2" =~ ^revalidate-receipt\.[a-zA-Z0-9]{6}$ ]] || return 1
  if ! ln "$1" "$archive" 2>/dev/null; then
    [ -f "$archive" ] && [ ! -L "$archive" ] && [ "$archive" -ef "$1" ] || return 1
  fi
  rm -f -- "$1"
}

chain_recovery_decide_failure() { # unit, mode, directory of a verified revalidate-failed.json, [test log]
  local reason=TARGETED_TEST_FAILED result=FAIL
  # A unit-check violation is confirmed before the targeted test starts.
  if jq -e '.reason == "unit-check"' "$3/revalidate-failed.json" >/dev/null; then reason=UNIT_CHECK_FAILED result=''; fi
  chain_recovery_decide "$1" "$2" RERUN_REQUIRED "$reason" true "$result" "$3/revalidate-failed.json" ${4:+"$4"}
}

chain_recovery_revalidate() { # unit ID, [mode]; 0 reused, 1 approved rerun, 2 neither (callers do not continue); always records a verdict
  local id="$1" mode="${2:-initial}" ud="$WORK_DIR/units/$1" dest prior tree n argv0 arg timeout check_rc=0 pending receipt nonce inputs observed rc=0 incoming
  local argv=() unset_env=() output="" result="" out=(chain_recovery_decide "$1" "${2:-initial}")
  dest="$(chain_recovery_result_dir)/results/$id"
  [ "$mode" = initial ] || dest="$dest/$mode"
  prior="$(chain_recovery_done_evidence "$id")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/done.json"; return; }
  case "$mode" in
  late-recheck-*|final-provisional-*)
    [[ "$mode" =~ ^(late-recheck|final-provisional)-[a-f0-9]{40,64}-[a-f0-9]{64}$ ]] || return 2
    ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) || { "${out[@]}" BLOCKED_UNSAFE DONE_INVALID false '' "$ud/done.json"; return; };;
  final-worker|final-text|final-preserve|final-late)
    unit_done_valid "$id" || { "${out[@]}" BLOCKED_UNSAFE DONE_INVALID false '' "$ud/done.json"; return; };;
  *)
    [ "$prior" = "$(jq -er --arg id "$id" '.units[] | select(.id == $id) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" ] ||
      { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/done.json" "$(chain_recovery_result_dir)/plan.json"; return; };;
  esac
  ! observed="$(chain_recovery_verdict_link "$id" "$mode")" || { "${out[@]}" BLOCKED_UNSAFE RECORD_SYMLINKED false '' "$observed"; return; }
  # New/removed/changed declarations (or a missing original ACK) require an
  # implementation turn. Only a changed source binding of an already ACKed
  # declaration may renew through the ordinary deterministic revalidation.
  incoming="$(unit_handoff_recovery_context "$id")" ||
    { "${out[@]}" BLOCKED_UNSAFE HANDOFF_EVIDENCE_INVALID false '' "$ud/done.json"; return; }
  unit_handoff_revalidation_eligible "$id" "$incoming" ||
    { "${out[@]}" RERUN_REQUIRED HANDOFF_IMPLEMENTATION_REQUIRED false '' "$ud/done.json"; return; }
  tree="$(snapshot_worktree_tree)" && observed="$(chain_recovery_live_ignored_manifest "$id")" &&
    inputs="$(printf '%s' "$observed" | sha256_stdin)" || { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false ''; return; }
  if [ -e "$dest/revalidate-failed.json" ] || [ -L "$dest/revalidate-failed.json" ]; then
    [ -f "$dest/revalidate-failed.json" ] && [ ! -L "$dest/revalidate-failed.json" ] &&
    jq -es --arg id "$CHAIN_RECOVERY_ID" --arg unit "$id" --arg evidence "$prior" --arg tree "$tree" --arg inputs "$inputs" '
      length == 1 and (.[0] | .version==1 and .id==$id and .unit==$unit and .prior_evidence==$evidence and .tree==$tree and .ignored_inputs_sha256==$inputs and
      (.reason=="unit-check" or .reason=="targeted-test"))' "$dest/revalidate-failed.json" >/dev/null ||
      { "${out[@]}" BLOCKED_UNSAFE FAILURE_RECORD_MISMATCH true '' "$dest/revalidate-failed.json"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest"
    return
  fi
  pending="$dest/revalidate-running"
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    if [ -e "$dest/revalidate-observed-fail.json" ] || [ -L "$dest/revalidate-observed-fail.json" ]; then
      chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" &&
        chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" ||
        { "${out[@]}" BLOCKED_UNSAFE FAILURE_RECORD_MISMATCH true '' "$dest/revalidate-observed-fail.json"; return; }
      chain_recovery_decide_failure "$id" "$mode" "$dest"
      return
    fi
    # The same completed test could have published PASS before interrupted
    # housekeeping. Bind the receipt to this run, not a previous PASS.
    receipt="$dest/revalidate.json"
    [ -f "$pending" ] && [ ! -L "$pending" ] && [ ! -L "$receipt" ] && nonce="$(cat "$pending")" ||
      { "${out[@]}" BLOCKED_UNSAFE RESERVATION_INVALID true '' "$pending" "$receipt"; return; }
    if [ -e "$receipt" ]; then
      jq -es --arg n "$nonce" 'if length != 1 or (.[0] | type) != "object" then error("not one receipt") else .[0].run_id == $n end' "$receipt" >/dev/null 2>&1 || rc=$?
    else
      rc=1
    fi
    case "$rc" in
      0) ;;
      1)
        chain_recovery_release_reservation "$pending" "$nonce" ||
          { "${out[@]}" BLOCKED_UNSAFE RESERVATION_INVALID true '' "$pending"; return; }
        "${out[@]}" RETRY_CHECK UNRECORDED_OUTCOME true '' "$dest/interrupted-retry-$nonce"
        return;;
      *) "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH true '' "$receipt"; return;;
    esac
    local persisted_log
    chain_recovery_receipt_integrity "$id" "$receipt" "$prior" &&
      jq -e --arg n "$nonce" --arg t "$tree" --arg i "$inputs" '.run_id==$n and .tree==$t and .ignored_inputs_sha256==$i' "$receipt" >/dev/null &&
      persisted_log="$(jq -er '.targeted_test_log' "$receipt")" &&
      chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH true '' "$receipt"; return; }
    if chain_recovery_receipt_legacy "$receipt"; then
      chain_recovery_release_reservation "$pending" "$nonce" ||
        { "${out[@]}" BLOCKED_UNSAFE RESERVATION_INVALID true '' "$pending"; return; }
      "${out[@]}" RETRY_CHECK LEGACY_RECEIPT_UNVERIFIED true '' "$receipt"
      return
    fi
    chain_recovery_receipt_check_current "$id" "$receipt" &&
      unit_handoff_receipt_current "$id" "$receipt" "$incoming" ||
      { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH true '' "$receipt"; return; }
    rm -f -- "$pending" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$pending"; return; }
    "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$receipt" "$persisted_log"
    return
  fi
  receipt="$dest/revalidate.json"
  chain_recovery_receipt_intact "$id" "$receipt" "$prior" || { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH false '' "$receipt"; return; }
  if [ "$mode" = initial ]; then
    ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) || { "${out[@]}" RERUN_REQUIRED DONE_INVALID false '' "$ud/done.json"; return; }
  fi
  # The persisted scope passed to unit_check_run must match the locked scope
  # used to compute its evidence fingerprints.
  chain_recovery_scope_matches "$id" "$ud" || { "${out[@]}" BLOCKED_UNSAFE SCOPE_LOCK_MISMATCH false '' "$ud/scope.json" "$UNITS_MANIFEST_LOCK"; return; }
  # Reservation cleanup is not loss of a completed check. Every mode (including
  # final-provisional children) reads its existing receipt before writing it.
  if [ -f "$receipt" ]; then
    if ! chain_recovery_receipt_legacy "$receipt" &&
       chain_recovery_late_pass_receipt "$id" "$receipt" "$tree" "$inputs" "$prior" &&
       unit_handoff_receipt_current "$id" "$receipt" "$incoming"; then
      chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" && chain_recovery_receipt_check_current "$id" "$receipt" ||
        { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH false '' "$receipt"; return; }
      # Rebuild the in-memory decision, but preserve an identical durable PASS.
      # A crash before verdict publication can publish it now without a recheck.
      chain_recovery_verdict_build "$id" "$mode" REVALIDATED_PASS CHECKS_PASSED true PASS "$receipt" "$(jq -r .targeted_test_log "$receipt")" || return 2
      if [ -f "$dest/verdict.json" ] && cmp -s <(jq -cS 'del(.recorded_at)' "$dest/verdict.json") <(jq -cS 'del(.recorded_at)' <<< "$CHAIN_RECOVERY_VERDICT_JSON"); then
        CHAIN_RECOVERY_VERDICT_FILE="$dest/verdict.json"
        return 0
      fi
      chain_recovery_verdict_write "$id" "$mode" || return 2
      return 0
    fi
    chain_recovery_preserve_receipt "$dest" || { "${out[@]}" RETRY_CHECK RECORD_FAILED false '' "$receipt"; return; }
  fi
  # The final freshness pass need not re-prove a lineage already reconciled
  # in this generation. It does have to rerun the deterministic checks.
  if [ "$mode" = initial ]; then
    chain_recovery_reuse_candidate "$id" "$tree" ||
      { "${out[@]}" "$CHAIN_RECOVERY_WHY" "$CHAIN_RECOVERY_WHY_REASON" false '' "${CHAIN_RECOVERY_WHY_EVIDENCE[@]}"; return; }
    "${out[@]}" REUSE_ELIGIBLE CANDIDATE false '' "$ud/done-tree.json" || return 2
  fi
  # Run the original deterministic suite sans worker. Do not accept a bare
  # no-op command as the only current evidence.
  while IFS= read -r -d '' arg; do argv+=("$arg"); done < <(unit_json "$id" | jq -j '.targeted_test.argv[] | ., "\u0000"')
  [ "${#argv[@]}" -gt 0 ] && timeout="$(unit_json "$id" | jq -r '.targeted_test.timeout_sec // empty')" ||
    { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false '' "$UNITS_MANIFEST_LOCK"; return; }
  argv0="${argv[0]}"
  case "${argv0##*/}" in true|:) "${out[@]}" RERUN_REQUIRED NOOP_TEST false '' "$UNITS_MANIFEST_LOCK"; return;; esac
  unit_test_command_require "$id" "$argv0"; argv[0]="$UNIT_TEST_ARGV0"
  # Reserve the attempt before starting either check. Only a fully recorded
  # verdict, or an actually observed timeout/inconclusive outcome, closes it.
  mkdir -p "$dest" && receipt="$(mktemp "$dest/revalidate-receipt.XXXXXX")" && nonce="${receipt##*/}" &&
    printf '%s\n' "$nonce" > "$receipt" && ln "$receipt" "$pending" && rm -f -- "$receipt" ||
    { "${out[@]}" RETRY_CHECK RECORD_FAILED false '' "$pending"; return; }
  unit_check_run "$id" "$ud" "unit $id chain recovery" || check_rc=$?
  case "$check_rc" in 0|10|20) ;; *) rm -f -- "$pending"; "${out[@]}" RETRY_CHECK UNIT_CHECK_ERROR true '' "$ud/unit-check"; return;; esac
  chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
  if [ "$rc" = 0 ] && [ "$check_rc" = 20 ]; then
    chain_recovery_observe_failure "$id" "$prior" "$tree" unit-check "$dest" "$nonce" "$inputs" &&
      chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest"
    return
  fi
  if [ "$rc" = 0 ]; then
    for n in $TARGETED_TEST_UNSET_ENV; do unset_env+=(-u "$n"); done
    n="$(( $(unit_verify_last_n "$ud") + 1 ))"
    output="$ud/targeted-test-$(printf '%02d' "$n").log"
    [ ! -e "$output" ] && [ ! -L "$output" ] || { "${out[@]}" BLOCKED_UNSAFE LOG_PATH_OCCUPIED true '' "$output"; return; }
    bounded_group_run "unit $id recovery test" "${timeout:-${TARGETED_TEST_TIMEOUT_SEC:-1800}}" 10 "$output.timeout" "$output" "$PWD" env ${unset_env[@]+"${unset_env[@]}"} "${argv[@]}" ||
      { "${out[@]}" RETRY_CHECK TEST_EXEC_ERROR true '' "$output"; return; }
    test_outcome_classify "$output"
    case "$TEST_OUTCOME" in TIMEOUT|INCONCLUSIVE) result="$TEST_OUTCOME";; esac
    chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
    [ "$rc" != 0 ] || [ "$prior" = "$(chain_recovery_done_evidence "$id")" ] || rc=1
  fi
  case "$rc" in
    0) ;;
    2) "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR true "$result" ${output:+"$output"}; return;;
    *) "${out[@]}" BLOCKED_UNSAFE SOURCE_CHANGED_DURING_CHECK true "$result" "$ud/done.json" ${output:+"$output"}; return;;
  esac
  if [ -n "$result" ]; then
    rm -f -- "$pending"
    "${out[@]}" RETRY_CHECK "TARGETED_TEST_$result" true "$result" "$output"
    return
  fi
  if [ "$BOUNDED_EXIT_CODE" != 0 ]; then
    chain_recovery_observe_failure "$id" "$prior" "$tree" targeted-test "$dest" "$nonce" "$inputs" &&
      chain_recovery_publish_observed_failure "$id" "$prior" "$tree" "$dest" "$inputs" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest" "$output"; return; }
    chain_recovery_decide_failure "$id" "$mode" "$dest" "$output"
    return
  fi
  [ "$incoming" = "$(unit_handoff_recovery_context "$id")" ] ||
    { "${out[@]}" BLOCKED_UNSAFE HANDOFF_CHANGED_DURING_CHECK true '' "$ud/done.json"; return; }
  chain_recovery_write_receipt "$id" "$dest" "$prior" "$tree" "$inputs" "$observed" "$nonce" "$output" "$incoming" &&
    rm -f -- "$pending" || { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest/revalidate.json"; return; }
  "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$dest/revalidate.json" "$output" || return "$?"
  log "unit $id: 복구 완료 증거 보존, 현 계약·targeted test 재검증 통과(재검증에서 새 워커 없음)"
}

chain_recovery_finish_units() { # 0 finished, 3 continue the unit loop, 2 stop with a verdict
  local base="$WORK_DIR/recovery" dest id rec tested tree progress rc=0 mode snapshot inputs empty link prior
  dest="$(chain_recovery_result_dir)"
  [ -n "$CHAIN_RECOVERY_PLAN" ] && all_units_done || { chain_recovery_stop_verdict "" 1 DONE_INVALID "$WORK_DIR/units"; return 2; }
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || { chain_recovery_stop_verdict "" "$?" APPROVED_INPUTS_CHANGED "$dest/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK"; return 2; }
  tree="$(snapshot_worktree_tree)" && snapshot="$(chain_recovery_live_ignored_sha)" && empty="$(printf '[]' | sha256_stdin)" ||
    { chain_recovery_stop_verdict "" 2 GIT_EXEC_ERROR; return 2; }
  progress="$(chain_recovery_progress_tree)" || rc=$?
  [ "$rc" != 0 ] || [ "$tree" = "$progress" ] || rc=1
  [ "$rc" = 0 ] || { chain_recovery_stop_verdict "" "$rc" SOURCE_CHANGED "$dest/plan.json" "$dest/progress.json"; return 2; }
  if read -r id mode link < <(chain_recovery_final_link "$tree"); then chain_recovery_stop_at "$id" "$mode" 1 RECORD_SYMLINKED "$link"; return 2; fi
  for id in $(unit_ids); do
    mode="$(chain_recovery_final_mode "$id")"
    if [ "$mode" = late-recheck ]; then
      chain_recovery_settle_late "$id" || return "$?"
      continue
    fi
    inputs="$(chain_recovery_live_ignored_sha "$id")" || { chain_recovery_stop_at "$id" "$mode" 2 GIT_EXEC_ERROR; return 2; }
    if [ "$mode" = final-provisional ]; then
      rec="$dest/results/$id/revalidate.json"
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      prior="$(chain_recovery_done_evidence "$id")" && chain_recovery_receipt_integrity "$id" "$rec" "$prior" &&
        tested="$(jq -er '.tree | select(type=="string" and test("^[0-9a-f]{40,64}$"))' "$rec")" ||
        { chain_recovery_stop_at "$id" "$mode" 1 RECEIPT_MISMATCH "$rec"; return 2; }
      if ! chain_recovery_receipt_legacy "$rec" && [ "$tested" = "$tree" ] && jq -e --arg i "$inputs" '.ignored_inputs_sha256 == $i' "$rec" >/dev/null &&
        unit_handoff_receipt_current "$id" "$rec"; then continue; fi
      mode="final-provisional-$tree-$inputs"
    else
      tested="$(worker_unit_done_tree "$id")" || { chain_recovery_stop_at "$id" "$mode" 1 DONE_INVALID "$WORK_DIR/units/$id/done-tree.json"; return 2; }
      if [ "$tested" = "$tree" ] && [ "$inputs" = "$empty" ]; then continue; fi
    fi
    # Targeted tests can load files outside declared unit/check paths, so only
    # a PASS on the exact current tree closes a checkpoint. Preserved code has
    # no authority to rerun, but its original check still has to pass here.
    rc=0; chain_recovery_revalidate "$id" "$mode" || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_final_failure "$id" "$mode" "$tree" "$inputs"; return;;
      *) return 2;;
    esac
  done
  if inputs="$(chain_recovery_live_ignored_sha)" && progress="$(snapshot_worktree_tree)"; then
    [ "$tree" = "$progress" ] && [ "$snapshot" = "$inputs" ] || { chain_recovery_stop_verdict "" 1 SOURCE_CHANGED_DURING_CHECK "$dest/plan.json" "$dest/progress.json"; return 2; }
  else chain_recovery_stop_verdict "" 2 GIT_EXEC_ERROR; return 2; fi
  [ -f "$base/active.json" ] && [ ! -L "$base/active.json" ] && [ ! -e "$dest/finished" ] && [ ! -L "$dest/finished" ] ||
    { chain_recovery_stop_verdict "" 1 ACTIVE_RECORD_INVALID "$base/active.json" "$dest/finished"; return 2; }
  chain_recovery_close_obligations || { recovery_guard_publish RETRY_CHECK RECORD_FAILED "$base/obligations"; return 2; }
  mv "$base/active.json" "$dest/finished" || { recovery_guard_publish RETRY_CHECK RECORD_FAILED "$dest/finished"; return 2; }
  log "사슬 복구 $CHAIN_RECOVERY_ID: unit 완료 검증과 보존 기록을 확정했습니다. 기존 최종 리뷰·검증으로 진행합니다."
  CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
}

chain_recovery_progress_tree() { # 1 an invalid record, 2 an unreadable one
  local dir record
  dir="$(chain_recovery_result_dir)"
  if [ -e "$dir/progress.json" ] || [ -L "$dir/progress.json" ]; then
    [ -f "$dir/progress.json" ] && [ ! -L "$dir/progress.json" ] || return 1
    record="$(cat "$dir/progress.json")" || return 2
    jq -esr --arg id "$CHAIN_RECOVERY_ID" 'select(length == 1) | .[0] |
      select(.version == 1 and .id == $id) | .tree | select(type == "string" and test("^[0-9a-f]{40,64}$"))' <<< "$record" || return 1
  else
    jq -er '.tree | select(type == "string" and test("^[0-9a-f]{40,64}$"))' <<< "$CHAIN_RECOVERY_PLAN" || return 1
  fi
}

chain_recovery_source_permitted() { # next unit ID, after runner lock; 1 mismatch, 2 a snapshot or read failed without an answer
  local id="$1" prev tree
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  # Native workers use their existing pre-state, result and scope checks. A
  # pending request for any other unit/site cannot authorize source drift here.
  if [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; then
    native_worker_pending "$id" || return 1
    return 0
  fi
  prev="$(chain_recovery_progress_tree)" || return "$?"
  tree="$(chain_recovery_live_tree)" || return 2
  [ "$prev" = "$tree" ] && return 0
  if [ "$(doc_gap_next_step)" = WORKER_PENDING ] &&
      [ "$(doc_gap_field '.unit_id')" = "$id" ] &&
      doc_gap_resolved_current && chain_recovery_gap_permitted; then
    return 0
  fi
  chain_recovery_accepted_successor "$id" "$prev" "$tree"
}

chain_recovery_accepted_successor() { # unit, last proven tree, candidate tree
  local id="$1" prev="$2" tree="$3" dest f tag
  dest="$(chain_recovery_result_dir)/results/$id"
  [ -f "$dest/attempt.ready" ] && [ ! -L "$dest/attempt.ready" ] &&
    [ "$(cat "$dest/attempt.ready")" = "$CHAIN_RECOVERY_ID" ] || return 1
  local ud="$WORK_DIR/units/$id"
  [ -f "$ud/before.tree" ] && [ "$(cat "$ud/before.tree")" = "$prev" ] || return 1
  # After an interrupted completed turn, defer acceptance to run_unit. It
  # rechecks the recorded tree, result, contract, scope and normal tests.
  for f in "$ud"/test-fix-*-after.tree "$ud/worker-after.tree"; do
    [ -f "$f" ] && [ "$(cat "$f")" = "$tree" ] || continue
    tag="${f##*/}"; tag="${tag%-after.tree}"
    chain_recovery_worker_accepted "$id" "$tag" "$ud" &&
      worker_result_valid "$ud/$tag-result.json" &&
      jq -e '.status == "DONE"' "$ud/$tag-result.json" >/dev/null &&
      unit_worker_contract_current "$id" "$ud" && return 0
  done
  return 1
}

chain_recovery_progress_record() { # after ordinary result acceptance; 1 mismatch, 2 a snapshot, read or write failed without an answer
  local id="$1" dir tree tmp
  unit_done_valid "$id" || return 1
  chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || return "$?"
  dir="$(chain_recovery_result_dir)"
  tree="$(snapshot_worktree_tree)" && tmp="$(mktemp "$dir/progress.XXXXXX")" || return 2
  jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg unit "$id" --arg tree "$tree" \
    '{version:1, id:$id, unit:$unit, tree:$tree}' > "$tmp" && mv "$tmp" "$dir/progress.json" || return 2
}

# A worker's durable DONE can survive a crash before the recovery progress
# record. Advance only from that attempt's approved source to its exact DONE
# tree. Do not take the current filesystem as a substitute checkpoint.
chain_recovery_catch_up() { # already valid completed unit; 1 mismatch, 2 a snapshot, read or write failed without an answer
  local id="$1" ud="$WORK_DIR/units/$1" dest before start after current
  dest="$(chain_recovery_result_dir)/results/$id"
  chain_recovery_unit_admissible "$id" || return 1
  [ -f "$dest/attempt.ready" ] || return 0
  before="$(chain_recovery_progress_tree)" || return "$?"
  [ -f "$ud/before.tree" ] || return 0
  start="$(cat "$ud/before.tree")" || return 2
  [ "$start" = "$before" ] || return 0
  cat "$ud/done.json" "$ud/done-tree.json" >/dev/null || return 2
  after="$(worker_unit_done_tree "$id")" || return 1
  current="$(snapshot_worktree_tree)" || return 2
  [ "$current" = "$after" ] || return 0
  chain_recovery_progress_record "$id"
}
