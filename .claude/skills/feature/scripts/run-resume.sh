#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/run-resume.sh
# 재개 지점 결정, 사용자 수용 뒤 최종 검사, 구현 리뷰 사용자 결정
# feature-run.sh 가 source 한다(최상위 흐름을 그 자리에서 실행한다). 직접 실행하지 않는다.
# =============================================================

# ---------- 재개 지점 결정: state 힌트 + 산출물 교차 확인 ----------
TEST_RETRIES=0; STALE_COUNT=0; FAST_CHECK_RETRIES=0; STAGE=design; RUN_STATE_LOADED=1
if [ -f "$STATE" ]; then
  TEST_RETRIES="$(jq -r '.test_retries // 0' "$STATE")"
  FAST_CHECK_RETRIES="$(jq -r '.fast_check_retries // 0' "$STATE")"   # 필드 없는 옛 run-state = 0
  STALE_COUNT="$(jq -r '.stale_count // 0' "$STATE")"
  hinted="$(jq -r '.stage' "$STATE")"
  hinted_status="$(jq -r '.status' "$STATE")"
  # 이미 DONE: 워커·리뷰어·테스트·검사 명령을 다시 부르지 않는다. 사후 분석 보고서가 없을 때만(이 기능 이전의 DONE, 생성 실패) 기존 기록에서 다시 만든다(모델 호출 0회).
  # 승인 지문이 현재 worktree 와 다르면 경고만 한다(run-state·종료 코드 불변). --reapprove 는 사전 판정·기록 뒤 stage 힌트를 review 로 바꾼다 —
  # done 힌트를 따르면 done stage 가 리뷰 없이 DONE 을 다시 기록한다.
  if [ "$hinted_status" = DONE ]; then
    [ -z "$REVIEW_RESOLUTION_INPUT" ] || { echo "[FAIL] --review-resolution: 이 피처는 이미 DONE 이다 — 대기 중인 리뷰 결정이 없다(아무것도 바꾸지 않았다)" >&2; exit 1; }
    if [ "$REAPPROVE" = 0 ]; then
      log "이미 DONE 상태. --new 로 새 피처를 시작하라."; done_approval_fingerprint_warn; report_terminal_usage; skill_reference_hint DONE ""; feature_result_block 0 DONE "" "이미 DONE"; exit 0
    fi
    reapprove_start; hinted=review
  elif [ "$hinted_status" = USER_ACCEPTED_UNAPPROVED ]; then
    # 사용자 수용으로 끝난 피처: 리뷰·수정·검사·모델을 다시 부르지 않는다. 리뷰 결정·재승인·새 리뷰 시도로 잇지 않는다(상태 불변).
    if [ -n "$REVIEW_RESOLUTION_INPUT" ] || [ "$REAPPROVE" = 1 ] || [ "$NEW_REVIEW_ATTEMPT" = 1 ]; then
      echo "[FAIL] 이 피처는 사용자 수용(USER_ACCEPTED_UNAPPROVED — 리뷰 미승인)으로 끝났다 — 리뷰 결정·재승인·새 리뷰 시도로 잇지 않는다(아무것도 바꾸지 않았다). 원본 반영은 --apply-unapproved --plan 으로 계획부터, 처음부터 다시 하려면 --new" >&2
      exit 1
    fi
    if ua_why="$(user_acceptance_current)"; then
      log "사용자 수용으로 끝난 피처(DONE 아님) — $(user_acceptance_summary). 모델·검사 재실행 없음. 원본 반영: feature-run.sh --feature ${FEATURE_ID:-<id>} --apply-unapproved --plan"
    else
      log "[WARN] 사용자 수용 기록이 지금 상태와 맞지 않는다: $ua_why — 이 상태로는 --apply-unapproved 가 거부된다. run-state 는 그대로(모델 0회)"
    fi
    report_terminal_usage
    skill_reference_hint USER_ACCEPTED_UNAPPROVED ""; feature_result_block 0 USER_ACCEPTED_UNAPPROVED "" ""; exit 0
  elif [ "$REAPPROVE" = 1 ]; then
    reapprove_not_done_warn "$hinted_status"
  fi
  # doc-gap 힌트인데 체크포인트가 더 이상 pending 이 아니면(RESOLVED 직후 죽음) worker 부터 — 완료 unit 은 건너뛰고 review 로 간다
  case "$hinted" in preflight|"") STAGE=design;; doc-gap) STAGE=worker;; *) STAGE="$hinted";; esac
elif [ "$REAPPROVE" = 1 ]; then
  reapprove_not_done_warn 없음
fi
# 활성 기준선 가드는 stage 와 관계없이 파이프라인 전체를 막는다 — 특히 verify 단계의 worker-fix 가 기준선을 바꿔 멈춘 뒤
# verify 로 재진입하는 경로: exact files 범위에서는 범위 밖 변경·기준선 변경이 승인 지문에 안 잡혀 리뷰 루프·run_worker 를 거치지 않고
# 테스트만 통과하면 DONE 이 된다. run_worker 안의 검사는 이 전역 검사 뒤 다른 세션이 기준선을 바꾸는 경우를 호출 직전에 다시 막는다.
require_baseline_guard_resolved \
  || stop_need_user SCOPE_BASELINE_CHANGED "worker-baseline.tree 가 직전 중단 시점의 기대값($(jq -r .expected "$BASELINE_GUARD"))으로 복구되지 않음 — 되돌린 뒤 재실행. 자동 복구 없음 (stage $STAGE 재개 전 전역 검사)"
# 직전 워커 호출의 완료 여부가 불확실(결과 JSON 없음/깨짐 + 작업 트리 변경 + rc≠0)한 채 멈췄으면, 사용자가 작업 트리를 호출 전 tree 로
# 되돌리기 전에는 stage 와 무관하게 모델·테스트 호출 0회로 다시 멈춘다 — 같은 편집을 정상 반영된 작업 위에 반복하지 않는다.
worker_outcome_rc=0; require_worker_outcome_guard_resolved || worker_outcome_rc=$?
[ "$worker_outcome_rc" = 0 ] || [ -z "$CHAIN_RECOVERY_PLAN" ] || chain_recovery_stop_verdict "" 1 WORKER_OUTCOME_UNCERTAIN "$WORKER_OUTCOME_GUARD"
[ "$worker_outcome_rc" = 0 ] \
  || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 워커 호출($(jq -r '.label' "$WORKER_OUTCOME_GUARD"))이 작업 트리를 바꿨지만 유효한 결과 JSON 없이 exit $(jq -r '.raw_exit_code' "$WORKER_OUTCOME_GUARD") 로 끝났고, 작업 트리가 호출 전 tree($(jq -r '.expected' "$WORKER_OUTCOME_GUARD"))로 복구되지 않음 — 변경 내용을 확인한 뒤 ① 호출 전 tree 로 명시적으로 되돌리고 재실행(워커 재호출) 하거나 ② 변경을 유지하려면 사용자가 직접 정리. 자동 원복·자동 재호출 없음 (stage $STAGE 재개 전 전역 검사)"
# ---------- 사용자 수용(ACCEPT_CURRENT) 뒤 최종 검사 — 모델 호출 0회, 수정 턴 없음 ----------
# 정상 verify 와 같은 명령·한도(RISK_VERIFY_CMD → TEST_CMD+LINT_CMD, VERIFY_TIMEOUT_SEC)로 에스컬레이션 당시 코드를 검사한다. 위반·실패·시간 초과·불명 종료는
# 워커·수정자·리뷰어를 부르지 않고 멈춘다(재실행하면 검사부터 다시). 통과하면 tree 에 묶인 user-acceptance.json 을 쓰고 USER_ACCEPTED_UNAPPROVED(DONE 아님)로 끝낸다.
# unit 정적 검사·targeted test 는 다시 돌리지 않는다(기록에 NOT_RERUN 으로 남긴다). approved.fingerprint·리뷰 체크포인트는 쓰지 않는다.
user_acceptance_run() {
  local drift tree_before tree_after rv_rc risk ua_log ua_limit ua_detail ua_status ua_digest="" ua_owned=false ua_attr ua_lines line
  drift="$(review_escalation_drift | paste -sd, -)"
  [ -z "$drift" ] || stop_need_user USER_ACCEPTANCE_STALE "사용자가 에스컬레이션 $(review_escalation_field '.escalation_id') 에 ACCEPT_CURRENT 로 답한 뒤 전제가 바뀌었다: $drift — 수용한 코드·계약이 아니다. 바뀐 것을 되돌리고 재실행하거나, 처음부터 다시 하려면 --new. 수용을 다른 코드로 옮기지 않는다(모델 0회)"
  tree_before="$(snapshot_worktree_tree)" || env_error "사용자 수용 검사 전 작업 트리 스냅샷 실패"
  STAGE=verify
  write_state verify RUNNING "" "사용자 수용(ACCEPT_CURRENT) 최종 검사 — 모델 0회, 수정 턴 없음"
  rv_rc=0; risk_verify_run "user-acceptance ($(review_escalation_field '.escalation_id'))" || rv_rc=$?
  case "$rv_rc" in
    0) risk=PASS;;
    10) risk=SKIPPED;;
    20|30|40) stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 뒤 위험도별 추가 검증(${RISK_VERIFY_CMD:-})이 통과하지 않았다(rc $rv_rc, $CHECK_KIND: $CHECK_DETAIL) — 수용 경로는 수정 턴을 만들지 않는다(워커·수정자·리뷰어 0회). TEST_CMD 는 실행하지 않았다. 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 원인을 해소하고 재실행하면 검사부터 다시 돈다. 코드를 고치면 수용한 코드가 아니게 된다(USER_ACCEPTANCE_STALE)";;
    *) env_error "위험도별 추가 검증 헬퍼 실패(rc $rv_rc) — 검사 결과를 알 수 없으므로 수용을 확정하지 않는다";;
  esac
  ua_log="$WORK_DIR/reviews/acceptance-verify-$(date '+%Y%m%d-%H%M%S').log"; [ ! -e "$ua_log" ] || ua_log="${ua_log%.log}-$$.log"
  ua_limit="${VERIFY_TIMEOUT_SEC:-3600}"
  ua_status="${ua_log%.log}.status"
  : > "$ua_status" || env_error "사용자 수용 검사 명령별 종료 코드 기록 파일 생성 실패: $ua_status"
  baseline_notice_write || env_error "기준선 고지($BASELINE_NOTICE) 기록 실패"
  log "$(baseline_notice_line)"
  if jq -e '.applicable' "$BASELINE_NOTICE" >/dev/null; then
    mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 작업 디렉터리 생성 실패"
    ua_digest="$(baseline_ignored_digest)" || ua_digest=""
  fi
  log "사용자 수용 최종 검사: $TEST_CMD → $LINT_CMD (합산 제한 ${ua_limit}s, 로그 $ua_log)"
  set +e
  bounded_group_run user-acceptance-verify "$ua_limit" 10 "${ua_log%.log}.timeout" "$ua_log" "$PWD" \
    env "${BASELINE_ENV_UNSET_ARGS[@]}" bash -c 'trap : TERM; echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"; [ "$rc" = 0 ] || exit "$rc"
      echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; rc=$?; echo "exit lint $rc" >> "$3"; exit "$rc"' verify "$TEST_CMD" "$LINT_CMD" "$ua_status"
  set -e
  test_outcome_classify
  tree_after="$(snapshot_worktree_tree)" || env_error "사용자 수용 검사 뒤 작업 트리 스냅샷 실패"
  ua_detail="로그 $ua_log, 결과 $TEST_OUTCOME(exit $BOUNDED_EXIT_CODE${TEST_OUTCOME_CAUSE:+, 원인 $TEST_OUTCOME_CAUSE}), 한도 ${ua_limit}s"
  [ "$tree_after" = "$tree_before" ] || stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 최종 검사가 작업 트리를 바꿨다(${tree_before:0:12} → ${tree_after:0:12}) — 검사한 코드와 수용한 코드가 같다고 할 수 없다. 변경은 되돌리지 않았다. 원인(자동 포맷·생성 파일)을 확인하고 정리한 뒤 재실행. $ua_detail"
  if [ "$TEST_OUTCOME" = FAIL ]; then
    ! baseline_role_trees_reach "$tree_before" || ua_owned=true
    ua_attr="$(baseline_attribution "$ua_status" "$ua_owned" "$ua_digest")" || env_error "사용자 수용 검사 실패의 기준선 귀속 계산 실패"
    ua_lines="$(jq -r '.[].line' <<< "$ua_attr")"
    while IFS= read -r line; do log "$line"; done <<< "$ua_lines"
    ua_detail="$ua_detail. 명령별 귀속(진단 — 결과를 바꾸지 않는다): $(paste -sd' ' - <<< "$ua_lines")"
  fi
  [ "$TEST_OUTCOME" = PASS ] || stop_need_user USER_ACCEPTANCE_VERIFY_FAILED "사용자 수용 뒤 최종 검사(TEST_CMD+LINT_CMD)가 통과하지 않았다 — $ua_detail. 수용 경로는 수정 턴을 만들지 않는다(워커·수정자·리뷰어 0회). 환경 원인이면 해소하고 재실행(검사부터 다시). 코드를 고쳐야 하면 수용 대신 FIX 경로가 필요하다 — 이 피처를 처음부터 다시 하거나(--new) 사용자에게 결정을 받는다"
  jq -n --argjson v "$USER_ACCEPTANCE_VERSION" --slurpfile e "$REVIEW_ESCALATION" --arg tree "$tree_after" --arg risk "$risk" \
     --arg tl "$TEST_OUTCOME" --argjson rc "$BOUNDED_EXIT_CODE" --arg log "$ua_log" --arg test_cmd "$TEST_CMD" --arg lint_cmd "$LINT_CMD" --arg now "$(date '+%FT%T%z')" \
    '$e[0] as $e | {version:$v, feature_id:$e.feature_id, escalation_id:$e.escalation_id, reason:$e.reason, attempt:$e.attempt, round:$e.round,
      review:$e.review, review_sha256:$e.review_sha256, resolution_sha256:$e.resolution.resolution_sha256, resolution_seq:$e.resolution.seq,
      review_status:"NOT_APPROVED", user_acceptance:"ACCEPT_CURRENT", unresolved_issues:$e.issues, tree:$tree, snapshot:$e.snapshot,
      verification:{status:"PASS", risk_verify:$risk, test_lint:{status:$tl, exit_code:$rc, log:$log, test_cmd:$test_cmd, lint_cmd:$lint_cmd},
        unit_checks:"NOT_RERUN", targeted_tests:"NOT_RERUN"},
      apply_status:"NOT_APPLIED", recorded_at:$now}' > "$USER_ACCEPTANCE.tmp" && mv "$USER_ACCEPTANCE.tmp" "$USER_ACCEPTANCE" \
    || env_error "사용자 수용 기록($USER_ACCEPTANCE) 저장 실패 — 수용을 확정하지 않는다"
  STAGE=done
  write_state done USER_ACCEPTED_UNAPPROVED "" "$(user_acceptance_summary). DONE 아님 — 리뷰 승인 없이 사용자가 지금 코드를 수용했다. 원본 반영은 사용자 지시 뒤 feature-run.sh --feature ${FEATURE_ID:-<id>} --apply-unapproved --plan 부터. 커밋은 사용자 지시 시에만"
  log "USER_ACCEPTED_UNAPPROVED — $(user_acceptance_summary)"
  report_terminal_usage
  skill_reference_hint USER_ACCEPTED_UNAPPROVED ""
  feature_result_block 0 USER_ACCEPTED_UNAPPROVED "" "$ua_detail"
  exit 0
}
# ---------- 구현 리뷰 사용자 결정 (scripts/lib/state/review-resolution.sh) — 합의·unit 계약 판정보다 먼저, 모델 호출 0회 ----------
# 리뷰 결정은 계약 결정이 아니다. 대기 중에 계약 입력이 바뀌었으면 아래의 합의·영향 확정 판정이 아니라 이 게이트가 먼저 이유와 선택지를 알린다.
require_review_resolution_guard_resolved \
  || stop_need_user REVIEW_RESOLUTION_TAMPERED "편집 역할($(jq -r '.actor' "$REVIEW_RESOLUTION_GUARD")) 호출 중 리뷰 결정 기록($REVIEW_ESCALATION · $REVIEW_RESOLUTIONS · reviews/impl-attempt-*/review-resolution-*.json)이 바뀌었다 — 편집 역할은 사용자 결정 기록을 쓸 수 없다. 그 파일들을 호출 전 상태로 되돌린 뒤 재실행(되돌리기 전에는 모델 0회로 같은 사유). 자동 복구 없음"
[ "$(review_escalation_step)" != CORRUPT ] || stop_need_user REVIEW_ESCALATION_CORRUPT "$(review_escalation_corrupt_detail)"
if [ -n "$REVIEW_RESOLUTION_INPUT" ]; then
  review_resolution_accept "$REVIEW_RESOLUTION_INPUT" \
    || stop_need_user REVIEW_RESOLUTION_INVALID "리뷰 결정 입력($REVIEW_RESOLUTION_INPUT)을 수용하지 않았다: $(printf '%s' "$REVIEW_RESOLUTION_ERRORS" | paste -sd';' -). 대기 기록·원장·체크포인트는 그대로다(모델 0회). 입력을 고쳐 다시 넘긴다.$( [ ! -f "$REVIEW_ESCALATION" ] || printf ' 현재 상태: %s' "$(review_escalation_step)")"
  case "$REVIEW_RESOLUTION_OUTCOME" in
    STOP) stop_need_user REVIEW_ESCALATION "사용자가 STOP(보류)으로 답했다 — 아무것도 기록하지 않았고 대기 상태 그대로다(모델 0회). $(review_escalation_detail)";;
    DUPLICATE) log "리뷰 결정 입력은 이미 수용한 같은 답이다($(review_escalation_field '.escalation_id'), 상태 $(review_escalation_step)) — 다시 소비하지 않고 현재 상태에서 이어 간다";;
    *) log "리뷰 결정 수용: $(review_escalation_field '.escalation_id') → $REVIEW_RESOLUTION_OUTCOME (원장 $REVIEW_RESOLUTIONS #$(review_escalation_field '.resolution.seq'))$( [ "$REVIEW_RESOLUTION_OUTCOME" != ACCEPT_CURRENT ] || printf ' — 리뷰 승인 없는 사용자 수용: 모델 없이 최종 검사만 돌린다')";;
  esac
fi
# 수용(ACCEPTED)이 아직 확정되지 않았으면(검사 실패·수용 뒤 변경으로 멈춤) 명시적 새 리뷰 시도로 그 수용을 닫을 수 있다 — 확정된 수용은 위의 종료 상태 분기가 거부한다.
if [ "$NEW_REVIEW_ATTEMPT" = 1 ] && { review_escalation_open || { [ "$(review_escalation_step)" = ACCEPTED ] && [ ! -f "$USER_ACCEPTANCE" ]; }; }; then
  log "명시적 새 리뷰 시도(--new-review-attempt) — 리뷰 결정 대기($(review_escalation_field '.escalation_id'), $(review_escalation_step))를 SUPERSEDED 로 닫고 새 attempt Round 1 부터 리뷰"
  review_escalation_supersede "explicit new review attempt (--new-review-attempt)" || env_error "review-escalation-resume.json 갱신 실패"
fi
case "$(review_escalation_step)" in
  WAITING_USER) stop_need_user REVIEW_ESCALATION "$(review_escalation_detail)";;
  ACCEPTED) user_acceptance_run;;
  CONTRACT_CHANGE_PENDING)
    [ -n "$(review_escalation_drift contract)" ] \
      || stop_need_user REVIEW_CONTRACT_CHANGE_PENDING "사용자가 리뷰 에스컬레이션 $(review_escalation_field '.escalation_id') 에 CONTRACT_CHANGE 로 답했지만 계약 입력(정본·사용자 결정·conventions)이 그대로다 — 기존 계약 변경 절차(사용자 결정을 원장에 scope design|impl USER_DECISION 으로 붙이고 그 결정을 반영한 계약 초안(--contract-draft)을 수용)로 바꾼 뒤 재실행하면 기존 재합의·영향 확정 경로로 간다. 먼저 --contract-impact 로 영향 범위를 볼 수 있다. 결정 없이 새 리뷰를 원하면 --new-review-attempt. 모델 0회"
    log "CONTRACT_CHANGE 뒤 계약 입력이 바뀌었다($(review_escalation_drift contract | paste -sd, -)) — 리뷰 결정 대기를 닫고 기존 재합의·영향 확정 경로로 간다"
    review_escalation_supersede "contract changed after CONTRACT_CHANGE" || env_error "review-escalation-resume.json 갱신 실패";;
  RESOLVED)
    rr_drift="$(review_escalation_drift | paste -sd, -)"
    [ -z "$rr_drift" ] || stop_need_user REVIEW_RESOLUTION_STALE "수용한 리뷰 결정($(review_escalation_field '.escalation_id'), $(review_escalation_field '.resolution.outcome'))을 새 리뷰 attempt 에 잇기 전에 전제가 바뀌었다: $rr_drift — 과거 리뷰 결정은 다른 소스·계약에 적용하지 않는다. 바뀐 것을 되돌리고 재실행하거나, 결정 없이 처음부터 새 리뷰를 원하면 --new-review-attempt(계약이 바뀌었으면 기존 재합의가 먼저다). 모델 0회";;
esac
# unit 계약의 영향 확정이 필요한데 확정 파일이 없으면 합의 단계(검증자)로 가기 전에 모델 0회로 멈춘다. 구현 후 gap 대기 중에는 그 경로의 provenance 규칙이 먼저다.
doc_gap_pending || units_contract_preflight check
# 산출물이 힌트보다 뒤처져 있으면 뒤로 물린다 (state 만 믿지 않는다)
# 합의 PASS 판정은 scripts/lib/contract/consensus.sh 의 consensus_pass_current — 체크포인트(consensus-<target>.json)가 PASS 이고 계약 버전·
# 현재 입력 지문(request/design/impl docs + 그 target 범위의 [USER-QUESTION][scope=…])이 일치하며 가리키는 리뷰가 실제 PASS 여야 한다.
# scope=impl 결정은 impl 지문에만 들어가므로 impl 합의 뒤 추가된 사용자 결정은 design PASS 를 무효화하지 않는다.
# 파일명 정렬로 마지막 라운드 파일을 고르지 않는다 — 과거 round-02 PASS 가 새 round-01 BLOCK 을 가리고,
# 문서를 고친 뒤 재실행해도 합의 루프를 건너뛰는 경로가 있었다.
[ -f "$CONTRACT_FILE" ] || { STAGE=design; stop_need_docs DESIGN_MISSING "$ROOT/$CONTRACT_REQUEST_TXT(사용자 요구 원문)와 $ROOT/$CONTRACT_DRAFT(stage DESIGN — 템플릿 $SKILL_DIR/templates/feature-contract.toon 형식)를 작성한 뒤 다시 실행"; }
# design 단계 게이트(G2): request·design 관계를 검증자 호출 전에 검사한다(모델 0회). 하위 절(implementation·approach·units)은 보지 않는다.
contract_feature_id_required
contract_rc=0; contract_stage_gate DESIGN "$CONTRACT_FEATURE_ID" || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) STAGE=design; stop_need_docs CONTRACT_INVALID "계약 정본이 design 게이트(check --stage DESIGN)를 통과하지 못했다(검증자 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
  *) env_error "계약 design 게이트 검사 실패($CONTRACT_FILE)";;
esac
case "$STAGE" in
  impl|worker|review|verify|done)
    # design 진입 권한은 검증자 PASS 또는 design 에스컬레이션의 유효한 사용자 수리(USER_RESOLVED — PASS 아님, user-escalation-resume-design.json)다.
    # 사용자 수리 뒤 impl 로 넘어갔다가 재실행해도 design 검증자를 다시 부르지 않는다. 수리 뒤 입력이 또 바뀌었으면 둘 다 무효 → design 부터.
    consensus_stage_accepted design || { log "design 합의 PASS 가 현재 입력에 대해 유효하지 않음 — design 부터"; STAGE=design; };;
esac
# 구현 후 DOC_GAP 체크포인트가 pending 이면 impl 지문 추론보다 먼저 doc-gap 경로로 간다 — 사용자가 답을 원장에 붙이고 정본 DEC 에 반영하면
# impl PASS 지문은 당연히 stale 이 되지만 그것은 새 구현 제안이 아니라 pending gap 의 해결이다(검증자 재승인 없음). design PASS 는 위에서 이미 확인.
# 진입 전 단계(G1 초안 거부 등으로 힌트가 preflight → design)에서 멈췄던 재실행도 design PASS 가 유효하면 같은 우선순위다 — DOC_GAP 대기 중 초안 거부 뒤 impl 재합의로 빠지지 않는다.
if doc_gap_pending && { [ "$STAGE" != design ] || consensus_stage_accepted design; }; then
  log "DOC_GAP 재개 체크포인트 pending ($(doc_gap_next_step), origin $(doc_gap_field .origin)) — doc-gap 경로 우선"; STAGE=doc-gap
fi
case "$STAGE" in
  worker|review|verify|done)
    # impl PASS 가 stale 이어도 사용자가 해결한 gap 의 지문(doc-gap-resume.json)이 현재 입력과 같으면 impl 로 되돌리지 않는다(impl_docs_accepted).
    # impl 합의 에스컬레이션의 유효한 사용자 수리(user-escalation-resume-impl.json, USER_RESOLVED)도 워커 진입 권한이다 — impl 검증자를 다시 부르지 않는다.
    impl_docs_accepted || { log "impl 합의 PASS 가 현재 입력에 대해 유효하지 않음 — impl 부터"; STAGE=impl; };;
esac
case "$STAGE" in
  review|verify|done)
    { [ -f "$WORKER_RESULT" ] && jq -e '.status=="DONE"' "$WORKER_RESULT" >/dev/null 2>&1; } || STAGE=worker
    # 구현 단위 lock 이 있으면 모든 unit 의 done 체크포인트(내용 + 현재 spec 지문 + 현재 유효 계약 지문)도 유효해야 review 이상으로 간다 — worker-result.json 만 믿지 않는다.
    # 영향 확정 파일이 있으면 여기서 적용한다(이 경로는 worker stage 를 거치지 않을 수 있다).
    [ "$STAGE" = worker ] || units_contract_preflight apply
    if [ "$STAGE" != worker ] && [ -f "$UNITS_MANIFEST_LOCK" ] && ! all_units_done; then
      log "구현 단위 체크포인트가 전부 유효하지 않음 — worker 부터(첫 미완료 unit 에서 재개)"; STAGE=worker
    fi
    # Unit 정적 검사가 설정돼 있으면 완료 unit 마다 '현재 명령·현재 코드·현재 정책 입력으로 PASS' 증거가 있어야 review 이상으로 간다 — 완료 뒤 검사를 새로 설정했거나
    # 명령을 바꾼 경우, 검사 뒤 그 unit 의 코드나 검사 스크립트·규칙이 바뀐 경우 이전 완료·승인만으로 넘기지 않는다(scripts/fast-check.sh unit_check_evidence_current).
    # worker stage 가 워커 재호출 없이 그 unit 의 검사만 다시 돌린다(run_unit). 미설정이면 이 판정은 없다.
    if [ "$STAGE" != worker ] && [ -f "$UNITS_MANIFEST_LOCK" ] && unit_check_configured; then
      evidence_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패(Unit 정적 검사 증거 확인)"
      for unit_id in $(unit_ids); do
        unit_check_evidence_current "$unit_id" "$evidence_tree" && continue
        log "unit $unit_id: 현재 코드·UNIT_CHECK_CMD 로 통과한 증거가 없음($UNIT_CHECK_EVIDENCE_WHY) — worker 부터(워커 재호출 없이 검사만 재실행)"; STAGE=worker; break
      done
    fi;;
esac
# verify 로 바로 가려면 approved.fingerprint 파일 존재만으론 부족하다 — 리뷰 체크포인트가 현재 계약·현재 작업 트리의
# 실제 APPROVE 리뷰를 가리켜야 한다(scripts/lib/contract/review.sh impl_approval_current). 아니면 리뷰 루프가 스스로 재개 지점을 고른다.
if [ "$STAGE" = verify ] && ! impl_approval_current; then
  log "구현 승인이 현재 작업 트리·계약에 대해 유효하지 않음 — review 부터"; STAGE=review
fi
# 프로젝트 빠른 검사가 설정돼 있으면 verify 로 바로 재개하지 않는다. 승인이 유효해도 그 승인 뒤에 검사 명령이 새로 설정됐거나 규칙 입력이 바뀌었을 수 있고,
# 과거 검사 PASS 를 캐시하지 않으므로(명령·설정·검사기·규칙 입력을 전부 지문에 넣어야 안전하다) 리뷰 루프를 지나게 한다 —
# 루프가 승인 재사용 직전에 검사를 다시 돌리고, 통과하면 리뷰어 호출 없이 승인을 재사용해 verify 로 온다. 미설정이면 종전 그대로다.
if [ "$STAGE" = verify ] && fast_check_configured; then
  log "프로젝트 빠른 검사 설정됨 — verify 로 바로 가지 않고 review 를 지난다(승인 재사용 전 검사 재실행, 승인이 유효하면 리뷰어 호출 없음)"; STAGE=review
fi
log "시작 stage: $STAGE (test_retries=$TEST_RETRIES, fast_check_retries=$FAST_CHECK_RETRIES)"
