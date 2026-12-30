#!/usr/bin/env bash
# 정적 검사와 targeted test가 통과할 때까지 허용된 수정 턴을 제어한다.

unit_verify() {
  local check_rc check_violation check_log="" fix_log test_t0 test_digest test_limit test_stop_detail
  local check_tree="" check_inputs=""
  test_n="$(unit_verify_last_n "$unit_dir")"   # 앞선 실행의 로그를 덮어쓰지 않는다 — 이번 실행의 회차는 그 다음 번호부터
  while :; do
    test_n=$((test_n + 1)); test_log="$unit_dir/targeted-test-$(printf '%02d' "$test_n").log"
    [ ! -e "$test_log" ] || env_error "unit $id: targeted test 로그 경로가 이미 있다($test_log) — 과거 실행의 증거를 덮어쓰지 않는다"
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      recovery_rc=0; chain_recovery_source_permitted "$id" || recovery_rc=$?
      if [ "$recovery_rc" = 0 ]; then check_tree="$(snapshot_worktree_tree)" && check_inputs="$(chain_recovery_live_ignored_sha)" || recovery_rc=2; fi
      if [ "$recovery_rc" != 0 ]; then
        chain_recovery_stop_verdict "$id" "$recovery_rc" SOURCE_CHANGED "$(chain_recovery_result_dir)/plan.json" "$(chain_recovery_result_dir)/progress.json"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 복구 검사 전 소스·입력을 입증할 수 없습니다."
      fi
    fi
    # ① Unit 정적 검사(선택). 위반이어도 targeted test 까지 돌린 뒤 두 진단을 한 수정 턴으로 보낸다. 실행 오류는 여기서 멈춘다(테스트·워커 호출 없음).
    check_violation=0; check_rc=0
    ! unit_check_configured || write_state worker RUNNING "" "unit $id: unit check #$test_n"
    unit_check_run "$id" "$unit_dir" "unit $id #$test_n" || check_rc=$?
    case "$check_rc" in
      0|10) ;;
      20) check_violation=1; check_log="$CHECK_LOG";;
      30) unit_check_stop_error "$id";;
      *) env_error "unit $id: Unit 정적 검사 헬퍼 실패(스냅샷·기록 불가, rc $check_rc) — 검사 결과를 알 수 없으므로 진행하지 않는다";;
    esac
    # ② targeted test
    write_state worker RUNNING "" "unit $id: targeted test #$test_n"
    test_limit="${test_timeout:-${TARGETED_TEST_TIMEOUT_SEC:-1800}}"
    log "unit $id: targeted test: $test_cmd (제한 ${test_limit}s)"
    local unset_env=() v
    for v in $TARGETED_TEST_UNSET_ENV; do unset_env+=(-u "$v"); done
    test_t0=$SECONDS
    # 자기 프로세스 그룹에서 한도 안에 실행한다(scripts/fast-check.sh bounded_group_run — 유예 10초: 안쪽 실행기가 자기 그룹을 정리할 시간보다 길다)
    set +e; bounded_group_run "unit $id targeted test" "$test_limit" 10 "$test_log.timeout" "$test_log" "$PWD" env "${unset_env[@]}" "FEATURE_TEST_RUN=runner:$test_log" "${test_argv[@]}"; set -e
    test_outcome_classify "$test_log"; test_rc="$BOUNDED_EXIT_CODE"
    cp "$test_log" "$unit_dir/targeted-test.log"
    # 실행 기록(append-only 증거 — 재개 판정에 쓰지 않는다): DONE 뒤 분석(post-run-report)이 실패·재시도 횟수를 로그 추측 없이 센다
    jq -nc --arg id "$id" --argjson n "$test_n" --argjson rc "$test_rc" --arg log "$test_log" --argjson d "$((SECONDS - test_t0))" --arg now "$(date '+%FT%T%z')" \
      --arg st "$TEST_OUTCOME" --argjson lim "$test_limit" --arg cause "$TEST_OUTCOME_CAUSE" --arg gc "$BOUNDED_GROUP_CLEANUP" --argjson argv "$test_cmd" \
      '{unit_id:$id, n:$n, status:$st, exit_code:$rc, log:$log, duration_sec:$d, at:$now, timeout_sec:$lim, cause:(if $cause=="" then null else $cause end), group_cleanup:$gc, argv:$argv}' >> "$unit_dir/targeted-test.history.jsonl" \
      || env_error "unit $id: targeted test 실행 기록 저장 실패"
    # 시간 초과·불명 종료는 코드 위반이 아니다 — 같은 회차의 정적 검사 위반이 있어도 수정 턴으로 보내지 않고 사용자에게 돌려준다(수정 한도 차감 없음)
    test_stop_detail="unit $id: targeted test #$test_n — 로그 $test_log, 한도 ${test_limit}s, 원인 $TEST_OUTCOME_CAUSE, exit $test_rc, 그룹 정리 $BOUNDED_GROUP_CLEANUP. 워커·수정자 호출 없음, 수정 한도 차감 없음(test_retries=$test_retries). 멈춘 원인을 확인한 뒤 같은 명령으로 재실행하면 유효한 워커 결과가 현재 tree 와 일치할 때 워커 재호출 없이 targeted test 부터 다시 돈다(한도는 TARGETED_TEST_TIMEOUT_SEC)"
    [ "$BOUNDED_GROUP_CLEANUP" != left ] || test_stop_detail="$test_stop_detail. 테스트 프로세스 그룹이 정리 뒤에도 남아 있다 — 직접 확인하라"
    test_stop_detail="$test_stop_detail. 마지막 출력: $(test_log_tail "$test_log")"
    case "$TEST_OUTCOME" in
      TIMEOUT) stop_need_user UNIT_TEST_TIMEOUT "$test_stop_detail";;
      INCONCLUSIVE) stop_need_user UNIT_TEST_INCONCLUSIVE "$test_stop_detail";;
    esac
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      local tested_tree=""
      recovery_rc=0; chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || recovery_rc=$?
      if [ "$recovery_rc" = 0 ]; then
        if tested_tree="$(snapshot_worktree_tree)"; then [ "$tested_tree" = "$check_tree" ] || recovery_rc=1; else recovery_rc=2; fi
      fi
      if [ "$recovery_rc" != 0 ]; then
        chain_recovery_stop_verdict "$id" "$recovery_rc" SOURCE_CHANGED_DURING_CHECK "$(chain_recovery_result_dir)/plan.json" "$test_log"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 검사 도중 승인된 복구 소스·입력이 달라졌습니다."
      fi
      if [ "$(chain_recovery_live_ignored_sha)" != "$check_inputs" ]; then
        chain_restart_units=1; return 0
      fi
    fi
    [ "$test_rc" -ne 0 ] || [ "$check_violation" -eq 1 ] || break
    [ "$test_rc" -eq 0 ] || { log "unit $id: targeted test 실패 (exit $test_rc) — $test_log"; tail -30 "$test_log"; }
    # 실패 출력 요약(scripts/fast-check.sh check_digest_write — 판정 아님): 실행 기록을 요약기 입력으로 준다. 실패는 경고뿐이고 원본 경로로 진행한다
    test_digest=""
    if [ "$test_rc" -ne 0 ]; then
      jq -nc --argjson rc "$test_rc" '{status:"FAIL", kind:"targeted-test", exit_code:$rc, timed_out:false}' > "$test_log.record.json" \
        && check_digest_write "$test_log" "$test_log.record.json" targeted-test && test_digest="$CHECK_DIGEST" \
        || log "[WARN] unit $id: targeted test 출력 요약을 만들지 못했다 — 원본 로그로 진행: $test_log"
    fi
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      chain_recovery_validated_context_inputs "$id" "$unit_dir" "$test_retries" >/dev/null ||
        chain_recovery_order_uncertain "$id"
    fi
    [ "$check_violation" -eq 1 ] || check_log=""
    local budget_result=FAIL
    [ "$test_rc" -ne 0 ] || budget_result=PASS
    if [ "$test_retries" -ge "$MAX_TEST_RETRIES" ]; then
      [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_budget_exhausted "$id" true "$budget_result" "$test_log" ${check_log:+"$check_log"}
      [ "$test_rc" -eq 0 ] \
        || stop_need_user UNIT_TEST_RETRIES_EXHAUSTED "unit $id: targeted test 실패 $((test_retries + 1))회 — $test_log. 자동 복구 없음$([ "$check_violation" -eq 0 ] || printf ' (같은 회차의 Unit 정적 검사도 규칙 위반: %s)' "$check_log")"
      stop_need_user UNIT_CHECK_RETRIES_EXHAUSTED "unit $id: Unit 정적 검사(${UNIT_CHECK_CMD:-})의 규칙 위반이 자동 수정 한도(MAX_TEST_RETRIES=$MAX_TEST_RETRIES, targeted test 수정과 공유 — 이 unit 에서 이미 ${test_retries}회 사용) 뒤에도 남아 있다 — done.json 을 확정하지 않았고 추가 자동 수정도 하지 않는다(targeted test 는 통과). 진단 원본: $check_log (기록: $CHECK_RECORD). 복구: 진단이 가리키는 위반을 unit scope 안에서 직접 고치거나, 규칙·검사 명령 쪽이 틀렸으면 프로젝트의 검사 설정을 고친 뒤 같은 명령으로 재실행 — 검사 설정만 고쳤으면 이 unit 의 검사부터, 코드를 직접 고쳤으면(작업 트리가 직전 결과와 달라진다) 기존 재개 규칙대로 이 unit 의 워커 턴부터 다시 돌고, 검사·targeted test 를 통과해야 완료된다. 규칙이 합의 문서·conventions 와 충돌하면 어느 쪽이 맞는지 사용자가 정한다. 체크포인트·검사 기록을 지우거나 고쳐서 넘기지 않는다"
    fi
    [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_dispatch_permitted "$id" true "$budget_result" "$test_log" "$(chain_recovery_result_dir)/plan.json" ||
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인된 계획의 워커 호출 한도를 모두 써서 수정 턴을 부르지 않았습니다. $(chain_recovery_verdict_text)"
    test_retries=$((test_retries + 1))
    write_state worker RUNNING "" "unit $id: test-fix $test_retries/$MAX_TEST_RETRIES"
    # 수정 턴의 진단: 테스트만 실패했으면 종전대로 테스트 로그, 정적 검사 위반이 있으면 검사 진단(+ 테스트 결과)을 묶은 파일 — 어느 경우든 수정 턴은 1회다
    fix_log="$test_log"
    if [ "$check_violation" -eq 1 ]; then
      fix_log="$unit_dir/unit-verify-$(printf '%02d' "$test_n").diag.log"
      unit_verify_diag_write "$fix_log" "$check_log" "$test_cmd" "$test_log" "$test_rc" || env_error "unit $id: 검증 진단 묶음 기록 실패: $fix_log"
      log "unit $id: Unit 정적 검사 위반$([ "$test_rc" -eq 0 ] || printf ' + targeted test 실패') → 수정 턴 1회 ($test_retries/$MAX_TEST_RETRIES, 진단 $fix_log)"
    elif [ -n "$test_digest" ] && check_digest_failure_located "$test_digest"; then
      # 테스트만 실패: 요약에 실패 위치 줄이 있으면 요약 + 원본 경로를 묶음으로, 아니면 종전대로 원본 로그
      fix_log="$unit_dir/targeted-test-$(printf '%02d' "$test_n").diag.log"
      { echo "[TARGETED TEST DIAGNOSTICS] Diagnostic bundle built by the runner. This unit's targeted test failed — resolve it in this single fix turn."
        echo "targeted test($test_cmd) = FAIL (exit $test_rc) — raw output: $test_log"
        ! check_plan_enabled || echo "Check plan (which checks run when · declared rule paths): $unit_dir/check-plan.json — look at it only when needed."
        echo
        check_digest_section "$test_log" "$test_digest" || :
      } > "$fix_log.tmp" && mv "$fix_log.tmp" "$fix_log" || env_error "unit $id: targeted test 진단 묶음 기록 실패: $fix_log"
      log "unit $id: targeted test 실패 → 수정 턴 1회 ($test_retries/$MAX_TEST_RETRIES, 진단 $fix_log)"
    fi
    # 수정은 unit 범위 안에서만(같은 fresh 세션 규칙, 같은 사후 검사) — 리뷰어를 부르지 않고 바로 재검증한다
    CHAIN_DISPATCH_TREE="$check_tree" CHAIN_DISPATCH_INPUTS="$check_inputs" \
      TEST_LOG="$fix_log" RUN_TAG="test-fix-$(printf '%02d' "$test_retries")" run_worker worker-unit-fix.md "$unit_dir"
    [ "${UNIT_GAP_READY:-0}" = 0 ] || return 0
    [ -z "${chain_restart_units:-}" ] || return 0
    pending+=("$unit_dir/test-fix-$(printf '%02d' "$test_retries")-result.json")
  done
  log "unit $id: targeted test 통과$(! unit_check_configured || printf ' · Unit 정적 검사 통과')"
  unit_complete
}
