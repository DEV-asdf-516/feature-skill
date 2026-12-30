#!/usr/bin/env bash
# Project a stop into one parent action. This is display data, never executable input to the runner.
# Commands use only the fixed runner, its original routing arguments and runner-owned paths.
FEATURE_NEXT_ACTION=null

runner_command() {
  local arg
  printf 'bash '; feature_shell_word "$FEATURE_SKILL_DIR/scripts/feature-run.sh"
  while IFS= read -r -d '' arg; do printf ' '; feature_shell_word "$arg"; done < <(jq -j '.[] | . + "\u0000"' <<< "$RESUME_ARGV_JSON")
  for arg in "$@"; do printf ' '; feature_shell_word "$arg"; done
}

runner_next_action() { # status reason
  local code=REPORT_AND_STOP when=stop cmd="" msg="중단 원인과 근거를 보고하고 멈춘다. 확인 없이 재실행·승인·복원하지 않는다."
  case "$1:$2" in
    NEED_USER:UNDECIDED|NEED_USER:REVIEW_DOC_GAP)
      runner_decision_action DOC_GAP "" && return 0;;
    NEED_USER:ASK_USER|NEED_USER:DEADLOCK|NEED_USER:MAX_ROUNDS)
      case "$STAGE" in design|impl) runner_decision_action ESCALATION "$STAGE" && return 0;; esac;;
    NEED_USER:REVIEW_ESCALATION) runner_review_action && return 0;;
    NEED_USER:WORKER_SESSION_MISMATCH|NEED_USER:WORKER_SESSION_MISSING|NEED_USER:SESSION_CLI_MISMATCH)
      code=RESTORE_SESSION
      msg="세션 기록과 현재 설정의 차이를 보고한다. 기록된 세션 전제를 복구하거나 사용자가 재시작 방식을 정할 때까지 멈춘다. 세션을 초기화하지 않는다.";;
    NEED_USER:UNIT_CHECKPOINT_CHAIN_STALE|NEED_USER:UNIT_CONTRACT_STALE|NEED_USER:DOC_GAP_SCOPE_EXCEEDED|NEED_USER:DOC_GAP_LOCATION_UNRESOLVED|NEED_USER:REVIEW_CONTRACT_CHANGE_PENDING)
      code=INSPECT_IMPACT; when=read_only
      msg="영향과 복구 조건을 한 번 조회한다. 계획을 보여 주고 필요한 승인이나 수정 전까지 멈춘다."
      cmd="$(runner_command --contract-impact --json)"
      if [ "$2" = UNIT_CHECKPOINT_CHAIN_STALE ] && jq -e '.verdict=="RETRY_CHECK"' <<< "${FEATURE_RESULT_RECOVERY:-null}" >/dev/null; then
        code=RETRY_CHECK; when=after_repair
        msg="검사 실패 원인을 먼저 해소한다. 같은 작업의 재검증은 러너가 맡는다."
        cmd="$(runner_command)"
      fi;;
    NEED_USER:DOC_GAP_SCOPE_EXTENSION_INVALID|NEED_USER:DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE|NEED_USER:DOC_GAP_SOURCE_CHANGED)
      code=RECONCILE_SCOPE
      msg="gap 시점과 달라진 경로·소유권·승인 목록을 보고한다. 사용자 확인 없이 경로를 추가하거나 변경을 되돌리지 않는다.";;
    NEED_USER:UNIT_CONTRACT_IMPACT_REQUIRED)
      code=CONFIRM_UNIT_IMPACT
      msg="영향 대상과 지문을 사용자에게 제시한다. 각 unit의 영향 여부를 명시적으로 확인하기 전에는 진행하지 않는다.";;
    NEED_USER:UNIT_TEST_TIMEOUT|NEED_USER:UNIT_TEST_INCONCLUSIVE|NEED_USER:VERIFY_TIMEOUT|NEED_USER:VERIFY_INCONCLUSIVE|NEED_USER:UNIT_CHECK_ERROR|NEED_USER:FAST_CHECK_ERROR|NEED_USER:RISK_VERIFY_ERROR)
      code=RETRY_CHECK; when=after_repair
      msg="실행 오류와 작업 트리 변경을 먼저 확인한다. 원인이 해소되면 검사를 재개한다."
      cmd="$(runner_command)";;
    NEED_USER:CONTRACT_CHANGE_APPROVAL_REQUIRED|NEED_USER:CONTRACT_CHANGE_UNKNOWN)
      if [[ "${WAIT_PLAN_ID:-}" =~ ^[0-9a-f]{64}$ ]]; then
        code=APPROVE_PLAN; when=after_user_approval
        msg="계획 전체와 영향을 보여 준다. 사용자가 이 ID를 승인한 뒤에만 .claude/ALLOW_CONTRACT_CHANGE에 ID를 기록하고 실행한다."
        cmd="$(runner_command --runner-approval --contract-change-apply "$WAIT_PLAN_ID")"
      fi;;
    NEED_USER:CONTRACT_CHANGE_PLAN_STALE|NEED_USER:CONTRACT_CHANGE_PLAN_UNKNOWN|NEED_USER:CONTRACT_CHANGE_NOT_APPLICABLE)
      code=INSPECT_IMPACT; when=read_only
      msg="이전 승인을 재사용하지 않는다. 현재 계획을 한 번 조회한 뒤 멈춘다."
      cmd="$(runner_command --contract-impact --json)";;
    NEED_USER:NATIVE_*|NEED_USER:WORKER_OUTCOME_UNCERTAIN|NEED_USER:RESOLVED_GAP_REPEATED)
      code=PRESERVE_EVIDENCE
      msg="요청·결과·변경을 보존하고 원인을 보고한다. 재전송·세션 초기화·자동 원복·무조건 재실행을 하지 않는다.";;
    NEED_USER:REVIEW_OUTPUT_INVALID)
      code=NEW_REVIEW; when=after_user_approval
      msg="무효 판정 근거를 제시하고 새 리뷰 시도를 승인받은 뒤에만 실행한다."
      cmd="$(runner_command --new-review-attempt)";;
    NEED_USER:PARENT_DECISION_PENDING)
      code="WAIT_FOR_ANSWER"; when="stop"; cmd=""; msg="등록된 부모 질문의 fingerprint를 확인한다. 중복 질문·새로운 dispatch 없이 실제 답을 저장하고 영향 계획을 준비한다.";;
    NEED_DOCS:TECHNICAL_REPAIR_REQUIRED)
      code=REPAIR_CONSENSUS; when=after_repair
      msg="기술 blocker의 기존 계약 근거와 진단을 대조해 허용된 초안을 수정한다. 사용자 결정으로 만들어내지 않는다. 같은 입력을 반복 실행하지 않는다."
      cmd="$(runner_command --contract-draft)";;
    NEED_DOCS:DECISION_CONTRACT_CONFLICT)
      code=RECONCILE_CONTRACT
      msg="원문 답과 지목된 기존 규칙을 대조한다. 기존 규칙을 대체할 때는 --record-decision과 수동 초안으로 처리한다. 요구 변경은 design 결정과 request.amendments를 거친다. 같은 답을 자동 재제출하지 않는다.";;
    NEED_DOCS:DECISION_INPUT_INVALID|NEED_USER:REVIEW_RESOLUTION_INVALID)
      code=CORRECT_INPUT
      msg="입력과 대기 근거를 대조한다. 원본 리뷰와 다르면 기록을 보존하고 멈춘다. 늦은 답을 새 이벤트에 옮기지 않는다.";;
    NEED_DOCS:IMPL_DOCS_MISSING)
      code=PREPARE_DRAFT; when=after_reading_references
      msg="구현 작성 지침과 conventions를 확인하고 정본에서 구현 초안을 받는다."
      cmd="$(runner_command --contract-draft)";;
    NEED_DOCS:DESIGN_MISSING|NEED_DOCS:CONTRACT_DRAFT_INVALID|NEED_DOCS:CONTRACT_INVALID|NEED_DOCS:DECISION_JOURNAL_INVALID)
      code=EDIT_DOCUMENTS; when=after_edit
      msg="표시한 지침과 진단에 따라 해당 입력만 수정한 뒤 실행한다."
      cmd="$(runner_command)";;
    ENV_ERROR:*) code=FIX_ENVIRONMENT; msg="실행 환경 오류를 먼저 해소한다. 불명확한 호출을 재전송하지 않는다.";;
    *) ;;
  esac
  jq -nc --arg code "$code" --arg when "$when" --arg msg "$msg" --arg cmd "$cmd" \
    '{code:$code,when:$when,text:$msg,command:(if $cmd=="" then null else $cmd end)}'
}

runner_action_prepare() { # status reason
  local action binding
  action="$(runner_next_action "$@" 2>/dev/null)" && [ -n "$action" ] ||
    action='{"code":"REPORT_AND_STOP","when":"stop","text":"다음 행동을 확인할 수 없다. 진단을 보고하고 멈춘다.","command":null}'
  binding="$(runner_action_binding "$WORK_DIR" 2>/dev/null)" || binding=""
  FEATURE_NEXT_ACTION="$(jq -ce --arg cwd "$LAUNCH_ROOT" --arg binding "$binding" --arg parent "${FEATURE_CONTINUATION_PARENT:-}" \
    --arg gen "${FEATURE_CONTINUATION_GENERATION:-}" '. + {version:1,cwd:$cwd,binding:$binding} +
      (if $parent=="" then {} else {continuation:{request_id:$parent,generation:$gen}} end)' <<< "$action")" || FEATURE_NEXT_ACTION=null
}
