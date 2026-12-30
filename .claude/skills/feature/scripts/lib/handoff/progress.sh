#!/usr/bin/env bash
# A previous stop can only stop another invocation. It is never evidence for
# accepting a contract, resuming a worker, consuming an approval or passing a test.
# Use the two existing result records. Only stable input waits are replayable.

runner_previous_stop() {
  [ -f "$STATE" ] && [ ! -L "$STATE" ] && [ -f "$WORK_DIR/last-result.json" ] &&
    [ ! -L "$WORK_DIR/last-result.json" ] || return 0
  jq -cs --arg wt "$(pwd -P)" --arg sid "${CLAUDE_CODE_SESSION_ID:-}" --slurpfile s "$STATE" '
    select(length==1 and ($s|length)==1) | .[0]
    | select(.worktree==$wt and (.session_id // "")==$sid and .status==$s[0].status and .reason==$s[0].reason
        and .detail==$s[0].detail and .next_action==$s[0].next_action and .next_action.version==1
        and (.next_action.progress.inputs | type=="string")
        and ((.exit_code==2 and .status=="NEED_USER") or (.exit_code==3 and .status=="NEED_DOCS")))
    | {status,reason,exit_code,action:.next_action.code,progress:.next_action.progress}' "$WORK_DIR/last-result.json" 2>/dev/null || :
}

runner_progress_inputs() { # reason
  local reason="$1" id stored
  # Never cache timeouts, mutable external services, active transactions or live native handoffs.
  case "$reason" in
    UNDECIDED|REVIEW_DOC_GAP|ASK_USER|DEADLOCK|MAX_ROUNDS|REVIEW_ESCALATION|REVIEW_RESOLUTION_INVALID) ;;
    DOC_GAP_SCOPE_EXCEEDED|DOC_GAP_SOURCE_CHANGED|DOC_GAP_LOCATION_UNRESOLVED|RESOLVED_GAP_REPEATED) ;;
    WORKER_SESSION_MISSING|WORKER_SESSION_MISMATCH|UNIT_CHECKPOINT_CHAIN_STALE|UNIT_CONTRACT_IMPACT_REQUIRED|DECISION_INPUT_INVALID|DECISION_CONTRACT_CONFLICT) ;;
    CONTRACT_DRAFT_INVALID)
      # Only deterministic gap ownership failures. A preflight error may be external.
      doc_gap_pending && jq -e 'any(.diagnostics[]; .rule=="OWNERSHIP_DOC_GAP")' "$CONTRACT_DRAFT_REJECTION" >/dev/null || return 1;;
    *) return 1;;
  esac
  [ ! -e "$WORK_DIR/native-agent/pending.json" ] && [ ! -L "$WORK_DIR/native-agent/pending.json" ] || return 1
  (
    set -o pipefail
    {
      printf '%s\0' "$reason" "$RESUME_ARGV_JSON" "$FEATURE_SKILL_DIR" "$LAUNCH_ROOT"
      # Reuse the plan's input set (source, index, policy, contract, journal, locks,
      # checkpoints). A user's impact determination or approval is additional input.
      contract_change_inputs_json || exit 1
      runner_progress_files "$FEATURE_CONFIG_FILE" "$CORE_RULES_FILE" "$WORK_DIR"/{runtime,feature}.json \
        "$DOC_GAP_CONTRACT_BASE" "$REVIEW_ESCALATION" "$UNIT_CONTRACT_IMPACT_FILE" \
        "$WORK_DIR"/{worker-*,feature-scope,implementation-units,check-fix.pending,*.guard}.json \
        "$WORK_DIR"/{worker-session.migrate,worker-handoff.accept,review-resolutions.jsonl,.session-*} \
        "$WORK_DIR"/units/*/{done-tree.json,resolved-gap-repeated.json,scope.json,reverify.json,context-updates.json,worker-result.json,before.tree} \
        "$WORK_DIR"/reviews/{validator-*,impl-attempt-*/review-*}.json \
        "$LAUNCH_ROOT"/.claude/ALLOW_{CHAIN_RECOVERY,CHAIN_RECOVERY_CANCEL,CHAIN_RECOVERY_REPLAN,CONTRACT_CHANGE} || exit 1
      case "$reason" in
        DECISION_INPUT_INVALID|DECISION_CONTRACT_CONFLICT)
          [ "$APPLY_DECISION" = 1 ] && [ -n "$RECORD_DECISION_INPUT" ] || exit 1
          contract_file_sha "$RECORD_DECISION_INPUT" || exit 1;;
        REVIEW_RESOLUTION_INVALID)
          [ -n "$REVIEW_RESOLUTION_INPUT" ] && contract_file_sha "$REVIEW_RESOLUTION_INPUT" || exit 1;;
        WORKER_SESSION_*)
          source "$SKILL_DIR/scripts/worker-invoke.sh" || exit 1
          role_cli WORKER && role_backend WORKER && role_model WORKER && role_effort WORKER &&
            role_service_tier WORKER && worker_contract_fingerprint || exit 1
          # Rebinding also depends on the old runtime outside the worktree.
          # Its return can make the same journal valid without editing any file here.
          if [ "${FEATURE_LAYOUT:-embedded}" = shared ] && [ -f "$WORK_DIR/worker-session.json" ]; then
            stored="$(jq -er '.contract_fingerprint | strings' "$WORK_DIR/worker-session.json")" || exit 1
            if worker_session_rebind_only "$stored"; then printf 'prior-runtime-match\0'; else printf 'no-match\0'; fi
          fi;;
      esac
      if [ "$reason" = UNIT_CHECKPOINT_CHAIN_STALE ] || [ -e "$WORK_DIR/recovery/active.json" ]; then
        source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh" || exit 1
        chain_recovery_contract_binding && chain_recovery_live_ignored_sha || exit 1
        runner_progress_files "$WORK_DIR"/recovery/{active.json,approved/*/progress.json,approved/*/plan.json,obligations/*.json} || exit 1
        if [ -f "$WORK_DIR/recovery/active.json" ]; then
          id="$(jq -er '.approval_id | select(test("^[0-9a-f]{64}$"))' "$WORK_DIR/recovery/active.json")" &&
            chain_recovery_generation_digest "$id" || exit 1
        fi
      fi
    } | sha256_stdin
  )
}

runner_progress_mark() { # status reason
  local inputs anchor
  # If an earlier integrity gate stopped the previous call, reaching the
  # replay point proves that gate has now passed. Never replay its old stop.
  [ "${RUNNER_INPUTS_CHECKED:-0}" = 1 ] || return 0
  [ "${FEATURE_RESULT_NO_PERSIST:-0}" != 1 ] || return 0
  case "$1:$2" in
    NEED_USER:UNIT_CHECKPOINT_CHAIN_STALE)
      # Transient recheck failures must stay retryable, including ignored inputs.
      jq -e '.verdict=="BLOCKED_UNSAFE" or .verdict=="REPLAN_REQUIRED"' <<< "${FEATURE_RESULT_RECOVERY:-null}" >/dev/null || return 0;;
    NEED_USER:*|NEED_DOCS:DECISION_INPUT_INVALID|NEED_DOCS:DECISION_CONTRACT_CONFLICT|NEED_DOCS:CONTRACT_DRAFT_INVALID) ;;
    *) return 0;;
  esac
  inputs="$(runner_progress_inputs "$2" 2>/dev/null)" && [[ "$inputs" =~ ^[a-f0-9]{64}$ ]] || return 0
  # A differently worded or rearranged invalid submission is still the same
  # unresolved event. Always validate changes, then stop suggesting retries.
  anchor="$(runner_progress_files "$CONTRACT_FILE" "$DECISIONS_JOURNAL" "$DOC_GAP_RESUME" \
    "$WORK_DIR"/user-escalation-resume-*.json "$WORK_DIR/recovery/active.json" | sha256_stdin)" || return 0
  local marked
  marked="$(jq -ce --arg inputs "$inputs" --arg anchor "$anchor" --arg reason "$2" --argjson old "${RUNNER_PREVIOUS_STOP:-null}" '
    .progress={inputs:$inputs,anchor:$anchor,unchanged:0,attempts:
      (if $old.reason==$reason and $old.progress.anchor==$anchor then ($old.progress.attempts // 1)+1 else 1 end)}
    | if ($reason | IN("DECISION_INPUT_INVALID","REVIEW_RESOLUTION_INVALID","CONTRACT_DRAFT_INVALID")) and .progress.attempts>1 then
        .code="NO_PROGRESS" | .command=null | .when="stop"
        | .text="같은 이벤트의 입력이 여러 번 거부됐다. 추측으로 양식을 바꾸지 않는다. 원 질문과 진단을 대조하고, 구조 변경이 필요하면 수동 계약 경로로 전환한다."
      else . end' <<< "$FEATURE_NEXT_ACTION")" || return 0
  FEATURE_NEXT_ACTION="$marked"
}

runner_replay_stop() {
  local reason status rc inputs previous action detail
  [ -n "${RUNNER_PREVIOUS_STOP:-}" ] && [ "$NEW$NEW_REVIEW_ATTEMPT$REAPPROVE$SUPERSEDE_DOC_GAP$CONTRACT_CHANGE_HOLD" = 00000 ] &&
    [ -z "$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE${FEATURE_CONTINUATION_PARENT:-}" ] || return 0
  reason="$(jq -r .reason <<< "$RUNNER_PREVIOUS_STOP")"
  case "$reason" in
    DECISION_INPUT_INVALID|DECISION_CONTRACT_CONFLICT) [ "$APPLY_DECISION" = 1 ] || return 0;;
    REVIEW_RESOLUTION_INVALID) [ -n "$REVIEW_RESOLUTION_INPUT" ] || return 0;;
    *) [ -z "$RECORD_DECISION_INPUT$REVIEW_RESOLUTION_INPUT" ] || return 0;;
  esac
  previous="$(jq -r .progress.inputs <<< "$RUNNER_PREVIOUS_STOP")"
  inputs="$(runner_progress_inputs "$reason" 2>/dev/null)" && [ -n "$inputs" ] && [ "$inputs" = "$previous" ] || return 0
  # Read the reason again after mandatory G0 recovery. Never take a command from the cache.
  [ "$(runner_previous_stop)" = "$RUNNER_PREVIOUS_STOP" ] || return 0
  status="$(jq -r .status <<< "$RUNNER_PREVIOUS_STOP")"; rc="$(jq -r .exit_code <<< "$RUNNER_PREVIOUS_STOP")"
  STAGE="$(jq -r .stage "$STATE")"; detail="$(jq -r '.detail // ""' "$STATE")"
  FEATURE_RESULT_RECOVERY="$(jq -c '.recovery // empty' "$WORK_DIR/last-result.json")"
  if [ "$(jq -r .action <<< "$RUNNER_PREVIOUS_STOP")" = USER_PAUSED ]; then
    REVIEW_RESOLUTION_OUTCOME=STOP runner_action_prepare "$status" "$reason"
  else
    runner_action_prepare "$status" "$reason"
  fi
  action="$(jq -ce --argjson old "$RUNNER_PREVIOUS_STOP" '
    .progress=($old.progress | .unchanged+=1)
    | if .code=="ANSWER_ONCE" or .code=="REVIEW_DECISION" then .code="WAIT_FOR_ANSWER"
        | .text="같은 대기 이벤트다. 질문을 중복 전달하지 않는다. 실제 답을 받은 뒤에만 입력을 채워 실행한다."
      elif .code=="APPLY_RECORDED" or .code=="USER_PAUSED" then .
      else .code="NO_PROGRESS" | .command=null | .when="stop"
        | .text="같은 입력에서 이미 중단됐다. 진단에 나온 전제가 바뀔 때까지 명령·복구 시도를 중단한다." end' <<< "$FEATURE_NEXT_ACTION")" || return 0
  FEATURE_NEXT_ACTION="$action"
  log "[NO_PROGRESS] $status ($reason) — 같은 입력이다. 단계 진입·모델·검사 재호출 없음"
  write_state "$STAGE" "$status" "$reason" "$detail"
  skill_reference_hint "$status" "$reason"
  feature_result_block "$rc" "$status" "$reason" "$detail"
  exit "$rc"
}
