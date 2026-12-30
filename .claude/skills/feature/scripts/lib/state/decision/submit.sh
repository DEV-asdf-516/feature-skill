#!/usr/bin/env bash
# Route a submitted answer. Record-only and refused submissions finish here.

runner_submit_decision() {
  local contract_rc
  if [ -n "$CHAIN_RECOVERY_PLAN" ] &&
      ! { [ -n "$CHAIN_RECOVERY_GAP_VALIDATED" ] && jq -e '.event.kind == "DOC_GAP"' "$RECORD_DECISION_INPUT" >/dev/null; }; then
    chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 중에는 현재 확인된 DOC_GAP에 대한 답만 기록할 수 있습니다."
  fi
  if jq -e '.event.kind=="PARENT_QUESTION"' "$RECORD_DECISION_INPUT" >/dev/null 2>&1; then
    [ "$APPLY_DECISION" = 0 ] || stop_need_docs DECISION_INPUT_INVALID "부모 질문은 --record-decision으로 등록·답 후보·계획을 처리한다"
    contract_feature_id_required
    contract_rc=0; parent_decision_submit "$RECORD_DECISION_INPUT" || contract_rc=$?
    case "$contract_rc" in
      0) feature_result_block 0 PARENT_DECISION_STAGED "" "$DECISION_RECORD_DETAIL"; exit 0;;
      2) stop_need_docs DECISION_INPUT_INVALID "$DECISION_RECORD_DETAIL";;
      *) env_error "부모 결정 후보 준비 실패: $DECISION_RECORD_DETAIL";;
    esac
  fi
  if [ "$APPLY_DECISION" = 1 ]; then
    source "$SKILL_DIR/scripts/lib/state/decision/apply.sh" || env_error "답 적용 모듈을 읽지 못했다"
    contract_feature_id_required
    contract_rc=0; decision_apply_run "$RECORD_DECISION_INPUT" || contract_rc=$?
    case "$contract_rc" in
      0) log "답 입력 준비 완료 — $DECISION_RECORD_DETAIL 계약 변경 계획과 초안 수용 게이트로 진행한다"
         return 0;;
      2) [ "$STATE_WRITES_FROZEN" = 0 ] || FEATURE_RESULT_NO_PERSIST=1
         stop_need_docs DECISION_INPUT_INVALID "$DECISION_RECORD_DETAIL";;
      3) stop_need_docs DECISION_CONTRACT_CONFLICT "$DECISION_RECORD_DETAIL";;
      *) env_error "사용자 답 적용 실패: $DECISION_RECORD_DETAIL";;
    esac
  else
    contract_rc=0; decision_record_run "$RECORD_DECISION_INPUT" || contract_rc=$?
    case "$contract_rc" in
      0) log "$DECISION_RECORD_STATUS: $DECISION_RECORD_DETAIL"; feature_result_block 0 "$DECISION_RECORD_STATUS" "" "$DECISION_RECORD_DETAIL"; exit 0;;
      2) stop_need_docs DECISION_INPUT_INVALID "사용자 답 입력($RECORD_DECISION_INPUT)을 기록하지 않았다(원장·체크포인트·run-state 불변, 모델 호출 0회): $DECISION_RECORD_DETAIL — 입력을 고친 뒤 같은 명령을 다시 실행한다";;
      *) env_error "사용자 답 기록 실패: $DECISION_RECORD_DETAIL";;
    esac
  fi
}
