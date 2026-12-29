#!/usr/bin/env bash
# =============================================================
# feature-skill 전달 표현 렌더러 — 러너의 dispatch 안내, 자동 재개 결과 envelope, 러너 종료 결과 블록을 영속 기록에서 기계적으로 만든다 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/native-envelope.sh
# 로더(scripts/lib/bootstrap.sh)·config.sh 를 읽지 않는다 — 훅(feature_native_wake.sh·feature_continuation_notice.sh)도 그대로 부른다.
# 러너의 exit 42 dispatch 안내(native-agent-bridge.sh native_print_dispatch)와 NEXT_NATIVE envelope 은 같은 함수(dispatch_block)로 도구 인자·dispatch 한 줄을 만든다.
#
# 사용:
#   foreground <request.json> <session> <tool-id>   completed foreground handoff → generation + PostToolUse context, or empty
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
source "$SELF_DIR/lib/handoff/binding.sh"
NATIVE_REF="$(cd "$SELF_DIR/.." && pwd)/references/native-agent.md"

usage_error() { echo "[ENVELOPE] 사용법 오류: $1" >&2; exit 2; }

# One rendering for the foreground result and its asynchronous projection.
# Keep the full legacy detail on disk. Questions are quoted data, never shell arguments.
ACTION_LINES='
  def action_lines:
    .next_action as $a
    | if ($a.version == 1 and ($a.code|type)=="string") then
        "  [NEXT ACTION] \($a.code) — \($a.text)",
        (if $a.code=="WAIT_FOR_ANSWER" then empty else ($a.questions[]? | "  [QUESTION] " + tojson) end),
        (if $a.command and $a.cwd and $a.cwd!=.worktree then "  cwd: \($a.cwd | tojson)" else empty end),
        (if $a.command then "  [COMMAND \($a.when)] \($a.command)" else empty end)
      else empty end;
  def stop_detail:
    if ((.next_action.code == "ANSWER_ONCE" and (.next_action.questions|length)>0)
         or .next_action.code == "APPLY_RECORDED" or .next_action.code=="WAIT_FOR_ANSWER" or .next_action.code=="USER_PAUSED") then empty
    elif (.detail // "") != "" then "  detail: \(.detail)" else empty end;'

# A newer run can stop for the same reason. Bind the action to this specific resume.
resume_action() { # continuation, work directory, session
  local rec="$1" wd="$2" sid="$3" wt binding
  [ -n "$sid" ] && [ -f "$wd/last-result.json" ] && [ ! -L "$wd/last-result.json" ] &&
    [ -f "$wd/run-state.json" ] && [ ! -L "$wd/run-state.json" ] || return 1
  wt="$(cd "$wd/.." && pwd -P)" || return 1
  binding="$(runner_action_binding "$wd" 2>/dev/null)" && [ -n "$binding" ] || return 1
  jq -ers --arg sid "$sid" --arg wt "$wt" --arg binding "$binding" --slurpfile rec "$rec" --slurpfile state "$wd/run-state.json" "$ACTION_LINES"'
    select(length==1 and ($state|length)==1 and ($rec|length)==1)
    | .[0] as $r | $state[0] as $s | $rec[0] as $c
    | select($c.phase=="TERMINAL" and $c.owner.session_id==$sid and $r.session_id==$sid and $r.worktree==$wt
        and ($c.request_id|length)>0 and ($c.generation|length)>0
        and (if $c.outcome.code=="RUNNER_ERROR" then $r.status=="ENV_ERROR" else $c.outcome.code==$r.status end)
        and $r.next_action.continuation=={request_id:$c.request_id,generation:$c.generation}
        and $r.exit_code==$c.resume.runner_rc and $r.status==$c.resume.run_status and $r.reason==$c.resume.run_reason
        and $r.status==$s.status and $r.reason==$s.reason and $r.detail==$s.detail
        and $r.next_action.version==1 and $r.next_action==$s.next_action and $r.next_action.binding==$binding)
    | $r | "  run-state: \(.status) (\(.reason // "-"))", stop_detail, action_lines, .skill_reference[]?' \
    "$wd/last-result.json" 2>/dev/null
}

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

# Clean DONE only. No approval decision is made here. Nonempty diagnoses,
# stale reports and malformed records require the original reporting path.
done_summary() {
  local wd="$1" summary
  [ "${FEATURE_TOOL_OUTPUT_COMPACT:-1}" != 0 ] && [ -s "$wd/approved.fingerprint" ] &&
    [ -s "$wd/post-run-report.json" ] && [ ! -L "$wd/post-run-report.json" ] || return 0
  summary="$(jq -cse --rawfile approval "$wd/approved.fingerprint" --slurpfile state "$wd/run-state.json" '
    select(length==1 and ($state|length)==1 and $state[0].status=="DONE") | .[0]
    | select(.status=="DONE" and .outcome.review_status=="APPROVED" and .outcome.verification_status=="PASS"
       and (.source_fingerprint|test("^[0-9a-f]{64}$")) and .source_fingerprint==($approval|rtrimstr("\n"))
       and .record_integrity.complete==true and .failure_analysis==[] and .rule_candidates==[]
       and .cost_summary.totals_are_lower_bound==false and .verification_summary.feature.final_verify.observed==true)
    | {status, failure_analysis, rule_candidates,
       checks:(.verification_summary | del(.unit.unit_check.by_unit, .unit.targeted_test.by_unit, .baseline.commands)),
       child:(.cost_summary | {observed, invocations_by_role:(.by_role|map_values(.invocations)),
          worker_fix_turns:.worker_fix_turns.total.invocations, reviewer_reinvocations:.reviewer.re_invocations}),
       parent:(.cost_summary.main_orchestrator | {status, attributed:(.attributed |
          {requests, total_estimated_cost_usd, cost_unknown_requests_including_auxiliary})})}
  ' "$wd/post-run-report.json" 2>/dev/null)" || return 0
  [ "${#summary}" -le 4096 ] || return 0
  printf '  [DONE SUMMARY] %s\n' "$summary"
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
        echo "  다음 행동: 아래 dispatch 를 지금 정확히 한 번 보낸다(러너 재실행 불필요). 자동 재개 알림을 기다린다. 정상 대기 중에는 반복 조회하지 않는다."
        dispatch_block "$nreq"
      else
        echo "  [NEXT ACTION] PRESERVE_EVIDENCE — dispatch 하지 않는다(관측: request ${nrid:-없음} state ${nstate:-없음}, pending ${pend:-없음}, owner session ${owner:--}, 이 세션 ${sid:--}, agent 정의 경고 ${warn:-없음}). 요청을 다시 보내거나 러너를 반복 실행하지 않는다. 상세 진단: $NATIVE_REF"
      fi;;
    NEED_USER|NEED_DOCS|RUNNER_ERROR|RUNNER_EXIT_0)
      if [ "$code" != RUNNER_EXIT_0 ] && resume_action "$rec" "$wd" "$sid"; then
        [ "$code" != RUNNER_ERROR ] || diag_tail "$log"
        echo "  기록: $rec / 러너 로그: ${log:--}"
        return 0
      fi
      if [ "$code" != RUNNER_EXIT_0 ] && jq -e 'has("next_action")' "$wd/run-state.json" >/dev/null 2>&1; then
        echo "  [NEXT ACTION] REPORT_AND_STOP — 세션·재개 세대 또는 마지막 결과가 일치하지 않는다. 질문이나 명령을 이전 실행에서 가져오지 않는다."
        echo "  기록: $rec / 러너 로그: ${log:--}"
        return 0
      fi
      jq -r '"  run-state: \(.status // "?") (\(.reason // "-"))", "  detail: \(.detail // "")"' "$wd/run-state.json" 2>/dev/null || echo "  run-state: 읽을 수 없다($wd/run-state.json)"
      reference_lines "$log"
      case "$code" in
        NEED_USER|NEED_DOCS) echo "  [NEXT ACTION] REPORT_AND_STOP — 이 재개와 일치하는 행동을 확인하지 못했다. 이전 명령·질문을 반복하지 않고 진단을 확인한다.";;
        RUNNER_ERROR)
          echo "  [NEXT ACTION] FIX_ENVIRONMENT — 오류를 먼저 해소한다. 불명확한 호출을 재전송하지 않는다."
          diag_tail "$log";;
        RUNNER_EXIT_0)
          if jq -e '.status=="DONE"' "$wd/run-state.json" >/dev/null 2>&1; then
            if [ -n "$sid" ] && [ "$(jq -r '.owner.session_id // ""' "$rec")" = "$sid" ]; then done_summary "$wd"; fi
            echo "  다음 행동: 결과를 사용자에게 보고하고 finalize 여부를 묻는다 — finalize·커밋은 하지 않았다(사용자 승인 뒤에만)."
          else
            echo "  [NEXT ACTION] REPORT_AND_STOP — DONE을 확인하지 못했다. 현재 상태를 보고하고 finalize·커밋하지 않는다."
          fi;;
      esac;;
    *)
      if [ "$(jq -r '.resume != null' "$rec")" = true ]; then
        jq -r '"  run-state: \(.status // "?") (\(.reason // "-"))", "  detail: \(.detail // "")"' "$wd/run-state.json" 2>/dev/null || echo "  run-state: 읽을 수 없다($wd/run-state.json)"
        reference_lines "$log"
      fi
      case "$code" in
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

# A foreground Agent returns after SubagentStop. For a quick transition,
# attach the next verified instruction to that tool result. No state change
# or dispatch here. The asynchronous wake still owns delivery on failure.
cmd_foreground() {
  local req="$1" sid="$2" tu="$3" dir rid rec gen next text result
  [ -n "$sid" ] && [ -n "$tu" ] && [ -f "$req" ] || return 0
  dir="${req%/requests/*}"; rid="${req##*/}"; rid="${rid%.json}"
  [[ "$rid" =~ ^native-[a-zA-Z0-9-]+$ ]] || return 0
  rec="$dir/continuation/$rid.json"
  [ -f "$rec" ] && [ ! -L "$rec" ] && [ ! -L "$req" ] || return 0
  gen="$(jq -er --arg sid "$sid" --arg req "$req" --arg tu "$tu" --arg dir "$dir" --arg rid "$rid" --slurpfile r "$req" '
    select(.request_path==$req and .request_id==$rid and .native_dir==$dir and .owner.session_id==$sid and
      ($r|length)==1 and $r[0].request_id==$rid and $r[0].request_path==$req and
      $r[0].owner_session_id==$sid and $r[0].post_tool.tool_use_id==$tu and
      $r[0].post_tool.late==true and $r[0].post_tool.status=="completed" and
      ($r[0].role=="WORKER" or $r[0].role=="FIXER" or ($r[0].label|startswith("impl-validator-"))))
    | .generation' "$rec")" || return 0
  [[ "$gen" =~ ^[a-zA-Z0-9-]+$ ]] || return 0
  local deadline=$((SECONDS + 16))
  while [ -d "${rec%.json}.supervisor.lock" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.15; done
  next="$(jq -er --arg gen "$gen" 'select(.phase=="TERMINAL" and .generation==$gen and .outcome.code=="NEXT_NATIVE")
    | .resume.next_request_id' "$rec")" || return 0
  [[ "$next" =~ ^native-[a-zA-Z0-9-]+$ ]] || return 0
  text="$(cmd_render "$rec" --session "$sid")" || return 0
  grep -Fqx -- "    FEATURE-NATIVE-DISPATCH $dir/requests/$next.json" <<< "$text" || return 0
  result="$(jq -cn --arg text "$text" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$text}}')" || return 0
  jq -e --arg gen "$gen" --arg next "$next" --arg sid "$sid" --arg file "$dir/requests/$next.json" \
    --slurpfile p "$dir/pending.json" --slurpfile n "$dir/requests/$next.json" '
    .phase=="TERMINAL" and .generation==$gen and .owner.session_id==$sid and
    .outcome.code=="NEXT_NATIVE" and .resume.next_request_id==$next and
    ($p|length)==1 and $p[0].request_id==$next and $p[0].request_path==$file and
    ($n|length)==1 and $n[0].request_id==$next and $n[0].state=="PREPARED" and
    $n[0].owner_session_id==$sid and $n[0].request_path==$file and
    $n[0].dispatch_line==("FEATURE-NATIVE-DISPATCH "+$file)' "$rec" >/dev/null || return 0
  printf '%s\t%s\n' "$gen" "$result"
}

cmd_result() {
  local f="${1:-}"
  [ -f "$f" ] || [ -p "$f" ] || [ -c "$f" ] || { echo "[ENVELOPE] 결과 파일을 읽을 수 없다: $f" >&2; return 1; }
  jq -r "$ACTION_LINES"'"[FEATURE-RESULT v1] exit=\(.exit_code) status=\(.status // "-") reason=\(if (.reason // "") == "" then "-" else .reason end)",
         "  worktree: \(.worktree // "-")",
         stop_detail, action_lines,
         (.recovery // empty | "  recovery: verdict=\(.verdict) reason=\(.reason) unit=\(.unit) phase=\(.phase) test_executed=\(.test_executed) next=\(.next_action) model_call=\(.model_call_allowed)"),
         (.skill_reference // [] | .[] | "  " + .),
         (if .dispatch != null then "  dispatch:", .dispatch else empty end),
         (if .dispatch_warning == true then "  [주의] 이 요청은 agent 정의 경고가 있다 — 보내기 전에 위 [NATIVE_AGENT_REQUIRED] 안내의 [주의] 를 따른다." else empty end),
         "  live.log: \(.live_log // "-")",
         "[/FEATURE-RESULT v1]"' "$f"
}

case "${1:-}" in
  dispatch) [ -f "${2:-}" ] || usage_error "dispatch <request.json>"; dispatch_block "$2";;
  foreground) [ "$#" = 4 ] || exit 2; shift; cmd_foreground "$@";;
  render) shift; cmd_render "$@";;
  result) cmd_result "${2:-}";;
  *) usage_error "dispatch <request.json> | render <continuation.json> [--session <sid>] [--kind SUPERVISOR_LOST|WAKE_TIMEOUT] | result <result.json>";;
esac
