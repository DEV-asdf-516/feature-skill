#!/usr/bin/env bash
# =============================================================
# feature-skill native 자동 재개 결과 전달 훅 — PostToolUse(Agent|SendMessage), async + asyncRewake 로 등록한다(.claude/settings.json).
# feature 요청의 dispatch 가 실행된 직후 백그라운드로 시작해, 그 요청의 자동 재개 감시자(scripts/native-continuation.sh)가 결과를 확정하면
# exit 2 로 끝난다 — Claude Code 는 stderr 를 메인 세션에 전달하고 유휴 세션도 깨운다. 그 밖의 도구 호출·일반 Agent 에는 즉시 exit 0(무출력).
# 이 훅은 전달만 한다: 러너를 실행하지 않고, 요청·감시 기록을 바꾸지 않으며, 모델을 부르지 않는다.
# 전달 시도는 감시 기록과 분리된 <id>.wake.json 에만 남긴다({generation, kind, attempted_at, delivered:"unconfirmed"}) — 감시자가 쓰는 기록을 덮어쓰지 않는다.
# exit 2 는 전달 시도일 뿐 확인이 아니다 — 다음 입력·세션 시작 때 feature_continuation_notice.sh 가 확인되지 않은 결과를 한 번 더 보여 준다.
# 대기 마감: 감시 기록의 limits.wake_deadline_epoch(scripts/native-wake-budget.sh — 러너의 환경 변수를 물려받지 않는다)와 이 훅 프로세스의 수명 상한 중 이른 쪽.
#   외부 timeout 에 걸리면 Claude Code 가 이 훅을 무출력으로 끝낸다 — 그 전에 스스로 끝내고 WAKE_TIMEOUT 과 후속 대기 명령을 전달한다. 예산을 읽을 수 없으면 기본값으로 기다리지 않고 바로 알린다.
#   이전 버전 기록(version 1)은 그 버전의 계약대로 훅 시작 뒤 4000s. FEATURE_WAKE_MAX_SEC(0 이상의 정수, 훅 시작 기준)는 마감을 앞당기기만 한다.
#   대기 중 같은 요청의 세대가 바뀌면 새 세대의 예산으로 마감을 다시 정한다. 단 수명 상한은 늘리지 않는다.
# 수명 상한(뜰 때 한 번 확정): 외부 timeout 은 이 프로세스가 뜰 때 정해지고 훅 입력에는 없다. 그래서 ① 처음 읽은 세대의 예산(dispatch 전에 외부 timeout ≥ 예산 + 안전 여유를 확인했다)과
#   ② 지금 설정 파일의 timeout − 안전 여유 중 짧은 쪽을 쓴다. 기록에 적힌 timeout 은 감시를 시작한 때의 값이라 길이로 쓰지 않고, ①의 확인을 거쳤는지(값이 있는지)만 본다. ①·② 중 하나라도 알 수 없으면 4000s 를 넘기지 않는다. 확인 주기 FEATURE_WAKE_POLL_SEC(기본 2, 0 초과 5 이하).
# 후속 대기: feature_native_wake.sh --wait <감시 기록> <generation>(공용 런타임은 feature-skill wait <감시 기록> <generation>) — 메인 세션이 Bash run_in_background 로 띄운다(훅이 끝난 뒤에도 유휴 세션에 알리는 경로). 결과·감시자 상실까지 기다렸다가
#   같은 내용을 stdout 으로 내고 exit 0. 훅 timeout 이 걸리지 않으므로 마감은 없다(감시자가 살아 있는 동안만 기다린다). 러너·워커·dispatch 를 실행하지 않는다.
#   <id>.waiter.lock 으로 요청마다 하나만 기다린다 — 살아 있는 깨우기 훅이나 다른 후속 대기가 있으면 등록하지 않고, 죽은 표식을 동시에 넘겨받아 겹쳤으면 표식을 잃은 쪽이 물러난다.
# 감시자 상실 판정: heartbeat 가 FEATURE_WAKE_STALE_SEC(기본 30)초 넘게 멈췄고 감시자 프로세스(pid·시작 시각)가 없을 때.
# 전달 표현: FEATURE_DELIVERY_MODE=envelope(기본)이면 결과·감시자 상실·대기 상한을 스킬의 scripts/native-envelope.sh render 가 만든 envelope 으로 낸다
#   (NEXT_NATIVE 는 dispatch 행동 하나만 — 러너 로그 꼬리 없음). legacy 이거나 렌더러가 없거나 실패하면 종전 문구(러너 출력 끝 40줄 포함)를 낸다.
# =============================================================
set -u
WAKE_HOOK_CONTRACT=2
command -v jq >/dev/null 2>&1 || exit 0
say() { printf '%s\n' "$*" >&2; }
REQUEST_PATH_RE='^/.*/native-agent/requests/native-[A-Za-z0-9-]+\.json$'
mode=hook; tool=""; want_gen=""; done_rc=2
# 공용 런타임의 훅은 관리 명령(feature-skill wait)이 결속·manifest 를 검증하고 고른 때만 기다린다 — 직접 실행한 --wait 는 그 명령으로 넘기고, 안내하는 후속 대기 명령도 그 명령이다.
# 공용 런타임은 저장소의 versions/ 아래 위치로도 알아본다 — manifest 가 없어졌다고 프로젝트 사본으로 보면 검증을 건너뛴다(관리 명령이 그 버전을 거부한다)
own="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"; manage=""
if [ -f "$own/release-manifest.json" ] || [ "$(basename "$(dirname "$own")")" = versions ]; then manage="$(dirname "$(dirname "$own")")/bin/feature-skill"; fi
if [ "${1:-}" = --wait ]; then
  mode=wait; done_rc=0; exec 2>&1
  rec="${2:-}"; want_gen="${3:-}"; sid="${CLAUDE_CODE_SESSION_ID:-}"
  [ -f "$rec" ] && [ -n "$want_gen" ] || { say "사용법: feature_native_wake.sh --wait <감시 기록> <generation> — 기록이 없다: ${rec:-?}"; exit 1; }
  if [ -n "$manage" ] && [ "${FEATURE_SKILL_WAIT_RUNTIME:-}" != "$own" ]; then
    [ -x "$manage" ] || { say "[FEATURE-CONTINUATION] 공용 런타임의 관리 명령이 없다: $manage — feature-skill 을 다시 설치한다"; exit 1; }
    exec "$manage" wait "$rec" "$want_gen"
  fi
  req="$(jq -r '.request_path // ""' "$rec" 2>/dev/null)"
  [[ "$req" =~ $REQUEST_PATH_RE ]] && [ -f "$req" ] || { say "[FEATURE-CONTINUATION] 감시 기록의 요청 파일을 읽을 수 없다: ${req:-?} ($rec)"; exit 1; }
else
  payload="$(cat)"
  tool="$(printf '%s' "$payload" | jq -r '.tool_name // ""' 2>/dev/null)" || exit 0
  case "$tool" in Agent|SendMessage) ;; *) exit 0;; esac
  line="$(printf '%s' "$payload" | jq -r '(.tool_input.prompt // .tool_input.message // .tool_input.content // "") | if type=="string" then split("\n")[0] else "" end' 2>/dev/null)"
  case "$line" in
    "FEATURE-NATIVE-REQUEST "*) req="${line#FEATURE-NATIVE-REQUEST }";;
    "FEATURE-NATIVE-DISPATCH "*) req="${line#FEATURE-NATIVE-DISPATCH }";;
    *) exit 0;;
  esac
  [[ "$req" =~ $REQUEST_PATH_RE ]] && [ -f "$req" ] || exit 0
  sid="$(printf '%s' "$payload" | jq -r '.session_id // ""')"
fi
# 다른 메인 세션의 요청은 이 세션을 깨우지 않는다
owner="$(jq -r '.owner_session_id // ""' "$req" 2>/dev/null)"
if [ -n "$owner" ] && [ "$owner" != "$sid" ]; then
  [ "$mode" = wait ] || exit 0
  say "[FEATURE-CONTINUATION] 이 요청은 다른 세션($owner)의 것이다 — 이 세션(${sid:-알 수 없음})에서 기다리지 않는다."; exit 1
fi
rid="$(jq -r '.request_id // ""' "$req" 2>/dev/null)"
[ "$mode" = wait ] || rec="$(dirname "$(dirname "$req")")/continuation/$rid.json"
if [ ! -f "$rec" ]; then
  say "[FEATURE-CONTINUATION] request $rid — 자동 재개 감시 기록이 없다($rec). 이 요청은 자동 재개되지 않는다: Agent 가 끝나면 같은 feature-run 명령을 재실행한다."
  exit 2
fi
start="$(date +%s)"
POLL="${FEATURE_WAKE_POLL_SEC:-2}"
[[ "$POLL" =~ ^[0-9]{1,3}(\.[0-9]{1,3})?$ ]] && awk -v x="$POLL" 'BEGIN{exit !(x > 0 && x <= 5)}' || POLL=2
wake_file="${rec%.json}.wake.json"
# 보조 스크립트(예산 헬퍼·envelope)는 공용 런타임이면 이 훅의 버전 것만 쓴다 — 관리 명령이 검증하고 고른 버전이다. 기록의 러너 경로는 프로젝트 사본에서만 쓴다
if [ -n "$manage" ]; then scripts="$own/scripts"; else scripts="$(dirname "$(jq -r '.runner // ""' "$rec" 2>/dev/null)")"; fi
envelope="$scripts/native-envelope.sh"
self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
wait_command() { # generation
  local LC_ALL=C  # Preserve UTF-8 path bytes in the single-line follow-up command.
  if [ -n "$manage" ]; then printf '%q wait %q %q' "$manage" "$rec" "$1"; else printf 'bash %q --wait %q %q' "$self" "$rec" "$1"; fi
}
# envelope 모드에서 렌더링에 성공하면 그 출력을 내고 끝난다 — 실패하면 1 을 돌려 호출부가 종전 문구를 낸다
envelope_say() { # [--kind K] [--wait-command C] [--note N]
  local out
  [ "${FEATURE_DELIVERY_MODE:-envelope}" != legacy ] && [ -f "$envelope" ] || return 1
  out="$(bash "$envelope" render "$rec" --session "$sid" "$@" 2>/dev/null)" && [ -n "$out" ] || return 1
  say "$out"
  exit "$done_rc"
}
mark() {
  jq -n --arg now "$(date '+%FT%T%z')" --arg c "$1" --arg g "$(jq -r '.generation // ""' "$rec" 2>/dev/null)" \
    '{generation:$g, kind:$c, attempted_at:$now, delivered:"unconfirmed"}' > "$wake_file.$$" 2>/dev/null && mv "$wake_file.$$" "$wake_file" 2>/dev/null
  rm -f "$wake_file.$$" 2>/dev/null; return 0
}
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
proc_alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null && { [ -z "${2:-}" ] || [ "$(proc_start "$1")" = "$2" ]; }; } # pid lstart
unreadable() { # 사유 — 기다릴 근거가 없다
  mark UNREADABLE
  say "[FEATURE-CONTINUATION] request $rid — $1 ($rec). 깨우기를 걸지 않는다: 감시자·요청은 건드리지 않았고 결과는 다음 입력 때 알린다. 사용자에게 보고하고, 원인을 해소한 뒤 같은 feature-run 명령을 실행한다."
  exit "$done_rc"
}
[ -f "$scripts/native-wake-budget.sh" ] && source "$scripts/native-wake-budget.sh" || unreadable "대기 예산 헬퍼($scripts/native-wake-budget.sh)가 없다 — 훅과 스킬 scripts/ 의 버전이 다르다(공용 런타임은 feature-skill update, 프로젝트 사본은 feature-skill init 으로 공용 런타임으로 옮긴다)"

# 요청마다 기다리는 프로세스 표식. 훅은 이미 있어도 그대로 기다리고(중복 전달은 같은 envelope id 로 가린다), 후속 대기는 있으면 등록하지 않는다.
waiter="${rec%.json}.waiter.lock"; waiter_mine=""
waiter_holder() { cat "$waiter/pid" 2>/dev/null; }
waiter_claim() {
  local i=0 pid
  until mkdir "$waiter" 2>/dev/null; do
    pid="$(waiter_holder)"
    proc_alive "$pid" "$(cat "$waiter/lstart" 2>/dev/null)" && return 1
    i=$((i + 1)); [ "$i" -le 10 ] || return 1
    [ -n "$pid" ] || [ "$i" -gt 5 ] || { sleep 0.1; continue; }   # 막 만든 표식은 pid 가 아직 없을 수 있다
    mv "$waiter" "$waiter.stale.$$" 2>/dev/null && rm -rf "$waiter.stale.$$"
  done
  proc_start "$$" > "$waiter/lstart"; printf '%s\n' "$$" > "$waiter/pid"; waiter_mine=1
}
waiter_release() { [ -z "$waiter_mine" ] || [ "$(waiter_holder)" != "$$" ] || rm -rf "$waiter"; waiter_mine=""; }
trap waiter_release EXIT
trap 'exit 143' TERM INT HUP
if ! waiter_claim && [ "$mode" = wait ]; then
  say "[FEATURE-CONTINUATION] request $rid — 후속 대기를 더 걸지 않는다: 이 요청을 기다리는 프로세스(pid $(waiter_holder))가 이미 있거나 표식($waiter)을 만들 수 없다."
  exit 0
fi

# 전달 직전: 표식을 먼저 놓고 기록을 다시 본다. start 는 새 기록을 쓴 뒤 표식을 보므로, 세대가 바뀌었으면 여기서 알아채 이어 기다리거나 start 가 후속 대기 명령을 낸다. 바뀌었으면 1
# A foreground reminder is not evidence of receipt. Suppress the second
# wake only when this session has actually started the very next dispatch.
foreground_acted() {
  local next file i
  [ "$mode" = hook ] && [ "$tool" = Agent ] && [ "$phase" = TERMINAL ] && [ -n "$sid" ] &&
    [ "${FEATURE_DELIVERY_MODE:-envelope}" != legacy ] && [ "${FEATURE_TOOL_OUTPUT_COMPACT:-1}" != 0 ] &&
    [[ "$gen" =~ ^[a-zA-Z0-9-]+$ ]] || return 1
  next="$(jq -er --arg g "$gen" --arg s "$sid" --slurpfile r "$req" '
    select(.generation==$g and .owner.session_id==$s and .outcome.code=="NEXT_NATIVE"
      and $r[0].post_tool.late==true and $r[0].post_tool.status=="completed") | .resume.next_request_id' "$rec")" || return 1
  [[ "$next" =~ ^native-[a-zA-Z0-9-]+$ ]] || return 1
  for i in 1 2 3; do
    [ ! -d "${rec%.json}.$gen.foreground" ] || break
    sleep 0.15
  done
  [ -d "${rec%.json}.$gen.foreground" ] && [ ! -L "${rec%.json}.$gen.foreground" ] || return 1
  file="${req%/*}/$next.json"
  local until_sec=$((SECONDS + 7))
  if [ -n "${deadline:-}" ] && [ "$(( $(date +%s) + 8 ))" -ge "$deadline" ]; then return 1; fi
  while [ -f "$file" ] && [ "$SECONDS" -lt "$until_sec" ]; do
    if jq -e --arg sid "$sid" --arg next "$next" --arg gen "$gen" --slurpfile rec "$rec" '
      $rec[0].generation==$gen and $rec[0].resume.next_request_id==$next and
      .request_id==$next and .owner_session_id==$sid and .dispatch_attempt.session_id==$sid
      and (.dispatch_attempt.tool_use_id|type=="string" and length>0)
      and (.state=="DISPATCHING" or .state=="DISPATCHED" or .state=="RESULT_READY" or .state=="CONSUMED")' "$file" >/dev/null; then return 0; fi
    sleep 0.25
  done
  return 1
}

settled() {
  waiter_release
  [ "$(jq -r '"\(.phase)|\(.generation)"' "$rec" 2>/dev/null)" = "$phase|$gen" ] && return 0
  waiter_claim; return 1
}
seen_gen=""; deadline=""; reason=""; note=""; hook_cap=""; hook_cap_reason=""; set_timeout=""
[ "$mode" = wait ] || set_timeout="$(wake_hooks_inspect "${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "$self")/../.." && pwd)}" | jq -r --arg t "$tool" '.tools[$t].timeout // "" | if type == "number" then floor else . end' 2>/dev/null)"
set_deadline() { # 세대마다 한 번 — 마감과 그 근거
  local v="${FEATURE_WAKE_MAX_SEC:-}" cap
  note=""
  case "$contract" in
    v2) deadline="$r_deadline"; reason="요청의 깨우기 예산 ${r_budget}s(워커 $r_wait + 락 $r_lock + 재개 결과 $r_resume + 여유)";;
    legacy) deadline=$(( start + WAKE_LEGACY_SEC )); reason="이전 버전 감시 기록의 고정 대기 ${WAKE_LEGACY_SEC}s";;
    *) unreadable "감시 기록에서 대기 예산을 확정할 수 없다: ${contract#invalid:}";;
  esac
  if [ -z "$hook_cap" ]; then
    hook_cap="$WAKE_LEGACY_SEC"; hook_cap_reason="이 훅이 시작할 때의 외부 timeout 을 확인할 수 없어 쓰는 상한 ${WAKE_LEGACY_SEC}s"
    if [ "$contract" = v2 ] && [ -n "$hook_timeout" ] && { [ -n "$set_timeout" ] || [ "$r_budget" -lt "$hook_cap" ]; }; then hook_cap="$r_budget"; hook_cap_reason="이 훅이 시작할 때 확인된 예산 ${r_budget}s(그 뒤 세대가 바뀌어도 이 훅의 외부 timeout 은 늘지 않는다)"; fi
    if [ -n "$set_timeout" ] && [ $(( set_timeout - WAKE_SAFETY_SEC )) -lt "$hook_cap" ]; then hook_cap=$(( set_timeout - WAKE_SAFETY_SEC )); hook_cap_reason="이 훅이 시작할 때 설정 파일의 외부 timeout ${set_timeout}s"; fi
    hook_cap=$(( start + hook_cap ))
  fi
  [ "$hook_cap" -ge "$deadline" ] || { deadline="$hook_cap"; reason="$hook_cap_reason"; }
  [ -n "$v" ] || return 0
  [[ "$v" =~ ^(0|[1-9][0-9]{0,6})$ ]] || unreadable "FEATURE_WAKE_MAX_SEC='$v' 는 0 이상의 정수(초)여야 한다"
  cap=$(( start + v ))
  if [ "$cap" -lt "$deadline" ]; then note="FEATURE_WAKE_MAX_SEC=$v 가 대기를 앞당겨 끝냈다 — 이 변수가 없으면 $reason 까지 기다린다"; deadline="$cap"; reason="FEATURE_WAKE_MAX_SEC=${v}s"
  else note="FEATURE_WAKE_MAX_SEC=$v 는 $reason 보다 길어 쓰지 않았다"; fi
}
while :; do
  snap="$(wake_record_read "$rec" "$tool")" || unreadable "감시 기록을 읽을 수 없다"
  IFS=$'\x1f' read -r phase gen hb spid slstart contract r_deadline r_budget r_wait r_lock r_resume hook_timeout <<< "$snap"
  if [ "$mode" = wait ]; then
    holder="$(waiter_holder)"
    if [ -n "$holder" ] && [ "$holder" != "$$" ]; then say "[FEATURE-CONTINUATION] request $rid — 다른 후속 대기(pid $holder)가 이 요청을 맡았다. 이 대기를 끝낸다."; exit 0; fi
  fi
  if [ -n "$want_gen" ] && [ "$gen" != "$want_gen" ]; then
    say "[FEATURE-CONTINUATION] request $rid — 감시 세대가 바뀌었다($want_gen → $gen, phase $phase). 이 후속 대기를 끝낸다. 지금 세대의 결과를 받으려면 아래 명령을 Bash 도구로 run_in_background: true 로 한 번 실행한다(이미 끝났으면 결과를 바로 출력한다)."
    say "    $(wait_command "$gen")"
    exit 0
  fi
  case "$phase" in
    TERMINAL|STOPPED)
      settled || continue
      if foreground_acted 2>/dev/null; then
        settled || continue
        mark "$phase"; exit 0
      fi
      settled || continue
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
      exit "$done_rc";;
    WAIT_NATIVE|RESUMING|STARTING)
      case "$hb" in ''|*[!0-9]*) hb=0;; esac
      if [ $(( $(date +%s) - hb )) -gt "${FEATURE_WAKE_STALE_SEC:-30}" ] && ! proc_alive "$spid" "$slstart"; then
        settled || continue
        mark SUPERVISOR_LOST
        envelope_say --kind SUPERVISOR_LOST
        say "[FEATURE-CONTINUATION] request $rid — 자동 재개 감시자(pid ${spid:-?})가 heartbeat 없이 사라졌다(phase $phase). 요청 state: $(jq -r '.state' "$req"). 자동 재개되지 않는다 — 사용자에게 보고하고, 결과가 준비됐으면(RESULT_READY) 같은 feature-run 명령을 실행한다. 기록: $rec"
        exit "$done_rc"
      fi;;
    *) unreadable "감시 기록의 phase '$phase' 를 알 수 없다";;
  esac
  if [ "$mode" = hook ]; then
    [ "$gen" = "$seen_gen" ] || { set_deadline; seen_gen="$gen"; }
    if [ "$(date +%s)" -ge "$deadline" ]; then
      settled || continue   # 마감과 결과 기록이 겹치면 결과가 이긴다
      wait_cmd="$(wait_command "$gen")"
      mark WAKE_TIMEOUT
      envelope_say --kind WAKE_TIMEOUT --wait-command "$wait_cmd" --note "대기 마감: $reason.${note:+ $note.}"
      say "[FEATURE-CONTINUATION] request $rid — 깨우기 대기 마감에 닿았다: $reason.${note:+ $note.} phase $phase, generation $gen, 요청 state $(jq -r '.state' "$req"). 워커 실패가 아니고 감시자·재개 러너는 계속 실행된다 — 종료·재전송·재dispatch 하지 않는다."
      say "  다음 행동: 아래 명령을 Bash 도구로 run_in_background: true 로 한 번 실행한다(결과를 기다리기만 한다). 완료 알림이 오면 알림이 가리키는 출력 파일을 읽고 그 안내를 따른다. 실행하지 않으면 유휴 중에는 알림이 없고 다음 입력 때 알린다."
      say "    $wait_cmd"
      say "  기록: $rec"
      exit 2
    fi
  fi
  wake_pause "$POLL" supervisor "${rec%.json}.supervisor.lock"
done
