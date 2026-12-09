#!/usr/bin/env bash
# =============================================================
# feature-skill native 자동 재개 결과 전달 훅 — PostToolUse(Agent|SendMessage), async + asyncRewake 로 등록한다(.claude/settings.json).
# feature 요청의 dispatch 가 실행된 직후 백그라운드로 시작해, 그 요청의 자동 재개 감시자(scripts/native-continuation.sh)가 결과를 확정하면
# exit 2 로 끝난다 — Claude Code 는 stderr 를 메인 세션에 전달하고 유휴 세션도 깨운다. 그 밖의 도구 호출·일반 Agent 에는 즉시 exit 0(무출력).
# 이 훅은 전달만 한다: 러너를 실행하지 않고, 요청·감시 기록을 바꾸지 않으며, 모델을 부르지 않는다.
# 전달 시도는 감시 기록과 분리된 <id>.wake.json 에만 남긴다({generation, kind, attempted_at, delivered:"unconfirmed"}) — 감시자가 쓰는 기록을 덮어쓰지 않는다.
# exit 2 는 전달 시도일 뿐 확인이 아니다 — 다음 입력·세션 시작 때 feature_continuation_notice.sh 가 확인되지 않은 결과를 한 번 더 보여 준다.
# 시간 상한: FEATURE_WAKE_MAX_SEC(기본 4000 — settings.json 의 timeout 보다 짧아야 한다), 확인 주기 FEATURE_WAKE_POLL_SEC(기본 2),
# 감시자 상실 판정: heartbeat 가 FEATURE_WAKE_STALE_SEC(기본 30)초 넘게 멈췄고 감시자 프로세스가 없을 때.
# 전달 표현: FEATURE_DELIVERY_MODE=envelope(기본)이면 결과·감시자 상실·대기 상한을 스킬의 scripts/native-envelope.sh render 가 만든 envelope 으로 낸다
#   (NEXT_NATIVE 는 dispatch 행동 하나만 — 러너 로그 꼬리 없음). legacy 이거나 렌더러가 없거나 실패하면 종전 문구(러너 출력 끝 40줄 포함)를 낸다.
# =============================================================
set -u
command -v jq >/dev/null 2>&1 || exit 0
payload="$(cat)"
REQUEST_PATH_RE='^/.*/native-agent/requests/native-[A-Za-z0-9-]+\.json$'
tool="$(printf '%s' "$payload" | jq -r '.tool_name // ""' 2>/dev/null)" || exit 0
case "$tool" in Agent|SendMessage) ;; *) exit 0;; esac
line="$(printf '%s' "$payload" | jq -r '(.tool_input.prompt // .tool_input.message // .tool_input.content // "") | if type=="string" then split("\n")[0] else "" end' 2>/dev/null)"
case "$line" in
  "FEATURE-NATIVE-REQUEST "*) req="${line#FEATURE-NATIVE-REQUEST }";;
  "FEATURE-NATIVE-DISPATCH "*) req="${line#FEATURE-NATIVE-DISPATCH }";;
  *) exit 0;;
esac
[[ "$req" =~ $REQUEST_PATH_RE ]] && [ -f "$req" ] || exit 0
# 다른 메인 세션의 요청은 이 세션을 깨우지 않는다
owner="$(jq -r '.owner_session_id // ""' "$req" 2>/dev/null)"
sid="$(printf '%s' "$payload" | jq -r '.session_id // ""')"
[ -z "$owner" ] || [ "$owner" = "$sid" ] || exit 0
rid="$(jq -r '.request_id // ""' "$req" 2>/dev/null)"
rec="$(dirname "$(dirname "$req")")/continuation/$rid.json"
say() { printf '%s\n' "$*" >&2; }
if [ ! -f "$rec" ]; then
  say "[FEATURE-CONTINUATION] request $rid — 자동 재개 감시 기록이 없다($rec). 이 요청은 자동 재개되지 않는다: Agent 가 끝나면 같은 feature-run 명령을 재실행한다."
  exit 2
fi
POLL="${FEATURE_WAKE_POLL_SEC:-2}"; MAX="${FEATURE_WAKE_MAX_SEC:-4000}"
start="$(date +%s)"
wake_file="${rec%.json}.wake.json"
envelope="$(dirname "$(jq -r '.runner // ""' "$rec" 2>/dev/null)")/native-envelope.sh"
# envelope 모드에서 렌더링에 성공하면 그 출력을 stderr 로 내고 exit 2 — 실패하면 1 을 돌려 호출부가 종전 문구를 낸다
envelope_say() { # [--kind K]
  local out
  [ "${FEATURE_DELIVERY_MODE:-envelope}" != legacy ] && [ -f "$envelope" ] || return 1
  out="$(bash "$envelope" render "$rec" --session "$sid" "$@" 2>/dev/null)" && [ -n "$out" ] || return 1
  printf '%s\n' "$out" >&2
  exit 2
}
mark() {
  jq -n --arg now "$(date '+%FT%T%z')" --arg c "$1" --arg g "$(jq -r '.generation // ""' "$rec" 2>/dev/null)" \
    '{generation:$g, kind:$c, attempted_at:$now, delivered:"unconfirmed"}' > "$wake_file.$$" 2>/dev/null && mv "$wake_file.$$" "$wake_file" 2>/dev/null
  rm -f "$wake_file.$$" 2>/dev/null; return 0
}
while :; do
  phase="$(jq -r '.phase // ""' "$rec" 2>/dev/null)"
  case "$phase" in
    TERMINAL|STOPPED)
      mark "$phase"
      envelope_say
      jq -r '"[FEATURE-CONTINUATION] request \(.request_id) → \(.phase) \(.outcome.code // "?"): \(.outcome.detail // "")"
        + (if .resume != null then "\n  재개 러너: exit \(.resume.runner_rc // "?") / run-state \(.resume.run_status // "?") \(.resume.run_reason // "")" else "" end)
        + (if .outcome.code == "NEXT_NATIVE" then "\n  다음 행동: 아래 러너 출력의 [NATIVE_AGENT_REQUIRED] 안내대로 dispatch 한 줄을 정확히 한 번 보낸다(러너 재실행 불필요)."
           elif (.outcome.code // "") | test("^(NEED_USER|NEED_DOCS|RUNNER_EXIT_0|RUNNER_ERROR)$") then "\n  다음 행동: 아래 러너 출력의 종료 상태와 [SKILL REFERENCE] 를 따른다."
           else "\n  다음 행동: 자동 재개가 멈췄다 — 위 사유를 사용자에게 보고한다. 요청·결과는 보존돼 있고 재전송·원복하지 않는다." end)
        + "\n  기록: \(input_filename)"' "$rec" >&2
      log="$(jq -r '.resume.runner_log // ""' "$rec")"
      if [ -n "$log" ] && [ -f "$log" ]; then say "----- 재개 러너 출력(끝 40줄): $log -----"; tail -40 "$log" >&2; fi
      exit 2;;
    WAIT_NATIVE|RESUMING|STARTING)
      hb="$(jq -r '.supervisor.heartbeat_epoch // 0' "$rec" 2>/dev/null)"; spid="$(jq -r '.supervisor.pid // ""' "$rec")"
      case "$hb" in ''|*[!0-9]*) hb=0;; esac
      if [ $(( $(date +%s) - hb )) -gt "${FEATURE_WAKE_STALE_SEC:-30}" ] && { [ -z "$spid" ] || ! kill -0 "$spid" 2>/dev/null; }; then
        mark SUPERVISOR_LOST
        envelope_say --kind SUPERVISOR_LOST
        say "[FEATURE-CONTINUATION] request $rid — 자동 재개 감시자(pid ${spid:-?})가 heartbeat 없이 사라졌다(phase $phase). 요청 state: $(jq -r '.state' "$req"). 자동 재개되지 않는다 — 사용자에게 보고하고, 결과가 준비됐으면(RESULT_READY) 같은 feature-run 명령을 실행한다. 기록: $rec"
        exit 2
      fi;;
    *) mark UNREADABLE; say "[FEATURE-CONTINUATION] request $rid — 감시 기록을 읽을 수 없다($rec, phase '${phase}')."; exit 2;;
  esac
  if [ $(( $(date +%s) - start )) -ge "$MAX" ]; then
    mark WAKE_TIMEOUT
    envelope_say --kind WAKE_TIMEOUT
    say "[FEATURE-CONTINUATION] request $rid — ${MAX}s 동안 자동 재개가 끝나지 않았다(phase $phase, 요청 state $(jq -r '.state' "$req")). 감시는 계속된다 — 결과는 다음 입력 때 알린다. 기록: $rec"
    exit 2
  fi
  sleep "$POLL"
done
