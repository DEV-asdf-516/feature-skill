#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/run-entry.sh
# 인자 해석과 단독 명령, 피처 worktree 준비
# feature-run.sh 가 source 한다(최상위 흐름을 그 자리에서 실행한다). 직접 실행하지 않는다.
# =============================================================

# ---------- 인자 ----------
NEW=0; ARCHIVE_AS=""; BRANCH=""; WORKTREE=""; FEATURE_ID=""; FINALIZE=0; NEW_REVIEW_ATTEMPT=0; CONTRACT_IMPACT=0; REAPPROVE=0; REVIEW_RESOLUTION_INPUT=""; CONTRACT_READONLY=""; REPLACE_DRAFT=0; DRAFT_FROM_CANDIDATE=""; RECORD_DECISION_INPUT=""
APPLY_UNAPPROVED=0; APPLY_PLAN=0; ACCEPT_MERGE=""; RESOLVE_CONFLICTS=""; FINALIZE_DIAGNOSE=0; DIAGNOSE_ARCHIVE=""; COST_REPORT=0; COST_REPORT_JSON=0; CONTRACT_CHANGE_APPLY=""; SUPERSEDE_DOC_GAP=0; SUPERSEDE_DOC_GAP_TARGET=""; CONTRACT_CHANGE_HOLD=0; CONTRACT_CHANGE_RESTORE=""
APPLY_DECISION=0; PRODUCT_ACCEPTANCE_INPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --new) NEW=1;;
    --archive-as) ARCHIVE_AS="$2"; shift;;
    --branch) BRANCH="$2"; shift;;
    --worktree) WORKTREE="$2"; shift;;
    --feature) FEATURE_ID="$2"; shift;;
    --finalize) FINALIZE=1;;
    --product-acceptance)
      [ -z "$PRODUCT_ACCEPTANCE_INPUT" ] && [ -f "${2:-}" ] || { echo "[FAIL] --product-acceptance 는 기존 JSON 파일 하나를 받는다" >&2; exit 1; }
      PRODUCT_ACCEPTANCE_INPUT="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"; shift;;
    --new-review-attempt) NEW_REVIEW_ATTEMPT=1;;
    --contract-impact) CONTRACT_IMPACT=1;;
    --runner-approval) ;; # The main-session hook leaves the exact token for the runner.
    --supersede-doc-gap)
      printf '%s' "${2:-}" | grep -qE '^[^:[:space:]]+:[^:[:space:]]+:[0-9a-f]{64}$' || { echo "[FAIL] --supersede-doc-gap 은 닫을 체크포인트 하나(<피처 id>:<gap event_id>:<체크포인트 sha256> — --contract-impact 가 보여 준다)를 받는다: '${2:-}'" >&2; exit 1; }
      SUPERSEDE_DOC_GAP=1; SUPERSEDE_DOC_GAP_TARGET="$2"; shift;;
    --contract-change-hold) CONTRACT_CHANGE_HOLD=1;;
    --contract-change-restore)
      [ -n "${2:-}" ] || { echo "[FAIL] --contract-change-restore 는 --contract-change-hold 결과가 보인 보관본 디렉터리(contract-change/held/<시각>)를 받는다" >&2; exit 1; }
      CONTRACT_CHANGE_RESTORE="$2"; shift;;
    --contract-change-apply)
      printf '%s' "${2:-}" | grep -qE '^[0-9a-f]{64}$' || { echo "[FAIL] --contract-change-apply 는 일반 실행·--contract-impact 가 보여 준 계획 ID(sha256 64자) 전체를 받는다: '${2:-}'" >&2; exit 1; }
      CONTRACT_CHANGE_APPLY="$2"; shift;;
    --cost-report) COST_REPORT=1;;
    --json) COST_REPORT_JSON=1;;
    --reapprove) REAPPROVE=1;;
    --apply-unapproved) APPLY_UNAPPROVED=1;;
    --finalize-diagnose) FINALIZE_DIAGNOSE=1;;
    --archive-dir) DIAGNOSE_ARCHIVE="${2:-}"; shift;;
    --plan) APPLY_PLAN=1;;
    --accept-merge) ACCEPT_MERGE="${2:-}"; shift;;
    --resolve-conflict) RESOLVE_CONFLICTS="$RESOLVE_CONFLICTS${2:-}"$'\n'; shift;;
    --contract-draft|--contract-show)
      [ -z "$CONTRACT_READONLY" ] || { echo "[FAIL] --contract-draft 와 --contract-show 는 함께 쓸 수 없다" >&2; exit 1; }
      CONTRACT_READONLY="${1#--contract-}";;
    --replace-draft) REPLACE_DRAFT=1;;
    --from-candidate)
      [ -n "${2:-}" ] || { echo "[FAIL] --from-candidate 뒤에 디자이너 candidate 경로가 필요하다" >&2; exit 1; }
      DRAFT_FROM_CANDIDATE="$2"; shift;;
    --review-resolution)
      # worktree 로 옮겨 가기 전의 현재 디렉터리 기준 경로를 절대 경로로 고정한다
      [ -f "${2:-}" ] || { echo "[FAIL] --review-resolution 의 결정 파일이 없다: ${2:-}" >&2; exit 1; }
      REVIEW_RESOLUTION_INPUT="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"; shift;;
    --record-decision|--apply-decision)
      [ -z "$RECORD_DECISION_INPUT" ] || { echo "[FAIL] 답 입력 명령은 한 번만 지정한다" >&2; exit 1; }
      [ -f "${2:-}" ] || { echo "[FAIL] $1 의 입력 파일이 없다: ${2:-}" >&2; exit 1; }
      [ "$1" != --apply-decision ] || APPLY_DECISION=1
      RECORD_DECISION_INPUT="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"; shift;;
    *) echo "[FAIL] 알 수 없는 인자: $1" >&2; exit 1;;
  esac
  shift
done
if [ -n "$PRODUCT_ACCEPTANCE_INPUT" ]; then
  [ "$FINALIZE$APPLY_UNAPPROVED" = 10 ] || [ "$FINALIZE$APPLY_UNAPPROVED" = 01 ] || { echo "[FAIL] --product-acceptance 는 --finalize 또는 --apply-unapproved 에만 쓴다" >&2; exit 1; }
fi
# --contract-impact --json: stdout 에는 계획 JSON 하나만 낸다 — 나머지 출력(부트스트랩·로그)은 stderr 로 돌리고 계획은 원래 stdout(fd 3)으로 낸다
if [ "$CONTRACT_IMPACT" = 1 ] && [ "$COST_REPORT_JSON" = 1 ]; then exec 3>&1 1>&2; fi
# native 자동 재개 인자 — 수동 재실행과 같은 피처·브랜치·worktree 를 연다. worktree 는 지금 디렉터리 기준으로 고정한다(재개는 LAUNCH_ROOT 에서 뜬다).
resume_worktree="$WORKTREE"
[ -z "$resume_worktree" ] || [ "${resume_worktree#/}" != "$resume_worktree" ] || resume_worktree="$PWD/$resume_worktree"
RESUME_ARGV_JSON="$(jq -cn --arg f "$FEATURE_ID" --arg b "$BRANCH" --arg w "$resume_worktree" \
  '(if $f == "" then [] else ["--feature", $f] end) + (if $b == "" then [] else ["--branch", $b] end) + (if $w == "" then [] else ["--worktree", $w] end)')"

# ---------- 공용 배치: 이 실행이 열 작업 트리를 어느 모드든 쓰기 전에 확정한 원본과 대조한다 ----------
if [ "$FEATURE_LAYOUT" = shared ]; then
  WORKTREE="$resume_worktree"
  cd "$ROOT"
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  target_tree="$WORKTREE"
  [ -n "$target_tree" ] || [ -z "$FEATURE_ID" ] || target_tree="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
  if [ -n "$target_tree" ] && [ -d "$target_tree" ]; then
    feature_paths_same_repository "$target_tree"
    feature_paths_check_feature_record "$target_tree"
  fi
fi

# ---------- 런타임 결속: 이 실행이 여는 피처가 이 버전의 것인지 어느 모드든 쓰기 전에 본다 (결속을 만드는 것은 아래 worktree 확정 뒤 한 곳이다) ----------
binding_target="${resume_worktree:-$ROOT}"
archive_root="$ROOT"; [ "$FEATURE_LAYOUT" != shared ] || archive_root="$FEATURE_ORIGIN_ROOT"   # finalize archive 는 공용 배치에서는 원본의 WORK_DIR 아래, 프로젝트 사본에서는 종전대로 실행 루트 아래다
if [ -z "$resume_worktree" ] && [ -n "$FEATURE_ID" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  binding_target="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
fi
if [ -d "$binding_target" ]; then
  # 재결속이 끝나기 전에는 어느 모드도 시작하지 않는다 — 결속이 이미 이 버전으로 바뀌었어도 나머지 단계는 재결속 명령만 끝낸다
  ! binding_rebind_pending "$binding_target" || { binding_rebind_incomplete_message; exit 1; }
  binding_require "$binding_target" || exit 1
elif [ -n "$FEATURE_ID" ] && [ "$FINALIZE$APPLY_UNAPPROVED$FINALIZE_DIAGNOSE$COST_REPORT" != 0000 ]; then   # worktree 를 정리한 피처 — 그 모드가 읽는 archive 의 결속
  binding_target="$DIAGNOSE_ARCHIVE"
  if [ -z "$binding_target" ] && binding_target="$(feature_finalize_latest_record "$archive_root" "$FEATURE_ID")"; then binding_target="$(dirname "$binding_target")"; fi
  [ ! -d "$binding_target" ] || binding_require "$binding_target" || exit 1
fi

# ---------- --record-decision: 인자 조합 검사 ----------
if [ -n "$RECORD_DECISION_INPUT" ]; then
  [ "$NEW$FINALIZE$CONTRACT_IMPACT$REAPPROVE$NEW_REVIEW_ATTEMPT$APPLY_UNAPPROVED$APPLY_PLAN$FINALIZE_DIAGNOSE$COST_REPORT$COST_REPORT_JSON" = 0000000000 ] \
    && [ -z "$ARCHIVE_AS$REVIEW_RESOLUTION_INPUT$CONTRACT_READONLY$ACCEPT_MERGE$RESOLVE_CONFLICTS$DIAGNOSE_ARCHIVE" ] \
    || { echo "[FAIL] --record-decision 및 --apply-decision 은 다른 동작 옵션과 함께 쓸 수 없다(--feature·--branch·--worktree 만 함께 쓴다)" >&2; exit 1; }
fi

# ---------- --contract-change-apply: 승인된 계약 변경 계획의 적용 — 인자 조합 검사 ----------
if [ -n "$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] || [ "$SUPERSEDE_DOC_GAP" = 1 ] || [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  [ $(( (${#CONTRACT_CHANGE_APPLY} > 0) + SUPERSEDE_DOC_GAP + CONTRACT_CHANGE_HOLD + (${#CONTRACT_CHANGE_RESTORE} > 0) )) = 1 ] \
    || { echo "[FAIL] --contract-change-apply · --supersede-doc-gap · --contract-change-hold · --contract-change-restore 는 함께 쓸 수 없다" >&2; exit 1; }
  [ "$NEW$FINALIZE$CONTRACT_IMPACT$REAPPROVE$NEW_REVIEW_ATTEMPT$APPLY_UNAPPROVED$APPLY_PLAN$FINALIZE_DIAGNOSE$COST_REPORT$COST_REPORT_JSON" = 0000000000 ] \
    && [ -z "$ARCHIVE_AS$REVIEW_RESOLUTION_INPUT$CONTRACT_READONLY$ACCEPT_MERGE$RESOLVE_CONFLICTS$DIAGNOSE_ARCHIVE$RECORD_DECISION_INPUT" ] \
    || { echo "[FAIL] --contract-change-apply·--supersede-doc-gap·--contract-change-hold·--contract-change-restore 는 상태 전이 하나만 하는 모드다 — 다른 동작 옵션과 함께 쓸 수 없다(--feature·--branch·--worktree 만 함께 쓴다)" >&2; exit 1; }
fi

# ---------- --reapprove: 인자 조합 검사 (worktree·로그·run-state 어느 것도 만들거나 바꾸기 전) ----------
if [ "$REAPPROVE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --reapprove 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --reapprove 는 --new / --finalize / --contract-impact / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
fi

# ---------- --apply-unapproved: 사용자 수용(USER_ACCEPTED_UNAPPROVED) 결과의 원본 반영 — 인자 조합 검사 ----------
if [ "$APPLY_UNAPPROVED" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --apply-unapproved 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] \
    || { echo "[FAIL] --apply-unapproved 는 --new / --finalize / --contract-impact / --reapprove / --new-review-attempt / --review-resolution / --contract-draft·show 와 함께 쓸 수 없다" >&2; exit 1; }
  [ -z "$ACCEPT_MERGE" ] || printf '%s' "$ACCEPT_MERGE" | grep -qE '^[0-9a-f]{40,64}$' || { echo "[FAIL] --accept-merge 는 --plan 이 보여 준 merge tree 해시 전체여야 한다: '$ACCEPT_MERGE'" >&2; exit 1; }
elif [ "$APPLY_PLAN" = 1 ] || [ -n "$RESOLVE_CONFLICTS" ]; then
  echo "[FAIL] --plan·--resolve-conflict 는 --apply-unapproved 와 함께만 쓴다" >&2; exit 1
elif [ -n "$ACCEPT_MERGE" ]; then
  [ "$FINALIZE" = 1 ] || { echo "[FAIL] --accept-merge 는 --finalize 또는 --apply-unapproved 와 함께만 쓴다" >&2; exit 1; }
  printf '%s' "$ACCEPT_MERGE" | grep -qE '^[0-9a-f]{40,64}$' || { echo "[FAIL] --accept-merge 는 finalize 가 보여 준 merge tree 해시 전체여야 한다: '$ACCEPT_MERGE'" >&2; exit 1; }
fi

if [ -n "$REVIEW_RESOLUTION_INPUT" ]; then
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --review-resolution 은 --new / --finalize / --contract-impact / --reapprove / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
fi

# ---------- --contract-draft / --contract-show: 정본의 TOON 초안·출력 (읽기 전용 모드 — 모델 0회) ----------
# --contract-impact 처럼 기존 worktree 만 찾는다 — 부트스트랩·러너 락·run-state·live.log·live 뷰어를 거치지 않는다.
#   --contract-draft : 정본을 encode 해 contract-draft.toon 에, 그 sha 를 contract-draft.base 에 쓴다(초안이 이미 있으면 덮지 않는다). 수용은 다음 일반 실행(G1)이 한다.
#   --contract-show  : 정본을 TOON 으로 stdout 에 낸다(정본·state 불변).
{ [ "$REPLACE_DRAFT" = 0 ] && [ -z "$DRAFT_FROM_CANDIDATE" ]; } || [ "$CONTRACT_READONLY" = draft ] \
  || { echo "[FAIL] --replace-draft 와 --from-candidate 는 --contract-draft 와 함께 쓴다" >&2; exit 1; }
if [ -n "$CONTRACT_READONLY" ]; then
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$REAPPROVE" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --contract-$CONTRACT_READONLY 는 읽기 전용 모드다 — --new / --finalize / --contract-impact / --reapprove / --review-resolution / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
  if [ -n "$FEATURE_ID" ]; then
    source "$SKILL_DIR/scripts/feature-worktree.sh"
    feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] --contract-$CONTRACT_READONLY: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
    cd "$FEATURE_ROOT"
  elif [ -n "$WORKTREE" ]; then
    cd "$WORKTREE" 2>/dev/null && cd "$(git rev-parse --show-toplevel)" \
      || { echo "[FAIL] --contract-$CONTRACT_READONLY: 피처 worktree 가 없다($WORKTREE) — 읽기 전용 모드는 worktree 를 만들지 않는다" >&2; exit 1; }
  else
    cd "$ROOT"
  fi
  [ -f "$CONTRACT_FILE" ] || { echo "[FAIL] 정본이 없다($(pwd -P)/$CONTRACT_FILE) — 최초 초안은 $(pwd -P)/$CONTRACT_REQUEST_TXT(사용자 요구 원문)와 $(pwd -P)/$CONTRACT_DRAFT(템플릿 $SKILL_DIR/templates/feature-contract.toon 형식, stage DESIGN)를 직접 쓴 뒤 일반 실행으로 수용한다" >&2; exit 1; }
  if [ "$CONTRACT_READONLY" = show ]; then
    feature_contract encode "$CONTRACT_FILE" || { echo "[FAIL] 정본을 TOON 으로 바꾸지 못함: $(pwd -P)/$CONTRACT_FILE" >&2; exit 1; }
    exit 0
  fi
  source "$SKILL_DIR/scripts/fast-check.sh"
  if [ -n "$DRAFT_FROM_CANDIDATE" ]; then
    # 디자이너 candidate 는 그것이 고친 정본 위에서만 초안이 된다 — 거부 기록의 기준 sha·candidate sha 와 지금 파일을 대조한다
    draft_rejection="${DRAFT_FROM_CANDIDATE%.toon}.rejection.json"
    case "$DRAFT_FROM_CANDIDATE" in *..*) false;; "$WORK_DIR"/reviews/designer-candidate-*.toon|"$(pwd -P)/$WORK_DIR"/reviews/designer-candidate-*.toon) [ -f "$DRAFT_FROM_CANDIDATE" ] && [ ! -L "$DRAFT_FROM_CANDIDATE" ];; *) false;; esac \
      || { echo "[FAIL] --from-candidate 는 $WORK_DIR/reviews/designer-candidate-*.toon 만 받는다: $DRAFT_FROM_CANDIDATE" >&2; exit 1; }
    # 범위 변경만 오케스트레이터가 승인받아 쓸 수 있다 — 요구 절 수정·preflight 위반·형식 오류로 거부된 candidate 는 디자이너가 다시 고친다
    jq -e '[.diagnostics[] | select(.stale != true) | .rule] | length > 0 and all(. == "OWNERSHIP_SCOPE_CHANGED")' "$draft_rejection" > /dev/null 2>&1 \
      || { echo "[FAIL] 이 candidate 는 범위 변경만으로 거부된 것이 아니다($draft_rejection) — 초안으로 쓰지 않는다. 재실행하면 디자이너가 진단을 받아 다시 고친다" >&2; exit 1; }
    jq -e --arg b "$(contract_file_sha "$CONTRACT_FILE")" --arg c "$(contract_file_sha "$DRAFT_FROM_CANDIDATE")" '.base_sha256 == $b and .candidate_sha256 == $c' "$draft_rejection" > /dev/null 2>&1 \
      || { echo "[FAIL] 이 candidate 는 지금 정본의 것이 아니다(거부 기록 $draft_rejection 의 기준 sha·candidate sha 와 다름) — 초안으로 쓰지 않는다. --contract-draft 로 현재 정본에서 다시 시작한다" >&2; exit 1; }
  fi
  if [ -e "$CONTRACT_DRAFT" ]; then
    [ "$REPLACE_DRAFT" = 1 ] || { echo "[FAIL] 초안이 이미 있다($(pwd -P)/$CONTRACT_DRAFT) — 덮지 않는다. 그 초안을 고쳐 일반 실행으로 수용하거나, 쓰지 않을 초안이면 같은 명령에 --replace-draft 를 붙인다(지우지 않고 $CONTRACT_DRAFTS_DIR 아래로 보관한 뒤 새로 쓴다)" >&2; exit 1; }
    draft_kept="$CONTRACT_DRAFTS_DIR/replaced-$(date '+%Y%m%d-%H%M%S')-$$"
    mkdir -p "$CONTRACT_DRAFTS_DIR" && mv "$CONTRACT_DRAFT" "$draft_kept.toon" && { [ ! -f "$CONTRACT_DRAFT_BASE" ] || mv "$CONTRACT_DRAFT_BASE" "$draft_kept.base"; } \
      || { echo "[FAIL] 이전 초안을 보관하지 못함: $draft_kept.toon" >&2; exit 1; }
    echo "[contract-draft] 이전 초안을 보관했다: $(pwd -P)/$draft_kept.toon"
  fi
  contract_file_sha "$CONTRACT_FILE" > "$CONTRACT_DRAFT_BASE.tmp.$$" && mv "$CONTRACT_DRAFT_BASE.tmp.$$" "$CONTRACT_DRAFT_BASE" \
    && if [ -n "$DRAFT_FROM_CANDIDATE" ]; then cp "$DRAFT_FROM_CANDIDATE" "$CONTRACT_DRAFT.tmp.$$"; else feature_contract encode "$CONTRACT_FILE" > "$CONTRACT_DRAFT.tmp.$$"; fi && mv "$CONTRACT_DRAFT.tmp.$$" "$CONTRACT_DRAFT" \
    || { echo "[FAIL] 초안을 쓰지 못함: $(pwd -P)/$CONTRACT_DRAFT" >&2; exit 1; }
  echo "[contract-draft] 초안: $(pwd -P)/$CONTRACT_DRAFT (기준 정본 sha $(cat "$CONTRACT_DRAFT_BASE")${DRAFT_FROM_CANDIDATE:+, 내용은 디자이너 candidate $DRAFT_FROM_CANDIDATE}) — 고친 뒤 일반 실행이 수용한다"
  echo "$(contract_plan_hint)"
  echo "$(contract_evidence_hint)"
  exit 0
fi

# ---------- --feature <id> --cost-report: 읽기 전용 비용 조회 (모델·훅 0회, 러너 락·run-state·원장·바인딩 기록 없음) ----------
# --contract-show 처럼 기존 worktree 만 찾는다(부트스트랩·live.log·mkdir 없음). 계산은 scripts/lib/parent-usage.sh parent_usage_cost_report 가 한다.
if [ "$COST_REPORT" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --cost-report 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$APPLY_UNAPPROVED" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] && [ "$FINALIZE_DIAGNOSE" = 0 ] \
    || { echo "[FAIL] --cost-report 는 읽기 전용이다 — 다른 동작 옵션과 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  # worktree 를 정리한 피처(finalize 뒤)는 가장 최근 archive 의 기록으로 조회한다 — 그 결속의 런타임이 이 러너다(위 결속 검사)
  cost_tree="$WORKTREE"; [ -n "$cost_tree" ] || cost_tree="$(feature_worktree_path "$FEATURE_ID" "$(feature_main_root)")"
  if [ ! -d "$cost_tree" ] && cost_archive="$(feature_finalize_latest_record "$archive_root" "$FEATURE_ID")"; then
    parent_usage_cost_report "$(dirname "$cost_archive")" "$FEATURE_ID" "$COST_REPORT_JSON" archive; exit $?
  fi
  feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] --cost-report: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
  cd "$FEATURE_ROOT"
  parent_usage_cost_report "$FEATURE_ROOT" "$FEATURE_ID" "$COST_REPORT_JSON"; exit $?
elif [ "$COST_REPORT_JSON" = 1 ] && [ "$CONTRACT_IMPACT" = 0 ]; then
  echo "[FAIL] --json 은 --cost-report 또는 --contract-impact 와 함께만 쓴다" >&2; exit 1
fi

# ---------- --feature <id> --finalize-diagnose: 기존 반영 archive 와 지금 원본의 읽기 전용 대조 (모델 0회, 쓰기 0) ----------
if [ "$FINALIZE_DIAGNOSE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --finalize-diagnose 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] && [ "$FINALIZE" = 0 ] && [ "$APPLY_UNAPPROVED" = 0 ] && [ "$REAPPROVE" = 0 ] && [ "$CONTRACT_IMPACT" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] && [ -z "$REVIEW_RESOLUTION_INPUT" ] && [ -z "$CONTRACT_READONLY" ] \
    || { echo "[FAIL] --finalize-diagnose 는 읽기 전용이다 — 다른 동작 옵션과 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  exec </dev/null
  feature_finalize_diagnose "$FEATURE_ID" "$DIAGNOSE_ARCHIVE"; exit $?
elif [ -n "$DIAGNOSE_ARCHIVE" ]; then
  echo "[FAIL] --archive-dir 는 --finalize-diagnose 와 함께만 쓴다" >&2; exit 1
fi

# ---------- --feature <id> --finalize: DONE 된 피처 worktree 결과를 원본에 커밋 없이 반영하고 정리 (사용자 승인 뒤에만) ----------
# 파이프라인 stage 가 아니다 — 부트스트랩·러너 락·live.log 어느 것도 거치지 않고, 기존 worktree 를 찾아(없으면 만들지 않음) 검증·archive·
# B/O/F 3-way 반영·정리만 한다(scripts/feature-worktree.sh 의 finalize 절). 원본에서 실행한다. 종료 코드:
#   0 FINALIZED(또는 already finalized)  2 FINALIZE_CONFLICT / FINALIZE_MERGE_FAILED·UNVERIFIED / APPLY_INCOMPLETE / APPLIED_CLEANUP_INCOMPLETE(사용자 확인)
#   1 거부·오류(원본·worktree 불변)
if [ "$FINALIZE" = 1 ]; then
  [ -n "$FEATURE_ID" ] || { echo "[FAIL] --finalize 는 --feature <id> 와 함께 쓴다" >&2; exit 1; }
  [ "$NEW" = 0 ] || { echo "[FAIL] --finalize 와 --new 는 함께 쓸 수 없다" >&2; exit 1; }
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  source "$SKILL_DIR/scripts/fast-check.sh"
  exec </dev/null
  FINALIZE_ACCEPT_MERGE="$ACCEPT_MERGE"
  if feature_worktree_finalize "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then skill_reference_hint FINALIZE FINALIZED; feature_result_block 0 FINALIZE FINALIZED ""; exit 0; else rc=$?; fi
  case "$rc" in
    2) skill_reference_hint FINALIZE NEED_USER; feature_result_block 2 FINALIZE NEED_USER ""; exit 2;;
    *) echo "[FAIL] finalize 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨" >&2; skill_reference_hint FINALIZE REJECTED
       feature_result_block 1 FINALIZE REJECTED "finalize 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨"; exit 1;;
  esac
fi
# 사용자 수용(리뷰 미승인) 결과의 반영: 정상 finalize 엔진(B/O/F 3-way·임시 index·archive)을 미승인 모드로 쓴다. DONE·approved.fingerprint 를 요구하지도 만들지도 않는다.
#   --plan                 읽기 전용 계획(원본·index·worktree·archive 불변)
#   --accept-merge <tree>  병합 결과가 검사한 F 와 다를 때, 계획이 보여 준 그 merge tree 를 검사 없이 반영하겠다는 사용자 결정
# 종료 코드: 0 APPLIED_UNAPPROVED(또는 이미 반영)·계획 출력  2 충돌·병합 결과 미검증(사용자 결정 필요)  1 거부·오류(원본·worktree 불변)
if [ "$APPLY_UNAPPROVED" = 1 ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  source "$SKILL_DIR/scripts/fast-check.sh"
  exec </dev/null
  FINALIZE_MODE=unapproved; FINALIZE_PLAN_ONLY="$APPLY_PLAN"; FINALIZE_ACCEPT_MERGE="$ACCEPT_MERGE"; FINALIZE_RESOLVE_CONFLICTS="$RESOLVE_CONFLICTS"
  FEATURE_RESULT_NO_PERSIST="$APPLY_PLAN"
  apply_reason="$( [ "$APPLY_PLAN" = 1 ] && echo PLAN || echo APPLIED_UNAPPROVED)"
  if feature_worktree_finalize "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then skill_reference_hint APPLY_UNAPPROVED "$apply_reason"; feature_result_block 0 APPLY_UNAPPROVED "$apply_reason" ""; exit 0; else rc=$?; fi
  case "$rc" in
    2) skill_reference_hint APPLY_UNAPPROVED NEED_USER; feature_result_block 2 APPLY_UNAPPROVED NEED_USER ""; exit 2;;
    *) echo "[FAIL] 미승인 반영 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨" >&2; skill_reference_hint APPLY_UNAPPROVED REJECTED
       feature_result_block 1 APPLY_UNAPPROVED REJECTED "미승인 반영 실패 (--feature $FEATURE_ID) — 원본·worktree 는 위 사유대로 보존됨"; exit 1;;
  esac
fi

# ---------- --contract-impact: 읽기 전용 미리 보기의 인자 검사 ----------
# 미리 보기는 아무것도 만들지 않는다 — 피처 worktree 를 부트스트랩하지 않고(기존 것을 찾아 검증만), 안전 게이트 설정을 복사하지 않고,
# 산출물을 옮기는 --new 나 리뷰 시도를 여는 --new-review-attempt 와 함께 쓰지 않는다.
LOCATE_ONLY=""          # 기존 worktree 를 찾기만 하는 모드(--contract-impact·--record-decision) — worktree·게이트 설정·산출물 디렉터리를 만들지 않는다
IMPACT_GATE_SOURCE=""   # 미리 보기에서 worktree 로 옮겨 가기 전의 원본 root — 누락된 안전 게이트 설정을 복사 없이 보고하는 데만 쓴다
if [ "$CONTRACT_IMPACT" = 1 ]; then
  [ "$FINALIZE" = 0 ] && [ "$NEW" = 0 ] && [ "$NEW_REVIEW_ATTEMPT" = 0 ] \
    || { echo "[FAIL] --contract-impact 는 읽기 전용 미리 보기다 — --new / --finalize / --new-review-attempt 와 함께 쓸 수 없다" >&2; exit 1; }
  LOCATE_ONLY=--contract-impact
elif [ -n "$RECORD_DECISION_INPUT" ]; then
  LOCATE_ONLY=--record-decision
  [ "$APPLY_DECISION" = 0 ] || LOCATE_ONLY=--apply-decision
elif [ -n "$CONTRACT_CHANGE_APPLY" ]; then
  LOCATE_ONLY=--contract-change-apply
elif [ "$SUPERSEDE_DOC_GAP" = 1 ]; then
  LOCATE_ONLY=--supersede-doc-gap
elif [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  LOCATE_ONLY=--contract-change-hold
elif [ -n "$CONTRACT_CHANGE_RESTORE" ]; then
  LOCATE_ONLY=--contract-change-restore
fi
if [ -n "$LOCATE_ONLY" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  if [ -n "$FEATURE_ID" ]; then
    feature_worktree_locate_readonly "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] $LOCATE_ONLY: 기존 피처 worktree 를 확인하지 못함 (--feature $FEATURE_ID)" >&2; exit 1; }
  else
    [ -z "$WORKTREE" ] || [ -d "$WORKTREE" ] \
      || { echo "[FAIL] $LOCATE_ONLY: 피처 worktree 가 없다($WORKTREE) — 이 모드는 worktree 를 만들지 않는다. 진행 중인 피처에만 쓴다" >&2; exit 1; }
  fi
fi

# ---------- --feature <id>: 결정론적 전용 worktree 부트스트랩 (기본 모드) ----------
# branch feature/<id>, 경로 <main root 옆>/<repo>-feature-<id> 를 id 로 정한다. 없으면 원본의 dirty 상태(미커밋 tracked 변경·untracked)를
# bootstrap 커밋 없이 snapshot tree 로 옮겨 만들고, 있으면 그 worktree 와 그 안의 .agent-work 를 이어서 쓴다. --branch/--worktree 를
# 같이 주면 그 값이 이름을 대신한다(재실행 때도 같은 인자). 상세는 scripts/feature-worktree.sh.
FEATURE_WORKTREE_MODE=""; FEATURE_SNAPSHOT_TREE=""
if [ -n "$FEATURE_ID" ]; then
  source "$SKILL_DIR/scripts/feature-worktree.sh"
  # 재승인은 기존 worktree 만 쓴다 — finalize 로 정리됐거나 시작하지 않은 피처에 부트스트랩이 새 worktree·브랜치를 만들지 않게 먼저 찾는다
  if [ "$REAPPROVE" = 1 ]; then
    if feature_worktree_locate_existing "$FEATURE_ID" "$BRANCH" "$WORKTREE"; then locate_rc=0; else locate_rc=$?; fi
    case "$locate_rc" in
      0) ;;
      2) echo "[FAIL] 재승인 거부 — 피처 worktree 가 없다($FEATURE_WORKTREE_PATH). finalize 로 정리됐거나 시작하지 않은 피처다 — 새 worktree 를 만들지 않는다" >&2
         skill_reference_hint DONE REAPPROVE_REJECTED
         feature_result_block 1 DONE REAPPROVE_REJECTED "피처 worktree 가 없다($FEATURE_WORKTREE_PATH) — 새 worktree 를 만들지 않는다"; exit 1;;
      *) exit 1;;
    esac
  fi
  # 새 worktree 는 자기를 만든 트리를 원본으로 기록한다 — 다른 피처 worktree 안에서 만들면 그 기록이 이 실행의 원본(설정·agent 정의의 출처)과 어긋난다
  if [ "$FEATURE_LAYOUT" = shared ] && [ -z "$LOCATE_ONLY" ] && [ ! -e "$target_tree" ] && [ "$ROOT" != "$FEATURE_ORIGIN_ROOT" ]; then
    feature_paths_fail "새 피처(--feature $FEATURE_ID)를 피처 worktree($ROOT) 안에서 시작할 수 없다 — 원본 $FEATURE_ORIGIN_ROOT 에서 실행한다"
  fi
  # 기존 worktree 만 찾는 모드는 위에서 feature_worktree_locate_readonly 로 기존 worktree 를 찾았다 — 부트스트랩(생성·게이트 복사·feature.json 기록)을 거치지 않는다
  [ -n "$LOCATE_ONLY" ] \
    || feature_worktree_bootstrap "$FEATURE_ID" "$BRANCH" "$WORKTREE" || { echo "[FAIL] 피처 worktree 부트스트랩 실패 (--feature $FEATURE_ID)" >&2; exit 1; }
  WORKTREE="$FEATURE_ROOT"; BRANCH="$FEATURE_BRANCH"
fi

# ---------- 피처 전용 git worktree (수동 모드 — --feature 없이 경로·브랜치를 직접 지정) ----------
# 같은 working tree 를 다른 세션과 공유하면 git 은 변경 소유자를 기록하지 않으므로 워커·수정자·리뷰·승인이
# 다른 세션의 미커밋 변경을 "이번 작업"으로 오인할 수 있다. 디렉터리를 분리하면 물리적으로 존재하지 않는다.
# --worktree <dir> : 없으면 `git worktree add <dir> -b <branch> HEAD` 로 만들고(--branch 필수), 있으면 그대로 쓴다.
# 이후 모든 단계(산출물 .agent-work 포함)는 그 디렉터리에서 돈다. 완료 후 main 반영은 사용자가 병합 단계에서 한다.
if [ -n "$WORKTREE" ]; then
  if [ ! -d "$WORKTREE" ]; then
    [ -n "$BRANCH" ] || { echo "[FAIL] --worktree 로 새 worktree 를 만들려면 --branch <이름> 이 필요" >&2; exit 1; }
    if git -C "$ROOT" rev-parse --verify -q "$BRANCH" >/dev/null; then
      git -C "$ROOT" worktree add "$WORKTREE" "$BRANCH" || { echo "[FAIL] git worktree add 실패" >&2; exit 1; }
    else
      git -C "$ROOT" worktree add -b "$BRANCH" "$WORKTREE" HEAD || { echo "[FAIL] git worktree add 실패" >&2; exit 1; }
    fi
    echo "[feature-run] 피처 worktree 생성: $WORKTREE (branch $BRANCH)"
  fi
  wt_root="$(git -C "$WORKTREE" rev-parse --show-toplevel 2>/dev/null)" || { echo "[FAIL] $WORKTREE 는 git worktree 가 아님" >&2; exit 1; }
  [ "$(git -C "$wt_root" rev-parse --git-common-dir)" != "$(git -C "$wt_root" rev-parse --git-dir)" ] \
    || [ "$wt_root" != "$ROOT" ] || { echo "[FAIL] --worktree 가 현재 main working tree 를 가리킴 — 분리된 디렉터리여야 한다" >&2; exit 1; }
  # gitignore 된 안전 게이트 설정(.codex, .claude/settings.json, .claude/hooks)은 --feature 모드와 같이 원본에서 복사한다(실패는 중단)
  # 미리 보기는 복사하지 않는다 — 누락은 contract_impact_report 가 보고만 한다
  # An answer may resume model work. Locate an existing tree only, then require
  # the same project gates as a normal resume before any worker can start.
  if [ "$APPLY_DECISION" = 1 ] || { [ -z "$FEATURE_ID" ] && [ -z "$LOCATE_ONLY" ]; }; then
    source "$SKILL_DIR/scripts/feature-worktree.sh"
    feature_worktree_copy_gates "$ROOT" "$wt_root" || exit 1
    [ "$APPLY_DECISION" = 0 ] || FEATURE_WORKTREE_MODE=reused
  fi
  [ "$CONTRACT_IMPACT" = 0 ] || [ "$(cd "$wt_root" && pwd -P)" = "$(cd "$ROOT" && pwd -P)" ] || IMPACT_GATE_SOURCE="$ROOT"
  ROOT="$wt_root"
fi
cd "$ROOT"
# 결속은 락·계약·세션·요청·run-state 보다 먼저 만든다. 새 worktree 를 만들지 않는 모드는 대조만 한다
if [ -n "$LOCATE_ONLY" ]; then binding_require "$ROOT" || exit 1; else binding_create "$ROOT" || exit 1; fi
# 미리 보기는 산출물 디렉터리도 만들지 않는다 — 없으면 고정된 계약이 없는 것이다
if [ "$CONTRACT_IMPACT" = 1 ] && [ ! -d "$WORK_DIR" ]; then
  echo "[CONTRACT IMPACT] $ROOT/$WORK_DIR 없음 — 진행 중인 피처 산출물이 없다. 아직 고정된 계약이 없다(아무것도 만들지 않았다)"
  exit 0
fi
[ -z "$RECORD_DECISION_INPUT" ] || [ -d "$WORK_DIR" ] \
  || { echo "[FAIL] --record-decision: $ROOT/$WORK_DIR 없음 — 진행 중인 피처 산출물이 없다(아무것도 만들지 않았다)" >&2; exit 1; }

# 프로젝트 종속 경로 재바인딩 — 소스는 worktree 로 격리됐는데 규칙 파일·conventions·프로젝트 로컬 워커 스킬을 원본에서 읽으면
# 원본의 이후 변경이 이 실행에 새어 든다. 실행 엔진 위치(SKILL_DIR/FEATURE_SKILL_DIR)는 그대로 두고 프로젝트 경로만 바꾼다.
# 하위 루프(consensus/impl-review)는 로더(scripts/lib/bootstrap.sh)를 따로 source 하므로 환경 변수로 같은 값을 물려준다.
if [ "$(cd "$PROJECT_ROOT" && pwd -P)" != "$(pwd -P)" ]; then
  export FEATURE_PROJECT_ROOT="$ROOT"
  PROJECT_ROOT="$ROOT"
  CORE_RULES_FILE="$PROJECT_ROOT/.claude/hooks/core_rules.md"
  CONVENTIONS_FILE="$PROJECT_ROOT/conventions.md"
  # 미리 보기는 워커 규칙을 읽지 않고 게이트 설정을 복사하지도 않는다 — 누락은 보고만 하고(contract_impact_report) 여기서 멈추지 않는다
  [ -f "$CORE_RULES_FILE" ] || { [ "$APPLY_DECISION" = 0 ] && [ -n "$LOCATE_ONLY" ]; } || { echo "[FAIL] worktree 에 core_rules.md 없음: $CORE_RULES_FILE — .claude/hooks 를 커밋하거나 복사하라" >&2; exit 1; }
  echo "[feature-run] 프로젝트 경로 재바인딩: $PROJECT_ROOT (규칙·conventions·워커 스킬을 이 worktree 에서 읽는다)"
fi

if [ "$FEATURE_LAYOUT" = shared ]; then export FEATURE_ORIGIN_ROOT FEATURE_PROJECT_ROOT="$ROOT"; fi   # 하위 루프가 같은 두 루트를 쓴다

exec </dev/null
mkdir -p "$WORK_DIR"
