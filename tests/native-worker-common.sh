#!/usr/bin/env bash
# =============================================================
# native Agent 워커 스모크 공용 fixture — tests/smoke-native-worker*.sh 가 source 한다(단독 실행 아님, run-smokes.sh 대상 아님).
# 세 파일은 각자 이 파일을 source 해 자기 임시 저장소($TMP, 프로세스마다 다름)를 만들므로 동시에 돌아도 서로 독립이다.
#   tests/smoke-native-worker.sh          A·B·C·D·G2·G3·E·G7
#   tests/smoke-native-worker-rotation.sh E2·N (세션 교체 판단)
#   tests/smoke-native-worker-guards.sh   F·G·H·I·J·K·L·M
# tests/smoke-native-discard-recovery.sh 도 unit 다섯 개로 이 파일을 쓴다.
#
# native Agent 워커 스모크 (모델 호출 0회 — 실제 feature-run.sh + 훅 입력·Agent 전사 fixture + mock codex)
# WORKER 만 claude 모델(CLAUDE_BACKEND=native)로 두고 나머지 역할은 codex mock 으로 고정한다. "메인 세션 + Claude Code" 는 sim_agent 가 흉내 낸다
# (tests/smoke-native-bridge.sh 와 같은 방식 — 전사·훅 페이로드 모양은 Claude Code 2.1.330 실모델 POC 에서 관측한 것).
#
# 사례
#   A. R16 + verify worker-fix : unit 01→02→03 을 exit 42 를 거쳐 진행 — 01 은 NEW Agent, 02·03 은 같은 agent id 의 RESUME(SendMessage).
#        결과 없는 재실행은 같은 요청 재제시(테스트·검사 재실행 없음). 최종 TEST_CMD 1회 실패 → verify worker-fix 요청(unit 밖 호출 지점) → 수용 → 재리뷰 → DONE.
#        워커에 claude -p / codex CLI 0회.
#   B. 범위 위반 : native 워커가 feature-scope 밖 파일을 바꿈 → SCOPE_VIOLATION (호출 전 tree 는 요청에 저장된 값 — 재실행 pass 가 덮어쓰지 않는다), 자동 원복 없음.
#   C. R15 : 코드를 바꾸고 쓸 수 있는 결과 없이 끝남 → WORKER_OUTCOME_UNCERTAIN, 가드 기록, 재실행도 새 요청 0개로 같은 사유.
#   D. test-fix : targeted test 실패 → test-fix-01 요청(같은 Agent 재개) → 결과 없는 재실행이 테스트를 다시 돌리지 않음 → 수용 뒤 재검증.
#   E. R18 : 세대 교체 — 유효한 worker-handoff.json 뒤에는 NEW Agent 요청, 재실행 pass 가 handoff 의 source tree 대조에 걸리지 않음. handoff 변조 → WORKER_SESSION_MISMATCH(새 Agent 없음).
#   F. R17 : 원장이 다른 메인 세션에 결속 → WORKER_SESSION_MISMATCH, 요청 미발행.
#   G. R27 : backend 필드 없는(= claude -p 로 시작한) 저널 → WORKER_SESSION_MISMATCH, 묵시적 마이그레이션 없음.
#   H. 워커 실행 중 정본(그 unit closure 레코드)·사용자 결정 원장 변경 → impl 합의 무효이므로 NATIVE_PENDING_CONTRACT_STALE(재합의 게이트 우회 없음, 결과 미수용).
#      합의 입력이 아닌 변경(검사 설정 등)은 K·L 이 수용 직전 입력 지문 대조(NATIVE_STALE_REQUEST)로 본다.
#   I. 워커 요청 대기 중 WORKER_MODEL 을 codex 모델로 변경 → NATIVE_PENDING_BACKEND_CHANGED, CLI 0회, 설정 원복 시 같은 요청 수용.
#   N. native 교체 판단 : unit·세대·Agent 의 모든 호출 행의 context_peak — 비율·절대 상한(설정 줄 없어도 기본 200000·바로 아래 값은 유지)·임계치 미만·압축·진행 중 초과·누적만 초과·경계 재평가(저널 일치·반복 시 중복 교체 없음/완료 직후 중단/외부 tree 변경/완료 tree 증거 없음/저널 대체/부모 세션 변경/계약 변경/원장 상세 불일치)·정상 완료 경계의 원장 불일치·다른 메인 세션의 재실행 pass·마지막 unit·handoff 변조·전체 비활성·상한만 끔·설정 형식 오류.
#   M. 구현 후 미결정(UNDECIDED) → 체크포인트 정리 뒤 검증자·디자이너 0회로 같은 Agent RESUME(규칙·문맥 full), 결과 수용 → DONE.
#      (사용자 결정의 계약 반영·범위 확장을 거치는 DOC_GAP 재개는 DOC_GAP 경로의 journal 전환(U05)과 함께 되살린다)
# check-fix·review-gap 호출 지점의 native 재실행 pass 는 tests/smoke-native-pipeline.sh 가 실행한다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-worker-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/transcripts" "$TMP/state"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT
unset CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO
# 메인 Claude Code 프로세스 pid — 이 세션 안에서 돌리면 물려받는다. 남겨 두면 방금 만든 임시 agent 정의가 그 프로세스보다 새것이라 러너의 등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED)가 멈춘다. 그 게이트는 tests/smoke-native-agent-definitions.sh 가 본다
unset CLAUDE_PID
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$TMP/repo/.claude/hooks/" || fail "훅 복사 실패"
HOOK="$TMP/repo/.claude/hooks/feature_native_agent.sh"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
export CLI_LOG="$TMP/cli.log" MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/state"; : > "$CLI_LOG"; : > "$MOCK_LOG"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
# claude CLI 는 어떤 경우에도 불리면 안 된다. codex mock 은 스키마로 역할을 판별한다(검증자 PASS / 리뷰어 APPROVE) — 워커 스키마로 불리면 실패.
cat > "$TMP/bin/claude" <<'EOS'
#!/usr/bin/env bash
echo "claude $*" >> "$CLI_LOG"; exit 9
EOS
cat > "$TMP/bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; schema=""; help=0
while [ "$#" -gt 0 ]; do case "$1" in
  --help) help=1; shift;; -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; *) shift;;
esac; done
[ "$help" = 0 ] || { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
case "$schema" in
  *'"blocking_issues"'*) echo "codex validator" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out";;
  *'"context_updates"'*) echo "codex WORKER" >> "$CLI_LOG"; exit 9;;
  *'"issues"'*) echo "codex reviewer" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo "codex other" >> "$CLI_LOG";;
esac
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
EOS
cat > "$TMP/bin/full-test" <<'EOS'
#!/usr/bin/env bash
echo full-test >> "$MOCK_LOG"
# touch-on-fail: 실패하는 실행이 범위 안 파일을 고친다(TEST/LINT 가 작업 트리를 바꿔 승인 지문이 어긋난 상태를 흉내 낸다 — 한 번만)
[ ! -f "$MOCK_STATE/fail-full" ] || { rm -f "$MOCK_STATE/fail-full"; [ ! -f "$MOCK_STATE/touch-on-fail" ] || { rm -f "$MOCK_STATE/touch-on-fail"; echo "touched by test" >> src/u03.txt; }; echo "full test failed"; exit 1; }
EOS
chmod +x "$TMP/bin/claude" "$TMP/bin/codex" "$TMP/bin/full-test"
sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
  s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"native\"|; s|^WORKER_MODEL=.*|WORKER_MODEL=\"claude-opus-5-5\"|; s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"gpt-6-sol\"|; \
  s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"gpt-6.2-astra\"|; s|^REVIEWER_MODEL=.*|REVIEWER_MODEL=\"gpt-5.6-sol\"|; s|^FIXER_MODEL=.*|FIXER_MODEL=\"gpt-5.6-sol\"|; \
  s|^WORKER_SESSION_ROTATE_INPUT_TOKENS=.*|WORKER_SESSION_ROTATE_INPUT_TOKENS=\"\${WORKER_SESSION_ROTATE_INPUT_TOKENS:-1000000}\"|; \
  s|^WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=.*|WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=\"\${WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS:-200000}\"|" "$CFG" && rm -f "$CFG.bak"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
# unit 목록은 source 하는 파일이 먼저 정할 수 있다(앞의 셋 이상 — id 앞의 두 자리가 파일·테스트 이름이다)
NATIVE_WORKER_UNITS="${NATIVE_WORKER_UNITS:-01-intake 02-drop 03-reassign}"
mkdir -p src && for u in $NATIVE_WORKER_UNITS; do echo "base ${u%%-*}" > "src/u${u%%-*}.txt"; done; echo "outside base" > src/outside.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
# 계약 정본: 공용 fixture 의 IMPL 계약(unit 은 NATIVE_WORKER_UNITS)(targeted test argv = ["bash", "$TMP/bin/test-NN"]). projection 은 러너가 만든다
source "$PROJECT_SRC/tests/contract-fixture.sh"
FID=smoke-native-worker
printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
export CONTRACT_FEATURE_ID="$FID"
contract_accept_file() { # contract-json-file — 초안(base 포함)을 쓰고 러너 없이 수용한다(오케스트레이터의 초안 수용과 같은 함수)
  contract_fixture_write "$TMP/repo" "$1" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패($1)"
}
unit_specs=()
for u in $NATIVE_WORKER_UNITS; do
  unit_specs+=("$u:src/u${u%%-*}.txt:$TMP/bin/test-${u%%-*}"); u="${u%%-*}"
  # tamper-$u.sh: 테스트 픽스처 — 그 unit 의 targeted test 가 한 번 실행하고 지우는 스크립트(수용과 완료 사이의 상태 변조를 흉내 낸다)
  printf '%s\n' '#!/usr/bin/env bash' "echo test-$u >> \"$MOCK_LOG\"" "[ ! -f \"$MOCK_STATE/fail-test-$u\" ] || { rm -f \"$MOCK_STATE/fail-test-$u\"; echo \"unit $u test failed\"; exit 1; }" \
    "[ ! -f \"$MOCK_STATE/tamper-$u.sh\" ] || { bash \"$MOCK_STATE/tamper-$u.sh\"; rm -f \"$MOCK_STATE/tamper-$u.sh\"; }" > "$TMP/bin/test-$u"
  chmod +x "$TMP/bin/test-$u"
done
contract_fixture_json "$FID" IMPL "${unit_specs[@]}" \
  | jq '.units[0].title = "접수" | .units[1].title = "Drop" | .units[2].title = "재배정"' > "$TMP/contract.json"
contract_accept_file "$TMP/contract.json"
consensus_pass() { # 합의 PASS 체크포인트를 현재 정본으로 만든다(codex mock 검증자 PASS) — CLI 기록은 비운다
  local t; for t in design impl; do bash .claude/skills/feature/scripts/consensus-loop.sh "$t" > "$TMP/consensus-$t.log" 2>&1 || { cat "$TMP/consensus-$t.log"; fail "픽스처: $t 합의 PASS 체크포인트 생성 실패"; }; done
  : > "$CLI_LOG"
}
consensus_pass

RUN=".claude/skills/feature/scripts/feature-run.sh"
ND="$TMP/repo/.agent-work/native-agent"
DONE_JSON='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
RC=0
run() { RC=0; bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_get() { jq -r "$1" "$(req_file)"; }
req_count() { ls "$ND/requests"/*.json 2>/dev/null | wc -l | tr -d ' '; }
discard() { bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$(req_get '.request_id')" > "$TMP/discard.log" 2>&1 || { cat "$TMP/discard.log"; fail "discard 실패"; }; }
reset_tree() { # 테스트 환경 정리 — 파이프라인 동작 아님
  git checkout -q -- src
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-result.json .agent-work/review-impl.json .agent-work/approved.fingerprint .agent-work/reviews/impl-attempt-* .agent-work/.session-* \
    .agent-work/worker-session.json .agent-work/worker-handoff.json .agent-work/usage.jsonl .agent-work/worker-outcome.guard.json .agent-work/worker-*.tree "$ND" "$MOCK_STATE"/fail-*
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
  : > "$MOCK_LOG"; : > "$CLI_LOG"
}

# ---- 메인 세션 + Claude Code 흉내 (smoke-native-bridge.sh 와 같은 모양) ----
# 실제 Claude Code 와 같이 도구 호출마다 tool_use_id 가 다르고, dispatch 직후 PostToolUse(실측 응답 모양)가 온다 — 기본 경로는 DISPATCHING → DISPATCHED → RESULT_READY 다.
# SIM_DENY(거부 사유): 이 스킬의 훅은 통과시켰지만 다른 PreToolUse 훅이 같은 호출을 거부했다 — 메인 전사에 거부 결과만 남고 Agent 는 실행되지 않는다.
SIM_OUT=""; SIM_LAST_AGENT=""; SIM_LAST_TOOL=""; SIM_SEQ=0; SIM_TU=""
MAIN_TR="$TMP/transcripts/main-sess-main.jsonl"; mkdir -p "$TMP/transcripts"; : > "$MAIN_TR"
# SIM_USAGE_1 / SIM_USAGE_2: 전사의 두 API 요청(작업 요청 · 보고 요청)이 싣는 usage(JSON). 지정하지 않으면 아래 기본값이다.
# SIM_MID: 두 요청 사이에 그대로 넣을 전사 레코드(JSON 줄 — 추가 요청·compact_boundary 등).
SIM_USAGE_1_DEFAULT='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":100,"output_tokens":50}'
SIM_USAGE_2_DEFAULT='{"input_tokens":5,"cache_read_input_tokens":2000,"cache_creation_input_tokens":0,"output_tokens":70}'
sim_agent() { # report-text   환경: SIM_SIDE(Agent 부작용 명령) SIM_DENY SIM_USAGE_1 SIM_USAGE_2 SIM_MID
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
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --argjson u "${SIM_USAGE_1:-$SIM_USAGE_1_DEFAULT}" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m1-" + ($a)), model:$m, stop_reason:"tool_use", usage:$u, content:[{type:"tool_use", name:"Edit", input:{}}]}}'
    [ -z "${SIM_MID:-}" ] || printf '%s\n' "$SIM_MID"
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg r "$report" --argjson u "${SIM_USAGE_2:-$SIM_USAGE_2_DEFAULT}" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m2-" + ($a)), model:$m, stop_reason:"tool_use", usage:$u, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
  } >> "$tr"
  jq -n --arg a "$aid" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}
expect_req() { # scope tag intent  — 방금 러너가 exit 42 로 낸 요청
  [ "$RC" = 42 ] || fail "$4: exit 42 가 아님 (rc $RC, status $(status) / $(reason))"
  [ "$(status)" = NATIVE_AGENT_REQUIRED ] || fail "$4: run-state status 가 NATIVE_AGENT_REQUIRED 가 아님: $(status)"
  [ "$(req_get '.slot')" = "WORKER|$1|$2" ] || fail "$4: 요청의 호출 지점이 다름: $(req_get '.slot') (기대 WORKER|$1|$2)"
  [ "$(req_get '.session_intent')" = "$3" ] || fail "$4: session_intent 가 $3 가 아님: $(req_get '.session_intent')"
}

ctx_block() { sed -n '/^\[IMPLEMENTATION CONTEXT\]$/,/^\[\/IMPLEMENTATION CONTEXT\]$/p' "$1" | sed '1d;$d'; }   # payload 의 ${IMPL_CONTEXT} 자리   # G2·M 이 같이 쓴다
