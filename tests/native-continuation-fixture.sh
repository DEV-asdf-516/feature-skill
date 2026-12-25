#!/usr/bin/env bash
# =============================================================
# native 자동 재개(continuation) 스모크의 공용 준비 — 임시 저장소·mock·훅 입력과 Agent 전사 fixture·실행과 대기 도우미
# 파일 경로: tests/native-continuation-fixture.sh
# tests/smoke-native-continuation.sh · smoke-native-continuation-delivery.sh 가 source 한다. 직접 실행하지 않는다.
#   묶음마다 준비(스킬 복사·계약 수용·합의)를 다시 한다.
# =============================================================
set -u
# 픽스처를 만드는 재실행(run)은 수동 모드다. 자동 재개를 보는 실행만 RUN_MODE=auto 로 띄운다 — 그 뒤로는 테스트가 러너를 다시 부르지 않는다.
export FEATURE_CONTINUATION_POLL_SEC=0.2 FEATURE_WAKE_POLL_SEC=0.2
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-continuation-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/transcripts"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'cleanup_supervisors; rm -rf "$TMP"' EXIT
unset CLAUDE_PROJECT_DIR CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC WORKER_SESSION_ROTATE_INPUT_TOKENS
# 이 스모크를 띄운 바깥 feature-run.sh 가 export 한 값(targeted test 로 돌 때)을 물려받지 않는다 — 결과가 띄운 러너에 따라 달라지지 않게
unset FEATURE_NATIVE_DEFER_PRINT FEATURE_LIVE_TEE FEATURE_PROJECT_ROOT CONTRACT_FEATURE_ID
# 메인 Claude Code 프로세스 pid — 이 세션 안에서 돌리면 물려받는다. 남겨 두면 방금 만든 임시 agent 정의가 그 프로세스보다 새것이라 러너의 등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED)가 멈춘다. 그 게이트는 tests/smoke-native-agent-definitions.sh 가 본다
unset CLAUDE_PID
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1
# 훅 등록·예산 검사가 실제 사용자 설정과 바깥 환경의 대기 설정을 읽지 않게 한다
mkdir -p "$TMP/home"; export HOME="$TMP/home" FEATURE_CLAUDE_MANAGED_DIR="$TMP/no-managed"
unset CLAUDE_CONFIG_DIR FEATURE_WAKE_MAX_SEC FEATURE_NATIVE_WAIT_MAX_SEC FEATURE_CONTINUATION_LOCK_WAIT_SEC FEATURE_CONTINUATION_RESUME_WAIT_SEC

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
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
sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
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
wait_diag() { # rid → 대기가 끝나지 않았을 때 원인을 가를 관측값: 세대·재개 기록·감시자 생존·러너 잠금 보유자·재개 러너 로그 끝
  local rec sp lp
  rec="$(rec_of "$1")"; sp="$(jq -r '.supervisor.pid // ""' "$rec" 2>/dev/null)"; lp="$(cat "$TMP/repo/.agent-work/.runner.lock/pid" 2>/dev/null)"
  printf '세대 %s · 재개 %s · 감시자 pid %s(%s) · 러너 잠금 %s · 요청 state %s · 재개 러너 로그 끝: %s' \
    "$(jq -r '.generation // ""' "$rec" 2>/dev/null)" "$(jq -c '.resume // null' "$rec" 2>/dev/null)" "${sp:-없음}" \
    "$( [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null && echo 살아 있음 || echo 없음)" \
    "$( [ -n "$lp" ] && { kill -0 "$lp" 2>/dev/null && echo "pid $lp 살아 있음" || echo "pid $lp 없음"; } || echo 없음)" \
    "$(jq -r '.state' "$ND/requests/$1.json" 2>/dev/null)" "$(tail -3 "$ND/continuation/$1.runner.log" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
}
wait_phase() { # rid regex name [timeout-sec]
  local i=0 lim=$(( ${4:-40} * 10 ))
  until phase_of "$1" | grep -qE "^($2)$"; do
    i=$((i + 1)); [ "$i" -lt "$lim" ] || fail "$3: 감시 기록이 ${4:-40}s 안에 $2 가 되지 않음(phase '$(phase_of "$1")', outcome '$(outcome_of "$1")') — $(cat "${ND}/continuation/$1.supervisor.log" 2>/dev/null | tail -5)
  대기 진단: $(wait_diag "$1")"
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
# 사례 사이에 쓰는 정의(묶음으로 나눠 돌아도 있어야 한다)
CONT=.claude/skills/feature/scripts/native-continuation.sh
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
expect_req_auto() { # role slot intent name — 자동 재개가 만든 현재 pending
  [ "$(req_get '.slot')" = "$1|$2" ] && [ "$(req_get '.session_intent')" = "$3" ] && [ "$(req_get '.state')" = PREPARED ] \
    || fail "$4: 자동 재개 뒤 pending 이 기대와 다름: $(req_get '.slot') $(req_get '.session_intent') $(req_get '.state')"
}
# C2 부터는 C1 이 만든 설계·구현 검증자 합의 위에서 돈다(reset_pipeline_state 는 합의를 남긴다). C1 을 돌지 않는 묶음은 같은 합의를
# 실제 러너·훅 경로(검증자 요청 → dispatch → 결과 수용)로 먼저 만든다 — 합의 체크포인트를 직접 써 넣지 않는다.
reach_consensus() {
  run; expect_req VALIDATOR "|design-validator-round-01" NEW "준비/design 검증자"
  sim_agent "$PASS_JSON" || fail "준비: design 검증자 dispatch 실패"
  run; expect_req VALIDATOR "|impl-validator-round-01" NEW "준비/impl 검증자"
  sim_agent "$PASS_JSON" || fail "준비: impl 검증자 dispatch 실패"
  run; expect_req WORKER "01-core|worker" NEW "준비/합의 뒤 워커"
}
smoke_case C1 || reach_consensus
