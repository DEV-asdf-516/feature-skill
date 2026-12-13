#!/usr/bin/env bash
# =============================================================
# feature-skill native 자동 재개 결과 알림 — UserPromptSubmit·SessionStart 훅(.claude/settings.json).
# 깨우기(feature_native_wake.sh)가 전달하지 못한 결과와, 감시자가 heartbeat 없이 사라진 요청을 다음 입력·세션 시작 때 한 번씩 보여 준다.
# 색인: $CLAUDE_PROJECT_DIR/.agent-work/native-continuations/<request_id>.path (감시 기록 경로 — 러너가 감시자를 띄울 때 쓴다).
# 출력은 메인 세션의 추가 컨텍스트다. 해당 없으면 무출력 exit 0.
# 감시 기록(<id>.json)은 읽기만 한다 — 감시자만 쓴다. 알림 흔적은 <id>.notice.json({generation, kind, shown_at})에만 남기고, 세대가 바뀌면 다시 알린다.
# 깨우기 훅의 exit 2 는 전달 확인이 아니다(<id>.wake.json delivered:"unconfirmed"). 전달이 확인된 경우만 건너뛴다:
#   NEXT_NATIVE 이고 다음 요청이 PREPARED 를 벗어났다(메인 세션이 dispatch 했다). 그 밖에는 한 번 더 보여 주고, 깨우기를 시도했다는 사실을 함께 적는다.
# 살아 있는 다른 메인 세션이 소유한 요청은 그 세션 몫이다 — 여기서 보여 주지 않는다.
# 전달 표현: FEATURE_DELIVERY_MODE=envelope(기본)이면 기록마다 깨우기 훅과 같은 envelope·id(scripts/native-envelope.sh render)를 낸다. 이미 처리된 결과는 깨우기 시도와 무관하게 건너뛴다:
#   NEXT_NATIVE 의 다음 요청이 PREPARED 를 벗어났다 / NEED_USER·NEED_DOCS·RUNNER_EXIT_0 뒤에 run-state.json 이 재개 종료 시각보다 나중에 갱신됐다(다른 러너 실행이 이어 갔다).
#   legacy 이거나 렌더러가 없거나 실패한 기록은 종전 문구를 낸다.
# =============================================================
set -u
command -v jq >/dev/null 2>&1 || exit 0
payload="$(cat)"
idx="${CLAUDE_PROJECT_DIR:-.}/.agent-work/native-continuations"
[ -d "$idx" ] || exit 0
sid="$(printf '%s' "$payload" | jq -r '.session_id // ""' 2>/dev/null)"
now_e="$(date +%s)"
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
out=""
mode="${FEATURE_DELIVERY_MODE:-envelope}"
# 공용 버전의 훅은 자기 버전이 만든 기록만 다룬다 — 다른 버전의 기록은 그 버전의 이 훅이 낸다(scripts/feature-skill.sh hook)
runtime_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"; runtime_id=""
[ ! -f "$runtime_dir/release-manifest.json" ] || runtime_id="$(basename "$runtime_dir")"
for p in "$idx"/*.path; do
  [ -f "$p" ] || continue
  rec="$(head -1 "$p")"; [ -f "$rec" ] || continue
  [ -z "$runtime_id" ] || [ "$(jq -r '.runtime_id // ""' "$rec" 2>/dev/null)" = "$runtime_id" ] || continue
  phase="$(jq -r '.phase // ""' "$rec" 2>/dev/null)" || continue
  gen="$(jq -r '.generation // ""' "$rec")"
  notice_file="${rec%.json}.notice.json"; wake_file="${rec%.json}.wake.json"
  noticed="$(jq -r --arg g "$gen" 'if .generation == $g then .kind else "" end' "$notice_file" 2>/dev/null)"
  woke="$(jq -r --arg g "$gen" 'if .generation == $g then .kind else "" end' "$wake_file" 2>/dev/null)"
  owner="$(jq -r '.owner.session_id // ""' "$rec")"; opid="$(jq -r '.owner.claude_pid // ""' "$rec")"
  if [ -n "$owner" ] && [ -n "$sid" ] && [ "$owner" != "$sid" ] && alive "$opid"; then continue; fi
  kind=""
  case "$phase" in
    TERMINAL|STOPPED)
      [ "$noticed" != "$phase" ] || continue
      code="$(jq -r '.outcome.code // ""' "$rec")"
      if [ "$code" = NEXT_NATIVE ] && { [ "$mode" != legacy ] || [ "$woke" = "$phase" ]; }; then
        next_state="$(jq -r '.state // ""' "$(dirname "$(jq -r '.request_path' "$rec")")/$(jq -r '.resume.next_request_id // "none"' "$rec").json" 2>/dev/null)"
        case "$next_state" in ""|PREPARED) ;; *) continue;; esac   # 다음 요청이 dispatch 됐다 = 깨우기가 전달됐다
      fi
      if [ "$mode" != legacy ]; then
        case "$code" in
          NEED_USER|NEED_DOCS|RUNNER_EXIT_0)
            # 시각은 둘 다 로컬 시각 — run-state updated_at("%F %T")과 resume.finished_at("%FT%T%z")의 앞 19자를 같은 모양으로 맞춰 문자열로 비교한다
            jq -e --slurpfile rs "$(dirname "$(jq -r '.native_dir' "$rec")")/run-state.json" \
              '((.resume.finished_at // "")[0:19] | sub("T"; " ")) as $fin | $fin != "" and (($rs[0].updated_at // "") > $fin)' "$rec" >/dev/null 2>&1 && continue;;
        esac
      fi
      kind="$phase";;
    WAIT_NATIVE|RESUMING|STARTING)
      hb="$(jq -r '.supervisor.heartbeat_epoch // 0' "$rec")"; case "$hb" in ''|*[!0-9]*) hb=0;; esac
      [ $(( now_e - hb )) -gt "${FEATURE_CONTINUATION_STALE_SEC:-30}" ] && ! alive "$(jq -r '.supervisor.pid // ""' "$rec")" || continue
      [ "$noticed" != SUPERVISOR_LOST ] || continue
      kind=SUPERVISOR_LOST;;
    *) continue;;
  esac
  envelope="$(dirname "$(jq -r '.runner // ""' "$rec")")/native-envelope.sh"
  if [ "$mode" != legacy ] && [ -f "$envelope" ] \
     && line="$(bash "$envelope" render "$rec" --session "$sid" $( [ "$kind" != SUPERVISOR_LOST ] || echo --kind SUPERVISOR_LOST) 2>/dev/null)" && [ -n "$line" ]; then
    [ "$woke" != "$kind" ] || line="$line"$'\n'"  [깨우기 전달 시도됨·확인 안 됨 — 이미 처리했으면 무시]"
  else
  line="$(jq -r --arg k "$kind" --arg woke "$woke" '"- request \(.request_id) (\(.feature // "feature 없음")): " +
    (if $k == "SUPERVISOR_LOST" then "자동 재개 감시자가 사라졌다(phase \(.phase), 마지막 heartbeat \(.supervisor.heartbeat_at // "?")) — 자동 재개되지 않는다. 요청 state 를 확인해 결과가 준비됐으면 같은 feature-run 명령을 실행한다"
     else "\(.phase) \(.outcome.code // "?") — \(.outcome.detail // "")" + (if .resume != null then " (재개 러너 exit \(.resume.runner_rc // "?"), 출력: \(.resume.runner_log // "-"))" else "" end)
       + (if .outcome.code == "NEXT_NATIVE" then " — 다음 요청 \(.resume.next_request_id // "?") 가 아직 PREPARED 면 pending.json 의 dispatch 한 줄을 한 번 보낸다" else "" end) end)
    + (if $woke == $k then " [깨우기 전달 시도됨·확인 안 됨 — 이미 처리했으면 무시]" else "" end)
    + " — 기록: \(input_filename)"' "$rec")"
  fi
  out="$out$line"$'\n'
  jq -n --arg k "$kind" --arg g "$gen" --arg now "$(date '+%FT%T%z')" '{generation:$g, kind:$k, shown_at:$now}' > "$notice_file.$$" 2>/dev/null && mv "$notice_file.$$" "$notice_file" 2>/dev/null
  rm -f "$notice_file.$$" 2>/dev/null
done
[ -n "$out" ] || exit 0
if [ "$mode" != legacy ]; then
  printf '[FEATURE-CONTINUATION] 전달되지 않은 native 자동 재개 결과:\n%s' "$out"
else
  printf '[FEATURE-CONTINUATION] 전달되지 않은 native 자동 재개 결과:\n%s다음 행동은 각 기록과 러너 출력의 종료 상태를 따른다(재전송·원복 없음).\n' "$out"
fi
exit 0
