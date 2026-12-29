#!/usr/bin/env bash
# =============================================================
# feature-skill 압축 복구 projection — 세션에 결속된 진행 중 피처의 상태를 영속 기록에서 읽기 전용으로 모은다 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/feature-recovery.sh
# 로더(scripts/lib/bootstrap.sh)·config.sh 를 읽지 않는다 — 훅(.claude/hooks/compact_recovery.sh · scripts/hooks/precompact.sh)이 그대로 부른다.
# 결속 세션 판정은 scripts/lib/parent-usage.sh 의 parent_usage_session_bound(러너 시작 기록·native dispatch·이어가기 기록·요청의 owner_session_id)다.
# 공용 버전은 자기에게 결속된 피처만 싣는다(다른 버전의 피처는 그 버전의 이 스크립트가 낸다 — scripts/feature-skill.sh hook). 다만 세션에 결속된 진행 중 피처가
#   모두 합쳐 둘 이상이면 자기 피처가 하나여도 여러 피처의 문구를 쓴다 — 어느 피처를 이어 갈지는 사용자가 정한다.
#
# 사용:
#   project <session_id>      결속된 진행 중 피처의 projection JSON 배열
#   compact <session_id>      SessionStart(compact) 복구 문맥(결속 피처가 없으면 무출력 — 훅이 종전 일반 문구를 낸다)
#   precompact <session_id>   PreCompact 요약 지침(결속 피처가 없으면 무출력)
#   프로젝트 디렉터리: --project-dir <dir>, 없으면 CLAUDE_PROJECT_DIR, 없으면 현재 디렉터리.
# 종료 코드: 0 / 2 사용법 오류. 어떤 파일도 쓰지 않는다 — 승인·합의·체크포인트를 만들지 않고, 판정은 러너 게이트가 한다.
# 계약 원문·테스트 로그·역할 결과는 싣지 않는다. 출력은 MAX_CHARS 안에서 피처 단위로 끊는다.
# =============================================================
set -u
command -v jq >/dev/null 2>&1 || exit 0
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPTS_DIR/lib/paths.sh"
feature_paths_runtime "$(dirname "$SCRIPTS_DIR")"; SKILL_DIR="$FEATURE_SKILL_DIR"
# 공용 배치의 러너는 프로젝트 안에 없다 — 이 버전의 물리 경로를 준다
RUNNER=.claude/skills/feature/scripts/feature-run.sh
[ "$FEATURE_LAYOUT" != shared ] || RUNNER="$(feature_shell_word "$SKILL_DIR/scripts/feature-run.sh")"
WORK_DIR="${WORK_DIR:-.agent-work}"
source "$SCRIPTS_DIR/lib/telemetry.sh"
source "$SCRIPTS_DIR/lib/parent-usage.sh"
source "$SCRIPTS_DIR/lib/binding.sh"
source "$SCRIPTS_DIR/lib/handoff/binding.sh"
MAX_CHARS=9000

usage_error() { echo "[RECOVERY] 사용법 오류: $1" >&2; exit 2; }

# 감시자 생존 판정은 native-continuation.sh start 의 재사용 판정과 같다: pid 가 살아 있고, 기록된 ps lstart 가 있으면 같아야 한다.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
proc_alive() { # pid lstart
  [ -n "$1" ] && [ "$1" != null ] && kill -0 "$1" 2>/dev/null || return 1
  [ -z "${2:-}" ] || [ "$2" = null ] || [ "$(proc_start "$1")" = "$2" ]
}

feature_worktrees() { # → "path<TAB>branch" 줄 (feature/* 브랜치 worktree)
  git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null \
    | awk '/^worktree /{p=substr($0,10)} /^branch refs\/heads\/feature\//{print p "\t" substr($0,19)}' || true
}

own_feature() { # worktree → 0 이면 이 버전이 다룬다. 공용 배치의 버전은 자기에게 결속된 피처만 안내한다
  [ "$FEATURE_LAYOUT" = shared ] || return 0
  binding_read "$1" && [ -n "$BINDING_JSON" ] && [ "$(jq -r .runtime_id <<< "$BINDING_JSON")" = "$(binding_runtime_id)" ]
}

project_feature() { # worktree branch session_id → projection JSON (진행 중이 아니면 무출력)
  local wt="$1" br="$2" sid="$3" wd rs status reason stage fid pend req="" rid="" rstate="" owner="" rec="" phase="" live=false lock_pid="" lock=false
  local cmd action text ref="" halt gen ocode projected=null
  wd="$(_parent_usage_wd "$wt")"
  rs="$wd/run-state.json"
  status="$(jq -r '.status // ""' "$rs" 2>/dev/null)"
  [ "$status" != FINALIZED ] || return 0
  reason="$(jq -r '.reason // ""' "$rs" 2>/dev/null)"; stage="$(jq -r '.stage // ""' "$rs" 2>/dev/null)"
  fid="$(jq -r '.feature // empty' "$wd/feature.json" 2>/dev/null)"; [ -n "$fid" ] || fid="${br#feature/}"
  pend="$wd/native-agent/pending.json"
  if [ -f "$pend" ]; then
    req="$(jq -r '.request_path // empty' "$pend" 2>/dev/null)"
    [ -n "$req" ] && [ -f "$req" ] || req=""
  fi
  if [ -n "$req" ]; then
    rid="$(jq -r '.request_id // ""' "$req")"; rstate="$(jq -r '.state // ""' "$req")"; owner="$(jq -r '.owner_session_id // ""' "$req")"
    rec="$wd/native-agent/continuation/$rid.json"; [ -f "$rec" ] || rec=""
  fi
  if [ -n "$rec" ]; then
    phase="$(jq -r '.phase // ""' "$rec")"
    case "$phase" in
      WAIT_NATIVE|RESUMING) proc_alive "$(jq -r '.supervisor.pid // empty' "$rec")" "$(jq -r '.supervisor.lstart // empty' "$rec")" && live=true;;
    esac
  fi
  lock_pid="$(head -1 "$wd/.runner.lock/pid" 2>/dev/null)"
  case "$lock_pid" in ''|*[!0-9]*) ;; *) kill -0 "$lock_pid" 2>/dev/null && lock=true;; esac
  if [ -n "$rec" ]; then
    cmd="cd $(feature_shell_word "$(jq -r '.launch_root' "$rec")") && bash $(feature_shell_word "$(jq -r '.runner' "$rec")")$(jq -r '.argv[]? | @sh' "$rec" | sed 's/^/ /' | tr -d '\n')"
  elif [ "$(cd "$wt" 2>/dev/null && pwd -P)" = "$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P)" ]; then
    cmd="cd $(feature_shell_word "$PROJECT_DIR") && bash $RUNNER"
  else
    cmd="cd $(feature_shell_word "$PROJECT_DIR") && bash $RUNNER --feature $(feature_shell_word "$fid")"
  fi
  # 멈춤 판정이 dispatch·재실행 안내보다 먼저다. 취소는 감시자가 아직 반영하지 않았을 수 있어 기록의 phase 와 함께 .cancel(이번 세대)도 본다.
  # 러너 재실행은 새 감시 세대를 열어 취소를 푸므로, 멈춘 경우의 안내는 재실행이 아니라 사용자 보고·확인이다.
  halt=""
  if [ -n "$rec" ]; then
    gen="$(jq -r '.generation // ""' "$rec")"; ocode="$(jq -r '.outcome.code // ""' "$rec")"
    if { [ -n "$gen" ] && [ "$(cat "${rec%.json}.cancel" 2>/dev/null)" = "$gen" ]; } || { [ "$phase" = STOPPED ] && [ "$ocode" = CANCELLED ]; }; then halt=CANCELLED
    elif [ "$phase" = STOPPED ] && [ "$ocode" = OWNER_SESSION_GONE ]; then halt=OWNER_SESSION_GONE; fi
  fi
  [ -n "$halt" ] || [ -z "$owner" ] || [ "$owner" = "$sid" ] || halt=OWNER_MISMATCH
  if [ "$halt" = CANCELLED ]; then
    action=USER_CANCELLED
    text="사용자가 요청 $rid 의 자동 이어가기를 취소했다(request state ${rstate:-?}) — dispatch 하지도 러너를 다시 실행하지도 않는다(러너 재실행은 새 감시 세대를 열어 취소를 푼다). 취소 사실과 상태를 사용자에게 보고하고 이어 갈지 묻는다. 사용자가 이어 가라고 하면 그때 같은 러너 명령을 한 번 실행한다: $cmd"
  elif [ "$halt" = OWNER_SESSION_GONE ]; then
    action=OWNER_SESSION_GONE
    text="요청 $rid 를 발행한 메인 Claude Code 세션이 끝나 자동 이어가기가 멈췄다(OWNER_SESSION_GONE, request state ${rstate:-?}) — 세션 종료는 진행 의사가 아니다. dispatch·러너 재실행 없이 사용자에게 보고하고 이어 갈지 묻는다. 사용자가 이어 가라고 하면 그때 같은 러너 명령을 한 번 실행한다: $cmd"
  elif [ "$halt" = OWNER_MISMATCH ]; then
    action=OWNER_MISMATCH
    text="pending 요청 $rid(state ${rstate:-?})는 다른 메인 세션($owner)의 것이다 — 이 세션에서 dispatch·러너 재실행을 하지 않는다(선점 금지). 사용자에게 보고하고 지시를 받는다"
  elif [ "$status" = NEED_USER ] && [ "$lock" = false ] && [ "$live" = false ] &&
       jq -e '.next_action.when=="stop"' "$rs" >/dev/null 2>&1; then
    action=REPORT_AND_STOP
    text="러너 중단을 먼저 확인한다. pending 요청을 보내거나 같은 명령을 반복하지 않는다."
  elif [ "$rstate" = PREPARED ]; then
    action=DISPATCH_ONCE
    text="pending 요청 $rid(PREPARED)의 dispatch 를 한 번 보낸다 — 도구·인자·한 줄은 bash $SCRIPTS_DIR/native-envelope.sh dispatch $req 가 내는 dispatch 블록 그대로(단일 피처면 아래에 실었다). 이미 보냈으면 다시 보내지 않는다(PreToolUse 게이트가 PREPARED 만 통과시킨다)"
  elif [ -n "$req" ] && [ "$live" = true ]; then
    action=WAIT_SUPERVISOR
    text="자동 재개 감시자(phase $phase)가 살아 있다 — 러너를 다시 실행하지도 다시 dispatch 하지도 않고 결과 전달(깨우기·다음 입력 알림)을 기다린다"
  elif [ "$lock" = true ]; then
    action=WAIT_RUNNER
    text="러너가 실행 중이다(락 pid $lock_pid) — 재실행하지 않고 끝나기를 기다린다"
  elif [ "$rstate" = RESULT_READY ]; then
    action=RERUN_ONCE_CONSUME
    text="결과가 준비됐고 살아 있는 감시자가 없다 — 다시 dispatch 하지 않고 같은 러너 명령을 한 번 실행해 러너가 결과를 소비하게 한다: $cmd"
  elif [ "$rstate" = DISPATCHED ]; then
    action=RERUN_AFTER_AGENT_RESULT
    text="dispatch 됐다 — 다시 보내지 않는다. Agent 결과가 돌아온 뒤 같은 러너 명령을 한 번 실행한다: $cmd"
  elif [ "$rstate" = DISPATCHING ]; then
    action=NO_REDISPATCH
    text="dispatch 확인 중(DISPATCHING) — 다시 보내지 않는다. 같은 러너 명령으로 상태를 읽는다: $cmd"
  else
    case "$status" in
      NEED_DOCS) action=WRITE_DOCS; text="참조 문서와 worktree conventions.md 를 읽은 뒤 문서를 쓰고 같은 러너 명령을 다시 실행한다: $cmd";;
      NEED_USER) action=RELAY_USER_QUESTION; text="$rs 의 detail(러너 질문·선택지)을 그대로 사용자에게 전달하고 답을 참조 문서 절차대로 기록한다 — 압축 요약을 답으로 쓰지 않는다";;
      DONE) action=REPORT_DONE; text="결과를 보고하고 finalize 여부를 사용자에게 묻는다(finalize·커밋은 사용자 결정 뒤)";;
      ENV_ERROR) action=INVESTIGATE_ENV_ERROR; text="$rs 의 detail 로 원인을 조사한다 — 원인을 고치기 전에는 같은 명령을 반복하지 않는다";;
      *) action=RERUN_READ_STATE; text="같은 러너 명령을 실행해 상태를 읽는다: $cmd";;
    esac
  fi
  if [ -n "$status" ] && jq -e --arg s "$status" --arg r "$reason" '.status == $s and (.reason // "") == $r' "$wd/last-result.json" >/dev/null 2>&1; then
    ref="$(jq -r '.skill_reference[0] // empty' "$wd/last-result.json" 2>/dev/null)"
    # Never override a pending request, a live runner or a session ownership check.
    # Keep user questions out of compact context. The exact stop owns their text.
    if [ -z "$halt" ] && { [ -z "$req" ] || [ "$action" = REPORT_AND_STOP ]; } && [ "$lock" = false ] && [ ! -L "$rs" ] && [ ! -L "$wd/last-result.json" ]; then
      projected="$(jq -cse --arg sid "$sid" --arg wt "$(cd "$wt" && pwd -P)" --arg binding "$(runner_action_binding "$wd" 2>/dev/null)" --slurpfile s "$rs" '
        select(length==1 and ($s|length)==1) | .[0]
        | select(.session_id==$sid and .worktree==$wt and .status==$s[0].status and .reason==$s[0].reason and .detail==$s[0].detail
          and $binding!="" and .next_action.binding==$binding and .next_action.version==1 and .next_action==$s[0].next_action)
        | .next_action | del(.questions)' "$wd/last-result.json" 2>/dev/null)" || projected=null
    fi
  fi
  # A bound session can still locate its own runtime for ordinary document
  # authoring. Use the local entry point above, never a stale answer command.
  if [ "$projected" = null ] && [ -z "$halt$req" ] && [ "$lock" = false ] &&
     ! { [ "$action" = WRITE_DOCS ] && { [ "$reason" = DESIGN_MISSING ] || [ "$reason" = IMPL_DOCS_MISSING ]; }; } &&
     jq -e 'has("next_action")' "$rs" >/dev/null 2>&1; then
    projected='{"code":"REPORT_AND_STOP","text":"현재 세션의 마지막 중단과 일치하지 않는다. 이전 질문·명령을 재사용하지 않는다.","when":"stop","command":null}'
  fi
  jq -nc --argjson projected "$projected" --arg fid "$fid" --arg wt "$wt" --arg br "$br" --arg rs "$rs" --arg status "$status" --arg reason "$reason" --arg stage "$stage" \
    --arg req "$req" --arg rid "$rid" --arg rstate "$rstate" --arg owner "$owner" --arg rec "$rec" --argjson live "$live" --argjson lock "$lock" \
    --arg action "$action" --arg text "$text" --arg cmd "$cmd" --arg ref "$ref" --arg wd "$wd" \
    --argjson reqj "$( [ -n "$req" ] && jq -c '{role, session_intent}' "$req" 2>/dev/null || echo null)" \
    --argjson recj "$( [ -n "$rec" ] && jq -c '{phase, outcome_code: (.outcome.code // null), generation}' "$rec" 2>/dev/null || echo null)" \
    'def n: if . == "" then null else . end;
     {feature_id: $fid, worktree: $wt, branch: $br, run_state: {path: $rs, status: ($status | n), reason: ($reason | n), stage: ($stage | n)},
      user_answer_pending: (if $projected==null then $status=="NEED_USER" else ($projected.when | IN("after_user_answer","after_user_approval")) end), documents_pending: ($status == "NEED_DOCS"),
      pending_request: (if $req == "" then null else {id: $rid, state: ($rstate | n), role: $reqj.role, intent: $reqj.session_intent, owner_session_id: ($owner | n), path: $req} end),
      continuation: (if $rec == "" then null else $recj + {path: $rec, supervisor_live: $live} end),
      runner_lock_active: $lock, runner_command: $cmd,
      next_action: ($projected // {code: $action, text: $text}),
      skill_reference: ($ref | n), decisions: ($wd + "/decisions.jsonl"), conventions: ($wt + "/conventions.md")}'
}

project_bound() { # session_id → JSON 배열: 결속된 진행 중 피처. 다른 버전의 피처는 {other_runtime:true} 자리만 있다
  local sid="$1" wt br wd
  [ -n "$sid" ] || { echo '[]'; return 0; }
  while IFS=$'\t' read -r wt br; do
    [ -n "$wt" ] && [ -d "$wt" ] || continue
    wd="$(_parent_usage_wd "$wt")"
    parent_usage_session_bound "$wd" "$sid" || continue
    if own_feature "$wt"; then project_feature "$wt" "$br" "$sid"
    elif [ "$(jq -r '.status // ""' "$wd/run-state.json" 2>/dev/null)" != FINALIZED ]; then echo '{"other_runtime":true}'; fi
  done < <(feature_worktrees) | jq -sc '.'
}
project_all() { project_bound "$1" | jq -c 'map(select(has("other_runtime") | not))'; } # session_id → JSON 배열

feature_lines() { # projection-json multi(0|1)
  jq -r --argjson multi "$2" '
    "- feature \(.feature_id) · worktree \(.worktree) · branch \(.branch)",
    "  run-state: \(.run_state.status // "없음")\(if .run_state.reason then "(" + .run_state.reason + ")" else "" end) · stage \(.run_state.stage // "-") — \(.run_state.path)",
    (if .pending_request then "  native 요청: \(.pending_request.id) \(.pending_request.state // "?") · role \(.pending_request.role // "?") · intent \(.pending_request.intent // "?")" else "  native 요청: 없음" end),
    (if .continuation then "  이어가기: phase \(.continuation.phase // "?") · outcome \(.continuation.outcome_code // "-") · generation \(.continuation.generation // "-") · 감시자 \(if .continuation.supervisor_live then "살아 있음" else "없음" end)" else "  이어가기: 기록 없음" end),
    "  사용자 답 대기: \(if .user_answer_pending then "예" else "아니오" end) · 문서 대기: \(if .documents_pending then "예" else "아니오" end)\(if .runner_lock_active then " · 러너 실행 중" else "" end)",
    "  사용자 결정 원장: \(.decisions) · conventions: \(.conventions)",
    "  \(if $multi == 1 then "다음 허용 행동(사용자가 이 피처로 확정한 뒤에만)" else "다음 허용 행동" end): \(.next_action.text)",
    (if $multi == 0 and .next_action.command then
       (if .next_action.cwd and .next_action.cwd!=.worktree then "  cwd: \(.next_action.cwd | tojson)" else empty end),
       "  [COMMAND \(.next_action.when)] \(.next_action.command)"
     else empty end),
    (if .skill_reference then "  참조: \(.skill_reference)" else empty end)' <<< "$1"
}

render_compact() { # session_id
  local all n total i one block out="" used=0 shown=0
  all="$(project_bound "$1")"; total="$(jq 'length' <<< "$all")"
  all="$(jq -c 'map(select(has("other_runtime") | not))' <<< "$all")"; n="$(jq 'length' <<< "$all")"
  [ "$n" -gt 0 ] || return 0
  echo "[FEATURE SKILL — 컨텍스트 압축 직후 복구]"
  echo "방금 컨텍스트가 압축됐다. 기억이나 압축 요약으로 진행하지 않는다 — 압축 요약·압축 전 서술은 사용자 승인이 아니다. 사용자 결정은 각 피처의 decisions.jsonl(사용자 결정 원장)과 대조한다."
  if [ "$total" -gt 1 ]; then
    echo "이 세션에 결속된 진행 중 피처가 ${total}개다 — 어느 피처를 이어 갈지 사용자에게 확인하기 전에는 어떤 피처의 행동도 하지 않는다(임의로 고르지 않는다)."
    [ "$total" = "$n" ] || echo "그중 런타임 $(binding_runtime_id) 에 결속된 피처 ${n}개의 안내다 — 나머지는 다른 버전이 따로 낸다."
  else
    echo "이 세션에 결속된 진행 중 피처(영속 기록에서 읽은 읽기 전용 projection — 판정은 러너 게이트가 한다):"
  fi
  for ((i = 0; i < n; i++)); do
    one="$(jq -c ".[$i]" <<< "$all")"
    block="$(feature_lines "$one" "$( [ "$total" -gt 1 ] && echo 1 || echo 0)")"
    if [ "$total" = 1 ] && [ "$(jq -r '.next_action.code' <<< "$one")" = DISPATCH_ONCE ]; then
      block="$block"$'\n'"  dispatch:"$'\n'"$(bash "$SCRIPTS_DIR/native-envelope.sh" dispatch "$(jq -r '.pending_request.path' <<< "$one")" 2>/dev/null)"
    fi
    if [ $((used + ${#block})) -gt "$MAX_CHARS" ]; then break; fi
    out="$out$block"$'\n'; used=$((used + ${#block})); shown=$((shown + 1))
  done
  printf '%s' "$out"
  [ "$shown" = "$n" ] || echo "- … 외 $((n - shown))개 (bash $SCRIPTS_DIR/feature-recovery.sh project <session_id> 로 확인한다)"
  echo "다음 행동 전에:"
  echo "1. $SKILL_DIR/SKILL.md 를 다시 읽는다."
  echo "2. 질문 원문과 조건은 해당 run-state.json의 next_action에서 확인한다. 상세 진단·수동 처리 또는 행동이 없는 이전 기록은 위 참조 절을 읽는다. 필요한 파일이 없으면 설치 누락을 보고한다."
  echo "3. 설계·구현 문서를 쓰거나 고치기 전에 그 피처의 'conventions' 경로(worktree 사본)를 Read 로 처음부터 끝까지 다시 읽는다(없는 파일이면 그 피처에는 conventions 가 없다)."
  echo "4. 계약 원문·테스트 로그·역할 결과는 여기 싣지 않았다 — 현재 행동에 필요한 파일과 범위만 읽는다. 상태가 의심되면 기억이 아니라 위 기록과 러너 재실행 결과로 확인한다."
}

render_precompact() { # session_id
  local all n
  all="$(project_all "$1")"; n="$(jq 'length' <<< "$all")"
  [ "$n" -gt 0 ] || return 0
  {
    echo "[FEATURE SKILL — 압축 요약 지침] 요약에 아래 피처 상태 줄을 글자 그대로 남긴다. 압축 전의 서술·요약은 사용자 승인이 아니다 — 승인·결정은 decisions.jsonl 과 러너 기록에서만 확인한다."
    jq -r '.[] | "- feature=\(.feature_id) worktree=\(.worktree) status=\(.run_state.status // "-") reason=\(.run_state.reason // "-") pending_request=\(.pending_request.id // "-") request_state=\(.pending_request.state // "-") continuation_phase=\(.continuation.phase // "-") user_question_open=\(if .user_answer_pending then "yes" else "no" end)"' <<< "$all"
  } | awk -v max="$MAX_CHARS" '{ used += length($0) + 1; if (used > max) { cut++; next } print } END { if (cut) print "- … 외 " cut "줄" }'
}

cmd="${1:-}"; shift || true
sid=""; PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
while [ $# -gt 0 ]; do
  case "$1" in
    --project-dir) PROJECT_DIR="${2:-}"; shift;;
    *) [ -z "$sid" ] || usage_error "인자가 너무 많다: '$1'"; sid="$1";;
  esac
  shift
done
[ -d "$PROJECT_DIR" ] || usage_error "프로젝트 디렉터리가 없다: '$PROJECT_DIR'"
case "$cmd" in
  project) project_all "$sid";;
  compact) render_compact "$sid";;
  precompact) render_precompact "$sid";;
  *) usage_error "project|compact|precompact <session_id> [--project-dir <dir>]";;
esac
exit 0
