#!/usr/bin/env bash
# 워커가 반환한 결과가 수용 가능한지 판정한다.

worker_check_result() {
  # ---------- CLI/result 판정 (위 index → manifest → 기준선 → write-set 게이트를 모두 지난 뒤에만) ----------
  # raw rc 는 usage.jsonl 에 그대로 남는다. 호출 직전 $result 를 지웠으므로 지금 있는 $result 는 이번 invocation 의 산출물이다.
  #   rc≠0 + 유효한 결과 JSON(worker_result_valid: parse·필드 구조·DONE/UNDECIDED 모순) → CLI 종료코드 불일치로 기록하고 재실행 없이 계속
  #   rc≠0 + 결과 없음/깨짐 + 작업 트리 변화 없음 → 기존 실행 실패(재실행해도 같은 편집이 중복될 위험이 없다)
  #   rc≠0 + 결과 없음/깨짐 + 작업 트리 변화 있음 → WORKER_OUTCOME_UNCERTAIN 으로 중단, 가드 기록, 자동 원복·자동 재호출 없음
  # [Modified: GOAL-6] 판정 순서를 "결과 유효성 → CLI rc" 로 둔다. CLI rc 가 0 이어도 결과가 스키마/의미 검증(worker_result_valid)에 실패했고 작업 트리가
  # 바뀌었으면 같은 WORKER_OUTCOME_UNCERTAIN 가드(before/after tree·invocation_id·raw 로그·원본 rc·이유)로 멈춘다 — ENV_ERROR 로만 끝나 변경이 가드 없이 남지 않게.
  # 트리 변경이 없으면 기존 실행 실패(재실행 허용). 유효 결과 + rc≠0 의 CLI_EXIT_STATUS_MISMATCH 복구는 그대로다. 자동 원복·재호출·세션 교체 없음.
  # undecided[].paths: 구조(worker_result_valid)가 맞아도 가리키는 파일이 실재하지 않고 이 피처가 만들 수 있는 곳도 아니면 지어낸 경로다 — 그 경로로 gap 을 unit 에
  # 연결하지 않는다(체크포인트를 쓰지 않고 같은 '결과 무효' 경로로 멈춘다: 트리 변경 없으면 실행 실패, 있으면 WORKER_OUTCOME_UNCERTAIN). 자동 재호출 없음.
  local worker_cli path_violations="" handoff_violations=""; worker_cli="$(role_cli WORKER)"
  if worker_result_valid "$result"; then
    path_violations="$(worker_undecided_path_violations "$result")" || env_error "undecided paths 검사 실패: $result"
  fi
  if worker_result_valid "$result"; then
    handoff_violations="$(worker_handoff_context_violations "$result" "${unit_id:-}")" || env_error "worker handoff 검사 실패: $result"
  fi
  if ! worker_result_valid "$result" || [ -n "$path_violations" ] || [ -n "$handoff_violations" ]; then
    local why="${result_diag:-}"
    if [ -n "$handoff_violations" ]; then
      why="WORKER_HANDOFF_INVALID($(printf '%s' "$handoff_violations" | paste -sd';' -))"
    elif [ -n "$path_violations" ]; then
      why="WORKER_UNDECIDED_PATHS_INVALID($(printf '%s' "$path_violations" | paste -sd';' -)) — undecided[].paths 는 그 미결정이 걸린 실제 저장소 상대 파일 경로여야 한다"
    elif [ -z "$why" ]; then
      if [ -s "$result" ]; then why="WORKER_RESULT_SCHEMA_INVALID"; else why="WORKER_RESULT_MISSING"; fi
    fi
    if [ "$after_tree" = "$before_tree" ]; then
      role_raw_diag_tail "$raw" >&2
      env_error "워커 실행 실패 (모델 '$WORKER_MODEL' 확인, CLI exit $cli_rc, 결과 판정: $why — 결과 $result, 원본 로그 $raw${result_diag:+.stream.jsonl})"
    fi
    record_worker_outcome_guard "$before_tree" "$after_tree" WORKER "$tag-$stamp${unit_id:+ (unit $unit_id)} [$why]" "$cli_rc" "$result" \
      "${RUN_EDIT_ROLE_INVOCATION_ID:-}" "$raw" "$why" || env_error "worker-outcome 가드 기록 실패"
    role_raw_diag_tail "$raw" >&2
    [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_stop_verdict "$unit_id" 1 WORKER_OUTCOME_UNCERTAIN "$WORKER_OUTCOME_GUARD" "$raw"
    stop_need_user WORKER_OUTCOME_UNCERTAIN "워커${unit_id:+ (unit $unit_id)} $worker_cli 가 exit $cli_rc 로 끝났고 유효한 결과 JSON($result)이 없는데(결과 판정: $why, 원본 로그 $raw, invocation ${RUN_EDIT_ROLE_INVOCATION_ID:-?}) 작업 트리는 바뀜(전: $before_tree / 후: $after_tree). 완료 여부를 알 수 없으므로 같은 워커를 자동 재호출하지 않고 변경도 원복하지 않음 — 사용자가 변경을 확인한 뒤 호출 전 tree 로 명시적으로 되돌리면 재실행 시 워커가 다시 돈다(worker-outcome.guard.json)"
  fi
  if [ "$worker_rc" -ne 0 ]; then
    # CLI_EXIT_STATUS_MISMATCH 복구는 '유일하고 유효한 결과'에만(위에서 유효성이 확인된 뒤에만 여기 온다)
    log "[WARN] CLI_EXIT_STATUS_MISMATCH: WORKER $worker_cli exited $cli_rc, but current invocation produced a valid worker result ($result); continuing without replay"
    record_cli_anomaly WORKER "$worker_cli" "$tag-$stamp${unit_id:+ (unit $unit_id)}" "$cli_rc" STRUCTURED_RESULT "$result" || env_error "cli-anomalies.jsonl 기록 실패"
  fi
  jq -e '.status' "$result" >/dev/null 2>&1 || env_error "워커 결과 JSON 이 스키마와 다름: $result"
  status="$(jq -r '.status' "$result")"
  n="$(jq '.undecided|length' "$result")"
  if { [ "$status" = DONE ] && [ "$n" -gt 0 ]; } || { [ "$status" = UNDECIDED ] && [ "$n" -eq 0 ]; }; then
    env_error "모순된 워커 결과: status=$status / undecided=$n"
  fi
}

worker_check_repeated_gap() {
  # [Added] 반복 미결정 판정은 세션 수용보다 앞에 둔다 — 이번 턴에 해결 항목을 전달했는데 같은 질문·같은 위치(공백 trim 후 완전 일치)를 다시
  # undecided 로 냈으면 RESOLVED_GAP_REPEATED: 이 턴은 수용하지 않고(role_session_accept·저널 갱신 없음) 근거(해결 ID·답·반환 항목·반복 턴 전/후 tree)를
  # unit-dir/resolved-gap-repeated.json 에 남겨 멈춘다. 새 체크포인트를 쓰지 않고(사용자 답은 유효한 채로 남는다) 자동 재시도·세션 초기화·자동 원복도 없다.
  # 재실행은 사용자가 작업 트리를 expected(반복 턴 이전)로 되돌린 뒤에만 같은 세션으로 돈다(위 사전 가드). 표현만 비슷한 새 질문·같은 질문의 다른 위치는
  # 완전 일치가 아니므로 정상 UNDECIDED 로 간다(별도 모델 검증 없음). 이미 확정된 세션에 반복 턴의 문맥이 남는 것은 되돌릴 수 없어 재개 프롬프트의
  # 서열(합의 문서 → 현재 코드 → 세션 기억)이 덮는다 — 완전한 격리는 명시적 handoff(세션 교체)가 필요하며 여기서는 하지 않는다.
  if [ "$status" = UNDECIDED ] && [ -n "$resolved_gaps" ]; then
    local repeated
    repeated="$(resolved_gap_repeated_items "$resolved_gaps" "$result")" || env_error "RESOLVED_GAP_REPEATED 판정(jq) 실패"
    if [ "$(printf '%s' "$repeated" | jq 'length')" -gt 0 ]; then
      jq -n --arg unit "$unit_id" --arg label "$tag-$stamp" --arg result "$result" --argjson rep "$repeated" \
        --arg expected "$before_tree" --arg observed "$after_tree" --arg now "$(date '+%FT%T%z')" \
        '{active:true, unit_id:$unit, label:$label, result:$result, repeated:$rep, expected:$expected, observed:$observed, session_accepted:false, recorded_at:$now}' \
        > "$unit_dir/resolved-gap-repeated.json.tmp" && mv "$unit_dir/resolved-gap-repeated.json.tmp" "$unit_dir/resolved-gap-repeated.json" \
        || env_error "resolved-gap-repeated.json 기록 실패"
      log "[RESOLVED_GAP_REPEATED] unit $unit_id: 이미 결정된 미결정을 같은 질문·같은 위치로 재반환(세션 미수용) — $(printf '%s' "$repeated" | jq -r '[.[] | "[\(.key)] (\(.location)) \(.question) → \(.answer)"] | join(" ; ")')"
      stop_need_user RESOLVED_GAP_REPEATED "unit $unit_id 워커가 사용자가 이미 결정한 미결정($(printf '%s' "$repeated" | jq -r '[.[].key] | join(",")'))을 같은 질문·같은 위치로 다시 반환했다 — 이 턴은 수용하지 않았고 자동 재시도·세션 초기화·자동 원복 없음. 그 턴의 코드 변경(git diff $before_tree $after_tree)을 확인한 뒤 작업 트리를 $before_tree 로 되돌리고, 결정이 이 unit closure 의 DEC(resolved_gap_refs 에 그 gap key)에 실제로 반영됐는지 확인해 재실행(같은 세션 워커 턴 재개; 근거: $unit_dir/resolved-gap-repeated.json, 결과 $result). 계약을 더 고쳐야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"
    fi
  fi
}
