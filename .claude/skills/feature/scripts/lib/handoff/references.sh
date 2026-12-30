#!/usr/bin/env bash
# 종료 사유에 적용할 참조 문서의 범위와 계약 작성 자료를 안내한다.

# 종료 상태 → 오케스트레이터가 다음 행동 전에 읽을 참조 문서(절대 경로). 압축·재개 뒤에도 러너 출력만 보면 어느 파일을 읽을지 알 수 있다.
skill_reference_for() { # status reason
  case "$1:$2" in
    NEED_DOCS:DESIGN_MISSING) echo phase0-design.md;;
    NEED_DOCS:DECISION_INPUT_INVALID|NEED_DOCS:DECISION_CONTRACT_CONFLICT) echo exit-states-resume.md;;
    # 구현 문서 분기는 impl-docs.md 가 "Phase 0 3번(conventions 재대조)·4번(material decision 확인 세 가지)" 을 절차로 참조한다 —
    # 그 원문은 phase0-design.md 에만 있으므로 함께 안내한다(impl-docs.md 만 읽으면 컨벤션 대조 절차 없이 문서를 쓰게 된다).
    NEED_DOCS:*) echo "impl-docs.md phase0-design.md";;
    NEED_USER:WORKER_SESSION_*) echo "pipeline-contracts.md exit-states-resume.md";;
    NEED_USER:NATIVE_*|NATIVE_AGENT_REQUIRED:*) echo "native-agent.md";;
    NEED_USER:*) echo exit-states-resume.md;;
    DONE:*|FINALIZE:*|USER_ACCEPTED_UNAPPROVED:*|APPLY_UNAPPROVED:*) echo done-finalize.md;;
    # Codex 역할이 App Server backend 로 도는 설정이면 그 중단 코드(CODEX_TURN_* · CODEX_APP_SERVER_* · SESSION_BACKEND_MISMATCH)의 절차 문서도 함께 안내한다 —
    # 이 코드들은 하위 루프의 exit 1 로 올라와 ENV_ERROR 로 보인다. "원인 확인 후 재실행" 만으로는 불명 turn 의 확인·정리 절차를 알 수 없다.
    ENV_ERROR:*) if codex_app_server_configured; then echo "exit-states-resume.md codex-app-server.md"; else echo exit-states-resume.md; fi;;
  esac
}
codex_app_server_configured() { # 어느 역할이든 Codex App Server backend 로 라우팅돼 있는가(로더를 읽기 전이면 아니오)
  local r
  declare -F role_backend >/dev/null || return 1
  for r in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do [ "$(role_backend "$r" 2>/dev/null)" != codex_app_server ] || return 0; done
  return 1
}
skill_reference_section() { # file marker — "<from>\t<to>\t<제목 줄>"(펜스 밖 ##·### 제목 중 marker 를 담은 것이 정확히 하나일 때만, 아니면 반환 1)
  awk -v m="$2" '
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence || !/^#+[ \t]/ { next }
    { level = match($0, /[^#]/) - 1 }
    from && !to && level <= flevel { to = NR - 1 }
    (level == 2 || level == 3) && index($0, m) { n++; from = NR; flevel = level; head = $0 }
    END { if (n != 1) exit 1; printf "%d\t%d\t%s\n", from, (to ? to : NR), head }
  ' "$1"
}
# 세 번째 인자(native-agent.md 절 범위): 0 범위 없음, 1 절 범위, 2 정상 PREPARED — 절 범위 + 출력된 dispatch 를 그대로 수행하고 파일은 다른 state·경고·거부 때만 읽는다는 문구.
# 출력한 줄은 FEATURE_LAST_REFERENCE 에 남는다 — 종료 결과 블록(feature_result_block)이 같은 줄을 싣는다.
# 대화형 Claude 부모만 짧은 정상 경로를 쓴다. 다른 CLI·역할 실행과 명시적인 축약 해제는 원문을 받는다.
feature_parent_view() {
  [ "${FEATURE_TOOL_OUTPUT_COMPACT:-1}" != 0 ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] &&
    [ -n "${CLAUDE_PID:-}" ] && [ -z "${FEATURE_ROLE_CHILD:-}" ]
}
FEATURE_LAST_REFERENCE=""
skill_reference_hint() { # status reason [native-range 0|1|2] — 한 줄 출력(없으면 무출력)
  local names name marker range from to head item items="" ranged="" lead
  FEATURE_LAST_REFERENCE=""
  names="$(skill_reference_for "$1" "${2:-}")"
  [ -n "$names" ] || return 0
  for name in $names; do
    case "$1:$name" in
      NEED_USER:exit-states-resume.md|NEED_DOCS:exit-states-resume.md|NEED_USER:native-agent.md) marker="\`${2:-}\`";;
      ENV_ERROR:exit-states-resume.md) marker='`ENV_ERROR`';;
      NEED_USER:pipeline-contracts.md) marker='(worker stage)';;
      NATIVE_AGENT_REQUIRED:native-agent.md) if [ "${3:-0}" != 0 ]; then marker='`NATIVE_AGENT_REQUIRED`'; else marker=""; fi;;
      *) marker="";;
    esac
    if feature_parent_view; then
      case "$1:${2:-}:$name" in
        NATIVE_AGENT_REQUIRED::native-agent.md)
          if [ "${3:-0}" = 2 ]; then marker="반복 절차 (exit 42"; fi;;
        NEED_DOCS:DESIGN_MISSING:phase0-design.md) marker="설계 시작 절차";;
        NEED_DOCS:IMPL_DOCS_MISSING:phase0-design.md) marker="구현 전 근거 확인";;
        NEED_DOCS:IMPL_DOCS_MISSING:impl-docs.md) marker="구현 시작 절차";;
        DONE:*:done-finalize.md|FINALIZE:FINALIZED:done-finalize.md) marker="승인 후 정상 반영";;
      esac
    fi
    item="$SKILL_DIR/references/$name"
    if [ -n "$marker" ] && range="$(skill_reference_section "$item" "$marker")"; then
      IFS=$'\t' read -r from to head <<< "$range"
      item="$item:L$from-L$to ($head; Read offset=$from limit=$((to - from + 1)))"
      ranged=" — 표시된 절 전체를 읽고 추가 절은 해당 조건일 때만 읽는다"
    fi
    items="$items${items:+ , }$item"
  done
  lead="다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시)"
  if [ "$FEATURE_NEXT_ACTION" != null ] && { [ "$1" = NEED_USER ] || [ "$1" = ENV_ERROR ] || [ "${2:-}" = DECISION_INPUT_INVALID ]; }; then
    lead="상세 진단·수동 처리 시 읽는다"
    ranged=""
  fi
  [ "$1:${3:-0}" != NATIVE_AGENT_REQUIRED:2 ] || ranged=""
  [ "$1:${3:-0}" != NATIVE_AGENT_REQUIRED:2 ] || lead="위에 출력된 dispatch 를 그대로 한 번 수행한다 — 이 파일은 다른 state·경고·거부 때만 읽는다"
  FEATURE_LAST_REFERENCE="[SKILL REFERENCE] $1${2:+($2)} — $lead: $items$ranged$(conventions_read_hint "$1")"
  if contract_plan_return "$1" "${2:-}"; then FEATURE_LAST_REFERENCE="$FEATURE_LAST_REFERENCE || $(contract_plan_hint)"; fi
  if contract_evidence_return "$1" "${2:-}"; then FEATURE_LAST_REFERENCE="$FEATURE_LAST_REFERENCE || $(contract_evidence_hint)"; fi
  echo "$FEATURE_LAST_REFERENCE"
}
# 문서를 쓰거나 고칠 수 있는 반환(NEED_DOCS 전부, NEED_USER 의 문서 동기화)에는 worktree conventions.md 의 경로를 같은 줄에 싣는다.
# 러너는 conventions.md 본문을 출력하지 않는다 — 오케스트레이터는 러너를 백그라운드 로그로 돌리거나 출력을 head/grep 으로 줄여 읽고
# (실제 실행에서 출력 끝 본문 블록을 한 번도 읽지 않은 채 문서를 써 컨벤션 위반 구조가 REQUIRED 로 확정된 적이 있다), SKILL.md 는 어차피 파일을 Read 로 다시 읽게 한다.
# 그때 살아남는 것은 이 [SKILL REFERENCE] 한 줄이다. 그래서 본문이 아니라 "파일을 Read 도구로 직접 읽으라" 는 지시와 경로만 이 줄에 둔다.
conventions_read_hint() { # status — 한 줄에 이어 붙일 문구(해당 없으면 무출력)
  case "$1" in NEED_DOCS|NEED_USER) ;; *) return 0;; esac
  [ -n "${CONVENTIONS_FILE:-}" ] && [ -f "$CONVENTIONS_FILE" ] || return 0
  printf ' || [CONVENTIONS] 설계·구현 문서를 쓰거나 고치기 전에 이 파일을 Read 도구로 처음부터 끝까지 직접 읽고 규칙별로 대조한다(세션 기억·이전에 읽은 내용·절 번호 나열로 대신하지 않는다): %s' "$CONVENTIONS_FILE"
}
# 구현 계약을 쓰거나 고치는 반환인가 — 여기서만 계약 작성 계획을 새로 만들어 같은 줄에 경로와 요약을 싣는다. 계획 본문은 출력·프롬프트에 넣지 않는다.
contract_plan_return() { # status reason
  case "$1:$2" in
    NEED_DOCS:IMPL_DOCS_MISSING|NEED_DOCS:CONTRACT_DRAFT_INVALID|NEED_DOCS:CONTRACT_INVALID) return 0;;
    NEED_USER:UNDECIDED|NEED_USER:REVIEW_DOC_GAP|NEED_USER:DOC_GAP_*|NEED_USER:DESIGNER_CANDIDATE_REJECTED|NEED_USER:CONTRACT_PREFLIGHT_ERROR) return 0;;
    NEED_USER:ASK_USER|NEED_USER:DEADLOCK|NEED_USER:MAX_ROUNDS|NEED_DOCS:TECHNICAL_REPAIR_REQUIRED) [ "${STAGE:-}" = impl ];;
    *) return 1;;
  esac
}
# 계약 변경 영향 근거는 계약 작성 계획과 같은 반환에 싣는다. 계약이 아직 없는 DESIGN_MISSING 에서는 작성자가 용어 파일을 써 둔 때만이다.
contract_evidence_return() { # status reason
  case "$1:$2" in NEED_DOCS:DESIGN_MISSING) [ -f "$WORK_DIR/contract-evidence.terms" ];; *) contract_plan_return "$1" "$2";; esac
}
contract_evidence_hint() { # "[CONTRACT EVIDENCE] <절대 경로> — <요약>" 또는 unavailable 과 사유 — 실패해도 0(호출자의 종료 코드·사유는 그대로다)
  local summary
  CONTRACT_EVIDENCE_ERROR=""
  if contract_evidence_prepare && summary="$(contract_evidence_summary)"; then
    printf '[CONTRACT EVIDENCE] %s — %s' "$(pwd -P)/$CONTRACT_EVIDENCE_FILE" "$summary"
  else
    printf '[CONTRACT EVIDENCE] unavailable: %s' "$(tr '\n' ' ' <<< "${CONTRACT_EVIDENCE_ERROR:-원인 불명}" | sed 's/ *$//')"
  fi
}
contract_plan_hint() { # "[CONTRACT PLAN] <절대 경로> — <요약>" 또는 unavailable 과 사유 — 실패해도 0(호출자의 종료 코드·사유는 그대로다)
  local summary
  CHECK_PLAN_ERROR=""
  if contract_plan_prepare && summary="$(contract_plan_summary)"; then
    printf '[CONTRACT PLAN] %s — %s' "$(pwd -P)/$CONTRACT_PLAN_FILE" "$summary"
  else
    printf '[CONTRACT PLAN] unavailable: %s' "$(tr '\n' ' ' <<< "${CHECK_PLAN_ERROR:-원인 불명}" | sed 's/ *$//')"
  fi
}
