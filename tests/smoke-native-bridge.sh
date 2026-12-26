#!/usr/bin/env bash
# =============================================================
# native Agent bridge 스모크 (모델 호출 0회 — 훅 입력·Agent 전사 fixture + mock CLI)
# 실제 Claude Code·Codex 는 부르지 않는다. "메인 세션 + Claude Code" 는 sim_agent 가 흉내 낸다:
#   pending.json 의 dispatch 한 줄 → PreToolUse 훅(검증·프롬프트 주입) → PostToolUse 훅(실행 확인) → [가짜 Agent 부작용] → 전사 fixture 작성 → SubagentStop 훅(캡처)
# PostToolUse 응답 모양(Agent: isAsync/status async_launched/agentId/resolvedModel, SendMessage 재개: success/resumedAgentId)과
# 다른 PreToolUse 훅이 거부한 호출의 메인 전사 레코드(tool_result is_error + toolDenialKind "permission-rule" + permissionDecision)도 2.1.330 실측 모양이다.
# 전사 fixture 의 레코드 모양(type/isMeta/message.model/effort/requestedModel/usage/stop_reason, SubagentHandback tool_use)과 SubagentStop 페이로드 필드는
# Claude Code 2.1.330 에서 실제로 관측한 것과 같다(2026-11-23). Agent/SendMessage 의 updatedInput 적용·SendMessage 재개의 훅 이벤트는 실모델 미검증이다.
#
# dispatch 상태 전이(D1~D6): 다른 훅의 거부 / PostToolUse 누락·중복·지연 / SubagentStop 선도착 / 실행 여부 불명 상태의 중복 dispatch 차단 / SendMessage 재개의 실행 확인
# GOAL R 시나리오 대응(이 파일이 실행하는 것): R01 R02 R03 R04 R05 R06 R07 R08 R09 R10 R11 R12 R13 R14 R17 R19 R23 R24(하위 루프 종료 코드) R25 R26 R27 R28
# 워커(R15 R16 R18 과 워커 쪽 R17·R27)는 tests/smoke-native-worker.sh 가 실제 feature-run.sh 로 실행한다. native 조건의 R20·R22 와 리뷰 루프 종단은 tests/smoke-native-pipeline.sh, R21 은 codex 경로(tests/smoke-codex-resume.sh)
# 공용 준비: tests/native-bridge-fixture.sh. 단독 복구 명령(S1~S3)은 tests/smoke-native-bridge-recovery.sh, 비용 예산 admission(C13)은 tests/smoke-native-cost-budget.sh 에 있다.
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-bridge-fixture.sh"
if [ "${1:-}" = "--advisor-bound-report-only" ]; then advisor_bound_report_cases; exit 0; fi
if [ "${1:-}" = "--advisor-identity-only" ]; then advisor_identity_and_speed_case; advisor_bound_report_cases; exit 0; fi
if [ "${1:-}" = "--advisor-usage-only" ]; then advisor_usage_cases; exit 0; fi

# ================= R04 지원하지 않는 모델 / 모델·CLI override 충돌 =================
r="$(bash -c 'source "$1"; REVIEWER_CLI=codex role_backend REVIEWER' _ "$LOADER" 2>&1)" && fail "R04: claude 모델 + REVIEWER_CLI=codex 가 통과함: $r"
printf '%s' "$r" | grep -q ROLE_CLI_CONFLICT || fail "R04: 충돌 오류 코드 없음: $r"
r="$(bash -c 'source "$1"; WORKER_MODEL=gpt-6-luna WORKER_CLI=claude role_backend WORKER' _ "$LOADER" 2>&1)" && fail "R04: gpt 모델 + WORKER_CLI=claude 가 통과함"
r="$(bash -c 'source "$1"; WORKER_MODEL=mystery-1 role_backend WORKER' _ "$LOADER" 2>&1)" && fail "R04: 이름으로 판정할 수 없는 모델이 통과함"
r="$(bash -c 'source "$1"; CLAUDE_BACKEND=sdk role_backend VALIDATOR' _ "$LOADER" 2>&1)" && fail "R04: 알 수 없는 CLAUDE_BACKEND 가 통과함"
[ ! -e "$ND/pending.json" ] && [ ! -s "$CLI_LOG" ] || fail "R04: 오류인데 요청·CLI 호출이 생김"
pass "R04. 모델·CLI override 충돌 / 미지원 모델 / 알 수 없는 backend → 명시적 오류, 호출 없음"

# ================= R01 R02 R03 모델 기준 라우팅 =================
r="$(bash -c 'source "$1"; for x in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do printf "%s " "$(role_backend $x)"; done' _ "$LOADER")"
[ "$r" = "claude_native claude_native claude_native claude_native claude_native " ] || fail "R01: 다섯 역할이 모두 native 가 아님: $r"
r="$(bash -c 'source "$1"; DESIGN_REVISION_MODEL=gpt-6-sol VALIDATOR_MODEL=gpt-6.2-astra WORKER_MODEL=o4-mini REVIEWER_MODEL=codex-x FIXER_MODEL=gpt-5.6-sol; for x in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do printf "%s " "$(role_backend $x)"; done' _ "$LOADER")"
[ "$r" = "codex_cli codex_cli codex_cli codex_cli codex_cli " ] || fail "R02: 다섯 역할이 모두 codex 가 아님: $r"
r="$(bash -c 'source "$1"; VALIDATOR_MODEL=gpt-6.2-astra REVIEWER_MODEL=gpt-5.6-sol; a="$(for x in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do printf "%s " "$(role_backend $x)"; done)"; VALIDATOR_MODEL=claude-opus-5-5 WORKER_MODEL=gpt-6-luna; printf "%s| " "$a"; for x in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do printf "%s " "$(role_backend $x)"; done' _ "$LOADER")"
[ "$r" = "claude_native codex_cli claude_native codex_cli claude_native | claude_native claude_native codex_cli codex_cli claude_native " ] || fail "R03: 교차 변경 라우팅 불일치: $r"
r="$(bash -c 'source "$1"; CLAUDE_BACKEND=legacy_cli; printf "%s %s" "$(role_backend VALIDATOR)" "$(REVIEWER_CLI=codex role_backend REVIEWER)"' _ "$LOADER")"
[ "$r" = "claude_cli codex_cli" ] || fail "R03: legacy_cli 가 종전 의미가 아님: $r"
r="$(bash -c 'source "$1"; CLAUDE_BACKEND=""; printf "%s " "$(role_backend VALIDATOR)"; unset CLAUDE_BACKEND; printf "%s" "$(role_backend VALIDATOR)"' _ "$LOADER")"
[ "$r" = "claude_native claude_native" ] || fail "R03: 빈 값·미설정 CLAUDE_BACKEND 가 native 가 아님: $r"
# R02 실행 확인: codex 모델이면 native 요청 0개, codex CLI 1회
RC=0; ( set -e; source "$LOADER"; VALIDATOR_MODEL=gpt-6.2-astra; run_readonly_json_role VALIDATOR "validator-x-$RANDOM" "design-validator-round-01" "$SCHEMA" "$TMP/codex-out.json" "p" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^codex' "$CLI_LOG")" = 1 ] && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "R02: codex 역할이 기존 CLI 경로로 가지 않음 (rc $RC)"; }
: > "$CLI_LOG"; rm -f .agent-work/usage.jsonl
pass "R01·R02·R03. 역할이 아니라 모델이 backend 를 정한다(native / codex CLI / 명시적 legacy_cli)"

# ================= R12 전역 effort·model override 사전 검사 =================
RC=0; ( set -e; source "$LOADER"; CLAUDE_CODE_EFFORT_LEVEL=low run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/o.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 1 ] && grep -q NATIVE_EFFORT_OVERRIDE "$TMP/last.log" && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "R12: CLAUDE_CODE_EFFORT_LEVEL 불일치가 요청 전에 막히지 않음 (rc $RC)"; }
RC=0; ( set -e; source "$LOADER"; CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1 run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/o.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 1 ] && grep -q NATIVE_MODEL_OVERRIDE "$TMP/last.log" && [ ! -e "$ND/pending.json" ] || fail "R12: CLAUDE_CODE_SUBAGENT_MODEL_FORCE 가 요청 전에 막히지 않음"
pass "R12. 전역 model/effort override → 요청 발행 전 중단"

# ================= R05 요청 뒤 재실행, 결과 없음 =================
role_ro VALIDATOR "validator-design-01-aaa" "design-validator-round-01" "$TMP/v1.json"
[ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "R05: 첫 호출이 exit 42 가 아님 (rc $RC)"; }
id1="$(req_get '.request_id')"; [ "$(req_get '.state')" = PREPARED ] || fail "R05: 요청 state 가 PREPARED 가 아님"
grep -q "FEATURE-NATIVE-DISPATCH $(req_file)" "$TMP/last.log" || fail "R05: dispatch 한 줄이 출력되지 않음"
[ -f ".claude/agents/feature-validator.md" ] && grep -q '^model: claude-opus-5-5$' .claude/agents/feature-validator.md && grep -q '^effort: medium$' .claude/agents/feature-validator.md \
  || fail "R05: agent 정의가 full model ID·effort 로 생성되지 않음"
head -1 "$(req_get '.prompt_path')" | grep -q "^FEATURE-NATIVE-REQUEST $(req_file)$" || fail "R05: payload 첫 줄이 요청 경로가 아님"
grep -q 'smoke prompt for design-validator-round-01' "$(req_get '.prompt_path')" && grep -q '"blocking_issues"' "$(req_get '.prompt_path')" || fail "R05: payload 에 역할 프롬프트·스키마 원문이 없음"
# R05-C: [OUTPUT CONTRACT] 는 스키마 파일과 같은 JSON 값을 compact 한 줄로 싣는다(안내 문장 다음 줄). schema_sha256 은 스키마 파일 원문의 해시 그대로다
r05_block="$(sed -n '/^\[OUTPUT CONTRACT\]$/,/^\[\/OUTPUT CONTRACT\]$/p' "$(req_get '.prompt_path')" | sed '1,2d;$d')"
[ "$(printf '%s\n' "$r05_block" | grep -c .)" = 1 ] && ! printf '%s\n' "$r05_block" | grep -q '^[[:space:]]' \
  && [ "$(printf '%s' "$r05_block" | jq -S .)" = "$(jq -S . "$SCHEMA")" ] || fail "R05-C: 출력 계약 블록이 스키마와 같은 값의 compact 한 줄이 아님: $(printf '%s' "$r05_block" | head -c 300)"
[ "$(req_get '.schema_sha256')" = "$(bash -c 'source "$1"; sha256_stdin < "$2"' _ "$LOADER" "$SCHEMA")" ] || fail "R05-C: schema_sha256 이 스키마 파일 원문 해시가 아님"
role_ro VALIDATOR "validator-design-01-bbb" "design-validator-round-01" "$TMP/v1.json"
[ "$RC" = 42 ] && [ "$(req_get '.request_id')" = "$id1" ] && [ "$(req_count)" = 1 ] || fail "R05: 재실행이 같은 pending 을 재제시하지 않음 (rc $RC, 요청 $(req_count)개)"
# R05-T: exit 42 뒤 안내 — 감시자 없는 실행(manual)은 Agent 가 끝난 뒤 재실행을, 감시자가 무장된 실행(armed)은 재실행 금지·읽기 전용 상태 명령·재실행이 맞는 경우를 말한다
grep -q '자동 재개 감시가 없는 실행이다.*Agent 가 끝나면(완료 알림 또는 foreground 완료) 같은 명령을 재실행한다' "$TMP/last.log" || { cat "$TMP/last.log"; fail "R05-T: 수동 모드 exit 42 안내가 Agent 종료 뒤 재실행을 말하지 않음"; }
r05_armed="$(source "$LOADER"; NATIVE_CONTINUATION_STATUS=armed native_after_dispatch_text)" || fail "R05-T: armed 안내 생성 실패"
grep -qF 'Batch independent Read/Grep/Glob calls' "$(req_get '.prompt_path')" || fail "R05: 독립 읽기 일괄 요청 지침 누락"
grep -qF '폴링하지 않는다' <<< "$r05_armed" || fail "R05-T: 정상 자동 재개 시 반복 조회 금지 안내 누락"
! grep -q '안전' <<< "$r05_armed" && grep -qF '같은 명령을 다시 실행하지 않는다' <<< "$r05_armed" && grep -qF '[FEATURE-CONTINUATION]' <<< "$r05_armed" \
  && grep -q 'scripts/native-continuation.sh status --dir [^ ]*/repo/.agent-work/native-agent' <<< "$r05_armed" \
  && grep -qF '수동 모드·감시자 시작 불가 또는 상실·dispatch 거부·소유 세션 종료·대기 상한 초과' <<< "$r05_armed" \
  || fail "R05-T: armed 안내가 재실행 금지·상태 명령·재실행 조건을 말하지 않거나 재실행이 안전하다고 함: $r05_armed"
[ "$(req_count)" = 1 ] && [ "$(req_get '.state')" = PREPARED ] || fail "R05-T: 안내 출력이 요청·dispatch 를 바꿈"
pass "R05. 결과 없는 재실행 → 같은 pending 재제시, 새 요청·새 Agent 없음; 수동 모드 안내는 Agent 종료 뒤 재실행, armed 안내는 재실행 금지·읽기 전용 상태 명령"

# ================= R25 일반 Agent 호출에 간섭하지 않음 =================
out="$(jq -n '{hook_event_name:"PreToolUse", session_id:"s", tool_name:"Agent", tool_input:{subagent_type:"Explore", prompt:"find things"}}' | "$HOOK")"
[ -z "$out" ] || fail "R25: 일반 Agent 호출에 훅이 출력함: $out"
out="$(jq -n --arg tp "$TMP/transcripts/none.jsonl" '{hook_event_name:"SubagentStop", session_id:"s", agent_id:"x", agent_type:"Explore", agent_transcript_path:$tp}' | "$HOOK")"
[ -z "$out" ] && [ ! -d "$ND/results" -o -z "$(ls "$ND/results" 2>/dev/null)" ] || fail "R25: 일반 subagent 종료에 훅이 반응함"
out="$(jq -n '{hook_event_name:"PreToolUse", session_id:"s", tool_name:"Agent", tool_input:{subagent_type:"feature-worker", prompt:"그냥 구현해"}}' | "$HOOK")"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "R25: 요청 없는 feature agent 직접 호출이 거부되지 않음"
[ "$(req_get '.state')" = PREPARED ] || fail "R25: 무관한 이벤트가 요청 상태를 바꿈"
pass "R25. 일반 Agent·subagent 이벤트는 무출력 통과, 요청 없는 feature agent 직접 호출만 거부"

# ================= dispatch 인자 검증 + R08 async_launched =================
SIM_EXTRA_INPUT='{"model":"opus"}' sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && [ "$(req_get '.state')" = PREPARED ] || fail "R08: model 별칭 override 가 거부되지 않음"
SIM_SESSION=sess-other sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "R08: 다른 메인 세션의 선점이 거부되지 않음"
# 사용자가 자동 이어가기를 취소한 요청(이번 감시 세대의 .cancel, STOPPED/CANCELLED)은 압축 복구·기억으로 보낸 dispatch 를 거부하고 PREPARED 그대로 둔다 — 이전 세대의 .cancel 은 무관
c_rec="$ND/continuation/$(req_get '.request_id').json"; mkdir -p "$ND/continuation"
jq -n '{phase: "WAIT_NATIVE", generation: "g-now", outcome: null}' > "$c_rec"; printf 'g-now\n' > "${c_rec%.json}.cancel"
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q '자동 이어가기를 취소했다(감시 세대 g-now)' \
  && [ "$(req_get '.state')" = PREPARED ] && jq -se 'map(select(.reason == "DISPATCH_AFTER_CANCEL_BLOCKED")) | length == 1' "$ND/hook-trace.jsonl" >/dev/null \
  || fail "R08: 이번 세대가 취소된 요청의 dispatch 가 거부되지 않음: $SIM_OUT"
jq -n '{phase: "STOPPED", generation: "g-now", outcome: {code: "CANCELLED"}}' > "$c_rec"; rm -f "${c_rec%.json}.cancel"
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && [ "$(req_get '.state')" = PREPARED ] || fail "R08: STOPPED/CANCELLED 요청의 dispatch 가 거부되지 않음: $SIM_OUT"
jq -n '{phase: "STARTING", generation: "g-new", outcome: null}' > "$c_rec"; printf 'g-now\n' > "${c_rec%.json}.cancel"   # 재실행이 연 새 세대 — 이전 세대 취소는 무관
SIM_STOP=0 SIM_AGENT_ID=agentbg1 sim_agent "$PASS_JSON" || fail "R08: 정상 dispatch 가 거부됨(이전 세대의 .cancel 만 있는 새 세대 포함)"
rm -f "$c_rec" "${c_rec%.json}.cancel"
[ "$(req_get '.state')" = DISPATCHED ] && [ "$(req_get '.post_tool.status')" = async_launched ] && [ "$(req_get '.post_tool.launch_confirmed')" = true ] \
  && [ "$(req_get '.dispatched_agent_id')" = agentbg1 ] && [ "$(req_get '.post_tool.tool_use_id')" = "$(req_get '.dispatch_attempt.tool_use_id')" ] \
  || fail "R08: async_launched 뒤 state 가 DISPATCHED 가 아니거나 tool_use_id·agent id 가 결속되지 않음: $(req_get '.state')"
role_ro VALIDATOR "validator-design-01-ccc" "design-validator-round-01" "$TMP/v1.json"
[ "$RC" = 42 ] && grep -q '실행이 확인됐고' "$TMP/last.log" && [ ! -e "$TMP/v1.json" ] || { cat "$TMP/last.log"; fail "R08: async_launched 를 완료로 처리함 (rc $RC)"; }
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "R06: 이미 dispatch 된 요청의 두 번째 호출이 거부되지 않음"
pass "R08. async_launched 는 완료가 아니다 — 대기 상태 재제시, 재dispatch 거부(model override·다른 세션 선점도 거부)"

# ================= R09 R06 R26 완료 원문 수용 =================
# 위에서 dispatch 된 Agent(agentbg1)가 이제 끝났다: 전사 작성 + SubagentStop
prompt="$(cat "$(req_get '.prompt_path')")"
{ jq -nc --arg p "$prompt" '{type:"user", agentId:"agentbg1", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentbg1", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"m1", model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:3, cache_read_input_tokens:500, cache_creation_input_tokens:20, output_tokens:40, cache_creation:{ephemeral_5m_input_tokens:12, ephemeral_1h_input_tokens:8}, speed:"standard", inference_geo:"global"}, content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentbg1.jsonl"
sim_stop agentbg1 feature-validator
[ "$(req_get '.state')" = RESULT_READY ] || fail "R09: SubagentStop 뒤 state 가 RESULT_READY 가 아님"
cap="$ND/results/$id1.capture.json"; sum1="$(shasum "$cap" | cut -d' ' -f1)"
sim_stop agentbg1 feature-validator   # 이중 훅
[ "$(shasum "$cap" | cut -d' ' -f1)" = "$sum1" ] || fail "R06: 중복 SubagentStop 이 캡처를 다시 씀"
role_ro VALIDATOR "validator-design-01-ddd" "design-validator-round-01" "$TMP/v1.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/v1.json")" = PASS ] || { cat "$TMP/last.log"; fail "R09: 캡처된 결과가 수용되지 않음 (rc $RC)"; }
[ ! -e "$ND/pending.json" ] && [ "$(jq -r '.state' "$ND/requests/$id1.json")" = CONSUMED ] || fail "R06: 수용 뒤 요청이 CONSUMED 가 아님"
sim_stop agentbg1 feature-validator   # 소비 뒤의 늦은 중복 이벤트
[ "$(jq -r '.state' "$ND/requests/$id1.json")" = CONSUMED ] || fail "R06: 소비된 요청의 상태가 다시 바뀜"
[ "$(wc -l < .agent-work/usage.jsonl | tr -d ' ')" = 1 ] || fail "R26: usage 행이 1개가 아님"
jq -e --arg id "$id1" '.backend=="claude_native" and .role=="VALIDATOR" and .model=="claude-opus-5-5" and .effort=="medium" and .request_id==$id and .agent_id=="agentbg1" and .cost_usd==null and .context_last_turn==523 and .output==40' .agent-work/usage.jsonl >/dev/null \
  || fail "R26: usage 행이 backend/role/model/effort/request/agent 를 담지 않거나 비용을 0 으로 위장함: $(cat .agent-work/usage.jsonl)"
# native subagent 는 비용을 보고하지 않는다 — 전사의 토큰을 Claude 가격표(API 표준 요금)로 환산한 추정치를 적는다(reported 아님).
#   claude-opus-5-5: 입력 3×$4 + 캐시 읽기 500×$0.20 + 캐시 쓰기 5분 12×$5 + 1시간 8×$8 + 출력 40×$20 = $1036 / 1M
jq -e '.cost_kind=="estimated" and ((.estimated_cost_usd - 0.001036) | fabs) < 1e-12 and .pricing_basis=="anthropic-api-standard-2026-11-24" and .usage_observation_status=="transcript"
  and .input_uncached==3 and .cache_read==500 and .cache_write==20 and (.pricing_assumptions|tostring|contains("실제 청구액 아님"))' .agent-work/usage.jsonl >/dev/null \
  || fail "R26: native 호출의 비용 추정이 가격표 환산과 다름: $(cat .agent-work/usage.jsonl)"
# 전사에서 토큰을 읽은 호출은 '사용량 미관측'이 아니다. 보고 줄은 추정 비용에 포함하고 추정 불가 0건으로 적는다
r26_line="$( ( source "$LOADER"; usage_cost_report_line ) )"
case "$r26_line" in *"추정 비용(codex·claude native) \$0.001 (API 표준 요금 기준 환산, estimated)"*"부분·미집계 0건(일부 금액 확인 0건"*"claude_native=1건(reported \$0, estimated \$0.001, unknown 0)"*) ;;
  *) fail "R26: 비용 보고 줄이 native 추정 비용을 싣지 않거나 관측된 호출을 미관측으로 셈: $r26_line";; esac
# 환산할 수 없는 경우는 0 달러가 아니라 unknown: 캐시 쓰기의 TTL 구분 없음 · fast mode · US 전용 추론 · 가격표에 없는 모델 · 프롬프트 길이별 요금 모델의 집계 캡처
r26_est() { ( source "$LOADER"; claude_native_estimate_cost "$1" "$(claude_model_pricing claude-opus-5-5)" | jq -r '.estimated_cost_usd' ); }
[ "$(r26_est '{"input_tokens":3,"cache_read_input_tokens":500,"cache_creation_input_tokens":20,"output_tokens":40}')" = null ] || fail "R26: 캐시 쓰기 TTL 구분이 없는데 단가를 추측해 추정함"
[ "$(r26_est '{"input_tokens":3,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":40,"speeds":["fast"]}')" = null ] || fail "R26: fast mode 요청을 표준 요금으로 추정함"
[ "$(r26_est '{"input_tokens":3,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":40,"inference_geos":["us"]}')" = null ] || fail "R26: US 전용 추론 요청을 표준 요금으로 추정함"
[ "$(r26_est '{"input_tokens":1000000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0,"speeds":["standard"],"inference_geos":["global"]}')" = 4 ] || fail "R26: 입력 1M 토큰의 추정이 $4 가 아님"
# 불완전한 usage 는 정상 추정치로 기록하지 않는다: 필수 토큰 필드 누락·숫자 아님·음수, 일부 API 요청의 usage 누락 → unknown + partial(누락을 0 으로 읽지 않는다)
r26_full='"input_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0'
r26_chk() { ( source "$LOADER"; claude_native_usage_check "$1" | jq -r '[.status, (.error // "")] | join(" ")' ); }
for r26_bad in '{"input_tokens":1000,"cache_read_input_tokens":500,"cache_creation_input_tokens":0}' \
               '{"input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":40}' \
               '{"input_tokens":1000,"cache_read_input_tokens":500,"output_tokens":40}' \
               '{"input_tokens":-500,"cache_read_input_tokens":500,"cache_creation_input_tokens":0,"output_tokens":40}' \
               '{"input_tokens":"1000","cache_read_input_tokens":500,"cache_creation_input_tokens":0,"output_tokens":40}' \
               '{"cache_read_input_tokens":500,"cache_creation_input_tokens":0,"output_tokens":40}' \
               "{$r26_full,\"cache_write_5m_input_tokens\":-1,\"cache_write_1h_input_tokens\":1}" \
               "{$r26_full,\"usage_incomplete_requests\":1}"; do
  [ "$(r26_est "$r26_bad")" = null ] && [ "$(r26_chk "$r26_bad")" = "partial USAGE_FIELDS_INCOMPLETE" ] || fail "R26: 불완전한 usage 를 추정했거나 partial 로 판정하지 않음: $r26_bad → $(r26_est "$r26_bad") / $(r26_chk "$r26_bad")"
done
r26_bad="{$r26_full,\"api_requests\":2,\"usage_missing_requests\":1}"
[ "$(r26_est "$r26_bad")" = null ] && [ "$(r26_chk "$r26_bad")" = "partial USAGE_REQUESTS_MISSING" ] || fail "R26: usage 가 없는 API 요청이 있는데 추정함: $(r26_est "$r26_bad") / $(r26_chk "$r26_bad")"
r26_bad="{$r26_full,\"api_requests\":2,\"usage_side_iteration_requests\":1}"
[ "$(r26_est "$r26_bad")" = null ] && [ "$(r26_chk "$r26_bad")" = "partial USAGE_ITERATIONS_EXCLUDED" ] || fail "R26: 합계에 없는 보조 모델 호출(usage.iterations)이 있는데 추정함: $(r26_est "$r26_bad") / $(r26_chk "$r26_bad")"
r26_bad="{$r26_full,\"api_requests\":1,\"usage_unidentified_records\":2}"
[ "$(r26_est "$r26_bad")" = null ] && [ "$(r26_chk "$r26_bad")" = "partial USAGE_REQUEST_ID_MISSING" ] || fail "R26: message.id 없는 레코드가 있는데 추정함: $(r26_est "$r26_bad") / $(r26_chk "$r26_bad")"
[ "$(r26_chk '{}')" = "unavailable " ] && [ "$(r26_chk 'null')" = "unavailable " ] && [ "$(r26_est '{}')" = null ] || fail "R26: usage 가 없는 캡처가 unavailable 이 아님"
[ "$(r26_chk "{$r26_full}")" = "transcript " ] || fail "R26: 완전한 usage 가 transcript 로 판정되지 않음"
# speed·inference_geo 미보고는 표준 요금으로 가정해 추정하되 그 가정을 적는다. 둘 다 보고된 요청만이면 가정 문구가 없다
r26_asm() { ( source "$LOADER"; claude_native_estimate_cost "$1" "$(claude_model_pricing claude-opus-5-5)" | jq -r '.assumptions' ); }
[ "$(r26_est "{$r26_full}")" = 0.004 ] || fail "R26: speed·geo 미보고 요청의 추정이 표준 요금 환산이 아님"
case "$(r26_asm "{$r26_full}")" in *"speed 미보고 요청은 standard 로 가정"*"inference_geo 미보고 요청은 표준 요금"*) ;; *) fail "R26: speed·geo 미보고 가정이 assumptions 에 없음: $(r26_asm "{$r26_full}")";; esac
case "$(r26_asm "{$r26_full,\"speeds\":[\"standard\",\"unreported\"],\"inference_geos\":[\"global\"]}")" in *"speed 미보고"*) ;; *) fail "R26: 일부 요청의 speed 미보고 가정이 빠짐";; esac
case "$(r26_asm "{$r26_full,\"speeds\":[\"standard\"],\"inference_geos\":[\"global\"]}")" in *"미보고"*) fail "R26: 보고된 speed·geo 에 가정 문구가 붙음";; esac
r26_tiered="$( source "$LOADER"; claude_model_pricing claude-haiku-5-5 )" || fail "R26: claude-haiku-5-5 에 가격이 없음"
jq -e '. == {kind:"tiered", basis:"anthropic-api-standard-2026-12-24", threshold_prompt_tokens:100000,
  low:{input:0.1, cache_read:0.01, cache_write_5m:0.125, cache_write_1h:0.2, output:0.5},
  high:{input:0.5, cache_read:0.05, cache_write_5m:0.625, cache_write_1h:1, output:2.5}}' <<< "$r26_tiered" >/dev/null || fail "R26: claude-haiku-5-5 의 구간 요금 불일치: $r26_tiered"
for r26_model in claude-opus-5-5-20260101 claude-haiku-4-5; do
  ( source "$LOADER"; claude_model_pricing "$r26_model" >/dev/null ) && fail "R26: 가격표에 없는 모델에 가격을 돌려줌: $r26_model"
done
( source "$LOADER"; printf '{"cli":"claude_native","cost_usd":null,"estimated_cost_usd":null,"usage_observation_status":"unavailable"}\n' > "$TMP/r26.usage"; [ "$(usage_summary "$TMP/r26.usage" | jq -r '.usage_unobserved_invocations')" = 1 ] ) \
  || fail "R26: 전사에 usage 가 없는 native 호출이 미관측으로 세어지지 않음"
[ ! -e .agent-work/.session-validator-design-01-ddd.native.json ] || fail "R19: accept 하지 않은 검증자 세션이 확정됨"
pass "R09·R06·R26. completed 원문만 수용(1회), 중복 훅 무시, usage 는 관측값 + 비용 unknown"

# ================= R10 SubagentHandback 모드 =================
role_ro VALIDATOR "validator-design-02-a" "design-validator-round-02" "$TMP/v2.json"; [ "$RC" = 42 ] || fail "R10: 요청 발행 실패"
SIM_HANDBACK=1 SIM_CLOSING='{"verdict":"BLOCK","note":"closing text"}' sim_agent "$PASS_JSON" || fail "R10: dispatch 실패"
jq -e '.report_source=="SubagentHandback" and .closing_text_ignored>0' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null || fail "R10: 보고 출처가 SubagentHandback 이 아님"
role_ro VALIDATOR "validator-design-02-b" "design-validator-round-02" "$TMP/v2.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/v2.json")" = PASS ] || { cat "$TMP/last.log"; fail "R10: Handback 의 message 가 결과로 쓰이지 않음 (rc $RC)"; }
[ "$(jq -r '.agent_id' "$ND/requests/$id1.json" 2>/dev/null)" != "$SIM_LAST_AGENT" ] || true
pass "R10. SubagentHandback 의 실제 message 만 결과 — SubagentStop closing text 로 대체하지 않음"

# ================= 보고 레코드가 SubagentStop 보다 늦게 쓰이는 경우(실모델 POC 에서 관측한 경쟁) =================
role_ro VALIDATOR "validator-design-05-a" "design-validator-round-05" "$TMP/v5r.json"; [ "$RC" = 42 ] || fail "지연 보고: 요청 발행 실패"
sim_pre; sim_post agentlate claude-opus-5-5; late_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$late_prompt" '{type:"user", agentId:"agentlate", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentlate", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"l1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:1, output_tokens:1}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
} > "$TMP/transcripts/agent-agentlate.jsonl"
( sleep 1; jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentlate", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"l2", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:1, output_tokens:1}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}' >> "$TMP/transcripts/agent-agentlate.jsonl" ) &
sim_stop agentlate feature-validator; wait
jq -e '.report_status=="OK" and .report_source=="SubagentHandback" and .report_wait_tries>=1' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "지연 보고: 전사에 늦게 쓰인 보고를 기다리지 않고 NO_REPORT 로 캡처함: $(cat "$ND/results/$(req_get '.request_id').capture.json")"
role_ro VALIDATOR "validator-design-05-b" "design-validator-round-05" "$TMP/v5r.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "지연 보고: 수용 실패 (rc $RC)"; }
# 끝까지 보고가 없으면 NO_REPORT — 성공으로 받지 않는다
role_ro VALIDATOR "validator-design-06-a" "design-validator-round-06" "$TMP/v6r.json"; [ "$RC" = 42 ] || fail "무보고: 요청 발행 실패"
sim_pre; sim_post agentnone claude-opus-5-5; late_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
jq -nc --arg p "$late_prompt" '{type:"user", agentId:"agentnone", sessionId:"sess-main", message:{role:"user", content:$p}}' > "$TMP/transcripts/agent-agentnone.jsonl"
jq -nc '{type:"assistant", agentId:"agentnone", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"n1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:1, output_tokens:1}, content:[{type:"tool_use", name:"Read", input:{}}]}}' >> "$TMP/transcripts/agent-agentnone.jsonl"
FEATURE_NATIVE_REPORT_WAIT_TRIES=2 sim_stop agentnone feature-validator
role_ro VALIDATOR "validator-design-06-b" "design-validator-round-06" "$TMP/v6r.json"
[ "$RC" = 1 ] && grep -q 'report_status NO_REPORT' "$TMP/last.log" && [ ! -e "$TMP/v6r.json" ] || { cat "$TMP/last.log"; fail "무보고: 보고 없는 실행이 성공으로 처리됨 (rc $RC)"; }
pass "보고 레코드 지연 → 기다려 캡처 / 끝까지 없으면 NO_REPORT(성공 아님)"

# ================= U1 불완전한 usage 의 종단 경로: 훅이 누락을 세고, usage 행은 unknown + partial(완료 판정은 그대로) =================
u1_row() { jq -c --arg l "$1" 'select(.label==$l)' .agent-work/usage.jsonl; }
# 위 지연 보고 사례의 전사는 usage 에 cache_read·cache_creation 필드가 없다 → 필수 필드 누락. 결과는 수용됐고(위 rc 0) 비용만 unknown 이다
u1_row design-validator-round-05 | jq -e '.cost_kind=="unknown" and .estimated_cost_usd==null and .usage_observation_status=="partial"
    and .usage_error=="USAGE_FIELDS_INCOMPLETE" and .usage_breakdown.api_requests==2
    and .input_uncached==2 and .output==2 and .cache_read==null and .cache_write==null
    and .usage_breakdown.unknown_components==2 and .context_last_turn==null and .success==true' >/dev/null \
  || fail "U1: 불완전 요청을 집계 가능한 비용으로 기록했거나 요청 수를 잃음: $(u1_row design-validator-round-05)"
# 실패한 호출의 사유(report 상태)는 usage 진단 코드에 덮이지 않는다
u1_row design-validator-round-06 | jq -e '.cost_kind=="unknown" and .usage_observation_status=="partial"
    and .usage_error=="NATIVE_REPORT_NO_REPORT+USAGE_FIELDS_INCOMPLETE" and .success==false' >/dev/null \
  || fail "U1: 보고 실패 사유와 usage 진단 코드가 함께 남지 않음: $(u1_row design-validator-round-06)"
# 두 번째 요청의 이전 스트림은 완전하지만 마지막 레코드에는 usage가 없다. 마지막 값만 검증해 API 요청 2건·usage 누락 1건으로 센다.
role_ro VALIDATOR "validator-design-41-a" "design-validator-round-41" "$TMP/v41.json"; [ "$RC" = 42 ] || fail "U1: 요청 발행 실패"
sim_pre; sim_post agentmiss claude-opus-5-5; u1_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u1_prompt" '{type:"user", agentId:"agentmiss", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentmiss", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"u1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:3, cache_read_input_tokens:500, cache_creation_input_tokens:20, output_tokens:40, cache_creation:{ephemeral_5m_input_tokens:12, ephemeral_1h_input_tokens:8}, speed:"standard", inference_geo:"global"}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc '{type:"assistant", agentId:"agentmiss", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"u2", model:"claude-opus-5-5", stop_reason:null, usage:{input_tokens:10000, cache_read_input_tokens:0, cache_creation_input_tokens:0, output_tokens:20000}, content:[{type:"text", text:"<streaming>"}]}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentmiss", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"u2", model:"claude-opus-5-5", stop_reason:"end_turn", content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentmiss.jsonl"
sim_stop agentmiss feature-validator
jq -e '.report_status=="OK" and .usage.api_requests==2 and .usage.usage_missing_requests==1 and .usage.usage_incomplete_requests==0 and .usage.input_tokens==3' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U1: 훅이 usage 없는 요청을 세지 않음: $(jq -c '.usage' "$ND/results/$(req_get '.request_id').capture.json")"
role_ro VALIDATOR "validator-design-41-b" "design-validator-round-41" "$TMP/v41.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/v41.json")" = PASS ] || { cat "$TMP/last.log"; fail "U1: usage 가 불완전하다는 이유로 결과 수용이 바뀜 (rc $RC)"; }
u1_row design-validator-round-41 | jq -e '.cost_kind=="estimated" and .usage_observation_status=="partial" and .success==true
    and ((.estimated_cost_usd-0.001036)|fabs)<1e-12 and .usage_breakdown.unknown_components==1
    and (.usage_breakdown.reasons|tostring|contains("USAGE_REQUESTS_MISSING"))' >/dev/null \
  || fail "U1: usage 없는 요청을 미확인으로 남기면서 다른 요청의 확인된 비용을 보존하지 못함: $(u1_row design-validator-round-41)"
# 토큰 필드가 숫자가 아니거나 음수인 전사: 훅의 요약(jq 한 벌)이 죽지 않고 보고를 캡처하며, 그 요청을 불완전으로 센다
role_ro VALIDATOR "validator-design-42-a" "design-validator-round-42" "$TMP/v42.json"; [ "$RC" = 42 ] || fail "U1: 요청 발행 실패(42)"
sim_pre; sim_post agentneg claude-opus-5-5; u1_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u1_prompt" '{type:"user", agentId:"agentneg", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentneg", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"g1", model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:-500, cache_read_input_tokens:"n/a", cache_creation_input_tokens:0, output_tokens:40, cache_creation:"n/a"}, content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentneg.jsonl"
sim_stop agentneg feature-validator
jq -e '.report_status=="OK" and .usage.api_requests==1 and .usage.usage_incomplete_requests==1' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U1: 비정상 토큰 필드가 있는 전사를 캡처하지 못했거나 불완전으로 세지 않음: $(cat "$ND/results/$(req_get '.request_id').capture.json" 2>/dev/null)"
role_ro VALIDATOR "validator-design-42-b" "design-validator-round-42" "$TMP/v42.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U1: 수용 실패(42) (rc $RC)"; }
[ "$(u1_row design-validator-round-42 | jq -r '[.cost_kind, .estimated_cost_usd, .usage_observation_status, .usage_error, .input_uncached] | @csv')" = '"unknown",,"partial","USAGE_FIELDS_INCOMPLETE",' ] \
  || fail "U1: 음수·비숫자 토큰이 추정 비용으로 기록됨: $(u1_row design-validator-round-42)"
# 요청 안의 동일한 advisor_message 두 개는 서로 다른 호출로 각각 자체 모델 단가로 계산한다.
# 컨텍스트는 비용과 따로 잰다: 마지막 본 모델 호출(iterations 의 마지막 type message)의 입력 2 + 97610 이 그대로 남는다
role_ro VALIDATOR "validator-design-43-a" "design-validator-round-43" "$TMP/v43.json"; [ "$RC" = 42 ] || fail "U1: 요청 발행 실패(43)"
sim_pre; sim_post agentadv claude-opus-5-5; u1_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u1_prompt" '{type:"user", agentId:"agentadv", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentadv", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"a1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:2, cache_read_input_tokens:100, cache_creation_input_tokens:0, output_tokens:10, cache_creation:{ephemeral_5m_input_tokens:0, ephemeral_1h_input_tokens:0}, speed:"standard", inference_geo:"global", iterations:[{type:"message", input_tokens:2, output_tokens:10, cache_read_input_tokens:100, cache_creation_input_tokens:0}]}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentadv", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"a2", model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:4, cache_read_input_tokens:186251, cache_creation_input_tokens:0, output_tokens:411, cache_creation:{ephemeral_5m_input_tokens:0, ephemeral_1h_input_tokens:0}, speed:"standard", inference_geo:"global", iterations:[{type:"message", input_tokens:2, output_tokens:121, cache_read_input_tokens:88641, cache_creation_input_tokens:0}, {type:"advisor_message", model:"claude-fable-5-2", input_tokens:96060, output_tokens:10356, cache_read_input_tokens:0, cache_creation_input_tokens:0}, {type:"advisor_message", model:"claude-fable-5-2", input_tokens:96060, output_tokens:10356, cache_read_input_tokens:0, cache_creation_input_tokens:0}, {type:"message", input_tokens:2, output_tokens:290, cache_read_input_tokens:97610, cache_creation_input_tokens:0}]}, content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentadv.jsonl"
sim_stop agentadv feature-validator
jq -e '.report_status=="OK" and .usage.api_requests==2 and .usage.usage_side_iteration_requests==1 and .usage.usage_missing_requests==0 and .usage.usage_incomplete_requests==0' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U1: 훅이 보조 모델 호출이 있는 요청을 세지 않음: $(jq -c '.usage' "$ND/results/$(req_get '.request_id').capture.json")"
role_ro VALIDATOR "validator-design-43-b" "design-validator-round-43" "$TMP/v43.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U1: 수용 실패(43) (rc $RC)"; }
u1_row design-validator-round-43 | jq -e '.cost_kind=="estimated" and .usage_observation_status=="transcript" and .success==true
    and ((.estimated_cost_usd-2.4111542)|fabs)<1e-12 and .output==421 and .context_last_turn==97612
    and .context_source=="last_message_iteration" and .usage_breakdown.api_requests==2
    and .usage_breakdown.advisor_requests==2 and .usage_breakdown.unknown_components==0' >/dev/null \
  || fail "U1: 독립 Advisor 비용과 본 모델 컨텍스트·토큰이 올바르지 않음: $(u1_row design-validator-round-43)"
# message.id 가 없거나 문자열이 아닌 assistant 레코드: 서로 다른 요청 2건이 한 요청으로 묶여 마지막 토큰만 남으면 안 된다 → 묶지 않고 세기만 한다(요약 jq 가 죽지 않고 보고는 캡처)
role_ro VALIDATOR "validator-design-44-a" "design-validator-round-44" "$TMP/v44.json"; [ "$RC" = 42 ] || fail "U1: 요청 발행 실패(44)"
sim_pre; sim_post agentnoid claude-opus-5-5; u1_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u1_prompt" '{type:"user", agentId:"agentnoid", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentnoid", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:3, cache_read_input_tokens:500, cache_creation_input_tokens:0, output_tokens:40, cache_creation:{ephemeral_5m_input_tokens:0, ephemeral_1h_input_tokens:0}, speed:"standard", inference_geo:"global"}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentnoid", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:7, model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:5, cache_read_input_tokens:600, cache_creation_input_tokens:0, output_tokens:50, cache_creation:{ephemeral_5m_input_tokens:0, ephemeral_1h_input_tokens:0}, speed:"standard", inference_geo:"global"}, content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentnoid.jsonl"
sim_stop agentnoid feature-validator
jq -e '.report_status=="OK" and .usage.api_requests==0 and .usage.usage_unidentified_records==2 and .usage.input_tokens==0' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U1: 훅이 message.id 없는 레코드를 세지 않았거나 한 요청으로 묶음: $(cat "$ND/results/$(req_get '.request_id').capture.json" 2>/dev/null)"
role_ro VALIDATOR "validator-design-44-b" "design-validator-round-44" "$TMP/v44.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U1: 수용 실패(44) (rc $RC)"; }
u1_row design-validator-round-44 | jq -e '.cost_kind=="unknown" and .estimated_cost_usd==null and .usage_observation_status=="unavailable"
    and .usage_error=="USAGE_REQUEST_ID_MISSING" and .input_uncached==null and .output==null
    and .usage_breakdown.api_requests==0 and .usage_breakdown.unknown_components==2 and .context_last_turn==605 and .success==true' >/dev/null \
  || fail "U1: ID 없는 두 레코드를 귀속했거나, 마지막 레코드의 컨텍스트(5 + 600)를 잃음: $(u1_row design-validator-round-44)"
[ "$( ( source "$LOADER"; usage_summary | jq -r '[.usage_unobserved_invocations >= 5, .estimated_cost_usd > 1.22] | @csv' ) )" = 'true,true' ] || fail "U1: 불완전 관측 행이 미관측 집계에 들어가지 않음"
# 예산 경계의 통합 검사에서 사용할 실제 부분 관측 원장 행.
u1_row design-validator-round-41 > "$TMP/advisor-partial-row.jsonl"
pass "U1. 불완전한 usage(필수 필드 누락·음수·비숫자·일부 요청의 usage 누락·합계에 없는 보조 모델 호출·message.id 없는 레코드) → 확인분 보존과 이유 기록, 결과 수용은 불변. context_last_turn 은 마지막 본 모델 호출의 usage 가 검증될 때만 따로 남는다"

# ================= U2 컨텍스트 최대값(context_peak)·압축 관측: 훅 캡처 → native usage 행 =================
# 틀린 측정마다 다른 값이 나오게 짰다: 같은 id 의 앞 레코드 900001 · 보조 모델 항목 500100 · 보조 항목이 낀 요청 합계 600004 · 필드가 빠진 호출을 0 으로 읽으면 950000.
# 바른 peak 은 보조 항목이 낀 요청의 본 모델 항목 30002, 마지막 호출(context_last_turn)은 그보다 작은 1002 다. 비용 관측은 partial 이지만 컨텍스트 필드는 그대로 남는다.
role_ro VALIDATOR "validator-design-45-a" "design-validator-round-45" "$TMP/v45.json"; [ "$RC" = 42 ] || fail "U2: 요청 발행 실패(45)"
sim_pre; sim_post agentpeak claude-opus-5-5; u2_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u2_prompt" '{type:"user", agentId:"agentpeak", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentpeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"p1", model:"claude-opus-5-5", stop_reason:null, usage:{input_tokens:1, cache_read_input_tokens:900000, cache_creation_input_tokens:0, output_tokens:1}, content:[{type:"text", text:"..."}]}}'
  jq -nc '{type:"assistant", agentId:"agentpeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"p1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:1, cache_read_input_tokens:5000, cache_creation_input_tokens:0, output_tokens:20}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc '{type:"assistant", agentId:"agentpeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"p2", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:4, cache_read_input_tokens:600000, cache_creation_input_tokens:0, output_tokens:30, iterations:[{type:"message", input_tokens:2, output_tokens:10, cache_read_input_tokens:30000, cache_creation_input_tokens:0}, {type:"advisor_message", model:"claude-fable-5-2", input_tokens:500000, output_tokens:100, cache_read_input_tokens:100, cache_creation_input_tokens:0}, {type:"message", input_tokens:2, output_tokens:20, cache_read_input_tokens:20000, cache_creation_input_tokens:0}]}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc '{type:"assistant", agentId:"agentpeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"p3", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:950000, cache_creation_input_tokens:0, output_tokens:5}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc '{type:"system", subtype:"compact_boundary", content:"Conversation compacted", compactMetadata:{trigger:"auto", preTokens:123456}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentpeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"p4", model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:2, cache_read_input_tokens:1000, cache_creation_input_tokens:0, output_tokens:40}, content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentpeak.jsonl"
sim_stop agentpeak feature-validator
jq -e '.report_status=="OK" and .context_peak==30002 and .context_last_turn==1002 and .compaction_observed==true and .compaction_count==1 and .compaction_pre_tokens==123456' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U2: 훅이 context_peak(본 모델 호출 최대 30002)·압축 관측을 캡처하지 않음: $(cat "$ND/results/$(req_get '.request_id').capture.json" 2>/dev/null)"
role_ro VALIDATOR "validator-design-45-b" "design-validator-round-45" "$TMP/v45.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U2: 수용 실패(45) (rc $RC)"; }
u1_row design-validator-round-45 | jq -e '.usage_observation_status=="partial" and .context_peak==30002 and .context_last_turn==1002 and .context_compacted==true and .context_compactions==1
    and .compaction_pre_tokens==123456 and .context_window==null and has("context_window_source") and .context_window_source==null and (has("unit_id")|not) and (has("worker_generation")|not)' >/dev/null \
  || fail "U2: native 행의 컨텍스트 관측 필드가 캡처와 다르거나 창 크기 출처가 null 이 아니거나, 검증자 행에 워커 표식 키가 있음: $(u1_row design-validator-round-45)"
# 유효한 본 모델 호출이 하나도 없는 전사(필드 누락·usage 없음) → peak 은 0 이 아니라 null, 압축 없음은 0 회·false
role_ro VALIDATOR "validator-design-46-a" "design-validator-round-46" "$TMP/v46.json"; [ "$RC" = 42 ] || fail "U2: 요청 발행 실패(46)"
sim_pre; sim_post agentnopeak claude-opus-5-5; u2_prompt="$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
{ jq -nc --arg p "$u2_prompt" '{type:"user", agentId:"agentnopeak", sessionId:"sess-main", message:{role:"user", content:$p}}'
  jq -nc '{type:"assistant", agentId:"agentnopeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"n1", model:"claude-opus-5-5", stop_reason:"tool_use", usage:{input_tokens:7, output_tokens:5}, content:[{type:"tool_use", name:"Read", input:{}}]}}'
  jq -nc --arg r "$PASS_JSON" '{type:"assistant", agentId:"agentnopeak", sessionId:"sess-main", requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"n2", model:"claude-opus-5-5", stop_reason:"end_turn", content:[{type:"text", text:$r}]}}'
} > "$TMP/transcripts/agent-agentnopeak.jsonl"
sim_stop agentnopeak feature-validator
jq -e '.report_status=="OK" and .context_peak==null and .compaction_count==0 and .compaction_pre_tokens==null and .compaction_observed==false' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null \
  || fail "U2: 유효한 호출이 없는데 context_peak 이 null 이 아님: $(cat "$ND/results/$(req_get '.request_id').capture.json" 2>/dev/null)"
role_ro VALIDATOR "validator-design-46-b" "design-validator-round-46" "$TMP/v46.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U2: 수용 실패(46) (rc $RC)"; }
u1_row design-validator-round-46 | jq -e '.context_peak==null and .context_compacted==false and .context_compactions==0 and .compaction_pre_tokens==null and .context_window_source==null' >/dev/null \
  || fail "U2: 유효한 호출이 없는 행의 context_peak 이 null 이 아님: $(u1_row design-validator-round-46)"
pass "U2. context_peak = 요청별 마지막 레코드·본 모델 항목만·필드 누락 호출 제외의 최대값(마지막 호출과 따로), 압축 횟수·preTokens 캡처, native 행은 비용 관측과 무관하게 옮기고 context_window_source null, 검증자 행에 워커 표식 없음"

# ================= R11 다른 모델로 fallback =================
role_ro VALIDATOR "validator-design-03-a" "design-validator-round-03" "$TMP/v3.json"; [ "$RC" = 42 ] || fail "R11: 요청 발행 실패"
id3="$(req_get '.request_id')"
SIM_MODEL=claude-sonnet-5-5 sim_agent "$PASS_JSON" || fail "R11: dispatch 실패"
role_ro VALIDATOR "validator-design-03-b" "design-validator-round-03" "$TMP/v3.json"
[ "$RC" = 43 ] && grep -q NATIVE_MODEL_MISMATCH "$TMP/last.log" && [ ! -e "$TMP/v3.json" ] || { cat "$TMP/last.log"; fail "R11: 다른 모델의 결과가 불수용되지 않음 (rc $RC)"; }
role_ro VALIDATOR "validator-design-03-c" "design-validator-round-03" "$TMP/v3.json"
[ "$RC" = 43 ] && [ "$(req_get '.request_id')" = "$id3" ] && [ "$(req_get '.state')" = REJECTED ] || fail "R11: 불수용 뒤 재실행이 같은 사유로 멈추지 않음(자동 복구 금지)"
# 다른 호출 지점에 도달해도 낡은 요청 위에서 새 호출을 하지 않는다
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-01" "$TMP/r1.json"
[ "$RC" = 43 ] && grep -q NATIVE_PENDING_MISMATCH "$TMP/last.log" || fail "R07: 다른 호출 지점이 낡은 pending 위에서 진행함 (rc $RC)"
( bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$id3" ) > "$TMP/last.log" 2>&1 || { cat "$TMP/last.log"; fail "R11: 명시적 discard 실패"; }
[ ! -e "$ND/pending.json" ] && [ "$(jq -r '.state' "$ND/requests/$id3.json")" = ABANDONED ] || fail "R11: discard 가 요청을 치우지 않음"
pass "R11. 요청과 다른 모델의 결과 → 불수용, 재실행도 모델 0회로 같은 사유, 복구는 명시적 discard 뿐"

# ================= R29 요청 대기 중 backend 변경 =================
# 같은 호출 지점(slot)이어도, 남은 native 요청의 역할이 더는 claude_native 가 아니면 CLI 를 부르지 않는다. 요청 state 는 그대로 두므로 설정을 되돌리면 같은 요청이 이어진다.
: > "$CLI_LOG"
role_ro VALIDATOR "validator-design-07-a" "design-validator-round-07" "$TMP/v7.json"; [ "$RC" = 42 ] || fail "R29: 요청 발행 실패"
id7="$(req_get '.request_id')"
RC=0; ( set -e; source "$LOADER"; VALIDATOR_MODEL=gpt-6.2-astra; run_readonly_json_role VALIDATOR "validator-design-07-b" "design-validator-round-07" "$SCHEMA" "$TMP/v7.json" "p" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q NATIVE_PENDING_BACKEND_CHANGED "$TMP/last.log" && [ ! -s "$CLI_LOG" ] && [ ! -e "$TMP/v7.json" ] \
  || { cat "$TMP/last.log"; fail "R29: 모델을 codex 로 바꾼 같은 호출 지점이 남은 native 요청 위에서 CLI 를 호출함 (rc $RC, cli: $(cat "$CLI_LOG"))"; }
RC=0; ( set -e; source "$LOADER"; CLAUDE_BACKEND=legacy_cli; run_readonly_json_role VALIDATOR "validator-design-07-c" "design-validator-round-07" "$SCHEMA" "$TMP/v7.json" "p" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q NATIVE_PENDING_BACKEND_CHANGED "$TMP/last.log" && [ ! -s "$CLI_LOG" ] \
  || { cat "$TMP/last.log"; fail "R29: CLAUDE_BACKEND=legacy_cli 로 바꾼 같은 호출 지점이 claude -p 를 호출함 (rc $RC, cli: $(cat "$CLI_LOG"))"; }
[ "$(req_get '.request_id')" = "$id7" ] && [ "$(req_get '.state')" = PREPARED ] || fail "R29: backend 변경 중단이 요청 state 를 바꿈: $(req_get '.state')"
# 설정을 되돌리면 같은 요청이 그대로 이어진다
role_ro VALIDATOR "validator-design-07-d" "design-validator-round-07" "$TMP/v7.json"
[ "$RC" = 42 ] && [ "$(req_get '.request_id')" = "$id7" ] || fail "R29: 설정 원복 뒤 같은 요청이 이어지지 않음 (rc $RC)"
sim_agent "$PASS_JSON" || fail "R29: dispatch 실패"
# 결과가 캡처된 뒤(RESULT_READY)에 backend 가 바뀌어도 같다 — 수용도 CLI 호출도 하지 않는다
RC=0; ( set -e; source "$LOADER"; VALIDATOR_MODEL=gpt-6.2-astra; run_readonly_json_role VALIDATOR "validator-design-07-e" "design-validator-round-07" "$SCHEMA" "$TMP/v7.json" "p" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q NATIVE_PENDING_BACKEND_CHANGED "$TMP/last.log" && [ ! -s "$CLI_LOG" ] && [ ! -e "$TMP/v7.json" ] && [ "$(req_get '.state')" = RESULT_READY ] \
  || { cat "$TMP/last.log"; fail "R29: RESULT_READY 요청 위에서 backend 변경이 통과함 (rc $RC)"; }
role_ro VALIDATOR "validator-design-07-f" "design-validator-round-07" "$TMP/v7.json"; [ "$RC" = 0 ] && [ -s "$TMP/v7.json" ] || { cat "$TMP/last.log"; fail "R29: 설정 원복 뒤 수용 실패 (rc $RC)"; }
pass "R29. native 요청 대기 중 backend 변경(codex 모델·legacy_cli) → 같은 호출 지점이어도 CLI 0회로 중단, 요청 보존, 설정 원복 시 이어짐"

# ================= R07 프롬프트 해시·세션 mismatch =================
role_ro VALIDATOR "validator-design-04-a" "design-validator-round-04" "$TMP/v4.json"; [ "$RC" = 42 ] || fail "R07: 요청 발행 실패"
SIM_TAMPER=1 sim_agent "$PASS_JSON" || fail "R07: dispatch 실패"
role_ro VALIDATOR "validator-design-04-b" "design-validator-round-04" "$TMP/v4.json"
[ "$RC" = 43 ] && grep -q NATIVE_PROMPT_HASH_MISMATCH "$TMP/last.log" || { cat "$TMP/last.log"; fail "R07: 변조된 프롬프트의 결과가 불수용되지 않음 (rc $RC)"; }
( bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$(req_get '.request_id')" ) >/dev/null 2>&1 || fail "R07: discard 실패"
role_ro VALIDATOR "validator-design-04-c" "design-validator-round-04" "$TMP/v4.json"; [ "$RC" = 42 ] || fail "R07: 요청 재발행 실패"
sim_agent "$PASS_JSON" || fail "R07: dispatch 실패"
RC=0; ( set -e; source "$LOADER"; CLAUDE_CODE_SESSION_ID=sess-other run_readonly_json_role VALIDATOR k "design-validator-round-04" "$SCHEMA" "$TMP/v4.json" "smoke prompt for design-validator-round-04" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q NATIVE_OWNER_SESSION_MISMATCH "$TMP/last.log" || { cat "$TMP/last.log"; fail "R07: 다른 메인 세션이 결과를 가져감 (rc $RC)"; }
reset_native
pass "R07. 프롬프트 해시·소유 세션·호출 지점 불일치 → 불수용, 자동 복구 없음"

# ================= R13 읽기 전용 역할 =================
for a in feature-validator feature-reviewer; do
  grep -qx 'tools: Read, Grep, Glob' ".claude/skills/feature/agents/$a.md" && grep -qx 'permissionMode: dontAsk' ".claude/skills/feature/agents/$a.md" \
    || fail "R13: $a 정의의 도구가 읽기 전용(Read, Grep, Glob / dontAsk)이 아님"
done
for a in feature-designer feature-fixer feature-worker; do
  grep -E '^tools:' ".claude/skills/feature/agents/$a.md" | grep -Eq 'Agent|ScheduleWakeup|Task' && fail "R13: $a 정의가 하위 Agent·예약 도구를 허용함"
done
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-01" "$TMP/r1.json"; [ "$RC" = 42 ] || fail "R13: 요청 발행 실패"
SIM_SIDE='echo tampered >> src/u01.txt' sim_agent "$PASS_JSON" || fail "R13: dispatch 실패"
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-01" "$TMP/r1.json"
[ "$RC" = 43 ] && grep -q NATIVE_READONLY_VIOLATION "$TMP/last.log" && [ ! -e "$TMP/r1.json" ] || { cat "$TMP/last.log"; fail "R13: 읽기 전용 역할이 트리를 바꿨는데 판정이 수용됨 (rc $RC)"; }
git checkout -q -- src/u01.txt; reset_native
pass "R13. 검증자·리뷰어 정의는 쓰기 도구 없음 + 호출 전후 tree 가 다르면 판정 불수용"

# ================= R19 R17 세션 경계 =================
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-01" "$TMP/r1.json"; [ "$RC" = 42 ] && [ "$(req_get '.session_intent')" = NEW ] || fail "R19: 첫 리뷰가 NEW 가 아님"
sim_agent "$PASS_JSON" || fail "R19: dispatch 실패"; rev_agent="$SIM_LAST_AGENT"
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-01" "$TMP/r1.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "R19: 리뷰 결과 수용 실패"; }
[ ! -e .agent-work/.session-reviewer-a01.native.json ] || fail "R19: accept 전에 세션이 확정됨"
role_accept REVIEWER reviewer-a01 || fail "R19: role_session_accept 실패"
jq -e --arg a "$rev_agent" '.backend=="claude_native" and .agent_id==$a and .parent_session_id=="sess-main" and .model=="claude-sonnet-5-5"' .agent-work/.session-reviewer-a01.native.json >/dev/null \
  || fail "R19: native 세션 원장이 agent id·부모 세션·모델을 담지 않음"
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-02" "$TMP/r2.json"
[ "$RC" = 42 ] && [ "$(req_get '.session_intent')" = RESUME ] && [ "$(req_get '.resume_agent_id')" = "$rev_agent" ] || fail "R19: 같은 attempt 의 다음 라운드가 같은 Agent 재개가 아님"
grep -q "SendMessage" "$TMP/last.log" || fail "R19: 재개 안내가 SendMessage 가 아님"
SIM_TOOL=Agent sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "R19: 재개 요청을 새 Agent 로 여는 것이 거부되지 않음(묵시적 fresh)"
SIM_TO=someone-else sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "R19: 다른 Agent 로의 재개가 거부되지 않음"
sim_agent "$PASS_JSON" || fail "R19: SendMessage 재개 dispatch 실패"
[ "$SIM_LAST_AGENT" = "$rev_agent" ] || fail "R19: 재개가 다른 agent id 로 감"
jq -e '.prompt_wrapper=="coordinator_message" and .prompt_record_is_meta==true' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null || fail "R19: 재개 메시지(isMeta + 하네스 포장)가 인식되지 않음"
role_ro REVIEWER "reviewer-a01" "impl-review-a01-round-02" "$TMP/r2.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "R19: 재개 결과 수용 실패 (전사의 이전 턴과 섞였을 수 있다)"; }
grep -q '"reason":"CAPTURED"' "$ND/hook-trace.jsonl" || fail "R19: 훅 흔적(hook-trace.jsonl)에 캡처 기록이 없음"
role_ro REVIEWER "reviewer-a02" "impl-review-a02-round-01" "$TMP/r3.json"
[ "$RC" = 42 ] && [ "$(req_get '.session_intent')" = NEW ] || fail "R19: attempt 가 바뀌었는데 fresh Agent 가 아님"
( bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$(req_get '.request_id')" ) >/dev/null 2>&1 || fail "discard 실패"
role_ro VALIDATOR "validator-design-01-x" "design-validator-round-01" "$TMP/v5.json"; [ "$(req_get '.session_intent')" = NEW ] || fail "R19: 검증자가 fresh 가 아님"
( bash .claude/skills/feature/scripts/native-agent-bridge.sh discard "$(req_get '.request_id')" ) >/dev/null 2>&1 || fail "discard 실패"
# R17: 부모 세션이 바뀜(/clear·세션 교체) → 묵시적 fresh 금지
RC=0; ( set -e; source "$LOADER"; CLAUDE_CODE_SESSION_ID=sess-new run_readonly_json_role REVIEWER reviewer-a01 "impl-review-a01-round-03" "$SCHEMA" "$TMP/r4.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 1 ] && grep -q NATIVE_PARENT_SESSION_LOST "$TMP/last.log" && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "R17: 부모 세션 소실인데 요청이 발행됨 (rc $RC)"; }
# R17b: 같은 메인 세션이어도 원장의 형식·project_root·agent 정의 해시가 현재 전제와 다르면 재개 요청을 내지 않는다(요청 발행의 공통 원장 검사)
R17_LEDGER=.agent-work/.session-reviewer-a01.native.json; cp "$R17_LEDGER" "$TMP/r17.ledger"
for r17 in '.version = 99|깨졌거나 key/role' '.project_root = "/elsewhere"|SESSION_LEDGER_MISMATCH' '.agent_definition_sha256 = "0000"|SESSION_LEDGER_MISMATCH'; do
  jq "${r17%%|*}" "$TMP/r17.ledger" > "$R17_LEDGER"
  RC=0; ( set -e; source "$LOADER"; run_readonly_json_role REVIEWER reviewer-a01 "impl-review-a01-round-03" "$SCHEMA" "$TMP/r4.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
  [ "$RC" = 1 ] && grep -qF "${r17#*|}" "$TMP/last.log" && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "R17b(${r17%%|*}): 원장이 현재 전제와 다른데 요청이 발행됨 (rc $RC)"; }
done
cp "$TMP/r17.ledger" "$R17_LEDGER"
pass "R19·R17. 검증자 매회 fresh / 리뷰어 attempt 단위 재개(SendMessage, 같은 agent id) / 부모 세션 소실 시 묵시적 fresh 금지 / 원장 형식·project_root·정의 해시 불일치 시 재개 요청 없음"

# ================= R27 이전 backend 세션의 묵시적 마이그레이션 금지 =================
echo "11111111-2222-3333-4444-555555555555" > .agent-work/.session-reviewer-a09
role_ro REVIEWER "reviewer-a09" "impl-review-a09-round-01" "$TMP/r9.json"
[ "$RC" = 1 ] && grep -q SESSION_CLI_MISMATCH "$TMP/last.log" && [ ! -e "$ND/pending.json" ] && [ -f .agent-work/.session-reviewer-a09 ] || { cat "$TMP/last.log"; fail "R27: claude -p 세션이 native 로 묵시적 이관됨 (rc $RC)"; }
RC=0; ( set -e; source "$LOADER"; CLAUDE_BACKEND=legacy_cli; run_readonly_json_role REVIEWER reviewer-a01 "impl-review-a01-round-03" "$SCHEMA" "$TMP/r9.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 1 ] && grep -q SESSION_CLI_MISMATCH "$TMP/last.log" && [ ! -s "$CLI_LOG" ] || { cat "$TMP/last.log"; fail "R27: native 세션이 claude -p 로 묵시적 이관됨 (rc $RC)"; }
reset_native
pass "R27. 진행 중인 claude -p ↔ native 세션은 서로 자동 이관되지 않음(상태 보존)"

# ================= D1 다른 PreToolUse 훅이 거부한 호출 =================
# PreToolUse 훅들은 병렬로 돌고 하나라도 거부하면 도구는 실행되지 않는다. 이 스킬의 훅은 allow 를 돌려줬지만 그것은 실행의 증거가 아니다.
# (2026-11-23 실모델 종단에서 관측: 다른 PreToolUse 훅이 Agent 호출을 거부했는데 요청이 DISPATCHED 로 굳어 "완료 대기"에서 영원히 멈췄다.)
reset_native; : > "$CLI_LOG"; BR=".claude/skills/feature/scripts/native-agent-bridge.sh"
role_ro VALIDATOR "validator-design-11-a" "design-validator-round-11" "$TMP/d1.json"; [ "$RC" = 42 ] || fail "D1: 요청 발행 실패"
idd="$(req_get '.request_id')"
sim_pre; tu1="$SIM_TU"
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || fail "D1: 이 스킬의 훅이 정상 dispatch 를 거부함"
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.dispatch_attempt.tool_use_id')" = "$tu1" ] && [ "$(req_get '.dispatch_attempt.session_id')" = sess-main ] && [ "$(req_get '.dispatched_at // ""')" = "" ] \
  || fail "D1: PreToolUse 가 요청을 DISPATCHED 로 확정했거나 시도(tool_use_id·세션)를 기록하지 않음: state $(req_get '.state')"
# 거부 증거가 아직 없다(전사에 도구 결과 없음) → 불명: 대기(42), redispatch 불가, 두 번째 dispatch 거부
role_ro VALIDATOR "validator-design-11-b" "design-validator-round-11" "$TMP/d1.json"
[ "$RC" = 42 ] && grep -q '실행 여부 불명' "$TMP/last.log" && [ "$(req_get '.state')" = DISPATCHING ] || { cat "$TMP/last.log"; fail "D1: 증거 없는 DISPATCHING 재실행이 대기(42)가 아님 (rc $RC)"; }
( bash "$BR" redispatch "$idd" ) > "$TMP/last.log" 2>&1 && fail "D1: 거부가 확인되지 않았는데 redispatch 가 통과함"
grep -q '거부가 확인되지 않았다' "$TMP/last.log" && [ "$(req_get '.state')" = DISPATCHING ] || { cat "$TMP/last.log"; fail "D1: 불명 상태의 redispatch 거부 사유가 다르거나 state 가 바뀜"; }
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && [ "$(req_get '.dispatch_attempt.tool_use_id')" = "$tu1" ] \
  || fail "D1: 실행 여부 불명 상태에서 같은 요청의 두 번째 dispatch 가 거부되지 않았거나 앞선 시도 기록이 바뀜"
# 다른 훅의 거부가 메인 전사에 남았다 → 재실행은 모델·CLI 0회로 NATIVE_DISPATCH_DENIED(43), 요청 state 불변, 새 요청 없음
sim_main_result "$tu1" permission-rule "$DENY_TEXT"
role_ro VALIDATOR "validator-design-11-c" "design-validator-round-11" "$TMP/d1.json"
[ "$RC" = 43 ] && grep -q 'NATIVE_DISPATCH_DENIED' "$TMP/last.log" && grep -q 'parent cannot spawn same tier' "$TMP/last.log" && grep -q "redispatch $idd" "$TMP/last.log" \
  && [ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.request_id')" = "$idd" ] && [ "$(req_count)" = 1 ] && [ ! -s "$CLI_LOG" ] && [ ! -e "$TMP/d1.json" ] \
  || { cat "$TMP/last.log"; fail "D1: 거부된 dispatch 가 NATIVE_DISPATCH_DENIED 로 올라오지 않음 (rc $RC, state $(req_get '.state'), 요청 $(req_count)개)"; }
role_ro VALIDATOR "validator-design-11-d" "design-validator-round-11" "$TMP/d1.json"
[ "$RC" = 43 ] && [ "$(req_count)" = 1 ] || fail "D1: 거부 뒤 재실행이 같은 사유로 멈추지 않음(자동 재전송·자동 fresh 금지) (rc $RC)"
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || fail "D1: 거부가 확인됐어도 명시적 redispatch 전에는 다시 보낼 수 없어야 함"
# 명시적 재시도: 같은 요청(id·payload·intent)이 PREPARED 로 — 새 요청도 fresh Agent 도 아니다
sha_before="$(req_get '.dispatch_sha256')"
( bash "$BR" redispatch "$idd" ) > "$TMP/last.log" 2>&1 || { cat "$TMP/last.log"; fail "D1: 거부가 확인된 요청의 redispatch 실패"; }
[ "$(req_get '.state')" = PREPARED ] && [ "$(req_get '.request_id')" = "$idd" ] && [ "$(req_get '.session_intent')" = NEW ] && [ "$(req_get '.dispatch_sha256')" = "$sha_before" ] \
  && [ "$(req_get '.dispatch_history|length')" = 1 ] && [ "$(req_get '.dispatch_history[0].tool_use_id')" = "$tu1" ] && [ "$(req_get '.dispatch_history[0].outcome')" = DENIED ] && [ "$(req_get '.dispatch_attempt // "none"')" = none ] \
  || fail "D1: redispatch 가 같은 요청을 PREPARED 로 되돌리지 않았거나 시도 이력을 남기지 않음: $(req_get '{state, dispatch_history}|tostring')"
role_ro VALIDATOR "validator-design-11-e" "design-validator-round-11" "$TMP/d1.json"; [ "$RC" = 42 ] && [ "$(req_count)" = 1 ] || fail "D1: redispatch 뒤 재실행이 같은 요청을 재제시하지 않음 (rc $RC)"
sim_agent "$PASS_JSON" || fail "D1: 재시도 dispatch 실패"
[ "$(req_get '.dispatch_attempt.n')" = 2 ] && [ "$(req_get '.dispatch_attempt.tool_use_id')" != "$tu1" ] || fail "D1: 재시도가 새 시도(n=2, 새 tool_use_id)로 기록되지 않음"
role_ro VALIDATOR "validator-design-11-f" "design-validator-round-11" "$TMP/d1.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/d1.json")" = PASS ] && [ "$(jq -r '.state' "$ND/requests/$idd.json")" = CONSUMED ] || { cat "$TMP/last.log"; fail "D1: 재시도한 요청의 결과 수용 실패 (rc $RC)"; }
# 명시적 정리: 거부된 요청을 버린다(재시도 대신)
role_ro VALIDATOR "validator-design-12-a" "design-validator-round-12" "$TMP/d1b.json"; [ "$RC" = 42 ] || fail "D1: 요청 발행 실패"
idd2="$(req_get '.request_id')"; sim_pre; sim_main_result "$SIM_TU" user-rejected "The user doesn't want to proceed with this tool use."
role_ro VALIDATOR "validator-design-12-b" "design-validator-round-12" "$TMP/d1b.json"; [ "$RC" = 43 ] && grep -q 'NATIVE_DISPATCH_DENIED' "$TMP/last.log" || fail "D1: 사용자 거절(user-rejected)이 거부로 판정되지 않음 (rc $RC)"
( bash "$BR" discard "$idd2" ) > "$TMP/last.log" 2>&1 || { cat "$TMP/last.log"; fail "D1: 거부된 요청의 discard 실패"; }
[ ! -e "$ND/pending.json" ] && [ "$(jq -r '.state + "/" + .abandoned_from_state' "$ND/requests/$idd2.json")" = "ABANDONED/DISPATCHING" ] || fail "D1: discard 가 요청을 치우지 않음"
[ "$(jq -r '.abandoned_dispatch_evidence.verdict' "$ND/requests/$idd2.json")" = DENIED ] || fail "D1: discard 가 확인한 거부 판정을 남기지 않음"
# 모르는 형태의 오류(거부 종류 없음)는 거부가 아니다 — 불명으로 남는다
role_ro VALIDATOR "validator-design-12-c" "design-validator-round-12" "$TMP/d1b.json"; [ "$RC" = 42 ] || fail "D1: 요청 재발행 실패"
idd3="$(req_get '.request_id')"; sim_pre
jq -nc --arg tu "$SIM_TU" '{type:"user", sessionId:"sess-main", message:{role:"user", content:[{type:"tool_result", is_error:true, tool_use_id:$tu, content:"Agent crashed after launch"}]}}' >> "$MAIN_TR"
role_ro VALIDATOR "validator-design-12-d" "design-validator-round-12" "$TMP/d1b.json"
[ "$RC" = 42 ] && grep -q "알려진 '실행 전 거부' 종류가 아니다" "$TMP/last.log" || { cat "$TMP/last.log"; fail "D1: 거부 종류 없는 도구 오류가 불명(42)으로 남지 않음 (rc $RC)"; }
( bash "$BR" redispatch "$idd3" ) > /dev/null 2>&1 && fail "D1: 거부 종류 없는 오류에 redispatch 가 통과함"
( bash "$BR" discard "$idd3" ) > "$TMP/last.log" 2>&1 && grep -q 'Agent 가 아직 돌고 있을 수 있다' "$TMP/last.log" || { cat "$TMP/last.log"; fail "D1: 불명 요청의 discard 가 실패했거나 경고가 없음"; }
jq -e '.abandoned_dispatch_evidence | .verdict == "UNKNOWN" and (.detail | length > 0)' "$ND/requests/$idd3.json" >/dev/null || fail "D1: discard 가 불명 판정을 남기지 않음"
[ ! -s "$CLI_LOG" ] || fail "D1: CLI 가 호출됨: $(cat "$CLI_LOG")"
pass "D1. 다른 PreToolUse 훅이 거부한 호출 → DISPATCHED 로 굳지 않음, 거부 확인 시 43(state 불변)·명시적 redispatch(같은 요청)/discard, 불명은 재전송 불가"

# ================= D2 PostToolUse 누락 + 다른 호출의 이벤트 + 실행 확인으로 볼 수 없는 응답 =================
reset_native
role_ro VALIDATOR "validator-design-13-a" "design-validator-round-13" "$TMP/d2.json"; [ "$RC" = 42 ] || fail "D2: 요청 발행 실패"
idp="$(req_get '.request_id')"; sim_pre; tu2="$SIM_TU"
SIM_POST_TU=toolu_someone_else sim_post agentx claude-opus-5-5
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.post_tool // "none"')" = none ] || fail "D2: 다른 tool_use_id 의 PostToolUse 가 요청 상태를 바꿈"
SIM_POST_SESSION=sess-other sim_post agentx claude-opus-5-5
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.post_tool // "none"')" = none ] || fail "D2: 다른 메인 세션의 PostToolUse 가 요청 상태를 바꿈"
grep -q '"reason":"POST_TOOL_USE_ID_MISMATCH"' "$ND/hook-trace.jsonl" && grep -q '"reason":"POST_SESSION_MISMATCH"' "$ND/hook-trace.jsonl" || fail "D2: 무시한 PostToolUse 의 흔적이 없음"
SIM_POST_RESPONSE='{"status":"async_launched"}' sim_post agentx claude-opus-5-5
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.post_tool.launch_confirmed')" = false ] || fail "D2: agentId 없는 응답이 실행 확인으로 처리됨"
SIM_POST_RESPONSE='"Error: something"' sim_post agentx claude-opus-5-5
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.post_tool.response_shape')" = string ] || fail "D2: 문자열 오류 응답이 실행 확인으로 처리됨"
role_ro VALIDATOR "validator-design-13-b" "design-validator-round-13" "$TMP/d2.json"
[ "$RC" = 42 ] && grep -q '실행 여부 불명' "$TMP/last.log" && [ "$(req_count)" = 1 ] || { cat "$TMP/last.log"; fail "D2: PostToolUse 누락 상태의 재실행이 불명 대기(42)가 아님 (rc $RC)"; }
sim_pre; [ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && [ "$(req_get '.dispatch_attempt.tool_use_id')" = "$tu2" ] || fail "D2: PostToolUse 누락 상태의 중복 dispatch 가 차단되지 않음"
grep -q '"reason":"DUPLICATE_DISPATCH_BLOCKED"' "$ND/hook-trace.jsonl" || fail "D2: 중복 dispatch 차단 흔적이 없음"
# 전사에는 성공 결과가 있는데 PostToolUse 가 없었다 → 실행됨: 재전송 불가, 대기
sim_main_result "$tu2"
( bash "$BR" redispatch "$idp" ) > "$TMP/last.log" 2>&1 && fail "D2: 실행된 요청에 redispatch 가 통과함"
grep -q 'EXECUTED' "$TMP/last.log" || { cat "$TMP/last.log"; fail "D2: 성공 도구 결과가 EXECUTED 로 판정되지 않음"; }
pass "D2. PostToolUse 누락 → 실행 여부 불명(대기·중복 dispatch 차단·redispatch 불가), 다른 tool_use_id·다른 세션·불완전 응답은 상태를 바꾸지 못함"

# ================= D3 SubagentStop 선도착 + PostToolUse 지연·중복 =================
# 위 요청(DISPATCHING, PostToolUse 없음)의 Agent 가 끝났다. 먼저 결속되지 않는 종료 이벤트들 — 캡처도 상태 변경도 없어야 한다.
d3_prompt="$(cat "$(req_get '.prompt_path')")"
mk_tr() { # agent-id session
  { jq -nc --arg p "$d3_prompt" --arg a "$1" --arg s "$2" '{type:"user", agentId:$a, sessionId:$s, message:{role:"user", content:$p}}'
    jq -nc --arg r "$PASS_JSON" --arg a "$1" --arg s "$2" '{type:"assistant", agentId:$a, sessionId:$s, requestedModel:"claude-opus-5-5", effort:"medium", message:{id:"d3", model:"claude-opus-5-5", stop_reason:"end_turn", usage:{input_tokens:3, output_tokens:4}, content:[{type:"text", text:$r}]}}'
  } > "$TMP/transcripts/agent-$1.jsonl"
}
mk_tr agentd3 sess-main
SIM_SESSION=sess-other sim_stop agentd3 feature-validator
[ "$(req_get '.state')" = DISPATCHING ] && [ ! -e "$ND/results/$idp.capture.json" ] || fail "D3: 다른 메인 세션의 SubagentStop 이 결과를 캡처함"
sim_stop agentd3 feature-reviewer
[ "$(req_get '.state')" = DISPATCHING ] && [ ! -e "$ND/results/$idp.capture.json" ] || fail "D3: 다른 Agent 종류의 SubagentStop 이 결과를 캡처함"
cp "$TMP/transcripts/agent-agentd3.jsonl" "$TMP/transcripts/agent-agentimp.jsonl"; sim_stop agentimp feature-validator
[ "$(req_get '.state')" = DISPATCHING ] && [ ! -e "$ND/results/$idp.capture.json" ] || fail "D3: 전사의 agent id 와 다른 agent 의 SubagentStop 이 결과를 캡처함"
# 결속되는 종료 이벤트가 PostToolUse 보다 먼저 왔다 → 캡처한다
sim_stop agentd3 feature-validator
[ "$(req_get '.state')" = RESULT_READY ] && [ "$(req_get '.captured_from_state')" = DISPATCHING ] && [ "$(jq -r '.captured_from_state' "$ND/results/$idp.capture.json")" = DISPATCHING ] \
  || fail "D3: PostToolUse 보다 먼저 온 SubagentStop 이 캡처되지 않음: state $(req_get '.state')"
capsum="$(shasum "$ND/results/$idp.capture.json" | cut -d' ' -f1)"
# 늦은 PostToolUse: RESULT_READY 를 덮어쓰지 않는다(보조 기록만, 처음 한 번)
SIM_PRE_TOOL=Agent; SIM_TU="$tu2"; SIM_OUT="$(jq -nc --arg p "$d3_prompt" '{hookSpecificOutput:{updatedInput:{subagent_type:"feature-validator", prompt:$p}}}')"
sim_post agentd3 claude-opus-5-5
[ "$(req_get '.state')" = RESULT_READY ] && [ "$(req_get '.post_tool.late')" = true ] && [ "$(req_get '.post_tool.agent_id')" = agentd3 ] && [ "$(req_get '.dispatched_at // ""')" = "" ] \
  || fail "D3: 늦은 PostToolUse 가 RESULT_READY 를 덮어썼거나 보조 기록이 없음: state $(req_get '.state')"
reqsum="$(shasum "$(req_file)" | cut -d' ' -f1)"
sim_post agentother claude-opus-5-5   # 중복(내용이 다른) 늦은 이벤트
[ "$(shasum "$(req_file)" | cut -d' ' -f1)" = "$reqsum" ] && [ "$(shasum "$ND/results/$idp.capture.json" | cut -d' ' -f1)" = "$capsum" ] || fail "D3: 중복된 늦은 PostToolUse 가 요청·캡처를 다시 씀"
role_ro VALIDATOR "validator-design-13-c" "design-validator-round-13" "$TMP/d2.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/d2.json")" = PASS ] || { cat "$TMP/last.log"; fail "D3: SubagentStop 선도착 요청의 결과 수용 실패 (rc $RC)"; }
SIM_PRE_TOOL=Agent sim_post agentd3 claude-opus-5-5
[ "$(jq -r '.state' "$ND/requests/$idp.json")" = CONSUMED ] || fail "D3: 소비된 요청을 늦은 PostToolUse 가 바꿈"
# 늦은 PostToolUse 의 agent id 가 전사와 다르면 수용하지 않는다(기존 결속 검사)
role_ro VALIDATOR "validator-design-14-a" "design-validator-round-14" "$TMP/d3.json"; [ "$RC" = 42 ] || fail "D3: 요청 발행 실패"
SIM_POST=0 SIM_AGENT_ID=agentd4 sim_agent "$PASS_JSON" || fail "D3: dispatch 실패"
[ "$(req_get '.state')" = RESULT_READY ] || fail "D3: PostToolUse 없는 완료가 캡처되지 않음"
sim_post agentwrong claude-opus-5-5
role_ro VALIDATOR "validator-design-14-b" "design-validator-round-14" "$TMP/d3.json"
[ "$RC" = 43 ] && grep -q NATIVE_SESSION_MISMATCH "$TMP/last.log" || { cat "$TMP/last.log"; fail "D3: PostToolUse 의 agent id 와 전사의 agent id 가 다른 결과가 수용됨 (rc $RC)"; }
( bash "$BR" discard "$(req_get '.request_id')" ) >/dev/null 2>&1 || fail "D3: discard 실패"
# 정상 순서 + PostToolUse 중복: DISPATCHED 는 한 번만 기록된다. 실행이 확인된 뒤에는 다른 agent 의 종료가 캡처되지 않는다.
role_ro VALIDATOR "validator-design-14-c" "design-validator-round-14" "$TMP/d3.json"; [ "$RC" = 42 ] || fail "D3: 요청 재발행 실패"
idq="$(req_get '.request_id')"; sim_pre; sim_post agentd5 claude-opus-5-5
[ "$(req_get '.state')" = DISPATCHED ] || fail "D3: 정상 PostToolUse 가 DISPATCHED 로 올리지 않음"
reqsum="$(shasum "$(req_file)" | cut -d' ' -f1)"; sim_post agentd5 claude-opus-5-5; sim_post agentd6 claude-opus-5-5
[ "$(shasum "$(req_file)" | cut -d' ' -f1)" = "$reqsum" ] || fail "D3: 중복 PostToolUse 가 DISPATCHED 요청을 다시 씀"
( bash "$BR" redispatch "$idq" ) >/dev/null 2>&1 && fail "D3: 실행이 확인된(DISPATCHED) 요청에 redispatch 가 통과함"
d3_prompt="$(cat "$(req_get '.prompt_path')")"; mk_tr agentd6 sess-main; sim_stop agentd6 feature-validator
[ "$(req_get '.state')" = DISPATCHED ] || fail "D3: PostToolUse 가 결속한 agent 와 다른 agent 의 SubagentStop 이 캡처됨"
mk_tr agentd5 sess-main; sim_stop agentd5 feature-validator
role_ro VALIDATOR "validator-design-14-d" "design-validator-round-14" "$TMP/d3.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "D3: 정상 순서 결과 수용 실패 (rc $RC)"; }
SIM_POST=late; role_ro VALIDATOR "validator-design-15-a" "design-validator-round-15" "$TMP/d3b.json"; sim_agent "$PASS_JSON" || fail "D3: late dispatch 실패"
role_ro VALIDATOR "validator-design-15-b" "design-validator-round-15" "$TMP/d3b.json"; [ "$RC" = 0 ] || fail "D3: PostToolUse 지연 요청 수용 실패 (rc $RC)"
SIM_POST=dup; role_ro VALIDATOR "validator-design-16-a" "design-validator-round-16" "$TMP/d3c.json"; sim_agent "$PASS_JSON" || fail "D3: dup dispatch 실패"
role_ro VALIDATOR "validator-design-16-b" "design-validator-round-16" "$TMP/d3c.json"; [ "$RC" = 0 ] || fail "D3: PostToolUse 중복 요청 수용 실패 (rc $RC)"
unset SIM_POST
# PREPARED 요청(dispatch 를 검증한 적 없음)의 종료 이벤트는 캡처하지 않는다
role_ro VALIDATOR "validator-design-17-a" "design-validator-round-17" "$TMP/d3d.json"; [ "$RC" = 42 ] || fail "D3: 요청 발행 실패"
d3_prompt="$(cat "$(req_get '.prompt_path')")"; mk_tr agentd7 sess-main; sim_stop agentd7 feature-validator
[ "$(req_get '.state')" = PREPARED ] && [ ! -e "$ND/results/$(req_get '.request_id').capture.json" ] || fail "D3: PREPARED 요청에 SubagentStop 이 결과를 캡처함"
reset_native
pass "D3. SubagentStop 선도착 → 전사 결속(세션·agent 종류·agent id) 통과분만 캡처, 늦은·중복 PostToolUse 는 RESULT_READY 를 덮어쓰지 않음"

# ================= D4 SendMessage 재개의 실행 확인 =================
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-01" "$TMP/d4.json"; [ "$RC" = 42 ] || fail "D4: 요청 발행 실패"
sim_agent "$PASS_JSON" || fail "D4: NEW dispatch 실패"; d4_agent="$SIM_LAST_AGENT"
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-01" "$TMP/d4.json"; [ "$RC" = 0 ] || fail "D4: R1 수용 실패"; role_accept REVIEWER reviewer-b01 || fail "D4: accept 실패"
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-02" "$TMP/d4b.json"; [ "$RC" = 42 ] && [ "$(req_get '.session_intent')" = RESUME ] || fail "D4: 재개 요청 발행 실패"
idr="$(req_get '.request_id')"; sim_pre; tur="$SIM_TU"
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.dispatch_attempt.tool')" = SendMessage ] || fail "D4: SendMessage PreToolUse 가 시도를 기록하지 않음"
# success:true 만으로는 재개의 증거가 아니다(다른 세션으로 보낸 메시지의 응답 모양)
SIM_POST_RESPONSE='{"success":true,"message":"queued in another session inbox","msg_id":"x"}' sim_post "$d4_agent"
[ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_get '.post_tool.launch_confirmed')" = false ] || fail "D4: resumedAgentId 없는 success 응답이 실행 확인으로 처리됨"
SIM_POST_RESPONSE='{"success":true,"message":"Resuming agent","resumedAgentId":"someone-else"}' sim_post "$d4_agent"
[ "$(req_get '.state')" = DISPATCHING ] || fail "D4: 다른 Agent 를 재개한 응답이 실행 확인으로 처리됨"
# 다른 훅이 SendMessage 를 거부했다 → 43, 명시적 redispatch 뒤에도 같은 Agent 의 재개다(fresh 로 바뀌지 않는다)
( bash "$BR" redispatch "$idr" ) >/dev/null 2>&1 && fail "D4: 거부 확인 없는 재개 요청에 redispatch 가 통과함"
sim_main_result "$tur" permission-rule 'PreToolUse:SendMessage hook error: blocked by another hook'
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-02" "$TMP/d4b.json"; [ "$RC" = 43 ] && grep -q NATIVE_DISPATCH_DENIED "$TMP/last.log" || { cat "$TMP/last.log"; fail "D4: 거부된 SendMessage 가 43 으로 올라오지 않음 (rc $RC)"; }
( bash "$BR" redispatch "$idr" ) > "$TMP/last.log" 2>&1 || { cat "$TMP/last.log"; fail "D4: redispatch 실패"; }
[ "$(req_get '.state')" = PREPARED ] && [ "$(req_get '.session_intent')" = RESUME ] && [ "$(req_get '.resume_agent_id')" = "$d4_agent" ] && [ "$(req_get '.post_tool // "none"')" = none ] || fail "D4: redispatch 뒤 재개 대상이 바뀜(묵시적 fresh)"
SIM_TOOL=Agent sim_pre; [ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && [ "$(req_get '.state')" = PREPARED ] || fail "D4: 거부 뒤 재개 요청을 새 Agent 로 여는 것이 거부되지 않음"
sim_pre; sim_post "$d4_agent"
[ "$(req_get '.state')" = DISPATCHED ] && [ "$(req_get '.post_tool.status')" = resumed ] && [ "$(req_get '.dispatched_agent_id')" = "$d4_agent" ] || fail "D4: 정상 재개 응답(resumedAgentId 일치)이 DISPATCHED 로 올리지 않음: $(req_get '.state')"
( bash "$BR" discard "$idr" ) >/dev/null 2>&1 || fail "D4: discard 실패"
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-02" "$TMP/d4b.json"; [ "$RC" = 42 ] && [ "$(req_get '.session_intent')" = RESUME ] && [ "$(req_get '.resume_agent_id')" = "$d4_agent" ] || fail "D4: discard 뒤 새 요청이 같은 Agent 의 재개가 아님(세션 보존 실패)"
sim_agent "$PASS_JSON" || fail "D4: 재개 dispatch 실패"
role_ro REVIEWER "reviewer-b01" "impl-review-b01-round-02" "$TMP/d4b.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "D4: 재개 결과 수용 실패 (rc $RC)"; }
[ ! -s "$CLI_LOG" ] || fail "D4: CLI 가 호출됨"
reset_native
pass "D4. SendMessage 재개 — success 만으로는 미확인, resumedAgentId 가 결속된 Agent 일 때만 DISPATCHED, 거부·정리 뒤에도 같은 Agent 재개(세션 원장 보존)"

# ================= R28 스킬·프롬프트·입력 지문 변경 뒤의 pending 결과 =================
role_ro VALIDATOR "validator-design-01-a" "design-validator-round-01" "$TMP/v6.json"; [ "$RC" = 42 ] || fail "R28: 요청 발행 실패"
sim_agent "$PASS_JSON" || fail "R28: dispatch 실패"
cp .claude/skills/feature/prompts/fixer.md "$TMP/fixer.md.keep"; echo "<!-- changed -->" >> .claude/skills/feature/prompts/fixer.md
role_ro VALIDATOR "validator-design-01-b" "design-validator-round-01" "$TMP/v6.json"
[ "$RC" = 43 ] && grep -q NATIVE_STALE_REQUEST "$TMP/last.log" && [ ! -e "$TMP/v6.json" ] || { cat "$TMP/last.log"; fail "R28: 스킬 변경 뒤 낡은 결과가 수용됨 (rc $RC)"; }
cp "$TMP/fixer.md.keep" .claude/skills/feature/prompts/fixer.md; reset_native
RC=0; ( set -e; source "$LOADER"; NATIVE_INPUT_FP=fp-1 run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/v6.json" "smoke prompt" "" ) > "$TMP/last.log" 2>&1 || RC=$?
sim_agent "$PASS_JSON" || fail "R28: dispatch 실패"
RC=0; ( set -e; source "$LOADER"; NATIVE_INPUT_FP=fp-2 run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/v6.json" "smoke prompt" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q '입력 지문' "$TMP/last.log" || { cat "$TMP/last.log"; fail "R28: 입력 지문 변경 뒤 낡은 결과가 수용됨 (rc $RC)"; }
reset_native
pass "R28. 요청 발행 뒤 스킬·프롬프트·입력 지문이 바뀌면 낡은 결과 거부"

# ================= U3 거부된 native 실행의 사용량 행 · 쓰기 측 중복 방지 =================
# 출처 결속(캡처·프롬프트 해시·세션·agent) 통과 뒤 결과 수용 검사에서 거부되면 REJECTED 표시 전에 행 1개(success=false, exit 43, usage_error 에 거부 코드)를 남긴다.
u3_rows() { [ -f .agent-work/usage.jsonl ] && jq -s --arg i "$1" '[.[] | select(.invocation_id == $i)] | length' .agent-work/usage.jsonl || echo 0; }
# 사후 보고서의 native 수용 분류(cost_summary.native_acceptance)를 지금의 요청·usage 기록으로 만든다 — DONE 상태만 흉내 내고 보고서·상태 파일은 바로 치운다
u3_acceptance() {
  printf '{"status":"DONE","updated_at":"2026-01-01T00:00:00+0000"}\n' > .agent-work/run-state.json
  ( source "$LOADER"; source "$TMP/repo/.claude/skills/feature/scripts/fast-check.sh"; source "$TMP/repo/.claude/skills/feature/scripts/post-run-report.sh"; post_run_report_write ) > "$TMP/u3-report.log" 2>&1 \
    || { cat "$TMP/u3-report.log"; fail "U3: 사후 보고서 생성 실패"; }
  jq -c '.cost_summary.native_acceptance | del(.note)' .agent-work/post-run-report.json
  rm -f .agent-work/run-state.json .agent-work/post-run-report.json
}
# (1) 입력 지문 변경 → NATIVE_STALE_REQUEST: 행 1개(관측 모델 하나 → 그 모델의 가격표 추정), 재실행(REJECTED 재보고)은 행을 더 쓰지 않음
reset_native
RC=0; ( set -e; source "$LOADER"; NATIVE_INPUT_FP=fp-1 run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/u3.json" "smoke prompt" "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 42 ] || fail "U3: 요청 발행 실패 (rc $RC)"; u3_id="$(req_get '.request_id')"
SIM_HANDBACK=1 sim_agent "$PASS_JSON" || fail "U3: dispatch 실패"
for u3_n in 1 2; do
  RC=0; ( set -e; source "$LOADER"; NATIVE_INPUT_FP=fp-2 run_readonly_json_role VALIDATOR k "design-validator-round-01" "$SCHEMA" "$TMP/u3.json" "smoke prompt" "" ) > "$TMP/last.log" 2>&1 || RC=$?
  [ "$RC" = 43 ] && grep -q NATIVE_STALE_REQUEST "$TMP/last.log" || { cat "$TMP/last.log"; fail "U3: 입력 지문 변경이 불수용되지 않음 (시도 $u3_n, rc $RC)"; }
done
[ "$(u3_rows "$u3_id")" = 1 ] && [ "$(wc -l < .agent-work/usage.jsonl | tr -d ' ')" = 1 ] || fail "U3: 거부 실행의 행이 1개가 아님(재보고가 행을 더 씀): $(cat .agent-work/usage.jsonl 2>/dev/null)"
jq -e --arg i "$u3_id" '.invocation_id == $i and .exit_code == 43 and .success == false and (.usage_error | test("NATIVE_STALE_REQUEST")) and .model == "claude-opus-5-5"
  and .backend == "claude_native" and .role == "VALIDATOR" and .schema_version == 6 and (.prompt_bytes | type) == "number"' .agent-work/usage.jsonl >/dev/null \
  || fail "U3: 입력 지문 거부 행의 필드가 다름: $(cat .agent-work/usage.jsonl)"
[ "$(jq -r '.state' "$ND/requests/$u3_id.json")" = REJECTED ] || fail "U3: 요청이 REJECTED 가 아님"
# (2) 요청별 모델 둘 → NATIVE_MODEL_MISMATCH. 결과는 거부하되, 가격이 확인된 요청만 합산한다.
reset_native
role_ro VALIDATOR "validator-design-05-a" "design-validator-round-05" "$TMP/u3.json"; [ "$RC" = 42 ] || fail "U3: 요청 발행 실패"
u3_id="$(req_get '.request_id')"
SIM_HANDBACK=1 SIM_FINAL_MODEL=claude-sonnet-5-5 sim_agent "$PASS_JSON" || fail "U3: dispatch 실패"
u3_cap="$ND/results/$u3_id.capture.json"
jq -e '(.models_observed|sort)==["claude-opus-5-5","claude-sonnet-5-5"]
  and ([.usage.requests[].model]|sort)==["claude-opus-5-5","claude-sonnet-5-5"]' "$u3_cap" >/dev/null ||
  fail "U3: 전사에서 요청별 모델 둘을 포착하지 못함"
role_ro VALIDATOR "validator-design-05-b" "design-validator-round-05" "$TMP/u3.json"
[ "$RC" = 43 ] && grep -q NATIVE_MODEL_MISMATCH "$TMP/last.log" && [ ! -e "$TMP/u3.json" ] || { cat "$TMP/last.log"; fail "U3: 관측 모델 둘이 불수용되지 않음 (rc $RC)"; }
# Opus 요청은 TTL 없는 쓰기 100토큰 때문에 미확인. Sonnet 요청은 (5×2 + 2000×0.1 + 70×10) / 10^6.
[ "$(u3_rows "$u3_id")" = 1 ] && jq -e '.exit_code == 43 and .success == false and .model == "claude-opus-5-5"
  and .cost_kind == "estimated" and .cost_usd == null and ((.estimated_cost_usd-0.00091)|fabs)<1e-10
  and .usage_observation_status == "transcript" and (.usage_error | test("NATIVE_MODEL_MISMATCH"))
  and (.usage_breakdown | .api_requests == 2 and .unknown_components == 1
    and .main_pricing_complete == false and .main_priced_model == null and .reasons.CACHE_TTL_SPLIT_MISSING == 1
    and ((.main_estimated_cost_usd-0.00091)|fabs)<1e-10
    and any(.by_model[]; .model == "claude-opus-5-5" and .main_requests == 1 and .estimated_cost_usd == null)
    and any(.by_model[]; .model == "claude-sonnet-5-5" and .main_requests == 1 and ((.estimated_cost_usd-0.00091)|fabs)<1e-10))' .agent-work/usage.jsonl >/dev/null \
  || fail "U3: 모델 불일치 거부 행이 요청별 확인 금액과 미확인을 보존하지 않음: $(cat .agent-work/usage.jsonl)"
# 출처가 결속된 거부 실행은 사용량이 합계에 들어가고 보고서에서 rejected(거부 코드 목록)로 분류된다 — 수용·출처 미결속으로 세지 않는다
u3_cls="$(u3_acceptance)"
[ "$u3_cls" = '{"accepted":0,"consumed_not_accepted":0,"no_accept_path":0,"rejected":1,"rejected_codes":["NATIVE_MODEL_MISMATCH"],"request_missing":0,"rejected_unbound_requests":{"requests":0,"codes":[]}}' ] \
  || fail "U3: 출처 결속 거부 행이 rejected 로 분류되지 않음: $u3_cls"
# (3) 출처 결속 실패(프롬프트 해시) → 행 없음
reset_native
role_ro VALIDATOR "validator-design-06-a" "design-validator-round-06" "$TMP/u3.json"; [ "$RC" = 42 ] || fail "U3: 요청 발행 실패"
SIM_TAMPER=1 SIM_HANDBACK=1 sim_agent "$PASS_JSON" || fail "U3: dispatch 실패"
role_ro VALIDATOR "validator-design-06-b" "design-validator-round-06" "$TMP/u3.json"
[ "$RC" = 43 ] && grep -q NATIVE_PROMPT_HASH_MISMATCH "$TMP/last.log" && [ ! -s .agent-work/usage.jsonl ] || fail "U3: 출처 결속 실패인데 usage 행이 남음 (rc $RC): $(cat .agent-work/usage.jsonl 2>/dev/null)"
# 출처 결속 실패 요청은 합계에 없고 건수·코드만 rejected_unbound_requests 로 드러난다
u3_cls="$(u3_acceptance)"
[ "$u3_cls" = '{"accepted":0,"consumed_not_accepted":0,"no_accept_path":0,"rejected":0,"rejected_codes":[],"request_missing":0,"rejected_unbound_requests":{"requests":1,"codes":["NATIVE_PROMPT_HASH_MISMATCH"]}}' ] \
  || fail "U3: 출처 결속 실패 요청이 rejected_unbound_requests 로 드러나지 않음: $u3_cls"
# (4) usage append 뒤 소비 기록 전 중단(요청·pending 을 소비 전 상태로 되돌려 흉내) → 재실행은 같은 invocation_id 행을 다시 쓰지 않음
reset_native
role_ro VALIDATOR "validator-design-07-a" "design-validator-round-07" "$TMP/u3.json"; [ "$RC" = 42 ] || fail "U3: 요청 발행 실패"
u3_id="$(req_get '.request_id')"
SIM_HANDBACK=1 sim_agent "$PASS_JSON" || fail "U3: dispatch 실패"
cp "$ND/pending.json" "$TMP/u3.pending"; cp "$ND/requests/$u3_id.json" "$TMP/u3.request"
role_ro VALIDATOR "validator-design-07-b" "design-validator-round-07" "$TMP/u3.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U3: 정상 결과가 수용되지 않음 (rc $RC)"; }
cp "$TMP/u3.pending" "$ND/pending.json"; cp "$TMP/u3.request" "$ND/requests/$u3_id.json"
role_ro VALIDATOR "validator-design-07-b" "design-validator-round-07" "$TMP/u3.json"; [ "$RC" = 0 ] || { cat "$TMP/last.log"; fail "U3: 소비 전 중단 뒤 재실행이 수용되지 않음 (rc $RC)"; }
[ "$(u3_rows "$u3_id")" = 1 ] || fail "U3: 소비 전 중단 뒤 재실행이 같은 invocation_id 행을 다시 씀: $(cat .agent-work/usage.jsonl)"
# 쓰기 측 검사를 지나 같은 invocation_id 행이 더 남아도(관측이 덜 완전한 사본) 집계는 한 번만 센다
jq -c 'select(.invocation_id == "'"$u3_id"'") | .usage_observation_status = "partial"' .agent-work/usage.jsonl > "$TMP/u3.dup" && cat "$TMP/u3.dup" >> .agent-work/usage.jsonl
[ "$( ( source "$LOADER"; usage_summary ) | jq -r '[.invocations, .duplicate_usage_rows, .usage_unobserved_invocations, .num_turns_by_backend.claude_native.invocations] | @csv')" = '1,1,0,1' ] \
  || fail "U3: 같은 invocation_id 행이 한 번만 집계되지 않음: $( ( source "$LOADER"; usage_summary ) )"
# 이 요청은 검증자(수용 단계 없음)의 소비된 요청이다
u3_cls="$(u3_acceptance)"
[ "$(printf '%s' "$u3_cls" | jq -r '[.no_accept_path, .accepted, .rejected] | @csv')" = '1,0,0' ] || fail "U3: 검증자 행이 no_accept_path 로 분류되지 않음: $u3_cls"
reset_native
pass "U3. 출처 결속 뒤 거부(입력 지문·관측 모델 둘)는 REJECTED 표시 전 행 1개(exit 43·success false, 모델 둘이면 확인된 요청 비용과 미확인 수를 따로 보존), 재보고는 행 없음, 출처 결속 실패는 행 없음, 소비 전 중단 뒤 재실행은 같은 행을 다시 쓰지 않음, 같은 invocation_id 는 한 번만 집계, 보고서 분류 rejected·rejected_unbound_requests·no_accept_path"

# ================= R23 피처 worktree 와 원본 저장소가 다름 — 원본 변경은 경고·기록만 한다(불수용 아님) =================
# 2026-11-30 사용자 결정: CLI 호출 시절처럼 다른 피처의 finalize·사용자 편집·커밋으로 정상 결과를 버리지 않는다(종전 NATIVE_WORKTREE_CONFUSION 불수용을 대체).
# 원본 변경은 [WARN] NATIVE_ORIGIN_CHANGED + native-agent/origin-changes.jsonl 로 드러내고, 원본은 되돌리지 않는다.
mkdir -p "$TMP/origin" && ( cd "$TMP/origin" && git init -q && echo o > o.txt && git add -A && git -c user.email=s@t -c user.name=s commit -qm o ) || fail "R23: 원본 저장소 준비 실패"
export FEATURE_ORIGIN_ROOT="$TMP/origin"
OCH="$ND/origin-changes.jsonl"
r23_issue() { # key-suffix → 요청 발행(42)
  role_ro VALIDATOR "validator-design-01-$1" "design-validator-round-01" "$TMP/v7.json"; [ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "R23($1): 요청 발행 실패 (rc $RC)"; }
}
r23_accept() { # key-suffix → 수용(0) + 결과 파일
  role_ro VALIDATOR "validator-design-01-$1" "design-validator-round-01" "$TMP/v7.json"
  [ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/v7.json" 2>/dev/null)" = PASS ] || { cat "$TMP/last.log"; fail "R23($1): 원본 저장소 상태와 무관하게 결과가 수용돼야 한다 (rc $RC)"; }
  ! grep -q NATIVE_WORKTREE_CONFUSION "$TMP/last.log" || fail "R23($1): 더는 내지 않는 NATIVE_WORKTREE_CONFUSION 이 나왔다"
}
# R23a: 원본이 그대로면 경고도 기록도 없다(요청에는 원본 스냅샷이 남는다)
rm -f "$TMP/v7.json"; r23_issue a
[ "$(req_get '.worktree_root')" = "$(pwd -P)" -o "$(req_get '.worktree_root')" = "$(pwd)" ] && [ -f "$TMP/origin/.claude/agents/feature-validator.md" ] || fail "R23: worktree_root·agent 정의 위치가 틀림"
grep -q "worktree_root $(req_get '.worktree_root')" "$(req_get '.prompt_path')" || fail "R23: payload 가 worktree_root 를 전달하지 않음"
[ "$(req_get '.origin_snapshot.tree | type')" = string ] && [ "$(req_get '.origin_snapshot.head')" = "$(git -C "$TMP/origin" rev-parse HEAD)" ] && [ "$(req_get 'has("origin_state")')" = false ] \
  || fail "R23a: 요청에 원본 스냅샷(head·tree)이 없음: $(req_get '.origin_snapshot|tostring')"
sim_agent "$PASS_JSON" || fail "R23a: dispatch 실패"
r23_accept b
! grep -q NATIVE_ORIGIN_CHANGED "$TMP/last.log" && [ ! -e "$OCH" ] || { cat "$TMP/last.log"; fail "R23a: 원본이 그대로인데 경고·기록이 생김"; }
reset_native
# R23b: Agent(또는 다른 변경)가 원본 파일을 고침 → 수용, 경고에 경로, 기록 1행(comparable), 원본은 되돌리지 않음
rm -f "$TMP/v7.json"; r23_issue a
SIM_SIDE="echo wrong >> $TMP/origin/o.txt" sim_agent "$PASS_JSON" || fail "R23b: dispatch 실패"
r23_accept b
grep -q 'NATIVE_ORIGIN_CHANGED(accept)' "$TMP/last.log" && grep -q 'M o.txt' "$TMP/last.log" || { cat "$TMP/last.log"; fail "R23b: 원본 변경 경고(경로 포함)가 없음"; }
[ "$(grep -c . "$OCH")" = 1 ] && jq -e '.kind=="NATIVE_ORIGIN_CHANGED" and .stage=="accept" and .comparable==true and .paths_total==1 and .paths==[{"status":"M","path":"o.txt"}] and .head_before==.head_after and .tree_before!=.tree_after' "$OCH" >/dev/null \
  || fail "R23b: 원본 변경 기록 불일치: $(cat "$OCH" 2>/dev/null)"
grep -q '^wrong$' "$TMP/origin/o.txt" || fail "R23b: 원본 변경이 되돌려졌다(자동 원복 금지)"
reset_native
# R23c: 원본 HEAD 만 움직임(다른 피처의 finalize 뒤 커밋 등, 작업 상태 내용은 같음) → 수용, 경고에 HEAD 변화·경로 0개
rm -f "$TMP/v7.json"; r23_issue a
SIM_SIDE="git -C $TMP/origin -c user.email=s@t -c user.name=s commit -q --allow-empty -m moved" sim_agent "$PASS_JSON" || fail "R23c: dispatch 실패"
r23_accept b
grep -q 'NATIVE_ORIGIN_CHANGED(accept)' "$TMP/last.log" && grep -q '경로 0개' "$TMP/last.log" || { cat "$TMP/last.log"; fail "R23c: HEAD 변화 경고가 없음"; }
jq -e '.comparable==true and .head_before!=.head_after and .paths_total==0 and .tree_before==.tree_after' "$OCH" >/dev/null || fail "R23c: HEAD 변화 기록 불일치: $(cat "$OCH" 2>/dev/null)"
reset_native
# R23d: 수용 때 원본 스냅샷을 만들 수 없음(읽을 수 없는 파일) → 막지 않고 '비교할 수 없다' 경고·comparable:false 기록
rm -f "$TMP/v7.json"; r23_issue a
SIM_SIDE="echo s > $TMP/origin/secret.txt && chmod 000 $TMP/origin/secret.txt" sim_agent "$PASS_JSON" || fail "R23d: dispatch 실패"
r23_accept b
grep -q '비교할 수 없다' "$TMP/last.log" && jq -e '.comparable==false and (.reason|type=="string") and .paths==[]' "$OCH" >/dev/null \
  || { cat "$TMP/last.log"; fail "R23d: 스냅샷 실패가 비교 불가 경고·기록으로 남지 않음: $(cat "$OCH" 2>/dev/null)"; }
chmod 644 "$TMP/origin/secret.txt"; rm -f "$TMP/origin/secret.txt"
reset_native
# R23f: 요청 발행 때 원본 스냅샷을 만들 수 없음 → 요청은 발행(경고, origin_snapshot.unavailable), 수용은 막지 않고 비교 불가로 기록
rm -f "$TMP/v7.json"; echo s > "$TMP/origin/secret.txt" && chmod 000 "$TMP/origin/secret.txt"
r23_issue a
grep -q '스냅샷을 만들지 못했다' "$TMP/last.log" && [ "$(req_get '.origin_snapshot.unavailable | type')" = string ] || { cat "$TMP/last.log"; fail "R23f: 발행 때 스냅샷 실패가 경고·요청 기록으로 남지 않음: $(req_get '.origin_snapshot|tostring')"; }
chmod 644 "$TMP/origin/secret.txt"; rm -f "$TMP/origin/secret.txt"
sim_agent "$PASS_JSON" || fail "R23f: dispatch 실패"
r23_accept b
grep -q '비교할 수 없다' "$TMP/last.log" && jq -e '.comparable==false and (.reason | test("요청 발행 때"))' "$OCH" >/dev/null \
  || { cat "$TMP/last.log"; fail "R23f: 발행 때 스냅샷이 없는 요청의 수용이 비교 불가로 기록되지 않음: $(cat "$OCH" 2>/dev/null)"; }
reset_native
# R23e: 거부가 확인된 dispatch 의 redispatch 는 원본이 바뀌어도 진행(경고), 기준은 요청 발행 시점 그대로라 수용 때 같은 변경을 다시 경고한다
rm -f "$TMP/v7.json"; r23_issue a; ide="$(req_get '.request_id')"
sim_pre; tue="$SIM_TU"; sim_main_result "$tue" permission-rule "$DENY_TEXT"
role_ro VALIDATOR "validator-design-01-c" "design-validator-round-01" "$TMP/v7.json"; [ "$RC" = 43 ] && grep -q NATIVE_DISPATCH_DENIED "$TMP/last.log" || { cat "$TMP/last.log"; fail "R23e: 거부 확인(43)이 아님 (rc $RC)"; }
echo moved >> "$TMP/origin/o.txt"
( bash "$BR" redispatch "$ide" ) > "$TMP/last.log" 2>&1 || { cat "$TMP/last.log"; fail "R23e: 원본이 바뀌었다고 redispatch 가 거부됨"; }
grep -q 'NATIVE_ORIGIN_CHANGED(redispatch)' "$TMP/last.log" && [ "$(req_get '.state')" = PREPARED ] || { cat "$TMP/last.log"; fail "R23e: redispatch 경고가 없거나 PREPARED 로 돌아가지 않음"; }
role_ro VALIDATOR "validator-design-01-d" "design-validator-round-01" "$TMP/v7.json"; [ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "R23e: redispatch 뒤 재제시 실패 (rc $RC)"; }
sim_agent "$PASS_JSON" || fail "R23e: 재시도 dispatch 실패"
r23_accept e
grep -q 'NATIVE_ORIGIN_CHANGED(accept)' "$TMP/last.log" && [ "$(grep -c . "$OCH")" = 2 ] && [ "$(jq -sr 'map(.stage) | join(",")' "$OCH")" = "redispatch,accept" ] \
  && jq -se 'all(.[]; .paths==[{"status":"M","path":"o.txt"}] and .request_id=="'"$ide"'")' "$OCH" >/dev/null \
  || { cat "$TMP/last.log"; fail "R23e: redispatch·수용 경고 기록 불일치: $(cat "$OCH" 2>/dev/null)"; }
unset FEATURE_ORIGIN_ROOT; reset_native
pass "R23. 원본 저장소 변경은 불수용이 아니라 경고·기록(경로·HEAD 변화, 수용·발행 때 비교 불가 포함), 원본 불변 시 무경고, redispatch 도 막지 않고 기준은 발행 시점"

# ================= R14 R24 합의 루프 종단: 검증자(native) BLOCK → 디자이너(native) → 검증자 PASS =================
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
# 합의 대상은 계약 정본이다 — 공용 fixture 초안을 러너의 수용 함수로 정본으로 만든다(루프 단독 실행)
source "$PROJECT_SRC/tests/contract-fixture.sh"
contract_fixture_design "$TMP/repo" smoke-native && contract_fixture_accept "$TMP/repo" smoke-native || fail "종단: 계약 정본 준비 실패"
export CONTRACT_FEATURE_ID=smoke-native
CAND_EDIT="sed -i.bak 's/\\(statement: Unit 01-core.*\\)\$/\\1 Revised./' .agent-work/reviews/designer-candidate-design-round-01.toon; rm -f .agent-work/reviews/designer-candidate-design-round-01.toon.bak; printf '{\"issue_id\":\"B-01\",\"disposition\":\"ACCEPT\",\"reason\":\"fixed\"}\\n' > .agent-work/reviews/designer-dispositions-design-round-01.jsonl"
loop() { RC=0; FEATURE_LIVE_TEE=1 bash "$LOOP" design > "$TMP/loop.log" 2>&1 || RC=$?; }
loop; [ "$RC" = 42 ] && [ "$(req_get '.role')" = VALIDATOR ] || { cat "$TMP/loop.log"; fail "R24: 합의 루프가 검증자 요청에서 exit 42 로 나오지 않음 (rc $RC)"; }
loop; [ "$RC" = 42 ] && [ "$(req_count)" = 1 ] || fail "R24: 결과 없는 재실행이 새 요청을 만들거나 다른 코드로 끝남 (rc $RC)"
sim_agent "$BLOCK_JSON" || fail "종단: 검증자 dispatch 실패"
loop; [ "$RC" = 42 ] && [ "$(req_get '.role')" = DESIGNER ] && [ "$(req_get '.mode')" = edit ] || { cat "$TMP/loop.log"; fail "종단: BLOCK 뒤 디자이너 요청이 발행되지 않음 (rc $RC)"; }
[ "$(req_get '.pre_state.designer_tree_before')" = "$(req_get '.pre_tree')" ] || fail "종단: 디자이너 호출 전 상태가 요청에 저장되지 않음"
SIM_SIDE="$CAND_EDIT" sim_agent "candidate 를 수정했다." || fail "종단: 디자이너 dispatch 실패"
loop; [ "$RC" = 42 ] && [ "$(req_get '.role')" = VALIDATOR ] && grep -q 'round 1\] B-01 ACCEPT' "$TMP/loop.log" && grep -q 'Revised\.' .agent-work/feature-contract.json \
  || { cat "$TMP/loop.log"; fail "종단: 디자이너 candidate 수용 뒤 Round 2 검증자 요청이 아님 (rc $RC)"; }
grep -q '문서 변경 흔적 감지' "$TMP/loop.log" && fail "종단: native 재실행 pass 가 '호출 중 죽음'으로 오판돼 scope 가드를 건너뜀"
sim_agent "$PASS_JSON" || fail "종단: Round 2 검증자 dispatch 실패"
loop; [ "$RC" = 0 ] && [ "$(jq -r '.status' .agent-work/state.json)" = PASS ] || { cat "$TMP/loop.log"; fail "종단: Round 2 PASS 로 합의가 끝나지 않음 (rc $RC)"; }
[ "$(wc -l < .agent-work/usage.jsonl | tr -d ' ')" = 3 ] && [ ! -s "$CLI_LOG" ] || fail "R01: 합의 3회 호출 중 claude -p/codex CLI 가 불렸거나 usage 행 수가 다름: $(cat "$CLI_LOG")"
[ -f .agent-work/.session-designer-design.native.json ] || fail "종단: 디자이너 stage 세션이 native 원장으로 확정되지 않음"
pass "R24·R01. 합의 루프가 native 요청을 exit 42 로 올리고, 재실행으로 BLOCK→디자이너→PASS 까지 claude -p 0회로 진행"
# R24b: native 디자이너 candidate 의 프로젝트 계약 preflight 실행 오류 — 러너(feature-run.sh) 경유. stage IMPL 계약에서만 preflight 가 돈다
mkdir -p "$TMP/r24b"; cp "$CFG" "$TMP/r24b/config.sh"; for f in feature-contract.json contract-state.json decisions.jsonl; do cp ".agent-work/$f" "$TMP/r24b/$f"; done
contract_fixture_impl "$TMP/repo" smoke-native "01-core:src/u01.txt:tests/a.sh" && contract_fixture_accept "$TMP/repo" smoke-native 1 || fail "R24b: IMPL 정본 준비 실패"
mv .agent-work/consensus-design.json .agent-work/reviews "$ND" "$TMP/r24b/"; mkdir -p .agent-work/reviews; printf '{"feature":"smoke-native"}\n' > .agent-work/feature.json
printf '#!/usr/bin/env bash\necho run >> "%s"\n[ ! -f "%s" ] || { echo "probe crashed"; exit 2; }\nprintf %s > "$CONTRACT_PREFLIGHT_RESULT"\n' "$TMP/r24b/calls" "$TMP/r24b/broken" "'{\"version\":1,\"items\":[]}'" > "$TMP/bin/preflight"; chmod +x "$TMP/bin/preflight"
setcfg "s|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=\"$TMP/bin/preflight\"|"; : > "$TMP/r24b/broken"; : > "$TMP/r24b/calls"
runner() { RC=0; FEATURE_NATIVE_CONTINUATION=manual bash .claude/skills/feature/scripts/feature-run.sh > "$TMP/loop.log" 2>&1 || RC=$?; }
designer_requests() { jq -s '[.[] | select(.role == "DESIGNER")] | length' "$ND/requests"/*.json; }
runner; [ "$RC" = 42 ] && [ "$(req_get '.role')" = VALIDATOR ] || { cat "$TMP/loop.log"; fail "R24b: 검증자 요청이 아님 (rc $RC)"; }
sim_agent "$BLOCK_JSON" || fail "R24b: 검증자 dispatch 실패"
runner; [ "$RC" = 42 ] && [ "$(req_get '.role')" = DESIGNER ] || { cat "$TMP/loop.log"; fail "R24b: 디자이너 요청이 아님 (rc $RC)"; }
SIM_SIDE="$CAND_EDIT" sim_agent "candidate 를 수정했다." || fail "R24b: 디자이너 dispatch 실패"
canon_before="$(shasum -a 256 < .agent-work/feature-contract.json)"; journal_before="$(shasum -a 256 < .agent-work/decisions.jsonl)"
for n in 1 2; do   # 결과를 소비한 실행과, 고치지 않은 재실행
  runner; [ "$RC" = 2 ] && [ "$(jq -r '.status + " " + .reason' .agent-work/run-state.json)" = 'NEED_USER CONTRACT_PREFLIGHT_ERROR' ] && jq -r .detail .agent-work/run-state.json | grep -q UNEXPECTED_EXIT \
    || { cat "$TMP/loop.log"; fail "R24b: NEED_USER CONTRACT_PREFLIGHT_ERROR 가 아님 (실행 $n, rc $RC)"; }
  [ "$(designer_requests)" = 1 ] && [ "$(req_count)" = 2 ] && [ "$(grep -c . "$TMP/r24b/calls")" = "$n" ] && [ "$(shasum -a 256 < .agent-work/feature-contract.json)" = "$canon_before" ] && [ "$(shasum -a 256 < .agent-work/decisions.jsonl)" = "$journal_before" ] \
    || fail "R24b: 정본·원장이 바뀌었거나 새 요청이 생김 (실행 $n, 요청 $(req_count))"
done
mv "$TMP/r24b/broken" "$TMP/r24b/fixed"
runner; [ "$RC" = 42 ] && [ "$(req_get '.role')" = VALIDATOR ] && [ "$(designer_requests)" = 1 ] && [ "$(req_count)" = 3 ] && grep -q 'Revised\.' .agent-work/feature-contract.json && [ ! -s "$CLI_LOG" ] \
  || { cat "$TMP/loop.log"; fail "R24b: 고친 뒤 저장한 candidate 가 새 디자이너 요청 없이 수용되지 않음 (rc $RC)"; }
pass "R24b. native 디자이너 candidate 의 preflight 실행 오류 → 러너 NEED_USER CONTRACT_PREFLIGHT_ERROR(정본·원장 불변, 새 요청 없음), 고친 뒤 새 디자이너 요청 0회로 수용하고 Round 2 검증자로"
cp "$TMP/r24b/config.sh" "$CFG"; for f in feature-contract.json contract-state.json decisions.jsonl; do cp "$TMP/r24b/$f" ".agent-work/$f"; done
mv .agent-work/feature.json .agent-work/run-state.json .agent-work/last-result.json "$TMP/r24b/"
# R14: 디자이너가 합의 문서 밖 source 를 바꿈
rm -rf .agent-work/consensus-design.json .agent-work/reviews "$ND"; mkdir -p .agent-work/reviews
loop; [ "$RC" = 42 ] || fail "R14: 검증자 요청 실패"; sim_agent "$BLOCK_JSON" || fail "R14: dispatch 실패"
loop; [ "$RC" = 42 ] && [ "$(req_get '.role')" = DESIGNER ] || { cat "$TMP/loop.log"; fail "R14: 디자이너 요청 실패 (rc $RC)"; }
SIM_SIDE="$CAND_EDIT; echo hacked >> src/u01.txt" sim_agent "수정했다." || fail "R14: dispatch 실패"
loop; [ "$RC" = 2 ] && grep -q DESIGNER_SCOPE_VIOLATION "$TMP/loop.log" && [ "$(jq -r '.status' .agent-work/state.json)" = DESIGNER_SCOPE_VIOLATION ] \
  || { cat "$TMP/loop.log"; fail "R14: 디자이너의 source 변경이 DESIGNER_SCOPE_VIOLATION 으로 멈추지 않음 (rc $RC)"; }
grep -q hacked src/u01.txt || fail "R14: 변경이 자동 원복됨"
pass "R14. native 디자이너가 합의 문서 밖 source 를 바꾸면 DESIGNER_SCOPE_VIOLATION 유지(자동 원복 없음)"

# ================= C13 실제 부분 관측 행(U1 이 남긴 usage 행)의 비용 예산 합계 — 나머지 C13 은 tests/smoke-native-cost-budget.sh =================
cd "$TMP/repo" || fail "C13: repo 로 이동 실패"
# 추정 금액이 일부 있는 호출은 알려진 지출과 미확인 한 건을 동시에 보존한다.
reset_native; rm -f .agent-work/cost-budget-stop.json
cp "$TMP/advisor-partial-row.jsonl" .agent-work/usage.jsonl
cat "$TMP/advisor-partial-row.jsonl" >> .agent-work/usage.jsonl
for role in "" VALIDATOR; do
  cb_spend "$role" | jq -e '((.child-0.001036)|fabs)<1e-12 and .unknown_rows==1' >/dev/null ||
    fail "C13: 부분 관측 금액 또는 호출 단위 미확인 수가 피처/역할 합계에서 달라짐 (${role:-feature})"
done
CB_RMAX="VALIDATOR=0.001" cb_ro VALIDATOR "validator-advisor-budget-1" "design-validator-round-47" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_EXCEEDED ] &&
  [ ! -e "$ND/pending.json" ] || fail "C13: 부분 관측의 알려진 지출만으로 역할 상한을 넘겼는데 실행을 막지 않음"
CB_RMAX="VALIDATOR=1" CB_POLICY=stop cb_ro VALIDATOR "validator-advisor-budget-2" "design-validator-round-48" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_UNOBSERVED ] &&
  [ ! -e "$ND/pending.json" ] || fail "C13: 일부 금액을 안다는 이유로 stop 정책을 무시함"
pass "C13: 실제 부분 관측 원장 행이 알려진 비용과 미확인 호출 한 건을 함께 유지; 초과·stop 정책 검증"

# ================= H1 SubagentHandback 형식 검사(PreToolUse) =================
hb_pre() { # agent_type message-json-string
  jq -nc --arg t "$1" --arg m "$2" '{hook_event_name:"PreToolUse", tool_name:"SubagentHandback", agent_id:"agenth1", agent_type:$t, session_id:"sess-main", tool_input:{message:$m}}' \
    | FEATURE_NATIVE_HOOK_TRACE_DIR="$TMP/h1-trace" bash "$HOOK"
}
hb_denied() { printf '%s' "$1" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; }
H1_OK='{"status":"DONE","remove":[]}'
[ -z "$(hb_pre feature-worker "$H1_OK")" ] || fail "H1: 올바른 JSON 객체 보고를 막음"
[ -z "$(hb_pre feature-worker "  $H1_OK"$'\n')" ] || fail "H1: 앞뒤 공백만 있는 보고를 막음"
hb_denied "$(hb_pre feature-worker "$H1_OK\"}")" || fail "H1: 닫는 따옴표·중괄호 꼬리가 붙은 보고를 통과시킴"
hb_denied "$(hb_pre feature-reviewer "$H1_OK $H1_OK")" || fail "H1: JSON 객체 두 개를 통과시킴"
hb_denied "$(hb_pre feature-validator "결과: $H1_OK")" || fail "H1: 앞 텍스트가 붙은 보고를 통과시킴"
hb_denied "$(hb_pre feature-worker '[1]')" || fail "H1: 객체가 아닌 JSON 을 통과시킴"
[ -z "$(hb_pre feature-fixer '수정 완료')" ] && [ -z "$(hb_pre feature-designer '수정 완료')" ] || fail "H1: 자유 형식 보고 역할(fixer·designer)을 막음"
[ -z "$(hb_pre general-purpose 'plain text')" ] || fail "H1: feature 외 Agent 를 막음"
[ "$(jq -s '[.[] | select(.reason == "HANDBACK_NOT_JSON_OBJECT")] | length' "$TMP/h1-trace/hook-trace.jsonl")" = 4 ] || fail "H1: 거부 흔적(hook-trace)이 거부 수와 다름"
pass "H1. 판정 역할의 SubagentHandback 은 JSON 객체 하나만 통과, 깨진 보고는 인계 시점 거부·흔적 기록, 다른 역할·Agent 는 무영향"

# ================= 러너 연결(정적) =================
RUN=".claude/skills/feature/scripts/feature-run.sh"
[ "$(grep -c 'native_propagate_rc "\$rc"' "${RUN%/*}/run-stages.sh")" = 3 ] && grep -q "0|2|3|42) ;;" "${RUN%/*}/run-control.sh" || fail "R24: feature-run 이 하위 루프의 42/43 을 세 stage 모두에서 올리지 않음"
advisor_usage_cases
advisor_identity_and_speed_case
advisor_bound_report_cases
echo "[SMOKE OK] native bridge — 워커 호출 지점은 tests/smoke-native-worker.sh"
