#!/usr/bin/env bash
# =============================================================
# 워커 호출 — feature-run.sh 가 source 하는 공용 함수 (실행 파일이 아니다)
# 파일 경로: .claude/skills/feature/scripts/worker-invoke.sh
#
# run_worker 는 원래 feature-run.sh 안의 인라인 함수였고 본문은 그대로다. 파일만 분리한 이유는 하나 —
# tests/worker-regression.sh 가 검증자·리뷰어·수정자 없이 **production 워커 호출 경로 그대로**(프롬프트 조립·WORKER_RULES·
# REFERENCE CODE·implementation-context·스키마·WORKER_MODEL/EFFORT·CLI 라우팅·usage 기록·사후 게이트)를 1회 호출해
# 실제 WORKER_MODEL 의 material-contract 충실도를 재기 위해서다. 테스트용 별도 워커 구현·프롬프트·CLI 인자 복제는 없다.
#
# 호출자 계약(feature-run.sh 와 worker-regression.sh 가 동일하게 제공):
#   로더(scripts/lib/bootstrap.sh)가 먼저 source 되어 있고, 현재 디렉터리가 저장소 루트(WORK_DIR 상대 경로)다.
#   함수: log, env_error(exit 1), stop_need_user(reason detail → exit 2), stop_need_docs(reason detail → exit 3)
#   변수: SKILL_DIR, WORKER_SCHEMA, WORKER_RESULT, STAGE, 선택 RUN_TAG / TEST_LOG / REVIEW_FILE+GAP_CONTEXT+DOC_GAP_REVIEW(review-gap 호출)
#   UNDECIDED는 doc-gap-resume.json에 기록한다. 검증한 unit 계약 인용만 있으면 같은 unit으로 돌아가고 그 밖의 질문은 NEED_USER다.
# =============================================================

# ---------- 워커 호출 ----------
# run_worker <prompt-file> [unit-dir]
#   unit-dir 없음: 전체 피처 호출. RUN_TAG 기본(worker, verify 의 worker-fix.md)은 결과 $WORKER_RESULT, tree 는 $WORK_DIR/worker-*.tree.
#                  RUN_TAG=review-gap(worker-review-gap.md)은 결과 $WORK_DIR/review-gap-result.json, tree 는 $WORK_DIR/review-gap-*.tree.
#                  RUN_TAG=check-fix-NN(worker-check-fix.md — 리뷰 전 프로젝트 빠른 검사 위반 수정, TEST_LOG = 검사 진단 로그)은 결과 $WORK_DIR/check-fix-NN-result.json.
#   unit-dir 있음: 구현 단위 호출. 계약 정본의 그 unit closure 를 ${UNIT_CONTRACT}(TOON), unit-dir/unit.json 의 scope 를 ${UNIT_SCOPE}(compact JSON)로 렌더링하고, 결과·tree·원문 로그를 unit-dir/<RUN_TAG>-* 에 남기며,
#                  전체 범위 검사 뒤에 unit-dir/scope.json 으로 같은 write-set 검사를 한 번 더 한다(UNIT_SCOPE_VIOLATION). units manifest 불변도 본다.
#   RUN_TAG (기본 worker): 산출물 접두(unit 의 test-fix 호출은 test-fix-NN). TEST_LOG 는 템플릿 변수로만 쓰인다.
# 세션: 모든 워커 호출(unit·test-fix·verify 의 worker-fix·review-gap)은 Feature 당 하나의 세션($FEATURE_WORKER_SESSION)을 쓴다 —
#        최초 호출이 --session-id, 이후엔 --resume(claude 라우팅일 때. codex exec 는 무상태라 이름이 같아도 호출마다 fresh 다).
#        Unit 은 구현·검증·재개 단위고 세션 단위가 아니다 — 러너가 Unit 마다 CLI 를 다시 부르되 같은 세션을 턴으로 이어 쓴다.
#        전제(cli·모델·effort·워커 규칙 지문)는 worker-session.json 저널로 고정하고, 불일치하면 자동 resume 도 자동 fresh 도 없이 멈춘다.

# ---------- Feature 단일 워커 세션 저널 ----------
# worker-session.json: {version, session, cli, model, effort, contract_fingerprint, generation, session_bound, session_id, last_completed_unit_id, last_completed_tree, created_at}
#   책임 분리 — 저널은 Feature Worker 의 실행 상태·계약·세대·unit 진행만 담는다. 실제 세션 ID 는 CLI 어댑터 한 곳에서만 관리한다:
#     claude 는 .session-feature-worker(평문 UUID — session_id 필드는 과도기 중복), codex 는 .session-feature-worker.codex.json 원장(thread_id).
#   codex thread_id 는 저널에 복사하지 않는다. 대신 session_bound(세션 연결 여부)만 둔다 — role_session_accept 성공 뒤에만 true 가 되고,
#   "아직 세션을 만들지 않음(false + 원장 없음)"과 "원장 소실(true + 원장 없음)"을 구별해 후자는 WORKER_SESSION_MISMATCH 로 멈춘다.
#   session_id 는 첫 '수용' 뒤 CLI 세션 파일(.session-feature-worker)에서 동기화된다(codex 는 null 유지).
#   세션 1개 ≠ 결과 파일 1개 — unit 별 산출물·호출별 usage 기록은 기존대로 분리된다.
#   Validator/Reviewer/Fixer 세션과 혼용하지 않고, 다른 피처·worktree 와도 공유하지 않는다(저널·세션 파일 모두 WORK_DIR 안).
FEATURE_WORKER_SESSION="feature-worker"
WORKER_SESSION_VERSION=1
# Feature Worker 세션 관리(scripts/worker-session.sh)
[ -f "$SKILL_DIR/scripts/worker-session.sh" ] || env_error "스크립트 없음: worker-session.sh (Feature Worker 세션 관리) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/worker-session.sh"


# native 워커 요청의 불변 입력 지문(NATIVE_INPUT_FP): 워커가 읽기만 하는 계약 입력(설계 4.10 워커 항목) — 워커 계약 지문(워커 규칙: core_rules +
# conventions 계약 내용 + WORKER_SKILLS · 워커 프롬프트 · 결과 스키마), unit 호출이면 unit closure 의 local/global 지문 · projection 의 unit.json/scope.json ·
# 앞 unit 확정 사실, unit 밖 호출이면 정본·원장·feature-scope projection, 그리고 검사 계획 지문. 요청 발행 때와 재실행 pass 의 수용 직전에 같은 함수로 계산해 브리지가 대조한다
# (재실행 pass 는 프롬프트를 다시 조립하지 않으므로 prompt 해시 대조가 없다 — 이 지문이 '요청 뒤 계약이 바뀌었는가'의 유일한 판정이다).
# 워커가 정상적으로 바꾸는 소스 파일은 넣지 않는다. 범위 안 conventions.md 는 계약 내용(워커 기준선)으로 들어가므로 워커가 그 파일을 고쳐도 지문은 그대로다.
worker_native_input_fingerprint() { # [unit-dir]
  local contract
  contract="$(worker_contract_fingerprint)" || return 1
  {
    printf 'worker-native-input-v2\0%s\0' "$contract"
    if [ -n "${1:-}" ]; then
      unit_contract_current "$(jq -r '.id' "$1/unit.json")" || exit 1
      printf 'unit-contract\0%s\0%s\0' "$UC_LOCAL" "$UC_GLOBAL"
      _fingerprint_files "$1/unit.json" "$1/scope.json" "$IMPL_CONTEXT_FILE"
    else
      _fingerprint_files "$CONTRACT_FILE" "$DECISIONS_JOURNAL" "$WORK_DIR/feature-scope.json"
    fi
    # 검사 계획(선택): 요청 발행 뒤 검사 설정(명령·제한 시간)·안내 문서 내용·워커가 고칠 수 없는 선언 정책 파일이 바뀌면 낡은 안내를 받은 결과다(쓰기 범위 = unit scope / feature scope). 검사·안내 문서가 전부 미설정이면 아무것도 더하지 않는다(지문 불변).
    if declare -F check_plan_input_fingerprint >/dev/null; then
      local plan_fp plan_scope="$FEATURE_SCOPE_FILE"
      [ -z "${1:-}" ] || plan_scope="$1/scope.json"
      plan_fp="$(check_plan_input_fingerprint "${1:-$WORK_DIR}/check-plan.json" "$plan_scope")" || return 1
      [ -z "$plan_fp" ] || printf 'check-plan\0%s\0' "$plan_fp"
    fi
  } | sha256_stdin
}

# ---------- [Added] 해결된 unit 미결정의 재개 컨텍스트 (P0-3) ----------
source "$(dirname "${BASH_SOURCE[0]}")/lib/state/doc-gap/worker.sh" || return $?

# ---------- [Added: GOAL-44] 워커 규칙 원문 위치 · 압축 관측 ----------
# 짧은 재명시에 싣는 규칙 원문 경로(현재 worktree 기준) — 워커가 턴 도중 압축을 겪어도 기억 대신 디스크에서 다시 읽을 수 있게 한다.
worker_rules_source_paths() {
  local out="$CORE_RULES_FILE" name file
  [ -f "$CONVENTIONS_FILE" ] && out="$out, $CONVENTIONS_FILE"
  if [ "${#WORKER_SKILLS[@]}" -gt 0 ]; then
    for name in "${WORKER_SKILLS[@]}"; do file="$(worker_skill_file "$name")" && out="$out, $file"; done
  fi
  printf '%s' "$out"
}
# 워커 CLI 이벤트 로그에 컨텍스트 압축 이벤트가 있는가(claude stream-json 의 system/compact_boundary, codex 이벤트의 *compact* type).
# 도구 출력 안의 같은 문자열은 JSON 문자열로 escape 돼 있어 맞지 않는다. 오탐은 다음 턴 규칙 원문 1회 재전달일 뿐이다(세션·게이트 무영향).
worker_log_shows_compaction() { # raw-log-path
  local f
  # native 재실행 pass 의 캡처(훅이 전사에서 판정한 compaction_observed): boolean false 일 때만 압축 없음 — true·누락·다른 타입(옛 캡처 포함)은 압축 관측(불명 포함)이다
  if [ -f "$1.capture.json" ] && ! jq -e '.compaction_observed == false' "$1.capture.json" >/dev/null 2>&1; then return 0; fi
  for f in "$1.stream.jsonl" "$1.events.jsonl" "$1"; do
    [ -f "$f" ] || continue
    grep -Eq '"subtype"[[:space:]]*:[[:space:]]*"compact_boundary"|"type"[[:space:]]*:[[:space:]]*"[A-Za-z_.]*compact[A-Za-z_.]*"' "$f" 2>/dev/null && return 0
  done
  # Codex App Server 원문 로그는 형식이 다르다(JSON-RPC 알림): thread/compacted 알림 또는 contextCompaction item.
  if [ -f "$1.appserver.jsonl" ]; then
    grep -Eq '"method"[[:space:]]*:[[:space:]]*"thread/compacted"|"type"[[:space:]]*:[[:space:]]*"contextCompaction"' "$1.appserver.jsonl" 2>/dev/null && return 0
  fi
  return 1
}
# 저널(worker-session.json)의 세대 — 규칙 epoch·문맥 사슬의 세대 대조와 native usage 표식이 같이 쓴다. 저널이 없거나 읽지 못하면 빈 출력(실패시키지 않는다).
worker_journal_generation() { jq -r '.generation // 1' "$WORK_DIR/worker-session.json" 2>/dev/null || true; }
# 문맥 full 블록의 전송 표현(설계 4.12 compact JSON): 단일 객체 · 중복 key 없음(리프 경로와 닫힌 컨테이너 경로가 겹치지 않음 — 같은 key 가 객체·배열·스칼라로 반복돼도 잡는다) · 정수 절댓값 < 2^53 을 확인한 뒤 jq -c.
# plain jq 는 중복 key 를 조용히 합치고 빈 입력을 성공으로 끝내므로 렌더링 전에 원본 파일로 검증한다. 실패면 1(호출자가 모델 호출 전 env_error). 저장 파일·스냅샷·SHA 는 원본 그대로다.
impl_context_compact() { # context-file → compact JSON
  jq -se 'length == 1 and (.[0] | type) == "object" and all(.[0] | .. | numbers; . != floor or length < 9007199254740992)' "$1" >/dev/null 2>&1 || return 1
  [ -z "$(jq -c --stream 'if length == 2 then .[0] else .[0][:-1] end' "$1" | sort | uniq -d)" ] || return 1
  jq -c . "$1"
}

source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/context.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/prompt.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/delivery.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/changes.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/result.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/lib/worker/accept.sh" || return $?

run_worker() { # prompt-file [unit-dir]
  local prompt_file="$1" unit_dir="${2:-}" tag="${RUN_TAG:-worker}"
  local prompt result out_dir tree_prefix unit_id="" unit_scope=""
  # 세션은 산출물 경로와 달리 분기하지 않는다 — Feature 전체가 하나의 Worker 세션이다(상단 저널 참고)
  local session="$FEATURE_WORKER_SESSION"
  if [ -n "$unit_dir" ]; then
    unit_id="$(jq -er '.id' "$unit_dir/unit.json")" || env_error "unit.json 읽기 실패: $unit_dir"
    out_dir="$unit_dir"; result="$unit_dir/$tag-result.json"; tree_prefix="$unit_dir/$tag"; unit_scope="$unit_dir/scope.json"
  elif [ "$tag" = worker ]; then
    out_dir="$WORK_DIR/reviews"; result="$WORKER_RESULT"; tree_prefix="$WORK_DIR/worker"
  else
    # 전체 호출이지만 다른 RUN_TAG(review-gap): 결과·tree 를 태그 이름으로 남겨 unit 결과를 합친 worker-result.json 을 덮어쓰지 않는다
    out_dir="$WORK_DIR/reviews"; result="$WORK_DIR/$tag-result.json"; tree_prefix="$WORK_DIR/$tag"
  fi
  # ---------- native Agent 인계: 호출 지점 식별과 재실행 pass 판정 ----------
  # native 로 라우팅된 워커 호출은 두 번의 러너 실행에 걸친다(scripts/native-agent-bridge.sh): 1차는 요청을 발행하고 exit 42, 재실행 pass 는 캡처된 결과를 받는다.
  # 재실행 pass 에서는 Agent 가 이미 작업 트리를 바꾼 뒤다 — 아래 '호출 전' 구간(가드·세션 전제·프롬프트 조립·호출 전 지문/tree)을 다시 돌리면
  # 호출 전 기준이 Agent 의 변경으로 덮여 index·manifest·기준선·write-set 게이트가 무력화되고, 재개 판정들이 '호출 중 중단'으로 오판한다.
  # 그래서 1차 실행이 요청에 저장한 호출 전 상태(native_pre_put)를 그대로 복원해 호출 뒤 게이트를 원래 기준으로 돌린다. 다른 backend 는 종전 경로 그대로다.
  NATIVE_SLOT_SCOPE="${unit_id:-${NATIVE_WORKER_SITE:-feature}}"
  local native_resume=0 late_initial=0 late_gap=0 recovery_fresh=0 answered_gap_binding=""
  local stamp="" raw="" index_before="" worker_rc before_tree="" after_tree scope_hash_before="" baseline_before="" units_hash_before="" contract_guard_before=""
  local resolved_gaps="" delivery="" status n recovery_gap_published=0
  if native_resume_active WORKER "$tag"; then native_resume=1; fi
  if [ "$native_resume" -eq 0 ]; then
    ! declare -F parent_decision_guard >/dev/null || parent_decision_guard
    # Classify the active question before validation; failed validation cannot
    # downgrade this continuation to a fresh worker or reset its result slot.
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -n "$unit_id" ] &&
        chain_recovery_open_worker_gap "$unit_id"; then
      if [ "$tag" = worker ]; then
        chain_recovery_worker_gap_current "$unit_id" || {
          chain_recovery_stop_verdict "$unit_id" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
          stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 승인된 복구 질문의 워커 대화 또는 발행 근거가 일치하지 않습니다. 워커를 부르지 않았습니다."
        }
        late_gap=1
      else
        # WORKER_PENDING names the question, not necessarily a pending send:
        # the runner keeps it through targeted tests and final context fold.
        # A later numbered fix is allowed only after the exact answer was used.
        local question_result question_tag
        question_result="$(doc_gap_field '.result')" || chain_recovery_order_uncertain "$unit_id"
        question_tag="${question_result##*/}"; question_tag="${question_tag%-result.json}"
        [[ "$tag" =~ ^test-fix-[0-9][0-9]$ ]] &&
          chain_recovery_gap_answer_already_accepted "$unit_id" "$question_tag" "$unit_dir" ||
          chain_recovery_order_uncertain "$unit_id"
      fi
    fi
    # 직전 실행이 기준선 변조로 멈췄으면 복구 전에는 워커를 부르지 않는다(변조된 값을 새 기준선으로 읽는 재실행 우회 차단)
    require_baseline_guard_resolved \
      || stop_need_user SCOPE_BASELINE_CHANGED "worker-baseline.tree 가 직전 중단 시점의 기대값($(jq -r .expected "$BASELINE_GUARD"))으로 복구되지 않음 — 되돌린 뒤 재실행. 자동 복구 없음"
    # 직전 워커 호출 결과가 불확실한 채 남은 변경 위에 같은 워커를 다시 부르지 않는다(사용자가 호출 전 tree 로 복구한 뒤에만)
    require_worker_outcome_guard_resolved \
      || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 워커 호출($(jq -r '.label' "$WORKER_OUTCOME_GUARD"))의 완료 여부가 불확실한데 작업 트리가 호출 전 tree($(jq -r '.expected' "$WORKER_OUTCOME_GUARD"))로 복구되지 않음 — 되돌린 뒤 재실행. 자동 원복·자동 재호출 없음"
    # [Added] 직전 턴이 이미 해결된 미결정을 다시 돌려보내 멈췄으면(RESOLVED_GAP_REPEATED 가드) 그 턴의 코드 변경을 사용자가 확인하고
    # 작업 트리를 그 턴 이전 tree(expected)로 되돌리기 전에는 같은 턴을 반복하지 않는다(worker-outcome 가드와 같은 fail-closed, 자동 원복 없음).
    # 되돌려졌으면 가드를 비활성화하고 같은 세션의 워커 턴을 다시 돈다. 가드 파일 삭제는 복구가 아니다(문서 계약).
    if [ -n "$unit_dir" ]; then
      require_resolved_gap_repeated_guard_resolved "$unit_dir" \
        || stop_need_user RESOLVED_GAP_REPEATED "unit $unit_id: 직전 워커 턴이 이미 사용자가 결정한 미결정($(jq -r '[.repeated[].key] | join(",")' "$unit_dir/resolved-gap-repeated.json"))을 같은 질문·같은 위치로 다시 반환해 멈췄고, 그 턴의 코드 변경이 아직 남아 있다(기대 tree: $(jq -r .expected "$unit_dir/resolved-gap-repeated.json") / 현재: $(snapshot_worktree_tree)). 변경을 확인(git diff <expected> <observed>)한 뒤 작업 트리를 기대 tree 로 되돌리고 원장의 답과 정본 DEC 반영(resolved_gap_refs 에 그 gap key 를 가진 DEC 가 이 unit closure 에 실제로 있는지)을 확인해 재실행하면 같은 세션의 워커 턴이 다시 돈다 — 자동 원복·자동 재시도·세션 초기화 없음(근거: $unit_dir/resolved-gap-repeated.json).$(! doc_gap_pending || printf ' 계약을 더 고쳐야 하면 %s 재실행(impl 재합의)' "$(contract_doc_gap_keep_hint)")"
    fi
    # 세션 전제(저널) 확정·검증 — 불일치는 모델 호출 0회로 멈춘다
    ensure_feature_worker_session
    worker_prepare_delivery
    index_before="$(compute_index_fingerprint)" || env_error "워커 호출 전 git index 지문 계산 실패"
    scope_hash_before="$(feature_scope_hash)"
    [ -z "$unit_dir" ] || units_hash_before="$(units_manifest_hash)"
    contract_guard_before="$(contract_guard_snapshot)"
    # 소유권 기준선은 호출 전에 확정해 사후 판정에 그대로 넘긴다 — 파일은 워커가 쓸 수 있는 .agent-work 안에 있다
    baseline_before="$(read_worker_baseline_tree)" || env_error "worker-baseline.tree 가 유효한 tree 를 가리키지 않음"
    [ -n "$baseline_before" ] || log "[WARN] worker-baseline.tree 없음 — new_file_roots 아래는 신규 생성(A)만 허용하는 규칙으로 검사"
    before_tree="$(snapshot_worktree_tree)" || env_error "워커 호출 전 tree 스냅샷 실패"
    if [ "$late_gap" = 1 ]; then
      # An approved response can follow the first recovery worker or a later
      # repair. Capture the actual answered record before either is dispatched.
      local gap_result gap_tag
      gap_result="$(doc_gap_field '.result')" || env_error "unit $unit_id: 승인 답의 원래 결과를 읽을 수 없습니다."
      gap_tag="${gap_result##*/}"; gap_tag="${gap_tag%-result.json}"
      answered_gap_binding="$(doc_gap_field '.event_id'):$(chain_recovery_contract_binding):$gap_tag"
      [[ "$answered_gap_binding" =~ ^[a-zA-Z0-9_-]+:[0-9a-f]{64}:(worker|test-fix-[0-9][0-9])$ ]] ||
        env_error "unit $unit_id: 승인 답의 이벤트 기록을 확인할 수 없습니다."
    elif [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -n "$unit_id" ] && [ "$tag" = worker ] &&
        chain_recovery_attempt_phase "$unit_id" late.ready; then
      late_initial=1
    elif [ -n "${CHAIN_DISPATCH_TREE:-}" ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ] &&
        [ -n "$unit_id" ]; then
      recovery_fresh=1
    else
      rm -f "$result"
      printf '%s\n' "$before_tree" > "$tree_prefix-before.tree"
    fi
    # native 로 라우팅되면 아래 run_edit_role 이 요청을 발행하고 exit 42 로 나간다 — 호출 전 상태를 요청에 실어 재실행 pass 가 복원하게 한다(다른 backend 에서는 no-op).
    native_pre_begin WORKER && native_pre_put stamp "$stamp" && native_pre_put raw "$raw" && native_pre_put index_before "$index_before" \
      && native_pre_put scope_hash_before "$scope_hash_before" && native_pre_put units_hash_before "$units_hash_before" && native_pre_put contract_guard_before "$contract_guard_before" \
      && native_pre_put baseline_before "$baseline_before" && native_pre_put before_tree "$before_tree" && native_pre_put resolved_gaps "$resolved_gaps" \
      && native_pre_put doc_gap_review "${DOC_GAP_REVIEW:-}" && native_pre_put answered_gap_binding "$answered_gap_binding" && native_pre_put delivery "$delivery" || env_error "워커 호출 전 상태 기록 실패(native 요청)"
    # Only the first ordinary implementation turn has an unconditional runner-owned test.
    # Reproductions, recovery and fix turns must retain their normal diagnostic tools.
    if [ "${NATIVE_PRE_ENABLED:-0}" = 1 ] && [ "${FEATURE_WORKER_TARGETED_GUARD:-1}" != 0 ] &&
       [ "$prompt_file" = worker-unit.md ] && [ "$tag" = worker ] && [ -n "$unit_id" ] &&
       [ -z "${CHAIN_RECOVERY_PLAN:-}" ] && [ ! -e "$unit_dir/targeted-test.history.jsonl" ]; then
      local scheduled
      if scheduled="$(jq -ce '.targeted_test.argv | select(type=="array" and length>0 and all(.[]; type=="string"))' "$unit_dir/unit.json")"; then
        native_pre_put runner_targeted_argv "$scheduled" || env_error "unit $unit_id: 검사 명령 전달 기록 실패"
      fi
    fi
  else
    # 재실행 pass: 호출 전 구간을 건너뛰고 요청에 저장된 값으로 복원한다. 프롬프트는 다시 조립하지 않는다(요청의 payload 가 Agent 가 받은 원문이다).
    stamp="$(native_pre_get stamp)" && raw="$(native_pre_get raw)" && index_before="$(native_pre_get index_before)" \
      && scope_hash_before="$(native_pre_get scope_hash_before)" && units_hash_before="$(native_pre_get units_hash_before)" && contract_guard_before="$(native_pre_get contract_guard_before)" \
      && baseline_before="$(native_pre_get baseline_before)" && before_tree="$(native_pre_get before_tree)" && resolved_gaps="$(native_pre_get resolved_gaps)" \
      && DOC_GAP_REVIEW="$(native_pre_get doc_gap_review)" \
      || env_error "워커 native 요청에 호출 전 상태가 없음: $(native_request_file) — 요청을 손으로 고치지 않는다"
    # 전달 기록은 요청 발행 때 잰 값이다(옛 요청에는 없다 — 빈 값으로 진행). 재실행 pass 표식만 바꾸고 요청 파일은 다시 쓰지 않는다.
    answered_gap_binding="$(native_pre_get answered_gap_binding 2>/dev/null)" || answered_gap_binding=""
    delivery="$(native_pre_get delivery 2>/dev/null | jq -c '.call.native_resume_pass = true' 2>/dev/null)" || delivery=""
    [ -n "$before_tree" ] && [ "$(cat "$tree_prefix-before.tree" 2>/dev/null)" = "$before_tree" ] \
      || env_error "워커 native 요청의 호출 전 tree($before_tree)와 $tree_prefix-before.tree 가 다르다 — 재실행 pass 의 기준을 확정할 수 없다(자동 복구 없음)"
    prompt=""
    log "워커${unit_id:+ (unit $unit_id)} [$tag]: native 요청 재실행 pass — 호출 전 상태를 요청($(native_request_field '.request_id'), state $(native_request_field '.state'))에서 복원(호출 전 tree $before_tree)"
  fi
  # native: 요청 발행 때와 수용 직전(재실행 pass)에 불변 입력 지문을 같은 함수로 계산한다 — 워커가 도는 동안 계약 정본·원장·conventions 등이 바뀌었으면
  # 브리지가 NATIVE_STALE_REQUEST 로 불수용한다(옛 계약에 대한 결과). 다른 backend 는 이 값을 쓰지 않는다.
  # native usage 행의 워커 표식(브리지 native_log_usage 가 읽는다): unit id(unit 밖 호출은 빈 값)와 저널 세대. 저널을 읽지 못하면 세대는 빈 값(표식 없는 행 — 호출은 실패시키지 않는다).
  NATIVE_INPUT_FP=""; NATIVE_USAGE_UNIT_ID=""; NATIVE_USAGE_WORKER_GENERATION=""
  if [ "$(role_backend WORKER)" = claude_native ]; then
    NATIVE_INPUT_FP="$(worker_native_input_fingerprint "$unit_dir")" || env_error "워커 native 요청의 입력 지문 계산 실패"
    # 재실행 pass 는 프롬프트를 다시 조립하지 않으므로, 생략한 블록의 사본이 그 사이 없어지거나 바뀌어도 payload 대조로 드러나지 않는다 — 사본 상태를 지문에 넣는다
    local worker_copies_state
    worker_copies_state="$(delivery_copies_state "$(jq -c '.rules.plan // {omit: []}' <<< "${delivery:-null}")")" || env_error "워커 생략 블록 사본 확인 실패"
    NATIVE_INPUT_FP="$NATIVE_INPUT_FP|$(printf '%s' "$worker_copies_state" | sha256_stdin)"
    NATIVE_INPUT_FP_DETAIL="$(sed -n 's/^\(.\{12\}\).*:missing$/\1/p' <<< "$worker_copies_state" | tr '\n' ' ')"
    [ -z "$NATIVE_INPUT_FP_DETAIL" ] || NATIVE_INPUT_FP_DETAIL="생략한 블록의 사본이 없거나 바뀜: ${NATIVE_INPUT_FP_DETAIL% }"
    NATIVE_USAGE_UNIT_ID="$unit_id"
    NATIVE_USAGE_WORKER_GENERATION="$(worker_journal_generation)"
  fi
  if [ "$native_resume" = 0 ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    local recovery_inputs_rc=0
    chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || recovery_inputs_rc=$?
    if [ "$recovery_inputs_rc" != 0 ]; then
      chain_recovery_stop_verdict "$unit_id" "$recovery_inputs_rc" APPROVED_INPUTS_CHANGED "$(chain_recovery_result_dir)/plan.json" "$CONTRACT_FILE"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 호출 준비 중 승인된 복구 입력이 달라졌습니다. 워커를 부르지 않았습니다."
    fi
    if [ -n "${CHAIN_DISPATCH_TREE:-}" ] &&
        { [ "$before_tree" != "$CHAIN_DISPATCH_TREE" ] ||
          [ "$(snapshot_worktree_tree)" != "$CHAIN_DISPATCH_TREE" ] ||
          [ "$(chain_recovery_live_ignored_sha)" != "$CHAIN_DISPATCH_INPUTS" ]; }; then
      chain_restart_units=1; return 0
    fi
  fi
  if [ "$late_initial" = 1 ]; then
    # Do not publish an uncertain-call marker during prompt/native setup.
    # Recheck the repair proof at the actual provider boundary as well.
    if [ "$(snapshot_worktree_tree)" != "$before_tree" ] ||
        ! chain_recovery_late_dispatch_current "$unit_id" "$before_tree"; then
      NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""; NATIVE_USAGE_UNIT_ID=""; NATIVE_USAGE_WORKER_GENERATION=""
      chain_restart_units=1; return 0
    fi
    (set -o noclobber; printf '%s\n' "$before_tree" > "$tree_prefix-before.tree") ||
      env_error "unit $unit_id: 새 복구 호출 전 기록을 만들 수 없습니다."
    rm -f "$result"
  elif [ "$recovery_fresh" = 1 ]; then
    rm -f "$result"
    printf '%s\n' "$before_tree" > "$tree_prefix-before.tree"
  elif [ "$late_gap" = 1 ]; then
    [ "$(snapshot_worktree_tree)" = "$before_tree" ] && chain_recovery_worker_gap_current "$unit_id" &&
      [ "$(doc_gap_field '.result')" = "$gap_result" ] &&
      [ "$(doc_gap_field '.event_id'):$(chain_recovery_contract_binding):$gap_tag" = "$answered_gap_binding" ] || {
      chain_recovery_stop_verdict "$unit_id" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 승인한 복구 DOC_GAP 답이나 소스가 달라졌습니다. 워커를 부르지 않았습니다."
    }
    chain_recovery_preserve_initial_worker "$unit_id" "$unit_dir" &&
    chain_recovery_answer_previous "$unit_id" >/dev/null ||
      chain_recovery_order_uncertain "$unit_id"
    chain_recovery_gap_dispatch_record "$unit_id" "$answered_gap_binding" issue ||
      chain_recovery_order_uncertain "$unit_id"
    rm -f "$result"
    printf '%s\n' "$before_tree" > "$tree_prefix-before.tree"
  elif [ "$native_resume" = 1 ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ] &&
       [ -n "$answered_gap_binding" ]; then
    chain_recovery_answer_previous "$unit_id" >/dev/null ||
      chain_recovery_order_uncertain "$unit_id"
    chain_recovery_gap_dispatch_record "$unit_id" "$answered_gap_binding" resume ||
      chain_recovery_order_uncertain "$unit_id"
  fi
  set +e
  # 워커 CLI 는 WORKER_MODEL 로 라우팅. 프롬프트에 conventions·core_rules 가 이미 있으므로 conventions 는 "".
  USAGE_DELIVERY_JSON="$delivery"
  run_edit_role WORKER "$session" "$tag-$stamp" "$raw" "$prompt" "" "$WORKER_SCHEMA" "$result" --allowedTools "Bash"
  worker_rc=$?
  set -e
  NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""; NATIVE_USAGE_UNIT_ID=""; NATIVE_USAGE_WORKER_GENERATION=""; USAGE_DELIVERY_JSON=""
  # [Added] CLI 의 실제 종료 코드와 claude result 판정 진단은 따로 보존한다 — result 가 유일하지 않으면 worker_rc 는 실패지만 cli_rc 는 CLI 값 그대로다
  local cli_rc="${RUN_EDIT_ROLE_CLI_RC:-$worker_rc}" result_diag="${RUN_EDIT_ROLE_RESULT_DIAG:-}"
  # 세션 교체 판단이 '이 unit 의 이 호출' usage 행만 보도록 label 을 남긴다(usage.jsonl 의 마지막 WORKER 행 = 이전 unit 일 수 있다)
  [ -z "$unit_dir" ] || printf '%s\n' "$tag-$stamp" > "$unit_dir/last-usage-label"
  # 후속 경계 교체 판단(worker_rotation_followup_boundary — claude CLI·codex)은 unit 밖 호출을 포함한 마지막 워커 호출의 행을 본다
  printf '%s\n' "$tag-$stamp" > "$WORK_DIR/last-worker-usage-label"
  # [Added: GOAL-44] 이 호출 중 컨텍스트가 압축됐으면 다음 워커 턴(같은 러너 실행)에서 규칙 원문을 다시 싣는다
  if worker_log_shows_compaction "$raw"; then
    log "워커 호출 $tag-$stamp 에서 컨텍스트 압축 관측 — 다음 워커 턴에 규칙 원문 재전달$([ ! -f "$raw.capture.json" ] || printf ' (캡처의 compaction_observed=%s)' "$(jq -c '.compaction_observed' "$raw.capture.json" 2>/dev/null || printf '읽기 실패')")"
  fi
  # codex resume marker 는 "호출이 스레드에 도달했는지 모른다"를 막는 장치다 — CLI 가 반환된 지금은 그 불확실성이 해소됐다.
  # 결과를 수용할지는 아래 게이트·가드(index·manifest·기준선·write-set·결과 계약·worker-outcome)가 따로 판정하고,
  # 게이트 중단 뒤 사용자가 복구하고 재실행하는 재호출은 같은 스레드에 보내는 '의도된 새 턴'이다 — marker 로 막지 않는다.
  # (호출 도중 프로세스가 죽으면 marker 가 남아 codex_session_begin 이 모델 0회로 멈춘다 — 그 계약은 그대로다.)
  # 지우는 것은 '이번 호출이 쓴' marker 뿐이다. 다음 두 경우는 불확실성이 해소되지 않았으므로 남긴다:
  #   · marker 의 invocation_id 가 이번 호출과 다르다 — 이전 호출의 marker 때문에 codex_session_begin 이 CLI 를 부르지 않고 거부했다(SESSION_RESUME_UNCERTAIN).
  #     여기서 지우면 사람이 중복 전송 여부를 확인하기도 전에 다음 재실행이 같은 스레드에 프롬프트를 보낸다.
  #   · 이번 resume 의 이벤트 thread id 가 원장과 다르다 — run_edit_role 이 결과를 불수용했다(어느 스레드에 도달했는지 모른다).
  # resume marker 는 codex exec(legacy_exec) 어댑터의 장치다. Codex App Server backend 는 marker 를 쓰지 않고 호출 기록(.session-<key>.codex-turn.json)의
  # 상태로 같은 불확실성을 판정한다(scripts/codex-app-server.sh) — 그 기록은 여기서 건드리지 않는다.
  if [ "$(role_backend WORKER)" = codex_cli ]; then
    local resume_marker; resume_marker="$(codex_resume_marker "$FEATURE_WORKER_SESSION")"
    if [ -f "$resume_marker" ] && [ -n "${RUN_EDIT_ROLE_INVOCATION_ID:-}" ] \
      && [ "$(jq -r '.invocation_id // ""' "$resume_marker" 2>/dev/null)" = "$RUN_EDIT_ROLE_INVOCATION_ID" ] \
      && codex_session_check_resumed "$FEATURE_WORKER_SESSION" "$raw.events.jsonl"; then
      rm -f "$resume_marker"
    fi
  fi
  worker_check_changes
  worker_check_result
  worker_check_repeated_gap
  worker_accept_turn
  log "워커${unit_id:+ (unit $unit_id)} status: $status / undecided: $n / delegated_choices: $(jq '.delegated_choices|length' "$result")"
  jq -r '.undecided[]? | "  [UNDECIDED] \(.location) [paths: \(.paths | join(", "))]: \(.decision_needed)"' "$result"
  if [ "$status" = UNDECIDED ]; then
    # Record before routing. A resolved note still goes through the normal gap checks before the next turn.
    [ "$recovery_gap_published" = 1 ] ||
      doc_gap_record_worker "$result" "$unit_id" "${DOC_GAP_REVIEW:-}" "$after_tree" "$answered_gap_binding" || env_error "doc-gap-resume.json 기록 실패"
    # 이 턴이 빠른 검사 수정 턴(check-fix)이면 그 진행 기록을 사용자에게 돌아가기 전에 닫는다(러너가 정의한 함수 — 하네스 단독 실행에는 없다).
    # 닫지 않으면 사용자는 미결정을 받았는데 내부 상태는 '수정 턴 진행 중'으로 남는다. 이 지점은 게이트·결과 계약·세션 수용·체크포인트 기록이 모두 끝난 뒤다.
    ! declare -F check_fix_pending_close_undecided >/dev/null || check_fix_pending_close_undecided "$tag" "$result" "$after_tree"
    if [ -n "$unit_id" ] && jq -e 'all(.gaps[]; .resolution.source == "APPROVED_CONTRACT")' "$DOC_GAP_RESUME" >/dev/null; then
      log "unit $unit_id: 승인된 구현 근거 확인 — $(doc_gap_field '[.gaps[].resolution.ref] | join(", ")'). 사용자 결정·범위 변경 없이 doc-gap 검사로"
      UNIT_GAP_READY=1
      return 0
    fi
    log "워커 미결정 항목 — 사용자 결정 필요:"; doc_gap_report
    stop_need_user UNDECIDED "워커 (${unit_id:-$tag}) 미결정. $(doc_gap_wait_detail)"
  fi
}

