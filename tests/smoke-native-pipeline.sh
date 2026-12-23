#!/usr/bin/env bash
# =============================================================
# 전 역할 native Agent 종단 스모크 (모델 호출 0회 — 실제 feature-run.sh + 훅 입력·Agent 전사 fixture)
# 다섯 역할 모두 claude 모델(CLAUDE_BACKEND=native)이다. claude·codex CLI 는 호출을 기록하고 실패하는 stub 이라, 한 번이라도 불리면 사례가 깨진다.
# 설정은 다섯 역할 모두 native 지만 이 파일의 사례가 실제로 호출하는 역할은 검증자·워커·리뷰어·수정자 넷이다(검증자가 PASS 해 디자이너 차례가 없다).
# native 디자이너는 tests/smoke-native-bridge.sh 의 합의 루프 사례(BLOCK → 디자이너 → PASS)가 검증한다.
# "메인 세션 + Claude Code" 는 sim_agent 가 흉내 낸다(전사·훅 페이로드 모양은 Claude Code 2.1.330 실모델 POC 에서 관측한 것).
#
# 사례
#   P1. R01 종단 — design 합의(검증자) → impl 합의(검증자) → 워커 unit → 빠른 검사 위반 → check-fix 워커(unit 밖 호출 지점) →
#       리뷰어 Round 1(REQUEST_CHANGES/FIX_CODE) → 수정자 → 리뷰어 Round 2(같은 Agent 재개, APPROVE) → verify → DONE.
#       모든 호출이 exit 42 를 거치고, 결과 없는 재실행은 같은 요청을 재제시한다(리뷰어 Round 1 은 attempt 를 올리지 않는다). CLI 0회.
#   P2. R20 — native 리뷰어의 출력이 계약에 어긋남 → REVIEW_OUTPUT_INVALID, 재실행은 모델 0회(새 요청 없음)로 같은 진단.
#   P3. R22 — native 리뷰어 DOC_GAP → NEED_USER(REVIEW_DOC_GAP) → 사용자 답(원장) + DEC 반영(초안) → review-gap 워커(unit 밖 호출 지점, 같은 워커 Agent 재개)
#       → 새 리뷰 시도 → APPROVE → DONE. 검증자·디자이너 재호출 없음.
#   P4. 수정자 실행 중 계약 정본·사용자 결정·리뷰 JSON 변경, 수정자 disposition 파일의 계약 위반(이번 리뷰에 없는 id·enum 밖·중복·필드) → NATIVE_STALE_REQUEST.
#       정상 판정(ACCEPT/REJECT/DEFER)·판정 없음은 수용되고 원장에 DISPOSITION 으로 붙는다.
# 계약 fixture: unit 01-core(IMP-001·DEC-001 — evidence src/a.txt:L1-L2, src/a.txt) — tests/contract-fixture.sh
#   P7. 리뷰어 Round 1 의 압축 관측(true / 캡처에 없음 / false) 과 기록의 Agent 불일치 → Round 2 참조 전문 / 전문 / 생략 / 전문, 전달 기록은 실제 Agent ID·압축 상태에 결속, 재실행 pass 수용.  재실행 전 기록·사본 소실(lost-record·lost-copy)에도 저장된 계획으로 같은 payload 수용.
#   P9. R22(goal 71) — 워커 요청 PREPARED·RESULT_READY 위에 재합의가 필요한 결정 → NATIVE_PENDING_CONTRACT_STALE(요청 보존·재합의 우회 없음), 되돌리면 같은 요청이 이어짐.
# R21(codex resume thread id·marker)은 이 변경이 건드리지 않는 codex 경로다 — tests/smoke-codex-resume.sh 가 그대로 본다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-pipeline-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/transcripts"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT
unset CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC WORKER_SESSION_ROTATE_INPUT_TOKENS
# 메인 Claude Code 프로세스 pid — 이 세션 안에서 돌리면 물려받는다. 남겨 두면 방금 만든 임시 agent 정의가 그 프로세스보다 새것이라 러너의 등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED)가 멈춘다. 그 게이트는 tests/smoke-native-agent-definitions.sh 가 본다
unset CLAUDE_PID
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1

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
  s|^VALIDATOR_PROFILE=.*|VALIDATOR_PROFILE=\"none\"|; s|^FAST_CHECK_CMD=.*|FAST_CHECK_CMD=\"tools/check.sh\"|; s|^BASELINE_CHECK=.*|BASELINE_CHECK=\"0\"|" "$CFG" && rm -f "$CFG.bak"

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
FID=smoke-native-pipeline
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
run() { RC=0; bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_get() { jq -r "$1" "$(req_file)"; }
req_count() { ls "$ND/requests"/*.json 2>/dev/null | wc -l | tr -d ' '; }

# 실제 Claude Code 와 같이 도구 호출마다 tool_use_id 가 다르고, dispatch 직후 PostToolUse(실측 응답 모양)가 온다 — 기본 경로는 DISPATCHING → DISPATCHED → RESULT_READY 다.
# SIM_DENY(거부 사유): 이 스킬의 훅은 통과시켰지만 다른 PreToolUse 훅이 같은 호출을 거부했다 — 메인 전사에 거부 결과만 남고 Agent 는 실행되지 않는다.
SIM_OUT=""; SIM_LAST_AGENT=""; SIM_LAST_TOOL=""; SIM_SEQ=0; SIM_TU=""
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
  SIM_LAST_TOOL="$tool"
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
  [ "${SIM_DEFER_STOP:-0}" != 1 ] || return 0
  jq -n --arg a "$aid" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}
expect_req() { # role slot-suffix intent name   (slot = ROLE|<suffix>)
  [ "$RC" = 42 ] || fail "$4: exit 42 가 아님 (rc $RC, status $(status) / $(reason))"
  [ "$(req_get '.slot')" = "$1|$2" ] || fail "$4: 요청의 호출 지점이 다름: $(req_get '.slot') (기대 $1|$2)"
  [ "$(req_get '.session_intent')" = "$3" ] || fail "$4: session_intent 가 $3 가 아님: $(req_get '.session_intent')"
}
idle_rerun() { # name — 결과 없는 재실행: 같은 요청, 요청 수 불변
  local id n; id="$(req_get '.request_id')"; n="$(req_count)"
  run
  [ "$RC" = 42 ] && [ "$(req_get '.request_id')" = "$id" ] && [ "$(req_count)" = "$n" ] || fail "$1: 결과 없는 재실행이 같은 요청을 재제시하지 않음 (rc $RC, 요청 $n→$(req_count)개, $(status) / $(reason))"
}

[ "${NATIVE_PIPELINE_FIXTURE_ONLY:-0}" != 1 ] || return 0

# ================= P1. 전 역할 native 종단 =================
run; expect_req VALIDATOR "|design-validator-round-01" NEW "P1/design 검증자"
idle_rerun "P1/design 검증자"
sim_agent "$PASS_JSON" || fail "P1: design 검증자 dispatch 실패"
run; expect_req VALIDATOR "|impl-validator-round-01" NEW "P1/impl 검증자"
sim_agent "$PASS_JSON" || fail "P1: impl 검증자 dispatch 실패"
run; expect_req WORKER "01-core|worker" NEW "P1/워커 unit"
SIM_SIDE='echo "BAD token by worker" >> src/a.txt' sim_agent "$DONE_JSON" || fail "P1: 워커 dispatch 실패"; worker_agent="$SIM_LAST_AGENT"
# unit 수용 → targeted test → review: 빠른 검사 위반 → check-fix 워커 요청(unit 밖 호출 지점, 같은 워커 Agent 재개)
run; expect_req WORKER "check-fix|check-fix-01" RESUME "P1/check-fix"
[ "$(req_get '.resume_agent_id')" = "$worker_agent" ] || fail "P1: check-fix 가 같은 워커 Agent 재개가 아님"
jq -e '.active==true and .tag=="check-fix-01"' .agent-work/check-fix.pending.json >/dev/null || fail "P1: check-fix 진행 기록이 없음"
before_cf="$(cat .agent-work/check-fix-01-before.tree)"
idle_rerun "P1/check-fix"
[ "$(cat .agent-work/check-fix-01-before.tree)" = "$before_cf" ] && [ -z "$(ls .agent-work/check-fix-01-before.tree.prev-* 2>/dev/null)" ] || fail "P1: 결과 없는 재실행이 check-fix 호출 전 기록을 옮기거나 덮어씀"
SIM_SIDE="grep -v BAD src/a.txt > $TMP/a.clean; cat $TMP/a.clean > src/a.txt" sim_agent "$DONE_JSON" || fail "P1: check-fix dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-01" NEW "P1/리뷰어 R1"
jq -e '.active==false' .agent-work/check-fix.pending.json >/dev/null 2>&1 && [ -f .agent-work/check-fix-01-result.json ] && [ "$(jq -r '.fast_check_retries' .agent-work/run-state.json)" = 1 ] \
  || fail "P1: check-fix 턴이 확정되지 않음(진행 기록·결과·한도)"
idle_rerun "P1/리뷰어 R1"
[ "$(ls -d .agent-work/reviews/impl-attempt-* | wc -l | tr -d ' ')" = 1 ] || fail "P1: 리뷰어 Round 1 재실행이 attempt 를 올림: $(ls -d .agent-work/reviews/impl-attempt-*)"
grep -q '^--- src/a.txt:L1-L2 \[cited: src/a.txt:L1-L2\]' "$(req_get '.prompt_path')" && ! grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$(req_get '.prompt_path')" \
  || fail "P1: 리뷰어 Round 1 payload 에 참조 블록 본문이 없음"
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "P1: 리뷰어 R1 dispatch 실패"; reviewer_agent="$SIM_LAST_AGENT"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "P1/수정자"
idle_rerun "P1/수정자"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "P1: 수정자 dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "P1/리뷰어 R2"
[ "$(req_get '.resume_agent_id')" = "$reviewer_agent" ] || fail "P1: 리뷰어 Round 2 가 같은 Agent 재개가 아님"
# Round 2(같은 attempt 세션 RESUME): Round 1 이 실은 같은 지문의 블록은 생략 안내만 — 기록은 Round 1 세션 수용 뒤에 세션 key 로 합쳐졌다
pp="$(req_get '.prompt_path')"
! grep -q '^--- src/a.txt:L1-L2 ' "$pp" && grep -q '^- src/a.txt:L1-L2 (sha [0-9a-f]\{12\}): .*\/delivered\/[0-9a-f]\{12\}\.txt$' "$pp" \
  && grep -q '^- FEATURE_CONTRACT feature-contract (sha [0-9a-f]\{12\}): ' "$pp" && grep -q '^- ROLE_RULES reviewer.md (sha [0-9a-f]\{12\}): ' "$pp" \
  && ! grep -qx '\[FEATURE CONTRACT\]' "$pp" && grep -qF 'Primary inputs (read these first)' "$pp" && grep -qF 'On-demand evidence' "$pp" \
  || fail "P1: 리뷰어 Round 2 payload 가 같은 참조·계약·고정 지시를 생략 안내로 대신하지 않거나 종결 검토 입력이 없음"
jq -e --arg sid "native:$reviewer_agent" '.sessions["reviewer-a01"] | .session_id == $sid and .compaction == "false" and ([.blocks[] | select(.kind == "REFERENCE") | .key]) == ["src/a.txt:L1-L2"]
      and ([.blocks[] | .kind] | index("FEATURE_CONTRACT") != null and index("ROLE_RULES") != null)' .agent-work/reviews/impl-attempt-01/reference-delivered.json >/dev/null \
  || fail "P1: reference-delivered.json 의 세션 기록에 Round 1 블록이 없음: $(cat .agent-work/reviews/impl-attempt-01/reference-delivered.json)"
grep -q '수정자 호출 중 작업 트리 변경 흔적 감지' "$TMP/run.log" && fail "P1: 수정자의 native 재실행 pass 가 '호출 중 죽음'으로 오판됨"
sim_agent "$APPROVE_JSON" || fail "P1: 리뷰어 R2 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P1: DONE 이 아님 (rc $RC, $(status) / $(reason))"
[ ! -s "$CLI_LOG" ] || fail "P1(R01): claude/codex CLI 가 불림: $(cat "$CLI_LOG")"
roles="$(jq -sr '[.[] | .role] | group_by(.) | map("\(.[0])=\(length)") | join(",")' .agent-work/usage.jsonl)"
[ "$roles" = "FIXER=1,REVIEWER=2,VALIDATOR=2,WORKER=2" ] || fail "P1: 역할별 native 호출 수가 다름: $roles"
[ "$(jq -sr '[.[] | .backend] | unique | join(",")' .agent-work/usage.jsonl)" = claude_native ] || fail "P1: native 가 아닌 usage 행이 있음"
[ "$(grep -c '^full-test$' "$MOCK_LOG")" = 1 ] && [ "$(grep -c '^unit-test$' "$MOCK_LOG")" = 1 ] || fail "P1: targeted test·최종 테스트가 1회씩이 아님: $(cat "$MOCK_LOG")"
jq -se '[.[] | select(.type=="DISPOSITION" and .role=="FIXER" and .issue_id=="R-01")] | length == 1' .agent-work/decisions.jsonl >/dev/null || fail "P1: native 수정자 판정이 원장에 DISPOSITION 으로 붙지 않음"
for f in request design implementation approach decisions; do [ ! -e ".agent-work/$f.md" ] || fail "P1: .agent-work/$f.md 가 생김"; done
pass "P1. R01 종단 — 검증자×2·워커·check-fix·리뷰어 R1·수정자·리뷰어 R2 가 전부 native 로 DONE, 결과 없는 재실행은 같은 요청(리뷰어 attempt 유지), CLI 0회"

# ---- P2·P3 공용: 리뷰어 Round 1 요청이 대기 중인 시점까지 다시 만든다(빠른 검사 없이) ----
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
  SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "$1: 워커 dispatch 실패"; worker_agent="$SIM_LAST_AGENT"
  run; expect_req REVIEWER "|impl-review-a01-round-01" NEW "$1/리뷰어 R1"
}

# ================= P2. R20 리뷰어 출력 계약 위반 =================
to_reviewer_r1 P2
sim_agent "{\"schema_version\":$RV,\"verdict\":\"APPROVE\",\"issues\":[{\"id\":\"R-01\"}]}" || fail "P2: dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] || fail "P2: 무효 출력이 REVIEW_OUTPUT_INVALID 가 아님 (rc $RC, $(reason))"
jq -e '.active==true and (.errors|length)>0' .agent-work/reviews/invalid-review.json >/dev/null || fail "P2: invalid-review.json 진단이 없음"
[ ! -e .agent-work/approved.fingerprint ] && [ ! -e .agent-work/.session-reviewer-a01.native.json ] || fail "P2: 무효 출력이 승인되거나 세션이 확정됨"
n="$(req_count)"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "P2: 재실행이 리뷰어를 다시 부르거나 다른 사유로 끝남 (rc $RC, $(reason), 요청 $n→$(req_count)개)"
pass "P2. R20 — native 리뷰어의 계약 위반 출력 → REVIEW_OUTPUT_INVALID, 재실행은 새 요청 0개로 같은 진단"

# ================= P7. 리뷰어 Round 1 의 압축 관측(true / 캡처에 없음 / false)에 따른 Round 2 참조 전달 =================
# 판정은 Round 1 수용 때 남긴 기록과 확정된 세션 원장으로만 한다 — Round 2 는 재실행 pass 에서 요청 발행 때와 같은 프롬프트로 수용돼야 한다(NATIVE_STALE_REQUEST 없음).
for mode in true missing false other-session stale-call lost-record lost-copy; do
  to_reviewer_r1 "P7/$mode"
  SIM_COMPACT="$([ "$mode" != true ] || echo 1)" sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "P7/$mode: 리뷰어 R1 dispatch 실패"; reviewer_agent="$SIM_LAST_AGENT"
  cap=".agent-work/native-agent/results/$(req_get '.request_id').capture.json"
  jq -e --argjson c "$([ "$mode" = true ] && echo true || echo false)" '.compaction_observed == $c' "$cap" >/dev/null || fail "P7/$mode: 캡처의 compaction_observed 전제가 다름: $(jq -c '.compaction_observed' "$cap")"
  if [ "$mode" = missing ]; then jq 'del(.compaction_observed)' "$cap" > "$cap.tmp" && mv "$cap.tmp" "$cap"; fi
  run; expect_req FIXER "|impl-fix-a01-round-01" NEW "P7/$mode/수정자"
  want="$mode"; [ "$mode" != missing ] || want=unknown; case "$mode" in other-session|stale-call|lost-record|lost-copy) want=false;; esac
  jq -e --arg sid "native:$reviewer_agent" --arg c "$want" '.sessions["reviewer-a01"] | .session_id == $sid and .compaction == $c
      and ([.blocks[] | select(.kind == "REFERENCE") | .key]) == (if $c == "false" then ["src/a.txt:L1-L2"] else [] end)' .agent-work/reviews/impl-attempt-01/reference-delivered.json >/dev/null \
    || fail "P7/$mode: 참조 전달 기록이 다름(기대 Agent $reviewer_agent, 압축 $want): $(jq -c '.sessions' .agent-work/reviews/impl-attempt-01/reference-delivered.json)"
  # other-session: 기록이 다른 대화(같은 key 에 결속된 이전 Agent)의 것이면 압축이 없었어도 생략하지 않는다
  if [ "$mode" = other-session ]; then rec=.agent-work/reviews/impl-attempt-01/reference-delivered.json; jq '.sessions["reviewer-a01"].session_id = "native:agent-previous"' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"; fi
  # stale-call: 원장은 이후 호출을 수용했는데 기록 갱신 전에 멈춘 경우 — 기록의 호출이 원장의 마지막 수용 호출과 다르면 생략하지 않는다
  if [ "$mode" = stale-call ]; then rec=.agent-work/reviews/impl-attempt-01/reference-delivered.json; jq '.sessions["reviewer-a01"].call = "impl-review-a01-round-00"' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"; fi
  SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "P7/$mode: 수정자 dispatch 실패"
  run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "P7/$mode/리뷰어 R2"
  [ "$(req_get '.resume_agent_id')" = "$reviewer_agent" ] || fail "P7/$mode: 리뷰어 Round 2 가 같은 Agent 재개가 아님"
  pp="$(req_get '.prompt_path')"
  if [ "$mode" = false ] || [ "$mode" = lost-record ] || [ "$mode" = lost-copy ]; then
    ! grep -q '^--- src/a.txt:L1-L2 ' "$pp" && grep -q '^- src/a.txt:L1-L2 (sha [0-9a-f]\{12\}): .*\/delivered\/[0-9a-f]\{12\}\.txt$' "$pp" && grep -q '^- FEATURE_CONTRACT feature-contract (sha ' "$pp" \
      || fail "P7/$mode: 압축 없음이 확인됐는데 Round 2 가 같은 블록을 다시 실음"
    # AC-016: 재실행 pass 전에 기록이 사라져도 발행 때 저장한 계획으로 같은 payload 를 렌더링해 수용한다.
    # 생략한 블록의 사본이 사라지면 리뷰어가 그 블록을 복원할 근거가 없었으므로 불수용(NATIVE_STALE_REQUEST)이다 — 기록 유실과 증거 유실은 다르다
    rec=.agent-work/reviews/impl-attempt-01/reference-delivered.json
    [ "$mode" != lost-record ] || rm -f "$rec"
    [ "$mode" != lost-copy ] || rm -f .agent-work/delivered/"$(grep '^- FEATURE_CONTRACT feature-contract (sha ' "$pp" | sed 's/.*(sha \([0-9a-f]*\)).*/\1/')".txt
  else
    grep -q '^--- src/a.txt:L1-L2 \[cited: src/a.txt:L1-L2\]' "$pp" && ! grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$pp" || fail "P7/$mode: 압축·불명인데 Round 2 가 참조 전문을 싣지 않음"
  fi
  sim_agent "$APPROVE_JSON" || fail "P7/$mode: 리뷰어 R2 dispatch 실패"
  if [ "$mode" = lost-copy ]; then
    run; [ "$RC" != 0 ] && grep -qF 'NATIVE_RESULT_REJECTED(NATIVE_STALE_REQUEST)' "$TMP/run.log" && grep -qF '생략한 블록의 사본이 없거나 바뀜' "$TMP/run.log" \
      && [ ! -e .agent-work/approved.fingerprint ] || fail "P7/lost-copy: 생략한 계약 사본이 사라졌는데 Round 2 를 수용함 (rc $RC): $(tail -3 "$TMP/run.log")"
    continue
  fi
  run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P7/$mode: Round 2 가 재실행 pass 에서 수용되지 않음 (rc $RC, $(status) / $(reason))"
  ! grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log" || fail "P7/$mode: 재실행 pass 가 다른 프롬프트를 렌더링함(NATIVE_STALE_REQUEST)"
  if [ "$mode" = lost-record ]; then
    [ ! -f "$rec" ] || ! jq -e '.sessions["reviewer-a01"].call == "impl-review-a01-round-02"' "$rec" >/dev/null || fail "P7/lost-record: 발행 기록이 사라졌는데 Round 2 블록을 수용 기록에 올림"
  fi
done
pass "P7. 리뷰어 R1 압축 true·캡처에 없음·기록이 다른 Agent 의 것·기록의 호출이 마지막 수용 호출과 다름 → R2 참조 전문 / false → 생략 안내, 기록은 실제 Agent ID 와 압축 상태에 결속, R2 는 재실행 pass 에서 그대로 수용, 재실행 전 기록 소실에도 같은 payload 로 수용하고 발행 기록 없는 블록은 올리지 않음, 생략 사본 소실은 불수용"


# ================= P4. 수정자 실행 중 계약 입력·판정 파일 변경 =================
# 수정자 프롬프트는 문서·리뷰 JSON 을 경로로만 가리킨다 — 재실행 pass 의 프롬프트 해시는 내용 변경을 못 본다. 요청에 저장한 불변 입력 지문으로 대조한다.
to_fixer() { # name
  to_reviewer_r1 "$1"
  sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "$1: 리뷰어 R1 dispatch 실패"
  run; expect_req FIXER "|impl-fix-a01-round-01" NEW "$1/수정자"
  [ -n "$(req_get '.input_fingerprint')" ] || fail "$1: 수정자 요청에 입력 지문이 없음"
}
LOOP=".claude/skills/feature/scripts/impl-review-loop.sh"
fixer_stale() { # name expected-detail-regex [direct]
  # direct: 리뷰 루프 단독 실행(exit 43). 계약 문서가 바뀌면 feature-run 은 리뷰 단계에 닿기 전에 impl 합의 PASS 무효 → NATIVE_PENDING_MISMATCH 로 먼저 멈추므로,
  #         수정자 호출 지점의 입력 지문 대조는 루프를 직접 불러 본다(러너 경로의 선행 차단은 아래에서 따로 확인).
  local id n rc_want=2; id="$(req_get '.request_id')"; n="$(req_count)"
  if [ "${3:-}" = direct ]; then rc_want=43; RC=0; bash "$LOOP" > "$TMP/run.log" 2>&1 || RC=$?; else run; fi
  [ "$RC" = "$rc_want" ] && grep -q 'NATIVE_RESULT_REJECTED(NATIVE_STALE_REQUEST)' "$TMP/run.log" \
    || fail "$1: 수정자 결과가 NATIVE_STALE_REQUEST 로 불수용되지 않음 (rc $RC)"
  [ -z "$2" ] || grep -qE "$2" "$TMP/run.log" || fail "$1: 불수용 사유에 '$2' 가 없음"
  [ ! -e .agent-work/.session-fixer-a01.native.json ] && [ "$(jq -r '.next_step' .agent-work/review-impl.json)" = FIXER_PENDING ] && [ ! -s "$CLI_LOG" ] \
    || fail "$1: 불수용인데 수정자 세션 확정·다음 라운드 전환·CLI 호출이 생김"
  grep -q 'fixed by fixer' src/a.txt || fail "$1: 수정자 변경이 자동 원복됨"
  # 재실행: 모델 0회로 같은 요청·같은 사유(문서가 바뀐 direct 사례는 러너의 다른 선행 게이트가 먼저 멈출 수 있어 루프 단독으로 다시 본다)
  if [ "${3:-}" = direct ]; then RC=0; bash "$LOOP" > "$TMP/run.log" 2>&1 || RC=$?; else run; fi
  [ "$RC" = "$rc_want" ] && grep -q 'NATIVE_RESULT_REJECTED(NATIVE_STALE_REQUEST)' "$TMP/run.log" && [ "$(req_get '.request_id')" = "$id" ] && [ "$(req_get '.state')" = REJECTED ] && [ "$(req_count)" = "$n" ] \
    || fail "$1: 불수용 뒤 재실행이 새 요청을 만들거나 다른 결과 (rc $RC, 요청 $n→$(req_count)개)"
}
FIX_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT"
cp .agent-work/feature-contract.json .agent-work/contract-state.json "$TMP/"; [ ! -f .agent-work/decisions.jsonl ] || cp .agent-work/decisions.jsonl "$TMP/journal.seed"
contract_seed() { # 픽스처 원복(파이프라인 동작 아님) — 정본·state·원장
  cp "$TMP/feature-contract.json" "$TMP/contract-state.json" .agent-work/
  if [ -f "$TMP/journal.seed" ]; then cp "$TMP/journal.seed" .agent-work/decisions.jsonl; else rm -f .agent-work/decisions.jsonl; fi
}
# (a) 요청 뒤 계약 정본이 바뀜(초안 수용) / 사용자 결정 추가 — 루프 단독 실행(러너는 impl 합의 PASS 무효로 먼저 멈춘다)
to_fixer "P4/정본"
SIM_SIDE="$FIX_SIDE" sim_agent "수정했다." || fail "P4/정본: 수정자 dispatch 실패"
contract_fixture_edit "$TMP/repo" '.approach.decisions[0].contract = "A contract changed after the fixer request."' && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "P4/정본: 픽스처 정본 변경 실패"
fixer_stale "P4/정본" "" direct
contract_seed
to_fixer "P4/사용자 결정"
SIM_SIDE="$FIX_SIDE" sim_agent "수정했다." || fail "P4/사용자 결정: 수정자 dispatch 실패"
CONTRACT_FIXTURE_QUESTION='요청 뒤 결정' CONTRACT_FIXTURE_ANSWER='B' contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl
fixer_stale "P4/사용자 결정" "" direct
contract_seed
# (b) 고칠 리뷰 JSON 변경
to_fixer "P4/review"
SIM_SIDE="$FIX_SIDE" sim_agent "수정했다." || fail "P4/review: 수정자 dispatch 실패"
rv=.agent-work/reviews/impl-attempt-01/reviewer-round-01.json
jq '.issues[0].required_outcome="요청 뒤에 바뀐 요구"' "$rv" > "$TMP/rv.tmp" && cat "$TMP/rv.tmp" > "$rv"
fixer_stale "P4/review" ""
# (c) 수정자 disposition 파일의 계약 위반 — 이번 리뷰에 없는 id / enum 밖 / 같은 id 둘 / 정의되지 않은 필드
disp_case() { # name disposition-lines
  to_fixer "$1"
  SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; printf '%s\n' $2 >> $DISP1" sim_agent "수정했다." || fail "$1: 수정자 dispatch 실패"
  fixer_stale "$1" 'disposition 파일'
  contract_seed
}
disp_case "P4/없는 id" "'{\"issue_id\":\"R-09\",\"disposition\":\"ACCEPT\",\"reason\":\"x\"}'"
disp_case "P4/enum 밖" "'{\"issue_id\":\"R-01\",\"disposition\":\"MAYBE\",\"reason\":\"x\"}'"
disp_case "P4/중복 id" "'{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"x\"}' '{\"issue_id\":\"R-01\",\"disposition\":\"REJECT\",\"reason\":\"y\"}'"
disp_case "P4/정의되지 않은 필드" "'{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"x\",\"round\":2}'"
# (g) 정상: 이번 리뷰의 issue 판정(REJECT) → 수용, 원장에 DISPOSITION, 다음 라운드 리뷰어로
to_fixer "P4/정상"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; echo '{\"issue_id\":\"R-01\",\"disposition\":\"REJECT\",\"reason\":\"contract:IMP-001 — 계약에 없는 요구\"}' >> $DISP1" sim_agent "수정했다." || fail "P4/정상: 수정자 dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "P4/정상 → 리뷰어 R2"
[ -f .agent-work/.session-fixer-a01.native.json ] || fail "P4/정상: 수정자 세션이 확정되지 않음"
jq -se '[.[] | select(.type=="DISPOSITION" and .role=="FIXER" and .disposition=="REJECT" and .attempt=="1" and .round==1)] | length >= 1' .agent-work/decisions.jsonl >/dev/null || fail "P4/정상: 판정이 원장에 붙지 않음"
grep -qF "$DISP1" "$(req_get '.prompt_path')" || fail "P4/정상: Round 2 리뷰어 입력이 수정자 판정 파일을 가리키지 않음"
contract_seed
# (h) 정상: 판정 없음(빈 파일)
to_fixer "P4/판정 없음"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt" sim_agent "수정했다." || fail "P4/판정 없음: 수정자 dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "P4/판정 없음 → 리뷰어 R2"
contract_seed
pass "P4. 수정자 실행 중 정본·사용자 결정·리뷰 JSON 변경, disposition 파일 위반(없는 id·enum·중복·필드) → NATIVE_STALE_REQUEST(자동 원복·재호출·세션 확정 없음), 정상 판정·판정 없음은 수용(원장 DISPOSITION)"

# ================= P3. R22 리뷰어 DOC_GAP → 사용자 결정 → review-gap 워커 =================
mkdir -p "$TMP/before-p3" && cp .agent-work/feature-contract.json .agent-work/contract-state.json "$TMP/before-p3/" && { [ ! -f .agent-work/decisions.jsonl ] || cp .agent-work/decisions.jsonl "$TMP/before-p3/"; }   # P3 이 정본·원장에 결정을 더하므로, P5·P6 이 합의를 다시 검증받지 않고 시작하도록 보존
restore_before_p3() { cp "$TMP/before-p3/feature-contract.json" "$TMP/before-p3/contract-state.json" .agent-work/; if [ -f "$TMP/before-p3/decisions.jsonl" ]; then cp "$TMP/before-p3/decisions.jsonl" .agent-work/; else rm -f .agent-work/decisions.jsonl; fi; rm -f .agent-work/doc-gap-contract-base.json .agent-work/contract-draft.toon .agent-work/contract-draft.base; }
to_reviewer_r1 P3
sim_agent "$(issue DOC_GAP UNDECIDED_APPROACH "Map 과 선형 탐색 중 무엇인가" '["Map","선형 탐색"]')" || fail "P3: dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "P3: DOC_GAP 이 REVIEW_DOC_GAP 이 아님 (rc $RC, $(reason))"
tag="$(jq -r '.gaps[0].tag' .agent-work/doc-gap-resume.json)"
n="$(req_count)"
run; [ "$RC" = 2 ] && [ "$(req_count)" = "$n" ] || fail "P3: 답 없는 재실행이 모델을 부름 (rc $RC, 요청 $n→$(req_count)개)"
CONTRACT_FIXTURE_QUESTION='Map 과 선형 탐색 중 무엇인가' CONTRACT_FIXTURE_ANSWER=Map contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl REVIEW_ISSUE "$tag"
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 "$tag"
run; expect_req WORKER "review-gap|review-gap" RESUME "P3/review-gap 워커"
[ "$(req_get '.resume_agent_id')" = "$worker_agent" ] || fail "P3: review-gap 워커가 같은 워커 Agent 재개가 아님"
grep -q 'REVIEW GAP CONTEXT\|사용자 결정' "$(req_get '.prompt_path')" || fail "P3: review-gap payload 에 사용자 결정 문맥이 없음"
idle_rerun "P3/review-gap 워커"
SIM_SIDE='echo "gap decision applied" >> src/a.txt' sim_agent "$DONE_JSON" || fail "P3: review-gap dispatch 실패"
run; expect_req REVIEWER "|impl-review-a02-round-01" NEW "P3/새 리뷰 시도"
[ "$(jq -r '.next_step' .agent-work/doc-gap-resume.json)" = REVIEW_PENDING ] && [ -f .agent-work/review-gap-result.json ] || fail "P3: review-gap 워커 완료가 기록되지 않음"
sim_agent "$APPROVE_JSON" || fail "P3: 리뷰어 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P3: DONE 이 아님 (rc $RC, $(status) / $(reason))"
[ ! -s "$CLI_LOG" ] || fail "P3: claude/codex CLI 가 불림: $(cat "$CLI_LOG")"
[ "$(jq -sr '[.[] | select(.role=="VALIDATOR" or .role=="DESIGNER")] | length' .agent-work/usage.jsonl)" = 0 ] || fail "P3: DOC_GAP 해결에 검증자·디자이너가 다시 불림"
pass "P3. R22 — native 리뷰어 DOC_GAP → 사용자 결정 → review-gap 워커(같은 Agent 재개, unit 밖 호출 지점) → 새 리뷰 시도 APPROVE → DONE, 검증자·디자이너 0회"

# ================= P5·P6. 후속 경계(check-fix·review-gap)의 세션 교체 =================
# 교체 임계치(100)를 마지막 워커 호출의 컨텍스트(sim 전사: 2005)가 넘는다. unit 이 하나뿐이라 unit 경계에서는 교체가 없고, 결속된 source tree 를 가진 후속 호출 직전에만 교체한다.
followup_rotation_assert() { # name site evidence-kind evidence-ref-suffix
  local name="$1" site="$2" kind="$3" ref_suffix="$4" payload
  jq -e --arg site "$site" --arg kind "$kind" --arg suffix "$ref_suffix" '.version == 2 and .generation == 2 and .last_completed_unit == "01-core" and .next_site == $site
    and .source_evidence.kind == $kind and (.source_evidence.ref | endswith($suffix)) and (.source_tree | test("^[0-9a-f]{40,64}$")) and (has("next_unit") | not)' .agent-work/worker-handoff.json >/dev/null \
    || fail "$name: handoff v2(next_site $site, 근거 $kind)가 아님: $(cat .agent-work/worker-handoff.json 2>/dev/null)"
  [ "$(jq -r '.generation' .agent-work/worker-session.json)" = 2 ] || fail "$name: 저널 세대가 2 가 아님"
  jq -e --arg site "$site" '.rotations | length == 1 and (.[0] | .boundary == "followup" and .next_site == $site and .last_completed_unit == "01-core")' .agent-work/worker-session.json >/dev/null \
    || fail "$name: rotations 항목에 followup 경계·next_site($site)가 없음: $(jq -c '.rotations' .agent-work/worker-session.json)"
  payload="$(req_get '.prompt_path')"
  grep -qF '[IMPLEMENTATION CONTEXT]' "$payload" && grep -qF '"completed_units"' "$payload" || fail "$name: fresh 후속 호출 payload 에 문맥 블록 전문이 없음"
  # 전문은 compact JSON(design.md 4.12), unit 밖 호출의 계약 블록은 [FEATURE CONTRACT] — delivery.contract 의 bytes 는 payload 의 그 블록(끝 개행 제외)
  [ "$(sed -n '/^\[IMPLEMENTATION CONTEXT\]$/,/^\[\/IMPLEMENTATION CONTEXT\]$/p' "$payload" | sed '1d;$d')" = "$(jq -c . .agent-work/implementation-context.json)" ] \
    || fail "$name: fresh 후속 호출의 문맥 블록이 compact JSON 이 아님"
  [ "$(req_get '.pre_state.delivery' | jq -c '.contract | [.format, .block, .bytes]')" \
    = "$(jq -nc --argjson b "$(printf '%s' "$(sed -n '/^\[FEATURE CONTRACT\]$/,/^\[\/FEATURE CONTRACT\]$/p' "$payload")" | LC_ALL=C wc -c | tr -d ' ')" '["toon","feature",$b]')" ] \
    || fail "$name: delivery.contract 가 [FEATURE CONTRACT] 블록과 다름: $(req_get '.pre_state.delivery' | jq -c '.contract')"
  grep -q '워커 문맥 전달 \[.*\]: full — fresh 세션 최초 턴(후속 단계)' "$TMP/run.log" || fail "$name: 후속 호출의 문맥 전달 로그가 없음"
  [ "$(req_get '.session_intent')" = NEW ] && [ "$(req_get '.resume_agent_id // empty')" = "" ] || fail "$name: fresh 워커 호출이 아님(session_intent $(req_get '.session_intent'))"
}
restore_before_p3
reset_pipeline_state
export WORKER_SESSION_ROTATE_INPUT_TOKENS=100
run; expect_req WORKER "01-core|worker" NEW "P5/워커"
SIM_SIDE='echo "BAD token by worker" >> src/a.txt' sim_agent "$DONE_JSON" || fail "P5: 워커 dispatch 실패"; p5_agent="$SIM_LAST_AGENT"
run; expect_req WORKER "check-fix|check-fix-01" NEW "P5/check-fix"
followup_rotation_assert "P5" check-fix unit_done "units/01-core/done-tree.json"
SIM_SIDE="grep -v BAD src/a.txt > $TMP/a.clean; cat $TMP/a.clean > src/a.txt" sim_agent "$DONE_JSON" || fail "P5: check-fix dispatch 실패"
[ "$SIM_LAST_TOOL" = Agent ] && [ "$SIM_LAST_AGENT" != "$p5_agent" ] || fail "P5: 새 세대 check-fix 가 새 Agent 가 아님"
run; expect_req REVIEWER "|impl-review-a01-round-01" NEW "P5/리뷰어 R1"
sim_agent "$APPROVE_JSON" || fail "P5: 리뷰어 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P5: DONE 이 아님 (rc $RC, $(status) / $(reason))"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS
pass "P5. check-fix 직전 교체 — 마지막 unit 의 done tree 결속 + 임계치 충족 → handoff v2(next_site check-fix)·rotations followup·fresh 워커 호출에 문맥 전문, 새 Agent 수용 뒤 DONE"

restore_before_p3
export WORKER_SESSION_ROTATE_INPUT_TOKENS=100
to_reviewer_r1 P6
p6_agent="$worker_agent"
sim_agent "$(issue DOC_GAP UNDECIDED_APPROACH "Map 과 선형 탐색 중 무엇인가" '["Map","선형 탐색"]')" || fail "P6: dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "P6: DOC_GAP 이 REVIEW_DOC_GAP 이 아님 (rc $RC, $(reason))"
tag="$(jq -r '.gaps[0].tag' .agent-work/doc-gap-resume.json)"
CONTRACT_FIXTURE_QUESTION='Map 과 선형 탐색 중 무엇인가' CONTRACT_FIXTURE_ANSWER=Map contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl REVIEW_ISSUE "$tag"
contract_fixture_gap_dec "$TMP/repo" DEC-902 IMP-001 "$tag"
run; expect_req WORKER "review-gap|review-gap" NEW "P6/review-gap 워커"
followup_rotation_assert "P6" review-gap doc_gap "doc-gap-resume.json"
grep -q 'REVIEW GAP CONTEXT\|사용자 결정' "$(req_get '.prompt_path')" || fail "P6: review-gap payload 에 사용자 결정 문맥이 없음"
SIM_SIDE='echo "gap decision applied" >> src/a.txt' sim_agent "$DONE_JSON" || fail "P6: review-gap dispatch 실패"
[ "$SIM_LAST_TOOL" = Agent ] && [ "$SIM_LAST_AGENT" != "$p6_agent" ] || fail "P6: 새 세대 review-gap 이 새 Agent 가 아님"
run; expect_req REVIEWER "|impl-review-a02-round-01" NEW "P6/새 리뷰 시도"
sim_agent "$APPROVE_JSON" || fail "P6: 리뷰어 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P6: DONE 이 아님 (rc $RC, $(status) / $(reason))"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS
pass "P6. review-gap 직전 교체 — 체크포인트 source tree 결속 + 임계치 충족 → handoff v2(next_site review-gap, 근거 doc_gap)·rotations followup·fresh 워커 호출에 문맥 전문, 새 Agent 수용 뒤 DONE"

# ================= P8. 리뷰 교착 → 사용자 리뷰 결정(FIX) → 새 attempt 수정자(native 42/43) =================
# 결정은 수용 직후 새 attempt 에 연결되고(CONSUMED) 결과 없는 재실행은 같은 수정자 요청을 재제시한다(결정 재소비·새 요청 없음).
# 수정자 Agent 가 리뷰 결정 원장을 건드리면 재실행 pass 가 요청 발행 때의 해시와 대조해 받지 않는다. 원장을 되돌리면 이어진다.
restore_before_p3
to_reviewer_r1 P8
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]")" || fail "P8: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "P8/수정자 R1"
SIM_SIDE="echo 'fixer try' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "P8: 수정자 dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "P8/리뷰어 R2"
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]" | jq -c '.issues[0].origin="UNRESOLVED_PREVIOUS" | .issues[0].previous_issue_id="R-01"')" || fail "P8: 리뷰어 R2 dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] || fail "P8: 교착이 REVIEW_ESCALATION 이 아님 (rc $RC, $(reason))"
jq '.resolutions[0].action="FIX"' .agent-work/review-resolution.template.json > "$TMP/p8-answer.json"
role_reqs() { cat "$ND"/requests/*.json 2>/dev/null | jq -r '.role' | grep -cE "^($1)$" || true; }
vw_before="$(role_reqs 'VALIDATOR|WORKER|DESIGNER')"
contract_before="$( (source .claude/skills/feature/scripts/lib/bootstrap.sh; consensus_pass_fingerprint design; consensus_pass_fingerprint impl; cat .agent-work/units/*/done.json) | shasum -a 256)"
: > "$MOCK_LOG"
RC=0; bash "$RUN" --review-resolution "$TMP/p8-answer.json" > "$TMP/run.log" 2>&1 || RC=$?
expect_req FIXER "|impl-fix-a02-round-01" NEW "P8/결정 뒤 수정자"
grep -qF 'review-resolution-fixer-input.json' "$(req_get '.prompt_path')" || fail "P8: 수정자 요청이 FIX 이슈만 담은 입력을 가리키지 않음"
[ "$(jq -r .next_step .agent-work/review-escalation-resume.json)" = CONSUMED ] || fail "P8: 결정이 새 attempt 에 연결되지 않음"
idle_rerun "P8/결과 없는 재실행"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] || fail "P8: 재실행이 결정을 다시 소비함"
SIM_SIDE='echo "fixer after decision" >> src/a.txt; echo "{\"forged\":true}" >> .agent-work/review-resolutions.jsonl' sim_agent "수정했다." || fail "P8: 결정 뒤 수정자 dispatch 실패"
run; [ "$RC" != 0 ] && [ "$RC" != 42 ] && grep -q 'REVIEW_RESOLUTION_TAMPERED' "$TMP/run.log" || fail "P8: 수정자 Agent 의 원장 변조를 받음 (rc $RC)"
run; [ "$RC" = 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_TAMPERED ] || fail "P8: 변조 뒤 재실행이 TAMPERED 로 멈추지 않음 (rc $RC, $(reason))"
grep -v forged .agent-work/review-resolutions.jsonl > "$TMP/ledger.clean"; cat "$TMP/ledger.clean" > .agent-work/review-resolutions.jsonl
run; expect_req REVIEWER "|impl-review-a02-round-02" NEW "P8/새 attempt 리뷰어"
grep -qF '[USER REVIEW DECISION' "$(req_get '.prompt_path')" || fail "P8: 새 attempt 리뷰어 입력에 결정 출처 블록이 없음"
sim_agent "$APPROVE_JSON" || fail "P8: 새 attempt 리뷰어 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "P8: DONE 이 아님 (rc $RC, $(status) / $(reason))"
[ "$contract_before" = "$( (source .claude/skills/feature/scripts/lib/bootstrap.sh; consensus_pass_fingerprint design; consensus_pass_fingerprint impl; cat .agent-work/units/*/done.json) | shasum -a 256)" ] \
  || fail "P8: 리뷰 결정이 합의 지문·unit 완료 기록을 바꿈"
[ "$(role_reqs 'VALIDATOR|WORKER|DESIGNER')" = "$vw_before" ] && [ ! -s "$CLI_LOG" ] || fail "P8: 결정 뒤 검증자·디자이너·워커 요청 또는 CLI 호출이 생김"
pass "P8. native 리뷰 교착 → --review-resolution FIX → 새 attempt 수정자(42, 결과 없는 재실행은 같은 요청), 수정자 Agent 의 원장 변조 불수용 → 복구 뒤 새 리뷰어 → DONE, 계약 불변"

# ================= P9. R22 — 남은 native 워커 요청 위에서 재합의가 필요한 계약 변경 =================
# 워커 요청이 RESULT_READY·PREPARED 인 채 design 결정(scope=design)이 원장에 붙으면 design PASS 가 무효다. 러너는 그 요청으로 stage 를 올리지 않고 멈춘다 —
# 옛 계약의 요청을 다시 내거나 결과를 받지 않고, 재합의 검증자도 부르지 않는다(요청 state 보존, 재실행도 같은 사유). 원장은 append-only 라 되돌릴 수 없으므로
# 정식 경로는 사용자 결정 뒤 discard → 재실행이고, 그때 design 부터 다시 합의한다.
# feature_007(AC-02·03): 원장 끝에 붙인 결정은 아직 후보라 수용 전 게이트가 먼저 멈춘다 — RESULT_READY 위는 CONTRACT_CHANGE_BLOCKED,
#   PREPARED 위는 요청 폐기를 담은 승인 계획(CONTRACT_CHANGE_APPROVAL_REQUIRED). 승인 뒤 적용(--contract-change-apply)하면 design 부터 재합의한다.
apply_latest_plan() { # name — 수용 전 게이트가 남긴 최신 계획을 적용한다(사용자 승인 뒤의 --contract-change-apply, 모델 0회)
  local plan; plan="$(ls -t .agent-work/contract-change/plans/*.json 2>/dev/null | head -1)"
  [ -n "$plan" ] || fail "$1: 변경 계획이 없음"
  contract_fixture_approved_run .claude/skills/feature/scripts/feature-run.sh --contract-change-apply "$(jq -r .plan_id "$plan")" > "$TMP/apply.log" 2>&1 || { tail -20 "$TMP/apply.log"; fail "$1: 승인 계획 적용 실패"; }
}
p9_stale() { # name want-state ud-id
  contract_fixture_decision "$TMP/repo" "$3" design || fail "$1: 픽스처 결정 추가 실패"
  local id n; id="$(req_get '.request_id')"; n="$(req_count)"
  for pass_no in 1 2; do
    : > "$CLI_LOG"; run
    want=CONTRACT_CHANGE_BLOCKED; [ "$2" != PREPARED ] || want=CONTRACT_CHANGE_APPROVAL_REQUIRED
    [ "$RC" = 2 ] && [ "$(reason)" = "$want" ] || fail "$1(실행 $pass_no): 재합의가 필요한 변경 뒤 수용 전 게이트($want)로 멈추지 않음 (rc $RC, $(status) / $(reason))"
    [ "$(req_get '.request_id')" = "$id" ] && [ "$(req_get '.state')" = "$2" ] && [ "$(req_count)" = "$n" ] && [ ! -s "$CLI_LOG" ] \
      || fail "$1(실행 $pass_no): 요청이 바뀌거나 새 요청·CLI 호출이 생김 ($(req_get '.request_id') $(req_get '.state'), 요청 $n→$(req_count)개)"
    ! grep -q 'FEATURE-NATIVE-DISPATCH' "$TMP/run.log" || fail "$1: 무효 합의 위에서 dispatch 안내가 나옴"
  done
}
p9_rediscuss() { # name discard|apply — 처리 중 요청은 사용자 결정 뒤 discard 하고 변경 계획을 승인·적용, PREPARED 요청은 계획의 폐기 조치로 적용. 그 뒤 재실행은 design 검증자부터
  if [ "$2" = discard ]; then
    ( bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$(req_get '.request_id')" ) > "$TMP/discard.log" 2>&1 || { cat "$TMP/discard.log"; fail "$1: discard 실패"; }
    run; [ "$RC" = 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || fail "$1: discard 뒤 변경 계획으로 멈추지 않음 (rc $RC, $(reason))"
  fi
  apply_latest_plan "$1"
  run; expect_req VALIDATOR "|design-validator-round-01" NEW "$1/적용 뒤 재합의"
}
reset_pipeline_state
run; expect_req WORKER "01-core|worker" NEW "P9/워커"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "P9: 워커 dispatch 실패"
p9_stale "P9/RESULT_READY" RESULT_READY UD-900
[ ! -f .agent-work/usage.jsonl ] || [ "$(jq -sr '[.[] | select(.role=="WORKER")] | length' .agent-work/usage.jsonl)" = 0 ] || fail "P9: 무효 합의 위에서 워커 결과가 소비됨"
git checkout -q -- src   # 사용자 결정: 그 결과를 버린다 — discard 는 작업 트리가 호출 전 tree 일 때만 받는다
p9_rediscuss "P9/RESULT_READY" discard
sim_agent "$PASS_JSON" || fail "P9: design 재합의 dispatch 실패"
run; expect_req VALIDATOR "|impl-validator-round-01" NEW "P9/impl 재합의"
sim_agent "$PASS_JSON" || fail "P9: impl 재합의 dispatch 실패"
run; expect_req WORKER "01-core|worker" NEW "P9/재합의 뒤 워커"
p9_stale "P9/PREPARED" PREPARED UD-901
p9_rediscuss "P9/PREPARED" apply
pass "P9. R22·feature_007 — 워커 요청 RESULT_READY·PREPARED 위의 design 결정 → 수용 전 게이트(BLOCKED / 폐기 조치를 담은 승인 계획, 요청·state 보존, 재실행도 같은 사유, dispatch·검증자·CLI·결과 소비 0), 승인 적용 뒤 design 부터 재합의"

echo "[SMOKE OK] native pipeline"
