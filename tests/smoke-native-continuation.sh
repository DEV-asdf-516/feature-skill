#!/usr/bin/env bash
# =============================================================
# native 자동 재개(continuation) 스모크 (모델 호출 0회 — 실제 feature-run.sh + 훅 + scripts/native-continuation.sh, 훅 입력·Agent 전사 fixture)
# 파일 경로: tests/smoke-native-continuation.sh
# 사용법: bash tests/run-smokes.sh smoke-native-continuation
#
# 불변식: 결과가 준비된(RESULT_READY) 요청은 완료 알림·추가 사용자 입력·테스트의 러너 재실행 없이 런타임 감시자가 같은 피처의 일반 재개 명령으로 한 번 이어 간다.
#         알림·감시자·상태 기록이 실패하면 조용히 기다리지 않고 유한 시간 안에 원인과 함께 멈추며, 요청·결과를 재전송·원복하지 않는다.
# "메인 세션 + Claude Code" 는 sim_agent 가 흉내 낸다(tests/smoke-native-pipeline.sh 와 같은 fixture). 시간 설정은 짧게 줄인다(FEATURE_CONTINUATION_POLL_SEC=0.2 등).
# 사례
#   C1. R01·R02·R15·R16 — 첫 실행 한 번 뒤 검증자×2·워커·리뷰어 R1·수정자·리뷰어 R2(SendMessage 재개) → DONE. 테스트 재실행 0회, 요청·소비 각 1회, 깨우기 훅 exit 2.
#   C2. 대조군 — manual 이면 같은 결과가 소비되지 않는다(C1 의 진행이 감시자 덕임을 확인).
#   C3. R03·R04 — RESULT_READY 뒤 시작한 감시자, 늦은·중복 이벤트.
#   C4. R17·R05 — 캡처 전 재실행(같은 요청·같은 감시자), 늦은 캡처 뒤 자동 재개, 수동 재실행과의 경쟁.
#   C5. R08 — 캡처 뒤 요청 state 기록 실패 → 거짓 CAPTURED 없음, CAPTURE_STATE_INCONSISTENT 로 유한 중단.
#   C6. R06·R09·R11·R12·R13·R14 — 대기 상한·미dispatch 진단·다음 입력 알림·취소·세션 종료·감시자 상실·교차 세션·기록 없는 dispatch.
#   C7. 감시자 시작 실패 → dispatch 안내 없이 NATIVE_CONTINUATION_UNAVAILABLE.
#   C8. R05 — 결과 준비 때 다른 러너가 락을 쥐면 재개 없이 기다렸다가 락이 풀리면 1회 재개(경합을 횟수로 포기하지 않는다).
#   C9. R27 — 재개 러너의 환경은 처음 실행이 받은 값(러너가 export 로 바꾼 FEATURE_PROJECT_ROOT 등을 물려받지 않는다).
#   C10. 깨우기 exit 2 는 전달 확인이 아니다 — 다음 입력 알림이 한 번 더 보여 주고, 다음 요청이 dispatch 됐으면(전달 확인) 건너뛴다.
#   C11. 훅은 감시 기록을 쓰지 않는다(전달 흔적은 .wake.json/.notice.json) — 감시자 기록과 읽기-수정-쓰기 경쟁이 없다.
#   C12. 락 대기(RESUMING) 중 취소 → 락이 풀려도 재개하지 않는다(CANCELLED, 요청 RESULT_READY 보존).
#   C13. 원본 색인 실패 → 감시자를 띄우지 않고 실패, 재시도·감시자 재사용(REUSED) 때 색인이 생긴다.
#   C14. --worktree(상대 경로)로 띄운 실행의 자동 재개는 같은 worktree 에서 뜬다(재개 인자 결속), 재개 러너는 락 뒤 요청을 대조한다.
#   C15. 재개 직전 확인을 통과한 뒤·러너를 띄우기 전 취소 → 실행 직전 재검사로 러너를 띄우지 않는다(CANCELLED), cancel 은 보장 불가를 안내한다.
#   C16. R28 — 설정 미지정 = auto, 전달 훅(깨우기·다음 입력 알림) 미등록이면 dispatch 전에 NATIVE_CONTINUATION_UNAVAILABLE, 등록 뒤 진행.
#   C17. 전달 envelope — NEXT_NATIVE(NEW·RESUME)의 dispatch 안내는 러너 출력과 바이트 동일·로그 꼬리 없음(C1 에서 실측), 누락·중복 깨우기·처리됨·동시 피처(C08),
#        종료 상태 보존(C09), 감시자 상실·대기 상한 envelope, FEATURE_DELIVERY_MODE=legacy 의 종전 문구.
# 실제 Claude Code 의 asyncRewake 유휴 세션 깨우기는 이 fixture 로 증명하지 않는다(훅의 exit 2·stderr 계약까지만 본다).
# =============================================================
set -u
# 픽스처를 만드는 재실행(run)은 수동 모드다. 자동 재개를 보는 실행만 RUN_MODE=auto 로 띄운다 — 그 뒤로는 테스트가 러너를 다시 부르지 않는다.
export FEATURE_CONTINUATION_POLL_SEC=0.2 FEATURE_WAKE_POLL_SEC=0.2
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-continuation-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/transcripts"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'cleanup_supervisors; rm -rf "$TMP"' EXIT
unset CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC WORKER_SESSION_ROTATE_INPUT_TOKENS
# 이 스모크를 띄운 바깥 feature-run.sh 가 export 한 값(targeted test 로 돌 때)을 물려받지 않는다 — 결과가 띄운 러너에 따라 달라지지 않게
unset FEATURE_NATIVE_DEFER_PRINT FEATURE_LIVE_TEE FEATURE_PROJECT_ROOT CONTRACT_FEATURE_ID
# 메인 Claude Code 프로세스 pid — 이 세션 안에서 돌리면 물려받는다. 남겨 두면 방금 만든 임시 agent 정의가 그 프로세스보다 새것이라 러너의 등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED)가 멈춘다. 그 게이트는 tests/smoke-native-agent-definitions.sh 가 본다
unset CLAUDE_PID
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$TMP/repo/.claude/hooks/" || fail "훅 복사 실패"
HOOK="$TMP/repo/.claude/hooks/feature_native_agent.sh"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
export CLI_LOG="$TMP/cli.log" MOCK_LOG="$TMP/calls.log"; : > "$CLI_LOG"; : > "$MOCK_LOG"
V="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
RV="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
for cli in claude codex; do
  printf '%s\n' '#!/usr/bin/env bash' "echo \"$cli \$*\" >> \"$CLI_LOG\"; exit 9" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"
done
printf '%s\n' '#!/usr/bin/env bash' "echo full-test >> \"$MOCK_LOG\"" > "$TMP/bin/full-test"; chmod +x "$TMP/bin/full-test"
sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=\"CHANGE_ME\"|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=\"CHANGE_ME\"|LINT_CMD=\"true\"|; \
  s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"native\"|; s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"claude-fable-5-2\"|; s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"claude-opus-5-5\"|; \
  s|^WORKER_MODEL=.*|WORKER_MODEL=\"claude-opus-5-5\"|; s|^REVIEWER_MODEL=.*|REVIEWER_MODEL=\"claude-sonnet-5-5\"|; s|^FIXER_MODEL=.*|FIXER_MODEL=\"claude-sonnet-5-5\"|; \
  s|^VALIDATOR_PROFILE=.*|VALIDATOR_PROFILE=\"none\"|; s|^FAST_CHECK_CMD=.*|FAST_CHECK_CMD=\"tools/check.sh\"|" "$CFG" && rm -f "$CFG.bak"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src tools && printf 'line 1\nline 2\n' > src/a.txt
# 프로젝트 빠른 검사: src/a.txt 에 금지 토큰(BAD)이 있으면 규칙 위반(exit 1 + 진단), 없으면 통과. 읽기 전용이다.
cat > tools/check.sh <<'EOS'
#!/usr/bin/env bash
if grep -n 'BAD' src/a.txt; then echo "[no-bad-token] src/a.txt: 금지 토큰"; exit 1; fi
exit 0
EOS
chmod +x tools/check.sh
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
source "$PROJECT_SRC/tests/contract-fixture.sh"
FID=smoke-native-continuation
export CONTRACT_FEATURE_ID="$FID"
printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
printf '%s\n' '#!/usr/bin/env bash' 'echo unit-test >> "$MOCK_LOG"' > "$TMP/bin/unit-test"; chmod +x "$TMP/bin/unit-test"
contract_fixture_json "$FID" IMPL "01-core:src/a.txt:$TMP/bin/unit-test" \
  | jq '.approach.decisions[0].evidence = [{kind:"FACT", path:"src/a.txt", start_line:1, end_line:2, fact:"The first two lines hold the widget answer."}]' > "$TMP/contract.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"   # DEC evidence = 리뷰어 라운드 참조 생략(P1)
DISP1=.agent-work/reviews/impl-attempt-01/fixer-dispositions-round-01.jsonl
FIX_ACCEPT="echo '{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"src/a.txt:L3\"}' >> $DISP1"

RUN=".claude/skills/feature/scripts/feature-run.sh"
ND="$TMP/repo/.agent-work/native-agent"
PASS_JSON="{\"schema_version\":$V,\"verdict\":\"PASS\",\"blocking_issues\":[]}"
DONE_JSON='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
APPROVE_JSON="{\"schema_version\":$RV,\"verdict\":\"APPROVE\",\"issues\":[]}"
issue() { # action category user_question options-json
  printf '{"schema_version":%s,"verdict":"REQUEST_CHANGES","issues":[{"id":"R-01","action":"%s","category":"%s","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-001"],"code_refs":["src/a.txt:L1-L1"],"reachable_scenario":"","impact":"i","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"%s","options":%s}]}' "$RV" "$1" "$2" "$3" "$4"
}
RC=0
run() { RC=0; FEATURE_NATIVE_CONTINUATION="${RUN_MODE:-manual}" bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_get() { jq -r "$1" "$(req_file)"; }
req_count() { ls "$ND/requests"/*.json 2>/dev/null | wc -l | tr -d ' '; }

# 실제 Claude Code 와 같이 도구 호출마다 tool_use_id 가 다르고, dispatch 직후 PostToolUse(실측 응답 모양)가 온다 — 기본 경로는 DISPATCHING → DISPATCHED → RESULT_READY 다.
# SIM_DENY(거부 사유): 이 스킬의 훅은 통과시켰지만 다른 PreToolUse 훅이 같은 호출을 거부했다 — 메인 전사에 거부 결과만 남고 Agent 는 실행되지 않는다.
SIM_OUT=""; SIM_LAST_AGENT=""; SIM_SEQ=0; SIM_TU=""
MAIN_TR="$TMP/transcripts/main-sess-main.jsonl"; mkdir -p "$TMP/transcripts"; : > "$MAIN_TR"
sim_agent() { # report-text   환경: SIM_SIDE(Agent 부작용 명령) SIM_DENY SIM_COMPACT(전사에 컨텍스트 압축 기록)
  local req report="$1" prompt aid tr model effort intent tool
  req="$(req_file)"; intent="$(jq -r '.session_intent' "$req")"
  SIM_SEQ=$((SIM_SEQ + 1)); SIM_TU="toolu_sim_$SIM_SEQ"
  if [ "$intent" = RESUME ]; then
    tool=SendMessage
    SIM_OUT="$(jq -n --arg to "$(jq -r '.resume_agent_id' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$SIM_TU" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"SendMessage", tool_use_id:$tu, tool_input:{to:$to, message:$p}}' | "$HOOK")"
  else
    tool=Agent
    SIM_OUT="$(jq -n --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$SIM_TU" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"Agent", tool_use_id:$tu, tool_input:{subagent_type:$t, description:"sim", prompt:$p}}' | "$HOOK")"
  fi
  [ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || { echo "sim: dispatch 거부됨: $SIM_OUT" >&2; return 1; }
  prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput | (.prompt // .message)')"
  aid="$(jq -r '.resume_agent_id // empty' "$req")"; [ -n "$aid" ] || aid="agent$RANDOM$RANDOM"
  SIM_LAST_AGENT="$aid"; tr="$TMP/transcripts/agent-$aid.jsonl"
  model="$(jq -r '.model' "$req")"; effort="$(jq -r '.effort' "$req")"
  [ "$(jq -r '.state' "$req")" = DISPATCHING ] || { echo "sim: PreToolUse 뒤 state 가 DISPATCHING 이 아님($(jq -r '.state' "$req"))" >&2; return 1; }
  if [ -n "${SIM_DENY:-}" ]; then
    jq -nc --arg tu "$SIM_TU" --arg t "$SIM_DENY" '{type:"user", sessionId:"sess-main", toolDenialKind:"permission-rule",
      permissionDecision:{decision:"reject", source:"hook", reasonType:"hook", reasonCode:"hook:PreToolUse"}, toolUseResult:("Error: " + $t),
      message:{role:"user", content:[{type:"tool_result", is_error:true, tool_use_id:$tu, content:$t}]}}' >> "$MAIN_TR"
    return 0
  fi
  if [ "$tool" = Agent ]; then
    jq -n --arg tu "$SIM_TU" --arg a "$aid" --arg m "$model" --argjson i "$(printf '%s' "$SIM_OUT" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:$i, tool_response:{isAsync:true, status:"async_launched", agentId:$a, resolvedModel:$m, canContinueAgent:true}}' | "$HOOK"
  else
    jq -n --arg tu "$SIM_TU" --arg a "$aid" --argjson i "$(printf '%s' "$SIM_OUT" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"SendMessage", tool_use_id:$tu, tool_input:$i, tool_response:{success:true, message:("Resuming agent " + $a), resumedAgentId:$a, revivedAgentId:$a}}' | "$HOOK"
  fi
  [ "$(jq -r '.state' "$req")" = DISPATCHED ] || { echo "sim: PostToolUse 뒤 state 가 DISPATCHED 가 아님($(jq -r '.state' "$req"))" >&2; return 1; }
  [ -z "${SIM_SIDE:-}" ] || ( eval "$SIM_SIDE" )
  { if [ "$tool" = SendMessage ]; then
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", isMeta:true, agentId:$a, sessionId:"sess-main", message:{role:"user", content:("The coordinator sent a message while you were working:\n" + $p + "\n" + "\n\nAddress this before completing your current task.")}}'
    else
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", agentId:$a, sessionId:"sess-main", message:{role:"user", content:$p}}'
    fi
    [ -z "${SIM_COMPACT:-}" ] || jq -nc --arg a "$aid" '{type:"system", subtype:"compact_boundary", agentId:$a, sessionId:"sess-main", compactMetadata:{trigger:"auto", preTokens:150000}}'
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg r "$report" --arg n "$RANDOM" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m-" + $a + "-" + $n), model:$m, stop_reason:"tool_use", usage:{input_tokens:5, cache_read_input_tokens:2000, cache_creation_input_tokens:0, output_tokens:70}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
  } >> "$tr"
  SIM_STOP_ARGS=("$aid" "$(jq -r '.agent_definition' "$req")" "$tr")
  [ -z "${SIM_NO_STOP:-}" ] || return 0
  sim_stop
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}
sim_stop() { # 마지막 sim_agent 의 SubagentStop
  jq -n --arg a "${SIM_STOP_ARGS[0]}" --arg t "${SIM_STOP_ARGS[1]}" --arg tp "${SIM_STOP_ARGS[2]}" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
}
expect_req() { # role slot-suffix intent name   (slot = ROLE|<suffix>)
  [ "$RC" = 42 ] || fail "$4: exit 42 가 아님 (rc $RC, status $(status) / $(reason))"
  [ "$(req_get '.slot')" = "$1|$2" ] || fail "$4: 요청의 호출 지점이 다름: $(req_get '.slot') (기대 $1|$2)"
  [ "$(req_get '.session_intent')" = "$3" ] || fail "$4: session_intent 가 $3 가 아님: $(req_get '.session_intent')"
}
reset_pipeline_state() {
  cd "$TMP/repo" || exit 1
  git checkout -q -- src
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/*.lock.json .agent-work/worker-baseline.tree .agent-work/worker-result.json .agent-work/review-impl.json \
    .agent-work/approved.fingerprint .agent-work/reviews/impl-attempt-* .agent-work/reviews/invalid-review.json .agent-work/.session-* .agent-work/worker-session.json .agent-work/usage.jsonl \
    .agent-work/check-fix* .agent-work/fast-check .agent-work/doc-gap-resume.json .agent-work/notify-done.sent .agent-work/post-run-report.json .agent-work/state.json .agent-work/worker-handoff.json \
    .agent-work/last-worker-usage-label .agent-work/review-escalation-resume.json .agent-work/review-resolutions.jsonl .agent-work/review-resolution.guard.json .agent-work/reviews/review-escalations "$ND"
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
  : > "$MOCK_LOG"; : > "$CLI_LOG"
}
to_reviewer_r1() {
  reset_pipeline_state
  run; expect_req WORKER "01-core|worker" NEW "$1/워커"
  SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "$1: 워커 dispatch 실패"
  run; expect_req REVIEWER "|impl-review-a01-round-01" NEW "$1/리뷰어 R1"
}


# ---------------- 자동 재개 관측 헬퍼 ----------------
rid_now() { req_get '.request_id'; }
rec_of() { printf '%s' "$ND/continuation/$1.json"; }
phase_of() { jq -r '.phase // ""' "$(rec_of "$1")" 2>/dev/null; }
outcome_of() { jq -r '.outcome.code // ""' "$(rec_of "$1")" 2>/dev/null; }
wait_phase() { # rid regex name [timeout-sec]
  local i=0 lim=$(( ${4:-40} * 10 ))
  until phase_of "$1" | grep -qE "^($2)$"; do
    i=$((i + 1)); [ "$i" -lt "$lim" ] || fail "$3: 감시 기록이 ${4:-40}s 안에 $2 가 되지 않음(phase '$(phase_of "$1")', outcome '$(outcome_of "$1")') — $(cat "${ND}/continuation/$1.supervisor.log" 2>/dev/null | tail -5)"
    sleep 0.1
  done
}
SUP_PIDS_FILE="$TMP/supervisor-pids"; : > "$SUP_PIDS_FILE"
# pid 는 감시자가 끝난 뒤 다른 프로세스가 다시 쓸 수 있다 — 시작 시각까지 같을 때만 그 감시자로 본다
note_supervisor() { jq -r '.supervisor | select(.pid != null and (.lstart // "") != "") | "\(.pid) \(.lstart)"' "$(rec_of "$1")" >> "$SUP_PIDS_FILE" 2>/dev/null || true; }
same_supervisor() { [ -n "$1" ] && [ -n "$2" ] && [ "$(ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//')" = "$2" ]; } # pid lstart
cleanup_supervisors() { local p l; while read -r p l; do ! same_supervisor "$p" "$l" || kill "$p" 2>/dev/null; done < "$SUP_PIDS_FILE" 2>/dev/null; return 0; }
supervisors_alive() { local p l n=0; while read -r p l; do ! same_supervisor "$p" "$l" || n=$((n + 1)); done < "$SUP_PIDS_FILE"; echo "$n"; }
printf '%s %s\n' "$$" 'Thu Jan  1 00:00:00 1970' > "$SUP_PIDS_FILE"; cleanup_supervisors
[ "$(supervisors_alive)" = 0 ] || fail "감시자 정리: 같은 pid 를 다시 쓰는 다른 프로세스를 감시자로 봄"
: > "$SUP_PIDS_FILE"
post_payload() { # rid → 그 요청의 dispatch 를 실행한 PostToolUse 페이로드(깨우기 훅 입력)
  local r; r="$ND/requests/$1.json"
  jq -n --arg tool "$( [ "$(jq -r '.session_intent' "$r")" = RESUME ] && echo SendMessage || echo Agent)" --arg line "$(jq -r '.dispatch_line' "$r")" --arg sid "${2:-sess-main}" \
    '{hook_event_name:"PostToolUse", session_id:$sid, tool_name:$tool, tool_use_id:"toolu_wake", tool_input:{prompt:$line, message:$line}, tool_response:{}}'
}
WAKE="$TMP/repo/.claude/hooks/feature_native_wake.sh"; NOTICE="$TMP/repo/.claude/hooks/feature_continuation_notice.sh"
cp "$PROJECT_SRC/.claude/hooks/feature_native_wake.sh" "$PROJECT_SRC/.claude/hooks/feature_continuation_notice.sh" "$TMP/repo/.claude/hooks/" || fail "훅 복사 실패"
# 자동 재개는 전달 훅 등록을 시작 조건으로 본다 — 저장소가 배포하는 설정 그대로 쓴다(등록 형태가 바뀌면 여기서 드러난다)
cp "$PROJECT_SRC/.claude/settings.json" "$TMP/repo/.claude/settings.json" || fail "설정 복사 실패"
mk_origin() { mkdir -p "$1/.claude/hooks" && cp "$TMP/repo/.claude/settings.json" "$1/.claude/" && cp "$WAKE" "$NOTICE" "$1/.claude/hooks/"; }
reqs_of_role() { cat "$ND"/requests/*.json 2>/dev/null | jq -r '.role' | grep -c "^$1$" || true; }

# R29: 자동 재개(감시자·재개 러너·훅)는 1회용 승인 플래그를 만들지도 쓰지도 않는다 — 미끼 플래그가 끝까지 그대로여야 한다
printf 'decoy\n' > "$TMP/repo/.claude/ALLOW_COMMIT"; printf 'decoy\n' > "$TMP/repo/.claude/ALLOW_RESTORE"
# ================= C1. R01·R02·R16 — 첫 실행 한 번 뒤 검증자×2 → 워커 → 리뷰어 R1 → 수정자 → 리뷰어 R2(SendMessage 재개) → DONE 까지 테스트의 재실행 0회 =================
RUN_MODE=auto run; expect_req VALIDATOR "|design-validator-round-01" NEW "C1/design 검증자"
r1="$(rid_now)"; wait_phase "$r1" WAIT_NATIVE "C1/감시 시작"; note_supervisor "$r1"
grep -q 'STARTED request=' "$TMP/run.log" || fail "C1: 러너 출력에 감시자 시작 기록이 없음"
grep -q '자동으로 재개한다' "$TMP/run.log" && ! grep -q '완료 알림(또는 foreground 완료)을 받은 뒤 같은 feature-run 명령을 재실행' "$TMP/run.log" \
  || fail "C1: dispatch 안내가 자동 재개 대신 완료 알림 뒤 재실행을 요구함"
[ "$(grep -n 'STARTED request=' "$TMP/run.log" | head -1 | cut -d: -f1)" -lt "$(grep -n 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" | head -1 | cut -d: -f1)" ] \
  || fail "C1: 감시자 시작 확인보다 dispatch 한 줄이 먼저 출력됨"
"$WAKE" < <(post_payload "$r1") 2> "$TMP/wake1.err" & wake_pid=$!
sim_agent "$PASS_JSON" || fail "C1: design 검증자 dispatch 실패"
wait_phase "$r1" "TERMINAL|STOPPED" "C1/design 검증자 결과 뒤 자동 재개"
[ "$(outcome_of "$r1")" = NEXT_NATIVE ] || fail "C1: design 검증자 뒤 자동 재개 결과가 NEXT_NATIVE 가 아님: $(jq -c '.outcome' "$(rec_of "$r1")")"
jq -e '(.resume.started_epoch - .resume.observed_ready_epoch) <= 10 and .resume.attempt == 1 and .resume.argv == []' "$(rec_of "$r1")" >/dev/null \
  || fail "C1: RESULT_READY → 재개 시작이 10s 를 넘거나 재개가 두 번 / 인자 변경: $(jq -c '.resume' "$(rec_of "$r1")")"
wait "$wake_pid"; wrc=$?
[ "$wrc" = 2 ] && grep -q 'NEXT_NATIVE' "$TMP/wake1.err" && grep -q 'FEATURE-NATIVE-DISPATCH .*impl\|FEATURE-NATIVE-DISPATCH' "$TMP/wake1.err" \
  || fail "C1: 깨우기 훅이 exit 2 + 다음 dispatch 를 전달하지 않음 (rc $wrc): $(head -5 "$TMP/wake1.err")"
# C07: NEXT_NATIVE envelope — 헤더·다음 요청 값·도구 인자·dispatch 한 줄이 재개 러너의 exit 42 출력과 바이트 동일, 러너 로그 꼬리·native-agent.md 지시 없음
check_next_envelope() { # rid text name tool
  local r="$1" t runner_disp env_disp
  t="$(printf '%s\n' "$2" | sed -n '/^\[FEATURE-ENVELOPE v1\]/,$p')"
  runner_disp="$(sed -n '/^\[NATIVE_AGENT_REQUIRED\]/,/^  금지:/p' "$ND/continuation/$r.runner.log" | sed 1d)"
  env_disp="$(printf '%s\n' "$t" | sed -n '/^  메인 Claude Code 가 할 일:/,/^  금지:/p')"
  printf '%s\n' "$t" | head -1 | grep -qF "[FEATURE-ENVELOPE v1] id=$r:$(jq -r .generation "$(rec_of "$r")"):NEXT_NATIVE feature=$FID worktree=" \
    && printf '%s' "$t" | grep -qF "다음 요청: $(rid_now) state PREPARED — role $(req_get .role) / model $(req_get .model) / effort $(req_get .effort) / intent $(req_get .session_intent) / owner session sess-main" \
    && [ -n "$runner_disp" ] && [ "$env_disp" = "$runner_disp" ] && [ "$env_disp" = "$(bash .claude/skills/feature/scripts/native-envelope.sh dispatch "$(req_file)")" ] \
    && printf '%s' "$env_disp" | grep -qF "$4 도구를 정확히 한 번 호출한다" && printf '%s\n' "$env_disp" | grep -qxF "    $(req_get .dispatch_line)" \
    && ! printf '%s' "$t" | grep -q 'native-agent\.md\|\[feature-run\]\|러너 출력\|^\[SKILL REFERENCE\]' \
    || fail "$3: NEXT_NATIVE envelope 이 러너 dispatch 안내와 다르거나 로그 꼬리·참조 문서 지시를 실음: $t"
}
check_next_envelope "$r1" "$(cat "$TMP/wake1.err")" "C1(C07/NEW 깨우기)" Agent
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
[ "$(printf '%s\n' "$notice_out" | sed -n '/^\[FEATURE-ENVELOPE v1\]/,/^  기록:/p')" = "$(cat "$TMP/wake1.err")" ] && printf '%s' "$notice_out" | grep -q '깨우기 전달 시도됨' \
  || fail "C1(C07/알림): 다음 입력 알림이 깨우기와 같은 envelope(시도 표시)이 아님: $notice_out // $(cat "$TMP/wake1.err")"
check_next_envelope "$r1" "$notice_out" "C1(C07/NEW 알림)" Agent
expect_req_auto() { # role slot intent name — 자동 재개가 만든 현재 pending
  [ "$(req_get '.slot')" = "$1|$2" ] && [ "$(req_get '.session_intent')" = "$3" ] && [ "$(req_get '.state')" = PREPARED ] \
    || fail "$4: 자동 재개 뒤 pending 이 기대와 다름: $(req_get '.slot') $(req_get '.session_intent') $(req_get '.state')"
}
expect_req_auto VALIDATOR "|impl-validator-round-01" NEW "C1/impl 검증자"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C1/impl 감시"; note_supervisor "$r2"
sim_agent "$PASS_JSON" || fail "C1: impl 검증자 dispatch 실패"
wait_phase "$r2" "TERMINAL|STOPPED" "C1/impl 검증자 뒤"; [ "$(outcome_of "$r2")" = NEXT_NATIVE ] || fail "C1: impl 뒤 NEXT_NATIVE 아님: $(outcome_of "$r2")"
expect_req_auto WORKER "01-core|worker" NEW "C1/워커"
r3="$(rid_now)"; wait_phase "$r3" WAIT_NATIVE "C1/워커 감시"; note_supervisor "$r3"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "C1: 워커 dispatch 실패"
wait_phase "$r3" "TERMINAL|STOPPED" "C1/워커 뒤"; [ "$(outcome_of "$r3")" = NEXT_NATIVE ] || fail "C1: 워커 뒤 NEXT_NATIVE 아님: $(jq -c '.outcome' "$(rec_of "$r3")")"
expect_req_auto REVIEWER "|impl-review-a01-round-01" NEW "C1/리뷰어 R1"
r4="$(rid_now)"; wait_phase "$r4" WAIT_NATIVE "C1/리뷰어 감시"; note_supervisor "$r4"
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C1: 리뷰어 R1 dispatch 실패"; reviewer_agent="$SIM_LAST_AGENT"
wait_phase "$r4" "TERMINAL|STOPPED" "C1/리뷰어 R1 뒤"; expect_req_auto FIXER "|impl-fix-a01-round-01" NEW "C1/수정자"
# R15: 수정자 → 리뷰어 전환에서 완료 알림 영구 누락(테스트는 알림도 재실행도 보내지 않는다)
r5="$(rid_now)"; wait_phase "$r5" WAIT_NATIVE "C1/수정자 감시"; note_supervisor "$r5"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C1: 수정자 dispatch 실패"
wait_phase "$r5" "TERMINAL|STOPPED" "C1/수정자 뒤"; [ "$(outcome_of "$r5")" = NEXT_NATIVE ] || fail "C1(R15): 수정자 뒤 다음 리뷰 요청이 자동으로 발행되지 않음: $(jq -c '.outcome' "$(rec_of "$r5")")"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C1/리뷰어 R2"
[ "$(req_get '.resume_agent_id')" = "$reviewer_agent" ] || fail "C1: 리뷰어 R2 가 같은 Agent 재개가 아님"
"$WAKE" < <(post_payload "$r5") 2> "$TMP/wake5.err"; wrc=$?
[ "$wrc" = 2 ] || fail "C1(C07/RESUME): 끝난 감시의 깨우기가 exit 2 가 아님 ($wrc)"
check_next_envelope "$r5" "$(cat "$TMP/wake5.err")" "C1(C07/RESUME 깨우기)" SendMessage
printf '%s' "$(cat "$TMP/wake5.err")" | grep -qF "to: $reviewer_agent " || fail "C1(C07/RESUME): SendMessage 대상이 결속된 리뷰어가 아님"
# R16: SendMessage 재개 → hand-back 캡처 → 사용자 입력 0회로 결과 소비
r6="$(rid_now)"; wait_phase "$r6" WAIT_NATIVE "C1/리뷰어 R2 감시"; note_supervisor "$r6"
sim_agent "$APPROVE_JSON" || fail "C1: 리뷰어 R2 dispatch 실패"
wait_phase "$r6" "TERMINAL|STOPPED" "C1/리뷰어 R2 뒤"
[ "$(outcome_of "$r6")" = RUNNER_EXIT_0 ] && [ "$(status)" = DONE ] || fail "C1(R16): 리뷰어 R2 결과가 자동 소비돼 DONE 이 되지 않음: $(jq -c '.outcome' "$(rec_of "$r6")") / $(status)"
roles="$(jq -sr '[.[] | .role] | group_by(.) | map("\(.[0])=\(length)") | join(",")' .agent-work/usage.jsonl)"
[ "$roles" = "FIXER=1,REVIEWER=2,VALIDATOR=2,WORKER=1" ] || fail "C1: 역할별 소비 수가 다름(중복 소비·누락): $roles"
[ "$(find "$ND/requests" -name "*.json" | wc -l | tr -d ' ')" = 6 ] || fail "C1: 요청 수가 6 이 아님(중복 요청): $(ls "$ND"/requests/)"
for r in "$r1" "$r2" "$r3" "$r4" "$r5" "$r6"; do [ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C1: $r 가 두 번 이상 재개됨"; done
[ ! -s "$CLI_LOG" ] || fail "C1: CLI 가 불림: $(cat "$CLI_LOG")"
sleep 0.5; [ "$(supervisors_alive)" = 0 ] || fail "C1: 끝난 감시자가 남아 있음"
pass "C1. R01·R02·R15·R16 — 테스트 재실행 0회(첫 실행 1회)로 6개 요청이 각 1회 dispatch·1회 자동 재개, 다음 요청 발행·DONE, 깨우기 훅 exit 2 로 다음 dispatch 전달, 고아 감시자 없음"

# ================= C2. 대조군 — 자동 재개를 끄면(manual) 같은 결과가 소비되지 않는다 =================
to_reviewer_r1 C2
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C2: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C2/수정자"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C2: 수정자 dispatch 실패"
sleep 2
[ "$(req_get '.slot')" = "FIXER||impl-fix-a01-round-01" ] && [ "$(req_get '.state')" = RESULT_READY ] && [ ! -e "$(rec_of "$(rid_now)")" ] \
  || fail "C2: manual 인데 결과가 소비됨 — C1 의 진행이 감시자 덕인지 가릴 수 없다"
pass "C2. 대조군 — FEATURE_NATIVE_CONTINUATION=manual 이면 RESULT_READY 가 2s 동안 그대로(감시 기록 없음)"

# ================= C3. R03·R04 — 감시자가 RESULT_READY 뒤에 시작 / 중복·늦은 이벤트 =================
fixer_req="$(req_file)"; r="$(rid_now)"
bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$fixer_req" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" > "$TMP/start.log" 2>&1 || fail "C3: 늦은 감시자 시작 실패: $(cat "$TMP/start.log")"
note_supervisor "$r"
wait_phase "$r" "TERMINAL|STOPPED" "C3/늦은 감시자"; [ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C3(R03): 시작 전에 기록된 RESULT_READY 를 재개하지 않음: $(outcome_of "$r")"
n="$(ls "$ND"/requests/*.json | wc -l | tr -d ' ')"
sim_stop   # 같은 Agent 의 늦은·중복 SubagentStop
jq -n --arg tu "$SIM_TU" --arg a "$SIM_LAST_AGENT" '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:{prompt:("FEATURE-NATIVE-REQUEST " + $ARGS.named.req)}, tool_response:{isAsync:true, status:"async_launched", agentId:$a}}' --arg req "$fixer_req" | "$HOOK" >/dev/null
[ "$(jq -r '.state' "$fixer_req")" = CONSUMED ] && [ "$(ls "$ND"/requests/*.json | wc -l | tr -d ' ')" = "$n" ] || fail "C3(R04): 늦은 이벤트가 소비된 요청을 바꾸거나 요청을 늘림"
bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$fixer_req" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" > "$TMP/start.log" 2>&1 \
  && fail "C3(R04): 소비된 요청에 감시자가 다시 시작됨"
[ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C3: 같은 결과가 두 번 재개됨"
pass "C3. R03·R04 — RESULT_READY 뒤에 시작한 감시자도 영속 state 로 재개, 늦은 SubagentStop·PostToolUse 는 소비된 요청·요청 수를 바꾸지 않고 재감시도 거부"

# ================= C4. R17·R05 — hand-back 전 재실행(같은 요청 42, 감시자 재사용) → 늦은 캡처 → 자동 재개, 수동 재실행과의 경쟁 =================
to_reviewer_r1 C4
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C4: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C4/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C4/감시"; note_supervisor "$r"; sup1="$(jq -r '.supervisor.pid' "$(rec_of "$r")")"
SIM_NO_STOP=1 SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C4: 수정자 dispatch 실패"
[ "$(req_get '.state')" = DISPATCHED ] || fail "C4: 전제 — SubagentStop 전 state 가 DISPATCHED 가 아님"
RUN_MODE=auto run   # hand-back 을 보고 캡처 전에 재실행
[ "$RC" = 42 ] && [ "$(rid_now)" = "$r" ] && grep -q 'REUSED request=' "$TMP/run.log" && [ "$(jq -r '.supervisor.pid' "$(rec_of "$r")")" = "$sup1" ] \
  || fail "C4(R17): 캡처 전 재실행이 같은 요청·같은 감시자를 유지하지 않음 (rc $RC): $(grep CONTINUATION "$TMP/run.log")"
sim_stop
( run ) & manual_pid=$!   # R05: 결과 준비 직후 수동 재실행이 감시자와 경쟁한다
wait "$manual_pid"
wait_phase "$r" "TERMINAL|STOPPED" "C4/경쟁 뒤"
case "$(outcome_of "$r")" in NEXT_NATIVE|CONSUMED_ELSEWHERE) ;; *) fail "C4(R05): 경쟁 뒤 감시 결과가 다름: $(jq -c '.outcome' "$(rec_of "$r")")";; esac
[ "$(reqs_of_role FIXER)" = 1 ] && [ "$(cat "$ND"/requests/*.json | jq -r 'select(.role=="REVIEWER") | .slot' | grep -c 'round-02')" = 1 ] \
  && [ "$(jq -sr '[.[] | select(.role=="FIXER")] | length' .agent-work/usage.jsonl)" = 1 ] \
  || fail "C4(R05): 수동 재실행과 감시자가 같은 결과를 두 번 소비하거나 다음 요청을 두 번 만듦"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C4/리뷰어 R2"
pass "C4. R17·R05 — 캡처 전 재실행은 같은 요청 42 + 같은 감시자(REUSED), 늦은 캡처 뒤 자동 재개; 수동 재실행과 경쟁해도 소비·다음 요청 각 1회"

# ================= C5. R08 — 캡처 파일은 쓰였는데 요청 state 기록 실패 =================
to_reviewer_r1 C5
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C5: 리뷰어 R1 dispatch 실패"
FEATURE_CONTINUATION_CAPTURE_DIAG_SEC=1 RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C5/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C5/감시"; note_supervisor "$r"
SIM_NO_STOP=1 SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C5: 수정자 dispatch 실패"
mkdir -p "$TMP/failjq"   # 훅이 RESULT_READY 를 쓰는 jq 호출만 실패시키는 shim(디스크 포화·권한 오류 대역)
printf '%s\n' '#!/usr/bin/env bash' 'for a in "$@"; do case "$a" in *RESULT_READY*) exit 1;; esac; done' "exec $(command -v jq) \"\$@\"" > "$TMP/failjq/jq"; chmod +x "$TMP/failjq/jq"
PATH="$TMP/failjq:$PATH" sim_stop
[ -f "$ND/results/$r.capture.json" ] && [ "$(req_get '.state')" = DISPATCHED ] || fail "C5: 전제 — 캡처만 있고 state 가 DISPATCHED 여야 함($(req_get '.state'))"
grep -q '"reason":"CAPTURE_STATE_WRITE_FAILED"' "$ND/hook-trace.jsonl" && ! jq -se --arg r "$fixer_req" 'any(.[]; .reason=="CAPTURED" and (.request|endswith("'"$r"'.json")))' "$ND/hook-trace.jsonl" >/dev/null \
  || fail "C5(R08): 상태 기록 실패가 CAPTURED 로 기록되거나 흔적이 없음"
wait_phase "$r" STOPPED "C5/불일치 진단" 10
[ "$(outcome_of "$r")" = CAPTURE_STATE_INCONSISTENT ] && [ "$(req_get '.state')" = DISPATCHED ] && [ "$(reqs_of_role FIXER)" = 1 ] \
  || fail "C5(R08): 캡처·state 불일치가 유한 중단되지 않거나 자동 수용됨: $(outcome_of "$r") / $(req_get '.state')"
pass "C5. R08 — 캡처 뒤 state 기록 실패: 훅은 CAPTURED 대신 CAPTURE_STATE_WRITE_FAILED, 감시자는 CAPTURE_DIAG 안에 CAPTURE_STATE_INCONSISTENT 로 멈춤(자동 수용·재호출 없음)"

# ================= C6. R06·R09·R11·R12·R13·R14 — 대기 상한·진단·취소·세션 종료·감시자 상실·전달 경로 =================
to_reviewer_r1 C6
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C6: 리뷰어 R1 dispatch 실패"
FEATURE_NATIVE_WAIT_MAX_SEC=3 FEATURE_CONTINUATION_DISPATCH_DIAG_SEC=1 RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C6/수정자"
r="$(rid_now)"; note_supervisor "$r"
wait_phase "$r" STOPPED "C6/대기 상한" 15
[ "$(outcome_of "$r")" = NATIVE_WAIT_TIMEOUT ] && jq -e 'any(.diagnostics[]; .code=="DISPATCH_NOT_STARTED")' "$(rec_of "$r")" >/dev/null && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C6(R12): 대기 상한·미dispatch 진단이 다르거나 요청이 바뀜: $(jq -c '{outcome, diagnostics}' "$(rec_of "$r")")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main", prompt:"x"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q "$r" && printf '%s' "$notice_out" | grep -q NATIVE_WAIT_TIMEOUT || fail "C6(R11): 다음 입력 알림에 대기 상한 결과가 없음: $notice_out"
[ -z "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" ] || fail "C6: 같은 결과를 두 번 알림"
[ -z "$(jq -n '{hook_event_name:"SessionStart", session_id:"sess-other"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" ] || fail "C6: 이미 알린 결과를 다른 세션 시작에 다시 알림"
# R14 취소: 같은 요청을 다시 감시(새 세대) → cancel
RUN_MODE=auto run; [ "$RC" = 42 ] && [ "$(rid_now)" = "$r" ] || fail "C6: 재실행이 같은 요청 42 가 아님"
wait_phase "$r" WAIT_NATIVE "C6/새 세대"; note_supervisor "$r"
bash .claude/skills/feature/scripts/native-continuation.sh cancel --dir "$ND" "$r" >/dev/null || fail "C6: cancel 실패"
wait_phase "$r" STOPPED "C6/취소" 10; [ "$(outcome_of "$r")" = CANCELLED ] && [ "$(req_get '.state')" = PREPARED ] || fail "C6(R14): 취소가 CANCELLED 로 끝나지 않음: $(outcome_of "$r")"
# R14 세션 종료: 메인 Claude Code 프로세스(CLAUDE_PID)가 끝나면 진행 의사로 보지 않는다
sleep 600 & fake_claude=$!
CLAUDE_PID="$fake_claude" RUN_MODE=auto run; [ "$RC" = 42 ] || fail "C6: CLAUDE_PID 재실행이 42 가 아님 (rc $RC, $(reason))"
wait_phase "$r" WAIT_NATIVE "C6/세션 감시"; note_supervisor "$r"
kill "$fake_claude"; wait "$fake_claude" 2>/dev/null
wait_phase "$r" STOPPED "C6/세션 종료" 10; [ "$(outcome_of "$r")" = OWNER_SESSION_GONE ] || fail "C6(R14): 세션 종료 뒤 감시가 OWNER_SESSION_GONE 이 아님: $(outcome_of "$r")"
# R09 감시자 상실: SIGKILL(정리 기회 없음) → 깨우기 훅·다음 입력 알림이 SUPERVISOR_LOST 를 알린다
RUN_MODE=auto run; wait_phase "$r" WAIT_NATIVE "C6/상실 전"; note_supervisor "$r"
read -r sup_pid sup_lstart <<< "$(tail -n 1 "$SUP_PIDS_FILE")"
[ "$sup_pid" = "$(jq -r '.supervisor.pid' "$(rec_of "$r")")" ] && same_supervisor "$sup_pid" "$sup_lstart" || fail "C6/상실 전: 끝낼 프로세스(pid $sup_pid)가 기록된 감시자가 아님"
kill -9 "$sup_pid"
sleep 2.2
FEATURE_WAKE_STALE_SEC=1 "$WAKE" < <(post_payload "$r") 2> "$TMP/wake-lost.err"; wrc=$?
[ "$wrc" = 2 ] && grep -q '사라졌다' "$TMP/wake-lost.err" || fail "C6(R09): 깨우기 훅이 감시자 상실을 알리지 않음 (rc $wrc): $(cat "$TMP/wake-lost.err")"
lost_id="id=$r:$(jq -r .generation "$(rec_of "$r")"):SUPERVISOR_LOST feature=$FID "
head -1 "$TMP/wake-lost.err" | grep -qF "[FEATURE-ENVELOPE v1] $lost_id" && grep -qF '요청 state PREPARED' "$TMP/wake-lost.err" \
  || fail "C6(R09): 깨우기의 감시자 상실이 SUPERVISOR_LOST envelope 이 아님: $(cat "$TMP/wake-lost.err")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | FEATURE_CONTINUATION_STALE_SEC=1 CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q '감시자가 사라졌다' && printf '%s' "$notice_out" | grep -qF "$lost_id" || fail "C6(R09): 다음 입력 알림에 감시자 상실 envelope 이 없음: $notice_out"
[ "$(req_get '.state')" = PREPARED ] || fail "C6: 감시자 상실 뒤 요청이 바뀜"
# R13 교차 세션·일반 Agent: 깨우지 않는다(무출력 exit 0)
"$WAKE" < <(post_payload "$r" sess-other) > "$TMP/w.out" 2>&1; wrc=$?
[ "$wrc" = 0 ] && [ ! -s "$TMP/w.out" ] || fail "C6(R13): 다른 세션의 dispatch 이벤트가 깨우기를 만듦 (rc $wrc)"
jq -n '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:"t", tool_input:{prompt:"general task"}, tool_response:{}}' | "$WAKE" > "$TMP/w.out" 2>&1; wrc=$?
[ "$wrc" = 0 ] && [ ! -s "$TMP/w.out" ] || fail "C6(R13): 일반 Agent 호출이 깨우기 훅에 걸림 (rc $wrc)"
# R11 감시 기록 없음: 이 요청은 자동 재개되지 않는다는 사실을 깨워서 알린다
mv "$(rec_of "$r")" "$TMP/rec.moved"
"$WAKE" < <(post_payload "$r") 2> "$TMP/w.err"; wrc=$?
[ "$wrc" = 2 ] && grep -q '감시 기록이 없다' "$TMP/w.err" || fail "C6(R11): 감시 기록 없는 dispatch 에 깨우기 경고가 없음 (rc $wrc)"
mv "$TMP/rec.moved" "$(rec_of "$r")"
pass "C6. R06·R09·R11·R12·R13·R14 — 대기 상한(요청 보존·미dispatch 진단)·다음 입력 알림 1회·취소·세션 종료·SIGKILL 감시자 상실(깨우기·알림)·교차 세션/일반 Agent 무간섭·기록 없는 dispatch 경고"

# ================= C7. 감시자를 띄우지 못하면 dispatch 안내 없이 멈춘다 =================
to_reviewer_r1 C7
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C7: 리뷰어 R1 dispatch 실패"
FEATURE_CONTINUATION_POLL_SEC=9 RUN_MODE=auto run
[ "$RC" = 2 ] && [ "$(reason)" = NATIVE_CONTINUATION_UNAVAILABLE ] && ! grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C7: 감시 준비 실패가 dispatch 전 NATIVE_CONTINUATION_UNAVAILABLE 이 아님 (rc $RC, $(reason))"
pass "C7. 감시자 시작 실패(잘못된 설정) → NEED_USER(NATIVE_CONTINUATION_UNAVAILABLE), dispatch 한 줄 미출력, 요청 PREPARED 보존"

# ================= C8. R05 — 결과 준비 때 다른 러너가 락을 쥐고 있으면 재개하지 않고 기다렸다가, 락이 풀리면 한 번 재개 =================
to_reviewer_r1 C8
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C8: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C8/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C8/감시"; note_supervisor "$r"
mkdir .agent-work/.runner.lock; sleep 4 & holder=$!; printf '%s\n' "$holder" > .agent-work/.runner.lock/pid
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C8: 수정자 dispatch 실패"
sleep 1.5
[ "$(phase_of "$r")" = RESUMING ] && [ "$(jq -r '.observed.waiting // ""' "$(rec_of "$r")")" = runner_lock ] && [ "$(req_get '.state')" = RESULT_READY ] && [ "$(jq -r '.resume.attempt // 0' "$(rec_of "$r")")" = 0 ] \
  || fail "C8: 락을 쥔 러너가 있는데 감시자가 기다리지 않음: $(jq -c '{phase, observed, resume}' "$(rec_of "$r")")"
wait "$holder"
wait_phase "$r" "TERMINAL|STOPPED" "C8/락 해제 뒤" 30
[ "$(outcome_of "$r")" = NEXT_NATIVE ] && [ "$(jq -r '.resume.attempt' "$(rec_of "$r")")" = 1 ] || fail "C8: 락 해제 뒤 한 번 재개되지 않음: $(jq -c '.outcome' "$(rec_of "$r")")"
expect_req_auto REVIEWER "|impl-review-a01-round-02" RESUME "C8/리뷰어 R2"
pass "C8. R05 — 결과 준비 때 다른 러너가 락을 쥐면 재개 없이 대기(RESUMING/runner_lock), 락이 풀리면 1회 재개해 다음 요청 발행"

# ================= C9. R27 — 재개 러너의 환경은 처음 실행이 받은 값이다(감시자를 띄운 러너가 export 로 바꾼 값이 아니다) =================
jq -e --arg fid "$FID" '(.launch_env | has("FEATURE_PROJECT_ROOT") and .FEATURE_PROJECT_ROOT == null and .CONTRACT_FEATURE_ID == $fid and .FEATURE_NATIVE_DEFER_PRINT == null)
    and (.launch_env_names | type == "array" and any(. == "PATH") and (any(. == "RUN_TAG" or . == "NATIVE_WORKER_SITE") | not))' "$(rec_of "$r")" >/dev/null \
  || fail "C9: 러너가 처음 받은 환경(FEATURE_PROJECT_ROOT 없음, 이 스모크가 export 한 CONTRACT_FEATURE_ID, 호출 스택 임시 대입이 빠진 이름 목록)을 기록하지 않음(C8 기록): $(jq -c '{launch_env, names: (.launch_env_names | if type == "array" then map(select(test("^(PATH|RUN_TAG|NATIVE_WORKER_SITE)$"))) else . end)}' "$(rec_of "$r")" 2>&1)"
to_reviewer_r1 C9
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C9: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C9/수정자"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C9: 수정자 dispatch 실패"
r="$(rid_now)"
printf '%s\n' '#!/usr/bin/env bash' "env > \"$TMP/probe.env\"" 'exit 0' > "$TMP/probe-runner.sh"
names9="$(compgen -e | jq -Rsc 'split("\n") | map(select(. != ""))')"
RUN_TAG=leaked-tag FEATURE_PROJECT_ROOT=/decoy/repo CONTRACT_FEATURE_ID=wrong-feature bash .claude/skills/feature/scripts/native-continuation.sh start --dir "$ND" --request "$(req_file)" \
  --launch-root "$TMP/repo" --runner "$TMP/probe-runner.sh" --launch-env '{"FEATURE_PROJECT_ROOT":null,"CONTRACT_FEATURE_ID":"orig-feature"}' --launch-env-names "$names9" > "$TMP/start9.log" 2>&1 \
  || fail "C9: 감시자 시작 실패: $(cat "$TMP/start9.log")"
note_supervisor "$r"
wait_phase "$r" "TERMINAL|STOPPED" "C9/탐침 재개"
! grep -q '^FEATURE_PROJECT_ROOT=' "$TMP/probe.env" && ! grep -q '^RUN_TAG=' "$TMP/probe.env" && grep -qx 'CONTRACT_FEATURE_ID=orig-feature' "$TMP/probe.env" && grep -qx "FEATURE_CONTINUATION_PARENT=$r" "$TMP/probe.env" \
  || fail "C9: 재개 러너가 처음 실행의 환경이 아니라 감시자를 띄운 프로세스의 값을 받음: $(grep -E '^(FEATURE_PROJECT_ROOT|RUN_TAG|CONTRACT_FEATURE_ID|FEATURE_CONTINUATION_PARENT)=' "$TMP/probe.env")"
pass "C9. R27 — 재개 러너 환경 = 처음 실행이 받은 값(없던 FEATURE_PROJECT_ROOT·감시자 호출 스택의 RUN_TAG 는 제거, 바뀐 CONTRACT_FEATURE_ID 는 원래 값), 미끼 루트 상속 없음"

# ================= C10·C11. 깨우기 시도 ≠ 전달 확인, 훅은 감시 기록을 쓰지 않는다 =================
to_reviewer_r1 C10
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C10: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C10/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C10/감시"; note_supervisor "$r"
"$WAKE" < <(post_payload "$r") 2> "$TMP/wake10.err" & wake_pid=$!
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C10: 수정자 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C10/재개"; wait "$wake_pid"; wrc=$?
[ "$wrc" = 2 ] && [ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C10: 전제 — 깨우기 exit 2 + NEXT_NATIVE 가 아님 (rc $wrc, $(outcome_of "$r"))"
jq -e --arg g "$(jq -r '.generation' "$(rec_of "$r")")" '.generation == $g and .kind == "TERMINAL" and .delivered == "unconfirmed"' "$ND/continuation/$r.wake.json" >/dev/null \
  || fail "C11: 깨우기 시도가 세대별 .wake.json 에 남지 않음: $(cat "$ND/continuation/$r.wake.json" 2>&1)"
jq -e 'has("wake") or has("notice") | not' "$(rec_of "$r")" >/dev/null || fail "C11: 감시 기록에 훅 필드가 있음(훅이 감시 기록을 쓴다)"
sum_before="$(cksum < "$(rec_of "$r")")"
notice_out="$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")"
printf '%s' "$notice_out" | grep -q "$r" && printf '%s' "$notice_out" | grep -q '깨우기 전달 시도됨' \
  || fail "C10: 깨우기 전달이 확인되지 않았는데(다음 요청 PREPARED) 다음 입력 알림이 없음: $notice_out"
[ "$(cksum < "$(rec_of "$r")")" = "$sum_before" ] || fail "C11: 알림 훅이 감시 기록을 바꿈"
printf '%s' "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" | grep -q "$r" && fail "C10: 같은 세대 결과를 두 번 알림"
# 전달 확인: 알림 흔적을 이전 세대로 돌려도 다음 요청이 dispatch 됐으면 알리지 않는다
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$ND/continuation/$r.notice.json"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C10/리뷰어 R2 감시"; note_supervisor "$r2"
sim_agent "$APPROVE_JSON" || fail "C10: 리뷰어 R2 dispatch 실패"
wait_phase "$r2" "TERMINAL|STOPPED" "C10/리뷰어 R2 뒤"
printf '%s' "$(jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$TMP/repo" "$NOTICE")" | grep -q "request $r " \
  && fail "C10: 다음 요청이 dispatch 돼 전달이 확인됐는데 다시 알림"
pass "C10·C11. 깨우기 exit 2 뒤에도 다음 요청이 PREPARED 면 다음 입력에 1회 알림(시도 표시), dispatch 됐으면 건너뜀; 훅 흔적은 세대별 .wake.json/.notice.json, 감시 기록 불변"

# ================= C12. 락 대기 중 취소 =================
to_reviewer_r1 C12
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C12: 리뷰어 R1 dispatch 실패"
RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C12/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C12/감시"; note_supervisor "$r"
mkdir .agent-work/.runner.lock; sleep 30 & holder=$!; printf '%s\n' "$holder" > .agent-work/.runner.lock/pid
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C12: 수정자 dispatch 실패"
wait_phase "$r" RESUMING "C12/락 대기"
bash .claude/skills/feature/scripts/native-continuation.sh cancel --dir "$ND" "$r" >/dev/null || fail "C12: cancel 실패"
wait_phase "$r" STOPPED "C12/락 대기 중 취소" 10
kill "$holder"; wait "$holder" 2>/dev/null; rm -rf .agent-work/.runner.lock
sleep 1
[ "$(outcome_of "$r")" = CANCELLED ] && [ "$(jq -r '.resume.attempt // 0' "$(rec_of "$r")")" = 0 ] && [ "$(req_get '.state')" = RESULT_READY ] && [ ! -s "$ND/continuation/$r.runner.log" ] \
  || fail "C12: 락 대기 중 취소 뒤 러너가 실행되거나 요청이 바뀜: $(jq -c '{outcome, resume}' "$(rec_of "$r")") / $(req_get '.state')"
pass "C12. 락 대기(RESUMING) 중 cancel → CANCELLED, 락이 풀려도 재개 러너 0회, 요청 RESULT_READY 보존"

# ================= C15. 재개 직전 확인 뒤·실행 전 취소 =================
# 감시자가 재개 환경(launch_env)을 읽는 순간 cancel 을 끼워 넣는다 — abort_check 는 이미 통과했고 러너 pid 는 아직 없다.
to_reviewer_r1 C15
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "C15: 리뷰어 R1 dispatch 실패"
mkdir -p "$TMP/jqtrap"; REAL_JQ="$(command -v jq)"
cat > "$TMP/jqtrap/jq" <<EOS
#!/usr/bin/env bash
case "\$*" in *'(.launch_env // {})'*)
  if mkdir "$TMP/jqtrap/fired" 2>/dev/null; then rec="\${@: -1}"
    bash "$TMP/repo/.claude/skills/feature/scripts/native-continuation.sh" cancel --dir "\$(dirname "\$(dirname "\$rec")")" "\$(basename "\$rec" .json)" > "$TMP/jqtrap/cancel.out" 2>&1
  fi;;
esac
exec "$REAL_JQ" "\$@"
EOS
chmod +x "$TMP/jqtrap/jq"
PATH="$TMP/jqtrap:$PATH" RUN_MODE=auto run; expect_req FIXER "|impl-fix-a01-round-01" NEW "C15/수정자"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C15/감시"; note_supervisor "$r"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "C15: 수정자 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C15/실행 전 취소" 10
[ -d "$TMP/jqtrap/fired" ] || fail "C15: 전제 — 재개 환경을 읽는 시점에 cancel 이 끼어들지 않음"
[ "$(outcome_of "$r")" = CANCELLED ] && [ "$(req_get '.state')" = RESULT_READY ] && ! grep -qv '^===== resume attempt' "$ND/continuation/$r.runner.log" \
  || fail "C15: 재개 직전 확인 뒤 취소했는데 러너가 실행됨: $(jq -c '.outcome' "$(rec_of "$r")") / $(req_get '.state') / $(head -5 "$ND/continuation/$r.runner.log")"
grep -q '취소가 보장되지 않는다' "$TMP/jqtrap/cancel.out" || fail "C15: 재개 시작 뒤 pid 없는 구간의 cancel 이 보장 불가를 안내하지 않음: $(cat "$TMP/jqtrap/cancel.out")"
pass "C15. 재개 직전 확인 통과 뒤·러너 pid 전 cancel → 실행 직전 재검사로 CANCELLED(러너 미실행, 요청 RESULT_READY 보존), cancel 은 보장 불가를 안내"

# ================= C13. 원본 색인 실패와 재시도 =================
r="$(rid_now)"; mk_origin "$TMP/badorigin"; : > "$TMP/badorigin/.agent-work"   # .agent-work 가 파일이라 색인 디렉터리를 만들 수 없다
CONT=.claude/skills/feature/scripts/native-continuation.sh
gen_before="$(jq -r '.generation' "$(rec_of "$r")")"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/badorigin" > "$TMP/start13.log" 2>&1 \
  && fail "C13: 색인 실패인데 start 가 성공"
grep -q '원본 색인' "$TMP/start13.log" || fail "C13: 색인 실패가 아닌 다른 이유로 실패함: $(cat "$TMP/start13.log")"
[ "$(jq -r '.generation' "$(rec_of "$r")")" = "$gen_before" ] || fail "C13: 색인 실패인데 새 세대 감시자가 떴다(색인 없는 감시자)"
mk_origin "$TMP/origin2"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/origin2" > "$TMP/start13.log" 2>&1 \
  || fail "C13: 색인 해소 뒤 재시도 실패: $(cat "$TMP/start13.log")"
note_supervisor "$r"; grep -q 'STARTED' "$TMP/start13.log" && [ "$(cat "$TMP/origin2/.agent-work/native-continuations/$r.path")" = "$(rec_of "$r")" ] \
  || fail "C13: 재시도 뒤 색인이 없음: $(cat "$TMP/start13.log")"
mk_origin "$TMP/origin3"
bash "$CONT" start --dir "$ND" --request "$(req_file)" --launch-root "$TMP/repo" --runner "$TMP/repo/$RUN" --origin "$TMP/origin3" > "$TMP/start13.log" 2>&1 \
  && grep -q REUSED "$TMP/start13.log" && [ -f "$TMP/origin3/.agent-work/native-continuations/$r.path" ] || fail "C13: 감시자 재사용(REUSED) 때 색인을 확인·작성하지 않음: $(cat "$TMP/start13.log")"
bash "$CONT" cancel --dir "$ND" "$r" >/dev/null; wait_phase "$r" "TERMINAL|STOPPED" "C13/정리" 10
pass "C13. 색인 실패 → 감시자 없이 start 실패, 재시도 STARTED·REUSED 모두 색인 작성"

# ================= C14. --worktree 로 띄운 실행의 자동 재개 인자 =================
reset_pipeline_state
git worktree add -q -b smoke-wt "$TMP/wt" HEAD || fail "C14: worktree 생성 실패"
cp -R .agent-work "$TMP/wt/" || fail "C14: 산출물 복사 실패"
RC=0; FEATURE_NATIVE_CONTINUATION=auto bash "$RUN" --worktree ../wt > "$TMP/run.log" 2>&1 || RC=$?
ND_MAIN="$ND"; ND="$TMP/wt/.agent-work/native-agent"; cd "$TMP/wt" || exit 1
expect_req WORKER "01-core|worker" NEW "C14/워커"
r="$(rid_now)"; wait_phase "$r" WAIT_NATIVE "C14/감시"; note_supervisor "$r"
argv_wt="$(jq -r 'if (.argv | length) == 2 and .argv[0] == "--worktree" and (.argv[1] | startswith("/")) then .argv[1] else "" end' "$(rec_of "$r")")"
[ -n "$argv_wt" ] && [ "$(cd "$argv_wt" && pwd -P)" = "$(pwd -P)" ] || fail "C14: 재개 인자에 --worktree 가 결속되지 않음: $(jq -c '.argv' "$(rec_of "$r")")"
idx_rec="$(cat "$TMP/repo/.agent-work/native-continuations/$r.path")"
[ "$(cd "$(dirname "$idx_rec")" && pwd -P)/$(basename "$idx_rec")" = "$(cd "$ND/continuation" && pwd -P)/$r.json" ] || fail "C14: 원본 색인이 worktree 기록을 가리키지 않음: $idx_rec"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "C14: 워커 dispatch 실패"
wait_phase "$r" "TERMINAL|STOPPED" "C14/재개"
[ "$(outcome_of "$r")" = NEXT_NATIVE ] || fail "C14: 재개 러너가 같은 worktree 에서 이어 가지 않음: $(jq -c '.outcome' "$(rec_of "$r")") — $(tail -5 "$ND/continuation/$r.runner.log")"
expect_req_auto REVIEWER "|impl-review-a01-round-01" NEW "C14/리뷰어 R1"
r2="$(rid_now)"; wait_phase "$r2" WAIT_NATIVE "C14/리뷰어 감시"; note_supervisor "$r2"
bash "$TMP/repo/$CONT" cancel --dir "$ND" "$r2" >/dev/null; wait_phase "$r2" STOPPED "C14/정리" 10
# 락 직후 대조: 재개 대상이 아닌 요청 id 로 뜬 재개 러너는 아무것도 하지 않고 75
RC=0; FEATURE_CONTINUATION_PARENT=native-not-this bash "$TMP/repo/$RUN" --worktree "$TMP/wt" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 75 ] && grep -q '락 획득 뒤 확인' "$TMP/run.log" && [ ! -d .agent-work/.runner.lock ] && [ "$(rid_now)" = "$r2" ] && [ "$(req_get '.state')" = PREPARED ] \
  || fail "C14: 재개 대상이 아닌데 재개 러너가 진행함 (rc $RC): $(tail -3 "$TMP/run.log")"
cd "$TMP/repo" || exit 1; ND="$ND_MAIN"
pass "C14. 상대 --worktree 실행의 재개 인자 = 절대 --worktree, 재개가 같은 worktree 에서 다음 요청 발행; 재개 대상이 아닌 PARENT 는 락 뒤 75(무변경·락 해제)"

# ================= C16. R28 — 설정 미지정 = auto, 전달 훅 미등록이면 dispatch 전에 멈춘다 =================
# 사용자 전역 설정이 판정에 끼지 않게 HOME 을 비운다.
reset_pipeline_state; mkdir -p "$TMP/home"
mv .claude/settings.json "$TMP/settings.saved"
jq 'del(.hooks.PostToolUse)' "$TMP/settings.saved" > .claude/settings.json   # 깨우기 훅만 빠진 이전 설치본
RC=0; env -u FEATURE_NATIVE_CONTINUATION HOME="$TMP/home" bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
r="$(rid_now)"
[ "$RC" = 2 ] && [ "$(reason)" = NATIVE_CONTINUATION_UNAVAILABLE ] && grep -q 'DELIVERY_HOOKS_MISSING' "$TMP/run.log" && grep -q 'feature_native_wake.sh 등록' "$TMP/run.log" \
  && ! grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" && [ "$(req_get '.state')" = PREPARED ] && [ ! -e "$(rec_of "$r")" ] && [ ! -s "$CLI_LOG" ] \
  || fail "C16: 깨우기 훅이 없는데 dispatch 안내가 나갔거나 감시가 시작됨 (rc $RC/$(reason))"
jq 'del(.hooks.UserPromptSubmit)' "$TMP/settings.saved" > .claude/settings.json
RC=0; env -u FEATURE_NATIVE_CONTINUATION HOME="$TMP/home" bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 2 ] && grep -q 'UserPromptSubmit feature_continuation_notice.sh 등록' "$TMP/run.log" && ! grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" \
  || fail "C16: 알림 훅이 없는데 멈추지 않음 (rc $RC/$(reason))"
mv "$TMP/settings.saved" .claude/settings.json
RC=0; env -u FEATURE_NATIVE_CONTINUATION HOME="$TMP/home" bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
r="$(rid_now)"
[ "$RC" = 42 ] && grep -q 'STARTED request=' "$TMP/run.log" && grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" || fail "C16: 등록을 되돌렸는데 기본값(auto)으로 감시가 시작되지 않음 (rc $RC/$(reason))"
wait_phase "$r" WAIT_NATIVE "C16/감시"; note_supervisor "$r"
bash "$CONT" cancel --dir "$ND" "$r" >/dev/null; wait_phase "$r" STOPPED "C16/정리" 10
pass "C16. R28 — FEATURE_NATIVE_CONTINUATION 미설정 = auto, 깨우기·알림 훅 미등록이면 NATIVE_CONTINUATION_UNAVAILABLE(dispatch 안내·감시·모델 호출 0), 등록 뒤 같은 명령으로 진행"

# ================= C17. 전달 envelope — C07(정상 NEXT_NATIVE)·C08(누락·중복·처리됨·동시 피처)·C09(종료 상태 보존)·감시자 상실·대기 상한·legacy =================
# 합성 감시 기록(모델·감시자 없음)을 원본 색인에 올리고 실제 훅(깨우기·다음 입력 알림)과 렌더러(scripts/native-envelope.sh — 기록의 runner 옆)를 돌린다.
EV="$TMP/ev"; EVO="$EV/origin"; mkdir -p "$EVO/.agent-work/native-continuations"
ENVELOPE_SH="$TMP/repo/.claude/skills/feature/scripts/native-envelope.sh"
ev_feature() { # fid → 그 피처의 native-agent 디렉터리
  local wd="$EV/wt-$1/.agent-work"; mkdir -p "$wd/native-agent/requests" "$wd/native-agent/continuation"
  printf '{"feature":"%s"}\n' "$1" > "$wd/feature.json"; printf '%s' "$wd/native-agent"
}
ev_request() { # nd rid intent state [owner] [agent-definition-written] — pending 도 이 요청을 가리킨다
  jq -n --arg nd "$1" --arg id "$2" --arg in "$3" --arg st "$4" --arg ow "${5:-}" --arg dw "${6:-}" \
    '{request_id:$id, state:$st, role:"WORKER", model:"claude-opus-5-5", effort:"high", session_intent:$in, agent_definition:"feature-worker",
      resume_agent_id:(if $in=="RESUME" then "agent-ev" else null end), request_path:($nd+"/requests/"+$id+".json"),
      dispatch_line:("FEATURE-NATIVE-DISPATCH "+$nd+"/requests/"+$id+".json"), prompt_path:($nd+"/requests/"+$id+".prompt.txt"),
      owner_session_id:(if $ow=="" then null else $ow end), agent_definition_written:(if $dw=="" then null else $dw end)}' > "$1/requests/$2.json"
  jq -n --arg id "$2" --arg p "$1/requests/$2.json" '{request_id:$id, request_path:$p}' > "$1/pending.json"
}
ev_record() { # nd rid gen phase code detail [resume-json] — 기록을 쓰고 원본 색인에 올린다
  jq -n --arg nd "$1" --arg id "$2" --arg g "$3" --arg ph "$4" --arg c "$5" --arg d "$6" --argjson res "${7:-null}" --arg runner "$TMP/repo/$RUN" \
    '{version:1, request_id:$id, request_path:($nd+"/requests/"+$id+".json"), native_dir:$nd, runner:$runner, feature:null, generation:$g, phase:$ph,
      owner:{session_id:"sess-main", claude_pid:null}, supervisor:{pid:null, heartbeat_epoch:0, heartbeat_at:"t0"}, resume:$res,
      outcome:(if $c=="" then null else {code:$c, detail:$d} end)}' > "$1/continuation/$2.json"
  printf '%s\n' "$1/continuation/$2.json" > "$EVO/.agent-work/native-continuations/$2.path"
}
ev_resume() { # nd rid rc next-rid finished-at
  jq -nc --argjson rc "$2" --arg n "$4" --arg log "$1/continuation/$3.runner.log" --arg fin "$5" \
    '{runner_rc:$rc, run_status:null, run_reason:null, next_request_id:(if $n=="" then null else $n end), runner_log:$log, finished_at:$fin, finished_epoch:1}'
}
ev_notice() { jq -n '{hook_event_name:"UserPromptSubmit", session_id:"sess-main"}' | CLAUDE_PROJECT_DIR="$EVO" "$NOTICE"; }
ev_wake() { # request-file → 깨우기 훅 stderr (exit 코드는 EV_WRC)
  EV_WRC=0
  jq -n --arg line "$(jq -r '.dispatch_line' "$1")" --arg tool "$( [ "$(jq -r '.session_intent' "$1")" = RESUME ] && echo SendMessage || echo Agent)" \
    '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:$tool, tool_use_id:"toolu_ev", tool_input:{prompt:$line, message:$line}, tool_response:{}}' \
    | "$WAKE" 2>&1 >/dev/null || EV_WRC=$?
}
block_of() { # text id-prefix → 그 envelope 한 덩어리(헤더부터 다음 헤더 전까지)
  printf '%s\n' "$1" | awk -v p="[FEATURE-ENVELOPE v1] id=$2:" 'index($0, "[FEATURE-ENVELOPE v1] ") == 1 { on = (index($0, p) == 1) } on'
}
NOW_ISO="$(date '+%FT%T%z')"
# --- C07·C08: 피처 A — NEXT_NATIVE(다음 요청 RESUME, PREPARED), 깨우기 기록 없음 ---
NA="$(ev_feature fa)"
ev_request "$NA" native-a2 RESUME PREPARED sess-main
ev_record "$NA" native-a1 ga1 TERMINAL NEXT_NATIVE "다음 요청 native-a2" "$(ev_resume "$NA" 42 native-a1 native-a2 "$NOW_ISO")"
printf '===== resume attempt 1 x =====\nlog-line-a\n' > "$NA/continuation/native-a1.runner.log"
# --- C09: 피처마다 종료 결과 하나(run-state 갱신 시각 < 재개 종료 시각) ---
FILLERS="$(seq 1 60 | sed 's/^/filler /')"
ev_stop_feature() { # fid rid code run-status run-reason detail ref-line phase
  local nd; nd="$(ev_feature "$1")"
  ev_request "$nd" "$2" NEW RESULT_READY
  jq -n --arg s "$4" --arg r "$5" --arg d "$6" '{version:1, stage:"x", status:$s, reason:(if $r=="" then null else $r end), detail:(if $d=="" then null else $d end), updated_at:"2000-01-01 00:00:00"}' \
    > "$(dirname "$nd")/run-state.json"
  printf '===== resume attempt 1 x =====\n%s\n%s\n' "$7" "$FILLERS" > "$nd/continuation/$2.runner.log"
  ev_record "$nd" "$2" "g-$2" "${8:-TERMINAL}" "$3" "재개한 러너 종료: $3" "$(ev_resume "$nd" 2 "$2" "" "$NOW_ISO")"
}
Q_DETAIL="$(printf '질문: 어느 쪽으로 할까?\n  1) 유지한다 — 기존 동작\n  2) 바꾼다 — 새 동작\n위험: 되돌릴 수 없음')"
REF_USER="[SKILL REFERENCE] NEED_USER(UNDECIDED) — 다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시): /x/references/exit-states-resume.md || [CONVENTIONS] 설계·구현 문서를 쓰거나 고치기 전에 이 파일을 Read 도구로 처음부터 끝까지 직접 읽고 규칙별로 대조한다: /x/conventions.md"
REF_DOCS="[SKILL REFERENCE] NEED_DOCS(IMPL_DOCS_MISSING) — 다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시): /x/references/impl-docs.md || [CONVENTIONS] 직접 읽는다: /x/conventions.md"
REF_ERR="[SKILL REFERENCE] ENV_ERROR — 다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시): /x/references/exit-states-resume.md"
ev_stop_feature fu native-u1 NEED_USER NEED_USER UNDECIDED "$Q_DETAIL" "$REF_USER"
ev_stop_feature fd native-d1 NEED_DOCS NEED_DOCS IMPL_DOCS_MISSING "구현 문서가 없다" "$REF_DOCS"
ev_stop_feature fe native-e1 RUNNER_ERROR ENV_ERROR ENV_ERROR "역할별 CLI 확인 실패" "$REF_ERR"
ev_stop_feature f0 native-z1 RUNNER_EXIT_0 DONE "" "Phase 3 승인" "[SKILL REFERENCE] DONE — 다음 행동 전에 반드시 읽는다(전에 읽었어도 디스크에서 다시): /x/references/done-finalize.md"
NC="$(ev_feature fc)"; ev_request "$NC" native-c1 NEW PREPARED
ev_record "$NC" native-c1 gc1 STOPPED CANCELLED "사용자 취소(cancel) — 재개하지 않는다"

out="$(ev_notice)"
# C08 누락된 깨우기: 다음 입력 알림이 envelope 을 한 번 보여 준다(시도 표시 없음), 다음 요청 dispatch 안내 포함
a="$(block_of "$out" native-a1)"
printf '%s\n' "$a" | head -1 | grep -qxF "[FEATURE-ENVELOPE v1] id=native-a1:ga1:NEXT_NATIVE feature=fa worktree=$EV/wt-fa" \
  && [ "$(printf '%s\n' "$a" | sed -n '/^  메인 Claude Code 가 할 일:/,/^  금지:/p')" = "$(bash "$ENVELOPE_SH" dispatch "$NA/requests/native-a2.json")" ] \
  && printf '%s' "$a" | grep -qF 'role WORKER / model claude-opus-5-5 / effort high / intent RESUME' && printf '%s' "$a" | grep -qF 'SendMessage 도구를 정확히 한 번 호출한다 — to: agent-ev' \
  && ! printf '%s' "$a" | grep -q 'native-agent\.md\|log-line-a\|깨우기 전달 시도됨' \
  || fail "C17(C07·C08): 깨우기 없는 NEXT_NATIVE 알림이 envelope·dispatch 안내가 아님: $a"
# C08 동시 피처: envelope 은 피처마다 따로 — 다른 피처의 경로가 섞이지 않는다
[ "$(printf '%s\n' "$out" | grep -c '^\[FEATURE-ENVELOPE v1\] ')" = 6 ] && ! printf '%s' "$a" | grep -q 'wt-fu\|wt-fd\|wt-fe\|wt-f0\|wt-fc' \
  && ! block_of "$out" native-u1 | grep -q 'wt-fa' || fail "C17(C08): 피처별 envelope 이 6개가 아니거나 섞임: $out"
# C09 NEED_USER: 상태·사유·여러 줄 detail(선택지·위험)·[SKILL REFERENCE]·[CONVENTIONS] 원문, 러너 로그 경로, 꼬리 없음
u="$(block_of "$out" native-u1)"
printf '%s\n' "$u" | grep -qxF '  run-state: NEED_USER (UNDECIDED)' && printf '%s\n' "$u" | grep -qxF "$REF_USER" \
  && [ "$(printf '%s\n' "$u" | sed -n '/^  detail: /,/^위험:/p')" = "  detail: $Q_DETAIL" ] && printf '%s' "$u" | grep -qF "$EV/wt-fu/.agent-work/native-agent/continuation/native-u1.runner.log" \
  && ! printf '%s' "$u" | grep -q 'filler' || fail "C17(C09): NEED_USER envelope 이 상태·detail·참조 줄을 원문으로 싣지 않거나 로그 꼬리를 실음: $u"
d="$(block_of "$out" native-d1)"
printf '%s\n' "$d" | grep -qxF '  run-state: NEED_DOCS (IMPL_DOCS_MISSING)' && printf '%s\n' "$d" | grep -qxF "$REF_DOCS" && printf '%s\n' "$d" | grep -qxF '  detail: 구현 문서가 없다' \
  && ! printf '%s' "$d" | grep -q 'filler' || fail "C17(C09): NEED_DOCS envelope 이 다름: $d"
e="$(block_of "$out" native-e1)"
printf '%s\n' "$e" | grep -qxF '  run-state: ENV_ERROR (ENV_ERROR)' && printf '%s\n' "$e" | grep -qxF '  detail: 역할별 CLI 확인 실패' && printf '%s\n' "$e" | grep -qxF "$REF_ERR" \
  && printf '%s\n' "$e" | grep -qx 'filler 21' && printf '%s\n' "$e" | grep -qx 'filler 60' && ! printf '%s\n' "$e" | grep -qx 'filler 20' \
  || fail "C17(C09): RUNNER_ERROR(ENV_ERROR) envelope 에 상태·detail·참조 줄·진단 꼬리 40줄이 없음: $e"
z="$(block_of "$out" native-z1)"
printf '%s' "$z" | grep -qF 'finalize 여부를 묻는다' && printf '%s' "$z" | grep -qF 'finalize·커밋은 하지 않았다' && ! printf '%s' "$z" | grep -q 'filler' \
  || fail "C17(C09): RUNNER_EXIT_0 envelope 이 finalize 질문이 아니거나 꼬리를 실음: $z"
c="$(block_of "$out" native-c1)"
printf '%s\n' "$c" | head -1 | grep -qF 'id=native-c1:gc1:CANCELLED feature=fc' && printf '%s' "$c" | grep -qF '사용자 취소(cancel)' && printf '%s' "$c" | grep -qF '재전송·원복하지 않는다' \
  || fail "C17(C09): 취소 envelope 이 다름: $c"
# 같은 id 는 다시 보여 주지 않는다
[ -z "$(ev_notice)" ] || fail "C17(C08): 이미 보여 준 envelope 을 다시 알림: $(ev_notice)"
# C08 중복 깨우기: 같은 envelope(id) — 깨우기는 전달 확인이 아니다. 알림 흔적을 이전 세대로 돌리면 다음 입력이 시도 표시와 함께 한 번 더 보여 준다
ev_request "$NA" native-a1 NEW DISPATCHED sess-main; ev_request "$NA" native-a2 RESUME PREPARED sess-main
w1="$(ev_wake "$NA/requests/native-a1.json"; echo "$EV_WRC")"; w2="$(ev_wake "$NA/requests/native-a1.json"; echo "$EV_WRC")"
[ "$(printf '%s\n' "$w1" | tail -1)" = 2 ] && [ "$w1" = "$w2" ] && printf '%s\n' "$w1" | head -1 | grep -qF 'id=native-a1:ga1:NEXT_NATIVE feature=fa' \
  && jq -e '.generation == "ga1" and .kind == "TERMINAL" and .delivered == "unconfirmed"' "$NA/continuation/native-a1.wake.json" >/dev/null \
  || fail "C17(C08): 중복 깨우기가 같은 envelope·exit 2·미확인 흔적이 아님: $w1 // $w2"
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$NA/continuation/native-a1.notice.json"
out="$(ev_notice)"
[ "$(printf '%s\n' "$out" | grep -c '^\[FEATURE-ENVELOPE v1\] id=native-a1:ga1:NEXT_NATIVE ')" = 1 ] && printf '%s' "$out" | grep -q '깨우기 전달 시도됨' \
  || fail "C17(C08): 미확인 깨우기 뒤 다음 입력 알림이 한 번이 아님: $out"
# C08 처리됨: 다음 요청이 PREPARED 를 벗어났으면(dispatch 됨) 알림은 건너뛰고, 깨우기 envelope 은 dispatch 안내 없이 보내지 말라고 한다
ev_request "$NA" native-a2 RESUME DISPATCHING sess-main
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$NA/continuation/native-a1.notice.json"
printf '%s' "$(ev_notice)" | grep -q 'native-a1' && fail "C17(C08): dispatch 된 NEXT_NATIVE 를 다시 알림"
w="$(ev_wake "$NA/requests/native-a1.json")"
printf '%s' "$w" | grep -qF 'dispatch 하지 않는다' && printf '%s' "$w" | grep -qF 'state DISPATCHING' && ! printf '%s' "$w" | grep -q 'FEATURE-NATIVE-DISPATCH\|메인 Claude Code 가 할 일' \
  && printf '%s' "$w" | grep -qF 'references/native-agent.md' || fail "C17(C08): PREPARED 가 아닌 다음 요청에 dispatch 를 보여 줌: $w"
# 다른 세션 소유·agent 정의 경고도 dispatch 를 보여 주지 않는다
ev_request "$NA" native-a2 RESUME PREPARED sess-other
printf '%s' "$(ev_wake "$NA/requests/native-a1.json")" | grep -q 'FEATURE-NATIVE-DISPATCH' && fail "C17(C08): 다른 세션 소유 요청의 dispatch 를 보여 줌"
ev_request "$NA" native-a2 RESUME PREPARED sess-main created
printf '%s' "$(ev_wake "$NA/requests/native-a1.json")" | grep -q 'FEATURE-NATIVE-DISPATCH' && fail "C17(C08): agent 정의 경고가 있는 요청의 dispatch 를 보여 줌"
# C08 나중 러너 실행: run-state 가 재개 종료 뒤 갱신됐으면 NEED_USER 결과는 처리된 것 — 알리지 않는다
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$EV/wt-fu/.agent-work/native-agent/continuation/native-u1.notice.json"
jq '.updated_at = "2999-01-01 00:00:00"' "$EV/wt-fu/.agent-work/run-state.json" > "$TMP/rs.json" && mv "$TMP/rs.json" "$EV/wt-fu/.agent-work/run-state.json"
printf '%s' "$(ev_notice)" | grep -q 'native-u1' && fail "C17(C08): 나중 러너 실행으로 처리된 NEED_USER 를 다시 알림"
jq '.updated_at = "2000-01-01 00:00:00"' "$EV/wt-fu/.agent-work/run-state.json" > "$TMP/rs.json" && mv "$TMP/rs.json" "$EV/wt-fu/.agent-work/run-state.json"
printf '%s' "$(ev_notice)" | grep -qF 'id=native-u1:g-native-u1:NEED_USER' || fail "C17(C08): 처리되지 않은 NEED_USER 가 알림에서 빠짐"
# 감시자 상실(다음 입력)·대기 상한(깨우기): id 가 그 종류로 끝나고 관측 phase·요청 state 를 싣는다
NL="$(ev_feature fl)"; ev_request "$NL" native-l1 NEW PREPARED sess-main
ev_record "$NL" native-l1 gl1 WAIT_NATIVE "" ""
out="$(FEATURE_CONTINUATION_STALE_SEC=1 ev_notice)"
l="$(block_of "$out" native-l1)"
printf '%s\n' "$l" | head -1 | grep -qF 'id=native-l1:gl1:SUPERVISOR_LOST feature=fl' && printf '%s' "$l" | grep -qF '관측 phase WAIT_NATIVE, 요청 state PREPARED' \
  && printf '%s' "$l" | grep -qF '감시자가 사라졌다' || fail "C17: 다음 입력 알림의 감시자 상실이 envelope 이 아님: $out"
jq --argjson e "$(date +%s)" --arg p "$$" '.supervisor = {pid:$p, heartbeat_epoch:$e, heartbeat_at:"now"}' "$NL/continuation/native-l1.json" > "$TMP/l1.json" && mv "$TMP/l1.json" "$NL/continuation/native-l1.json"
w="$(FEATURE_WAKE_MAX_SEC=0 ev_wake "$NL/requests/native-l1.json"; echo "$EV_WRC")"
printf '%s\n' "$w" | head -1 | grep -qF 'id=native-l1:gl1:WAKE_TIMEOUT feature=fl' && printf '%s' "$w" | grep -qF '관측 phase WAIT_NATIVE, 요청 state PREPARED' \
  && printf '%s' "$w" | grep -qF '감시는 계속된다' && [ "$(printf '%s\n' "$w" | tail -1)" = 2 ] || fail "C17: 깨우기 대기 상한이 envelope 이 아님: $w"
# legacy: 종전 문구 그대로(대기 상한 문구, 다음 입력 알림의 끝 문장, 깨우기의 러너 출력 끝 40줄)
w="$(FEATURE_DELIVERY_MODE=legacy FEATURE_WAKE_MAX_SEC=0 ev_wake "$NL/requests/native-l1.json")"
printf '%s' "$w" | grep -qF "0s 동안 자동 재개가 끝나지 않았다" && ! printf '%s' "$w" | grep -q 'FEATURE-ENVELOPE' || fail "C17(legacy): 깨우기 대기 상한 문구가 종전과 다름: $w"
w="$(FEATURE_DELIVERY_MODE=legacy ev_wake "$NA/requests/native-a1.json")"
printf '%s' "$w" | grep -qF '재개 러너 출력(끝 40줄)' && printf '%s' "$w" | grep -qF 'log-line-a' && ! printf '%s' "$w" | grep -q 'FEATURE-ENVELOPE' || fail "C17(legacy): 깨우기 결과 문구가 종전과 다름: $w"
printf '{"generation":"older","kind":"TERMINAL"}\n' > "$EV/wt-fd/.agent-work/native-agent/continuation/native-d1.notice.json"
out="$(FEATURE_DELIVERY_MODE=legacy ev_notice)"
printf '%s' "$out" | grep -qF -- '- request native-d1 (feature 없음): TERMINAL NEED_DOCS' && printf '%s' "$out" | grep -qF '다음 행동은 각 기록과 러너 출력의 종료 상태를 따른다' \
  && ! printf '%s' "$out" | grep -q 'FEATURE-ENVELOPE' || fail "C17(legacy): 다음 입력 알림 문구가 종전과 다름: $out"
pass "C17. 전달 envelope — C07 NEXT_NATIVE dispatch 안내 동일·로그 꼬리 없음, C08 누락·중복 깨우기·처리됨(dispatch·나중 실행)·세션/정의 경고·피처 분리, C09 상태·detail·참조 줄 원문·오류 꼬리·finalize 질문, 감시자 상실·대기 상한 envelope, legacy 종전 문구"

sleep 0.5; [ "$(supervisors_alive)" = 0 ] || fail "끝난 사례의 감시자가 남아 있음(고아)"
[ "$(cd "$TMP/repo/.claude" && ls ALLOW_* | tr '\n' ' ')" = "ALLOW_COMMIT ALLOW_RESTORE " ] && [ "$(cat "$TMP/repo/.claude/ALLOW_COMMIT" "$TMP/repo/.claude/ALLOW_RESTORE")" = "$(printf 'decoy\ndecoy')" ] \
  || fail "R29: 자동 재개 경로가 승인 플래그를 만들거나 소모함: $(cd "$TMP/repo/.claude" && ls ALLOW_* 2>/dev/null | tr '\n' ' ')"
pass "R29. 자동 재개 전 구간에서 1회용 승인 플래그 무변경(생성·소모 0)"
echo "[SMOKE OK] native continuation"
