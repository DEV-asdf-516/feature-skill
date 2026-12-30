#!/usr/bin/env bash
# =============================================================
# 문서 합의 루프: 디자이너(문서 소유자) ↔ 검증자 수렴 강제
# 파일 경로: .claude/skills/feature/scripts/consensus-loop.sh
# 사용법: consensus-loop.sh [design|impl]  (저장소 루트에서 실행)
#   design: 계약 정본($WORK_DIR/feature-contract.json)의 request·design 합의 (오케스트레이터 초안이 먼저 수용돼 있어야 한다)
#   impl  : 정본의 implementation·approach·units 합의 (design 합의 후 실행)
#   검증자는 계약을 TOON 으로 한 번 받고, 디자이너는 러너가 encode 한 candidate TOON 과 disposition 파일만 고친다 — 러너가 그 둘을 수용한다(feature-contract.sh).
# 종료 코드: 0=PASS 수렴 또는 USER_RESOLVED(사용자가 에스컬레이션의 모든 blocker 를 결정 — 검증자 PASS 아님, state.json.status 로 구분),
#            2=라운드 초과/교착/ASK_USER(사용자 결정 대기 포함)/DESIGNER_SCOPE_VIOLATION(디자이너가 문서 밖 source 를 변경 — fail-closed)/
#            CONTRACT_PREFLIGHT_ERROR(candidate 를 수용하기 전 프로젝트 preflight 실행 오류 — 재실행은 저장한 candidate 의 수용부터, 디자이너 0회), 1=환경 오류
# 리뷰는 MAX_SPEC_ROUNDS+1 회 — 마지막 수정도 반드시 재검증한다.
# 사용자 에스컬레이션(ASK_USER/DEADLOCK/MAX_ROUNDS_EXCEEDED): user-escalation-resume-<target>.json 에 마지막 리뷰·blocker·지문을 남기고 멈춘다.
#   사용자 결정이 모든 blocker 에 대해 원장(decisions.jsonl)에 USER_DECISION(link ESCALATION)으로 append 되면 재실행은 검증자·디자이너 0회로 exit 0 이다.
# 재개: $WORK_DIR/consensus-<target>.json 에 round/next_step(VALIDATOR_PENDING|DESIGNER_PENDING|PASS)·
#   리뷰·스냅샷 경로·입력 지문을 남긴다. 디자이너 호출이 실패하면 재실행 시 검증자를 다시 부르지 않고
#   같은 리뷰 JSON 으로 디자이너만 재시도한다. PASS 도 지문과 함께 캐시한다.
# =============================================================
set -euo pipefail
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
# 디자이너 candidate 수용 직전의 프로젝트 계약 preflight 가 공용 검사 엔진을 쓴다
[ -f "$SKILL_DIR/scripts/fast-check.sh" ] || { echo "[FAIL] 스크립트 없음: $SKILL_DIR/scripts/fast-check.sh (공용 검사 엔진) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/fast-check.sh"
# 워커 진입 뒤 디자이너 candidate 의 수용 전 영향 판정(계약 변경 게이트와 같은 판정 함수)
[ -f "$SKILL_DIR/scripts/contract-change.sh" ] || { echo "[FAIL] 스크립트 없음: $SKILL_DIR/scripts/contract-change.sh (계약 변경 수용 전 게이트) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; exit 1; }
source "$SKILL_DIR/scripts/contract-change.sh"
PROJECT_CONVENTIONS="$(load_project_conventions)"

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
echo "[$(date '+%F %T')] consensus-loop ${1:-design} 시작"

TARGET="${1:-design}"
case "$TARGET" in
  design)
    TARGET_STAGE=DESIGN
    VALIDATOR_PROMPT_FILE="$SKILL_DIR/prompts/validator-review-design.md"
    DESIGNER_PROMPT_FILE="$SKILL_DIR/prompts/designer-revise-design.md"
    ;;
  impl)
    TARGET_STAGE=IMPL
    VALIDATOR_PROMPT_FILE="$SKILL_DIR/prompts/validator-review-impl.md"
    DESIGNER_PROMPT_FILE="$SKILL_DIR/prompts/designer-revise-impl.md"
    ;;
  *) echo "[FAIL] 대상은 design 또는 impl 이어야 함: '$TARGET'" >&2; exit 1;;
esac

# ---------- 사전 점검 (환경이 틀리면 진행 금지) ----------
for bin in jq uuidgen envsubst; do
  command -v "$bin" >/dev/null 2>&1 || { echo "[FAIL] '$bin' 미설치. 중단." >&2; exit 1; }
done
# 합의 대상은 계약 정본이다 — 정본이 있고 그 단계 게이트(G2)를 통과해야 검증자를 부른다(러너가 먼저 확인한다. 단독 실행도 같은 검사).
CONTRACT_FEATURE_ID="${CONTRACT_FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
[ -f "$CONTRACT_FILE" ] || { echo "[FAIL] 계약 정본($CONTRACT_FILE) 없음. 오케스트레이터 초안이 먼저 수용돼야 한다." >&2; exit 1; }
[ -n "$CONTRACT_FEATURE_ID" ] || { echo "[FAIL] 피처 id 를 알 수 없다(CONTRACT_FEATURE_ID 또는 $WORK_DIR/feature.json) — 계약 feature_id 를 대조할 수 없다" >&2; exit 1; }
contract_stage_gate "$TARGET_STAGE" "$CONTRACT_FEATURE_ID" \
  || { echo "[FAIL] 계약 정본이 $TARGET 게이트(check --stage $TARGET_STAGE)를 통과하지 못했다: ${CONTRACT_GATE_DETAIL:-검사 실행 실패}" >&2; exit 1; }
for prompt_file in "$VALIDATOR_PROMPT_FILE" "$DESIGNER_PROMPT_FILE"; do
  [ -f "$prompt_file" ] || { echo "[FAIL] 프롬프트 없음: $prompt_file" >&2; exit 1; }
done
# 검증자에게 conventions 는 run_readonly_json_role 인자("")가 아니라 프롬프트 본문의 ${PROJECT_CONVENTIONS} 로만 전달된다.
# 플레이스홀더가 빠진 프롬프트는 conventions.md 를 조용히 누락시키므로(2026-10-29 impl 검증자 사고) 유료 호출 전에 막는다.
grep -qF '${PROJECT_CONVENTIONS}' "$VALIDATOR_PROMPT_FILE" \
  || { echo "[FAIL] 검증자 프롬프트에 \${PROJECT_CONVENTIONS} 플레이스홀더 없음 — conventions.md 가 검증자에게 전달되지 않는다: $VALIDATOR_PROMPT_FILE" >&2; exit 1; }
# 검증자 오버레이(판정 전략)는 유료 호출 전에 한 번만 확정한다 — 프로필 이름이 있는데 파일이 없으면 여기서 중단.
VALIDATOR_OVERLAY="$(load_validator_overlay)" || exit 1
echo "검증자: $VALIDATOR_MODEL / effort=$VALIDATOR_EFFORT / profile=$(validator_profile)"
mkdir -p "$WORK_DIR/reviews"

SCHEMA_FILE="$SKILL_DIR/schemas/spec-review.schema.json"
[ -f "$SCHEMA_FILE" ] || { echo "[FAIL] 스키마 없음: $SCHEMA_FILE" >&2; exit 1; }
# 직전 디자이너 호출이 source 작업 트리를 바꿔 멈췄으면, 복구 전에는 검증자·디자이너를 부르지 않는다(모델 호출 0회, 자동 원복 없음)
if ! require_designer_scope_guard_resolved; then
  jq -n --arg t "$TARGET" --arg e "$(jq -r .expected "$DESIGNER_SCOPE_GUARD")" '{phase:$t, status:"DESIGNER_SCOPE_VIOLATION", expected:$e}' > "$WORK_DIR/state.json"
  exit 2
fi
# Round 2+ 입력용: 디자이너 호출 전 정본 스냅샷을 reviews/contract-snapshot-<t>-round-NN.json 에 남기고, 다음 라운드에 그 스냅샷과 현재 정본의
# ID/필드 diff(reviews/contract-diff-<t>-round-NN.json, feature-contract diff)를 검증자에게 준다. revision_ref 는 그 diff 로 검사한다(refs).
# 검증자 출력 위반(스키마·조건부 입장·ref 실재)은 exit 1 — 재시도·checkpoint reset 없음.
guard_tampered_stop() { # role before — 역할 호출 전후 정본 sha·원장(G3)이 다르면 원복 없이 멈춘다
  [ "$(contract_guard_snapshot)" != "$2" ] || return 0
  echo "[STOP] CONTRACT_TAMPERED: $1 호출 중 계약 정본($CONTRACT_FILE) 또는 원장($DECISIONS_JOURNAL)이 바뀌었다(전: $2 / 후: $(contract_guard_snapshot)). 역할은 정본·원장을 직접 쓸 수 없다 — 자동 원복 없음, 호출 전 상태로 되돌린 뒤 재실행" >&2
  jq -n --arg t "$TARGET" --arg r "$1" --arg b "$2" --arg a "$(contract_guard_snapshot)" '{phase:$t, status:"CONTRACT_TAMPERED", role:$r, before:$b, after:$a}' > "$WORK_DIR/state.json"
  exit 2
}

# preflight 실행 오류로 수용하지 못한 candidate 의 기록(<candidate>.preflight.json) — 디자이너 호출 뒤 단계가 쓰는 값과 세 파일(정본·candidate·disposition)의 sha.
# 세 sha 가 그대로면 다음 실행은 디자이너를 다시 부르지 않고 그 candidate 의 수용부터 한다(base·구조·소유권·disposition 검사는 그대로 지난다).
candidate_preflight_matches() { # record candidate dispositions
  [ -f "$1" ] && jq -e --arg b "$(contract_file_sha "$CONTRACT_FILE")" --arg c "$(contract_file_sha "$2")" --arg d "$(contract_file_sha "$3")" \
    '.base_sha256 == $b and .candidate_sha256 == $c and .dispositions_sha256 == $d' "$1" >/dev/null 2>&1
}
candidate_preflight_retire() { # record — 맞지 않거나 수용·거부로 끝난 기록은 지우지 않고 이름을 바꾼다
  [ ! -f "$1" ] || mv "$1" "${1%.json}.used.$(date '+%Y%m%d-%H%M%S')-$$.json" || { echo "[FAIL] preflight 재시도 기록 정리 실패: $1" >&2; exit 1; }
}

# ---------- round/substep 단위 체크포인트 ----------
# 러너의 run-state.json 은 stage(design|impl) 까지만 기억한다. 검증자는 끝났는데 디자이너 호출이
# 실패(모델 ID 오류 등)하면, 재실행 시 이미 돈 검증자 라운드를 다시 부르지 않도록 여기서
# "몇 라운드의 어느 단계부터 재개하는가"를 별도 파일에 남긴다.
#   next_step: VALIDATOR_PENDING | DESIGNER_PENDING | PASS
# review/snapshot 경로를 함께 저장해 DESIGNER_PENDING 재개가 같은 리뷰 JSON 을 그대로 쓰게 한다.
RESUME_STATE="$WORK_DIR/consensus-$TARGET.json"
# 지문은 scripts/lib/contract/consensus.sh 의 세 종류(editable / upstream / pass)를 항상 함께 저장한다. 어떤 것이 달라졌느냐가 재개 지점을 정한다.
save_consensus_checkpoint() { # round next_step review snapshot [candidate-base]
  local fp_editable fp_upstream fp_input
  fp_editable="$(consensus_editable_fingerprint "$TARGET")" && fp_upstream="$(consensus_upstream_fingerprint "$TARGET")" \
    && fp_input="$(consensus_pass_fingerprint "$TARGET")" || return 1
  jq -n --arg target "$TARGET" --argjson version "$CONSENSUS_CHECKPOINT_VERSION" --argjson contract_version "$VALIDATOR_CONTRACT_VERSION" \
    --argjson round "$1" --arg next_step "$2" --arg review "${3:-}" --arg snapshot "${4:-}" --arg candidate_base "${5:-}" \
    --arg editable "$fp_editable" --arg upstream "$fp_upstream" --arg input "$fp_input" --arg now "$(date '+%FT%T%z')" \
    '{version:$version, target:$target, contract_version:$contract_version, round:$round, next_step:$next_step,
      review:$review, snapshot:$snapshot, candidate_base:(if $candidate_base == "" then null else $candidate_base end), editable_fingerprint:$editable, upstream_fingerprint:$upstream,
      input_fingerprint:$input, updated_at:$now}' \
    > "$RESUME_STATE.tmp" && mv "$RESUME_STATE.tmp" "$RESUME_STATE"
}
# 사용자 판단으로 넘어가는 종료(ASK_USER/DEADLOCK/MAX_ROUNDS)는 라운드 중간에서 이어가지 않는다 — 체크포인트를 초기 상태로 되돌린다(파일 삭제 대신 덮어쓰기).
# 이 초기 상태는 "합의를 다시 돌린다면 Round 1 부터" 라는 뜻일 뿐 재검증 예약이 아니다: 재개는 아래 사용자 에스컬레이션 체크포인트가 먼저 판정한다.
reset_consensus_checkpoint() { save_consensus_checkpoint 1 "VALIDATOR_PENDING" "" ""; }
restart_from_round_1() { round=1; next_step="VALIDATOR_PENDING"; prev_review=""; prev_snapshot=""; }
# 사용자 에스컬레이션 종료: 마지막 실제 리뷰·blocker·발생 시점 지문을 user-escalation-resume-<target>.json(WAITING_USER)에 **먼저** 남기고, 그 뒤에 합의 체크포인트를 초기화한다.
# (DEADLOCK/MAX_ROUNDS 는 리뷰 경로가 체크포인트에만 있었으므로 순서가 바뀌면 근거가 사라진다.) 기록 뒤 초기화 전에 죽어도 재실행은 WAITING_USER 를 먼저 본다.
escalate_to_user() { # reason review
  local ids; ids="$(jq -r '[.blocking_issues[] | select(.action=="ASK_USER") | .id] | join(",")' "$2")"
  user_escalation_record "$TARGET" "$1" "$2" "$round" || { echo "[FAIL] 사용자 에스컬레이션 체크포인트 기록 실패: $(user_escalation_file "$TARGET")" >&2; exit 1; }
  jq -n --arg t "$TARGET" --arg s "$1" --arg i "$ids" --arg r "$2" '{phase:$t, status:$s, issues:$i, review:$r}' > "$WORK_DIR/state.json"
  reset_consensus_checkpoint
  echo "[STOP] 사용자 결정 필요($1) — 아래 ASK_USER 항목에만 답한다. REVISE_DOC은 러너의 기술 검증 경로에 남긴다. 일부만 답하면 모델 호출 0회로 다시 멈춘다. 결정 내용은 $TARGET 문서에 반영한다:" >&2
  user_escalation_report "$TARGET" >&2
  exit 2
}

# A technical stop holds exact input and budget; repeated invocations cannot
# convert the stop into an approval or spend another invocation.
MAX_SPEC_TECHNICAL_REPAIR_ROUNDS="${MAX_SPEC_TECHNICAL_REPAIR_ROUNDS:-1}"
[[ "$MAX_SPEC_TECHNICAL_REPAIR_ROUNDS" =~ ^[01]$ ]] || { echo "[FAIL] MAX_SPEC_TECHNICAL_REPAIR_ROUNDS 는 0 또는 1이어야 한다" >&2; exit 1; }
stop_technical_consensus() {
  consensus_technical_stop "$TARGET" "$1" "$2" "$round" || exit 1
  reset_consensus_checkpoint
  write_technical_consensus_state
}
write_technical_consensus_state() {
  local f detail
  f="$(consensus_technical_file "$TARGET")"
  detail="$(consensus_technical_report "$TARGET")" || { echo "[FAIL] 기술 중단 근거 변조 또는 분실" >&2; exit 1; }
  jq -n --arg t "$TARGET" --arg detail "$detail" --slurpfile f "$f" \
    '{phase:$t,status:"TECHNICAL_REPAIR_REQUIRED",detail:$detail,review:$f[0].review,technical_reason:$f[0].reason}' > "$WORK_DIR/state.json"
  echo "[STOP] $detail" >&2
  exit 2
}
# One candidate repair against the exact same reviewer/base, independent
# of normal consensus rounds. Never retry scope changes or preflight failures.
candidate_recovery_eligible() { # rejection
  jq -e '[.diagnostics[] | select(.stale != true)] as $ds |
    ($ds | length)>0 and
    (any($ds[]; .rule=="SHAPE_SCHEMA" or (.rule|startswith("TOON_")))) as $shape |
    all($ds[];
      .rule=="SHAPE_SCHEMA" or (.rule|startswith("TOON_")) or .rule=="EVIDENCE_MISSING_FILE" or
      ($shape and .rule=="OWNERSHIP_ROLE" and (.pointer|startswith("/request"))))' "$1" >/dev/null
}
candidate_recovery_once() { # rejection, candidate, dispositions, review, base
  local rejection="$1" candidate="$2" disp="$3" review="$4" base="$5" key archive
  [ "$MAX_SPEC_TECHNICAL_REPAIR_ROUNDS" = 1 ] && candidate_recovery_eligible "$rejection" || return 1
  key="$(printf '%s\n%s\n' "$base" "$(sha256_stdin < "$review")" | sha256_stdin)" || return 2
  archive="$WORK_DIR/reviews/candidate-recovery-$TARGET-$key"
  [ ! -e "$archive" ] || return 1
  mkdir "$archive" && cp "$rejection" "$archive/rejection.json" && cp "$candidate" "$archive/candidate.toon" && cp "$disp" "$archive/dispositions.jsonl" || return 2
  printf '%s\n' "$key" > "$archive/binding" || return 2
}
if consensus_technical_current "$TARGET"; then write_technical_consensus_state; fi

# ---------- 사용자 에스컬레이션 재개 판정 (모델 호출 전) ----------
# WAITING_USER: 전제가 그대로면 답을 기계적으로 확인한다 — 모든 blocker 에 답이 있으면 USER_RESOLVED 로 수리하고 exit 0(검증자·디자이너 0회), 아니면 exit 2(모델 0회).
# USER_RESOLVED: 수리 지문이 현재 입력과 같으면 그대로 exit 0. 전제가 깨졌거나(상위 문서·범위·conventions·계약 버전·decisions 기존 줄·리뷰 변조)
# 수리 뒤 입력이 또 바뀌었으면 SUPERSEDED 로 남기고 종전 규칙대로 Round 1 부터 재합의한다.
case "$(user_escalation_step "$TARGET")" in
  USER_RESOLVED)
    if user_escalation_resolved_current "$TARGET"; then
      echo "=== [$TARGET] 사용자 수리(USER_RESOLVED, $(user_escalation_field "$TARGET" '.reason')) 재사용 — 입력 변경 없음, 검증자·디자이너 호출 없음 (검증자 PASS 아님) ==="
      jq -n --arg t "$TARGET" --arg r "$(user_escalation_field "$TARGET" '.reason')" --arg i "$(user_escalation_field "$TARGET" '[.issues[].id] | join(",")')" --arg rv "$(user_escalation_field "$TARGET" '.review')" \
        '{phase:$t, status:"USER_RESOLVED", escalation:$r, issues:$i, review:$rv}' > "$WORK_DIR/state.json"
      exit 0
    fi
    echo "[$(date '+%F %T')] 사용자 수리(USER_RESOLVED)가 현재 입력·계약에 대해 유효하지 않음(수리 뒤 문서·결정·범위·conventions·계약이 바뀜) — 이전 사용자 결정으로 우회하지 않고 Round 1 부터 재합의"
    user_escalation_supersede "$TARGET" "수리 뒤 입력 또는 계약 변경" || { echo "[FAIL] 사용자 에스컬레이션 체크포인트 갱신 실패" >&2; exit 1; };;
  WAITING_USER)
    esc_violation="$(user_escalation_premise_violation "$TARGET")"
    if [ -n "$esc_violation" ]; then
      echo "[$(date '+%F %T')] 사용자 에스컬레이션($(user_escalation_field "$TARGET" '.reason'))의 전제가 깨짐: $esc_violation — 사용자 결정 우회 대상이 아니므로 Round 1 부터 재합의"
      user_escalation_supersede "$TARGET" "$esc_violation" || { echo "[FAIL] 사용자 에스컬레이션 체크포인트 갱신 실패" >&2; exit 1; }
    else
      esc_reason="$(user_escalation_field "$TARGET" '.reason')"
      esc_unanswered="$(user_escalation_unanswered "$TARGET" | paste -sd, -)"
      if [ -n "$esc_unanswered" ]; then
        echo "[STOP] 사용자 결정 대기 중($esc_reason) — 답 없는 blocker: $esc_unanswered. 모델 호출 없음. 실제 답은 러너의 --apply-decision으로 적용한다. 부분 기록은 --record-decision을 사용한다." >&2
        user_escalation_report "$TARGET" >&2
        jq -n --arg t "$TARGET" --arg s "$esc_reason" --arg i "$(user_escalation_field "$TARGET" '[.issues[].id] | join(",")')" --arg r "$(user_escalation_field "$TARGET" '.review')" --arg u "$esc_unanswered" \
          '{phase:$t, status:$s, issues:$i, review:$r, unanswered:$u}' > "$WORK_DIR/state.json"
        exit 2
      fi
      if ! user_escalation_docs_synced "$TARGET"; then
        echo "[STOP] 사용자 결정 대기 중($esc_reason) — 답은 모두 기록됐지만 $TARGET 단계 계약이 그대로다. 같은 답을 다시 묻지 않는다. 단일 레코드는 러너의 APPLY_RECORDED로 반영한다. 모델 호출 없음." >&2
        jq -n --arg t "$TARGET" --arg s "$esc_reason" --arg i "$(user_escalation_field "$TARGET" '[.issues[].id] | join(",")')" --arg r "$(user_escalation_field "$TARGET" '.review')" \
          '{phase:$t, status:$s, issues:$i, review:$r, unanswered:"", docs_unsynced:true}' > "$WORK_DIR/state.json"
        exit 2
      fi
      user_escalation_accept "$TARGET" || { echo "[FAIL] 사용자 에스컬레이션 수리 기록 실패: $(user_escalation_file "$TARGET")" >&2; exit 1; }
      if [ "$(user_escalation_step "$TARGET")" = POLICY_RESOLVED ]; then
        echo "=== [$TARGET] 정책 답 수리(POLICY_RESOLVED) — 남은 REVISE_DOC은 독립 재검증한다 ==="
      else
        echo "=== [$TARGET] 사용자 결정 수리(USER_RESOLVED, $esc_reason): blocker $(user_escalation_field "$TARGET" '[.issues[].id] | join(",")') 전부에 사용자 답 — 검증자·디자이너를 다시 부르지 않고 다음 단계로 (검증자 PASS 아님) ==="
        user_escalation_field "$TARGET" '.answers[] | "\(.id) → \(.decision)"' | sed 's/^/  /'
        jq -n --arg t "$TARGET" --arg r "$esc_reason" --arg i "$(user_escalation_field "$TARGET" '[.issues[].id] | join(",")')" --arg rv "$(user_escalation_field "$TARGET" '.review')" \
          '{phase:$t, status:"USER_RESOLVED", escalation:$r, issues:$i, review:$rv}' > "$WORK_DIR/state.json"
        exit 0
      fi
    fi;;
esac

# POLICY_RESOLVED is not an accepted consensus. The fresh review must
# explicitly reconsider the technical claims preserved from the original review.
mixed_technical="$(user_escalation_technical_context "$TARGET")" || { echo "[FAIL] 정책 답 이후 기술 blocker 근거를 확인할 수 없다" >&2; exit 1; }
round=1
next_step="VALIDATOR_PENDING"
prev_fingerprint=""   # 직전 라운드 blocker 내용 지문 (교착 감지용)
prev_review=""
prev_snapshot=""
# 디자이너의 Codex App Server 호출이 '완료 여부 불명'으로 남아 있으면 재개 판정 전에 멈춘다. 아래 재개 판정은 DESIGNER_PENDING + 문서 변경을
# '디자이너가 일부 고친 뒤 죽음'으로 보고 디자이너 호출 없이 검증자로 넘어간다 — 그 경로는 run_edit_role 의 호출 전 게이트를 거치지 않는다.
codex_app_stop_if_uncertain "designer-$TARGET" "$TARGET 재실행" || exit 1
if [ -f "$RESUME_STATE" ]; then
  if ! jq -e --argjson cv "$CONSENSUS_CHECKPOINT_VERSION" '.version==$cv' "$RESUME_STATE" >/dev/null 2>&1; then
    # 포맷 버전이 다르면 지문의 의미가 다르다 — 비교하지 않고 처음부터 (건너뛰기 오판 방지)
    echo "[WARN] 합의 체크포인트 포맷 버전 불일치(현재 $CONSENSUS_CHECKPOINT_VERSION) — Round 1 부터 다시 검증"
  elif jq -e --arg t "$TARGET" --argjson v "$VALIDATOR_CONTRACT_VERSION" \
      '.target==$t and .contract_version==$v' "$RESUME_STATE" >/dev/null 2>&1; then
    round="$(jq -r '.round' "$RESUME_STATE")"
    next_step="$(jq -r '.next_step' "$RESUME_STATE")"
    prev_review="$(jq -r '.review // ""' "$RESUME_STATE")"
    prev_snapshot="$(jq -r '.snapshot // ""' "$RESUME_STATE")"
    saved_editable="$(jq -r '.editable_fingerprint // ""' "$RESUME_STATE")"
    saved_upstream="$(jq -r '.upstream_fingerprint // ""' "$RESUME_STATE")"
    cur_editable="$(consensus_editable_fingerprint "$TARGET")"
    cur_upstream="$(consensus_upstream_fingerprint "$TARGET")"
    case "$next_step" in
      PASS)
        # 지문 일치 + 리뷰 파일이 해당 round 의 실제 PASS 리뷰(현재 계약)일 때만 재사용 — 파일 존재만으로 복원하지 않는다
        if consensus_pass_current "$TARGET"; then
          echo "=== [$TARGET] 기존 PASS 체크포인트 재사용 (round $round, 입력 변경 없음) ==="
          jq -n --arg t "$TARGET" --arg r "$round" '{phase:$t, status:"PASS", rounds:($r|tonumber)}' > "$WORK_DIR/state.json"
          exit 0
        fi
        echo "[$(date '+%F %T')] 기존 PASS 가 현재 입력·계약에 대해 유효하지 않음 — Round 1 부터 다시 검증"
        restart_from_round_1;;
      DESIGNER_PENDING|VALIDATOR_PENDING)
        if [ "$next_step" = VALIDATOR_PENDING ] && [ "$round" -le 1 ]; then
          restart_from_round_1   # 초기 상태 — 검사할 이전 리뷰가 없다
        elif [ ! -f "$prev_review" ] || [ ! -f "$prev_snapshot" ]; then
          echo "[WARN] 체크포인트가 가리키는 리뷰/스냅샷 없음 — Round 1 부터 다시 검증"
          restart_from_round_1
        elif [ "$saved_upstream" != "$cur_upstream" ]; then
          # 상위 입력(request/design/사용자 결정)이 바뀌었다 — 저장된 리뷰는 옛 입력에 대한 것이라 무효
          echo "[$(date '+%F %T')] 상위 입력 문서 변경 감지 — 저장된 리뷰 무효, Round 1 부터 다시 검증"
          restart_from_round_1
        elif [ "$next_step" = DESIGNER_PENDING ] && native_resume_active DESIGNER "$TARGET-designer-round-$(printf '%02d' "$round")"; then
          # native Agent 디자이너의 인계 요청이 진행 중이다(재실행 pass) — 문서가 바뀐 것은 그 Agent 의 결과일 수 있다. '호출 중 죽음'으로 보고 건너뛰지 않고
          # 호출 지점으로 가서 캡처된 결과를 검증·수용한다(호출 전 문서 지문·source tree 는 요청에 저장된 값으로 scope 가드를 그대로 적용).
          echo "[$(date '+%F %T')] 디자이너 native 요청 진행 중 — 호출 지점에서 결과를 확인한다"
        elif [ "$next_step" = DESIGNER_PENDING ] && contract_designer_acceptance_matches "$RESUME_STATE"; then
          # candidate 수용 뒤 체크포인트를 옮기기 전에 중단했다. disposition·문서 변경 유무와 무관하게 같은 수용을 다시 시키지 않는다.
          echo "[WARN] 체크포인트에 결속된 디자이너 수용 확인 — 같은 수정을 재실행하지 않고 다음 검증 라운드로 진행"
          round=$((round + 1)); next_step="VALIDATOR_PENDING"
          save_consensus_checkpoint "$round" "$next_step" "$prev_review" "$prev_snapshot"
        elif [ "$next_step" = DESIGNER_PENDING ] && [ "$saved_editable" != "$cur_editable" ]; then
          # 현재 계약이 이 차례의 candidate 수용과 일치하지 않는다. 별도 초안을 종결 라운드로 넘기지 않는다.
          echo "[$(date '+%F %T')] 디자이너 차례에 계약이 초안 수용으로 바뀌었다 — 저장된 리뷰는 옛 계약에 대한 것이라 무효, Round 1 부터 다시 검증"
          restart_from_round_1
        fi;;
      *) echo "[WARN] 알 수 없는 next_step '$next_step' — Round 1 부터 다시 검증"; restart_from_round_1;;
    esac
    [ -z "$prev_review" ] || prev_fingerprint=$(jq -Sc '[.blocking_issues[] | {id, action, category, change_relation, evidence_type, basis_refs, conflict_refs, code_refs, reachable_scenario, impact, minimum_contract_needed, user_question, options}] | sort_by(.id)' "$prev_review")
    echo "[$(date '+%F %T')] consensus-loop 재개: $TARGET round $round / $next_step"
  else
    echo "[WARN] 합의 체크포인트 계약 버전 불일치 — 현재 계약으로 Round 1 부터 다시 검증"
  fi
fi

# 검증자 응답의 형식·근거·ref 위반: 판정으로 쓰지 않고 멈춘다(자동 재호출 없음). 위반 내용은 사용자에게만 보인다. 같은 입력으로 다시 부르는 검증자에게는
# 버린 응답의 판정·id·분류·ref 를 알리지 않고 형식 요건만 다시 준다(검증자는 계속 fresh). 러너는 consensus-failure.txt 를 읽어 종료 사유에 싣는다(호출 전에 러너가 비운다).
validator_response_reject() { # 위반 내용
  local fp="$fp_editable|$fp_upstream" prior='[]' n next msg
  if [ -f "$rejected" ]; then prior="$(jq -c --arg fp "$fp" 'if .input_fingerprint == $fp then .rejections else [] end' "$rejected")" || exit 1; fi
  n=$(( $(jq 'length' <<< "$prior") + 1 ))
  cp "$review" "${rejected%.json}-$n.json" \
    && jq -n --arg fp "$fp" --argjson prior "$prior" --arg v "$1" --arg r "${rejected%.json}-$n.json" --arg at "$(date '+%FT%T%z')" \
      '{version:1, input_fingerprint:$fp, rejections:($prior + [{violation:$v, review:$r, rejected_at:$at}])}' > "$rejected.tmp" && mv "$rejected.tmp" "$rejected" \
    || { echo "[FAIL] 검증자 응답 거부 기록 실패: $rejected" >&2; exit 1; }
  if [ "$n" = 1 ]; then next="같은 명령으로 한 번 재실행하면 새 검증자가 형식 요건을 다시 받고 처음부터 판정한다(자동 재호출 없음)"
  else next="같은 입력에서 $n 번째 응답 오류다 — 재실행하지 말고 기록($rejected)의 위반을 사용자에게 보고한다"; fi
  msg="$1 — 검증자 응답 오류로 중단: ${rejected%.json}-$n.json. 계약은 바뀌지 않았다. $next"
  echo "[FAIL] $msg" >&2
  printf '%s\n' "$msg" > "$WORK_DIR/consensus-failure.txt"
  exit 1
}

while [ "$round" -le $((MAX_SPEC_ROUNDS + MAX_SPEC_TECHNICAL_REPAIR_ROUNDS + 1)) ]; do
  tag=$(printf '%02d' "$round")
  review="$WORK_DIR/reviews/validator-$TARGET-round-$tag.json"

  if [ "$next_step" = "VALIDATOR_PENDING" ]; then
  echo "=== [$TARGET] Round $round/$((MAX_SPEC_ROUNDS + 1)) : 검증자 검토 (기술 복구 한도 $MAX_SPEC_TECHNICAL_REPAIR_ROUNDS) ==="

  # Round 1 은 입장 조건을 만족하는 문제를 전부 낸다. Round 2+ 는 재감사가 아니라 종결 검토다.
  prev_context="This is Round 1. Emit every problem that meets the admission conditions in this round — do not defer any to a later round. Every issue has origin ROUND_1, with previous_issue_id and revision_ref as empty strings."
  if [ -z "$prev_review" ] && [ -n "$mixed_technical" ]; then
    prev_context="$prev_context
[UNRESOLVED TECHNICAL CLAIMS AFTER USER POLICY ANSWER] The user answered only the product-policy question. Recheck each preserved technical claim against the current contract and repository; if it still meets admission criteria, report it as a Round 1 REVISE_DOC issue. The policy answer does not approve or resolve these claims: $mixed_technical"
  fi
  contract_diff=""
  if [ -n "$prev_review" ]; then
    contract_diff="$WORK_DIR/reviews/contract-diff-$TARGET-round-$tag.json"
    feature_contract diff "$prev_snapshot" "$CONTRACT_FILE" > "$contract_diff" || { echo "[FAIL] 라운드 계약 diff 생성 실패: $prev_snapshot" >&2; exit 1; }
    # 종결 검증자는 fresh 세션이고, 직전 라운드에서 넘어오는 것은 blocker 의 구조화된 주장·증거(identity·증거 위치·실행 경로·영향·요구 불변식)뿐이다.
    # reasoning 은 끊되 evidence 는 끊지 않는다: 직전 검증자의 자유 서술(why_blocks_now)과 디자이너의 disposition 은 넘기지 않는다 — 현재 계약·diff·저장소로 다시 판정시킨다.
    prev_blockers="$WORK_DIR/reviews/prev-blockers-$TARGET-round-$tag.json"
    jq '[.blocking_issues[] | {id, category, evidence_type, basis_refs, conflict_refs, code_refs, reachable_scenario, impact, minimum_contract_needed}]' "$prev_review" > "$prev_blockers" \
      || { echo "[FAIL] 직전 blocker 요약 생성 실패: $prev_review" >&2; exit 1; }
    prev_context="This is Round $round (closing review). Inputs: claims and evidence of the previous blockers = $prev_blockers (id / category / evidence_type / basis_refs / conflict_refs / code_refs / reachable_scenario = claimed execution path / impact = claimed impact / minimum_contract_needed = required minimum invariant), the actual contract diff since the previous round = $contract_diff ([{id, path, op}] — record IDs and field paths), and the current contract ([FEATURE CONTRACT]). A previous blocker is not a confirmed fact but a claim to recheck — starting from its evidence locations and execution path, recheck directly against the current contract and repository; emit it as UNRESOLVED_PREVIOUS ONLY IF the required invariant is still broken in the current contract and it meets the admission conditions, otherwise drop it. Whether the document owner accepted or rejected the issue, and why, is not a judgment input and is not passed. ONLY three kinds of blocking are allowed in this round, marked by origin: UNRESOLVED_PREVIOUS (the previous issue is unresolved — the same id from the previous review in id and previous_issue_id, revision_ref an empty string even if the record was revised) / REVISION_REGRESSION (a direct regression the previous revision created — previous_issue_id an empty string, the diff location contract:<ID>[/<field>] in revision_ref) / NEWLY_EXPOSED_BY_REVISION (information absent in Round 1 first exposed by the revision — previous_issue_id an empty string, revision_ref required — diff location contract:<ID>[/<field>]). Do NOT raise separate problems that were already visible in the previous round. Drop resolved issues."
  fi

  # ---------- 검증자 검토: 읽기 전용, 스키마 강제 JSON (CLI 는 VALIDATOR_MODEL 로 라우팅) ----------
  # 공통 계약(validator-review-*.md) 뒤에 프로필 오버레이를 붙인다. 오버레이는 envsubst 를 거치지 않는다(치환 변수 없음).
  # 검증자 입력의 계약은 payload 한 번뿐이다(feature-contract payload): [FEATURE CONTRACT] TOON(design: request·design / impl: 전체), [REQUEST SOURCES] request.txt 원문 +
  # path SRC 목록, [USER DECISIONS] 이 target 의 scoped USER_DECISION(compact JSON lines — PASS/upstream 지문과 같은 scope 필터). 원장의 DISPOSITION 은 넘기지 않는다.
  fp_editable="$(consensus_editable_fingerprint "$TARGET")"; fp_upstream="$(consensus_upstream_fingerprint "$TARGET")"
  rejected="$WORK_DIR/reviews/validator-$TARGET-round-$tag.rejected.json"
  if [ -f "$rejected" ] && jq -e --arg fp "$fp_editable|$fp_upstream" '.input_fingerprint == $fp' "$rejected" > /dev/null; then
    prev_context="$prev_context

[RESPONSE FORMAT] The runner discarded an earlier response for this round because of its form. Its content is withheld and says nothing about the contract: review from scratch. Requirements for every response: it matches the output schema; verdict BLOCK has at least one blocking issue and verdict PASS has none; issue ids are unique; each blocking issue fills exactly the evidence, link and question fields its action, category, evidence_type and origin require and leaves the others empty; every ref names an existing contract record, decision, or repository-relative path with a valid line range (no '..'), and a revision_ref is inside this round's contract diff."
  fi
  # 계약 변경 영향 근거(참고): 파일이 있으면 지금 정본 기준으로 갱신하고(남은 초안은 보지 않는다. 갱신 실패는 합의를 막지 않는다) 경로만 알린다(내용은 싣지 않는다). native 재실행 pass 는 요청 발행 때의 블록을 그대로 쓴다 —
  # 그 사이 --contract-impact 가 파일을 처음 만들어도 프롬프트가 달라져 유효한 판정이 낡은 요청으로 거부되지 않게.
  evidence_block=""
  if native_resume_active VALIDATOR "$TARGET-validator-round-$tag"; then
    # 이 값이 생기기 전에 발행된 요청에는 없다 — 그 프롬프트에는 블록이 없었으므로 빈 값으로 렌더링하고, 수용·거부는 브리지의 대조가 정한다
    evidence_block="$(native_pre_get evidence_block 2>/dev/null)" || evidence_block=""
  elif [ "$TARGET" = impl ] && [ -f "$CONTRACT_EVIDENCE_FILE" ]; then
    if contract_evidence_prepare canonical; then
      evidence_block="[CONTRACT EVIDENCE — advisory search output, optional to read]
$(pwd -P)/$CONTRACT_EVIDENCE_FILE lists literal text hits in this repository for the paths, names and phrases the contract changes. You MAY read it to check a concrete contract claim, for example an existing test or guard that pins a value the contract changes and whether that file is covered by \`changes\`. A match alone is not a blocker, and no hit or a truncated list does not prove there is no impact. The admission criteria are unchanged."
    else echo "[CONTRACT EVIDENCE] unavailable: $CONTRACT_EVIDENCE_ERROR — 검증자에게 알리지 않고 계속한다"; fi
  fi
  validator_payload="$WORK_DIR/reviews/validator-payload-$TARGET-round-$tag.txt"
  contract_validator_payload "$TARGET" "$validator_payload" || { echo "[FAIL] 검증자 입력(payload) 생성 실패: $validator_payload" >&2; exit 1; }
  validator_prompt=$(PROJECT_CONVENTIONS="$PROJECT_CONVENTIONS" WORK_DIR="$WORK_DIR" PREV_CONTEXT="$prev_context" \
    FEATURE_CONTRACT="$(contract_payload_block "$validator_payload" FEATURE_CONTRACT)" REQUEST_SOURCES="$(contract_payload_block "$validator_payload" REQUEST_SOURCES)" \
    USER_DECISIONS="$(contract_payload_block "$validator_payload" USER_DECISIONS)" \
    render_prompt "$VALIDATOR_PROMPT_FILE" '${PROJECT_CONVENTIONS} ${WORK_DIR} ${PREV_CONTEXT} ${FEATURE_CONTRACT} ${REQUEST_SOURCES} ${USER_DECISIONS}')"$VALIDATOR_OVERLAY""${evidence_block:+

$evidence_block}"
  # conventions 는 검증자 프롬프트 본문(validator-review-design.md / -impl.md 1행의 ${PROJECT_CONVENTIONS})에 이미 렌더링돼 있으므로 "" 를 넘긴다.
  # 두 프롬프트 파일 모두 이 플레이스홀더를 가져야 한다 — 하나라도 빠지면 그 단계 검증자는 conventions.md 를 받지 못한다(위 start-up 검사가 막는다).
  # 검증자 세션은 호출마다 fresh 다(이름에 invocation id) — 종결 검토가 직전 검증자 대화에 anchoring 되지 않게 하고, 같은 라운드 재시도·Round 1 재시작도 옛 대화를 --resume 하지 않는다.
  # 이 정책은 CLI 독립이다: codex 로 라우팅돼도 key 가 호출마다 다르고 accept 를 부르지 않으므로 codex exec resume 은 쓰이지 않는다(도구가 지원해도 의도적 미사용).
  # 라운드 간 상태는 위 prev_context 의 파일로만 넘긴다. 디자이너는 판정자가 아니라 문서 수정자이므로 stage 세션을 그대로 이어간다(아래).
  # native Agent 로 라우팅되면 이 호출은 요청을 발행하고 exit 42 로 나가거나(1차), 캡처된 결과를 물질화하고 돌아온다(재실행 pass).
  # NATIVE_INPUT_FP: 요청 발행 뒤 합의 문서·상위 입력이 바뀌었으면 낡은 판정이다(브리지가 불수용). 다른 backend 는 이 값을 쓰지 않는다.
  NATIVE_INPUT_FP="$fp_editable|$fp_upstream"
  # G3: 호출 전 정본 sha·원장. native 재실행 pass 에서는 요청 발행 때 저장한 값을 쓴다.
  if native_resume_active VALIDATOR "$TARGET-validator-round-$tag"; then
    validator_guard_before="$(native_pre_get contract_guard_before)" || { echo "[FAIL] 검증자 native 요청에 호출 전 상태가 없음: $(native_request_file)" >&2; exit 1; }
  else
    validator_guard_before="$(contract_guard_snapshot)"
    native_pre_begin VALIDATOR && native_pre_put contract_guard_before "$validator_guard_before" && native_pre_put evidence_block "$evidence_block" || { echo "[FAIL] 검증자 호출 전 상태 기록 실패" >&2; exit 1; }
  fi
  run_readonly_json_role VALIDATOR "validator-$TARGET-round-$tag-$(new_invocation_id)" "$TARGET-validator-round-$tag" "$SCHEMA_FILE" "$review" "$validator_prompt" "" \
    || exit 1
  NATIVE_INPUT_FP=""
  guard_tampered_stop "검증자 $TARGET round $round" "$validator_guard_before"
  # CLI 는 스키마를 호출 인자로 강제했다. native Agent 는 그런 강제가 없으므로 같은 스키마를 Shell 이 직접 검사한다(다른 backend 에서도 무해한 재확인).
  if [ "$(role_backend VALIDATOR)" = claude_native ]; then
    schema_errors="$(json_schema_violations "$SCHEMA_FILE" "$review")" || { echo "[FAIL] 검증자 출력 스키마 검사 실행 실패: $review" >&2; exit 1; }
    [ "$(jq 'length' <<< "$schema_errors")" -eq 0 ] \
      || validator_response_reject "검증자 응답이 스키마($SCHEMA_FILE)와 다름: $(jq -c '.[0:5]' <<< "$schema_errors")"
  fi

  verdict=$(jq -er '.verdict' "$review") || { echo "[FAIL] 리뷰 JSON이 스키마와 다름: $review" >&2; exit 1; }
  jq -e --argjson v "$VALIDATOR_CONTRACT_VERSION" '.schema_version==$v' "$review" >/dev/null 2>&1 \
    || { echo "[FAIL] 리뷰 schema_version 이 현재 계약($VALIDATOR_CONTRACT_VERSION)과 다름: $review" >&2; exit 1; }
  # 스키마가 표현 못 하는 조건부 필수·상호 배제·연계를 여기서 강제 — 근거 없는 blocker 는 응답 오류다.
  # 러너가 보장하는 것은 origin 의 형식과 참조 대상(직전 이슈 id, 모든 ref 의 실재, revision_ref 가 라운드 diff 의 레코드·필드)의 존재까지다.
  # 수정과 신규 blocker 사이의 의미적 인과관계는 tests/validator-cases.md 의 감도 회귀 세트로 본다.
  prev_ids_json='[]'
  [ -z "$prev_review" ] || prev_ids_json=$(jq -c '[.blocking_issues[].id]' "$prev_review")
  dup_ids=$(jq -r '[.blocking_issues[].id] | group_by(.) | map(select(length>1) | .[0]) | join(",")' "$review")
  [ -z "$dup_ids" ] || validator_response_reject "중복 blocker id($dup_ids)"
  bad=$(jq -r --arg round "$round" --argjson prev "$prev_ids_json" '
    .blocking_issues[] | select(
      (.evidence_type=="DIRECT_MISMATCH" and ((.conflict_refs|length)==0 or .impact=="")) or
      (.evidence_type=="REACHABLE_FAILURE" and ((.code_refs|length)==0 or .reachable_scenario=="" or .impact=="")) or
      (.evidence_type=="UNDECIDED_CHOICE" and (.action!="ASK_USER" or .category!="POLICY_UNDECIDED" or (.conflict_refs|length)>0 or (.code_refs|length)>0 or .reachable_scenario!="")) or
      (.category=="POLICY_UNDECIDED" and (.action!="ASK_USER" or .evidence_type!="UNDECIDED_CHOICE")) or
      (.action=="REVISE_DOC" and (.minimum_contract_needed=="" or .impact=="" or .user_question!="" or (.options|length)>0)) or
      (.action=="ASK_USER" and (.user_question=="" or (.options|length)<2 or .minimum_contract_needed!="")) or
      (($round|tonumber)==1 and (.origin!="ROUND_1" or .previous_issue_id!="" or .revision_ref!="")) or
      (($round|tonumber)>1 and (
        .origin=="ROUND_1" or
        (.origin=="UNRESOLVED_PREVIOUS" and (.previous_issue_id=="" or .previous_issue_id!=.id or .revision_ref!="" or (.previous_issue_id as $pid | ($prev|index([$pid]))==null))) or
        (.origin!="UNRESOLVED_PREVIOUS" and (.revision_ref=="" or .previous_issue_id!=""))))
    ) | .id' "$review")
  if [ -n "$bad" ]; then
    validator_response_reject "근거·연계 필드가 빠지거나 어긋난 blocker($(echo "$bad" | paste -sd, -)): $(jq -c --arg ids "$bad" '($ids | split("\n")) as $w | [.blocking_issues[] | select(.id | IN($w[])) | {id, action, category, evidence_type, origin, previous_issue_id, revision_ref, conflict_refs:(.conflict_refs | length), code_refs:(.code_refs | length), options:(.options | length)}]' "$review")"
  fi
  # ref 실재(contract:<ID>[/필드]·source:<경로>:La-Lb·decision:<UD>·code_refs)와 Round 2+ revision_ref ∈ 라운드 diff — 기존 입장 검사 뒤에 본다
  contract_check_args
  refs_rc=0; refs_out="$(feature_contract refs --stage "$TARGET" "${CONTRACT_CHECK_ARGS[@]}" ${contract_diff:+--diff "$contract_diff"} "$CONTRACT_FILE" "$review")" || refs_rc=$?
  case "$refs_rc" in
    0) ;;
    2) validator_response_reject "실재하지 않는 ref 또는 diff 밖 revision_ref: $(printf '%s\n' "$refs_out" | awk 'NR <= 5' | paste -sd' ' -)";;
    *) echo "[FAIL] 검증자 ref 검사 실행 실패: $review" >&2; exit 1;;
  esac
  ids=$(jq -r '[.blocking_issues[].id] | sort | join(",")' "$review")
  fingerprint=$(jq -Sc '[.blocking_issues[] | {id, action, category, change_relation, evidence_type, basis_refs, conflict_refs, code_refs, reachable_scenario, impact, minimum_contract_needed, user_question, options}] | sort_by(.id)' "$review")
  echo "검증자 verdict: $verdict / blocking: ${ids:-없음}"
  jq -r '.blocking_issues[]? | "  [\(.id)] \(.category) / \(.change_relation) / \(.evidence_type) / \(.action) / origin=\(.origin)\n      근거: \(.basis_refs | join(", "))\n      충돌·코드: \((.conflict_refs + .code_refs) | join(", "))" + (if .reachable_scenario != "" then "\n      경로: \(.reachable_scenario)\n      영향: \(.impact)" else "" end) + "\n      지금 막는 이유: \(.why_blocks_now)" + (if .action=="ASK_USER" then "\n      → 질문: \(.user_question)\n        선택지: \(.options | join(" | "))" else "\n      → 최소 계약: \(.minimum_contract_needed)" end)' "$review"

  # 모순 응답은 재시도 없이 즉시 실패 — 스키마만 통과했다고 올바른 리뷰로 간주하지 않는다
  if { [ "$verdict" = "PASS" ] && [ -n "$ids" ]; } \
     || { [ "$verdict" = "BLOCK" ] && [ -z "$ids" ]; }; then
    validator_response_reject "모순 리뷰 응답: verdict=$verdict / blocking=${ids:-0건}"
  fi
  [ ! -f "$rejected" ] || mv "$rejected" "${rejected%.json}.used.$(date '+%Y%m%d-%H%M%S')-$$.json" || { echo "[FAIL] 검증자 응답 거부 기록 정리 실패: $rejected" >&2; exit 1; }

  if [ "$verdict" = "PASS" ] && [ -z "$ids" ]; then
    echo "=== [$TARGET] 문서 합의 완료 (round $round) ==="
    # PASS 도 체크포인트로 남긴다 — 러너가 다음 stage 를 기록하기 전에 죽어도 재진입 시 검증자를 다시 부르지 않는다
    save_consensus_checkpoint "$round" "PASS" "$review" ""
    user_escalation_mark_technical_verified "$TARGET" "$review" || exit 1
    jq -n --arg t "$TARGET" --arg r "$round" '{phase:$t, status:"PASS", rounds:($r|tonumber)}' > "$WORK_DIR/state.json"
    exit 0
  fi

  # ASK_USER: 문서 재작성으로 풀리지 않는 문제(범위 밖 공용 컴포넌트 수정·제품 정책 선택)는 디자이너를 거치지 않고 즉시 사용자에게
  ask_ids=$(jq -r '[.blocking_issues[] | select(.action=="ASK_USER") | .id] | join(",")' "$review")
  if [ -n "$ask_ids" ]; then
    # 같은 리뷰의 REVISE_DOC은 원본 리뷰에 보존하고 정책 답 뒤 독립 검증한다. 사용자 답 대상이 아니다.
    echo "[STOP] 검증자가 사용자 결정을 요구함($ask_ids). user_question / options 를 사용자에게 그대로 전달." >&2
    escalate_to_user ASK_USER "$review"
  fi

  # No ASK_USER is left: these are technical claims, not a policy vote.
  # The extra budget is independent and only applies after a real revision
  # with a changed blocker set (never on a validator-only run or a deadlock).
  if [ -n "$ids" ] && [ "$fingerprint" = "$prev_fingerprint" ]; then
    stop_technical_consensus DEADLOCK "$review"
  fi
  if [ "$round" -gt "$MAX_SPEC_ROUNDS" ]; then
    if [ "$MAX_SPEC_ROUNDS" -gt 0 ] && [ "$round" -le "$((MAX_SPEC_ROUNDS + MAX_SPEC_TECHNICAL_REPAIR_ROUNDS))" ] && \
       [ -n "$prev_snapshot" ] && [ -f "$prev_snapshot" ] && ! cmp -s "$prev_snapshot" "$CONTRACT_FILE"; then
      echo "[TECHNICAL_REPAIR] 진전 있는 REVISE_DOC에 독립 복구 예산 1회 사용 — 다음 검증은 필수"
    else
      stop_technical_consensus MAX_ROUNDS_EXCEEDED "$review"
    fi
  fi
  prev_fingerprint="$fingerprint"
  prev_review="$review"

  # 검증 완료 → 디자이너 호출 '전에' 체크포인트. 디자이너가 실패하면 이 상태가 그대로 남아
  # 재실행이 같은 리뷰 JSON 으로 디자이너만 다시 부른다.
  prev_snapshot="$WORK_DIR/reviews/contract-snapshot-$TARGET-round-$tag.json"
  cp "$CONTRACT_FILE" "$prev_snapshot" || { echo "[FAIL] 계약 스냅샷 저장 실패: $prev_snapshot" >&2; exit 1; }
  candidate_preflight_retire "$WORK_DIR/reviews/designer-candidate-$TARGET-round-$tag.preflight.json"   # 새 리뷰다 — 같은 라운드 번호의 이전 리뷰에 답한 candidate 를 쓰지 않는다
  next_step="DESIGNER_PENDING"
  save_consensus_checkpoint "$round" "$next_step" "$prev_review" "$prev_snapshot"
  fi # VALIDATOR_PENDING

  if [ "$next_step" = "DESIGNER_PENDING" ]; then
  # ---------- 디자이너 응답: 러너가 encode 한 candidate TOON 을 고치고 disposition 파일에 이슈마다 ACCEPT/REJECT ----------
  # 같은 stage(design|impl) 의 라운드 사이에서만 세션을 이어간다 — 다른 stage 의 검증·설계 문맥은 계약/체크포인트로만 전달
  echo "--- 디자이너가 리뷰($(basename "$prev_review"))를 반영/반박합니다 ---"
  designer_result="$WORK_DIR/reviews/designer-$TARGET-round-$tag.raw"
  # 디자이너 입력은 blocker 의 구조화된 주장·증거뿐이다 — 검증자의 자유 서술(why_blocks_now)은 넘기지 않는다. prev_review 에서 매번 결정적으로 다시 만든다(재개 포함).
  designer_input="$WORK_DIR/reviews/designer-input-$TARGET-round-$tag.json"
  jq '{blocking_issues: [.blocking_issues[] | {id, category, change_relation, evidence_type, basis_refs, conflict_refs, code_refs, reachable_scenario, impact, minimum_contract_needed}]}' "$prev_review" > "$designer_input" \
    || { echo "[FAIL] 디자이너 입력 생성 실패: $prev_review" >&2; exit 1; }
  candidate_file="$WORK_DIR/reviews/designer-candidate-$TARGET-round-$tag.toon"
  dispositions_file="$WORK_DIR/reviews/designer-dispositions-$TARGET-round-$tag.jsonl"
  candidate_rejection="$WORK_DIR/reviews/designer-candidate-$TARGET-round-$tag.rejection.json"
  candidate_preflight="$WORK_DIR/reviews/designer-candidate-$TARGET-round-$tag.preflight.json"
  if candidate_preflight_matches "$candidate_preflight" "$candidate_file" "$dispositions_file"; then
    echo "[$(date '+%F %T')] 저장한 디자이너 candidate 의 수용부터 다시 한다(직전 중단: preflight 실행 오류) — 디자이너 호출 없음: $candidate_file"
    candidate_base="$(jq -r '.base_sha256' "$candidate_preflight")" && designer_rc="$(jq -r '.designer_exit_code' "$candidate_preflight")" \
      && designer_docs_before="$(jq -r '.designer_docs_before' "$candidate_preflight")" && journal_lines_before="$(jq -r '.journal_lines_before' "$candidate_preflight")" \
      || { echo "[FAIL] preflight 재시도 기록 읽기 실패: $candidate_preflight" >&2; exit 1; }
  else
  candidate_preflight_retire "$candidate_preflight"
  # 호출 전 상태: 합의 지문(editable), source 작업 트리(WORK_DIR 제외 tree), 정본 sha·원장(G3), candidate 의 기준 정본 sha. 디자이너는 편집 역할이라 계약 밖 파일도 쓸 수 있다.
  # native Agent 재실행 pass 에서는 Agent 가 이미 candidate 를 고친 뒤다 — 다시 encode 하지 않고 요청 발행 때 저장한 값을 쓴다(가드 기준이 흐려지지 않게).
  if native_resume_active DESIGNER "$TARGET-designer-round-$tag"; then
    journal_lines_before="$(native_pre_get journal_lines_before)" && designer_docs_before="$(native_pre_get designer_docs_before)" \
      && designer_tree_before="$(native_pre_get designer_tree_before)" && designer_guard_before="$(native_pre_get contract_guard_before)" \
      && candidate_base="$(native_pre_get candidate_base)" \
      || { echo "[FAIL] 디자이너 native 요청에 호출 전 상태가 없음: $(native_request_file)" >&2; exit 1; }
  else
    journal_lines_before="$(contract_journal_lines)"
    designer_docs_before="$(consensus_editable_fingerprint "$TARGET")"
    designer_tree_before="$(snapshot_worktree_tree)" || { echo "[FAIL] 디자이너 호출 전 tree 스냅샷 실패" >&2; exit 1; }
    designer_guard_before="$(contract_guard_snapshot)"
    candidate_base="$(contract_file_sha "$CONTRACT_FILE")"
    feature_contract encode "$CONTRACT_FILE" > "$candidate_file" && : > "$dispositions_file" \
      || { echo "[FAIL] 디자이너 candidate 작성 실패: $candidate_file" >&2; exit 1; }
    save_consensus_checkpoint "$round" "$next_step" "$prev_review" "$prev_snapshot" "$candidate_base"
    native_pre_begin DESIGNER && native_pre_put journal_lines_before "$journal_lines_before" && native_pre_put designer_docs_before "$designer_docs_before" \
      && native_pre_put designer_tree_before "$designer_tree_before" && native_pre_put contract_guard_before "$designer_guard_before" \
      && native_pre_put candidate_base "$candidate_base" || { echo "[FAIL] 디자이너 호출 전 상태 기록 실패" >&2; exit 1; }
  fi
  designer_payload="$WORK_DIR/reviews/designer-payload-$TARGET-round-$tag.txt"
  contract_validator_payload "$TARGET" "$designer_payload" || { echo "[FAIL] 디자이너 사용자 결정 입력 생성 실패" >&2; exit 1; }
  candidate_diagnostics=none
  # 다른 정본 위의 거부 기록(초안 수용으로 계약이 바뀌기 전)은 이 candidate 의 진단이 아니다
  [ ! -f "$candidate_rejection" ] || candidate_diagnostics="$(jq -r --arg b "$candidate_base" 'if .base_sha256 == $b then (.diagnostics | tojson) else "none" end' "$candidate_rejection")" || exit 1
  designer_prompt=$(REVIEW_FILE="$designer_input" WORK_DIR="$WORK_DIR" ROUND="$round" CANDIDATE_FILE="$candidate_file" DISPOSITIONS_FILE="$dispositions_file" \
    CONTRACT_TEMPLATE="$SKILL_DIR/templates/feature-contract.toon" CONTRACT_SCHEMA="$SKILL_DIR/schemas/feature-contract.schema.json" \
    USER_DECISIONS="$(contract_payload_block "$designer_payload" USER_DECISIONS)" CANDIDATE_DIAGNOSTICS="$candidate_diagnostics" \
    render_prompt "$DESIGNER_PROMPT_FILE" '${REVIEW_FILE} ${WORK_DIR} ${ROUND} ${CANDIDATE_FILE} ${DISPOSITIONS_FILE} ${CONTRACT_TEMPLATE} ${CONTRACT_SCHEMA} ${USER_DECISIONS} ${CANDIDATE_DIAGNOSTICS}')
  designer_rc=0
  run_edit_role DESIGNER "designer-$TARGET" "$TARGET-designer-round-$tag" "$designer_result" "$designer_prompt" "$PROJECT_CONVENTIONS" "" "" || designer_rc=$?
  designer_tree_after="$(snapshot_worktree_tree)" || { echo "[FAIL] 디자이너 호출 후 tree 스냅샷 실패" >&2; exit 1; }
  if [ "$designer_tree_after" != "$designer_tree_before" ]; then
    # 합의 단계에서 구현 파일이 바뀌었다 — rc 와 무관하게 디자이너 허용 범위 위반. 자동 원복 없음, 같은 디자이너 자동 재호출 없음, 검증자에게 넘기지 않음.
    record_designer_scope_guard "$designer_tree_before" "$designer_tree_after" "$TARGET" "$round" "$designer_rc" || { echo "[FAIL] designer-scope 가드 기록 실패" >&2; exit 1; }
    echo "[STOP] DESIGNER_SCOPE_VIOLATION: 디자이너($TARGET round $round, exit $designer_rc)가 합의 대상 밖 source 작업 트리를 바꿈(전: $designer_tree_before / 후: $designer_tree_after). 자동 원복하지 않음 — 변경을 확인한 뒤 호출 전 tree 로 되돌리기 전에는 재실행이 모델 호출 0회로 같은 사유로 멈춘다(designer-scope.guard.json)." >&2
    git diff --stat "$designer_tree_before" "$designer_tree_after" -- >&2 || true
    jq -n --arg t "$TARGET" --arg r "$round" --arg b "$designer_tree_before" --arg a "$designer_tree_after" --argjson rc "$designer_rc" \
      '{phase:$t, status:"DESIGNER_SCOPE_VIOLATION", round:($r|tonumber), before_tree:$b, after_tree:$a, designer_exit_code:$rc}' > "$WORK_DIR/state.json"
    exit 2
  fi
  guard_tampered_stop "디자이너 $TARGET round $round" "$designer_guard_before"
  # 완료 여부 불명(Codex App Server 호출 기록 UNKNOWN 등)은 '끝났지만 종료 코드만 비정상'이 아니다 — candidate 가 바뀌었어도 수용하지 않고 멈춘다
  # (체크포인트 DESIGNER_PENDING·변경 그대로, anomaly 기록 없음). turn 이 끝난 것이 확인된 실패는 아래 CLI_EXIT_STATUS_MISMATCH 경로 그대로다.
  codex_app_stop_if_uncertain "designer-$TARGET" "$TARGET round $round" || exit 1
  review_resolution_stop_if_tampered "디자이너 $TARGET round $round"
  fi # 디자이너 호출
  # candidate·disposition 수용(정본 교체·disposition append 는 러너만 한다). 거부면 정본·원장 불변, 체크포인트 DESIGNER_PENDING 그대로 — 같은 실행에서 디자이너를 다시 부르지 않는다.
  # 워커 진입 뒤의 candidate 가 지금 유효한 완료 unit·진행 중 워커 계약·실행 lock 을 새로 무효화하면 수용하지 않는다(feature_007, scripts/contract-change.sh).
  #   이미 무효인 unit(승인된 계약 변경이 예고한 재실행)만 건드리는 candidate 는 그대로 수용한다. 넘길 때는 오케스트레이터 초안으로 옮겨 일반 계약 변경 경로(계획 → 사용자 승인 → 적용)를 탄다.
  accept_rc=0
  if contract_change_worker_entered; then
    effect_rc=0; candidate_effect="$(contract_change_candidate_effect "$candidate_file" "$dispositions_file")" || effect_rc=$?
    case "$effect_rc" in
      0) if jq -e '.unattributed_extensions != ""' <<< "$candidate_effect" >/dev/null; then
           # 승인으로 해결할 수 없는 변경이다. 다음 디자이너에게 기존 거부 진단을 전달한다.
           CONTRACT_GATE_DETAIL="SCOPE_EXTENSION_UNATTRIBUTED — 승인된 확장의 unit ID와 경로를 유지한다. $(jq -r .unattributed_extensions <<< "$candidate_effect")"
           jq -n --arg at "$(date '+%FT%T%z')" --arg c "$candidate_file" --arg d "$dispositions_file" --arg m "$CONTRACT_GATE_DETAIL" --arg b "$candidate_base" \
             '{version:1,rejected_at:$at,base_sha256:$b,candidate:$c,dispositions:$d,diagnostics:[{rule:"SCOPE_EXTENSION_UNATTRIBUTED",pointer:"/units",message:$m}]}' \
             > "$candidate_rejection.tmp.$$" && mv "$candidate_rejection.tmp.$$" "$candidate_rejection" || exit 1
           accept_rc=1
         elif jq -e '((.units_rerun + .units_in_progress_rerun) | length) > 0 or .projection_relock or .projection_unknown' <<< "$candidate_effect" >/dev/null; then
           moved=0; contract_change_candidate_to_draft "$candidate_file" || moved=$?
           [ "$moved" != 2 ] || { echo "[FAIL] 디자이너 candidate 를 계약 초안으로 옮기지 못함: $candidate_file" >&2; exit 1; }
           candidate_preflight_retire "$candidate_preflight"
           effect_text="$(jq -r 'def l(a): if (a | length) == 0 then "없음" else (a | join(", ")) end;
             "새로 무효가 되는 완료 unit: \(l(.units_rerun)) / 진행 중 unit: \(l(.units_in_progress_rerun)) / 실행 lock 재확정: \(if .projection_relock then "필요" elif .projection_unknown then "판정 불가" else "없음" end)"' <<< "$candidate_effect")"
           if [ "$moved" = 0 ]; then
             next="candidate 를 계약 초안($CONTRACT_DRAFT)으로 옮겼다(disposition $dispositions_file 은 원장에 붙이지 않았다). 옵션 없는 일반 실행이 이 초안의 계약 변경 계획으로 멈춘다 — 계획을 사용자에게 그대로 보이고 승인받으면 --contract-change-apply 로 적용하고, 거절하면 --contract-change-hold 로 보관한다(디자이너를 다시 부르지 않는다)"
           else
             next="계약 초안($CONTRACT_DRAFT)이 이미 있어 candidate($candidate_file)를 옮기지 않았다 — 그 초안부터 일반 실행으로 처리한다"
           fi
           echo "[STOP] DESIGNER_CANDIDATE_APPROVAL_REQUIRED: 디자이너($TARGET round $round) candidate 가 워커 진입 뒤 완료 작업을 새로 무효화한다 — 수용하지 않았다(정본·원장·완료 기록 불변). $effect_text. $next" >&2
           jq -n --arg t "$TARGET" --argjson r "$round" --argjson e "$candidate_effect" --arg d "$effect_text. $next" \
             '{phase:$t, status:"DESIGNER_CANDIDATE_APPROVAL_REQUIRED", round:$r, effect:$e, detail:$d}' > "$WORK_DIR/state.json"
           exit 2
         fi;;
      10) ;;   # candidate 를 풀 수 없다 — 아래 수용 함수가 같은 진단으로 거부한다
      *) echo "[FAIL] 디자이너 candidate 의 수용 전 영향 판정 실패: $candidate_file" >&2; exit 1;;
    esac
  fi
  if [ "$accept_rc" = 0 ]; then
    contract_candidate_accept "$TARGET" "$CONTRACT_FEATURE_ID" "$candidate_file" "$candidate_base" "$dispositions_file" "$round" \
      "$(jq -c '[.blocking_issues[].id]' "$prev_review")" "$candidate_rejection" || accept_rc=$?
  fi
  if [ "$accept_rc" = 3 ]; then
    jq -n --arg t "$TARGET" --argjson r "$round" --arg b "$candidate_base" --arg c "$(contract_file_sha "$candidate_file")" --arg d "$(contract_file_sha "$dispositions_file")" \
      --argjson rc "$designer_rc" --arg docs "$designer_docs_before" --argjson lines "$journal_lines_before" --arg detail "$CONTRACT_GATE_DETAIL" --arg now "$(date '+%FT%T%z')" \
      '{version:1, target:$t, round:$r, base_sha256:$b, candidate_sha256:$c, dispositions_sha256:$d, designer_exit_code:$rc, designer_docs_before:$docs, journal_lines_before:$lines, detail:$detail, recorded_at:$now}' \
      > "$candidate_preflight.tmp" && mv "$candidate_preflight.tmp" "$candidate_preflight" || { echo "[FAIL] preflight 재시도 기록 실패: $candidate_preflight" >&2; exit 1; }
    echo "[STOP] CONTRACT_PREFLIGHT_ERROR: 프로젝트 계약 preflight 를 끝까지 실행하지 못해 디자이너($TARGET round $round) candidate 를 수용하지 않았다 — 정본·원장 불변, 자동 원복 없음: $CONTRACT_GATE_DETAIL. 원인을 고친 뒤 재실행하면 디자이너를 다시 부르지 않고 이 candidate 의 수용부터 한다" >&2
    jq -n --arg t "$TARGET" --argjson r "$round" --arg d "$CONTRACT_GATE_DETAIL" '{phase:$t, status:"CONTRACT_PREFLIGHT_ERROR", round:$r, detail:$d}' > "$WORK_DIR/state.json"
    exit 2
  fi
  [ "$accept_rc" -gt 1 ] || candidate_preflight_retire "$candidate_preflight"
  case "$accept_rc" in
    0) ;;
    1) recovery_rc=0
       candidate_recovery_once "$candidate_rejection" "$candidate_file" "$dispositions_file" "$prev_review" "$candidate_base" || recovery_rc=$?
       case "$recovery_rc" in
         0) echo "[TECHNICAL_REPAIR] 후보 형식·근거 오류를 같은 리뷰/정본으로 1회 복구한다 — 원본 후보 보존, 정본·원장 불변"
            continue;;
         2) echo "[FAIL] 후보 복구 근거 기록 실패 — 모델 재호출 없음" >&2; exit 1;;
       esac
       recovery_key="$(printf '%s\n%s\n' "$candidate_base" "$(sha256_stdin < "$prev_review")" | sha256_stdin)"
       # Repeated candidate shape/evidence failure: do not erase the current
       # diagnostic or re-enter paid designer on the same inputs.
       if candidate_recovery_eligible "$candidate_rejection" && [ -d "$WORK_DIR/reviews/candidate-recovery-$TARGET-$recovery_key" ]; then
         stop_technical_consensus DESIGNER_REPAIR_EXHAUSTED "$prev_review"
       fi
       reject_next="기존 진단을 보존했다. 범위나 보호 상태를 바꾸지 않는 기술 수정이 필요한 경우 같은 입력의 무한 재호출 없이 원인을 고친다"
       if jq -e '[.diagnostics[] | select(.stale != true) | .rule] | length > 0 and all(. == "OWNERSHIP_SCOPE_CHANGED")' "$candidate_rejection" > /dev/null; then
         # 디자이너에게는 범위를 바꿀 권한이 없다 — 검증자가 요구한 파일이 범위 밖이면 몇 번을 다시 불러도 같은 거부다. 범위는 오케스트레이터 초안이 정한다
         scope_delta="$(feature_contract decode "$candidate_file" | jq -r --slurpfile b "$CONTRACT_FILE" '
           def paths: [.implementation.points[]?.changes[]?.path] | unique;
           (paths) as $a | ($b[0] | paths) as $o | "추가 \($a - $o | if . == [] then "없음" else join(", ") end) / 제외 \($o - $a | if . == [] then "없음" else join(", ") end)"')" || scope_delta="계산 실패"
         reject_next="그대로 재실행해도 풀리지 않는다 — 걸린 것은 범위 변경 하나이고 디자이너는 범위를 바꿀 수 없다(바뀌는 경로: $scope_delta). 이 경로를 사용자에게 보이고 승인받으면 feature-run.sh --feature ${CONTRACT_FEATURE_ID:-<id>} --contract-draft --from-candidate $candidate_file 로 이 candidate 를 초안으로 쓴 뒤 일반 실행한다(새 계약으로 검증자부터 다시 확인한다). 거절하면 범위를 그대로 두고 풀 방법을 정해 초안에 쓴다"
       fi
       echo "[STOP] DESIGNER_CANDIDATE_REJECTED: 디자이너($TARGET round $round) candidate·disposition 을 수용하지 않았다 — 정본·원장 불변: $CONTRACT_GATE_DETAIL (진단: $candidate_rejection). $reject_next" >&2
       jq -n --arg t "$TARGET" --arg r "$round" --slurpfile j "$candidate_rejection" '{phase:$t, status:"DESIGNER_CANDIDATE_REJECTED", round:($r|tonumber), diagnostics:$j[0].diagnostics}' > "$WORK_DIR/state.json"
       exit 2;;
    *) echo "[FAIL] 디자이너 candidate 수용 중 오류: $candidate_file" >&2; exit 1;;
  esac
  if [ "$designer_rc" -ne 0 ]; then
    if [ "$(consensus_editable_fingerprint "$TARGET")" = "$designer_docs_before" ]; then
      # 정본·disposition 변화 없음 → 기존 실패. 같은 디자이너 재실행은 안전하다(체크포인트 DESIGNER_PENDING 그대로).
      echo "[FAIL] 디자이너 실행 실패 (모델 '$DESIGN_REVISION_MODEL' 확인). 재실행 시 $TARGET round $round / DESIGNER_PENDING 부터 재개"; exit 1
    fi
    # 수용된 정본 변화 또는 disposition append 있음 → '디자이너 성공' 으로 간주하는 것이 아니다. 편집 결과는 있지만 CLI 완료 신호가 불확실하므로
    # 같은 편집을 반복하지 않고 독립 검증자에게 넘겨 판정시킨다(부분 수정이면 BLOCK 으로 기존 루프에 돌아오고, 충분하면 PASS).
    echo "[WARN] CLI_EXIT_STATUS_MISMATCH: DESIGNER $(role_cli DESIGNER) exited $designer_rc, but current invocation changed the $TARGET contract/dispositions; forwarding to the validator instead of replaying the designer"
    record_cli_anomaly DESIGNER "$(role_cli DESIGNER)" "$TARGET-designer-round-$tag" "$designer_rc" FORWARD_TO_VALIDATOR "$designer_result"
  fi
  echo "--- 디자이너 판정 (원장 decisions.jsonl 신규 DISPOSITION) ---"
  [ ! -f "$DECISIONS_JOURNAL" ] || tail -n +"$((journal_lines_before + 1))" "$DECISIONS_JOURNAL" | jq -r '"  [round \(.round)] \(.issue_id) \(.disposition): \(.reason)"'

  # 디자이너 성공(또는 변경 있음 + rc 불일치) → 다음 라운드 검증 대기 상태로 전환
  round=$((round + 1))
  next_step="VALIDATOR_PENDING"
  save_consensus_checkpoint "$round" "$next_step" "$prev_review" "$prev_snapshot"
  fi # DESIGNER_PENDING
done

stop_technical_consensus MAX_ROUNDS_EXCEEDED "$prev_review"
