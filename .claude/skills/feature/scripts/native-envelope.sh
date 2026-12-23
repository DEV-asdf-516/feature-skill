#!/usr/bin/env bash
# =============================================================
# feature-skill 전달 표현 렌더러 — 러너의 dispatch 안내, 자동 재개 결과 envelope, 러너 종료 결과 블록을 영속 기록에서 기계적으로 만든다 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/native-envelope.sh
# 로더(scripts/lib/bootstrap.sh)·config.sh 를 읽지 않는다 — 훅(feature_native_wake.sh·feature_continuation_notice.sh)도 그대로 부른다.
# 러너의 exit 42 dispatch 안내(native-agent-bridge.sh native_print_dispatch)와 NEXT_NATIVE envelope 은 같은 함수(dispatch_block)로 도구 인자·dispatch 한 줄을 만든다.
#
# 사용:
#   dispatch <request.json>                                              PREPARED 요청의 도구·인자·dispatch 한 줄·금지 줄
#   render <continuation.json> [--session <sid>] [--kind SUPERVISOR_LOST|WAKE_TIMEOUT]   자동 재개 결과 envelope
#          [--wait-command <명령>] [--note <한 줄>]                      WAKE_TIMEOUT 의 후속 대기 명령과 마감 근거
#   result <result.json>                                                 러너 종료 결과 블록([FEATURE-RESULT v1])
# 종료 코드: 0 출력함 / 1 입력을 읽지 못함 / 2 사용법 오류. 기록을 쓰지 않는다.
# 진단 꼬리 줄 수: FEATURE_ENVELOPE_DIAG_LINES(기본 40) — 오류·중단 결과에만 붙인다.
# =============================================================
set -u
command -v jq >/dev/null 2>&1 || { echo "[ENVELOPE] jq 없음" >&2; exit 1; }
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NATIVE_REF="$(cd "$SELF_DIR/.." && pwd)/references/native-agent.md"

usage_error() { echo "[ENVELOPE] 사용법 오류: $1" >&2; exit 2; }

dispatch_block() { # request.json
  jq -r '(if .session_intent=="NEW"
          then "  메인 Claude Code 가 할 일: Agent 도구를 정확히 한 번 호출한다 — subagent_type: \(.agent_definition), description: \"feature \(.role|ascii_downcase) \(.request_id)\", prompt 는 아래 한 줄 그대로.\n"
          else "  메인 Claude Code 가 할 일: SendMessage 도구를 정확히 한 번 호출한다 — to: \(.resume_agent_id) (이미 이 피처에 결속된 \(.agent_definition) Agent 의 재개), message 는 아래 한 줄 그대로.\n" end)
         + "    \(.dispatch_line)\n"
         + "  금지: model 인자·isolation 지정, 한 줄의 수정·요약, 다른 Agent 로의 대체, 같은 요청의 두 번째 호출. 프롬프트 본문은 PreToolUse 훅이 \(.prompt_path) 에서 넣는다."' "$1"
}

# 러너 로그의 마지막 실행 구간에서 [SKILL REFERENCE] 줄(같은 줄의 [CONVENTIONS] 포함)을 그대로 꺼낸다 — 로그는 재개 시도마다 이어 쓴다
reference_lines() { # runner-log
  [ -f "$1" ] || return 0
  awk '/^===== resume attempt / { n = 0; delete keep; next } /^\[SKILL REFERENCE\]/ { keep[++n] = $0 } END { for (i = 1; i <= n; i++) print keep[i] }' "$1"
}

diag_tail() { # runner-log
  local n="${FEATURE_ENVELOPE_DIAG_LINES:-40}"
  case "$n" in ''|*[!0-9]*) n=40;; esac
  [ -n "$1" ] && [ -f "$1" ] || return 0
  echo "  ----- 진단: 러너 출력 끝 ${n}줄 ($1) -----"
  tail -n "$n" "$1"
}

cmd_render() {
  local rec="" sid="" kind="" wait_cmd="" note=""
  rec="${1:-}"; shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --session) sid="${2:-}"; shift;;
      --kind) kind="${2:-}"; shift;;
      --wait-command) wait_cmd="${2:-}"; shift;;
      --note) note="${2:-}"; shift;;
      *) usage_error "render: 알 수 없는 인자 '$1'";;
    esac
    shift
  done
  case "$kind" in ''|SUPERVISOR_LOST|WAKE_TIMEOUT) ;; *) usage_error "render: --kind 는 SUPERVISOR_LOST 또는 WAKE_TIMEOUT: '$kind'";; esac
  [ -f "$rec" ] && jq -e 'type == "object" and (.request_id | type) == "string"' "$rec" >/dev/null 2>&1 || { echo "[ENVELOPE] 감시 기록을 읽을 수 없다: $rec" >&2; return 1; }
  local rid gen phase code ndir wd wt feature log req req_state
  rid="$(jq -r '.request_id' "$rec")"; gen="$(jq -r '.generation // "-"' "$rec")"; phase="$(jq -r '.phase // "?"' "$rec")"
  code="${kind:-$(jq -r '.outcome.code // "?"' "$rec")}"
  ndir="$(jq -r '.native_dir // empty' "$rec")"; [ -n "$ndir" ] || ndir="$(dirname "$(dirname "$(jq -r '.request_path // empty' "$rec")")")"
  wd="$(dirname "$ndir")"; wt="$(dirname "$wd")"
  feature="$(jq -r '.feature // empty' "$rec")"
  [ -n "$feature" ] || feature="$(jq -r '.feature // empty' "$wd/feature.json" 2>/dev/null)"
  [ -n "$feature" ] || feature=-
  log="$(jq -r '.resume.runner_log // empty' "$rec")"
  req="$(jq -r '.request_path // empty' "$rec")"; req_state="$(jq -r '.state // "?"' "$req" 2>/dev/null)"; [ -n "$req_state" ] || req_state="?"

  echo "[FEATURE-ENVELOPE v1] id=$rid:$gen:$code feature=$feature worktree=$wt"
  if [ -n "$kind" ]; then
    jq -r --arg k "$kind" --arg rs "$req_state" '"  request \(.request_id) → \($k): 관측 phase \(.phase // "?"), 요청 state \($rs), 감시자 pid \(.supervisor.pid // "?"), 마지막 heartbeat \(.supervisor.heartbeat_at // "?")"' "$rec"
  else
    jq -r '"  request \(.request_id) → \(.phase // "?") \(.outcome.code // "?"): \(.outcome.detail // "")"' "$rec"
  fi
  jq -r 'if .resume != null then "  재개 러너: exit \(.resume.runner_rc // "?") / run-state \(.resume.run_status // "?") \(.resume.run_reason // "")" else empty end' "$rec"

  case "$code" in
    NEXT_NATIVE)
      local nrid nreq nstate pend owner warn ngen
      nrid="$(jq -r '.resume.next_request_id // empty' "$rec")"; nreq="$ndir/requests/$nrid.json"
      nstate="$(jq -r '.state // empty' "$nreq" 2>/dev/null)"; pend="$(jq -r '.request_id // empty' "$ndir/pending.json" 2>/dev/null)"
      owner="$(jq -r '.owner_session_id // empty' "$nreq" 2>/dev/null)"; warn="$(jq -r '.agent_definition_written // empty' "$nreq" 2>/dev/null)"
      ngen="$(jq -r '.generation // empty' "$ndir/continuation/$nrid.json" 2>/dev/null)"
      if [ -n "$nrid" ] && [ "$nstate" = PREPARED ] && [ "$pend" = "$nrid" ] && { [ -z "$owner" ] || [ "$owner" = "$sid" ]; } && [ -z "$warn" ]; then
        jq -r --arg g "${ngen:--}" '"  다음 요청: \(.request_id) state \(.state) — role \(.role) / model \(.model) / effort \(.effort) / intent \(.session_intent) / owner session \(.owner_session_id // "-") / 감시 세대 \($g)"' "$nreq"
        echo "  다음 행동: 아래 dispatch 를 지금 정확히 한 번 보낸다(러너 재실행 불필요). 형식·결속은 PreToolUse 훅이 검사한다."
        dispatch_block "$nreq"
      else
        echo "  다음 행동: dispatch 하지 않는다 — 다음 요청을 바로 보낼 수 있는 상태가 아니다(관측: request ${nrid:-없음} state ${nstate:-없음}, pending ${pend:-없음}, owner session ${owner:--}, 이 세션 ${sid:--}, agent 정의 경고 ${warn:-없음}). 이미 dispatch 된 요청은 다시 보내지 않는다. 같은 feature-run 명령을 재실행해 러너 출력을 따르고, 절차는 $NATIVE_REF 를 읽는다."
      fi;;
    NEED_USER|NEED_DOCS|RUNNER_EXIT_0)
      jq -r '"  run-state: \(.status // "?") (\(.reason // "-"))", "  detail: \(.detail // "")"' "$wd/run-state.json" 2>/dev/null || echo "  run-state: 읽을 수 없다($wd/run-state.json)"
      reference_lines "$log"
      case "$code" in
        NEED_USER) echo "  다음 행동: [SKILL REFERENCE] 문서를 읽고, 위 detail 의 질문·선택지를 사용자에게 그대로 전한 뒤 답을 기록하고 같은 feature-run 명령을 재실행한다.";;
        NEED_DOCS) echo "  다음 행동: [SKILL REFERENCE] 문서와 [CONVENTIONS] 파일을 읽은 뒤 문서를 쓰고 같은 feature-run 명령을 재실행한다.";;
        RUNNER_EXIT_0) echo "  다음 행동: 결과를 사용자에게 보고하고 finalize 여부를 묻는다 — finalize·커밋은 하지 않았다(사용자 승인 뒤에만).";;
      esac;;
    *)
      if [ "$(jq -r '.resume != null' "$rec")" = true ]; then
        jq -r '"  run-state: \(.status // "?") (\(.reason // "-"))", "  detail: \(.detail // "")"' "$wd/run-state.json" 2>/dev/null || echo "  run-state: 읽을 수 없다($wd/run-state.json)"
        reference_lines "$log"
      fi
      case "$code" in
        RUNNER_ERROR) echo "  다음 행동: 러너의 종료 상태와 [SKILL REFERENCE] 를 따른다(아래 진단).";;
        SUPERVISOR_LOST) echo "  다음 행동: 자동 재개 감시자가 사라졌다 — 자동 재개되지 않는다. 사용자에게 보고하고, 결과가 준비됐으면(RESULT_READY) 같은 feature-run 명령을 실행한다.";;
        WAKE_TIMEOUT)
          [ -z "$note" ] || echo "  $note"
          echo "  워커 실패가 아니다 — 감시는 계속된다(감시자·재개 러너 실행 중, generation $gen). 종료·재전송·재dispatch·러너 재실행을 하지 않는다."
          if [ -n "$wait_cmd" ]; then
            echo "  다음 행동: 아래 명령을 Bash 도구로 run_in_background: true 로 한 번 실행한다(결과를 기다리기만 한다). 완료 알림이 오면 알림이 가리키는 출력 파일을 읽고 그 안내를 따른다. 실행하지 않으면 유휴 중에는 알림이 없고 다음 입력 때 알린다."
            echo "    $wait_cmd"
          else echo "  다음 행동: 사용자에게 보고한다 — 유휴 중에는 알림이 없고 결과는 다음 입력 때 알린다."; fi;;
        *) echo "  다음 행동: 자동 재개가 멈췄다 — 위 사유를 사용자에게 보고한다. 요청·결과는 보존돼 있고 재전송·원복하지 않는다.";;
      esac
      diag_tail "$log";;
  esac
  echo "  기록: $rec / 러너 로그: ${log:--}"
}

cmd_result() {
  local f="${1:-}"
  [ -f "$f" ] || [ -p "$f" ] || [ -c "$f" ] || { echo "[ENVELOPE] 결과 파일을 읽을 수 없다: $f" >&2; return 1; }
  jq -r '"[FEATURE-RESULT v1] exit=\(.exit_code) status=\(.status // "-") reason=\(if (.reason // "") == "" then "-" else .reason end)",
         "  worktree: \(.worktree // "-")",
         (if (.detail // "") != "" then "  detail: \(.detail)" else empty end),
         (.recovery // empty | "  recovery: verdict=\(.verdict) reason=\(.reason) unit=\(.unit) phase=\(.phase) test_executed=\(.test_executed) next=\(.next_action) model_call=\(.model_call_allowed)"),
         (.skill_reference // [] | .[] | "  " + .),
         (if .dispatch != null then "  dispatch:", .dispatch else empty end),
         (if .dispatch_warning == true then "  [주의] 이 요청은 agent 정의 경고가 있다 — 보내기 전에 위 [NATIVE_AGENT_REQUIRED] 안내의 [주의] 를 따른다." else empty end),
         "  live.log: \(.live_log // "-")",
         "[/FEATURE-RESULT v1]"' "$f"
}

case "${1:-}" in
  dispatch) [ -f "${2:-}" ] || usage_error "dispatch <request.json>"; dispatch_block "$2";;
  render) shift; cmd_render "$@";;
  result) cmd_result "${2:-}";;
  *) usage_error "dispatch <request.json> | render <continuation.json> [--session <sid>] [--kind SUPERVISOR_LOST|WAKE_TIMEOUT] | result <result.json>";;
esac
