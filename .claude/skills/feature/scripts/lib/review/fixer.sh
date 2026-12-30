#!/usr/bin/env bash
# 허용 범위 내의 수정자 턴 한 건을 수용한다.

# ---------- native 수정자 요청의 불변 입력 (NATIVE_INPUT_FP) ----------
# 수정자 프롬프트는 리뷰 JSON 을 '경로'로만 가리킨다 — 재실행 pass 의 프롬프트 해시 대조는 그 파일과 계약의 내용 변경을 보지 못한다.
# 그래서 요청 발행 때와 수용 직전에 같은 함수로 지문을 계산해 브리지가 대조한다(다르면 NATIVE_STALE_REQUEST) — 설계 4.10 수정자 항목:
#   · 계약 정본 sha · 원장의 USER_DECISION canonical sha · 이번에 고칠 리뷰 JSON
#   · 자기 disposition 파일의 호출 전 상태(요청 발행 때 비어 있는 그 파일의 sha)와 지금 그 파일의 검증 위반(있으면 사유 — 이번 라운드 issue id·enum·reason 규칙)
# feature-scope.json·worker-baseline.tree·작업 트리는 넣지 않는다 — 호출 뒤의 기존 게이트(SCOPE_MANIFEST_CHANGED·SCOPE_BASELINE_CHANGED·SCOPE_VIOLATION)가 그대로 판정한다.
fixer_native_input_fingerprint() { # review-file dispositions-sha-before dispositions-violation
  {
    printf 'fixer-native-input-v2\0%s\0%s\0' "$2" "$3"
    printf '%s\0' "$(review_contract_docs_json)"
    _fingerprint_files "$1"
  } | sha256_stdin
}

review_prepare_fixer() {
  local feature_contract_block
  # ---------- 수정 단계: 수정자가 FIX_CODE 이슈만 반영 ----------
  # 리뷰와 다른 세션을 이어간다 — 실행 비용은 캐시로 줄이되 승인 독립성은 유지
  # 사용자 리뷰 결정으로 이어진 attempt 의 첫 수정은 FIX 로 확정된 이슈만 담은 입력을 받는다(DISPUTE 이슈는 고치지 않는다)
  fixer_review="$prev_review"
  [ "$rr_linked" = 0 ] || [ "$round" != 1 ] || fixer_review="$(jq -r '.fixer_review' "$ATTEMPT_DIR/$REVIEW_RESOLUTION_LINK")"
  echo "--- 수정자가 FIX_CODE 이슈($(basename "$fixer_review"))를 수정합니다 ---"
  fix_result="$ATTEMPT_DIR/fixer-round-$tag.raw"
  # 수정자 판정(설계 4.7): 수정자는 러너가 만든 라운드별 파일에 쓰고, 러너가 검증해 원장에 DISPOSITION 으로 붙인다(원장에 직접 쓰지 않는다)
  fixer_dispositions="$ATTEMPT_DIR/fixer-dispositions-round-$tag.jsonl"
  # 소유권 기준선은 시작 시 읽은 BASELINE_TREE 를 쓴다(호출 후 파일을 다시 읽지 않는다). 파일 자체가 바뀌었는지도 본다.
  # 수정 뒤 검사 계획(scripts/check-plan.sh — 워커의 check-plan.json 과 따로 attempt 디렉터리에 쓴다). native 재실행 pass 는 요청 발행 때의 블록을 그대로 쓴다(프롬프트 해시 동일)
  fixer_check_plan=""
  if native_resume_active FIXER "impl-fix-a$attempt_tag-round-$tag"; then
    fixer_check_plan="$(native_pre_get fixer_check_plan 2>/dev/null)" || fixer_check_plan=""
  elif check_plan_enabled || risk_verify_configured; then
    check_plan_prepare "$ATTEMPT_DIR/check-plan.fixer.json" "" "" with-risk || { echo "[FAIL] 수정자 검사 계획을 만들 수 없다 — $CHECK_PLAN_ERROR" >&2; exit 1; }
    if [ "$CHECK_PLAN_STATUS" = enabled ]; then
      fixer_check_plan="$(check_plan_prompt_block "$ATTEMPT_DIR/check-plan.fixer.json" full)" || { echo "[FAIL] 수정자 검사 계획 블록 구성 실패" >&2; exit 1; }
    fi
  fi
  feature_contract_block="$(contract_feature_payload fixer)" || { echo "[FAIL] [FEATURE CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE)" >&2; exit 1; }
  fixer_prompt="$(REVIEW_FILE="$fixer_review" WORK_DIR="$WORK_DIR" TEST_CMD="$TEST_CMD" ROUND="$round" BASELINE_TREE="$BASELINE_TREE" CONVENTIONS_FILE="$CONVENTIONS_REF" CHECK_PLAN="$fixer_check_plan" \
      DISPOSITIONS_FILE="$fixer_dispositions" FEATURE_CONTRACT="[FEATURE CONTRACT]
$feature_contract_block
[/FEATURE CONTRACT]" \
      render_prompt "$SKILL_DIR/prompts/fixer.md" '${FEATURE_CONTRACT} ${REVIEW_FILE} ${WORK_DIR} ${TEST_CMD} ${ROUND} ${BASELINE_TREE} ${CONVENTIONS_FILE} ${CHECK_PLAN} ${DISPOSITIONS_FILE}')"
}

review_bind_fixer() {
  # 호출 전 지문(작업 트리 범위 + 정본 + 원장). rc≠0 이어도 허용 범위 안 변경이 있으면 같은 수정자를 다시 부르지 않는다.
  # 호출 전 상태. native Agent 재실행 pass 에서는 Agent 가 이미 코드를 고친 뒤이므로 다시 재지 않고 요청 발행 때 저장한 값을 쓴다 — 아래 index·manifest·기준선·지문 게이트의 기준이 그대로다.
  if native_resume_active FIXER "impl-fix-a$attempt_tag-round-$tag"; then
    index_before="$(native_pre_get index_before)" && scope_hash_before="$(native_pre_get scope_hash_before)" \
      && baseline_file_before="$(native_pre_get baseline_file_before)" && fix_fp_before="$(native_pre_get fix_fp_before)" \
      && dispositions_sha_before="$(native_pre_get dispositions_sha_before)" && fixer_guard_before="$(native_pre_get contract_guard_before)" \
      || { echo "[FAIL] 수정자 native 요청에 호출 전 상태가 없음: $(native_request_file)" >&2; exit 1; }
  else
    # 이번 라운드 판정 파일은 빈 파일로 시작한다(앞선 실행이 남긴 내용은 이번 호출의 것이 아니다 — 원장에 붙지 않은 판정은 다시 받는다)
    : > "$fixer_dispositions" && : > "${fixer_dispositions%.jsonl}.accepted.jsonl" || { echo "[FAIL] 수정자 disposition 파일 준비 실패: $fixer_dispositions" >&2; exit 1; }
    index_before=$(compute_index_fingerprint) || { echo "[FAIL] 수정자 호출 전 git index 지문 계산 실패" >&2; exit 1; }
    scope_hash_before=$(feature_scope_hash)
    baseline_file_before=""; [ -f "$WORK_DIR/worker-baseline.tree" ] && baseline_file_before="$(cat "$WORK_DIR/worker-baseline.tree")"
    fix_fp_before="$(compute_fixer_resume_fingerprint)" || { echo "[FAIL] 수정자 호출 전 지문 계산 실패" >&2; exit 1; }
    dispositions_sha_before="$(sha256_stdin < "$fixer_dispositions")" || { echo "[FAIL] 수정자 호출 전 disposition 파일 해시 계산 실패" >&2; exit 1; }
    fixer_guard_before="$(contract_guard_snapshot)"
    native_pre_begin FIXER && native_pre_put index_before "$index_before" \
      && native_pre_put scope_hash_before "$scope_hash_before" && native_pre_put baseline_file_before "$baseline_file_before" \
      && native_pre_put fix_fp_before "$fix_fp_before" && native_pre_put dispositions_sha_before "$dispositions_sha_before" \
      && native_pre_put contract_guard_before "$fixer_guard_before" && native_pre_put fixer_check_plan "$fixer_check_plan" || { echo "[FAIL] 수정자 호출 전 상태 기록 실패" >&2; exit 1; }
  fi
  # native: 요청 발행 때와 수용 직전(재실행 pass)에 불변 입력 지문을 같은 함수로 계산한다 — Agent 가 도는 동안 계약·리뷰 JSON 이 바뀌었거나
  # disposition 파일이 검증을 통과하지 못하면 브리지가 NATIVE_STALE_REQUEST 로 불수용한다. 다른 backend 는 이 값을 쓰지 않는다.
  NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""
  if [ "$(role_backend FIXER)" = claude_native ]; then
    NATIVE_INPUT_FP_DETAIL="$(fixer_dispositions_violation "$fixer_dispositions" "$fixer_review" "$round" "$ATTEMPT_DIR/.fixer-dispositions-check/records.jsonl")" || { echo "[FAIL] 수정자 disposition 파일 검사 실패" >&2; exit 1; }
    NATIVE_INPUT_FP="$(fixer_native_input_fingerprint "$fixer_review" "$dispositions_sha_before" "$NATIVE_INPUT_FP_DETAIL")" \
      || { echo "[FAIL] 수정자 native 요청의 입력 지문 계산 실패" >&2; exit 1; }
  fi
}

review_invoke_fixer() {
  local fixer_marker
  set +e
  # 수정자 CLI 는 FIXER_MODEL 로 라우팅(codex 는 --sandbox workspace-write, claude 는 acceptEdits + Bash 허용).
  run_edit_role FIXER "fixer-a$attempt_tag" "impl-fix-a$attempt_tag-round-$tag" "$fix_result" "$fixer_prompt" "$PROJECT_CONVENTIONS" "" "" --allowedTools "Bash"
  fixer_rc=$?
  set -e
  NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""
  # codex resume marker 는 "호출이 스레드에 도달했는지 모른다"를 막는 장치다 — CLI 가 반환된 지금은 해소됐다(워커와 같은 편집 역할 의미).
  # 결과 판정은 아래 index·manifest·기준선·write-set·지문 게이트가 하고, 게이트 중단 뒤의 재실행은 같은 스레드의 '의도된 새 턴'이다.
  # (호출 도중 프로세스가 죽으면 marker 가 남아 codex_session_begin 이 모델 0회로 멈춘다 — 그 계약은 그대로다. 리뷰어(읽기 전용) marker 는 건드리지 않는다.)
  # 지우는 것은 '이번 호출이 쓴' marker 뿐이다(워커와 같은 규칙): 이전 호출의 marker 때문에 CLI 를 부르지 않고 거부된 호출(SESSION_RESUME_UNCERTAIN)이나
  # 이벤트 thread id 가 원장과 달라 불수용된 resume 에서는 남긴다 — 지우면 확인 전에 다음 재실행이 같은 스레드에 프롬프트를 보낸다.
  # marker 는 codex exec(legacy_exec) 어댑터의 장치다 — Codex App Server backend 는 호출 기록의 상태로 판정하므로(scripts/codex-app-server.sh) 이 구간을 타지 않는다.
  if [ "$(role_backend FIXER)" = codex_cli ]; then
    fixer_marker="$(codex_resume_marker "fixer-a$attempt_tag")"
    if [ -f "$fixer_marker" ] && [ -n "${RUN_EDIT_ROLE_INVOCATION_ID:-}" ] \
      && [ "$(jq -r '.invocation_id // ""' "$fixer_marker" 2>/dev/null)" = "$RUN_EDIT_ROLE_INVOCATION_ID" ]; then
      if codex_session_check_resumed "fixer-a$attempt_tag" "$fix_result.events.jsonl"; then
        rm -f "$fixer_marker"
      else
        # 이번 호출의 thread id 불일치(복수 포함): marker 에 사유를 남긴다 — 아래 게이트를 지난 뒤 CLI 판정 앞에서 멈추고(fixer_session_stop_if_unaccepted),
        # 그 전에 다른 게이트로 멈추거나 러너가 죽어도 재실행의 재개 판정이 같은 표시를 본다.
        fixer_marker_mark_unaccepted "$fixer_marker" SESSION_THREAD_MISMATCH || { echo "[FAIL] 수정자 resume marker 불수용 표시 기록 실패: $fixer_marker" >&2; exit 1; }
      fi
    fi
  fi
}

review_check_fixer_scope() {
  local baseline_changed baseline_file_after index_after fixer_after_tree violations
  # 기준선 변경은 다른 사후 조건보다 먼저 '기록'만 한다 — index·manifest 검사가 앞서 종료해도 재실행 가드는 남아야 한다
  baseline_changed=0
  baseline_file_after=""; [ -f "$WORK_DIR/worker-baseline.tree" ] && baseline_file_after="$(cat "$WORK_DIR/worker-baseline.tree")"
  if [ "$baseline_file_after" != "$baseline_file_before" ]; then
    record_baseline_guard "$baseline_file_before" "$baseline_file_after" fixer || { echo "[FAIL] worker-baseline 가드 기록 실패" >&2; exit 1; }
    baseline_changed=1
  fi
  # 사후 조건을 CLI 성공 여부·세션 확정·사용량 기록보다 먼저 본다 — 수정자는 작업 트리만 바꿀 수 있고,
  # index 가 바뀌었으면 사용자 staged 상태를 건드린 것이므로 실패한 실행이라도 복구하지 않고 그 사실부터 보고한다
  index_after=$(compute_index_fingerprint) || { echo "[FAIL] 수정자 호출 후 git index 지문 계산 실패" >&2; exit 1; }
  if [ "$index_after" != "$index_before" ]; then
    echo "[FAIL] 수정자가 git index 를 변경함(git add/reset/stash/restore --staged 등). 자동 복구하지 않고 중단 — git status 로 확인 후 재실행." >&2
    exit 1
  fi
  # G3: 수정자는 계약 정본도 원장도 쓸 수 없다 — 판정은 disposition 파일로만 남긴다(원장 append 는 아래에서 러너가 한다)
  contract_guard_stop "수정자 attempt $attempt round $round" "$fixer_guard_before"
  # manifest 불변 검사: 수정자가 원본·lock 을 고쳐 범위를 넓히면 write-set 검사가 무력화된다 — CLI 성공 여부보다 먼저 본다
  if [ "$(feature_scope_hash)" != "$scope_hash_before" ]; then
    echo "[STOP] 수정자 호출 중 feature-scope.json 또는 lock 이 바뀜 — 자동 복구하지 않음. 원본·lock 확인 후 재실행." >&2
    stop_with 2 SCOPE_MANIFEST_CHANGED --arg review "$prev_review" --arg step "fixer round $round"
  fi
  # 기준선 불변 검사: 수정자가 worker-baseline.tree 를 바꾸면 roots 아래 기존 파일 보호가 풀린다 — 자동 복구 없이 중단 (가드는 위에서 이미 기록)
  if [ "$baseline_changed" -eq 1 ]; then
    echo "[STOP] 수정자 호출 중 worker-baseline.tree 가 바뀜(전: ${baseline_file_before:-없음} / 후: ${baseline_file_after:-없음}) — 자동 복구하지 않음. 원래 값으로 되돌리고 수정자 변경을 확인한 뒤 재실행." >&2
    stop_with 2 SCOPE_BASELINE_CHANGED --arg before "$baseline_file_before" --arg after "$baseline_file_after" --arg review "$prev_review" --arg step "fixer round $round"
  fi
  # write-set 검사: 수정자 호출 전후 tree 사이 변경이 범위를 벗어나면 자동 원복 없이 보존하고 중단 (성공·실패 무관)
  if feature_scope_valid; then
    fixer_after_tree=$(snapshot_worktree_tree) || { echo "[FAIL] 수정자 호출 후 tree 스냅샷 실패" >&2; exit 1; }
    printf '%s\n' "$fixer_after_tree" > "$ATTEMPT_DIR/fixer-after-round-$tag.tree"
    violations="$(feature_scope_violations "$prev_tree" "$fixer_after_tree" "$BASELINE_TREE")"
    if [ -n "$violations" ]; then
      echo "[STOP] 수정자 호출 중 feature-scope.json 범위 밖 경로가 바뀜 — 자동 원복하지 않음(다른 세션 변경일 수 있음). 확인 후 재실행:" >&2
      printf '  %s\n' $violations >&2
      stop_with 2 SCOPE_VIOLATION --arg files "$(printf '%s' "$violations" | paste -sd, -)" --arg review "$prev_review" --arg step "fixer round $round"
    fi
  fi
  # 리뷰 결정 기록 변조(run_edit_role 이 가드만 기록)는 위 게이트를 다 지난 뒤, 세션 수용·CLI 판정 전에 멈춘다
  review_resolution_stop_if_tampered "수정자 attempt $attempt round $round"
}

review_check_fixer_result() {
  local fix_fp_after
  # ---------- CLI 판정 (위 index → manifest → 기준선 → write-set 게이트를 모두 지난 뒤에만) ----------
  # 세션 불수용(thread id 불일치)은 CLI 종료 코드 불일치보다 먼저 본다 — 범위 안 변경이 있어도 아래의 FORWARD_TO_REVIEWER·세션 수용으로 넘어가지 않는다.
  fixer_session_stop_if_unaccepted "fixer-a$attempt_tag" "attempt $attempt round $round"
  # 완료 여부 불명(Codex App Server 호출 기록 UNKNOWN 등)도 같은 자리에서 가린다 — '끝났지만 종료 코드만 비정상'(아래 CLI_EXIT_STATUS_MISMATCH)과 다르다.
  # 범위 안 변경이 있어도 리뷰어 전달·세션 수용·anomaly 기록 없이 멈추고, 체크포인트(FIXER_PENDING)와 변경은 그대로 둔다. turn 이 끝난 것이 확인된 실패(TURN_FAILED/REJECTED)는 아래 경로 그대로다.
  codex_app_stop_if_uncertain "fixer-a$attempt_tag" "attempt $attempt round $round" || exit 1
  if [ "$fixer_rc" -ne 0 ]; then
    fix_fp_after="$(compute_fixer_resume_fingerprint)" || { echo "[FAIL] 수정자 호출 후 지문 계산 실패" >&2; exit 1; }
    if [ "$fix_fp_after" = "$fix_fp_before" ]; then
      # 코드·계약 변경 없음 → 기존 실패. 같은 수정자 재실행은 안전하다(체크포인트 FIXER_PENDING 그대로).
      echo "[FAIL] 수정자 실행 실패 (모델 '$FIXER_MODEL' 확인). 재실행 시 attempt $attempt round $round / FIXER_PENDING 부터 재개" >&2; exit 1
    fi
    # 허용 범위 안 변경 있음 → '수정자 성공' 으로 간주하는 것이 아니다. 같은 수정을 반복하지 않고 다음 리뷰어가 partial/incomplete fix 를 독립 판정한다.
    echo "[WARN] CLI_EXIT_STATUS_MISMATCH: FIXER $(role_cli FIXER) exited $fixer_rc, but current invocation changed the working tree within scope; forwarding to the reviewer instead of replaying the fixer"
    record_cli_anomaly FIXER "$(role_cli FIXER)" "impl-fix-a$attempt_tag-round-$tag" "$fixer_rc" FORWARD_TO_REVIEWER "$fix_result"
  fi
}

review_accept_fixer() {
  local fixer_records
  # index·manifest·기준선·write-set 게이트와 CLI 판정을 지나 이 수정 결과가 다음 리뷰로 넘어가는 시점 — 수정자 세션도 attempt 단위로 수용한다.
  role_session_accept FIXER "fixer-a$attempt_tag" "impl-fix-a$attempt_tag-round-$tag" \
    || { echo "[FAIL] 수정자 세션 확정 실패" >&2; exit 1; }
  # 수정자 판정 파일 검증(줄마다 이번 리뷰의 issue id 하나·id 당 최대 하나·ACCEPT|REJECT|DEFER·reason) → 원장에 DISPOSITION(role FIXER, stage review, attempt, round)으로 append.
  # G3 비교 뒤다. 다음 리뷰어에게는 이 attempt·라운드의 파일만 넘긴다(이전 attempt 의 같은 id REJECT 와 섞이지 않게).
  fixer_records="$ATTEMPT_DIR/fixer-dispositions-round-$tag.accepted.jsonl"
  fixer_dispositions_commit "$round" "$fixer_review" || exit 1
  echo "--- 수정자 판정 ($fixer_dispositions → 원장 $(wc -l < "$fixer_records" | tr -d ' ')건) ---"
  sed 's/^/  /' "$fixer_dispositions"
}

review_fixer_turn() {
  local fixer_review fix_result fixer_dispositions fixer_check_plan fixer_prompt fixer_rc
  local index_before scope_hash_before baseline_file_before fix_fp_before dispositions_sha_before fixer_guard_before
  review_prepare_fixer
  review_bind_fixer
  review_invoke_fixer
  review_check_fixer_scope
  review_check_fixer_result
  review_accept_fixer
}
