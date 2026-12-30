#!/usr/bin/env bash
# =============================================================
# 구현 리뷰 루프: 리뷰어(병합 게이트) ↔ 수정자(FIX_CODE 만) 수렴 강제
# 파일 경로: .claude/skills/feature/scripts/impl-review-loop.sh
# 사용법: impl-review-loop.sh [--new-attempt]  (메인 작성자 워커의 구현이 끝난 뒤에만 실행)
#   --new-attempt (또는 FEATURE_REVIEW_NEW_ATTEMPT=1): REVIEW_OUTPUT_INVALID 로 멈춘 리뷰 또는 열린 사용자 리뷰 결정 대기(review-escalation-resume.json)를 닫고
#                 **명시적 새 리뷰 시도**(새 attempt Round 1, 새 세션 key)를 시작한다. 둘 다 없으면 아무 효과가 없다(유료 리뷰를 강제로 다시 돌리는 스위치가 아니다).
# 종료 코드: 0=승인, 2=사용자 판단(DEADLOCK | MAX_ROUNDS_EXCEEDED | FOREIGN_WORKTREE_CHANGE | SCOPE_VIOLATION | SCOPE_MANIFEST_CHANGED | SCOPE_BASELINE_CHANGED |
#              REVIEW_ESCALATION | REVIEW_RESOLUTION_STALE | REVIEW_CONTRACT_CHANGE_PENDING | REVIEW_RESOLUTION_TAMPERED — 아래 '사용자 리뷰 결정'),
#            3=리뷰어 DOC_GAP(사용자 결정 — doc-gap-resume.json 기록, 러너가 NEED_USER/REVIEW_DOC_GAP),
#            4=리뷰어 출력 계약 위반(REVIEW_OUTPUT_INVALID — reviews/invalid-review.json, 러너가 NEED_USER/REVIEW_OUTPUT_INVALID), 1=환경·CLI 오류,
#            5=프로젝트 빠른 검사 규칙 위반(FAST_CHECK_VIOLATION — 리뷰어 호출 전 중단, 러너가 기존 워커 수정 1회 → 재검사, 한도 소진이면 NEED_USER/FAST_CHECK_RETRIES_EXHAUSTED),
#            6=프로젝트 빠른 검사 실행 오류(FAST_CHECK_ERROR — 도구 누락·타임아웃·해석 불가 종료 코드·읽기 전용 위반. 자동 수정 없이 러너가 NEED_USER/FAST_CHECK_ERROR),
#            7=수정자가 완료 unit 의 Unit 정적 검사 증거를 낡게 만듦(UNIT_CHECK_EVIDENCE_STALE — 다음 리뷰어 호출 전 중단, 체크포인트는 다음 라운드 REVIEWER_PENDING.
#              러너가 모델 호출 없이 그 unit 의 검사만 다시 돌린 뒤 이 루프로 돌아온다: 통과하면 같은 attempt 의 리뷰어부터, 위반이면 NEED_USER/UNIT_CHECK_STALE_VIOLATION)
# 프로젝트 빠른 검사(선택, scripts/fast-check.sh): config.sh 의 FAST_CHECK_CMD 가 있으면 **리뷰어를 부르기 직전마다** 한 번 실행한다 — 첫 리뷰 전,
#   수정자 완료 뒤 다음 리뷰 전, 재개로 리뷰어 차례가 된 때, 저장된 리뷰 출력·승인 체크포인트를 재사용하기 전. 통과한 코드만 리뷰어(또는 재사용)로 넘어간다.
#   위반·실행 오류는 리뷰 체크포인트를 바꾸지 않고 멈춘다(exit 5/6) — 재실행은 같은 지점에서 검사부터 다시 한다. 미설정이면 "생략" 로그만 남기고 종전 흐름이다.
#   과거 PASS 기록으로 검사를 건너뛰지 않는다(성공 캐시 없음).
# 세 가지 중단은 서로 다른 상태다:
#   REVIEW_OUTPUT_INVALID      리뷰어가 JSON 을 돌려줬지만 출력 계약(스키마 → 버전 → origin/ref → verdict 일관성)에 어긋남. 원본·이벤트·invocation id 를 보존하고
#                              재실행은 모델 0회로 같은 진단을 돌려준다(같은 프롬프트 재전송 금지). 검사기를 고쳤으면 저장된 출력을 로컬 재검증한다.
#   CLI 결과 불확실(exit 1)     결과 JSON 자체가 없음/CLI 실패. codex resume 이면 marker 가 남아 다음 실행도 모델 0회(SESSION_RESUME_UNCERTAIN) — 여기서 지우지 않는다.
#   정상 이슈 미해결            유효한 REQUEST_CHANGES — 리뷰 → 수정자 → 종결 검토 루프(MAX_IMPL_ROUNDS).
# 각 라운드 = 읽기 전용 리뷰 → (FIX_CODE 이슈 있으면) 수정자가 직접 수정 → 다음
# 라운드에서 종결 검토. 리뷰는 MAX_IMPL_ROUNDS+1 회 — 마지막 수정도 재검증한다.
# Round 1 은 입장 조건을 만족하는 issue 를 전부, Round 2+ 는 직전 이슈의 해결 여부와
# 수정이 만든 직접 회귀만 다룬다(origin 과 fix_ref 를 러너가 대조).
# 사용자 리뷰 결정(scripts/lib/state/review-resolution.sh): DEADLOCK/MAX_ROUNDS 는 체크포인트를 초기화하기 전에 review-escalation-resume.json(WAITING_USER)을 남긴다.
#   대기 중에는 리뷰어·수정자를 부르지 않는다. 러너(--review-resolution)가 수용한 FIX/DISPUTE 결정은 새 attempt 에 연결된다 — 원본 리뷰가 그 attempt 의
#   직전 리뷰(round 1 자리)이고, FIX 가 있으면 FIX 이슈만 담은 수정자 입력으로 수정자부터, DISPUTE 만이면 round 2 리뷰어부터. 새 attempt = 새 리뷰어 세션(독립 재판정).
#   합의·unit 계약 입력은 바뀌지 않는다. 같은 blocker 가 다시 막히면 새 에스컬레이션 ID 로 다시 멈춘다(결정 한 번 = 새 attempt 한 번).
# 재개: $WORK_DIR/review-impl.json 에 attempt/round/next_step(REVIEWER_PENDING|FIXER_PENDING|APPROVE)·
#   리뷰 경로·tree·작업 트리 지문을 남긴다. 수정자 호출이 실패하면 재실행 시 리뷰어를 다시 부르지 않고
#   같은 리뷰 JSON 으로 수정자만 재시도한다(같은 attempt 유지). APPROVE 도 지문과 함께 캐시한다.
# =============================================================
set -euo pipefail
NEW_ATTEMPT="${FEATURE_REVIEW_NEW_ATTEMPT:-0}"
while [ $# -gt 0 ]; do
  case "$1" in
    --new-attempt) NEW_ATTEMPT=1;;
    *) echo "[FAIL] 알 수 없는 인자: $1" >&2; exit 1;;
  esac
  shift
done
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 직접 시작한 루프는 러너처럼 로더를 읽기 전에 버전 전체를 manifest 와 대조한다(검증 모듈 셋은 읽기 전에 해시부터). 러너가 띄운 루프는 그 러너(부모 pid)가 이미 검증했다.
if [ "${FEATURE_RELEASE_VERIFIED_BY:-}" != "$PPID" ] && { [ -e "$SKILL_DIR/release-manifest.json" ] || [ -L "$SKILL_DIR/release-manifest.json" ]; }; then
  for _entry_module in paths runtime-artifact release; do
    _entry_module="$SKILL_DIR/scripts/lib/$_entry_module.sh"
    jq -e --arg p "${_entry_module#"$SKILL_DIR"/}" --arg sha "$({ sha256sum "$_entry_module" || shasum -a 256 "$_entry_module"; } 2>/dev/null | cut -c1-64)" \
      'any(.files[]; .path == $p and .sha256 == $sha)' "$SKILL_DIR/release-manifest.json" >/dev/null 2>&1 \
      || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $_entry_module 이 없거나 release-manifest.json 의 해시와 다르다 (런타임 $SKILL_DIR) — 설치된 버전이 손상됐다. 아무것도 쓰지 않았고 다른 버전으로 대신하지 않는다" >&2; exit 1; }
    source "$_entry_module"
  done
  unset _entry_module
  release_entry_verify "$SKILL_DIR"
fi
unset FEATURE_RELEASE_VERIFIED_BY
source "$SKILL_DIR/scripts/lib/bootstrap.sh"
source "$SKILL_DIR/scripts/lib/state/decision/parent.sh"
# 직접 시작한 루프도 피처의 결속 버전인지 상태를 쓰거나 모델을 부르기 전에 확인한다(다른 버전의 루프·프롬프트·backend 를 섞지 않는다)
binding_require "$PROJECT_ROOT" || exit 1
PROJECT_CONVENTIONS="$(load_project_conventions)"
# 컨벤션 본문은 위 PROJECT_CONVENTIONS 로 한 번만 전달한다(claude --append-system-prompt / codex 프롬프트 앞 블록).
# 프롬프트에는 경로만 추가로 넣어 리뷰어·수정자가 basis_refs 에 실제 규칙 파일·줄을 인용할 수 있게 한다. 파일이 없으면 빈 값 = 컨벤션 검사 없음.
CONVENTIONS_REF=""; [ -f "$CONVENTIONS_FILE" ] && CONVENTIONS_REF="$CONVENTIONS_FILE"

# stdin 원천 차단 — codex/claude 비대화형 실행은 stdin이 열린 채 상속되면
# EOF 를 기다리며 무기한 대기한다. 호출부가 어떤 형태로 이 스크립트를 묶어
# 실행하든(heredoc 조합, 백그라운드 등) 여기서 닫아 하위 실행 전체를 보호한다.
exec </dev/null

# 진행 로그를 $WORK_DIR/live.log 에 실시간 누적 (tail -f 로 관찰 가능)
mkdir -p "$WORK_DIR"
# 부모 러너가 이미 live.log를 tee 중이면 중복 기록하지 않는다.
# 단독 실행할 때만 이 스크립트가 직접 tee를 연다.
if [ -z "${FEATURE_LIVE_TEE:-}" ]; then
  exec > >(tee -a "$WORK_DIR/live.log") 2>&1
fi
echo "[$(date '+%F %T')] impl-review-loop 시작"

require_role_bins REVIEWER FIXER jq uuidgen envsubst git || exit 1
[ -n "${REVIEWER_CONTRACT_VERSION:-}" ] || { echo "[FAIL] scripts/lib/runtime.sh 에 REVIEWER_CONTRACT_VERSION 이 없음 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
[ -n "${REVIEW_CHECKER_VERSION:-}" ] || { echo "[FAIL] scripts/lib/runtime.sh 에 REVIEW_CHECKER_VERSION 이 없음 — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
SCHEMA_FILE="$SKILL_DIR/schemas/impl-review.schema.json"
[ -f "$SCHEMA_FILE" ] || { echo "[FAIL] 스키마 없음: $SCHEMA_FILE" >&2; exit 1; }
for prompt_file in reviewer.md fixer.md; do
  [ -f "$SKILL_DIR/prompts/$prompt_file" ] || { echo "[FAIL] 프롬프트 없음: $SKILL_DIR/prompts/$prompt_file" >&2; exit 1; }
done
git rev-parse --verify -q HEAD >/dev/null || { echo "[FAIL] HEAD 커밋 없음 — diff 기준선이 필요하다." >&2; exit 1; }
[ -f "$SKILL_DIR/scripts/fast-check.sh" ] || { echo "[FAIL] 스크립트 없음: $SKILL_DIR/scripts/fast-check.sh (프로젝트 빠른 검사 연결) — $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/fast-check.sh"

source "$SKILL_DIR/scripts/lib/review/checkpoint.sh"
source "$SKILL_DIR/scripts/lib/review/resolution.sh"
source "$SKILL_DIR/scripts/lib/review/gates.sh"
source "$SKILL_DIR/scripts/lib/review/reviewer.sh"
source "$SKILL_DIR/scripts/lib/review/fixer.sh"

# 수정자 결과의 수용 판정(scripts/fixer-acceptance.sh)
[ -f "$SKILL_DIR/scripts/fixer-acceptance.sh" ] || { echo "[FAIL] 스크립트 없음: $SKILL_DIR/scripts/fixer-acceptance.sh (수정자 disposition·불수용 표식 판정) — $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/fixer-acceptance.sh"

# lock 이 있으면 원본과 같아야 한다 — 다르면 범위가 바뀐 것이고 어느 쪽이 맞는지 여기서 정하지 않는다.
# 재개 블록이 승인 지문(compute_approval_fingerprint — 같은 불변식을 검사한다)을 계산하기 전에 여기서 상태를 남기고 멈춘다.
if [ -f "$FEATURE_SCOPE_LOCK" ] && ! cmp -s "$FEATURE_SCOPE_FILE" "$FEATURE_SCOPE_LOCK"; then
  echo "[STOP] feature-scope.json 이 feature-scope.lock.json 과 다름 — 범위 변경은 워커 재진입(impl 재합의) 경로로만. 자동 복구 없음." >&2
  jq -n '{phase:"impl", status:"SCOPE_MANIFEST_CHANGED"}' > "$WORK_DIR/state.json"
  reset_review_checkpoint
  exit 2
fi

# 직전 실행이 기준선 변조로 멈췄으면 복구 전에는 리뷰어·수정자를 부르지 않고, 체크포인트·승인 지문도 계산하지 않는다
if ! require_baseline_guard_resolved; then
  jq -n --arg e "$(jq -r .expected "$BASELINE_GUARD")" '{phase:"impl", status:"SCOPE_BASELINE_CHANGED", expected:$e}' > "$WORK_DIR/state.json"
  reset_review_checkpoint
  exit 2
fi

# 수정자의 codex resume 이 thread id 불일치로 불수용된 채 멈춘 상태(marker 에 표시)면 재개 판정·빠른 검사·모델 호출 전에 같은 사유로 멈춘다.
# 위의 범위 lock·기준선 가드가 먼저다(범위 오류 우선순위 유지) — 그 오류를 복구한 뒤에도 사람이 marker 를 확인하고 치우기 전에는
# 체크포인트가 무엇이든(FIXER_PENDING·NONE·그 밖) 새 attempt·리뷰어 호출·승인 재사용으로 가지 않는다.
fixer_stop_if_any_unaccepted
# Codex App Server backend 의 같은 판정: 수정자 호출 기록이 '완료 여부 불명'(SEND_UNCONFIRMED · RUNNING · UNKNOWN)으로 남아 있으면 여기서 멈춘다.
# 아래 재개 판정은 FIXER_PENDING + 작업 트리 변경을 '수정자가 일부 고친 뒤 죽음'으로 보고 수정자 호출 없이 리뷰어로 넘어간다 — 그 경로는 run_edit_role 을
# 거치지 않으므로 호출 전 게이트(CODEX_TURN_UNCERTAIN)가 걸리지 않는다. turn 이 아직 돌고 있을 수 있는 변경을 리뷰어에게 넘기지 않는다.
codex_app_stop_if_uncertain 'fixer-a*' "재실행" || exit 1
review_resolution_gate

# ---------- 리뷰어 출력 계약 위반 기록 (REVIEW_OUTPUT_INVALID) ----------
# reviews/invalid-review.json: {version, active, status, attempt, round, review(원본 결과 JSON 경로), result_sha256, invocation_id, label, session_key,
#   input{prev_tree, cur_tree, review_base, approval_fingerprint, scope_hash, prev_review, prev_review_sha256, reviewer_contract_version, conventions_sha256,
#         contract_docs_sha256{feature-contract, decisions#USER_DECISION → SHA256 | ABSENT}, fixer_dispositions_sha256?},
#   input_fingerprint, checker_version(진단을 낸 검사기 — 입력 지문에는 들어가지 않는다), errors[{issue_id, field, observed, expected, rule_id}], recorded_at}
# 무효 출력은 APPROVE 도 REQUEST_CHANGES 도 아니다 — 수정자를 부르지 않고, 세션을 수용하지 않으며(codex resume marker·스테이징 그대로),
# 원본 결과·이벤트 로그는 attempt 디렉터리에 그대로 둔다(새 호출은 새 attempt 디렉터리 = 새 이름).
# 이 기록이 active 인 동안 일반 재실행은 리뷰어를 부르지 않는다: 입력 지문·결과 해시가 같으면 현재 검사기로 로컬 재검증하고
# (유효해졌으면 같은 출력을 그대로 이어서 처리, 여전히 무효면 같은 진단), 달라졌으면 명시적 새 리뷰 시도(--new-attempt)를 요구한다.
INVALID_REVIEW="$WORK_DIR/reviews/invalid-review.json"
INVALID_REVIEW_VERSION=1
# 리뷰어 출력 계약 검사·무효 출력 기록(scripts/review-output.sh)
[ -f "$SKILL_DIR/scripts/review-output.sh" ] || { echo "[FAIL] 스크립트 없음: $SKILL_DIR/scripts/review-output.sh (리뷰어 출력 계약 검사·무효 출력 기록) — $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/review-output.sh"
# 저장된 무효 출력이 현재 검사기로 유효해져 그대로 처리하는 중인가. REVALIDATED 로 닫는 것은 **세션 확정과 체크포인트 전환이 모두 끝난 뒤**다 —
# 먼저 닫으면 그 사이(세션 확정 실패 등)에 죽었을 때 재실행이 active 기록을 보지 못하고 새 리뷰 호출(유료)로 간다. 닫기 전까지는 재실행이
# 같은 기록으로 같은 로컬 재검증을 다시 하고(모델 0회) 같은 처리를 이어간다(세션 확정·체크포인트 저장은 멱등).
revalidated_pending=0

attempt=""; round=1; next_step="REVIEWER_PENDING"
prev_review=""; prev_tree=""; prev_fingerprint_issues=""; last_review_round=""
invalid_resume=0; reuse_review=0
review_resume_invalid
if [ "$rr_step" = RESOLVED ]; then
  review_link_resolution
elif [ "$invalid_resume" = 0 ] && [ -f "$RESUME_STATE" ]; then
  review_resume_checkpoint
fi

# native Agent 리뷰어의 Round 1 재실행 pass: Round 1 은 결과를 받기 전까지 체크포인트가 없다(save_review_checkpoint 는 판정 뒤에만). 1차 실행이 attempt 디렉터리를
# 만들고 요청을 발행한 뒤 exit 42 로 나갔으므로, 아래의 "비어 있는 다음 번호" 규칙을 그대로 타면 재실행이 attempt 를 하나 올려 다른 호출 지점이 되고
# 진행 중인 요청과 어긋난다(NATIVE_PENDING_MISMATCH). 진행 중인 요청이 리뷰어의 Round 1 이면 그 요청의 attempt 를 그대로 잇는다 — 새 리뷰 시도를
# 명시한 실행(--new-review-attempt)은 잇지 않는다(그때는 낡은 요청 위에서 새 호출을 하지 않도록 브리지가 멈춘다).
if [ -z "$attempt" ] && [ "$NEW_ATTEMPT" != 1 ] && native_pending_present && [ "$(native_pending_field '.role')" = REVIEWER ]; then
  native_review_label="$(native_pending_field '.slot' | cut -d'|' -f3)"
  case "$native_review_label" in
    impl-review-a[0-9][0-9]-round-01)
      native_review_attempt="$((10#$(printf '%s' "$native_review_label" | sed -E 's/^impl-review-a([0-9]{2})-round-01$/\1/')))"
      if [ -d "$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$native_review_attempt")" ]; then
        attempt="$native_review_attempt"; round=1; next_step="REVIEWER_PENDING"
        echo "[$(date '+%F %T')] 리뷰어 native 요청 진행 중(attempt $attempt round 1) — 같은 attempt 로 호출 지점에 돌아가 결과를 확인한다"
      fi;;
  esac
fi

# 새 attempt를 만들기 전에 검사한다. 같은 native 리뷰의 결과를 받는 두 번째 진입에 한해
# 발행 시 PASS와 현재 입력을 대조한다. 저장 출력·승인 재사용, 다른 round에는 이 근거를 쓰지 않는다.
if [ "$invalid_resume" = 0 ] && [ "$next_step" = REVIEWER_PENDING ]; then
  if [ -n "$attempt" ] && [ "$NEW_ATTEMPT" != 1 ] &&
     native_review_check_current "$(printf 'impl-review-a%02d-round-%02d' "$attempt" "$round")"; then
    fast_check_gated=1
    echo "[$(date '+%F %T')] [fast-check] 동일 native 리뷰의 발행 전 PASS 확인(attempt $attempt round $round) — 검사 명령 추가 실행 없음"
  else
    fast_check_gate "before-review round $round"
  fi
fi

# Phase 4 재진입마다 attempt 디렉터리를 새로 잡아 이전 승인·리뷰 증거를 보존한다 (체크포인트 재개 시엔 기존 attempt 유지)
rr_new_attempt_dir=0
if [ -z "$attempt" ]; then
  attempt=1
  while [ -d "$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$attempt")" ]; do
    attempt=$((attempt + 1))
  done
  rr_new_attempt_dir=1
fi
attempt_tag=$(printf '%02d' "$attempt")
ATTEMPT_DIR="$WORK_DIR/reviews/impl-attempt-$attempt_tag"
mkdir -p "$ATTEMPT_DIR"
echo "리뷰 산출물: $ATTEMPT_DIR (attempt $attempt)"
review_load_resolution_history

# 라운드별 작업 트리 스냅샷은 scripts/lib/runtime.sh 의 snapshot_worktree_tree (tree 객체). 라운드 간 tree 끼리 diff 하면
# "수정자가 실제로 바꾼 것"이 정확히 나온다.
# 리뷰 기준선: 러너가 워커 진입 직전에 기록한 worker-baseline.tree. 없으면(구버전 산출물) HEAD 로 대체하되
# 수정자에게 기준선 없음을 알려 범위 밖 변경 자동 원복을 막는다.
BASELINE_TREE=""
if [ -f "$WORK_DIR/worker-baseline.tree" ]; then
  BASELINE_TREE="$(cat "$WORK_DIR/worker-baseline.tree")"
  git cat-file -e "$BASELINE_TREE^{tree}" 2>/dev/null || { echo "[FAIL] worker-baseline.tree 가 가리키는 tree 객체가 없음: $BASELINE_TREE" >&2; exit 1; }
  echo "리뷰 기준선: 워커 진입 직전 tree $BASELINE_TREE"
else
  echo "[WARN] worker-baseline.tree 없음 — HEAD 를 기준선으로 리뷰한다(피처 이전 미커밋 변경이 diff 에 섞일 수 있음). 범위 밖 변경 자동 원복은 비활성."
fi
REVIEW_BASE="${BASELINE_TREE:-HEAD}"
# 리뷰 diff 범위: feature-scope.json 이 있으면 그 경로만. 같은 working tree 의 다른 세션 변경은 "이번 작업"이 아니다.
scope_pathspecs=()
if feature_scope_valid; then
  # manifest 문자열을 glob 으로 해석하지 않는다 — :(literal) 고정 (디렉터리 접두 매칭은 literal 에서도 유지된다)
  while IFS= read -r ps; do scope_pathspecs+=(":(literal)$ps"); done < <(feature_scope_pathspecs)
  echo "리뷰 범위: feature-scope.json (${#scope_pathspecs[@]} 경로) — 범위 밖 변경은 diff·승인 지문에서 제외"
elif feature_scope_present; then
  echo "[FAIL] feature-scope.json 형식 오류 (version $FEATURE_SCOPE_VERSION, files[] 비어있지 않은 상대 경로)" >&2; exit 1
else
  echo "[WARN] feature-scope.json 없음 — 전체 작업 트리를 리뷰한다(구버전 산출물). 공유 working tree 에서는 다른 세션의 변경이 섞일 수 있다."
fi
scoped_diff() { # args... → git diff args -- <scope>
  if [ "${#scope_pathspecs[@]}" -gt 0 ]; then git diff "$@" -- "${scope_pathspecs[@]}"; else git diff "$@" --; fi
}
# G3(설계 4.6): 역할 호출 전후 정본 sha·원장이 다르면 원복 없이 멈춘다 — 리뷰어·수정자는 둘 다 쓸 수 없다(수정자 disposition 은 이 비교 뒤 러너가 붙인다)
contract_guard_stop() { # role before
  [ "$(contract_guard_snapshot)" != "$2" ] || return 0
  echo "[STOP] CONTRACT_TAMPERED: $1 호출 중 계약 정본($CONTRACT_FILE) 또는 원장($DECISIONS_JOURNAL)이 바뀌었다(전: $2 / 후: $(contract_guard_snapshot)). 역할은 정본·원장을 직접 쓸 수 없다 — 자동 원복 없음, 호출 전 상태로 되돌린 뒤 재실행" >&2
  stop_with 2 CONTRACT_TAMPERED --arg role "$1" --arg before "$2" --arg after "$(contract_guard_snapshot)"
}
stop_with() { # exit-code status [extra jq assignments]  — 사용자·문서 단계로 넘기는 종료. 체크포인트는 초기화
  local rc="$1" status="$2"; shift 2
  jq -n --arg a "$attempt" --arg s "$status" "$@" '{phase:"impl", status:$s, attempt:($a|tonumber)} + $ARGS.named | del(.a, .s)' > "$WORK_DIR/state.json"
  reset_review_checkpoint
  close_revalidated_review   # 재검증으로 수용한 리뷰가 사용자 반환으로 끝난 경우 — 체크포인트 전환(초기화) 뒤에 닫는다
  exit "$rc"
}

review_revalidate_stored

# 저장된 리뷰 출력을 재사용하는 재개(리뷰어 0회)도 검사를 지난 코드에만 적용한다 — 위에서 이미 검사한 실행은 다시 하지 않는다
if [ "$next_step" = REVIEWER_PENDING ] && [ "$fast_check_gated" = 0 ]; then
  fast_check_gate "before-review round $round (stored output)"
fi

while [ "$round" -le $((MAX_IMPL_ROUNDS + 1)) ]; do
  tag=$(printf '%02d' "$round")
  review="$ATTEMPT_DIR/reviewer-round-$tag.json"

  if [ "$next_step" = "REVIEWER_PENDING" ]; then
    echo "=== Impl Round $round/$((MAX_IMPL_ROUNDS + 1)) : 리뷰어 리뷰 ==="
    review_readonly_turn

    # 승인은 verdict 와 issues 가 일치할 때만 인정 (조건부 스키마는 validate_review_output 이 강제) — 저장된 출력을 재사용한 경우에도
    # 아래 승인 지문 재확인을 그대로 거친다(재개 판정이 입력 지문에 승인 지문을 포함해 대조했다)
    if [ "$verdict" = "APPROVE" ]; then
      current_fingerprint=$(compute_approval_fingerprint)
      if [ "$current_fingerprint" != "$review_fingerprint" ]; then
        echo "[FAIL] 리뷰 도중 작업 트리가 변경됨 — 리뷰되지 않은 변경은 승인할 수 없음. 재실행 필요." >&2
        exit 1
      fi
      if [ "$(review_attempt_docs_json "$ATTEMPT_DIR" approval)" != "$review_docs" ]; then
        echo "[FAIL] 리뷰 도중 계약 문서(request/design/implementation/approach·사용자 결정·conventions.md)가 변경됨 — 다른 계약에 대한 리뷰는 승인할 수 없음. 재실행 필요." >&2
        exit 1
      fi
      echo "=== 구현 리뷰 승인 (round $round) ==="
      # 승인된 것은 '리뷰 입력 스냅샷' 상태다 — Phase 4 진입·커밋 직전에 verify_approved_fingerprint 로 검증
      printf '%s\n' "$review_fingerprint" | tee "$ATTEMPT_DIR/approved.fingerprint" > "$WORK_DIR/approved.fingerprint"
      # 승인도 체크포인트로 남긴다 — 러너가 다음 stage 를 기록하기 전에 죽어도 트리가 그대로면 리뷰어를 다시 부르지 않는다
      save_review_checkpoint "$attempt" "$round" APPROVE "$review" "$cur_tree" "$review_fingerprint" "$review_docs"
      close_revalidated_review
      jq -n --arg r "$round" --arg a "$attempt" '{phase:"impl", status:"APPROVE", rounds:($r|tonumber), attempt:($a|tonumber)}' > "$WORK_DIR/state.json"
      exit 0
    fi

    # DOC_GAP: 구현 중 드러난 solution-shape 미결정 — 사용자 판단이다. 수정자도 impl 재합의도 부르지 않고 리뷰 전체를 체크포인트(doc-gap-resume.json,
    # source tree 포함)한 뒤 사용자에게 돌려보낸다. 같은 리뷰의 FIX_CODE 는 사용자가 답한 뒤 review-gap 워커 1회가 DOC_GAP 결정과 함께 처리한다
    # (수정자를 먼저 돌리지 않는다). exit 3 = 러너가 NEED_USER(REVIEW_DOC_GAP) 로 반환.
    doc_ids=$(jq -r '[.issues[] | select(.action=="DOC_GAP") | .id] | join(",")' "$review")
    if [ -n "$doc_ids" ]; then
      doc_gap_record_review "$review" "$attempt" "$round" "$cur_tree" || { echo "[FAIL] doc-gap-resume.json 기록 실패" >&2; exit 1; }
      echo "[STOP] 리뷰어 DOC_GAP($doc_ids) — 사용자 결정 필요. gap key $(doc_gap_field '[.gaps[].key] | join(", ")')의 답은 러너의 --apply-decision으로 적용한다. 부분 기록은 --record-decision을 사용한다." >&2
      jq -r '.issues[] | select(.action=="DOC_GAP") | "  [\(.id)] \(.user_question)\n      선택지: \(.options | join(" | "))"' "$review" >&2
      stop_with 3 DOC_GAP --arg issues "$doc_ids" --arg review "$review"
    fi

    # OUT_OF_SCOPE_CHANGE: 자동 원복 금지. 같은 working tree 에서 다른 세션이 만든 변경일 수 있고 git 은 변경 소유자를
    # 기록하지 않는다 — worker-baseline.tree 는 시점 기준선이지 소유권 증거가 아니다. 파일을 건드리지 않고 보존한 채 중단.
    foreign_ids=$(jq -r '[.issues[] | select(.category=="OUT_OF_SCOPE_CHANGE") | .id] | join(",")' "$review")
    if [ -n "$foreign_ids" ]; then
      echo "[STOP] 범위 밖 변경 감지($foreign_ids). 다른 세션 작업일 수 있으므로 자동 원복하지 않고 현재 내용을 보존한 채 중단." >&2
      jq -r '.issues[] | select(.category=="OUT_OF_SCOPE_CHANGE") | "  [\(.id)] \(.code_refs | join(", "))"' "$review" >&2
      stop_with 2 FOREIGN_WORKTREE_CHANGE --arg issues "$foreign_ids" --arg review "$review"
    fi

    # 교착 감지: 이슈 '내용'까지 동일한 집합이 2라운드 연속이면 두 번째 수정자를 부르지 않고 사람에게
    # (같은 id 라도 code_refs/required_outcome 이 달라지면 진전 중으로 본다)
    ids=$(jq -r '[.issues[].id] | sort | join(",")' "$review")
    fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$review")
    if [ "$fingerprint_issues" = "$prev_fingerprint_issues" ]; then
      review_escalation_record DEADLOCK "$review" "$attempt" "$round" "$cur_tree" || { echo "[FAIL] review-escalation-resume.json 기록 실패" >&2; exit 1; }
      echo "[STOP] 동일 이슈($ids)가 내용 변화 없이 2라운드 연속 반복됨. 사용자 판단 필요. $(review_escalation_detail)" >&2
      stop_with 2 DEADLOCK --arg issues "$ids" --arg review "$review" --arg escalation_id "$(review_escalation_field '.escalation_id')"
    fi
    prev_fingerprint_issues="$fingerprint_issues"
    prev_review="$review"
    prev_tree="$cur_tree"
    last_review_round="$round"

    # 마지막 검증 라운드였다면 수정 없이 종료 (수정은 항상 재검증 대상이어야 함)
    [ "$round" -le "$MAX_IMPL_ROUNDS" ] || break

    # 리뷰 완료 → 수정자 호출 '전에' 체크포인트. 수정자가 실패하면 이 상태가 남아 재실행이 같은 리뷰 JSON 으로 수정자만 다시 부른다.
    next_step="FIXER_PENDING"
    save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$(compute_fixer_resume_fingerprint)"
    close_revalidated_review
  fi # REVIEWER_PENDING

  if [ "$next_step" = "FIXER_PENDING" ]; then
    review_fixer_turn
    # 수정자 성공(또는 변경 있음 + rc 불일치) → 다음 라운드 리뷰 대기 상태로 전환
    round=$((round + 1))
    next_step="REVIEWER_PENDING"
    save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$(compute_fixer_resume_fingerprint)"
    # 수정자가 바꾼 코드는 다음 리뷰어 호출 전에 빠른 검사를 다시 지난다. 체크포인트(다음 라운드 REVIEWER_PENDING)를 남긴 뒤에 검사하므로
    # 위반으로 멈춰도 재실행이 수정자를 다시 부르지 않고 검사부터 한다.
    # Unit 정적 검사 증거가 먼저다(국소·저렴 — 낡았으면 exit 7 로 러너가 재검증한 뒤 돌아와 빠른 검사 → 리뷰어 순서로 간다).
    unit_check_evidence_gate "after-fixer round $round"
    fast_check_gate "after-fixer round $round"
  fi # FIXER_PENDING
done

[ -n "$prev_review" ] || { echo "[FAIL] 라운드 한도에 닿았는데 마지막 리뷰가 없다(체크포인트 round $round)" >&2; exit 1; }
review_escalation_record MAX_ROUNDS_EXCEEDED "$prev_review" "$attempt" "${last_review_round:-$((round - 1))}" "$prev_tree" || { echo "[FAIL] review-escalation-resume.json 기록 실패" >&2; exit 1; }
echo "[STOP] $MAX_IMPL_ROUNDS 라운드 내 승인 실패. $(review_escalation_detail)" >&2
stop_with 2 MAX_ROUNDS_EXCEEDED --arg review "$prev_review" --arg escalation_id "$(review_escalation_field '.escalation_id')"
