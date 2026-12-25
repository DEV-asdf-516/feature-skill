#!/usr/bin/env bash
# =============================================================
# native Agent bridge 스모크의 공용 준비 — 임시 저장소·mock CLI·메인 세션과 Claude Code 흉내(sim_*)·advisor 사례 함수
# 파일 경로: tests/native-bridge-fixture.sh
# tests/smoke-native-bridge.sh · smoke-native-bridge-recovery.sh · smoke-native-cost-budget.sh 가 source 한다. 직접 실행하지 않는다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/transcripts"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT
unset CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC
# 이 스모크를 띄운 바깥 feature-run.sh 가 export 한 값(targeted test 로 돌 때)을 물려받지 않는다 — 결과가 띄운 러너에 따라 달라지지 않게
unset FEATURE_NATIVE_DEFER_PRINT FEATURE_LIVE_TEE FEATURE_PROJECT_ROOT CONTRACT_FEATURE_ID
# 메인 Claude Code 프로세스 pid — 이 세션 안에서 돌리면 물려받는다. 남겨 두면 방금 만든 임시 agent 정의가 그 프로세스보다 새것이라 러너의 등록 증거 게이트(NATIVE_AGENT_RESTART_REQUIRED)가 멈춘다. 그 게이트는 tests/smoke-native-agent-definitions.sh 가 본다
unset CLAUDE_PID
export CLAUDE_CODE_SESSION_ID="sess-main"

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$TMP/repo/.claude/hooks/" || fail "훅 복사 실패"
HOOK="$TMP/repo/.claude/hooks/feature_native_agent.sh"
# Claude Code 는 훅을 경로로 직접 실행한다(bash <file> 이 아니다) — 실행 비트가 없으면 훅이 조용히 돌지 않아 dispatch 검증·캡처가 통째로 빠진다(2026-11-23 실모델 POC 에서 관측).
[ -x "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" ] || fail "훅에 실행 비트가 없음: .claude/hooks/feature_native_agent.sh"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
# 어떤 CLI 도 불리면 안 되는 구간이 있으므로 두 CLI 모두 호출을 기록하는 mock 으로 둔다.
cat > "$TMP/bin/claude" <<'EOS'
#!/usr/bin/env bash
echo "claude $*" >> "$CLI_LOG"; exit 9
EOS
cat > "$TMP/bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done
echo "codex" >> "$CLI_LOG"
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
[ -z "$out" ] || printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"
EOS
chmod +x "$TMP/bin/claude" "$TMP/bin/codex"
export CLI_LOG="$TMP/cli.log"; : > "$CLI_LOG"
setcfg() { # sed-expr...  (config 사본 수정)
  local e; for e in "$@"; do sed -i.bak "$e" "$CFG" && rm -f "$CFG.bak" || fail "config 수정 실패: $e"; done
}
setcfg "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|" "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|" 's|^TEST_CMD=.*|TEST_CMD="true"|' 's|^LINT_CMD=.*|LINT_CMD="true"|' \
  's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="native"|' 's|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL="claude-fable-5-2"|' 's|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL="claude-opus-5-5"|' \
  's|^WORKER_MODEL=.*|WORKER_MODEL="claude-opus-5-5"|' 's|^REVIEWER_MODEL=.*|REVIEWER_MODEL="claude-sonnet-5-5"|' 's|^FIXER_MODEL=.*|FIXER_MODEL="claude-sonnet-5-5"|' \
  's|^VALIDATOR_PROFILE=.*|VALIDATOR_PROFILE="none"|'
export MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base" > src/u01.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
for doc in request design implementation approach; do printf '# %s\n' "$doc" > ".agent-work/$doc.md"; done
: > .agent-work/decisions.md
ND="$TMP/repo/.agent-work/native-agent"
SCHEMA=".claude/skills/feature/schemas/spec-review.schema.json"
PASS_JSON="{\"schema_version\":$MOCK_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"
BLOCK_JSON="{\"schema_version\":$MOCK_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[{\"id\":\"B-01\",\"action\":\"REVISE_DOC\",\"category\":\"REQUIREMENT_CONTRADICTION\",\"change_relation\":\"INTRODUCED_BY_FEATURE\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:REQ-001\"],\"conflict_refs\":[\"contract:DES-001\"],\"code_refs\":[],\"reachable_scenario\":\"\",\"impact\":\"x\",\"why_blocks_now\":\"y\",\"minimum_contract_needed\":\"z\",\"user_question\":\"\",\"options\":[],\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"revision_ref\":\"\"}]}"

# 역할 호출을 서브셸에서: 종료 코드(0/1/42/43)를 그대로 본다.
RC=0
role_ro() { # ROLE key label out  [env 는 호출자가 앞에 붙인다]
  RC=0; ( set -e; source "$LOADER"; run_readonly_json_role "$1" "$2" "$3" "$SCHEMA" "$4" "smoke prompt for $3" "" ) > "$TMP/last.log" 2>&1 || RC=$?
}
role_accept() { ( set -e; source "$LOADER"; role_session_accept "$1" "$2" smoke ) >> "$TMP/last.log" 2>&1; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_get() { jq -r "$1" "$(req_file)"; }
req_count() { ls "$ND/requests"/*.json 2>/dev/null | wc -l | tr -d ' '; }
reset_native() { rm -rf "$ND" .agent-work/.session-* .agent-work/usage.jsonl; }

# ---- 메인 세션 + Claude Code 흉내 ----
# 환경: SIM_SESSION(메인 세션 id) SIM_MODEL SIM_FINAL_MODEL SIM_EFFORT SIM_HANDBACK(1=보고를 SubagentHandback 으로) SIM_SIDE(Agent 부작용 명령) SIM_TAMPER(1=프롬프트 변조)
#       SIM_STOP(0=SubagentStop 미발생) SIM_AGENT_ID SIM_TOOL(강제 도구)
#       SIM_POST(기본 1=PostToolUse 를 dispatch 직후에 보낸다 / 0=누락 / late=SubagentStop 뒤에 / dup=직후에 두 번)
# 도구 호출마다 tool_use_id 가 다르다(SIM_TU) — 실제 Claude Code 와 같다. 메인 세션 전사는 MAIN_TR 이다(훅이 transcript_path 로 받는다).
SIM_OUT=""; SIM_LAST_AGENT=""; SIM_SEQ=0; SIM_TU=""; SIM_PRE_TOOL=""
MAIN_TR="$TMP/transcripts/main-sess-main.jsonl"; : > "$MAIN_TR"
sim_pre() { # → 훅 출력(JSON)을 SIM_OUT 에
  local req tool intent
  req="$(req_file)"; intent="$(jq -r '.session_intent' "$req")"
  tool="${SIM_TOOL:-$([ "$intent" = RESUME ] && echo SendMessage || echo Agent)}"
  SIM_SEQ=$((SIM_SEQ + 1)); SIM_TU="toolu_sim_$SIM_SEQ"; SIM_PRE_TOOL="$tool"
  if [ "$tool" = Agent ]; then
    SIM_OUT="$(jq -n --arg s "${SIM_SESSION:-sess-main}" --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$SIM_TU" --arg tp "$MAIN_TR" ${SIM_EXTRA_INPUT:+--argjson x "$SIM_EXTRA_INPUT"} \
      '{hook_event_name:"PreToolUse", session_id:$s, transcript_path:$tp, tool_name:"Agent", tool_use_id:$tu, tool_input:({subagent_type:$t, description:"sim", prompt:$p} + ($ARGS.named.x // {}))}' | "$HOOK")"
  else
    SIM_OUT="$(jq -n --arg s "${SIM_SESSION:-sess-main}" --arg to "${SIM_TO:-$(jq -r '.resume_agent_id' "$req")}" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$SIM_TU" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:$s, transcript_path:$tp, tool_name:"SendMessage", tool_use_id:$tu, tool_input:{to:$to, message:$p}}' | "$HOOK")"
  fi
}
# PostToolUse: 직전 sim_pre 의 호출이 실행에 성공했다(입력은 훅이 주입한 뒤의 것). 환경: SIM_POST_TU(다른 tool_use_id) SIM_POST_SESSION SIM_POST_RESPONSE(응답 JSON 통째로)
sim_post() { # agent-id [model]
  local resp input
  if [ "$SIM_PRE_TOOL" = Agent ]; then
    resp="$(jq -nc --arg a "$1" --arg m "${2:-}" '{isAsync:true, status:"async_launched", agentId:$a, description:"sim", resolvedModel:$m, canContinueAgent:true}')"
  else
    resp="$(jq -nc --arg a "$1" '{success:true, message:("Resuming agent " + $a), resumedAgentId:$a, revivedAgentId:$a}')"
  fi
  input="$(printf '%s' "$SIM_OUT" | jq -c '.hookSpecificOutput.updatedInput')"
  jq -n --arg s "${SIM_POST_SESSION:-${SIM_SESSION:-sess-main}}" --arg tool "$SIM_PRE_TOOL" --arg tu "${SIM_POST_TU:-$SIM_TU}" --arg tp "$MAIN_TR" --argjson i "$input" --argjson r "${SIM_POST_RESPONSE:-$resp}" \
    '{hook_event_name:"PostToolUse", session_id:$s, transcript_path:$tp, tool_name:$tool, tool_use_id:$tu, tool_input:$i, tool_response:$r}' | "$HOOK"
}
# 메인 전사에 그 tool_use_id 의 도구 결과를 남긴다. kind 가 있으면 '실행 전 거부'(다른 PreToolUse 훅 등), 없으면 성공 결과다.
sim_main_result() { # tool_use_id [toolDenialKind text]
  if [ -n "${2:-}" ]; then
    jq -nc --arg tu "$1" --arg k "$2" --arg t "$3" '{type:"user", sessionId:"sess-main", toolDenialKind:$k,
      permissionDecision:(if $k=="permission-rule" then {decision:"reject", source:"hook", reasonType:"hook", reasonCode:"hook:PreToolUse"} else null end),
      toolUseResult:("Error: " + $t), message:{role:"user", content:[{type:"tool_result", is_error:true, tool_use_id:$tu, content:$t}]}}' >> "$MAIN_TR"
  else
    jq -nc --arg tu "$1" '{type:"user", sessionId:"sess-main", toolUseResult:{status:"async_launched"}, message:{role:"user", content:[{type:"tool_result", tool_use_id:$tu, content:"launched"}]}}' >> "$MAIN_TR"
  fi
}
sim_agent() { # report-text
  local req report="$1" prompt aid tr model effort
  req="$(req_file)"
  sim_pre
  [ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || { echo "sim: dispatch 거부됨: $SIM_OUT" >&2; return 1; }
  prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput | (.prompt // .message)')"
  [ "${SIM_TAMPER:-0}" != 1 ] || prompt="$prompt
(메인이 덧붙인 한 줄)"
  aid="${SIM_AGENT_ID:-$(jq -r '.resume_agent_id // empty' "$req")}"; [ -n "$aid" ] || aid="agent$RANDOM$RANDOM"
  SIM_LAST_AGENT="$aid"; tr="$TMP/transcripts/agent-$aid.jsonl"
  model="${SIM_MODEL:-$(jq -r '.model' "$req")}"; effort="${SIM_EFFORT:-$(jq -r '.effort' "$req")}"
  case "${SIM_POST:-1}" in 1) sim_post "$aid" "$model";; dup) sim_post "$aid" "$model"; sim_post "$aid" "$model";; esac
  case "${SIM_POST:-1}" in 1|dup) [ "$(jq -r '.state' "$req")" = DISPATCHED ] || { echo "sim: PostToolUse 뒤 state 가 DISPATCHED 가 아님($(jq -r '.state' "$req"))" >&2; return 1; };; esac
  [ -z "${SIM_SIDE:-}" ] || ( eval "$SIM_SIDE" )
  [ "${SIM_STOP:-1}" = 1 ] || return 0
  # 재개(SendMessage)된 Agent 의 전사에는 메시지가 isMeta user 레코드로, 하네스의 고정 문구에 싸여 남는다(Claude Code 2.1.330 실모델 POC 에서 관측한 모양 그대로).
  local is_resume=0; [ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput | has("message")')" != true ] || is_resume=1
  { if [ "$is_resume" = 1 ]; then
      jq -nc --arg p "$prompt" --arg a "$aid" --arg s "${SIM_SESSION:-sess-main}" \
        '{type:"user", isMeta:true, agentId:$a, sessionId:$s, isSidechain:true, message:{role:"user", content:("The coordinator sent a message while you were working:\n" + $p + "\n" + "\n\nAddress this before completing your current task.")}}'
    else
      jq -nc --arg p "$prompt" --arg a "$aid" --arg s "${SIM_SESSION:-sess-main}" '{type:"user", agentId:$a, sessionId:$s, isSidechain:true, message:{role:"user", content:$p}}'
    fi
    jq -nc --arg a "$aid" '{type:"user", isMeta:true, agentId:$a, message:{role:"user", content:"<meta reminder>"}}'
    jq -nc --arg a "$aid" --arg s "${SIM_SESSION:-sess-main}" --arg m "$model" --arg e "$effort" \
      '{type:"assistant", agentId:$a, sessionId:$s, requestedModel:$m, effort:$e, message:{id:"msg_1", model:$m, stop_reason:"tool_use", usage:{input_tokens:10, cache_read_input_tokens:1000, cache_creation_input_tokens:100, output_tokens:50}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
    jq -nc --arg a "$aid" '{type:"user", agentId:$a, message:{role:"user", content:[{type:"tool_result", content:"file"}]}}'
    if [ "${SIM_HANDBACK:-0}" = 1 ]; then
      jq -nc --arg a "$aid" --arg s "${SIM_SESSION:-sess-main}" --arg m "${SIM_FINAL_MODEL:-$model}" --arg e "$effort" --arg r "$report" \
        '{type:"assistant", agentId:$a, sessionId:$s, requestedModel:$m, effort:$e, message:{id:"msg_2", model:$m, stop_reason:"tool_use", usage:{input_tokens:5, cache_read_input_tokens:2000, cache_creation_input_tokens:0, output_tokens:70}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
    else
      jq -nc --arg a "$aid" --arg s "${SIM_SESSION:-sess-main}" --arg m "${SIM_FINAL_MODEL:-$model}" --arg e "$effort" --arg r "$report" \
        '{type:"assistant", agentId:$a, sessionId:$s, requestedModel:$m, effort:$e, message:{id:"msg_2", model:$m, stop_reason:"end_turn", usage:{input_tokens:5, cache_read_input_tokens:2000, cache_creation_input_tokens:0, output_tokens:70}, content:[{type:"text", text:$r}]}}'
    fi
  } >> "$tr"
  sim_stop "$aid" "$(jq -r '.agent_definition' "$req")"
  [ "${SIM_POST:-1}" != late ] || sim_post "$aid" "$model"
}
sim_stop() { # agent-id agent-type
  jq -n --arg s "${SIM_SESSION:-sess-main}" --arg a "$1" --arg t "$2" --arg tp "$TMP/transcripts/agent-$1.jsonl" --arg lam "${SIM_CLOSING:-}" \
    '{hook_event_name:"SubagentStop", session_id:$s, agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false} + (if $lam=="" then {} else {last_assistant_message:$lam} end)' | "$HOOK"
}


# 합성 전사 10건을 실제 훅 → 캡처 → 브리지 → 원장 → 요약 경로로 돌린다. 모델·가격표는 변경하지 않는다.
advisor_usage_cases() {
  local fixtures="$PROJECT_SRC/tests/native-advisor-usage-fixture.py" idx name model requests cost agent key label out prompt cap
  local rows="$TMP/advisor-rows.jsonl"
  reset_native
  while read -r idx name model requests cost; do
    # 이 fixture의 7~24 요청은 API 호출 횟수다. 프로젝트 호출 한 건으로 수용한다.
    agent="agent-advisor-$idx"; key="validator-advisor-$idx"; label="advisor-$name"; out="$TMP/advisor-$idx.json"
    setcfg "s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"$model\"|"
    role_ro VALIDATOR "$key" "$label" "$out"
    [ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "advisor $name: 요청 발행 실패 (rc $RC)"; }
    sim_pre; sim_post "$agent" "$model"
    prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
    python3 "$fixtures" "$idx" "$agent" "$prompt" "$PASS_JSON" > "$TMP/transcripts/agent-$agent.jsonl" ||
      fail "advisor $name: 합성 전사 작성 실패"
    sim_stop "$agent" feature-validator
    cap="$ND/results/$(req_get '.request_id').capture.json"
    jq -e --argjson n "$requests" '.report_status=="OK" and .usage.api_requests==$n
      and .usage.usage_side_iteration_requests==1 and .usage.usage_missing_requests==0' "$cap" >/dev/null ||
      fail "advisor $name: 요청 경계 요약 불일치"
    # 구형 캡처에는 상세가 없어서 전부 미확인이다. 보조 항목 제외 가드만 제거해도 TTL 누락은 남는다.
    if [ "$idx" = 0 ]; then
      ( source "$LOADER"; local old rates
        rates="$(claude_model_pricing "$model")"
        old="$(jq -c '.usage|del(.requests)' "$cap")"
        jq -e '.status=="partial" and .error=="USAGE_ITERATIONS_EXCLUDED"' <<< "$(claude_native_usage_check "$old")" >/dev/null &&
        jq -e '.estimated_cost_usd==null' <<< "$(claude_native_estimate_cost "$old" "$rates")" >/dev/null &&
        old="$(jq -c '.usage_side_iteration_requests=0' <<< "$old")" &&
        jq -e '.status=="transcript"' <<< "$(claude_native_usage_check "$old")" >/dev/null &&
        jq -e '.estimated_cost_usd==null and (.assumptions|contains("TTL"))' <<< "$(claude_native_estimate_cost "$old" "$rates")" >/dev/null
      ) || fail "advisor $name: 구형 캡처의 전체 누락 / 제외 가드 제거 뒤 TTL 누락을 재현하지 못함"
    fi
    jq -e --argjson n "$requests" '.usage.requests | length==$n' "$cap" >/dev/null ||
      fail "advisor $name: 캡처의 요청별 상세가 없음"
    role_ro VALIDATOR "$key" "$label" "$out"
    [ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$out")" = PASS ] ||
      { cat "$TMP/last.log"; fail "advisor $name: 원문 수용 실패 (rc $RC)"; }
    # 소비를 마친 뒤 동일 Agent Stop이 늦게 들어와도 가격·행이 늘지 않는다.
    sim_stop "$agent" feature-validator
    jq -ces --arg l "$label" --arg m "$model" --argjson c "$cost" --argjson n "$requests" '
      map(select(.label==$l)) | select(length==1) | .[0]
      | select(.cost_kind=="estimated" and .usage_observation_status=="transcript" and .cost_usd==null
        and ((.estimated_cost_usd-$c)|fabs)<0.000001
        and .usage_breakdown.api_requests==$n and .usage_breakdown.advisor_requests==1 and .usage_breakdown.unknown_components==0
        and ((([.usage_breakdown.by_model[].estimated_cost_usd]|add)-$c)|fabs)<0.000001
        and ([.usage_breakdown.by_model[].model]|sort)==([$m,"claude-fable-5-2"]|unique|sort))' .agent-work/usage.jsonl >> "$rows" ||
      fail "advisor $name: 원장 금액·모델 귀속·관측 수 불일치: $(tail -1 .agent-work/usage.jsonl)"
  done < <(python3 "$fixtures")
  jq -se 'length==10 and ([.[].usage_breakdown.api_requests]|add)==129 and ([.[].usage_breakdown.advisor_requests]|add)==10
      and ((([.[]|select(.label|startswith("advisor-010"))|.estimated_cost_usd]|add)-4.8241376)|fabs)<0.000001
      and ((([.[]|select(.label|startswith("advisor-007"))|.estimated_cost_usd]|add)-45.2305250)|fabs)<0.000001' "$rows" >/dev/null ||
    fail "Advisor: 피처별 복구 금액 및 요청 수 합산 불일치"
  # 중복 원장 행을 더해도 자식 호출·가격·미확인 수가 부풀지 않는다.
  head -1 "$rows" >> .agent-work/usage.jsonl
  ( source "$LOADER"; usage_summary ) | jq -e '.invocations==10 and .duplicate_usage_rows==1 and .cost_unknown_invocations==0
      and ((.estimated_cost_usd-50.0546626)|fabs)<0.000001
      and ((.by_role.VALIDATOR.estimated_cost_usd-50.0546626)|fabs)<0.000001
      and ((.by_model["claude-fable-5-2"].estimated_cost_usd-28.4010796)|fabs)<0.000001
      and ((.by_model["claude-opus-5-5"].estimated_cost_usd-21.6535830)|fabs)<0.000001' >/dev/null ||
    fail "Advisor: 사용량 요약 또는 중복 제거 불일치"
  pass "Advisor: 합성 전사 10건·본 요청 129개·Advisor 10개 → \$50.0546626, 미확인 0, 구형 캡처와 재수용 비교"
}
advisor_identity_and_speed_case() {
  local agent=agent-advisor-identity key=validator-advisor-identity label=advisor-identity
  local model=claude-fable-5-2 out="$TMP/advisor-identity.json" prompt original transcript cap kind
  reset_native
  setcfg "s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"$model\"|"
  role_ro VALIDATOR "$key" "$label" "$out"
  [ "$RC" = 42 ] || fail "Advisor identity: 요청 발행 실패"
  sim_pre; sim_post "$agent" "$model"
  prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
  original="$TMP/advisor-identity-good.jsonl"
  transcript="$TMP/transcripts/agent-$agent.jsonl"
  cap="$ND/results/$(req_get '.request_id').capture.json"
  python3 "$PROJECT_SRC/tests/native-advisor-usage-fixture.py" 0 "$agent" "$prompt" "$PASS_JSON" > "$original"
  # An unmatched latest handoff cannot establish the request (even with an older own handoff).
  for kind in session agent; do
    jq -sc --arg kind "$kind" '
      .[1] as $own | if $kind=="session" then .[1].sessionId="foreign-session"
      else .[1].agentId="foreign-agent"
      end | [$own] + . | .[]' "$original" > "$transcript"
    sim_stop "$agent" feature-validator
    [ ! -e "$cap" ] && [ "$(req_get '.state')" = DISPATCHED ] ||
      fail "Advisor identity: 다른 세션 $kind 레코드를 수용함"
  done
  # A foreign pre-handoff turn is not part of the requested continuation.
  # Advisor omits speed; it must inherit the request speed, not an invented null.
  jq -sc '.[0].sessionId="previous-invocation"
    | .[3].message.usage.speed="fast"
    | .[3].message.usage.iterations[0].speed="standard"
    | .[3].message.usage.iterations[2].speed="standard"
    | . + [ (.[-1] | .sessionId="foreign-session" | .message.usage.input_tokens=900000),
      (.[-1] | .agentId="foreign-agent" | .message.usage.input_tokens=950000),
      {type:"system",subtype:"compact_boundary",sessionId:"foreign-session",compactMetadata:{preTokens:900000}}]
    | .[]' "$original" > "$transcript"
  sim_stop "$agent" feature-validator
  jq -e '.report_status=="OK" and .usage.api_requests==7 and .context_peak < 800000
    and .compaction_observed==false and .compaction_count==0 and .compaction_pre_tokens==null
    and ([.usage.requests[].usage.iterations[]? | select(.type=="advisor_message") | has("speed")]|all(. == false))' "$cap" >/dev/null ||
      fail "Advisor identity/speed: 정상 세션 보고 또는 상속 상태가 훼손됨"
  role_ro VALIDATOR "$key" "$label" "$out"
  [ "$RC" = 0 ] || fail "Advisor identity/speed: 정상 보고 불수용"
  # Fast has no registered rate; both the main request and inherited Advisor stay unknown.
  jq -es --arg l "$label" 'map(select(.label==$l)) | length==1 and .[0].usage_breakdown.unknown_components==2
    and .[0].usage_breakdown.reasons.PRICING_SPEED_UNSUPPORTED==2
    and .[0].usage_breakdown.advisor_estimated_cost_usd==null
    and .[0].usage_breakdown.main_estimated_cost_usd>0' .agent-work/usage.jsonl >/dev/null ||
       fail "Advisor speed: 상속한 fast 금액이 올바르지 않음: $(tail -1 .agent-work/usage.jsonl)"
  reset_native
  role_ro VALIDATOR "$key" "$label" "$out"
  [ "$RC" = 42 ] || fail "Advisor identity: 부정 회귀 요청 발행 실패"
  sim_pre; sim_post "$agent" "$model"
  prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
  python3 "$PROJECT_SRC/tests/native-advisor-usage-fixture.py" 0 "$agent" "$prompt" "$PASS_JSON" > "$original"
  jq -sc '. as $orig | .[-1].message.content[0].text="not a validator report"
    | . + [($orig[-1] | .sessionId="foreign-session" | .message.content=[{type:"tool_use",name:"SubagentHandback",input:{message:.message.content[0].text}}])]
    | .[]' "$original" > "$transcript"
  sim_stop "$agent" feature-validator
  cap="$ND/results/$(req_get '.request_id').capture.json"
  jq -e '.report_source=="final_message"' "$cap" >/dev/null ||
    fail "Advisor identity: 다른 세션의 Handback이 자기 보고를 대신함"
  role_ro VALIDATOR "$key" "$label" "$out"
  [ "$RC" = 1 ] && jq -e ".success == false" .agent-work/usage.jsonl >/dev/null ||
    fail "Advisor identity: 다른 세션의 PASS로 자기 오류 보고를 수용함 (rc $RC)"
  pass "Advisor identity/speed: 다른 세션 행은 제외, 정상 보고 보존, 외부 PASS 불수용, fast 상속"
}
# 보고 유무와 종료 상태는 결속된 전사만 결정한다. 외부 행을 추가해도 로컬 무보고·과금 관측을 보류하지 않는다.
# 한 요청의 본 모델 $0.40 + Advisor $0.02. 실제 훅/브리지 종단만 사용하며 모델 호출·빌드·폴링 대기는 없다.
advisor_bound_report_cases() {
  local model=claude-fable-5-2 mode extra agent key label out prompt transcript cap req error want_rc want_status
  local cases=0
  while read -r mode extra; do
    cases=$((cases + 1)); reset_native
    agent="agent-bound-$cases"; key="validator-bound-$cases"; label="bound-$mode-$extra"; out="$TMP/$label.json"
    setcfg "s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"$model\"|"
    role_ro VALIDATOR "$key" "$label" "$out"
    [ "$RC" = 42 ] || fail "$label: 요청 발행 실패 (rc $RC)"
    sim_pre; sim_post "$agent" "$model"
    req="$(req_file)"; cap="$ND/results/$(req_get '.request_id').capture.json"
    prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
    transcript="$TMP/transcripts/agent-$agent.jsonl"
    jq -nc --arg p "$prompt" --arg a "$agent" --arg m "$model" --arg r "$PASS_JSON" --arg mode "$mode" --arg extra "$extra" '
      def usage($n): {input_tokens:$n,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0,
        cache_creation:{ephemeral_5m_input_tokens:0,ephemeral_1h_input_tokens:0}};
      {type:"user",agentId:$a,sessionId:"sess-main",message:{role:"user",content:$p}} as $handoff
      | {type:"assistant",agentId:$a,sessionId:"sess-main",requestedModel:$m,effort:"medium",message:{id:"bound-request",model:$m,
          stop_reason:"end_turn",content:[{type:"text",text:$r}],
          usage:(usage(50000) + {iterations:[(usage(50000)+{type:"message",model:$m}),(usage(2500)+{type:"advisor_message",model:$m})]})}} as $own
      | ($own | .sessionId="foreign-session" | .message.usage=usage(900000)) as $foreign
      | ($foreign | .message.stop_reason="tool_use" | .message.content=[{type:"tool_use",id:"foreign-bg",name:"Bash",input:{run_in_background:true}}]) as $tool
      | {type:"system",subtype:"compact_boundary",sessionId:"foreign-session",compactMetadata:{preTokens:900000}} as $compact
      | ([$handoff] + (if $mode=="none" then [] else [$own
          | if $mode=="empty" or $mode=="legacy-empty" then .message.content=[]
            elif $mode=="invalid" then .message.content[0].text="not a validator report"
            elif $mode=="tool" then .message.stop_reason="tool_use" | .message.content=[{type:"tool_use",name:"Read",input:{}}]
            elif $mode=="handback" then .message.stop_reason="tool_use" | .message.content=[{type:"tool_use",name:"SubagentHandback",input:{message:$r}}]
            else . end] end))
      | if ($mode|startswith("legacy-")) then map(del(.sessionId,.agentId)) else . end
      | . + (if $extra=="tool" then [$tool]
          elif $extra=="report" then [$foreign]
          elif $extra=="compaction" then [$compact]
          elif $extra=="mixed" then [$tool,
            {type:"user",sessionId:"foreign-session",toolUseResult:{backgroundTaskId:"foreign-task"},
              message:{role:"user",content:[{type:"tool_result",tool_use_id:"foreign-bg",content:"running"}]}},
            $foreign,
            ($foreign | .sessionId="sess-main" | .agentId="foreign-agent" | .message.stop_reason="tool_use"
              | .message.content=[{type:"tool_use",name:"SubagentHandback",input:{message:$r}}]),$compact]
          else [] end) | .[]' > "$transcript" || fail "$label: 전사 작성 실패"
    FEATURE_NATIVE_REPORT_WAIT_TRIES=1 sim_stop "$agent" feature-validator
    [ "$(jq -r '.state' "$req")" = RESULT_READY ] && [ -f "$cap" ] ||
      fail "$label: 외부 행 때문에 자기 종료가 보류됨 (state $(jq -r '.state' "$req"))"
    want_rc=1; want_status=NO_REPORT; error=NATIVE_REPORT_NO_REPORT
    case "$mode" in
      valid|legacy-valid|handback) want_rc=0; want_status=OK; error="";;
      invalid) want_status=OK; error=NATIVE_REPORT_NOT_JSON;;
      none) want_rc=43; error=NATIVE_MODEL_MISMATCH;;
    esac
    jq -e --arg st "$want_status" '.report_status==$st and .compaction_observed==false and .compaction_count==0' "$cap" >/dev/null ||
      fail "$label: 자기 보고/압축 상태가 외부 행으로 바뀜"
    if [ "$mode" = none ]; then
      jq -e '.models_observed==[] and .usage==null and .context_peak==null' "$cap" >/dev/null || fail "$label: 외부 모델/과금 수용"
    else
      jq -e '.usage.api_requests==1 and .usage.usage_side_iteration_requests==1 and .context_peak==50000' "$cap" >/dev/null ||
        fail "$label: 로컬 요청 사용량/문맥이 바뀜"
    fi
    role_ro VALIDATOR "$key" "$label" "$out"
    [ "$RC" = "$want_rc" ] || { cat "$TMP/last.log"; fail "$label: 종료 코드 $RC (expected $want_rc)"; }
    # 이미 소비/거부한 요청의 늦은 Stop은 캡처와 원장 비용을 다시 만들지 않는다.
    FEATURE_NATIVE_REPORT_WAIT_TRIES=1 sim_stop "$agent" feature-validator
    jq -es --arg err "$error" --argjson ok "$([ "$want_rc" = 0 ] && echo true || echo false)" \
      'length==1 and .[0].success==$ok and (.[0].usage_error // "" | startswith($err))' .agent-work/usage.jsonl >/dev/null ||
      fail "$label: 중복 원장 또는 실패 사유 유실"
    if [ "$mode" = none ]; then
      [ "$(jq -r '.state' "$req")" = REJECTED ] && jq -e '.estimated_cost_usd==null and .cost_kind=="unknown"' .agent-work/usage.jsonl >/dev/null ||
        fail "$label: 관측 없는 실행을 성공/과금 확정으로 처리함"
      role_ro VALIDATOR "$key" "$label" "$out"
      [ "$RC" = 43 ] && [ "$(wc -l < .agent-work/usage.jsonl | tr -d " ")" = 1 ] || fail "$label: 재실행이 새 요청/원장을 만듦"
    else
      [ "$(jq -r '.state' "$req")" = CONSUMED ] && jq -e '.cost_kind=="estimated" and .usage_observation_status=="transcript"
        and ((.estimated_cost_usd-0.42)|fabs)<0.000001
        and ((.usage_breakdown.main_estimated_cost_usd-0.40)|fabs)<0.000001
        and ((.usage_breakdown.advisor_estimated_cost_usd-0.02)|fabs)<0.000001
        and .usage_breakdown.api_requests==1 and .usage_breakdown.unknown_components==0' .agent-work/usage.jsonl >/dev/null ||
        fail "$label: 본 모델/Advisor 비용 또는 종결 상태 유실: $(cat .agent-work/usage.jsonl)"
    fi
    if [ "$want_rc" = 0 ]; then
      jq -e '.verdict=="PASS"' "$out" >/dev/null || fail "$label: 자기 PASS 유실"
    else
      [ ! -e "$out" ] || fail "$label: 외부 PASS를 자기 보고로 수용함"
    fi
    pass "Advisor bound report: $mode/$extra → rc=$want_rc, $(jq -r '.state' "$req")"
  done <<'CASES'
empty clean
empty tool
empty report
empty compaction
empty mixed
tool clean
tool mixed
invalid clean
invalid mixed
valid clean
valid mixed
handback clean
handback mixed
none clean
none mixed
legacy-empty clean
legacy-empty mixed
legacy-valid clean
legacy-valid mixed
CASES
  [ "$cases" = 19 ] && [ ! -s "$CLI_LOG" ] || fail "Advisor bound report: 사례 누락 또는 실제 CLI 호출"
}

# 다른 PreToolUse 훅이 호출을 거부했을 때 메인 전사에 남는 문구(2.1.330 실측)
DENY_TEXT='PreToolUse:Agent hook error: Subagent policy: parent cannot spawn same tier'

# 비용 예산 사례의 도우미 — config.sh 의 예산 키는 평문 대입이라 환경 값이 덮이므로 로더를 읽은 뒤 CB_* 값으로 정한다
CB_ENV='FEATURE_MAX_COST_USD="${CB_FMAX:-}"; FEATURE_WARN_COST_USD="${CB_FWARN:-}"; ROLE_MAX_COST_USD="${CB_RMAX:-}"; ROLE_WARN_COST_USD="${CB_RWARN:-}"; COST_BUDGET_UNOBSERVED_POLICY="${CB_POLICY:-warn}"
  if [ "${CB_TOP:-0}" = 1 ]; then stop_need_user() { echo "TOP-STOP $1 :: $2"; exit 2; }; env_error() { echo "TOP-ENV $*"; exit 1; }; fi'
cb_ro() { # ROLE key label out
  RC=0; ( set -e; source "$LOADER"; eval "$CB_ENV"; run_readonly_json_role "$1" "$2" "$3" "$SCHEMA" "$4" "smoke prompt for $3" "" ) > "$TMP/last.log" 2>&1 || RC=$?
}
cb_spend() { ( source "$LOADER"; eval "$CB_ENV"; cost_budget_spend "$WORK_DIR" ${1:+"$1"} ) 2>/dev/null; }
cb_row() { # role invocation_id estimated_cost(null=추정 불가) [label] [worker_generation]
  jq -nc --arg r "$1" --arg i "$2" --argjson e "$3" --arg l "${4:-c13}" --argjson g "${5:-null}" \
    '{role:$r, invocation_id:$i, label:$l, worker_generation:$g, backend:"claude_native", cost_usd:null, estimated_cost_usd:$e, usage_observation_status:(if $e == null then "partial" else "transcript" end)}' >> .agent-work/usage.jsonl
}
cb_stop_field() { jq -r "$1" .agent-work/cost-budget-stop.json 2>/dev/null; }
