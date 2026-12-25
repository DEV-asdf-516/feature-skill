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

# ---------- round/substep 단위 체크포인트 ----------
# 러너의 run-state.json 은 stage(review) 까지만 기억한다. 리뷰어가 REQUEST_CHANGES 를 정상 출력한 뒤
# 수정자 호출이 실패(모델 ID 오류 등)하면, 재실행이 리뷰어를 다시 부르지 않고 같은 리뷰 JSON 으로
# 수정자만 재시도하도록 attempt/round/다음 단계를 별도 파일에 남긴다.
#   next_step: REVIEWER_PENDING | FIXER_PENDING | APPROVE | REVIEW_OUTPUT_INVALID(무효 출력 대기 — 판정은 reviews/invalid-review.json) | NONE(초기화됨 — 새 attempt 로 시작)
# worktree_fingerprint: FIXER_PENDING/REVIEWER_PENDING 에서는 작업 트리+계약 정본+원장 지문(compute_fixer_resume_fingerprint) —
# 재개 시 달라졌으면 수정자가 일부 고친 뒤 죽은 것이므로 같은 수정을 반복하지 않고 다음 리뷰 라운드로 간다.
# APPROVE 에서는 범위 지문(compute_approval_fingerprint = feature-scope 범위, 없으면 작업 트리 전체) — 같고 리뷰가 실제 APPROVE 일 때만 승인을 재사용한다.
# checker_version: 이 체크포인트를 쓴 루프 검사기 버전(scripts/lib/runtime.sh REVIEW_CHECKER_VERSION). APPROVE 재사용 때 현재와 다르면(필드 없는 옛 체크포인트 포함)
# 저장된 승인 출력을 현재 검사기로 로컬 재검증(모델 0회)한 뒤에만 재사용한다 — 통과하면 버전을 갱신하고, 무효면 새 attempt 로 리뷰한다.
# contract_docs_sha256(APPROVE 만): 그 리뷰가 기준으로 읽은 계약 문서의 내용 지문(scripts/lib/contract/review.sh review_contract_docs_json approval). 승인 재사용은 작업 트리 지문뿐 아니라
# 이 값도 현재와 같아야 한다 — 코드가 그대로여도 계약 문서·사용자 결정·conventions.md 가 바뀌었으면 과거 APPROVE 를 재사용하지 않고 새 attempt 로 리뷰한다(필드 없는 옛 체크포인트 포함).
RESUME_STATE="$WORK_DIR/review-impl.json"
save_review_checkpoint() { # attempt round next_step review tree worktree_fingerprint [contract_docs_json — APPROVE 만]
  jq -n --argjson version "$REVIEW_CHECKPOINT_VERSION" --argjson contract_version "$REVIEWER_CONTRACT_VERSION" --argjson checker_version "$REVIEW_CHECKER_VERSION" \
    --argjson attempt "$1" --argjson round "$2" \
    --arg next_step "$3" --arg review "${4:-}" --arg tree "${5:-}" --arg worktree_fingerprint "${6:-}" --argjson docs "${7:-null}" \
    --arg now "$(date '+%FT%T%z')" \
    '{version:$version, contract_version:$contract_version, checker_version:$checker_version, attempt:$attempt, round:$round, next_step:$next_step,
      review:$review, tree:$tree, worktree_fingerprint:$worktree_fingerprint, contract_docs_sha256:$docs, updated_at:$now}' \
    > "$RESUME_STATE.tmp" && mv "$RESUME_STATE.tmp" "$RESUME_STATE"
}
# 사용자 판단으로 넘어가는 종료(DEADLOCK/MAX_ROUNDS/DOC_GAP)는 코드나 문서가 바뀐 뒤 재진입하므로
# 라운드 중간이 아니라 새 attempt 의 Round 1 부터 시작해야 한다 — 체크포인트를 초기 상태로 되돌린다(파일 삭제 대신 덮어쓰기).
reset_review_checkpoint() { save_review_checkpoint "${attempt:-0}" 0 NONE "" "" ""; }

# 위반 사유(없으면 빈 출력): disposition 파일 검증(contract_dispositions_records — 디자이너와 같은 검사). out-records 에 원장 레코드를 쓴다.
fixer_dispositions_violation() { # dispositions-file review-file round out-records
  local tmp ids rc=0 diags
  tmp="$ATTEMPT_DIR/.fixer-dispositions-check"; mkdir -p "$tmp" || return 1
  : > "$tmp/diags"
  ids="$(jq -c '[.issues[].id]' "$2")" || return 1
  [ -f "$1" ] || { printf '%s 이 없어졌다' "$1"; return 0; }
  contract_dispositions_records FIXER review "$3" "$ids" "$1" "$4" "$tmp/diags" "$tmp" "$attempt" || rc=$?
  [ "$rc" -eq 0 ] || return 1
  diags="$(jq -c '.' "$tmp/diags" | awk 'NR <= 20' | paste -sd' ' -)"
  [ -z "$diags" ] || printf '수정자 disposition 파일(%s)이 계약에 맞지 않는다: %s' "$1" "$diags"
}
# 수정자 disposition 의 원장 반영(설계 4.7): 그 라운드 파일을 검증해 원장에 정확히 한 번 붙인다. 앞선 실행이 이 라운드의 검증된 레코드(.accepted.jsonl)를 이미 원장에 붙인 뒤 중단됐으면 다시 붙이지 않는다.
# 검증에 실패한 파일의 판정은 원장에도 리뷰 입력에도 들어가지 않는다. 실패는 1.
fixer_dispositions_commit() { # round review-file
  local tag file records why
  tag=$(printf '%02d' "$1"); file="$ATTEMPT_DIR/fixer-dispositions-round-$tag.jsonl"; records="${file%.jsonl}.accepted.jsonl"
  if [ -s "$records" ] && [ -f "$DECISIONS_JOURNAL" ] && [ -z "$(grep -vxFf "$DECISIONS_JOURNAL" "$records")" ]; then return 0; fi
  why="$(fixer_dispositions_violation "$file" "$2" "$1" "$records.tmp")" || { echo "[FAIL] 수정자 disposition 파일 검사 실패" >&2; return 1; }
  [ -z "$why" ] || { echo "[FAIL] $why — 원장에 붙이지 않았다(체크포인트 FIXER_PENDING 그대로). 파일을 확인한 뒤 재실행" >&2; return 1; }
  { mv "$records.tmp" "$records" && contract_journal_append "$records"; } || { echo "[FAIL] 수정자 판정을 원장에 붙이지 못함($DECISIONS_JOURNAL)" >&2; return 1; }
}

# 수정자 세션 불수용 중단: codex resume 의 이벤트 thread id 가 원장과 달라 어댑터(run_edit_role)가 결과를 받지 않았다.
# 일반 CLI 비정상 종료(rc≠0 + 범위 안 변경 → 리뷰어가 partial fix 로 판정)와 다르다 — 변경이 어느 스레드의 것인지 모르므로
# 세션 수용(role_session_accept 는 marker 를 무조건 지운다)·다음 리뷰로 가지 않는다. 변경·marker·체크포인트(FIXER_PENDING)를 그대로 두고 exit 1
# (자동 원복·자동 재호출·stop_with 초기화 없음). 사유는 marker 자체에 남긴다(unaccepted) — 뒤쪽 CLI 판정과 다음 실행의 재개 판정이 같은 사실을 봐야 한다.
# config.sh 는 설치가 덮어쓰지 않는 파일이므로 이 판정은 config.sh 헬퍼가 아니라 이 스크립트에 둔다(런타임 계약 표식 불변).
fixer_marker_mark_unaccepted() { # marker reason
  jq --arg r "$2" --arg now "$(date '+%FT%T%z')" '.unaccepted=$r | .unaccepted_at=$now' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
fixer_marker_stop_if_unaccepted() { # marker where
  local why key
  [ -f "$1" ] || return 0
  why="$(jq -r '.unaccepted // ""' "$1" 2>/dev/null)"
  [ -n "$why" ] || return 0
  key="$(jq -r '.key // ""' "$1" 2>/dev/null)"
  echo "[STOP] $why: 수정자 codex resume(${key:-?}, $2)의 결과가 불수용됨 — 이벤트 thread id 가 세션 원장과 다르다. 작업 트리 변경은 원복하지 않고 보존하며, 세션 수용·리뷰어 호출 없이 중단한다(일반 CLI_EXIT_STATUS_MISMATCH 복구 대상이 아님). 이벤트 로그($WORK_DIR/reviews/impl-attempt-*/fixer-round-*.raw.events.jsonl)와 변경을 확인한 뒤 $1 를 치우고 재실행 — 그 전의 재실행은 모델 호출 0회로 같은 사유로 멈춘다." >&2
  exit 1
}
fixer_session_stop_if_unaccepted() { # session_key where
  fixer_marker_stop_if_unaccepted "$(codex_resume_marker "$1")" "$2"
}
# 재실행 진입 판정: 불수용 표시가 남은 수정자 marker 가 하나라도 있으면 체크포인트 상태와 무관하게 멈춘다.
# 체크포인트(FIXER_PENDING)에 기대지 않는다 — 같은 수정자 호출이 범위 위반 등 다른 게이트에도 걸리면 stop_with 가 체크포인트를 NONE 으로 초기화하고,
# 그 오류만 복구한 재실행은 새 attempt·리뷰어로 넘어가 확인되지 않은 스레드의 변경을 승인할 수 있다. marker 가 유일한 사실 원천이다.
fixer_stop_if_any_unaccepted() {
  local m
  for m in "$WORK_DIR"/.session-fixer-a*.resume-pending.json; do   # codex_resume_marker 의 경로 규칙(.session-<key>.resume-pending.json), key = fixer-a<attempt>
    fixer_marker_stop_if_unaccepted "$m" "재실행"   # glob 불일치(파일 없음)는 -f 검사에서 걸러진다
  done
}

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

# ---------- 사용자 리뷰 결정 대기·수용 상태 (모델 호출 전) ----------
# 체크포인트가 NONE 이어도 대기 중인 결정이 있으면 새 유료 attempt 를 열지 않는다 — 러너 밖에서 이 루프만 실행해도 같은 게이트다.
review_stop() { # status
  jq -n --arg s "$1" --arg id "$(review_escalation_field '.escalation_id' 2>/dev/null)" '{phase:"impl", status:$s, escalation_id:$id}' > "$WORK_DIR/state.json"
  exit 2
}
require_review_resolution_guard_resolved || review_stop REVIEW_RESOLUTION_TAMPERED
rr_step="$(review_escalation_step)"; rr_new_attempt_used=0
if [ "$rr_step" = CORRUPT ]; then
  echo "[STOP] REVIEW_ESCALATION_CORRUPT: $(review_escalation_corrupt_detail)" >&2
  review_stop REVIEW_ESCALATION_CORRUPT
fi
if [ "$NEW_ATTEMPT" = 1 ] && review_escalation_open; then
  echo "[$(date '+%F %T')] 명시적 새 리뷰 시도(--new-attempt) — 리뷰 결정 대기($(review_escalation_field '.escalation_id'), $rr_step)를 SUPERSEDED 로 닫고 새 attempt Round 1 부터 리뷰"
  review_escalation_supersede "explicit new review attempt" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
  rr_step=SUPERSEDED; rr_new_attempt_used=1
fi
case "$rr_step" in
  WAITING_USER)
    echo "[STOP] REVIEW_ESCALATION: 리뷰 결정 대기 중 — 리뷰어·수정자를 부르지 않는다. $(review_escalation_detail)" >&2
    review_stop REVIEW_ESCALATION;;
  CONTRACT_CHANGE_PENDING)
    if [ -z "$(review_escalation_drift contract)" ]; then
      echo "[STOP] REVIEW_CONTRACT_CHANGE_PENDING: 사용자가 CONTRACT_CHANGE 로 답했지만 계약 입력이 아직 그대로다 — 계약을 바꾼 뒤 재실행(기존 재합의 경로)" >&2
      review_stop REVIEW_CONTRACT_CHANGE_PENDING
    fi
    review_escalation_supersede "contract changed after CONTRACT_CHANGE" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
    rr_step=SUPERSEDED;;
  RESOLVED)
    rr_drift="$(review_escalation_drift)"
    if [ -n "$rr_drift" ]; then
      echo "[STOP] REVIEW_RESOLUTION_STALE: 수용한 리뷰 결정($(review_escalation_field '.escalation_id'))을 새 attempt 에 잇기 전에 전제가 바뀌었다: $(printf '%s' "$rr_drift" | paste -sd, -) — 다른 소스·계약에 적용하지 않는다. 되돌리거나 --new-attempt" >&2
      review_stop REVIEW_RESOLUTION_STALE
    fi;;
esac

# ---------- 프로젝트 빠른 검사 게이트 (선택 — FAST_CHECK_CMD 미설정이면 생략 로그만) ----------
# 리뷰어 호출(또는 저장된 리뷰 출력·승인 재사용) 직전에 한 번 부른다. 통과·미설정이면 돌아오고, 규칙 위반은 exit 5, 실행 오류는 exit 6 으로 끝낸다.
# 리뷰 체크포인트는 건드리지 않는다 — 이 중단은 리뷰 결과가 아니므로 리뷰 JSON 을 만들지 않고, 수정자(리뷰 JSON 이 입력 계약이다)도 부르지 않는다.
# 재실행은 같은 체크포인트로 돌아와 검사부터 다시 한다(코드가 바뀌었으면 기존 재개 규칙이 새 attempt Round 1 로 보낸다).
# 실행 오류를 위반으로 보내지 않는다: 도구가 못 돈 것을 코드 수정으로 풀 수 없고, 검사가 코드를 바꿨으면 그 진단은 지금의 코드에 대한 것이 아니다.
fast_check_gated=0
fast_check_gate() { # label
  local fc_rc=0
  fast_check_gated=1
  fast_check_run "$1" || fc_rc=$?
  case "$fc_rc" in
    0|10) return 0;;
    20)
      echo "[STOP] FAST_CHECK_VIOLATION: 프로젝트 빠른 검사가 규칙 위반을 보고함($1) — 리뷰어를 부르지 않았다. 진단 원본: $FAST_CHECK_LOG, 기록: $FAST_CHECK_RECORD" >&2
      jq -n --arg label "$1" --arg log "$FAST_CHECK_LOG" --arg record "$FAST_CHECK_RECORD" --arg rc "$FAST_CHECK_EXIT_CODE" \
        '{phase:"impl", status:"FAST_CHECK_VIOLATION", label:$label, log:$log, record:$record, exit_code:($rc|tonumber)}' > "$WORK_DIR/state.json"
      exit 5;;
    30)
      echo "[STOP] FAST_CHECK_ERROR($FAST_CHECK_KIND): 프로젝트 빠른 검사를 끝까지 실행하지 못했다($1) — $FAST_CHECK_DETAIL. 성공·생략·규칙 위반 어느 것으로도 처리하지 않았고 리뷰어·수정자를 부르지 않았다. 로그: $FAST_CHECK_LOG, 기록: $FAST_CHECK_RECORD" >&2
      jq -n --arg label "$1" --arg log "$FAST_CHECK_LOG" --arg record "$FAST_CHECK_RECORD" --arg rc "$FAST_CHECK_EXIT_CODE" --arg kind "$FAST_CHECK_KIND" --arg detail "$FAST_CHECK_DETAIL" \
        '{phase:"impl", status:"FAST_CHECK_ERROR", kind:$kind, detail:$detail, label:$label, log:$log, record:$record, exit_code:($rc|tonumber)}' > "$WORK_DIR/state.json"
      exit 6;;
    *) echo "[FAIL] 프로젝트 빠른 검사 헬퍼 실패(스냅샷·기록 불가, rc $fc_rc) — 검사 결과를 알 수 없으므로 진행하지 않는다" >&2; exit 1;;
  esac
}

# ---------- 수정자 뒤 Unit 정적 검사 증거 확인 (선택 — UNIT_CHECK_CMD 미설정·구현 단위 없음이면 아무것도 하지 않는다) ----------
# 수정자가 이미 검사한 unit 의 코드를 고쳤으면, 다음 리뷰어(유료)를 부르기 전에 러너에게 돌려보내 그 unit 의 검사만 다시 돌리게 한다(exit 7).
# 여기서는 판정만 한다(지문 비교 — 검사 명령·모델 0회). 재검증·위반 처리(UNIT_CHECK_STALE_VIOLATION)는 러너의 기존 경로(unit_checks_refresh) 하나뿐이다 —
# 새 루프·새 한도가 아니다. 체크포인트(다음 라운드 REVIEWER_PENDING)를 남긴 뒤에 부르므로 돌아온 실행은 수정자를 다시 부르지 않는다.
# 이 판정이 없어도 러너가 verify 진입에서 같은 재검증을 하므로 안전성은 같다 — 차이는 위반 코드에 리뷰어 호출 1회를 쓰느냐뿐이다.
unit_check_evidence_gate() { # label
  declare -F unit_check_evidence_current >/dev/null || return 0
  { [ -f "$UNITS_MANIFEST_LOCK" ] && unit_check_configured; } || return 0
  local u tree
  tree="$(snapshot_worktree_tree)" || { echo "[FAIL] 작업 트리 스냅샷 실패(Unit 정적 검사 증거 확인, $1)" >&2; exit 1; }
  for u in $(unit_ids); do
    unit_check_evidence_current "$u" "$tree" && continue
    echo "[STOP] UNIT_CHECK_EVIDENCE_STALE: unit $u 의 Unit 정적 검사 증거가 지금의 코드에 대한 것이 아니다($UNIT_CHECK_EVIDENCE_WHY, $1) — 리뷰어를 부르지 않고 러너로 돌아가 검사부터 다시 한다" >&2
    jq -n --arg label "$1" --arg unit "$u" --arg why "$UNIT_CHECK_EVIDENCE_WHY" \
      '{phase:"impl", status:"UNIT_CHECK_EVIDENCE_STALE", label:$label, unit:$unit, why:$why}' > "$WORK_DIR/state.json"
    exit 7
  done
}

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
if invalid_review_active; then
  if [ "$NEW_ATTEMPT" = 1 ]; then
    # 명시적 새 리뷰 시도: 무효 기록을 닫고(보존) 새 attempt Round 1 로. 이전 attempt 의 미수용 세션 key 는 다시 쓰이지 않는다(marker·스테이징은 건드리지 않는다).
    echo "[$(date '+%F %T')] 명시적 새 리뷰 시도(--new-attempt) — 무효 출력 기록(attempt $(invalid_review_field '.attempt') round $(invalid_review_field '.round'))을 닫고 새 attempt Round 1 부터 리뷰"
    invalid_review_close SUPERSEDED "explicit new review attempt" || { echo "[FAIL] invalid-review.json 갱신 실패" >&2; exit 1; }
    save_review_checkpoint "$(invalid_review_field '.attempt')" 0 NONE "" "" ""
  else
    invalid_resume=1
    attempt="$(invalid_review_field '.attempt')"; round="$(invalid_review_field '.round')"
    prev_review="$(invalid_review_field '.input.prev_review')"; prev_tree="$(invalid_review_field '.input.prev_tree')"
  fi
elif [ "$NEW_ATTEMPT" = 1 ] && [ "$rr_new_attempt_used" = 0 ]; then
  echo "[WARN] --new-attempt 지정됐지만 대기 중인 REVIEW_OUTPUT_INVALID 기록이 없음 — 무시하고 일반 재개 규칙을 따른다"
fi
# 수용된 리뷰 결정 → 새 attempt 연결. 원본 리뷰를 직전 리뷰로(이름이 reviewer-round-NN 이 아니다 — 리뷰어가 이 attempt 에서 낸 출력이 아니므로 승인 근거가 되지 않는다),
# FIX 이슈만 담은 수정자 입력을 따로 둔다. 연결 기록 → 체크포인트 → CONSUMED 순서라 중간에 멈춘 재실행은 같은 attempt 를 다시 잇는다(결정 재소비 없음).
if [ "$rr_step" = RESOLVED ]; then
  rr_id="$(review_escalation_field '.escalation_id')"
  for rr_d in "$WORK_DIR"/reviews/impl-attempt-*; do
    if [ "$(jq -r '.escalation_id // ""' "$rr_d/$REVIEW_RESOLUTION_LINK" 2>/dev/null)" = "$rr_id" ]; then attempt="$((10#${rr_d##*impl-attempt-}))"; fi
  done
  if [ -z "$attempt" ]; then
    attempt=1
    while [ -d "$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$attempt")" ]; do attempt=$((attempt + 1)); done
  fi
  rr_dir="$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$attempt")"
  prev_review="$(review_escalation_field '.review')"; prev_tree="$(review_escalation_field '.tree')"
  rr_fix_ids="$(jq -c '.resolution.fix_ids' "$REVIEW_ESCALATION")"
  if [ ! -f "$rr_dir/$REVIEW_RESOLUTION_LINK" ]; then
    mkdir -p "$rr_dir" || exit 1
    rr_fixer=""
    if [ "$(jq 'length' <<< "$rr_fix_ids")" -gt 0 ]; then
      rr_fixer="$rr_dir/$REVIEW_RESOLUTION_FIXER_INPUT"
      jq --argjson ids "$rr_fix_ids" --argjson e "$(review_resolution_ledger_entry "$rr_id")" '
        .issues |= [.[] | .id as $i | select($ids | index([$i]) != null) | ($e.resolutions[] | select(.issue_id == $i)) as $r
          | . + {user_resolution:{action:"FIX", note:$r.note, note_status:"비규범 참고 — required_outcome·REQUIRED·material 계약을 바꾸지 않는다"}}]' \
        "$prev_review" > "$rr_fixer.tmp" && mv "$rr_fixer.tmp" "$rr_fixer" || { echo "[FAIL] 리뷰 결정의 수정자 입력 기록 실패" >&2; exit 1; }
    fi
    jq -n --slurpfile p "$REVIEW_ESCALATION" --arg fixer "$rr_fixer" --arg fixer_sha "$([ -z "$rr_fixer" ] || sha256_stdin < "$rr_fixer")" --arg now "$(date '+%FT%T%z')" \
      '$p[0] as $p | {version:1, escalation_id:$p.escalation_id, resolution_sha256:$p.resolution.resolution_sha256, source_review:$p.review, source_review_sha256:$p.review_sha256,
        source_tree:$p.tree, source_attempt:$p.attempt, source_round:$p.round, fix_ids:$p.resolution.fix_ids, dispute_ids:$p.resolution.dispute_ids,
        fixer_review:$fixer, fixer_review_sha256:$fixer_sha, linked_at:$now}' > "$rr_dir/$REVIEW_RESOLUTION_LINK.tmp" \
      && mv "$rr_dir/$REVIEW_RESOLUTION_LINK.tmp" "$rr_dir/$REVIEW_RESOLUTION_LINK" || { echo "[FAIL] 리뷰 결정 연결 기록 실패" >&2; exit 1; }
  fi
  if [ "$(jq 'length' <<< "$rr_fix_ids")" -gt 0 ]; then round=1; next_step=FIXER_PENDING; else round=2; next_step=REVIEWER_PENDING; fi
  save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$(compute_fixer_resume_fingerprint)"
  review_escalation_set '.next_step="CONSUMED" | .consumed={attempt:$a, at:$now_}' --argjson a "$attempt" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
  prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
  echo "[$(date '+%F %T')] 사용자 리뷰 결정($rr_id: FIX $(jq -r 'join(",")' <<< "$rr_fix_ids"), DISPUTE $(review_escalation_field '.resolution.dispute_ids | join(",")')) → attempt $attempt round $round / $next_step (검증자·디자이너·워커 호출 없음)"
elif [ "$invalid_resume" = 0 ] && [ -f "$RESUME_STATE" ]; then
  if ! jq -e --argjson cv "$REVIEW_CHECKPOINT_VERSION" '.version==$cv' "$RESUME_STATE" >/dev/null 2>&1; then
    # 포맷 버전이 다르면 지문의 의미가 다르다 — 비교하지 않고 새 attempt 부터 (건너뛰기 오판 방지)
    echo "[WARN] 리뷰 체크포인트 포맷 버전 불일치(현재 $REVIEW_CHECKPOINT_VERSION) — 새 attempt 로 Round 1 부터 리뷰"
  elif jq -e --argjson v "$REVIEWER_CONTRACT_VERSION" '.contract_version==$v' "$RESUME_STATE" >/dev/null 2>&1; then
    ck_attempt="$(jq -r '.attempt' "$RESUME_STATE")"
    ck_round="$(jq -r '.round' "$RESUME_STATE")"
    ck_step="$(jq -r '.next_step' "$RESUME_STATE")"
    ck_review="$(jq -r '.review // ""' "$RESUME_STATE")"
    ck_tree="$(jq -r '.tree // ""' "$RESUME_STATE")"
    ck_wt_fp="$(jq -r '.worktree_fingerprint // ""' "$RESUME_STATE")"
    cur_wt_fp="$(compute_approval_fingerprint)"
    cur_fix_fp="$(compute_fixer_resume_fingerprint)"
    ck_dir="$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "${ck_attempt:-0}")"
    refs_ok=1
    if [ "$ck_round" -gt 1 ] 2>/dev/null || [ "$ck_step" = FIXER_PENDING ]; then
      { [ -f "$ck_review" ] && [ -n "$ck_tree" ] && git cat-file -e "$ck_tree" 2>/dev/null; } || refs_ok=0
    fi
    case "$ck_step" in
      APPROVE)
        # 트리 지문 일치 + 리뷰 파일이 해당 attempt/round 의 실제 APPROVE 리뷰(현재 계약)일 때만 재사용
        approve_ok=0
        if [ "$ck_wt_fp" = "$cur_wt_fp" ] && [ "$ck_review" = "$ck_dir/reviewer-round-$(printf '%02d' "${ck_round:-0}").json" ] \
           && valid_impl_approve_review "$ck_review" && ! review_approval_docs_current "$RESUME_STATE"; then
          echo "[$(date '+%F %T')] 작업 트리는 승인 당시와 같지만 계약 문서(request/design/implementation/approach·사용자 결정·conventions.md)가 승인 당시와 다르다 — 그 APPROVE 는 다른 계약에 대한 승인이므로 재사용하지 않는다"
        elif [ "$ck_wt_fp" = "$cur_wt_fp" ] && [ "$ck_review" = "$ck_dir/reviewer-round-$(printf '%02d' "${ck_round:-0}").json" ] \
           && valid_impl_approve_review "$ck_review"; then
          approve_ok=1
          if ! jq -e --argjson kv "$REVIEW_CHECKER_VERSION" '.checker_version==$kv' "$RESUME_STATE" >/dev/null 2>&1; then
            # 이 승인은 다른(또는 기록되지 않은) 검사기 버전이 통과시켰다 — 그대로 믿지 않고 저장된 출력을 현재 검사기로 재검증한다(모델 0회).
            # APPROVE 는 issues 가 0개여야 하므로 직전 리뷰·tree 없이도 판정이 같다(issue 가 하나라도 있으면 VERDICT_INCONSISTENT).
            ck_errors="$(validate_review_output "$ck_review" "$ck_round" "" "" "$ck_tree")" || { echo "[FAIL] 승인 출력 재검증 실행 실패(검사기 오류): $ck_review" >&2; exit 1; }
            if [ "$(jq 'length' <<< "$ck_errors")" -gt 0 ]; then
              echo "[WARN] 기존 승인 출력이 현재 검사기(v$REVIEW_CHECKER_VERSION, 체크포인트 v$(jq -r '.checker_version // "없음"' "$RESUME_STATE"))로는 무효 — 승인을 재사용하지 않는다"
              print_review_errors "$ck_errors"
              approve_ok=0
            else
              echo "[$(date '+%F %T')] 기존 승인 출력을 현재 검사기(v$REVIEW_CHECKER_VERSION)로 로컬 재검증 — 유효(리뷰어 호출 없음), 체크포인트의 검사기 버전 갱신"
              save_review_checkpoint "$ck_attempt" "$ck_round" APPROVE "$ck_review" "$ck_tree" "$ck_wt_fp" "$(jq -c '.contract_docs_sha256' "$RESUME_STATE")"
            fi
          fi
        fi
        if [ "$approve_ok" = 1 ]; then
          # 승인 재사용도 "통과한 코드만 넘긴다"의 예외가 아니다 — 승인 뒤 검사 명령이 새로 설정됐거나 규칙 입력이 바뀌었을 수 있다(과거 PASS 를 캐시하지 않는다).
          # 위반·오류면 여기서 끝난다(exit 5/6). 승인 체크포인트는 그대로 두지만 이 실행은 승인으로 끝나지 않고, 다음 실행도 이 검사를 다시 지난다.
          fast_check_gate "approve-reuse attempt $ck_attempt round $ck_round"
          echo "=== 기존 승인 체크포인트 재사용 (attempt $ck_attempt round $ck_round, 작업 트리 변경 없음) ==="
          printf '%s\n' "$ck_wt_fp" | tee "$ck_dir/approved.fingerprint" > "$WORK_DIR/approved.fingerprint"
          jq -n --arg r "$ck_round" --arg a "$ck_attempt" '{phase:"impl", status:"APPROVE", rounds:($r|tonumber), attempt:($a|tonumber)}' > "$WORK_DIR/state.json"
          exit 0
        fi
        echo "[$(date '+%F %T')] 기존 승인이 현재 작업 트리·계약·검사기에 대해 유효하지 않음 — 새 attempt 로 Round 1 부터 리뷰";;
      REVIEWER_PENDING|FIXER_PENDING)
        if [ "$refs_ok" = 0 ] || [ ! -d "$ck_dir" ]; then
          echo "[WARN] 체크포인트가 가리키는 attempt/리뷰/tree 없음 — 새 attempt 로 Round 1 부터 리뷰"
        else
          attempt="$ck_attempt"; round="$ck_round"; next_step="$ck_step"; prev_review="$ck_review"; prev_tree="$ck_tree"
          if [ "$next_step" = REVIEWER_PENDING ] && [ "$round" -gt 1 ] && [ "$ck_wt_fp" != "$cur_fix_fp" ]; then
            # 수정자가 '완료'된 뒤 별도 변경이 들어왔다(사람·다른 도구). Round 2 는 수정자 변경의 종결 검토라
            # 이 변경이 fix-diff 에 섞이면 귀속이 틀어진다 — 같은 attempt 를 잇지 않고 새 attempt Round 1 로.
            echo "[WARN] 수정자 완료 이후 추가 변경 감지 — 새 attempt 로 Round 1 부터 리뷰"
            attempt=""; round=1; next_step="REVIEWER_PENDING"; prev_review=""; prev_tree=""
          elif [ "$next_step" = FIXER_PENDING ] && native_resume_active FIXER "impl-fix-a$(printf '%02d' "$attempt")-round-$(printf '%02d' "$round")"; then
            # native Agent 수정자의 인계 요청이 진행 중이다(재실행 pass) — 작업 트리 변경은 그 Agent 의 결과일 수 있다. 건너뛰지 않고 호출 지점에서
            # 캡처된 결과를 검증·수용한다(호출 전 index·manifest·기준선·지문은 요청에 저장된 값으로 기존 게이트를 그대로 적용).
            echo "[$(date '+%F %T')] 수정자 native 요청 진행 중 — 호출 지점에서 결과를 확인한다"
          elif [ "$next_step" = FIXER_PENDING ] && [ "$ck_wt_fp" != "$cur_fix_fp" ]; then
            # 수정자가 코드를 일부 고친 뒤 죽었거나 사람이 손댔다(FIXER_PENDING 지문 = 작업 트리 + 계약 정본 + 원장).
            # 같은 수정을 다시 시키면 이중 수정·REJECT 중복 기록 위험.
            echo "[WARN] 수정자 호출 중 작업 트리 변경 흔적 감지 — 같은 수정을 재실행하지 않고 다음 리뷰 라운드로 진행"
            # 그 라운드의 disposition 은 다음 리뷰 입력이 되기 전에 검증해 원장에 붙인다(체크포인트를 넘기기 전 — 실패하면 FIXER_PENDING 그대로 멈춘다)
            ATTEMPT_DIR="$ck_dir"; fixer_review="$prev_review"
            [ "$round" != 1 ] || [ ! -f "$ATTEMPT_DIR/$REVIEW_RESOLUTION_LINK" ] || fixer_review="$(jq -r '.fixer_review' "$ATTEMPT_DIR/$REVIEW_RESOLUTION_LINK")"
            # 파일이 아직 없으면 수정자가 판정을 쓰기 전에 멈춘 것이다 — 붙일 것이 없고, 리뷰어 입력도 그 파일 없음("수정자 미호출")으로 만든다
            [ ! -f "$ATTEMPT_DIR/fixer-dispositions-round-$(printf '%02d' "$round").jsonl" ] || fixer_dispositions_commit "$round" "$fixer_review" || exit 1
            round=$((round + 1)); next_step="REVIEWER_PENDING"
            cur_fix_fp="$(compute_fixer_resume_fingerprint)" || { echo "[FAIL] 수정자 판정 반영 뒤 지문 계산 실패" >&2; exit 1; }
            save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$cur_fix_fp"
          fi
          [ -z "$prev_review" ] || prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
          [ -z "$attempt" ] || echo "[$(date '+%F %T')] impl-review-loop 재개: attempt $attempt round $round / $next_step"
        fi;;
      NONE) ;;
      REVIEW_OUTPUT_INVALID) echo "[$(date '+%F %T')] 무효 출력 체크포인트지만 active 한 invalid-review.json 이 없음(닫힘) — 새 attempt 로 Round 1 부터 리뷰";;
      *) echo "[WARN] 알 수 없는 next_step '$ck_step' — 새 attempt 로 Round 1 부터 리뷰";;
    esac
  else
    echo "[WARN] 리뷰 체크포인트 계약 버전 불일치 — 현재 계약으로 새 attempt 부터 리뷰"
  fi
fi

# 리뷰어 차례로 들어가는 실행: attempt 디렉터리를 만들기 전에 검사한다(위반으로 멈춘 재실행이 빈 attempt 디렉터리를 쌓지 않게).
# 무효 출력 재개(invalid_resume)는 그 판정(저장된 출력을 쓸 수 있는가)이 먼저다 — 아래 재개 판정을 지난 뒤 루프 진입 직전에 검사한다.
if [ "$invalid_resume" = 0 ] && [ "$next_step" = REVIEWER_PENDING ]; then
  fast_check_gate "before-review round $round"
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
rr_linked=0; rr_carried=0
if rr_why="$(review_resolution_link_identity "$ATTEMPT_DIR")"; then
  rr_linked=1
elif [ $? -eq 2 ]; then
  echo "[STOP] REVIEW_RESOLUTION_TAMPERED: $rr_why — 리뷰어·수정자를 부르지 않는다(자동 복구 없음)" >&2
  review_stop REVIEW_RESOLUTION_TAMPERED
fi
# 결정으로 이어진 attempt 가 코드 변경으로 끝나 새 attempt 가 열렸으면 그 결정을 참고 이력으로 잇는다(명시적 새 리뷰 시도는 잇지 않는다)
if [ "$rr_linked" = 0 ]; then
  if [ "$rr_new_attempt_dir" = 1 ] && [ "$NEW_ATTEMPT" != 1 ] && [ "$attempt" -gt 1 ]; then
    rr_carry_rc=0; review_resolution_carry_into "$ATTEMPT_DIR" || rr_carry_rc=$?
    case "$rr_carry_rc" in
      0)
        echo "[$(date '+%F %T')] 사용자 리뷰 결정 이력($(review_escalation_field '.escalation_id'))을 attempt $attempt 에 참고 이력으로 승계 — 리뷰어는 지금의 코드·계약으로 독립 판정한다"
        [ -z "$REVIEW_RESOLUTION_CARRY_DRIFT" ] \
          || echo "[WARN] 결정 이후 계약 입력이 바뀐 채 이력을 승계함($REVIEW_RESOLUTION_CARRY_DRIFT) — 리뷰어 입력에 근거를 현재 계약으로 다시 확인하라는 경고를 붙인다(자동 적용 없음)";;
      1) ;;
      *) echo "[FAIL] 결정 이력 승계 기록 저장 실패($ATTEMPT_DIR/$REVIEW_RESOLUTION_CARRY) — 이력 없이 리뷰어를 부르지 않는다. 재실행하면 이 빈 attempt 를 건너뛰고 다시 승계한다" >&2; exit 1;;
    esac
  fi
  if rr_why="$(review_resolution_carry_identity "$ATTEMPT_DIR")"; then
    rr_carried=1
  elif [ $? -eq 2 ]; then
    echo "[STOP] REVIEW_RESOLUTION_TAMPERED: $rr_why — 리뷰어·수정자를 부르지 않는다(자동 복구 없음)" >&2
    review_stop REVIEW_RESOLUTION_TAMPERED
  fi
fi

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



# ---------- 무효 출력 재개 판정 (모델 호출 전) ----------
if [ "$invalid_resume" = 1 ]; then
  inv_review="$(invalid_review_field '.review')"
  { [ "$inv_review" = "$ATTEMPT_DIR/reviewer-round-$(printf '%02d' "$round").json" ] && [ -f "$inv_review" ] \
    && [ "$(sha256_stdin < "$inv_review")" = "$(invalid_review_field '.result_sha256')" ]; } \
    || stop_review_output_invalid "저장된 원본 결과 JSON 이 없거나 기록 당시와 내용이 다르다 — 로컬 재검증 불가, 명시적 새 리뷰 시도가 필요하다"
  { { [ -z "$prev_review" ] || [ -f "$prev_review" ]; } && { [ -z "$prev_tree" ] || git cat-file -e "$prev_tree^{tree}" 2>/dev/null; }; } \
    || stop_review_output_invalid "직전 리뷰 JSON 또는 tree 가 없어 리뷰 입력을 재구성할 수 없다 — 명시적 새 리뷰 시도가 필요하다"
  inv_cur_tree="$(snapshot_worktree_tree)" || { echo "[FAIL] 작업 트리 스냅샷(tree 객체) 생성 실패" >&2; exit 1; }
  inv_fp="$(compute_approval_fingerprint)" || exit 1
  inv_input="$(review_input_json "$prev_review" "$prev_tree" "$inv_cur_tree" "$inv_fp" "$round")" || { echo "[FAIL] 리뷰 입력 지문 계산 실패" >&2; exit 1; }
  if [ "$(printf '%s' "$inv_input" | jq -Sc . | sha256_stdin)" != "$(invalid_review_field '.input_fingerprint')" ]; then
    # 어느 입력이 달라졌는지 기록 당시 input 과 필드별로 대조해 알려 준다(계약 문서는 파일 단위). 기록에 없던 필드(옛 기록)도 '달라짐'이다 — 같다고 증명할 수 없다.
    inv_changed="$(jq -r --argjson cur "$inv_input" '
      (.input // {}) as $old
      | [ (($old + $cur) | keys[]) as $k
          | if $k == "contract_docs_sha256" then ((($old[$k] // {}) + ($cur[$k] // {})) | keys[]) as $d | select(($old[$k] // {})[$d] != ($cur[$k] // {})[$d]) | "계약 문서 " + $d
            else select($old[$k] != $cur[$k]) | $k end ] | join(", ")' "$INVALID_REVIEW" 2>/dev/null)" || inv_changed=""
    stop_review_output_invalid "리뷰 입력(작업 트리·범위·직전 리뷰·기준선·conventions·계약 문서 내용) 또는 리뷰어 계약 버전이 무효 출력 당시와 다르다(달라진 항목: ${inv_changed:-알 수 없음}) — 저장된 출력은 지금의 입력에 대한 리뷰가 아니므로 재사용할 수 없다, 명시적 새 리뷰 시도가 필요하다"
  fi
  inv_errors="$(validate_review_output "$inv_review" "$round" "$prev_review" "$prev_tree" "$inv_cur_tree")" || { echo "[FAIL] 리뷰 출력 검사 실행 실패(검사기 오류): $inv_review" >&2; exit 1; }
  if [ "$(jq 'length' <<< "$inv_errors")" -gt 0 ]; then
    # 현재 검사기로도 무효 — 진단을 현재 검사기 기준으로 갱신만 하고(원본·지문은 그대로) 모델 호출 없이 멈춘다
    jq --argjson errors "$inv_errors" --argjson kv "$REVIEW_CHECKER_VERSION" --arg now "$(date '+%FT%T%z')" '.errors=$errors | .checker_version=$kv | .last_checked_at=$now' "$INVALID_REVIEW" > "$INVALID_REVIEW.tmp" && mv "$INVALID_REVIEW.tmp" "$INVALID_REVIEW" \
      || { echo "[FAIL] invalid-review.json 갱신 실패" >&2; exit 1; }
    stop_review_output_invalid "같은 입력·같은 계약의 재실행 — 리뷰어를 다시 부르지 않고 저장된 출력을 현재 검사기로 재검증했으나 여전히 무효"
  fi
  echo "=== 저장된 리뷰 출력이 현재 검사기로 유효 (attempt $attempt round $round, 입력 동일) — 리뷰어를 다시 부르지 않고 그 출력을 그대로 처리한다 ==="
  reuse_review=1; next_step="REVIEWER_PENDING"
  [ -z "$prev_review" ] || prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
fi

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

# 저장된 리뷰 출력을 재사용하는 재개(리뷰어 0회)도 검사를 지난 코드에만 적용한다 — 위에서 이미 검사한 실행은 다시 하지 않는다
if [ "$next_step" = REVIEWER_PENDING ] && [ "$fast_check_gated" = 0 ]; then
  fast_check_gate "before-review round $round (stored output)"
fi

while [ "$round" -le $((MAX_IMPL_ROUNDS + 1)) ]; do
  tag=$(printf '%02d' "$round")
  review="$ATTEMPT_DIR/reviewer-round-$tag.json"

  if [ "$next_step" = "REVIEWER_PENDING" ]; then
  echo "=== Impl Round $round/$((MAX_IMPL_ROUNDS + 1)) : 리뷰어 리뷰 ==="

  # ---------- 리뷰 단계: 판정 무결성을 위해 이 실행은 읽기 도구만 허용 ----------
  # (리뷰 실행이 코드를 만질 수 있으면 "고치면서 동시에 APPROVE"가 가능해져
  #  모든 수정은 다음 라운드에서 재검증된다는 불변식이 깨진다)
  diff_file="$ATTEMPT_DIR/diff-round-$tag.patch"
  status_file="$ATTEMPT_DIR/status-round-$tag.txt"
  # 리뷰 입력 스냅샷의 지문 — 승인 시 현재 지문과 일치해야만 승인으로 인정
  # (리뷰 도중 작업 트리가 바뀌면 리뷰되지 않은 변경이 승인에 섞이는 것을 차단)
  # 지문을 diff/status 캡처보다 먼저 찍고 직후 재비교해, 캡처 도중 변경까지 배제한다
  review_fingerprint=$(compute_approval_fingerprint)
  # 이 리뷰가 기준으로 읽는 계약 문서의 지문 — 승인 체크포인트에 남기고, 승인 직전에 다시 대조한다(리뷰 도중 계약이 바뀐 승인을 남기지 않는다)
  review_docs="$(review_attempt_docs_json "$ATTEMPT_DIR" approval)" || { echo "[FAIL] 계약 문서 지문 계산 실패" >&2; exit 1; }
  cur_tree=$(snapshot_worktree_tree) || { echo "[FAIL] 작업 트리 스냅샷(tree 객체) 생성 실패" >&2; exit 1; }
  scoped_diff "$REVIEW_BASE" "$cur_tree" > "$diff_file"
  scoped_diff --name-status "$REVIEW_BASE" "$cur_tree" > "$status_file"
  snapshot_fingerprint=$(compute_approval_fingerprint)
  if [ "$snapshot_fingerprint" != "$review_fingerprint" ]; then
    echo "[FAIL] 리뷰 입력 스냅샷 생성 중 작업 트리가 변경됨. 재실행 필요." >&2
    exit 1
  fi

  # ---------- 리뷰어 전달 블록(lib/state/delivery-record.sh): FEATURE_CONTRACT · ROLE_RULES · CONVENTIONS · REFERENCE ----------
  # 같은 attempt 의 수용된 리뷰어 세션이 압축 없이(false) 같은 내용을 받았다고 기록이 보여 줄 때만 생략한다. 기록은 세션 수용 뒤에만 그 세션 key 에 합쳐진다(거부된 출력의 블록은 남지 않는다).
  # native 재실행 pass 는 계획을 다시 세우지 않는다 — 요청 발행 때 pre-state 에 저장한 계획으로 같은 프롬프트를 렌더링한다(브리지의 payload 지문 대조가 그대로 지킨다).
  review_label="impl-review-a$attempt_tag-round-$tag"
  ref_record="$ATTEMPT_DIR/reference-delivered.json"
  # 참조 본문 자리는 이 리뷰의 diff 가 바꾼 파일과 직전 리뷰 issue 가 가리킨 파일에 먼저 준다. contract-evidence.json 은 쓰지 않는다 — native 재실행 pass 가 프롬프트를 다시 렌더링하므로,
  # 요청 발행 뒤 언제든 갱신될 수 있는 참고 파일이 선택을 바꾸면 유효한 리뷰가 낡은 요청으로 거부된다(diff 는 승인 지문이, 직전 리뷰는 라운드 체크포인트가 고정하는 입력이다)
  ref_relevant="$( { scoped_diff --name-only --no-renames -z "$REVIEW_BASE" "$cur_tree" | tr '\0' '\n'
      [ -z "$prev_review" ] || jq -r '.issues[]?.code_refs[]? | sub(":L[0-9]+(-L[0-9]+)?$"; "")' "$prev_review"; } | reference_relevance_json)" \
    || { echo "[FAIL] 참조 관련 경로 계산 실패(변경 파일 또는 ${prev_review:-직전 리뷰 없음})" >&2; exit 1; }
  ref_blocks="$(reference_blocks_json "" "$ref_relevant")" || { echo "[FAIL] 참조 코드 로드 실패" >&2; exit 1; }
  [ "$(jq 'has("relevance")' <<< "$ref_blocks")" = false ] || echo "리뷰어 참조 선택: 상한 $REF_MAX_REFS 중 관련 블록 $(jq -r '"\(.relevance.slots)개(인용 순서로는 상한 밖이던 것 \(.relevance.promoted)개), 상한 초과 \(.overflow | length)개"' <<< "$ref_blocks")"
  ref_shas='[]'
  for ref_i in $(jq -r '.blocks | keys[]' <<< "$ref_blocks"); do
    ref_text="$(jq -r --argjson i "$ref_i" '.blocks[$i].text' <<< "$ref_blocks")" \
      && ref_shas="$(jq -c --arg s "$(printf '%s' "$ref_text" | sha256_stdin)" '. + [$s]' <<< "$ref_shas")" \
      || { echo "[FAIL] 참조 블록 지문 계산 실패" >&2; exit 1; }
  done
  ref_delivery="$(jq -c --argjson s "$ref_shas" '[.blocks | to_entries[] | {kind:"REFERENCE", key:.value.key, sha:$s[.key], text:.value.text}]' <<< "$ref_blocks")" \
    || { echo "[FAIL] 참조 블록 지문 계산 실패" >&2; exit 1; }
  # 리뷰어의 계약 입력(설계 4.12): 전체 IMPL 계약 + scope=design·impl 사용자 결정 TOON 한 번 — Markdown 문서 경로를 주지 않는다
  feature_contract_block="$(contract_feature_payload reviewer)" || { echo "[FAIL] [FEATURE CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE)" >&2; exit 1; }
  feature_contract_text="[FEATURE CONTRACT]
$feature_contract_block
[/FEATURE CONTRACT]"
  review_role_text="$(WORK_DIR="$WORK_DIR" CONVENTIONS_FILE="$CONVENTIONS_REF" render_prompt "$SKILL_DIR/prompts/role-rules/reviewer.md" '${WORK_DIR} ${CONVENTIONS_FILE}')" \
    || { echo "[FAIL] 리뷰어 고정 역할 지시 렌더링 실패: $SKILL_DIR/prompts/role-rules/reviewer.md" >&2; exit 1; }
  review_blocks="$( { printf '%s' "$feature_contract_text" | jq -Rsc --arg sha "$(printf '%s' "$feature_contract_text" | sha256_stdin)" '{kind:"FEATURE_CONTRACT", key:"feature-contract", sha:$sha, text:.}'
                      printf '%s' "$review_role_text" | jq -Rsc --arg sha "$(printf '%s' "$review_role_text" | sha256_stdin)" '{kind:"ROLE_RULES", key:"reviewer.md", sha:$sha, text:.}'
                      [ -z "$PROJECT_CONVENTIONS" ] || printf '%s' "$PROJECT_CONVENTIONS" | jq -Rsc --arg key "${CONVENTIONS_REF#"$PROJECT_ROOT"/}" --arg sha "$(printf '%s' "$PROJECT_CONVENTIONS" | sha256_stdin)" '{kind:"CONVENTIONS", key:$key, sha:$sha, text:.}'
                      jq -c '.[]' <<< "$ref_delivery"; } | jq -sc '.')" || { echo "[FAIL] 리뷰어 전달 블록 구성 실패" >&2; exit 1; }
  review_rerun=0
  if [ "$reuse_review" != 1 ] && native_resume_active REVIEWER "$review_label"; then review_rerun=1; fi
  if [ "$review_rerun" = 1 ]; then
    review_plan="$(native_pre_get delivery_plan)" || { echo "[FAIL] 리뷰어 native 요청에 호출 전 상태(전달 계획)가 없음: $(native_request_file)" >&2; exit 1; }
  else
    # 철회는 CONVENTIONS 뿐이다 — 참조 블록은 라운드마다 고르는 블록이라 이번 라운드에 없다는 것이 철회가 아니다
    review_plan="$(delivery_record_plan "$ref_record" "reviewer-a$attempt_tag" "" "$review_blocks" | jq -c '.withdrawn |= map(select(.kind == "CONVENTIONS"))')" \
      || { echo "[FAIL] 리뷰어 전달 계획 계산 실패: $ref_record" >&2; exit 1; }
  fi
  # 계획은 발행 때 것을 다시 쓰지만(기록 유실과 무관), 생략한 블록의 사본이 지금 없거나 바뀌었으면 리뷰어가 그 블록을 복원할 근거가 없었다 —
  # 입력 지문에 넣어 재실행 pass 에서 NATIVE_STALE_REQUEST 로 불수용한다. 아래 delivery_copy_put 이 사본을 다시 쓰기 전에 본다.
  review_copies_state="$(delivery_copies_state "$review_plan")" || { echo "[FAIL] 리뷰어 생략 블록 사본 확인 실패" >&2; exit 1; }
  ref_omit="$(jq -c --argjson p "$review_plan" --arg dir "$WORK_DIR/delivered" '[.blocks[] | . as $b | first($p.omit[] | select(.kind == "REFERENCE" and .key == $b.key)) as $o
      | {key, sha, copy:"\($dir)/\($o.sha[0:12]).txt"}]' <<< "$ref_blocks")" \
    || { echo "[FAIL] 참조 블록 생략 집합 계산 실패" >&2; exit 1; }
  reviewer_reference="$(reference_code_render "$ref_blocks" "$ref_omit")" || { echo "[FAIL] 참조 코드 로드 실패" >&2; exit 1; }
  # 블록별 자리: 생략이면 빈 값(안내가 대신), 바뀌었으면 대체 머리말 + 전문, 아니면 전문
  for review_kind in FEATURE_CONTRACT ROLE_RULES CONVENTIONS; do
    review_slot="$(jq -r --arg k "$review_kind" --argjson p "$review_plan" '.[] | select(.kind == $k) | . as $b
        | if any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) then empty
          elif any($p.changed[]; .kind == $b.kind and .key == $b.key) then "[\($b.kind) \($b.key) — replaces the version delivered earlier in this session]\n" + $b.text
          else $b.text end' <<< "$review_blocks")" || { echo "[FAIL] 리뷰어 전달 블록 렌더링 실패" >&2; exit 1; }
    printf -v "review_slot_$review_kind" '%s' "$review_slot"
  done
  review_notice="$(delivery_blocks_notice "$(jq -c '.withdrawn = []' <<< "$review_plan")" "$(jq -c '[.[] | select(.kind == "FEATURE_CONTRACT" or .kind == "ROLE_RULES")]' <<< "$review_blocks")")" \
    && review_conv_notice="$(delivery_blocks_notice "$review_plan" "$(jq -c '[.[] | select(.kind == "CONVENTIONS")]' <<< "$review_blocks")")" \
    || { echo "[FAIL] 리뷰어 생략 안내 구성 실패" >&2; exit 1; }
  review_contract="${review_notice:+$review_notice
}$review_slot_FEATURE_CONTRACT"
  review_conv="$review_slot_CONVENTIONS${review_conv_notice:+${review_slot_CONVENTIONS:+
}$review_conv_notice}"

  # Round 1 은 입장 조건을 만족하는 issue 를 전부 낸다. Round 2+ 는 재감사가 아니라 종결 검토다 — 직전 결과·처분·수정 diff 를 먼저 읽고, 누적 diff·전체 계약·직접 의존 코드는 필요할 때 연다.
  prev_context="This is Round 1. Emit every issue that meets the admission conditions in this round — do not defer any to a later round. Every issue has origin ROUND_1."
  if [ -n "$prev_review" ]; then
    fix_diff="$ATTEMPT_DIR/fix-diff-round-$tag.patch"
    fix_files="$ATTEMPT_DIR/fix-files-round-$tag.txt"
    scoped_diff "$prev_tree" "$cur_tree" > "$fix_diff"
    scoped_diff --no-renames --name-only "$prev_tree" "$cur_tree" > "$fix_files"
    fixer_dispositions="$ATTEMPT_DIR/fixer-dispositions-round-$(printf '%02d' "$((round - 1))").jsonl"
    if [ -f "$fixer_dispositions" ]; then fixer_decisions_ref="$fixer_dispositions (the Round $((round - 1)) fixer dispositions of this attempt — one {issue_id, disposition: ACCEPT|REJECT|DEFER, reason} per line. Other DISPOSITION records in the ledger (decisions.jsonl) belong to other attempts or rounds and are not a judgment basis)"
    else fixer_decisions_ref="none (the fixer was not called in the previous round of this attempt — DISPOSITION records in the ledger belong to other attempts and are not a judgment basis)"; fi
    review_changes="$(jq -r 'if .base == null then "not tracked — this prompt carries the full current contract and rules; a contract, rule or conventions block from an earlier round that is not in this prompt no longer applies"
        else ([.changed[] | select(.kind != "REFERENCE") | "\(.kind) \(.key) (changed — its current text is in this prompt)"] + [.withdrawn[] | "\(.kind) \(.key) (withdrawn)"])
             | if length == 0 then "none" else join("; ") end end' <<< "$review_plan")" || { echo "[FAIL] 리뷰어 계약 변경 요약 실패" >&2; exit 1; }
    contract_copy="$(delivery_copy_put "$feature_contract_text")" || { echo "[FAIL] 계약 사본 기록 실패" >&2; exit 1; }
    prev_context="This is Round $round (closing review). Primary inputs (read these first): previous review JSON = $prev_review; the fixer ACCEPT/REJECT record = $fixer_decisions_ref; the diff the fixer made since the previous review = $fix_diff (for reading what changed); the list of source files that fix actually changed = $fix_files; contract or rule change since the previous round = $review_changes. On-demand evidence (read when needed to check unresolved issues, regressions in callers or shared state, deletions, renames, moves, an empty fix diff or a verdict change): the current full diff = $diff_file, the changed file list = $status_file, the feature contract copy = $contract_copy, and code within your evidence exploration scope. ONLY three kinds of issue are allowed in this round, marked by origin: UNRESOLVED_PREVIOUS (the previous issue is unresolved — the same id from the previous review in id and previous_issue_id, fix_ref an empty string) / FIX_REGRESSION (a direct regression the fix created — previous_issue_id an empty string, fix_ref required) / NEWLY_EXPOSED_BY_FIX (a problem not visible in the previous round, first exposed by the fix — previous_issue_id an empty string, fix_ref required). $REVIEW_FIX_REF_RULE. The fix_ref path MUST equal one line of $fix_files exactly; if it points at $fix_diff itself or a line number inside it, the runner rejects the output. Do NOT raise separate problems that were already visible in the previous round. Drop resolved issues. Do NOT re-raise a REJECTed issue unless there is a new evidence location."
  fi
  [ "$rr_linked" = 0 ] || prev_context="$prev_context $(review_resolution_context "$ATTEMPT_DIR" "$round")"
  [ "$rr_carried" = 0 ] || prev_context="$prev_context $(review_resolution_carry_context "$ATTEMPT_DIR")"

  reviewer_prompt="$(REFERENCE_CODE="$reviewer_reference" ROLE_RULES="$review_slot_ROLE_RULES" DIFF_FILE="$diff_file" STATUS_FILE="$status_file" WORK_DIR="$WORK_DIR" \
       WORKER_RESULT="$WORK_DIR/worker-result.json" PREV_CONTEXT="$prev_context" REVIEWER_CONTRACT_VERSION="$REVIEWER_CONTRACT_VERSION" CONVENTIONS_FILE="$CONVENTIONS_REF" \
       FEATURE_CONTRACT="$review_contract" \
      render_prompt "$SKILL_DIR/prompts/reviewer.md" '${REFERENCE_CODE} ${ROLE_RULES} ${FEATURE_CONTRACT} ${DIFF_FILE} ${STATUS_FILE} ${WORK_DIR} ${WORKER_RESULT} ${PREV_CONTEXT} ${REVIEWER_CONTRACT_VERSION} ${CONVENTIONS_FILE}')"
  # 리뷰어 usage 행의 전달 기록(DEC-011): 블록별 모드·바이트(bytes 는 토큰이 아니다)
  review_delivery="$(jq -c --argjson p "$review_plan" --arg l "$review_label" --argjson a "$attempt" --argjson r "$round" --arg rr "$review_rerun" \
      --argjson pb "$(printf '%s%s' "$reviewer_prompt" "$review_conv" | LC_ALL=C wc -c | tr -d ' ')" '
      (if $p.base == null then "no reusable accepted delivery record" else "not delivered on accepted call \($p.base)" end) as $why
      | {call:{label:$l, attempt:$a, round:$r, native_resume_pass:($rr == "1")},
         blocks:([.[] | . as $b | {kind, key, sha, bytes:(.text | utf8bytelength)}
                   + (if any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) then {mode:"omitted", reason:"same content delivered on accepted call \($p.base)"}
                      elif any($p.changed[]; .kind == $b.kind and .key == $b.key) then {mode:"changed", reason:"content differs from accepted call \($p.base)"}
                      else {mode:"full", reason:$why} end)]
                 + [$p.withdrawn[] | {kind, key, sha:null, bytes:null, mode:"removed", reason:"no longer present since accepted call \($p.base)"}]),
         prompt_bytes:$pb}' <<< "$review_blocks")" || { echo "[FAIL] 리뷰어 전달 기록 구성 실패" >&2; exit 1; }
  # 리뷰어 CLI 는 REVIEWER_MODEL 로 라우팅. 결과 JSON 은 $review, 원문은 $review.raw(claude) / $review.events.jsonl + $review.stderr.log(codex).
  if [ "$reuse_review" = 1 ]; then
    echo "--- 리뷰어 호출 생략: 저장된 출력 재사용 ($review, invocation $(invalid_review_field '.invocation_id')) ---"
  else
    # native Agent: 1차는 요청 발행 후 exit 42, 재실행 pass 는 캡처된 결과를 물질화해 돌아온다. 요청 발행 뒤 리뷰 입력(승인 지문·계약 문서)이 바뀌었으면 브리지가 불수용한다.
    NATIVE_INPUT_FP="$review_fingerprint|$(printf '%s' "$review_docs" | sha256_stdin)|$(printf '%s' "$review_copies_state" | sha256_stdin)"
    NATIVE_INPUT_FP_DETAIL="$(sed -n 's/^\(.\{12\}\).*:missing$/\1/p' <<< "$review_copies_state" | tr '\n' ' ')"
    [ -z "$NATIVE_INPUT_FP_DETAIL" ] || NATIVE_INPUT_FP_DETAIL="생략한 블록의 사본이 없거나 바뀜: ${NATIVE_INPUT_FP_DETAIL% }"
    # G3: 호출 전 정본 sha·원장. native 재실행 pass 에서는 요청 발행 때 저장한 값을 쓴다. 전달 기록의 calls 는 발행 pass 에서만 쓴다.
    if [ "$review_rerun" = 1 ]; then
      reviewer_guard_before="$(native_pre_get contract_guard_before)" || { echo "[FAIL] 리뷰어 native 요청에 호출 전 상태가 없음: $(native_request_file)" >&2; exit 1; }
    else
      delivery_record_issue "$ref_record" "$review_label" "reviewer-a$attempt_tag" "$review_plan" "$review_blocks" \
        || { echo "[FAIL] 리뷰어 전달 기록 실패: $ref_record" >&2; exit 1; }
      reviewer_guard_before="$(contract_guard_snapshot)"
      native_pre_begin REVIEWER && native_pre_put contract_guard_before "$reviewer_guard_before" && native_pre_put delivery_plan "$review_plan" \
        || { echo "[FAIL] 리뷰어 호출 전 상태 기록 실패" >&2; exit 1; }
    fi
    USAGE_DELIVERY_JSON="$review_delivery"
    run_readonly_json_role REVIEWER "reviewer-a$attempt_tag" "$review_label" "$SCHEMA_FILE" "$review" "$reviewer_prompt" "$review_conv" \
      || exit 1
    USAGE_DELIVERY_JSON=""
    NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""
    contract_guard_stop "리뷰어 attempt $attempt round $round" "$reviewer_guard_before"
  fi
  # 출력 계약 검사: 스키마 → 버전 → origin/ref → verdict 일관성. 위반은 '재리뷰 예약'이 아니라 REVIEW_OUTPUT_INVALID 다 —
  # 원본 결과·이벤트·invocation id 를 그대로 두고 구조화 진단을 기록한 뒤 exit 4. 세션을 수용하지 않고 수정자도 부르지 않는다.
  review_errors="$(validate_review_output "$review" "$round" "$prev_review" "$prev_tree" "$cur_tree")" \
    || { echo "[FAIL] 리뷰 출력 검사 실행 실패(검사기 오류): $review" >&2; exit 1; }
  if [ "$(jq 'length' <<< "$review_errors")" -gt 0 ]; then
    if [ "$reuse_review" = 1 ]; then
      # 재개 판정이 방금 유효로 본 출력이 여기서 무효다 = 그 사이 입력이 바뀌었다. 기록은 active 그대로 두고 멈춘다(다음 실행이 입력 지문으로 다시 판정)
      stop_review_output_invalid "저장된 출력 재사용 도중 리뷰 입력이 바뀜"
    fi
    review_input="$(review_input_json "$prev_review" "$prev_tree" "$cur_tree" "$review_fingerprint" "$round")" || { echo "[FAIL] 리뷰 입력 지문 계산 실패" >&2; exit 1; }
    record_invalid_review "$review" "$round" "$review_errors" "$review_input" "impl-review-a$attempt_tag-round-$tag" "reviewer-a$attempt_tag" \
      || { echo "[FAIL] invalid-review.json 기록 실패" >&2; exit 1; }
    save_review_checkpoint "$attempt" "$round" REVIEW_OUTPUT_INVALID "$prev_review" "$prev_tree" ""
    stop_review_output_invalid "리뷰어 응답 수신 직후 검사"
  fi
  if [ "$reuse_review" = 1 ]; then
    # 여기서 닫지 않는다 — 아래 세션 확정과 이 리뷰의 체크포인트 전환(APPROVE / FIXER_PENDING / 사용자 반환)이 끝난 뒤 close_revalidated_review 가 닫는다
    revalidated_pending=1; reuse_review=0
  fi
  verdict=$(jq -er '.verdict' "$review")
  issue_count=$(jq '.issues | length' "$review")
  echo "리뷰어 verdict: $verdict / issues: $issue_count"
  jq -r '.issues[]? | "  [\(.id)] \(.category) / \(.evidence_type) / \(.action) / origin=\(.origin)\n      코드: \(.code_refs | join(", "))" + (if (.basis_refs|length)>0 then "\n      근거: \(.basis_refs | join(", "))" else "" end) + (if .reachable_scenario != "" then "\n      경로: \(.reachable_scenario)\n      영향: \(.impact)" else "" end) + "\n      지금 막는 이유: \(.why_blocks_now)" + "\n      → 필요한 결과: \(.required_outcome)"' "$review"

  # 스키마·계약·근거·일관성 게이트를 모두 지난 뒤에만 이 invocation 의 세션을 수용한다 — 리뷰어 세션은 같은 attempt 안에서만
  # 재사용되고(claude --resume / codex exec resume), 거부된 응답의 대화는 다음 실행이 잇지 않는다. attempt 가 바뀌면 key 가 바뀌어 fresh 다.
  role_session_accept REVIEWER "reviewer-a$attempt_tag" "impl-review-a$attempt_tag-round-$tag" \
    || { echo "[FAIL] 리뷰어 세션 확정 실패" >&2; exit 1; }
  # 수용된 호출(저장된 출력 재사용 수용 포함)이 실은 블록을 그 세션 key 에 합친다 — key 가 같으면 이번 sha.
  # 기록에는 확정된 세션의 실제 ID 와 이번 호출의 압축 관측을 함께 남긴다. 압축·불명이거나 ID 를 읽지 못하면 블록 목록을 비워 다음 라운드가 전문을 싣게 하고,
  # 직전 기록이 다른 대화의 것이면 이어 붙이지 않는다.
  if [ -f "$ref_record" ] && jq -e --arg l "impl-review-a$attempt_tag-round-$tag" '.calls | has($l)' "$ref_record" >/dev/null 2>&1; then
    ref_sid="$(session_identity "reviewer-a$attempt_tag")" || ref_sid=""
    ref_compaction="$(readonly_role_compaction_state REVIEWER "$review" "reviewer-a$attempt_tag")"
    delivery_record_accept "$ref_record" "reviewer-a$attempt_tag" "impl-review-a$attempt_tag-round-$tag" "$ref_compaction" "" \
      || { echo "[FAIL] 참조 전달 기록 실패: $ref_record" >&2; exit 1; }
    echo "리뷰어 전달 기록: 세션 ${ref_sid:-불명} · 압축 $ref_compaction$([ "$ref_compaction" = false ] && [ -n "$ref_sid" ] || printf ' — 다음 라운드는 계약·지시·참조 전문을 싣는다')"
  fi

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
    echo "[STOP] 리뷰어 DOC_GAP($doc_ids) — 사용자 결정 필요. gap key $(doc_gap_field '[.gaps[].key] | join(", ")') 의 답을 러너가 이어서 출력하는 --record-decision 명령과 입력으로 기록하고 정본 DEC 에 반영(resolved_gap_refs 에 그 key)한 초안을 수용한 뒤 재실행(검증자·디자이너 없이 review-gap 워커 → 리뷰)." >&2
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
  # index·manifest·기준선·write-set 게이트와 CLI 판정을 지나 이 수정 결과가 다음 리뷰로 넘어가는 시점 — 수정자 세션도 attempt 단위로 수용한다.
  role_session_accept FIXER "fixer-a$attempt_tag" "impl-fix-a$attempt_tag-round-$tag" \
    || { echo "[FAIL] 수정자 세션 확정 실패" >&2; exit 1; }
  # 수정자 판정 파일 검증(줄마다 이번 리뷰의 issue id 하나·id 당 최대 하나·ACCEPT|REJECT|DEFER·reason) → 원장에 DISPOSITION(role FIXER, stage review, attempt, round)으로 append.
  # G3 비교 뒤다. 다음 리뷰어에게는 이 attempt·라운드의 파일만 넘긴다(이전 attempt 의 같은 id REJECT 와 섞이지 않게).
  fixer_records="$ATTEMPT_DIR/fixer-dispositions-round-$tag.accepted.jsonl"
  fixer_dispositions_commit "$round" "$fixer_review" || exit 1
  echo "--- 수정자 판정 ($fixer_dispositions → 원장 $(wc -l < "$fixer_records" | tr -d ' ')건) ---"
  sed 's/^/  /' "$fixer_dispositions"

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
