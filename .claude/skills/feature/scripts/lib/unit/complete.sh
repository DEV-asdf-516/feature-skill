#!/usr/bin/env bash
# 검증에 성공한 unit의 완료 체크포인트를 확정한다.

unit_complete() {
  # In recovery the reusable worker slot can hold the *answer* to a
  # numbered repair, not the first worker turn. Fold the same ordered
  # results after uninterrupted, legacy resumed, and native resumed runs.
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    local ordered_input ordered_inputs
    ordered_inputs="$(chain_recovery_validated_context_inputs "$id" "$unit_dir" "$test_retries")" ||
      chain_recovery_order_uncertain "$id"
    pending=()
    while IFS= read -r ordered_input; do
      pending+=("$ordered_input")
    done <<< "$ordered_inputs"
  fi
  # context 확정: PASS 뒤에만, 워커 → 수정 순서로 보존한다(fold 는 impl_context_write 가 한다). done.json 보다 먼저 써야 체크포인트가 원천을 가리킨다
  { local f; for f in "${pending[@]}"; do context_update_of "$f" "$(basename "$f" -result.json)"; done; } \
    | jq -s --arg id "$id" --argjson v "$IMPL_CONTEXT_VERSION" '{version:$v, unit_id:$id, updates:.}' > "$unit_dir/context-updates.json.tmp" \
    && mv "$unit_dir/context-updates.json.tmp" "$unit_dir/context-updates.json" || env_error "unit $id: context-updates.json 기록 실패"
  # DONE 확정 직전 계약 게이트: 워커 턴이 받은 계약과 지금 유효한 계약이 같아야 한다 — 워커 실행·테스트 도중 문서·결정이 바뀌었으면
  # 통과한 테스트는 옛 계약에 대한 것이다. done.json 을 쓰지 않고 멈춘다(재실행이 합의 상태 확인 → 변경 계약으로 워커 턴을 다시 돈다).
  unit_worker_contract_current "$id" "$unit_dir" \
    || stop_need_user UNIT_CONTRACT_STALE "unit $id: targeted test 는 통과했지만 워커 턴이 받은 계약과 현재 유효 계약이 다르다(워커 실행·테스트 도중 문서 절·사용자 결정·unit JSON 이 바뀜${UC_WHY:+ — $UC_WHY}) — done.json 을 확정하지 않았다. 재실행하면 변경 계약(units/$id/changed-contract.diff)을 받은 워커 턴부터 다시 돈다. 자동 원복 없음"
  local handoff_summary
  handoff_summary="$(unit_handoff_summary "$id" "${pending[@]}")" ||
    stop_need_user UNIT_HANDOFF_PENDING "unit $id: 현재 계약의 후속 구현 인계 또는 완료 증거가 맞지 않습니다. done.json을 쓰지 않고 결과와 코드를 보존했습니다."
  # 완료 시점 계약이 다음 세대의 기준이 된다(옛 기준은 contract/history 로). done.json 은 그 지문을 든다 — spec_hash 만으로는 문서 변경을 못 잡는다.
  unit_contract_write_baseline "$id" unit-done "$UC_DIR" || env_error "unit $id: 완료 시점 계약 스냅샷 기록 실패"
  # 완료 tree 는 done.json 직전에 재고 같은 completed_at 으로 done-tree.json 에 묶는다 — done.json 만 남고 중단돼도 경계 재평가가 완료 시점 tree 를 쓴다(재실행 때 잰 tree 를 믿지 않는다)
  local done_tree done_at
  done_tree="$(snapshot_worktree_tree)" || env_error "unit $id: 완료 tree 스냅샷 실패"
  done_at="$(date '+%FT%T%z')"
  worker_unit_done_tree_write "$id" "$done_tree" "$done_at" || env_error "unit $id: 완료 tree 증거(done-tree.json) 기록 실패"
  local recovery_attempt=1
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && chain_recovery_attempt_phase "$id" late.ready; then recovery_attempt=2; fi
  jq -n --arg id "$id" --arg h "$(unit_spec_hash "$id")" --argjson v "$UNIT_DONE_VERSION" --arg now "$done_at" \
    --arg fp "$(jq -r '.fingerprint' "$(unit_contract_dir "$id")/contract.json")" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" \
    --arg recovery "${CHAIN_RECOVERY_ID:-}" --argjson attempt "$recovery_attempt" --argjson handoffs "$handoff_summary" \
    '{version:$v, unit_id:$id, spec_hash:$h, unit_contract_fingerprint:$fp, contract_local_fingerprint:$l, contract_global_fingerprint:$g,
      worker_status:"DONE", targeted_test_status:"PASS", completed_at:$now}
      + (if ($handoffs.handoffs|length) + ($handoffs.completed_handoffs|length) == 0 then {} else $handoffs end)
      + (if $recovery == "" then {} else {recovery_id:$recovery, recovery_attempt:$attempt} end)' \
    > "$unit_dir/done.json.tmp" && mv "$unit_dir/done.json.tmp" "$unit_dir/done.json" || env_error "unit $id: done.json 기록 실패"
  impl_context_write || env_error "unit $id: implementation-context.json 갱신 실패"
  # 세션 저널의 진행 체크포인트 갱신 — 상태 문자열이 아니라 done.json·실제 tree 와 함께 대조되는 보조 기록이다
  worker_session_note_unit_done "$id" "$done_tree" || env_error "unit $id: worker-session.json 갱신 실패"
  # 세션 교체 판단은 unit 경계에서만 — 관측 토큰이 임계치 이상이면 worker-handoff.json 을 쓰고 다음 unit 부터 fresh 세대
  # In recovery the next unit may complete without a worker. Don't retire
  # a usable session until the next actual dispatch site is known.
  if [ -z "${CHAIN_RECOVERY_PLAN:-}" ]; then
    maybe_rotate_feature_worker_session "$id" "$done_tree"
  fi
  log "=== unit $id 완료 (done.json, context facts $(jq '.facts|length' "$IMPL_CONTEXT_FILE")건) ==="
}
