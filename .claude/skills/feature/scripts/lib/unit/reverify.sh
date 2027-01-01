#!/usr/bin/env bash
# 변경 영향이 없다고 확인한 unit을 워커 없이 재검증한다.

# ---------- 문구만 바뀐 완료 unit 의 확정 재검증(DEC-011) ----------
# 사용자가 '영향 없음'으로 확정한 표식(units/<id>/reverify.json — contract-impact.sh apply_unit_contract_impact)이 현재 계약 지문과 같을 때만, 워커·수정 턴 없이
# Unit 정적 검사(설정 시)와 targeted test 를 현재 tree 에서 한 번 돈다. 통과하면 기준 계약을 현재 closure 로 바꾸고 done.json 에 현재 지문과 판정 기록을 더한다.
# worker-contract.json 은 쓰지 않는다 — 워커가 마지막으로 받은 계약 기록이다. 실패·위반이면 표식만 소비하고 워커 재실행 의무(worker-rerun-owed.json)를 남긴다:
# 다음 호출은 기존 사슬·안전 정지를 지난 뒤 변경 계약 diff 를 받은 워커 턴이고, 의무가 남아 있는 동안 test-only 재개를 고르지 않는다(마지막 워커 지문이 다시 맞아도).
# 시간 초과·판정 불가는 기존 정지 그대로다(표식 유지 — 재실행이 재검증부터 다시 한다). 반환: 0 통과(완료 유지) / 1 종전 경로로
# 계약은 './gradlew' 를 canonical 경로가 아니라고 거부하고 'gradlew' 만 받는다. 그 이름은 PATH 명령이 먼저이고, 없으면 worktree 루트의 실행 파일이다. 실행할 값은 UNIT_TEST_ARGV0 에 남긴다.
unit_test_command_require() { # unit-id argv[0]
  local id="$1" argv0="$2"
  UNIT_TEST_ARGV0="$argv0"
  case "$argv0" in
    */*) { reference_path_inside "$argv0" >/dev/null && [ -f "$argv0" ] && [ -x "$argv0" ]; } \
           || stop_need_user UNIT_TEST_COMMAND_INVALID "unit $id: targeted test argv[0]('$argv0')가 worktree 안의 실행 가능한 일반 파일이 아니다(없음·실행 권한 없음·worktree 밖) — 앞 unit 이 만들기로 한 파일이면 그 unit 이 만들지 않았다. 워커를 부르지 않았고 수정 한도도 차감하지 않았다(test_retries=${TEST_RETRIES:-0}). 계약의 targeted_test 나 앞 unit 의 구현을 사용자가 확인한 뒤 재실행";;
    *) if command -v "$argv0" >/dev/null 2>&1; then return 0; fi
       if reference_path_inside "$argv0" >/dev/null && [ -f "$argv0" ] && [ -x "$argv0" ]; then
         UNIT_TEST_ARGV0="./$argv0"
         log "unit $id: targeted test argv[0]('$argv0')이 PATH 에 없다 — worktree 루트의 실행 파일 ./$argv0 를 실행한다"
         return 0
       fi
       stop_need_user UNIT_TEST_COMMAND_INVALID "unit $id: targeted test argv[0]('$argv0')을 PATH 에서 찾을 수 없다. 워커를 부르지 않았고 수정 한도도 차감하지 않았다(test_retries=${TEST_RETRIES:-0}). $(if [ -f "$argv0" ]; then printf 'worktree 루트에 같은 이름의 파일이 있지만 실행 권한이 없다 — 권한을 주거나 계약의 argv 를 [\"sh\",\"%s\",…] 로 고친 뒤 재실행' "$argv0"; else printf '명령을 설치하거나 계약의 targeted_test 를 고친 뒤 재실행'; fi)";;
  esac
}
unit_reverify_confirmed() { # unit-id unit-dir
  # A text-only contract approval does not approve newly missing implementation.
  unit_handoff_checkpoint_valid "$1" || return 1
  local id="$1" ud="$2" ts cur tfp test_arg test_cmd test_timeout test_limit test_n test_log test_t0 test_rc check_rc=0 failed="" v meta approval_hash spec_hash recovery_reason done_hash requires_worker=false
  local test_argv=() unset_env=()
  ts="$(date '+%Y%m%d-%H%M%S')"
  unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
  cur="$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")"
  if ! jq -e --arg fp "$cur" 'type == "object" and .unit_contract_fingerprint == $fp' "$ud/reverify.json" >/dev/null 2>&1 || ! unit_contract_text_only "$id" >/dev/null; then
    mv "$ud/reverify.json" "$ud/reverify.used.$ts.json" || env_error "unit $id: 재검증 표식 소비 실패"
    log "unit $id: 재검증 표식(영향 없음 확정)이 현재 계약과 맞지 않거나 변경이 문구만이 아니다 — 표식을 무시하고(기록 $ud/reverify.used.$ts.json) 종전대로 진행한다"
    return 1
  fi
  tfp="$(jq -r '.target_fingerprint // ""' "$ud/reverify.json")"
  approval_hash="$(sha256_stdin < "$ud/reverify.json")" || env_error "unit $id: 재검증 표식 지문 읽기 실패"
  spec_hash="$(unit_spec_hash "$id")" || env_error "unit $id: 재검증 spec 지문 읽기 실패"
  done_hash="$(sha256_stdin < "$ud/done.json")" || env_error "unit $id: 이전 완료 지문 읽기 실패"
  if [ -f "$ud/targeted-test.history.jsonl" ]; then
    recovery_reason="$(jq -sr --arg unit "$cur" --arg "done" "$done_hash" --arg old "$approval_hash" '[.[] | select(.requires_worker == true and ((.reverify_contract == $unit and .reverify_prior_done_sha256 == $done) or (.reverify_prior_done_sha256 == null and .reverify_approval_sha256 == $old)))][-1].rerun_reason // ""' "$ud/targeted-test.history.jsonl")" \
      || env_error "unit $id: 재검증 실패 이력을 읽지 못했다 — 검사나 완료로 건너뛰지 않는다"
    if [ -n "$recovery_reason" ]; then
      unit_worker_rerun_owe "$ud" "$recovery_reason" "$cur" || env_error "unit $id: 워커 재실행 의무 복원 실패"
      mv "$ud/reverify.json" "$ud/reverify.used.$ts.json" || env_error "unit $id: 재검증 표식 소비 실패"
      log "unit $id: 확정된 실패 이력에서 워커 재실행 의무를 복원했다 — test-only 재개 금지"
      return 1
    fi
  fi
  while IFS= read -r -d '' test_arg; do test_argv+=("$test_arg"); done < <(unit_json "$id" | jq -j '.targeted_test.argv[] | ., "\u0000"')
  [ "${#test_argv[@]}" -gt 0 ] || env_error "unit $id: targeted_test.argv 를 읽지 못함"
  unit_test_command_require "$id" "${test_argv[0]}"; test_argv[0]="$UNIT_TEST_ARGV0"
  test_cmd="$(unit_json "$id" | jq -c '.targeted_test.argv')"; test_timeout="$(unit_json "$id" | jq -r '.targeted_test.timeout_sec // empty')"
  log "unit $id: 문구 필드만 바뀐 계약을 사용자가 영향 없음으로 확정했다 — 워커·수정 턴 없이 Unit 정적 검사·targeted test 로 재검증한다"
  unit_check_run "$id" "$ud" "unit $id reverify" || check_rc=$?
  case "$check_rc" in 0|10|20) ;; *)
    [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_decide "$id" text-only RETRY_CHECK UNIT_CHECK_ERROR true '' "$ud/unit-check" || FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON";;
  esac
  case "$check_rc" in
    0|10) ;;
    20) failed="Unit 정적 검사 위반($CHECK_LOG)";;
    30) unit_check_stop_error "$id";;
    *) env_error "unit $id: Unit 정적 검사 헬퍼 실패(스냅샷·기록 불가, rc $check_rc) — 검사 결과를 알 수 없으므로 진행하지 않는다";;
  esac
  # Unit 정적 검사가 위반이어도 targeted test 는 돈다 — 계약이 두 검사를 모두 요구한다(DEC-011). 둘 다 실패 사유에 남긴다
  test_n=$(( $(unit_verify_last_n "$ud") + 1 )); test_log="$ud/targeted-test-$(printf '%02d' "$test_n").log"
  [ ! -e "$test_log" ] || env_error "unit $id: targeted test 로그 경로가 이미 있다($test_log) — 과거 실행의 증거를 덮어쓰지 않는다"
  write_state worker RUNNING "" "unit $id: reverify targeted test #$test_n"
  test_limit="${test_timeout:-${TARGETED_TEST_TIMEOUT_SEC:-1800}}"
  log "unit $id: 재검증 targeted test: $test_cmd (제한 ${test_limit}s)"
  for v in $TARGETED_TEST_UNSET_ENV; do unset_env+=(-u "$v"); done
  test_t0=$SECONDS
  set +e; bounded_group_run "unit $id targeted test" "$test_limit" 10 "$test_log.timeout" "$test_log" "$PWD" env ${unset_env[@]+"${unset_env[@]}"} "FEATURE_TEST_RUN=runner:$test_log" "${test_argv[@]}"; set -e
  test_outcome_classify "$test_log"; test_rc="$BOUNDED_EXIT_CODE"
  cp "$test_log" "$ud/targeted-test.log"
  case "$TEST_OUTCOME" in
    TIMEOUT|INCONCLUSIVE) ;;
    *)
      [ "$test_rc" -eq 0 ] || failed="${failed:+$failed; }targeted test 실패(exit $test_rc, $test_log)"
      [ -z "$failed" ] || requires_worker=true
      ;;
  esac
  jq -nc --arg id "$id" --argjson n "$test_n" --argjson rc "$test_rc" --arg log "$test_log" --argjson d "$((SECONDS - test_t0))" --arg now "$(date '+%FT%T%z')" \
    --arg st "$TEST_OUTCOME" --argjson lim "$test_limit" --arg cause "$TEST_OUTCOME_CAUSE" --arg gc "$BOUNDED_GROUP_CLEANUP" --argjson argv "$test_cmd" \
    --arg hash "$approval_hash" --arg unit "$cur" --arg "done" "$done_hash" --argjson owe "$requires_worker" --arg why "$failed" \
    '{unit_id:$id, n:$n, status:$st, exit_code:$rc, log:$log, duration_sec:$d, at:$now, timeout_sec:$lim, cause:(if $cause=="" then null else $cause end), group_cleanup:$gc, argv:$argv, reverify:true, reverify_approval_sha256:$hash, reverify_contract:$unit, reverify_prior_done_sha256:$done, requires_worker:$owe, rerun_reason:$why}' >> "$ud/targeted-test.history.jsonl" \
    || env_error "unit $id: targeted test 실행 기록 저장 실패"
  case "$TEST_OUTCOME" in
    TIMEOUT|INCONCLUSIVE)
      [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_decide "$id" text-only RETRY_CHECK "TARGETED_TEST_$TEST_OUTCOME" true "$TEST_OUTCOME" "$test_log" || FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
      stop_need_user "UNIT_TEST_$TEST_OUTCOME" "unit $id: 확정 재검증의 targeted test #$test_n — 로그 $test_log, 한도 ${test_limit}s, 원인 $TEST_OUTCOME_CAUSE, exit $test_rc, 그룹 정리 $BOUNDED_GROUP_CLEANUP. 워커·수정자 호출 없음. 재검증 표식($ud/reverify.json)은 그대로라 원인을 확인한 뒤 같은 명령으로 재실행하면 재검증부터 다시 돈다";;
  esac
  if [ "$requires_worker" = true ]; then
    unit_worker_rerun_owe "$ud" "$failed" "$cur" || env_error "unit $id: 워커 재실행 의무 기록 실패"
    mv "$ud/reverify.json" "$ud/reverify.used.$ts.json" || env_error "unit $id: 재검증 표식 소비 실패"
    log "unit $id: 확정 재검증 실패 — $failed. 완료를 유지하지 않고 종전 경로로 간다: 사슬·안전 정지를 지난 뒤 변경 계약을 받은 워커 턴부터(test-only 재개·수정 턴 먼저 없음)"
    return 1
  fi
  unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
  if [ "$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")" != "$cur" ] ||
     [ "$(unit_spec_hash "$id")" != "$spec_hash" ] ||
     [ "$(sha256_stdin < "$ud/done.json" 2>/dev/null)" != "$done_hash" ] ||
     [ "$(sha256_stdin < "$ud/reverify.json" 2>/dev/null)" != "$approval_hash" ]; then
    stop_need_user UNIT_CONTRACT_STALE "unit $id: 재검증 도중 확정한 계약·spec·승인 표식이 바뀌었다. 완료 기록을 갱신하지 않았다 — 같은 명령으로 재실행해 현재 계약의 영향부터 다시 확인"
  fi
  unit_contract_write_baseline "$id" user-confirmed-text-only "$UC_DIR" || env_error "unit $id: 기준 계약 기록 실패"
  meta="$(unit_contract_dir "$id")/contract.json"
  jq --argjson v "$UNIT_DONE_VERSION" --arg fp "$(jq -r '.fingerprint' "$meta")" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" --arg h "$spec_hash" \
     --arg tfp "$tfp" --arg now "$(date '+%FT%T%z')" \
    '.contract_determinations=((.contract_determinations // []) + [{decision:"unaffected_text_only", by:"unit-contract-impact.json", target_fingerprint:$tfp, from_version:.version, reverified_at:$now}])
     | .version=$v | .unit_contract_fingerprint=$fp | .contract_local_fingerprint=$l | .contract_global_fingerprint=$g | .spec_hash=$h' "$ud/done.json" > "$ud/done.json.tmp" \
    && mv "$ud/done.json.tmp" "$ud/done.json" || env_error "unit $id: done.json 갱신 실패"
  mv "$ud/reverify.json" "$ud/reverify.used.$ts.json" || env_error "unit $id: 재검증 표식 소비 실패"
  log "unit $id: 확정 재검증 통과 — 워커 호출 없이 완료 유지(done.json contract_determinations: unaffected_text_only)"
  return 0
}
