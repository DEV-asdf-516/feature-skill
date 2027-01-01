#!/usr/bin/env bash
# Reuse/stop verdicts, text-only approval and final admission.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

chain_recovery_action() { # id; activated plan is already verified at runner entry
  jq -er --arg id "$1" '.units[] | select(.id == $id) | .action' <<< "$CHAIN_RECOVERY_PLAN"
}

chain_recovery_result_dir() {
  printf '%s\n' "$WORK_DIR/recovery/approved/$CHAIN_RECOVERY_ID"
}

# ---------- Verdicts ----------
# Every recovery decision leaves one record in the vocabulary REUSE_ELIGIBLE, REVALIDATED_PASS, RERUN_REQUIRED,
# RETRY_CHECK, REPLAN_REQUIRED, BLOCKED_UNSAFE. The record explains a decision; it is never a receipt that
# authorizes one, so losing it cannot turn a stop into a reuse. CHAIN_RECOVERY_VERDICT_JSON also carries a
# verdict whose directory must not be written (a symlink), so that the stop can still publish it.
chain_recovery_verdict() { # unit, phase (a result mode), verdict, reason, test_executed, test_result or '', evidence...
  chain_recovery_verdict_build "$@" && chain_recovery_verdict_write "$1" "$2"
}

chain_recovery_verdict_build() { # as chain_recovery_verdict; leaves the object in CHAIN_RECOVERY_VERDICT_JSON and writes nothing
  local unit="$1" verdict="$3" reason="$4" executed="$5" result="$6" phase="$2" attempt=none f
  shift 6
  CHAIN_RECOVERY_VERDICT_FILE=""
  case "$phase" in late-recheck-*) phase=late-recheck;; final-provisional-*) phase=final-provisional;; esac
  for f in "$WORK_DIR/units/$unit"/worker-before.tree "$WORK_DIR/units/$unit"/worker-result.json "$WORK_DIR/units/$unit"/test-fix-[0-9][0-9]-*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    f="${f##*/}"
    case "$f" in worker-*) attempt=worker;; *) attempt="${f:0:11}";; esac
  done
  if [ "$phase" = late-recheck ] || [ "$phase" = final-late ] || chain_recovery_attempt_phase "$unit" late.ready; then attempt=late; fi
  CHAIN_RECOVERY_VERDICT_JSON="$(recovery_verdict_json "$CHAIN_RECOVERY_ID" "$unit" "$phase" "$attempt" "$verdict" "$reason" "$executed" "$result" "$@")"
}

chain_recovery_verdict_link() { # unit, result mode → the symlink on the way to its verdict; 1 none
  local dest f
  dest="$(chain_recovery_result_dir)/results"
  local path=("$dest" "$dest/$1")
  dest="$dest/$1"
  case "$2" in initial|text-only) ;; *) dest="$dest/$2"; path+=("$dest");; esac
  for f in "${path[@]}" "$dest/verdict.json"; do
    [ ! -L "$f" ] || { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

chain_recovery_verdict_write() { # unit, result mode; the built verdict, never through a symlink
  local dest tmp
  dest="$(chain_recovery_result_dir)/results/$1"
  case "$2" in initial|text-only) ;; *) dest="$dest/$2";; esac
  ! chain_recovery_verdict_link "$1" "$2" >/dev/null && mkdir -p "$dest" || return 1
  tmp="$(mktemp "$dest/verdict.XXXXXX")" && printf '%s\n' "$CHAIN_RECOVERY_VERDICT_JSON" > "$tmp" && mv "$tmp" "$dest/verdict.json" || return 1
  CHAIN_RECOVERY_VERDICT_FILE="$dest/verdict.json"
  log "$(jq -r '"unit \(.unit): 복구 판정 \(.verdict) (\(.reason), \(.phase), 검사 시작 \(.test_executed), 결과 \(.test_result // "없음"))"' <<< "$CHAIN_RECOVERY_VERDICT_JSON") — $CHAIN_RECOVERY_VERDICT_FILE"
}

# Record the outcome of a reuse decision and return what it permits:
# 0 the kept completion, 1 the approved rerun, 2 neither.
chain_recovery_decide() { # same arguments as chain_recovery_verdict
  local unit="$1" mode="$2" verdict="$3"
  shift 3
  # A preserve unit has no worker authority, and a failed late attempt used the last one.
  case "$verdict:$mode" in RERUN_REQUIRED:final-preserve|RERUN_REQUIRED:final-late) verdict=REPLAN_REQUIRED;; esac
  if ! chain_recovery_verdict "$unit" "$mode" "$verdict" "$@"; then
    case "$verdict" in RETRY_CHECK|REPLAN_REQUIRED|BLOCKED_UNSAFE) return 2;; esac
    # An outcome that could not be recorded permits nothing.
    CHAIN_RECOVERY_VERDICT_JSON="$(jq -c '.verdict="RETRY_CHECK" | .reason="RECORD_FAILED" | .next_action="retry-check" | .model_call_allowed=false' <<< "$CHAIN_RECOVERY_VERDICT_JSON")"
    return 2
  fi
  case "$verdict" in REVALIDATED_PASS|REUSE_ELIGIBLE) return 0;; RERUN_REQUIRED) return 1;; *) return 2;; esac
}

# Classify a failed guard for the stop that follows it. A stop verdict that the
# guarded step recorded or published itself wins: it names the check that really failed.
chain_recovery_stop_verdict() { # unit or '', the guard's return code (2: no answer), reason, evidence...
  chain_recovery_stop_at "$1" initial "${@:2}"
}

chain_recovery_stop_at() { # unit or '', phase (a result mode), then as chain_recovery_stop_verdict
  [ -z "${FEATURE_RESULT_RECOVERY:-}" ] || return 0
  case "$(jq -r '.verdict' <<< "${CHAIN_RECOVERY_VERDICT_JSON:-null}" 2>/dev/null)" in
    RETRY_CHECK|REPLAN_REQUIRED|BLOCKED_UNSAFE) FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"; return 0;;
  esac
  chain_recovery_guard_verdict "$@"
  [ -z "$1" ] || chain_recovery_verdict_write "$1" "$2" || :
  FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
}

# The verdict of a failed guard, for the stop that publishes it and for the status that
# foretells it. Nothing is written.
chain_recovery_guard_verdict() { # as chain_recovery_stop_at; the object is left in CHAIN_RECOVERY_VERDICT_JSON
  local unit="$1" mode="$2" rc="$3" reason="$4" verdict=BLOCKED_UNSAFE link
  shift 4
  if [ "$rc" = 2 ]; then verdict=RETRY_CHECK; reason=GIT_EXEC_ERROR; fi
  if [ -z "$unit" ]; then
    recovery_guard_publish "$verdict" "$reason" "$@"
    CHAIN_RECOVERY_VERDICT_JSON="${FEATURE_RESULT_RECOVERY:-}"
    return 0
  fi
  if link="$(chain_recovery_verdict_link "$unit" "$mode")" && [ "${*: -1}" != "$link" ]; then set -- "$@" "$link"; fi
  chain_recovery_verdict_build "$unit" "$mode" "$verdict" "$reason" false '' "$@"
}

# Where the unit loop would first record this unit, when that is behind a symlink.
chain_recovery_loop_link() { # unit → "mode link"; 1 none
  local mode=initial late tree inputs link
  late="$(chain_recovery_result_dir)/results/$1/late.json"
  if { [ -e "$late" ] || [ -L "$late" ]; } && ! chain_recovery_attempt_phase "$1" late.ready &&
     tree="$(snapshot_worktree_tree)" && inputs="$(chain_recovery_live_ignored_sha "$1")"; then mode="late-recheck-$tree-$inputs"; fi
  link="$(chain_recovery_verdict_link "$1" "$mode")" && printf '%s %s\n' "$mode" "$link"
}

chain_recovery_final_mode() { # unit → the name of its final check
  if [ -f "$(chain_recovery_result_dir)/results/$1/late.json" ] && ! chain_recovery_attempt_phase "$1" late.ready; then echo late-recheck
  elif chain_recovery_attempt_phase "$1" late.ready; then echo final-late
  elif chain_recovery_attempt_phase "$1" attempt.ready; then echo final-worker
  elif [ "$(chain_recovery_action "$1")" = preserve ]; then echo final-preserve
  else echo final-provisional; fi
}

chain_recovery_final_link() { # current tree → "unit mode link" of the first unit whose final check is behind a symlink; 1 none
  local id mode inputs link
  for id in $(unit_ids); do
    mode="$(chain_recovery_final_mode "$id")"
    case "$mode" in late-recheck|final-provisional) inputs="$(chain_recovery_live_ignored_sha "$id")" || continue; mode="$mode-$1-$inputs";; esac
    if link="$(chain_recovery_verdict_link "$id" "$mode")"; then printf '%s %s %s\n' "$id" "$mode" "$link"; return 0; fi
  done
  return 1
}

chain_recovery_verdict_text() { # the published or last recorded verdict, for a stop detail
  jq -r '"판정 \(.verdict), 사유 \(.reason), 근거 \(if (.evidence | length) == 0 then "없음" else .evidence | join(", ") end). 다음: "
    + if .verdict == "RETRY_CHECK" then "원인을 없앤 뒤 같은 러너 명령을 다시 실행하십시오(검사부터 다시 하며 새 승인은 필요 없습니다)."
      elif .verdict == "REPLAN_REQUIRED" then "이 계획의 권한으로는 계속할 수 없습니다. --contract-impact --json 이 보이는 후속 계획(replan) 또는 계약 변경을 위한 해제 계획(release)을 사용자에게 승인받아 그 ID 한 줄을 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 쓰고 같은 러너 명령을 다시 실행하십시오."
      else "근거가 가리키는 기록·소스·입력을 승인하거나 마지막으로 검증한 상태로 복원한 뒤 같은 러너 명령을 다시 실행하십시오." end' <<< "${FEATURE_RESULT_RECOVERY:-$CHAIN_RECOVERY_VERDICT_JSON}"
}

# An 008 text-only approval remains effective during recovery. Seal the
# test ordinal and original approval first so a post-test crash can adopt
# only the official new DONE, never the historical result.
chain_recovery_scope_matches() { # locked per-unit scope
  local expected actual
  [ -f "$2/scope.json" ] && [ ! -L "$2/scope.json" ] || return 1
  expected="$(unit_json "$1" | jq -ceS --argjson v "$FEATURE_SCOPE_VERSION" '
    select(type == "object") | {version:$v,files:.scope.files,new_file_roots:(.scope.new_file_roots // [])}')"
  actual="$(jq -cesS 'select(length == 1) | .[0]' "$2/scope.json")"
  [ -n "$expected" ] && [ "$expected" = "$actual" ]
}

# The last confirmed failure of an approved text-only check, as "<reason> <targeted test result>".
chain_recovery_text_failure() { # unit dir, approval hash, prior done hash, first ordinal
  [ -f "$1/targeted-test.history.jsonl" ] || return 1
  jq -ser --arg a "$2" --arg d "$3" --argjson n "$4" '
    map(select(.requires_worker==true and .reverify_approval_sha256==$a and .reverify_prior_done_sha256==$d and .n>$n)) | last | objects |
    if .exit_code == 0 then "UNIT_CHECK_FAILED PASS" else "TARGETED_TEST_FAILED FAIL" end' "$1/targeted-test.history.jsonl"
}

chain_recovery_try_text_approval() { # 0 reused, 1 worker path, 2 neither; always records a verdict
  local id="$1" ud="$WORK_DIR/units/$1" dest approval before rec n target tree row path prior inputs observed run incoming rc=0
  local out=(chain_recovery_decide "$1" text-only)
  unit_handoff_checkpoint_valid "$id" && incoming="$(unit_handoff_recovery_context "$id")" || {
    "${out[@]}" RERUN_REQUIRED HANDOFF_IMPLEMENTATION_REQUIRED false '' "$ud/done.json"; return;
  }
  read -r approval before < <(jq -er --arg id "$id" '
    .units[] | select(.id==$id and .text_approval!=null) | [.text_approval,.prior_done] | @tsv' <<< "$CHAIN_RECOVERY_PLAN") ||
    { "${out[@]}" RERUN_REQUIRED NO_TEXT_APPROVAL false '' "$(chain_recovery_result_dir)/plan.json"; return; }
  dest="$(chain_recovery_result_dir)/results/$id"
  rec="$dest/text-started.json"
  tree="$(snapshot_worktree_tree)" && observed="$(chain_recovery_live_ignored_manifest "$id")" &&
    inputs="$(printf '%s' "$observed" | sha256_stdin)" || { "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR false ''; return; }
  if [ -e "$dest/revalidate.json" ] || [ -L "$dest/revalidate.json" ]; then
    prior="$(chain_recovery_done_evidence "$id")" && chain_recovery_receipt_intact "$id" "$dest/revalidate.json" "$prior" ||
      { "${out[@]}" BLOCKED_UNSAFE RECEIPT_MISMATCH false '' "$dest/revalidate.json"; return; }
  fi
  if [ ! -e "$rec" ] && [ ! -L "$rec" ]; then
    if [ -L "$ud/reverify.json" ] || [ -L "$ud/done.json" ]; then "${out[@]}" BLOCKED_UNSAFE RECORD_SYMLINKED false '' "$ud/reverify.json" "$ud/done.json"; return; fi
    [ -f "$ud/reverify.json" ] && [ -f "$ud/done.json" ] || { "${out[@]}" RERUN_REQUIRED TEXT_APPROVAL_CONSUMED false '' "$ud/reverify.json"; return; }
    [ "$(sha256_stdin < "$ud/reverify.json")" = "$approval" ] &&
      [ "$(sha256_stdin < "$ud/done.json")" = "$before" ] || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json" "$ud/done.json"; return; }
    unit_contract_text_only "$id" >/dev/null || { "${out[@]}" RERUN_REQUIRED CONTRACT_NOT_TEXT_ONLY false '' "$CONTRACT_FILE"; return; }
    chain_recovery_reuse_candidate "$id" "$tree" ||
      { "${out[@]}" "$CHAIN_RECOVERY_WHY" "$CHAIN_RECOVERY_WHY_REASON" false '' "${CHAIN_RECOVERY_WHY_EVIDENCE[@]}"; return; }
    "${out[@]}" REUSE_ELIGIBLE CANDIDATE false '' "$ud/done-tree.json" || return 2
    target="$(jq -er '.target_fingerprint' "$ud/reverify.json")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json"; return; }
    n="$(unit_verify_last_n "$ud")" && [ ! -L "$dest" ] && mkdir -p "$dest" &&
    (set -o noclobber; jq -nc --arg id "$CHAIN_RECOVERY_ID" --arg u "$id" --arg a "$approval" --arg d "$before" --arg t "$target" \
       --arg tree "$tree" --arg inputs "$inputs" --argjson n "$n" '{id:$id,unit:$u,approval:$a,old_done:$d,target:$t,tree:$tree,ignored_inputs_sha256:$inputs,ordinal:$n}' > "$rec") ||
      { "${out[@]}" RETRY_CHECK RECORD_FAILED false '' "$rec"; return; }
  fi
  [ ! -L "$rec" ] && jq -es --arg id "$CHAIN_RECOVERY_ID" --arg u "$id" --arg a "$approval" --arg d "$before" --arg tree "$tree" --arg inputs "$inputs" '
    length==1 and (.[0] | .id==$id and .unit==$u and .approval==$a and .old_done==$d and .tree==$tree and .ignored_inputs_sha256==$inputs and (.ordinal | type=="number"))' "$rec" >/dev/null &&
    target="$(jq -er '.target' "$rec")" && n="$(jq -er '.ordinal' "$rec")" || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$rec"; return; }
  if [ -f "$ud/reverify.json" ] && [ ! -f "$ud/worker-rerun-owed.json" ] &&
     [ "$(sha256_stdin < "$ud/done.json")" = "$before" ]; then
    [ ! -L "$ud/reverify.json" ] && [ "$(sha256_stdin < "$ud/reverify.json")" = "$approval" ] || { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH false '' "$ud/reverify.json"; return; }
    chain_recovery_scope_matches "$id" "$ud" || { "${out[@]}" BLOCKED_UNSAFE SCOPE_LOCK_MISMATCH false '' "$ud/scope.json" "$UNITS_MANIFEST_LOCK"; return; }
    unit_reverify_confirmed "$id" "$ud" || rc=$?
  fi
  if [ "$rc" != 0 ] || [ -f "$ud/worker-rerun-owed.json" ]; then
    # The check can also refuse before it runs, for example when the marker no longer matches the contract.
    if row="$(chain_recovery_text_failure "$ud" "$approval" "$before" "$n")"; then
      "${out[@]}" RERUN_REQUIRED "${row% *}" true "${row#* }" "$ud/targeted-test.history.jsonl"
    else
      "${out[@]}" RERUN_REQUIRED TEXT_APPROVAL_STALE false '' "$ud/targeted-test.history.jsonl"
    fi
    return
  fi
  rc=0; chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
  case "$rc" in
    0) ;;
    2) "${out[@]}" RETRY_CHECK GIT_EXEC_ERROR true ''; return;;
    *) "${out[@]}" BLOCKED_UNSAFE SOURCE_CHANGED_DURING_CHECK true ''; return;;
  esac
  ( CHAIN_RECOVERY_PLAN=""; unit_done_valid "$id" record ) &&
    [ "$(sha256_stdin < "$ud/done.json")" != "$before" ] &&
    jq -e --arg t "$target" '(.contract_determinations | last) | .decision=="unaffected_text_only" and .target_fingerprint==$t' "$ud/done.json" >/dev/null ||
    { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH true '' "$ud/done.json"; return; }
  row="$(jq -sce --arg a "$approval" --arg d "$before" --argjson n "$n" '
    map(select(.reverify==true and .reverify_approval_sha256==$a and .reverify_prior_done_sha256==$d and .n>$n)) |
    last | select(.status=="PASS" and .exit_code==0 and .requires_worker==false)' "$ud/targeted-test.history.jsonl")" &&
    path="$(jq -er '.log' <<< "$row")" &&
    [[ "$path" == "$ud/targeted-test-"*.log && "${path%/*}" == "$ud" ]] &&
    [ -f "$path" ] && [ ! -L "$path" ] &&
    prior="$(chain_recovery_done_evidence "$id")" ||
    { "${out[@]}" BLOCKED_UNSAFE EVIDENCE_MISMATCH true '' "$ud/targeted-test.history.jsonl"; return; }
  [ "$incoming" = "$(unit_handoff_recovery_context "$id")" ] || {
    "${out[@]}" BLOCKED_UNSAFE SOURCE_CHANGED_DURING_CHECK true '' "$ud/done.json"; return;
  }
  run="${path##*/}"
  chain_recovery_write_receipt "$id" "$dest" "$prior" "$tree" "$inputs" "$observed" "${run%.log}" "$path" "$incoming" ||
    { "${out[@]}" RETRY_CHECK RECORD_FAILED true '' "$dest/revalidate.json"; return; }
  "${out[@]}" REVALIDATED_PASS CHECKS_PASSED true PASS "$dest/revalidate.json" "$path"
}

chain_recovery_unit_admissible() { # id; precedes ordinary done validation
  local id="$1" action pending prior name rec
  if [ -z "${CHAIN_RECOVERY_PLAN:-}" ]; then
    ! chain_recovery_unit_obligated "$id" || return 1
    return 0
  fi
  action="$(chain_recovery_action "$id")" || return 1
  case "$action" in
    preserve)
      prior="$(chain_recovery_done_evidence "$id")" || return 1
      [ "$prior" = "$(jq -er --arg unit "$id" '.units[] | select(.id == $unit) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" ]
      return;;
    rerun|revalidate|continue|resume) ;;
    *) return 1;;
  esac
  pending="$(chain_recovery_result_dir)/results/$id"
  if [ -e "$pending/late.json" ] || [ -L "$pending/late.json" ]; then
    [ -f "$pending/late.json" ] && [ ! -L "$pending/late.json" ] &&
      chain_recovery_late_archive_valid "$id" || return 1
    if ! chain_recovery_attempt_phase "$id" late.ready; then
      chain_recovery_late_pass_current "$id" "$pending" ||
        chain_recovery_late_pass_provisional "$id" "$pending" || return 1
      return 0
    fi
    name="$WORK_DIR/units/$id/done.json"
    [ -f "$name" ] && [ ! -L "$name" ] || return 1
    jq -es --arg g "$CHAIN_RECOVERY_ID" 'length==1 and .[0].recovery_id==$g and .[0].recovery_attempt==2' "$name" >/dev/null &&
      worker_unit_done_tree "$id" >/dev/null
    return
  fi
  if ! chain_recovery_attempt_phase "$id" attempt.ready &&
     { [ -e "$pending/revalidate-failed.json" ] || [ -L "$pending/revalidate-failed.json" ] ||
       [ -e "$pending/revalidate-running" ] || [ -L "$pending/revalidate-running" ]; }; then
    return 1
  fi
  if ! chain_recovery_attempt_phase "$id" attempt.ready &&
     [ ! -L "$pending/revalidate.json" ] && [ -f "$pending/revalidate.json" ]; then
    [ "$action" = revalidate ] || { [ "$action" = rerun ] && [ -f "$pending/text-started.json" ] && [ ! -L "$pending/text-started.json" ]; } || return 1
    rec="$pending/revalidate.json"
    chain_recovery_receipt_inputs "$id" "$rec" || return 1
    return 0
  fi
  # A rerun must have produced a *new* DONE after retiring the old attempt.
  # Retiring or archiving the old attempt by itself is never completion.
  [ -f "$pending/attempt.ready" ] && [ ! -L "$pending/attempt.ready" ] &&
    [ "$(cat "$pending/attempt.ready")" = "$CHAIN_RECOVERY_ID" ] || return 1
  name="$WORK_DIR/units/$id/done.json"
  [ -f "$name" ] && [ ! -L "$name" ] || return 1
  jq -es --arg id "$CHAIN_RECOVERY_ID" 'length == 1 and .[0].recovery_id == $id' "$name" >/dev/null &&
    worker_unit_done_tree "$id" >/dev/null
}

# Preserve a provisional ancestor while consuming only a proven successor:
# its old literal inputs must still be byte-identical. A new dispatch or final
# closure will obtain a fresh PASS when an approved source adds dependencies.
chain_recovery_receipt_inputs() { # unit, provisional receipt; 1 mismatch, 2 a snapshot or read failed without an answer
  local id="$1" rec="$2" current old inputs tested live progress next found=0 prior
  prior="$(chain_recovery_done_evidence "$id")" && chain_recovery_receipt_integrity "$id" "$rec" "$prior" || return 1
  current="$(chain_recovery_live_ignored_manifest "$id")" && inputs="$(printf '%s' "$current" | sha256_stdin)" || return 2
  if jq -e --arg i "$inputs" '.ignored_inputs_sha256==$i' "$rec" >/dev/null; then return 0; fi
  old="$(jq -ceS '.ignored_inputs | select(type=="array")' "$rec")" || return 1
  jq -en --argjson previous "$old" --argjson now "$current" '
    ($now|length)>($previous|length) and all($previous[]; . as $entry | $now|index($entry)!=null)' >/dev/null || return 1
  tested="$(jq -er '.tree' "$rec")" || return 1
  live="$(snapshot_worktree_tree)" || return 2
  progress="$(chain_recovery_progress_tree)" || return "$?"
  [ "$tested" != "$live" ] || return 1
  [ "$progress" != "$live" ] || return 0
  for next in $(unit_ids); do
    if [ "$next" = "$id" ]; then found=1; continue; fi
    if [ "$found" = 1 ] &&
       { chain_recovery_accepted_successor "$next" "$progress" "$live" ||
         chain_recovery_worker_gap_current "$next"; }; then return 0; fi
  done
  return 1
}

# A unit whose late repair was authorized but never started needs a PASS on the
# current context, or that repair, before anything builds on it.
chain_recovery_settle_late() { # unit; 0 a current PASS settles it, 3 the unit loop must run the repair, 2 stop with a verdict
  local id="$1" dest rc=0
  dest="$(chain_recovery_result_dir)/results/$id"
  if chain_recovery_late_pass_current "$id" "$dest"; then return 0; fi
  chain_recovery_late_pass_provisional "$id" "$dest" || rc=$?
  if [ "$rc" = 0 ]; then
    chain_recovery_start_late "$id" || rc=$?
    case "$rc" in 3) return 0;; 0) return 3;; esac
  fi
  chain_recovery_stop_at "$id" late-recheck "$rc" LATE_EVIDENCE_MISMATCH "$dest/late.json"
  return 2
}

# A confirmed failure of a final check takes the unit's one late repair. Without
# that authority the plan cannot continue, and no other failure is presented as that.
chain_recovery_final_failure() { # unit, result mode, checked tree, checked inputs; 3 repair authorized, 2 stop with a verdict
  local id="$1" mode="$2" tree="$3" inputs="$4" failed rc=0 reason executed result verdict=REPLAN_REQUIRED
  failed="$(chain_recovery_result_dir)/results/$id/$mode/revalidate-failed.json"
  if chain_recovery_authorize_late "$id" "${failed%/*}" "$tree"; then return 3; fi
  read -r reason executed result < <(jq -r '"\(.reason) \(.test_executed) \(.test_result // "")"' <<< "$CHAIN_RECOVERY_VERDICT_JSON")
  if [ -f "$failed" ] && chain_recovery_late_repair_unused "$id"; then
    chain_recovery_check_source "$id" "$tree" "$inputs" || rc=$?
    [ "$rc" != 0 ] || [ "$(chain_recovery_done_evidence "$id")" = "$(jq -r .prior_evidence "$failed")" ] || rc=1
    case "$rc" in
      0) verdict=RETRY_CHECK reason=RECORD_FAILED;;
      2) verdict=RETRY_CHECK reason=GIT_EXEC_ERROR;;
      *) verdict=BLOCKED_UNSAFE reason=SOURCE_CHANGED_DURING_CHECK;;
    esac
  fi
  chain_recovery_decide "$id" "$mode" "$verdict" "$reason" "$executed" "$result" "$failed" || :
  return 2
}

chain_recovery_before_new_worker() { # only when the recovery runner wants a NEW worker; 0 proceed, 3 restart the unit loop, 2 stop with a verdict
  local next="$1" id rec tree inputs dir rc mode prior
  [ -n "${CHAIN_RECOVERY_PLAN:-}" ] || return 0
  dir="$(chain_recovery_result_dir)"
  tree="$(snapshot_worktree_tree)" || { chain_recovery_stop_at "$next" initial 2 GIT_EXEC_ERROR; return 2; }
  for id in $(unit_ids); do
    [ "$id" != "$next" ] || break
    if [ -f "$dir/results/$id/late.json" ] && ! chain_recovery_attempt_phase "$id" late.ready; then
      chain_recovery_settle_late "$id" || return "$?"
      continue
    fi
    rec="$dir/results/$id/revalidate.json"
    [ -f "$rec" ] && [ ! -L "$rec" ] || continue
    chain_recovery_attempt_phase "$id" attempt.ready && continue
    inputs="$(chain_recovery_live_ignored_sha "$id")" || { chain_recovery_stop_at "$id" final-provisional 2 GIT_EXEC_ERROR; return 2; }
    prior="$(chain_recovery_done_evidence "$id")" && chain_recovery_receipt_integrity "$id" "$rec" "$prior" || { chain_recovery_stop_at "$id" final-provisional 1 RECEIPT_MISMATCH "$rec"; return 2; }
    if jq -e --arg i "$inputs" '.ignored_inputs_sha256==$i' "$rec" >/dev/null; then continue; fi
    mode="final-provisional-$tree-$inputs"
    rc=0; chain_recovery_receipt_inputs "$id" "$rec" || rc=$?
    [ "$rc" = 0 ] || { chain_recovery_stop_at "$id" "$mode" "$rc" TEST_INPUTS_CHANGED "$rec"; return 2; }
    chain_recovery_revalidate "$id" "$mode" || rc=$?
    case "$rc" in
      0) ;;
      1) chain_recovery_final_failure "$id" "$mode" "$tree" "$inputs"; return;;
      *) return 2;;
    esac
  done
}
