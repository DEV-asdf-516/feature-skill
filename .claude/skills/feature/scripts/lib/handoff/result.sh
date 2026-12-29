#!/usr/bin/env bash
# 러너 종료 결과를 한 번만 발행한다.

# 실행을 끝내는 모든 종료(env_error·stop_need_*·exit 42·DONE·사용자 수용·finalize·미승인 반영·재승인 거부·예기치 않은 종료)의 마지막 출력:
# [FEATURE-RESULT v1] 블록(scripts/native-envelope.sh result)과 같은 필드의 <WORK_DIR>/last-result.json. 한 실행에 한 번만 낸다.
# dispatch 블록은 exit 42 이고 요청이 PREPARED 일 때만 싣는다. 읽기 전용 모드·인자 오류는 부르지 않는다(--apply-unapproved --plan 은 블록만 내고 last-result.json 을 쓰지 않는다). 실패해도 종료 코드·상태는 바꾸지 않는다.
FEATURE_RESULT_PRINTED=""
# 사슬 복구 판정(DES-003). 복구 정지 직전에 호출자가 채우고, 결과 블록이 recovery 로 싣는다 — 비었으면 last-result.json 의 키는 종전 그대로다.
FEATURE_RESULT_RECOVERY=""
recovery_verdict_json() { # generation|'' unit|'' phase attempt verdict reason test_executed test_result|'' [evidence…]
  local head=("$@"); shift 8
  jq -nc --arg g "${head[0]}" --arg u "${head[1]}" --arg p "${head[2]}" --arg a "${head[3]}" --arg v "${head[4]}" --arg r "${head[5]}" --argjson e "${head[6]}" --arg t "${head[7]}" --arg now "$(date '+%FT%T%z')" '
    def nn: if . == "" then null else . end;
    {version:1, generation:($g|nn), unit:($u|nn), phase:$p, attempt:$a, verdict:$v, reason:$r, evidence:$ARGS.positional, test_executed:$e, test_result:($t|nn),
     next_action:({REUSE_ELIGIBLE:"continue", REVALIDATED_PASS:"continue", RERUN_REQUIRED:"rerun", RETRY_CHECK:"retry-check", REPLAN_REQUIRED:"replan", BLOCKED_UNSAFE:"resolve-unsafe"}[$v]),
     model_call_allowed:($v == "RERUN_REQUIRED"), recorded_at:$now}' --args "$@"
}
recovery_guard_publish() { # verdict reason [evidence…] — 세대를 검증하기 전이거나 한 unit 의 일이 아닌 정지: 결과에만 싣고 recovery/ 아래에는 아무것도 쓰지 않는다
  local active="$WORK_DIR/recovery/active.json" generation=""
  if [ -f "$active" ] && [ ! -L "$active" ]; then
    generation="$(jq -rs 'select(length == 1) | .[0] | objects | .approval_id | strings | select(test("^[0-9a-f]{64}$"))' "$active" 2>/dev/null)" || generation=""
  fi
  FEATURE_RESULT_RECOVERY="$(recovery_verdict_json "$generation" "" initial none "$1" "$2" false "" "${@:3}")" || FEATURE_RESULT_RECOVERY=""
}
feature_result_block() { # exit_code status reason detail
  [ -z "$FEATURE_RESULT_PRINTED" ] || return 0
  FEATURE_RESULT_PRINTED=1
  local req="" dispatch="" warn=false wt live json recovery
  if [ "$1" = 42 ] && declare -F native_request_file >/dev/null; then
    req="$(native_request_file 2>/dev/null)" || req=""
    if [ -n "$req" ] && [ "$(jq -r '.state' "$req" 2>/dev/null)" = PREPARED ]; then
      dispatch="$(bash "$SKILL_DIR/scripts/native-envelope.sh" dispatch "$req" 2>/dev/null)" || dispatch=""
      [ -z "$(jq -r '.agent_definition_written // empty' "$req" 2>/dev/null)" ] || warn=true
    fi
  fi
  # 선언하는 worktree 와 last-result.json 저장 위치는 같다. 피처 worktree 가 아직 있으면 그 worktree, finalize 정리로 사라졌으면 finalize 를 실행한 원본(archive 가 있는 곳).
  wt="${FEATURE_ROOT:-}"; [ -n "$wt" ] && [ -d "$wt/$WORK_DIR" ] || wt="$(pwd -P)"
  live="$wt/$WORK_DIR/live.log"; [ -f "$live" ] || live=""
  recovery="$(jq -cse 'select(length == 1) | .[0] | objects' <<< "${FEATURE_RESULT_RECOVERY:-}" 2>/dev/null)" || recovery=null
  case "$2" in NEED_USER|NEED_DOCS|ENV_ERROR) [ "$FEATURE_NEXT_ACTION" != null ] || runner_action_prepare "$2" "$3";; esac
  json="$(jq -n --argjson action "$FEATURE_NEXT_ACTION" --argjson recovery "$recovery" --argjson rc "$1" --arg s "${2:-}" --arg r "${3:-}" --arg d "${4:-}" --arg wt "$wt" --arg live "$live" --arg ref "$FEATURE_LAST_REFERENCE" \
      --arg disp "$dispatch" --argjson warn "$warn" --arg sid "${CLAUDE_CODE_SESSION_ID:-}" \
    '{version:1, finished_at:now, session_id:(if $sid=="" then null else $sid end), exit_code:$rc, status:$s, reason:(if $r=="" then null else $r end), detail:(if $d=="" then null else $d end), worktree:$wt,
      live_log:(if $live=="" then null else $live end), skill_reference:(if $ref=="" then [] else [$ref] end),
      dispatch:(if $disp=="" then null else $disp end), dispatch_warning:$warn}
      + (if $action == null then {} else {next_action:$action} end)
      + (if $recovery == null then {} else {recovery:$recovery} end)')" || return 0
  # 읽기 전용 계획(--apply-unapproved --plan)은 블록을 출력만 한다 — 영속 상태(last-result.json)를 바꾸지 않는다
  if [ -d "$wt/$WORK_DIR" ] && [ "${FEATURE_RESULT_NO_PERSIST:-0}" != 1 ]; then
    { printf '%s\n' "$json" > "$wt/$WORK_DIR/last-result.json.tmp" && mv "$wt/$WORK_DIR/last-result.json.tmp" "$wt/$WORK_DIR/last-result.json"; } 2>/dev/null || true
  fi
  printf '%s\n' "$json" | bash "$SKILL_DIR/scripts/native-envelope.sh" result /dev/stdin || true
}
