#!/usr/bin/env bash
# Read-only recovery preview/status using the execution path's guards.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# Records are written once and renamed into place, so their file order is the
# order of the decisions; recorded_at has only seconds.
chain_recovery_newest() { # paths... → the newest regular file, or 1
  local files=() f
  for f in "$@"; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "${f%/*}" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 1
  ls -t -- "${files[@]}" | sed -n 1p
}

# What the user approves: the plan, its effect and cost per unit, and how to apply it.
chain_recovery_replan_preview() { # successor|release, apply command
  local kind="$1" plan id bound
  plan="$(chain_recovery_successor_plan "$kind")" || { jq -nc --argjson b "$plan" '{blocked:$b}'; return; }
  id="$(printf '%s\n' "$plan" | sha256_stdin)" &&
    bound="$(jq -nc --arg units "$(sha256_stdin < "$UNITS_MANIFEST_LOCK")" --arg scope "$(sha256_stdin < "$FEATURE_SCOPE_LOCK")" \
      --arg context "$([ ! -f "$IMPL_CONTEXT_FILE" ] || sha256_stdin < "$IMPL_CONTEXT_FILE")" --arg sealed "$(jq -r .prior_evidence_sha256 "$(chain_recovery_result_dir)/seal.json")" \
      '{units_lock_sha256:$units, scope_lock_sha256:$scope, rolling_context_sha256:(if $context == "" then null else $context end), sealed_evidence_sha256:$sealed}')" || return 1
  jq -nc --arg id "$id" --argjson plan "$plan" --argjson bound "$bound" --arg command "$2" '
    {id:$id, plan:$plan, bound:$bound,
     units:($plan.units | map($plan.grants[.id] as $g | {id, action, reason, effect:({preserve:"keep-completion", revalidate:"recheck"}[.action] // "call-worker"),
       max_worker_turns:($g.worker_calls * (1 + $g.final_repair)), final_repair:$g.final_repair, used:$plan.carried[.id]})),
     max_worker_turns:($plan.grants | map(.worker_calls * (1 + .final_repair)) | add),
     approval_file:".claude/ALLOW_CHAIN_RECOVERY_REPLAN",
     approval_action:"사용자 승인 뒤 원본 체크아웃의 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 이 id 한 줄을 씁니다.", apply_command:$command}'
}

chain_recovery_status_superseding() { # successor ID of the incomplete journal, command
  local FEATURE_RESULT_RECOVERY="" journal="$WORK_DIR/recovery/supersede/$1"
  if ! chain_recovery_supersede_ready "$1"; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$journal/journal.json"; fi
  if ! jq -e . "$journal/plan.json" >/dev/null 2>&1; then return 1; fi
  jq -c --arg id "$1" --arg command "$2" --argjson verdict "${FEATURE_RESULT_RECOVERY:-null}" '{plan_id:$id, status:"SUPERSEDING", next_unit:null, next_action:null, next_role:"none", reason:null, resume_approval_id:null,
    units:(.units | map({id, action})), cost:"UNKNOWN", state:"SUPERSEDING", verdict:null, next_command:$command,
    condition:"중단된 세대 교체가 있습니다. 다음 실행이 새 승인 없이 같은 기록으로 마저 끝냅니다."}
    | if $verdict == null then . else . + {next_action:$verdict.next_action, reason:$verdict.reason, verdict:$verdict,
        condition:"중단된 세대 교체를 이어 갈 수 없습니다. 소스·index·계약·이전 세대 기록과 봉인한 후속 세대를 승인 시점의 상태로 복원한 뒤 실행합니다. 승인 소비만 남은 교체는 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 그 후속 ID 한 줄이 있어야 합니다."} end' "$journal/plan.json"
}

chain_recovery_status_turn() { # completed unit → the first later unit that is not complete, or nothing
  local id found=0
  for id in $(unit_ids); do
    if [ "$found" = 1 ] && ! unit_done_valid "$id"; then printf '%s\n' "$id"; return 0; fi
    [ "$id" != "$1" ] || found=1
  done
}

# A guard that stops the next run before any check leaves no record to read, so the status
# derives the same verdict from the same guard. A record of that very stop is shown as it is.
chain_recovery_status_guard() { # unit or '', mode, guard rc, reason, condition, evidence...; fills the fields of chain_recovery_status
  local FEATURE_RESULT_RECOVERY=""
  chain_recovery_guard_verdict "$1" "$2" "$3" "$4" "${@:6}"
  jq -ne --argjson a "$verdict" --argjson b "$CHAIN_RECOVERY_VERDICT_JSON" '($a | del(.recorded_at)?) == ($b | del(.recorded_at))' >/dev/null || verdict="$CHAIN_RECOVERY_VERDICT_JSON"
  next="$1" role=none state="" reason="$(jq -r .reason <<< "$verdict")" action="$(jq -r .next_action <<< "$verdict")"
  if [ "$action" = retry-check ]; then status=ACTIVE condition="작업 트리·index·기록을 읽지 못한 원인을 없앤 뒤 실행합니다. 새 승인은 필요 없습니다."
  else status=STALE condition="$5"; fi
}

chain_recovery_status_source() { # unit whose turn it is or '', guard rc; the source guard of the unit loop or of the final checks
  local dir
  dir="$(chain_recovery_result_dir)"
  if [ "$2" = 1 ] && { [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; }; then
    chain_recovery_status_guard "$1" initial 1 NATIVE_REQUEST_PENDING "열린 native 요청을 끝낸 뒤 실행합니다." "$(native_pending_file)"
  else
    chain_recovery_status_guard "$1" initial "$2" SOURCE_CHANGED "작업 트리를 승인하거나 마지막으로 검증한 복구 상태로 되돌린 뒤 실행합니다." "$dir/plan.json" "$dir/progress.json"
  fi
}

chain_recovery_status() { # read-only, also used by --contract-impact
  local id action="" status=ACTIVE state="" next="" role=none dir results resume="" reason="" valid newest file verdict=null decided="" phase="" run command condition="" mode passed open turn link rc=0 extra='{}'
  run="bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID}"
  open="$(chain_recovery_supersede_open)" || rc=$?
  case "$rc" in 0) chain_recovery_status_superseding "$open" "$run"; return;; 1) ;; *) return 1;; esac
  CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || return 1
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)" || return 1
  dir="$(chain_recovery_result_dir)"
  command="$run"
  if [ -e "$dir/cancelled.json" ] || [ -L "$dir/cancelled.json" ]; then
    status=CANCELLED
    resume="$(chain_recovery_cancel_resume_id)" || return 1
    condition="같은 계획을 이어 가려면 사용자 승인을 받아 resume_approval_id 를 .claude/ALLOW_CHAIN_RECOVERY 에 기록한 뒤 실행합니다."
  elif chain_recovery_gap_permitted && [ "$(doc_gap_next_step)" = WAITING_USER ]; then
    status=WAITING_USER
    next="$(doc_gap_field '.unit_id')" || return 1
    action=answer command=""
    condition="현재 이벤트의 실제 답을 --apply-decision으로 반영합니다. 부분 기록에는 --record-decision을 사용합니다."
    if file="$(chain_recovery_newest "$dir/results/$next"/verdict.json "$dir/results/$next"/*/verdict.json)"; then verdict="$(jq -c . "$file")" || return 1; fi
  elif ! chain_recovery_gap_permitted && next="$(chain_recovery_gap_undeliverable)"; then
    chain_recovery_status_guard "$next" initial 1 GAP_BINDING_MISMATCH "승인된 답을 원래 워커 대화에 보낼 근거를 복원한 뒤 실행합니다." "$DOC_GAP_RESUME"
  elif rc=0; chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || rc=$?; [ "$rc" != 0 ]; then
    status=STALE
    condition="승인한 계약·범위·index·검사 입력으로 되돌린 뒤 실행합니다."
    # An answer that was accepted for this recovery is allowed to change the contract.
    chain_recovery_gap_permitted ||
      chain_recovery_status_guard "" initial "$rc" APPROVED_INPUTS_CHANGED "$condition" "$dir/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"
  else
    for id in $(unit_ids); do
      results="$dir/results/$id" valid=0 verdict=null decided="" phase="" reason="" newest=""
      if unit_done_valid "$id"; then valid=1; fi
      if file="$(chain_recovery_newest "$results"/verdict.json "$results"/*/verdict.json)"; then
        verdict="$(jq -c . "$file")" && read -r decided phase reason < <(jq -r '"\(.verdict) \(.phase) \(.reason)"' <<< "$verdict") || return 1
      fi
      # A check that started after the last verdict and left no outcome.
      if newest="$(chain_recovery_newest "$results"/verdict.json "$results"/*/verdict.json "$results"/revalidate-running "$results"/*/revalidate-running)" &&
         [ "${newest##*/}" = revalidate-running ] && [ ! -e "${newest%/*}/revalidate-failed.json" ]; then decided=UNRECORDED; fi
      if [ "$valid" = 1 ]; then
        # A stop is the last record of its run, so anything newer means that a later
        # run went past it. A confirmed failure holds until accepted progress.
        passed=("$dir/progress.json")
        case "$decided" in RETRY_CHECK|BLOCKED_UNSAFE|UNRECORDED) passed+=("$dir"/results/*/* "$dir"/results/*/*/verdict.json);; esac
        [ -z "$newest" ] || [ "$(chain_recovery_newest "$newest" "${passed[@]}")" = "$newest" ] || continue
        case "$decided:$phase" in
          RETRY_CHECK:*|BLOCKED_UNSAFE:*|REPLAN_REQUIRED:*|UNRECORDED:*) ;;
          RERUN_REQUIRED:final-*) [ ! -e "$results/late.json" ] || continue;;
          :) # A generation begun by an earlier runtime recorded the failure without a verdict.
            for mode in final-preserve final-late final-worker final-text; do
              [ -e "$results/$mode/revalidate-failed.json" ] || continue
              case "$mode" in final-preserve|final-late) decided=REPLAN_REQUIRED phase=$mode;; *) [ -e "$results/late.json" ] || phase=$mode;; esac
              break
            done
            [ -n "$phase" ] || continue;;
          *) continue;;
        esac
      fi
      next="$id"
      action="$(chain_recovery_action "$id")" || return 1
      if [ "$valid" = 1 ] || [ -f "$results/late.json" ]; then action=repair; fi
      # A completed unit waits for the final checks, which follow every open unit.
      turn="$id"
      if [ "$valid" = 1 ]; then turn="$(chain_recovery_status_turn "$id")"; fi
      rc=0; chain_recovery_source_permitted "${turn:-$id}" || rc=$?
      if [ "$rc" != 0 ] && ! { [ "$valid" = 1 ] && [ "$phase" = initial ]; }; then
        chain_recovery_status_source "$turn" "$rc"
        break
      elif [ -n "$turn" ] && read -r mode link < <(chain_recovery_loop_link "$turn"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
        break
      elif [ -z "$turn" ] && read -r turn mode link < <(chain_recovery_final_link "$(chain_recovery_progress_tree)"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
        break
      elif native_worker_pending "$id"; then
        role=resume-existing decided=""
      else
        case "$decided:$action" in
          UNRECORDED:*) status=STALE; condition="결과가 기록되지 않은 검사가 있습니다. 다음 실행은 그 예약을 보관하고 멈추며, 같은 명령을 한 번 더 실행하면 검사부터 다시 합니다.";;
          RETRY_CHECK:*) condition="verdict 의 evidence 가 가리키는 검사 중단 원인을 없앤 뒤 실행합니다. 새 승인은 필요 없습니다.";;
          BLOCKED_UNSAFE:*) status=STALE; condition="verdict 의 evidence 가 가리키는 기록·소스·입력을 승인하거나 마지막으로 검증한 상태로 복원한 뒤 실행합니다.";;
          REPLAN_REQUIRED:*) status=STALE
            if [ "$verdict" = null ]; then condition="이전 런타임이 판정 없이 남긴 마지막 검사 실패입니다. 일반 실행이 모델을 부르지 않고 판정을 기록하면 후속 계획을 볼 수 있습니다."
            else state=REPLAN_REQUIRED command=""; condition="이 계획에 남은 권한으로는 계속할 수 없습니다. 일반 실행은 모델을 부르지 않고 같은 판정으로 멈춥니다."; fi;;
          *:preserve) status=STALE; condition="보존하기로 승인한 완료 기록을 승인 시점의 상태로 복원한 뒤 실행합니다.";;
          *:continue|*:resume|RERUN_REQUIRED:*) role=worker;;
          :repair) role=conditional-worker;;
          *:revalidate|*:rerun)
            if chain_recovery_attempt_phase "$id" attempt.ready || [ -f "$results/revalidate-failed.json" ]; then role=worker
            elif [ "$action" = rerun ] && ! jq -e --arg id "$id" 'any(.units[]; .id==$id and .text_approval!=null)' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null; then role=worker
            elif [ "$verdict" = null ]; then role=conditional-worker; fi;;
        esac
      fi
      case "$decided:$action" in
        UNRECORDED:*) action=inspect reason=UNRECORDED_TEST_OUTCOME;;
        RETRY_CHECK:*) action=retry-check;;
        BLOCKED_UNSAFE:*) action=resolve-unsafe;;
        REPLAN_REQUIRED:*) action=""; [ "$phase" = initial ] || reason=FINAL_REVALIDATION_FAILED;;
        *:repair) reason=FINAL_REVALIDATION_FAILED;;
        *) reason="";;
      esac
      break
    done
    if [ -z "$next" ] && [ -z "$action" ]; then
      verdict=null reason=""
      rc=0; chain_recovery_source_permitted "$id" || rc=$?
      if [ "$rc" != 0 ]; then chain_recovery_status_source "" "$rc"
      elif read -r turn mode link < <(chain_recovery_final_link "$(chain_recovery_progress_tree)"); then
        chain_recovery_status_guard "$turn" "$mode" 1 RECORD_SYMLINKED "링크로 바뀐 복구 기록 경로를 원래 디렉터리와 파일로 되돌린 뒤 실행합니다." "$link"
      else role=review-after-checks; fi
    fi
  fi
  if [ "$state" = REPLAN_REQUIRED ]; then
    extra="$(jq -nc --argjson replan "$(chain_recovery_replan_preview successor "$run")" --argjson release "$(chain_recovery_replan_preview release "$run")" '{replan:$replan, release:$release}')" || return 1
    if jq -e '.replan.id != null' <<< "$extra" >/dev/null; then
      action=replan command="$run"
      condition="이 계획에 남은 권한으로는 계속할 수 없습니다. replan(이어서 복구) 또는 release(계약 변경을 위해 해제) 중 사용자가 승인한 쪽의 id 한 줄을 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 쓴 뒤 실행합니다. 승인 없이 실행하면 같은 판정으로 멈춥니다."
    else
      condition="$(chain_recovery_blocked_text "$(jq -c .replan.blocked <<< "$extra")"). 이 근거를 먼저 해결해야 후속 계획을 만들 수 있습니다."
    fi
  fi
  jq -nc --arg plan "$CHAIN_RECOVERY_ID" --arg status "$status" --arg unit "$next" --arg action "$action" \
    --arg role "$role" --arg resume "$resume" --arg reason "$reason" --argjson units "$(jq -c '[.units[] | {id, action}]' <<< "$CHAIN_RECOVERY_PLAN")" \
    --arg state "${state:-$status}" --argjson verdict "$verdict" --arg command "$command" --arg condition "$condition" --argjson extra "$extra" \
    'def nn: if . == "" then null else . end;
     {plan_id:$plan,status:$status,next_unit:($unit|nn),next_action:($action|nn),
      next_role:$role,reason:($reason|nn),resume_approval_id:($resume|nn),units:$units,cost:"UNKNOWN",
      state:$state,verdict:$verdict,next_command:($command|nn),condition:($condition|nn)} + $extra'
}
