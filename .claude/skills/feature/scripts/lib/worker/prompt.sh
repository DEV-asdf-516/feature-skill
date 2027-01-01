#!/usr/bin/env bash
# 한 번의 워커 호출에 필요한 계약과 문맥을 프롬프트로 렌더링한다.

worker_render_prompt() {
  # REVIEW_FILE / GAP_CONTEXT 는 review-gap 호출(worker-review-gap.md)에서 호출자가 채운다. [Modified] unit 워커 턴(worker-unit.md)에서는
  # 이 unit 의 해결된 미결정(doc-gap-resume.json ↔ 원장 USER_DECISION, gap key 연결)만 GAP_CONTEXT 로 들어가고 그 외(정상 최초 호출)는 빈 문자열이다.
  local unit_turn="" changed_contract="" uc_rc=0 unit_handoff_block=""
  if [ -n "$unit_dir" ]; then
    rm -f "$unit_dir/resolved-gaps.json"
    if [ "$tag" = worker ]; then
      # [UNIT TURN]/[CHANGED CONTRACT]: 이 턴이 최초인지 재개인지, 기준 계약 대비 무엇이 바뀌었는지를 러너 상태(이전 CLI 시작 흔적·계약 스냅샷)와
      # 실제 diff 로 준다 — 세션 기억이나 [RESOLVED GAPS] 의 비어 있음으로 추론하게 두지 않는다. doc-gap-resume.json 이 archive 된 뒤의 재개도 여기서 잡힌다.
      unit_contract_prepare_turn "$unit_id" "$unit_dir" || uc_rc=$?
      case "$uc_rc" in
        0) ;;
        1) stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "unit $unit_id: references 를 현재 문서에서 해석할 수 없다 — $UC_WHY. '영향 없음'으로 넘어가지 않고 워커를 부르지 않았다. heading 을 복구하거나 references 를 정확한 절로 고친 뒤 재실행";;
        2) stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "unit $unit_id: 이전 워커 호출 흔적은 있는데 계약 스냅샷이 없다(이 기능 이전의 산출물) — 최초 실행으로 오판하지 않는다. 그대로 재실행하면 러너가 워커 호출 전(모델 0회)에 확정 대상 지문을 $WORK_DIR/unit-contract-impact.request.json 과 중단 사유로 내준다 — 그 값을 넣어 $UNIT_CONTRACT_IMPACT_FILE 에 {\"version\":2,\"target_fingerprint\":\"<내준 값>\",\"affected_units\":[…],\"unaffected_units\":[…]} 로 이 unit 을 확정(unaffected = 현재 문서가 첫 시도 당시와 같음 / affected = 달라졌을 수 있음 — 현재 계약 전체를 다시 대조)한 뒤 다시 실행";;
        *) env_error "unit $unit_id: 계약 스냅샷·변경 diff 기록 실패";;
      esac
      unit_turn="$UNIT_TURN_BLOCK"; changed_contract="$UNIT_CHANGED_CONTRACT_BLOCK"
      log "unit $unit_id: $(printf '%s' "$unit_turn" | head -1) / 변경 계약: $([ "$changed_contract" = none ] && echo none || echo "$unit_dir/changed-contract.diff ($(wc -l < "$unit_dir/changed-contract.diff" | tr -d ' ') 줄)")"
      resolved_gaps="$(unit_resolved_gaps_json "$unit_id")" || env_error "unit $unit_id: 해결된 미결정 컨텍스트 구성 실패"
      if [ -n "$resolved_gaps" ]; then
        # [Added] 재개 턴은 체크포인트가 기록한 source tree 에서만 시작한다 — 가드 파일(resolved-gap-repeated.json)의 존재와 무관하게,
        # 반복 턴(또는 다른 무엇)이 남긴 source 변경이 있으면 모델 호출 0회로 멈춘다. 가드 파일만 지우고 코드를 되돌리지 않는 우회를 막는다.
        # 판정 근거는 doc-gap-resume.json 의 source_tree(WAITING_USER 단계의 같은 검사와 동일 계약, DOC_GAP_SOURCE_CHANGED).
        doc_gap_source_unchanged \
          || stop_need_user DOC_GAP_SOURCE_CHANGED "unit $unit_id 재개 워커 턴 직전 source worktree 가 체크포인트 tree($(doc_gap_field '.source_tree'))와 다르다(현재 $(snapshot_worktree_tree)) — 직전 턴(반복 미결정 등)의 변경이 남아 있으면 확인한 뒤 그 tree 로 명시적으로 되돌리고 재실행, 변경을 유지하려면 $(contract_doc_gap_keep_hint) 재실행. 자동 restore·자동 재호출 없음"
        printf '%s\n' "$resolved_gaps" > "$unit_dir/resolved-gaps.json"
        gap_context="$(unit_resolved_gap_context "$resolved_gaps")"
        log "unit $unit_id: 해결된 미결정 $(printf '%s' "$resolved_gaps" | jq 'length')건을 재개 프롬프트에 전달 ($(printf '%s' "$resolved_gaps" | jq -r '[.[].key] | join(",")'))"
      fi
    fi
  fi
  # unit 계약(설계 4.12): unit 레코드 + closure + 결속 결정은 TOON 한 번([UNIT CONTRACT]), 파생 범위는 compact JSON([UNIT SCOPE]) — 같은 계약을 JSON 으로 다시 싣지 않는다
  if [ -n "$unit_dir" ]; then
    unit_contract="$(contract_unit_payload "$unit_id")" || env_error "unit $unit_id: [UNIT CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE) — 워커를 부르지 않았다"
    unit_contract="[UNIT CONTRACT]
$unit_contract
[/UNIT CONTRACT]"
    local incoming_handoffs
    incoming_handoffs="$(unit_incoming_handoffs "$unit_id")" || env_error "unit $unit_id: incoming handoff 구성 실패"
    unit_handoff_block="
[INCOMING HANDOFFS]
$incoming_handoffs
[/INCOMING HANDOFFS]
For DONE, implement and check every incoming key and list it in completed_handoffs. A manual acceptance is not permission to omit implementation. If an upstream behavior is absent from your IMP contract, report DOC_GAP instead of silently dropping it. Report any remaining cross-unit behavior in handoffs with design_ref, implementation_ref and reason; the target must already belong to a later unit and realize the same DES with acceptance coverage. This does not transfer work owned by your current IMP or permit out-of-scope writes. Otherwise use handoffs:[] and completed_handoffs:[]."
    unit_scope_block="[UNIT SCOPE] $(jq -c '.scope' "$unit_dir/unit.json")" || env_error "unit $unit_id: [UNIT SCOPE] 구성 실패"
  else
    # unit 없는 워커 턴(verify 수정·검사 수정·리뷰 gap): 전체 IMPL 계약 + scope=design·impl 결정 TOON 한 번([FEATURE CONTRACT], 설계 4.12)
    feature_contract="$(contract_feature_payload worker-feature)" || env_error "[FEATURE CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE) — 워커를 부르지 않았다"
    feature_contract="[FEATURE CONTRACT]
$feature_contract
[/FEATURE CONTRACT]"
  fi
  local later_changes=none later_rc=0
  if [ "$tag" = worker ] && [ -n "$unit_id" ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    later_changes="$(chain_recovery_later_changes_block "$unit_id")" || later_rc=$?
    if [ "$later_rc" != 0 ]; then
      chain_recovery_stop_verdict "$unit_id" "$later_rc" EVIDENCE_OBJECT_MISSING "$(chain_recovery_result_dir)/unit-evidence.tar"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 재실행 워커에게 알릴 뒤 unit 의 변경을 봉인된 기록에서 읽을 수 없습니다. 워커를 부르지 않았습니다."
    fi
  fi
  # 역할 지시가 앞 턴에 전달됐어도 새 구현마다 확인할 재사용 원칙은 함께 보낸다.
  local reuse_rules
  reuse_rules="$(< "$SKILL_DIR/prompts/role-rules/worker-reuse.md")" && [ -n "${reuse_rules//[[:space:]]/}" ] \
    || env_error "워커 재사용 지시를 읽을 수 없음: $SKILL_DIR/prompts/role-rules/worker-reuse.md"
  prompt="$(REUSE_RULES="$reuse_rules" WORKER_RULES="$worker_rules" REFERENCE_CODE="$reference_code" ROLE_RULES="$role_rules" WORK_DIR="$WORK_DIR" TEST_CMD="$TEST_CMD" TEST_LOG="${TEST_LOG:-}" \
    UNIT_CONTRACT="$unit_contract$unit_handoff_block" UNIT_SCOPE="$unit_scope_block" FEATURE_CONTRACT="$feature_contract" UNIT_ID="$unit_id" IMPL_CONTEXT="$impl_context" REVIEW_FILE="${REVIEW_FILE:-}" GAP_CONTEXT="$gap_context" \
    UNIT_TURN="$unit_turn" CHANGED_CONTRACT="$changed_contract" CHECK_PLAN="$check_plan" RECOVERY_LATER_CHANGES="$later_changes" \
    render_prompt "$SKILL_DIR/prompts/$prompt_file" "$prompt_vars")" \
    || env_error "워커 프롬프트 렌더링 실패"
}
