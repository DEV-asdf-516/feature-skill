#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/unit-run.sh
# unit 하나의 실행(워커 턴·Unit 정적 검사·targeted test·done.json)과 그 검사 보조
# feature-run.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# =============================================================

# ---------- 구현 단위 하나 실행 ----------
# Feature Worker 세션의 워커 턴 → targeted test(실패 시 같은 세션에 unit 범위 수정 → 재테스트, MAX_TEST_RETRIES) → done.json.
# unit 별 리뷰·수정자는 없다 — 품질 승인은 모든 unit 뒤의 전체 review/verify 가 한다. targeted test 는 다음 unit 이 깨진 코드 위에
# 쌓이는 것을 막는 장치이지 리뷰의 대체가 아니다. 완료 체크포인트가 유효하면(내용 + spec 지문) 통째로 건너뛴다.
# 중간에 멈춘 unit 의 재개는 대화 진도가 아니라 **결과 JSON + 실제 tree** 로 판정한다: 직전 시도의 유효한 DONE 결과의 after-tree 가
# 현재 tree 와 일치하면 워커 재호출 없이 테스트부터, tree 가 바뀌었는데 일치하는 유효 결과가 없으면 WORKER_OUTCOME_UNCERTAIN 으로
# 멈춘다(새 세션 생성·같은 세션 임의 재호출 금지). 그 외에는 워커 턴부터 다시 돌되 before.tree 는 첫 시도의 것을 재사용한다
# (unit 시작 시점의 증거). 러너는 unit 을 건너뛸지 판단하지 않는다(체크포인트가 유효한가만 본다).

source "$(dirname "${BASH_SOURCE[0]}")/lib/unit/check.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/unit/reverify.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/unit/resume.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/unit/complete.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/unit/verify.sh" || return $?

run_unit() { # unit-id
  local id="$1" unit_dir="$WORK_DIR/units/$1" test_cmd test_log test_rc test_retries=0 test_n=0 title test_arg test_timeout
  local test_argv=()
  local pending=()   # 이번 시도의 결과 파일(워커 → test-fix 순). targeted test 최종 PASS 전까지 context_updates 는 pending 이다
  unit_check_require_readonly_restored "$id" "$unit_dir"
  if unit_done_valid "$id"; then
    # native 워커 요청이 진행 중이면(재실행 pass) 작업 트리는 Agent 가 고치는 중간 상태일 수 있다 — 그 요청을 받기 전에는 앞 unit 의 검사 증거를 다시 재지 않는다.
    native_worker_pending || unit_check_evidence_current "$id" || unit_check_reverify_done "$id" "$unit_dir"
    log "unit $id: 완료 체크포인트 유효(spec + 현재 계약 지문) — 건너뜀"; return 0
  fi
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    local recovery_action recovery_rc=0
    recovery_action="$(chain_recovery_action "$id")" || env_error "unit $id: 승인된 복구 계획에 없는 unit"
    if [ -e "$(chain_recovery_result_dir)/results/$id/late.json" ] || [ -L "$(chain_recovery_result_dir)/results/$id/late.json" ]; then
      chain_recovery_start_late "$id" || recovery_rc=$?
      case "$recovery_rc" in
        0) ;;
        3) log "unit $id: 새 입력에서 재검증 PASS. 실패 기록을 보존했고 워커는 부르지 않았습니다."; return 0;;
        *) chain_recovery_stop_at "$id" late-recheck "$recovery_rc" LATE_EVIDENCE_MISMATCH "$(chain_recovery_result_dir)/results/$id/late.json"
           stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 마지막 검사 실패 뒤 현재 테스트 입력이나 이전 시도 증거를 확인할 수 없습니다. 작업과 실패 기록은 보존했습니다. $(chain_recovery_verdict_text)";;
      esac
    fi
    case "$recovery_action" in
      preserve)
        chain_recovery_stop_verdict "$id" 1 EVIDENCE_MISMATCH "$unit_dir/done.json" "$(chain_recovery_result_dir)/plan.json"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 보존 대상으로 승인한 선행 완료 기록이 달라졌습니다. 복구를 계속하지 않습니다.";;
      revalidate|rerun)
        if [ "$recovery_action" = rerun ] &&
           ! chain_recovery_attempt_phase "$id" retirement.started &&
           ! chain_recovery_attempt_phase "$id" attempt.ready; then
          chain_recovery_try_text_approval "$id" || recovery_rc=$?
          case "$recovery_rc" in
            0) return 0;;
            1) recovery_rc=0;;
            *) FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
               stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 기존 무영향 검사의 완료를 확정할 수 없습니다. 워커를 자동으로 부르지 않았습니다. $(chain_recovery_verdict_text)";;
          esac
        fi
        if [ "$recovery_action" = revalidate ] &&
            ! chain_recovery_attempt_phase "$id" retirement.started &&
            ! chain_recovery_attempt_phase "$id" attempt.ready; then
          chain_recovery_revalidate "$id" || recovery_rc=$?
          case "$recovery_rc" in
            0) return 0;;
            1) log "unit $id: 기존 완료를 재사용할 수 없어 승인된 재실행으로 진행";;
            *) FEATURE_RESULT_RECOVERY="$CHAIN_RECOVERY_VERDICT_JSON"
               stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 복구 재검증을 확정하지 못했습니다. 완료로 처리하지 않았고 워커를 부르지 않았습니다. $(chain_recovery_verdict_text) 보존본: $(chain_recovery_result_dir).";;
          esac
        fi
        chain_recovery_retire_attempt "$id" || {
          chain_recovery_stop_verdict "$id" 1 RETIREMENT_MISMATCH "$(chain_recovery_result_dir)/results/$id" "$unit_dir"
          stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 이전 시도와 새 시도를 안전하게 분리하지 못했습니다."
        };;
      resume)
        if [ ! -f "$(chain_recovery_result_dir)/results/$id/attempt.ready" ] &&
           jq -e --arg u "$id" 'any(.units[]; .id == $u and .prior_evidence == null)' <<< "$CHAIN_RECOVERY_PLAN" >/dev/null; then
          # 시도가 없었음을 결속한 resume(후속 계획) — 옮길 기록이 없고, 그 사이 생긴 기록은 승인 밖이다
          chain_recovery_attempt_absent "$id" || {
            chain_recovery_stop_verdict "$id" 1 EVIDENCE_MISMATCH "$unit_dir" "$(chain_recovery_result_dir)/plan.json"
            stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인 시점에 없던 시도 기록이 있습니다. 작업은 보존했고 새 모델 요청은 만들지 않았습니다. $(chain_recovery_verdict_text)"
          }
          chain_recovery_attempt_mark "$id" attempt.ready || env_error "unit $id: 복구 세대 기록 실패"
        elif [ ! -f "$(chain_recovery_result_dir)/results/$id/attempt.ready" ]; then
          local old_wip
          if ! chain_recovery_attempt_phase "$id" retirement.started; then
            old_wip="$(chain_recovery_wip_evidence "$id")" || {
              chain_recovery_stop_verdict "$id" 1 "$(jq -r .reason <<< "$old_wip")" "$unit_dir"
              stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인 시점의 진행 중 작업 또는 워커 증거를 더는 확인할 수 없습니다. $(chain_recovery_blocked_text "$old_wip")"
            }
            [ "$old_wip" = "$(jq -er --arg u "$id" '.units[] | select(.id == $u) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" ] || {
              chain_recovery_stop_verdict "$id" 1 EVIDENCE_MISMATCH "$unit_dir" "$(chain_recovery_result_dir)/plan.json"
              stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인 시점의 진행 중 작업 또는 워커 증거가 달라졌습니다."
            }
          fi
          chain_recovery_retire_attempt "$id" || {
            chain_recovery_stop_verdict "$id" 1 RETIREMENT_MISMATCH "$(chain_recovery_result_dir)/results/$id" "$unit_dir"
            stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인 시점의 진행 중 작업 또는 워커 증거가 달라졌습니다. 작업은 보존했고 새 모델 요청은 만들지 않았습니다."
          }
        fi;;
      continue) chain_recovery_attempt_mark "$id" attempt.ready || env_error "unit $id: 복구 세대 기록 실패";;
      *) env_error "unit $id: 알 수 없는 승인 복구 동작";;
    esac
  fi
  [ ! -f "$unit_dir/done.json" ] || log "unit $id: 완료 체크포인트가 현재 spec·계약에 대해 유효하지 않음($(unit_contract_status "$id")) — 과거 DONE 을 재사용하지 않고 다시 실행"
  # 문구만 바뀐 완료 unit 을 사용자가 영향 없음으로 확정했으면 사슬 검사 전에 워커 없이 재검증한다 — 통과하면 완료 유지로 끝나 뒤 완료 unit 을 사슬 stale 로 만들지 않는다
  if [ -f "$unit_dir/reverify.json" ] && [ -f "$unit_dir/worker-rerun-owed.json" ]; then
    mv "$unit_dir/reverify.json" "$unit_dir/reverify.used.$(date '+%Y%m%d-%H%M%S').json" || env_error "unit $id: 남아 있는 재검증 표식 소비 실패"
  fi
  # 해제된 복구 세대의 재검증 의무가 남은 unit 은 후속 복구 계획에서만 완료로 돌아간다
  local obligated=0 handoff_pending=0
  if [ -f "$unit_dir/done.json" ] && ! unit_handoff_checkpoint_valid "$id"; then handoff_pending=1; fi
  if [ -z "${CHAIN_RECOVERY_PLAN:-}" ] && [ -f "$unit_dir/done.json" ] && unit_recovery_records_present; then
    source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
    if chain_recovery_unit_obligated "$id"; then obligated=1; fi
  fi
  if [ "$obligated" = 0 ] && [ -f "$unit_dir/reverify.json" ] && [ -f "$unit_dir/done.json" ] && ! native_worker_pending "$id"; then
    ! unit_reverify_confirmed "$id" "$unit_dir" || return 0
  fi
  # (계약이 바뀐 unit 만 여기까지 온다 — 다른 unit 의 독립 절 변경은 이 unit 을 무효화하지 않으므로 불필요한 연쇄 stale 을 만들지 않는다.)
  # 직렬 의존성: 이 unit 을 (다시) 실행해야 하는데 뒤 unit 이 이미 완료돼 있으면 그 완료는 옛 결과 위에 쌓인 것이고 worktree 에도 그 코드가 남아 있다.
  # 뒤 unit 의 spec_hash 가 그대로여도 재사용하지 않고, 자동 원복(before.tree 로 되돌려 replay)도 하지 않는다 — 사람이 정리한 뒤 재실행.
  local later="" seen=0 u
  for u in $(unit_ids); do
    if [ "$seen" -eq 1 ] && [ -f "$WORK_DIR/units/$u/done.json" ]; then later="$later$u "; fi
    [ "$u" != "$id" ] || seen=1
  done
  if { [ -n "$later" ] || [ "$obligated" = 1 ] || [ "$handoff_pending" = 1 ]; } && [ -z "${CHAIN_RECOVERY_PLAN:-}" ]; then
    local recovery_plan recovery_id recovery_flag plan_rc=0 recovery_why=""
    source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
    recovery_plan="$(chain_recovery_plan)" || plan_rc=$?
    [ "$plan_rc" != 1 ] || recovery_why=" $(chain_recovery_blocked_text "$recovery_plan")."
    if [ "$plan_rc" = 0 ]; then
      recovery_id="$(printf '%s\n' "$recovery_plan" | sha256_stdin)"
      recovery_flag="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY"
      if [ -f "$recovery_flag" ] && [ ! -L "$recovery_flag" ] && [ "$(cat "$recovery_flag")" = "$recovery_id" ]; then
        chain_recovery_activate "$recovery_plan" "$recovery_flag" || {
          recovery_guard_publish BLOCKED_UNSAFE APPROVAL_MISMATCH "$recovery_flag" "$WORK_DIR/recovery"
          stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 복구 승인을 적용하지 못했습니다. 자동 원복·자동 replay 없음."
        }
        CHAIN_RECOVERY_ID="$recovery_id"; CHAIN_RECOVERY_PLAN="$recovery_plan"
        [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != after-activate ] || exit 97
        plan_rc=0; chain_recovery_source_permitted "$id" || plan_rc=$?
        if [ "$plan_rc" != 0 ]; then
          chain_recovery_stop_verdict "" "$plan_rc" SOURCE_CHANGED "$(chain_recovery_result_dir)/plan.json"
          stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 복구 승인 뒤 작업 트리가 달라졌습니다."
        fi
        chain_unit_work_started=1
        run_unit "$id"
        return
      fi
      log "사슬 복구 계획 $recovery_id: 현재 소스·index·완료 증거 보존. revalidate unit은 검증이 안 되면 재실행. 계약의 기존 승인과 별개입니다."
      printf '%s\n' "$recovery_plan"
      log "사용자가 위 복구 계획에 동의한 경우에만 $recovery_flag 에 계획 ID 한 줄을 기록하고, 같은 명령으로 재실행하십시오."
    fi
    local recovery_before="없음"
    if [ -f "$unit_dir/before.tree" ] && [ ! -L "$unit_dir/before.tree" ]; then
      local marker
      marker="$(cat "$unit_dir/before.tree")" || marker=""
      if [[ "$marker" =~ ^[a-f0-9]{40,64}$ ]]; then recovery_before="$marker"; fi
    fi
    case "$plan_rc" in
      0) recovery_guard_publish REPLAN_REQUIRED PLAN_APPROVAL_REQUIRED "$unit_dir/done.json";;
      1)
        # A snapshot or git failure leaves no record to name; every other cause names one.
        if jq -e '.reason == "STATE_UNREADABLE" and .evidence == []' <<< "$recovery_plan" >/dev/null; then recovery_guard_publish RETRY_CHECK GIT_EXEC_ERROR
        else recovery_guard_publish BLOCKED_UNSAFE "$(jq -r .reason <<< "$recovery_plan")" "$unit_dir"; fi;;
      *) recovery_guard_publish BLOCKED_UNSAFE RECOVERY_PLAN_UNAVAILABLE "$unit_dir";;
    esac
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id 를 다시 실행해야 하는데 뒤 unit(${later% })의 완료 체크포인트가 있다 — 뒤 unit 은 옛 $id 결과 위에 작성됐고 그 코드가 worktree 에 남아 있어 $id 재실행 결과와 맞는다는 보장이 없다. 보존된 시작 tree: $recovery_before.$recovery_why 자동 원복·자동 replay 없음. 계약이 이미 적용됐다면 --contract-impact --json 에서 승인 가능한 복구 계획을 확인하세요. 계획이 없으면 남은 요청과 체크포인트부터 확인하고, 기존 작업이나 완료 기록을 원복·삭제하지 마세요"
  fi
  mkdir -p "$unit_dir"
  unit_json "$id" > "$unit_dir/unit.json.tmp" && mv "$unit_dir/unit.json.tmp" "$unit_dir/unit.json" || env_error "unit $id: unit.json 기록 실패"
  jq -c --argjson v "$FEATURE_SCOPE_VERSION" '{version:$v, files:.scope.files, new_file_roots:(.scope.new_file_roots // [])}' "$unit_dir/unit.json" > "$unit_dir/scope.json.tmp" \
    && mv "$unit_dir/scope.json.tmp" "$unit_dir/scope.json" || env_error "unit $id: scope.json 기록 실패"
  feature_scope_valid_file "$unit_dir/scope.json" || env_error "unit $id: scope 가 feature-scope 형식(canonical 경로, files/roots 중 하나 이상)에 맞지 않음"
  title="$(jq -r '.title' "$unit_dir/unit.json")"
  # targeted test 는 셸 해석 없는 argv 다(설계 4.9) — NUL 로 끊어 읽는다. 표기(로그·기록·진단)는 argv JSON 이다
  while IFS= read -r -d '' test_arg; do test_argv+=("$test_arg"); done < <(jq -j '.targeted_test.argv[] | ., "\u0000"' "$unit_dir/unit.json")
  [ "${#test_argv[@]}" -gt 0 ] || env_error "unit $id: unit.json 의 targeted_test.argv 를 읽지 못함"
  test_cmd="$(jq -c '.targeted_test.argv' "$unit_dir/unit.json")"; test_timeout="$(jq -r '.targeted_test.timeout_sec // empty' "$unit_dir/unit.json")"
  # 실행 전 검사: unit 진입 때 한 번, 이 unit 의 어떤 워커 호출(native 재실행 pass·새 워커 턴·수정 턴)보다 먼저 한다. argv[0] 경로는 기준선이나 앞 unit 이 만든 것이라(TEST_* 규칙) 지금 판정할 수 있다.
  # 진입 뒤 이 unit 의 워커가 스크립트를 망가뜨려 실행이 실패하는 것은 구현 결과다 — 실행 직전에 다시 보지 않고 기존 FAIL → 수정 턴으로 간다.
  unit_test_command_require "$id" "${test_argv[0]}"; test_argv[0]="$UNIT_TEST_ARGV0"
  if [ -f "$unit_dir/before.tree" ] && git cat-file -e "$(cat "$unit_dir/before.tree")^{tree}" 2>/dev/null; then
    log "unit $id: 이전 시도의 시작 tree 재사용 ($(cat "$unit_dir/before.tree"))"
  else
    snapshot_worktree_tree > "$unit_dir/before.tree.tmp" && mv "$unit_dir/before.tree.tmp" "$unit_dir/before.tree" || env_error "unit $id: 시작 tree 기록 실패"
  fi
  # 앞 unit 들이 확정한 rolling context 를 재구성(완료 체크포인트가 유효한 것만) — 워커·test-fix 프롬프트에 들어간다
  impl_context_write "$id" || env_error "unit $id: implementation-context.json 재구성 실패 — 앞선 unit 의 완료 체크포인트가 유효하지 않음"
  # 이 unit 의 native 워커 요청이 진행 중인가(재실행 pass) — 그 요청의 태그(worker / test-fix-NN). 세션 전제·재개 판정은 1차 실행이 이미 지났고,
  # 지금 작업 트리는 Agent 의 결과를 담고 있으므로 다시 재지 않는다(handoff 의 source tree 대조·'호출 중 중단' 판정이 Agent 의 변경을 오판한다).
  local np_tag=""
  ! native_worker_pending "$id" || np_tag="$(native_worker_pending_tag)"
  if [ -z "$np_tag" ]; then
    local recheck_rc=0
    contract_preflight_unit_recheck "$id" || recheck_rc=$?
    case "$recheck_rc" in
      0) ;;
      1) stop_need_user UNIT_TEST_COMMAND_INVALID "unit $id: 계약 수용 때 판정하지 못한 targeted test 선택을 앞 unit 이 끝난 지금 다시 확인하니 틀렸다 — $CONTRACT_GATE_DETAIL. 워커를 부르지 않았고 수정 한도도 차감하지 않았다(test_retries=${TEST_RETRIES:-0}). 앞 unit 이 만들기로 한 파일·사례를 만들지 않았으면 그 unit 을, 계약의 선택자가 틀렸으면 targeted_test 를 고친다";;
      3) stop_need_user CONTRACT_PREFLIGHT_ERROR "unit $id: 진입 재확인에서 프로젝트 계약 preflight(CONTRACT_PREFLIGHT_CMD)를 끝까지 실행하지 못했다 — $CONTRACT_GATE_DETAIL. 계약은 그대로이고 워커를 부르지 않았다";;
      *) env_error "unit $id: 계약 preflight 진입 재확인 실패(rc $recheck_rc)";;
    esac
  fi
  # 세션 전제는 워커 호출 여부와 무관하게 unit 진입 시 확정한다(이전 체계 산출물의 묵시적 마이그레이션도 여기서 막힌다)
  # 그 뒤에 native 워커의 경계 재평가: 직전 unit 완료 뒤 경계 판단 전에 중단됐으면 그 판단을 여기서 다시 한다(교체할 때만 로그).
  # 순서: 기존 세션 전제(계약 지문·저널↔원장·부모 세션 결속)를 먼저 검증 → 재평가(원장 은퇴·세대 갱신) → 같은 게이트를 다시 거친다(교체했으면 새 세대의 handoff 검증,
  # 아니면 같은 검사의 반복 — 모델 0회). 재평가는 일반 문장으로 부른다: 조건식 안에서 부르면 그 호출 트리 전체에서 set -e 가 꺼진다.
  if [ -z "$np_tag" ]; then
    ensure_feature_worker_session
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      worker_rotation_recovery_boundary "$id"
    else
      worker_rotation_boundary_recheck "$id"
    fi
    ensure_feature_worker_session
  fi
  local cur_tree resume_tag="" fixes=0 fix_i fix_tag
  unit_find_resume_point
  if [ -n "$np_tag" ]; then
    # 같은 호출 지점(같은 태그)으로 돌아가 캡처된 결과를 받는다. run_worker 가 호출 전 상태를 요청에서 복원해 범위·결과 게이트를 원래 기준으로 돌린다.
    # 결과가 아직 없으면 run_worker 가 같은 요청을 다시 제시하고 exit 42 로 나간다(새 요청·새 Agent 없음).
    log "unit $id: native 워커 요청($np_tag) 재실행 pass — 같은 호출 지점에서 결과를 확인한다"
    case "$np_tag" in
      worker)
        RUN_TAG=worker run_worker worker-unit.md "$unit_dir"
        [ "${UNIT_GAP_READY:-0}" = 0 ] || return 0
        [ ! -f "$unit_dir/worker-rerun-owed.json" ] || mv "$unit_dir/worker-rerun-owed.json" "$unit_dir/worker-rerun-owed.used.$(date '+%Y%m%d-%H%M%S').json" || env_error "unit $id: 워커 재실행 의무 해제 실패"
        pending+=("$unit_dir/worker-result.json")
        if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
          # Receiving a native answer does not start a new unit attempt.
          # Keep numbered results and the already allocated repair slots.
          test_retries=$fixes
          for ((fix_i=1; fix_i<=fixes; fix_i++)); do
            fix_tag="test-fix-$(printf '%02d' "$fix_i")"
            if jq -e '.status=="DONE"' "$unit_dir/$fix_tag-result.json" >/dev/null; then
              pending+=("$unit_dir/$fix_tag-result.json")
            fi
          done
        fi;;
      test-fix-[0-9][0-9])
        fixes=$((10#${np_tag#test-fix-}))
        pending+=("$unit_dir/worker-result.json")
        for ((fix_i=1; fix_i<fixes; fix_i++)); do pending+=("$unit_dir/test-fix-$(printf '%02d' "$fix_i")-result.json"); done
        test_retries=$fixes
        RUN_TAG="$np_tag" run_worker worker-unit-fix.md "$unit_dir"
        [ "${UNIT_GAP_READY:-0}" = 0 ] || return 0
        pending+=("$unit_dir/$np_tag-result.json");;
      *) env_error "unit $id: 알 수 없는 native 워커 요청 태그 '$np_tag'";;
    esac
  elif [ -n "$resume_tag" ]; then
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      chain_recovery_validated_context_inputs "$id" "$unit_dir" "$fixes" >/dev/null ||
        chain_recovery_order_uncertain "$id"
    fi
    local baseline_resume violations
    baseline_resume="$(read_worker_baseline_tree)" || env_error "unit $id: worker-baseline.tree 가 유효한 tree 를 가리키지 않음"
    violations="$(feature_scope_violations "$(cat "$unit_dir/before.tree")" "$cur_tree" "$baseline_resume")"
    [ -z "$violations" ] || stop_need_user SCOPE_VIOLATION "unit $id 재개 검사: feature-scope 밖 경로가 바뀜($(printf '%s' "$violations" | paste -sd, -)) — 자동 원복 없음"
    violations="$(SCOPE_MANIFEST_OVERRIDE="$unit_dir/scope.json" feature_scope_violations "$(cat "$unit_dir/before.tree")" "$cur_tree" "$baseline_resume")"
    [ -z "$violations" ] || stop_need_user UNIT_SCOPE_VIOLATION "unit $id 재개 검사: unit scope 밖 경로가 바뀜($(printf '%s' "$violations" | paste -sd, -)) — 자동 원복 없음, 다음 unit 으로 가지 않음"
    pending+=("$unit_dir/worker-result.json")
    for ((fix_i=1; fix_i<=fixes; fix_i++)); do
      fix_tag="test-fix-$(printf '%02d' "$fix_i")"
      if [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || jq -e '.status=="DONE"' "$unit_dir/$fix_tag-result.json" >/dev/null; then
        pending+=("$unit_dir/$fix_tag-result.json")
      fi
    done
    test_retries=$fixes
    log "unit $id: 직전 시도의 유효한 결과($resume_tag)가 현재 tree 와 일치 — 워커 재호출 없이 targeted test 부터 재개 (test_retries=$test_retries)"
  else
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      recovery_rc=0; chain_recovery_before_new_worker "$id" || recovery_rc=$?
      case "$recovery_rc" in
        0) ;;
        3) chain_restart_units=1; return 0;;
        *) chain_recovery_stop_verdict "$id" 1 PRIOR_CHECK_UNSETTLED "$(chain_recovery_result_dir)/results"
           stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 앞 unit의 현재 검사를 확정하지 못해 새 워커를 부르지 않았습니다. $(chain_recovery_verdict_text)";;
      esac
    fi
    write_state worker RUNNING "" "unit $id: worker"
    log "=== unit $id ($title) : Feature Worker 세션 턴 — context facts $(jq '.facts|length' "$IMPL_CONTEXT_FILE")건 — scope $(jq -c '{files:(.files|length), roots:(.new_file_roots|length)}' "$unit_dir/scope.json") ==="
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && chain_recovery_attempt_phase "$id" late.ready &&
        ! chain_recovery_worker_gap_current "$id" && ! chain_recovery_late_dispatch_current "$id"; then
      # Ancestor tests can change the current input even after initial
      # retirement. Re-enter before dispatch so metadata can be restored
      # and the current context checked without starting a worker.
      chain_restart_units=1; return 0
    fi
    local dispatch_tree="" dispatch_inputs=""
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      recovery_rc=0; chain_recovery_source_permitted "$id" || recovery_rc=$?
      if [ "$recovery_rc" = 0 ]; then dispatch_tree="$(snapshot_worktree_tree)" && dispatch_inputs="$(chain_recovery_live_ignored_sha)" || recovery_rc=2; fi
      if [ "$recovery_rc" != 0 ]; then
        chain_recovery_stop_verdict "$id" "$recovery_rc" SOURCE_CHANGED "$(chain_recovery_result_dir)/plan.json" "$(chain_recovery_result_dir)/progress.json"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인한 복구 소스·입력을 호출 전에 확정하지 못했습니다."
      fi
      if chain_recovery_worker_gap_current "$id"; then
        # A numbered turn that produced the approved gap was issued.
        # Resume the same budget without reusing its immutable result slot.
        test_retries=$fixes
      else
        chain_recovery_rebind_unused_before "$id" "$dispatch_tree" || {
          chain_recovery_stop_verdict "$id" 1 ATTEMPT_RECORD_MISMATCH "$unit_dir/before.tree"
          stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 새 호출 시작 tree와 이전 호출 증거를 함께 확인할 수 없습니다."
        }
      fi
    fi
    [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_dispatch_permitted "$id" false '' "$(chain_recovery_result_dir)/plan.json" ||
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $id: 승인된 계획의 워커 호출 한도를 모두 써서 워커를 부르지 않았습니다. $(chain_recovery_verdict_text)"
    CHAIN_DISPATCH_TREE="$dispatch_tree" CHAIN_DISPATCH_INPUTS="$dispatch_inputs" \
      RUN_TAG=worker run_worker worker-unit.md "$unit_dir"
    [ "${UNIT_GAP_READY:-0}" = 0 ] || return 0
    [ -z "${chain_restart_units:-}" ] || return 0
    [ ! -f "$unit_dir/worker-rerun-owed.json" ] || mv "$unit_dir/worker-rerun-owed.json" "$unit_dir/worker-rerun-owed.used.$(date '+%Y%m%d-%H%M%S').json" || env_error "unit $id: 워커 재실행 의무 해제 실패"
    pending+=("$unit_dir/worker-result.json")
  fi
  unit_verify
}
