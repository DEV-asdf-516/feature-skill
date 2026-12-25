#!/usr/bin/env bash
# =============================================================
# 스모크: native 호출의 뒤늦은 요청 재관측(scripts/lib/usage-collect.sh · native-usage.jq · SubagentStop 훅). 모델 호출 0회 — 실제 훅과 실제 feature-run.sh 의 중단, 합성 전사.
# 파일 경로: tests/smoke-native-reobserve.sh
# 사용법: bash tests/smoke-native-reobserve.sh
#
#   N0(TST-006). 훅의 캡처는 범위·사용량 정의를 공용 모듈로 옮기기 전과 같다
#   N1(TST-005). 37건 캡처 뒤 늘어난 38번째 요청이 다음 중단에서 한 번만 반영된다
#   N2(TST-006). 재사용한 Agent 의 두 인계는 각자의 범위만 갖고, 뒤 인계가 시작된 범위는 확정돼 다시 읽지 않는다
#   N3(TST-006). 교체·감소·기준 없음·삭제·쓰는 중인 마지막 줄은 확인액을 바꾸지 않고 사유를 남긴다. 캡처·보고·요청 파일은 그대로다
# =============================================================
set -u
export TZ=UTC
unset CLAUDE_CODE_SESSION_ID CLAUDE_PID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC FEATURE_PROJECT_ROOT CONTRACT_FEATURE_ID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
export CLAUDE_CONFIG_DIR="$TMP/claude" CLAUDE_PROJECT_DIR="$TMP/claude-project-dir" FEATURE_NATIVE_REPORT_WAIT_TRIES=1
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p" "$TMP/bin" "$TMP/tr"
for b in claude codex; do printf '%s\n' '#!/usr/bin/env bash' "echo $b >> \"$TMP/model-calls.log\"" 'exit 1' > "$TMP/bin/$b"; chmod +x "$TMP/bin/$b"; done

REPO="$TMP/repo"; SKILL="$REPO/.claude/skills/feature"
mkdir -p "$REPO/.claude/hooks" "$REPO/.claude/skills" "$REPO/src"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$SKILL" && config_fixture_reset "$SKILL/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$REPO/.claude/hooks/" && echo "core rules" > "$REPO/.claude/hooks/core_rules.md" || fail "훅 복사 실패"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$SKILL/config.sh" \
  && rm -f "$SKILL/config.sh.bak"
printf '.claude/\n.agent-work/\n' > "$REPO/.gitignore"; echo base > "$REPO/src/x.txt"
(cd "$REPO" && git init -q -b main && git add -A && git -c user.email=s@t -c user.name=s commit -qm base) || fail "저장소 초기화 실패"

stop() { # 문서가 없는 피처의 일반 중단(NEED_DOCS)
  local rc=0
  (cd "$REPO" && bash .claude/skills/feature/scripts/feature-run.sh --feature fa) > "$TMP/run.log" 2>&1 < /dev/null || rc=$?
  [ "$rc" = 3 ] || { tail -20 "$TMP/run.log" >&2; fail "중단이 NEED_DOCS(3)가 아님: rc $rc"; }
}
stop
WT="$REPO-feature-fa"; WD="$WT/.agent-work"; ND="$WD/native-agent"
[ -d "$WD" ] || fail "피처 worktree 가 없음"
mkdir -p "$ND/requests" "$ND/consumed"

# ---------- 인계 하나 = 요청 파일 + 전사 레코드 + SubagentStop 훅 + usage 행 ----------
tr_of() { printf '%s' "$TMP/tr/agent-$1.jsonl"; }
handoff() { # request-id agent [resume]
  jq -n --arg p "$ND/requests/$1.json" --arg id "$1" --arg a "$2" --arg intent "${3:-NEW}" '{version:1, backend:"claude_native", request_id:$id, request_path:$p, role:"WORKER", label:("label-" + $id), state:"DISPATCHED",
    session_intent:$intent, agent_definition:"feature-worker", owner_session_id:"sess-main", dispatch_sha256:"x", dispatched_agent_id:$a} + (if $intent == "RESUME" then {resume_agent_id:$a} else {} end)' > "$ND/requests/$1.json"
  jq -n --arg p "$ND/requests/$1.json" --arg id "$1" '{version:1, request_id:$id, request_path:$p, role:"WORKER"}' > "$ND/pending.json"
  jq -nc --arg r "$ND/requests/$1.json" --arg a "$2" --argjson resumed "$([ "${3:-NEW}" = RESUME ] && echo true || echo false)" '("FEATURE-NATIVE-REQUEST " + $r + "\nSECRET-PROMPT") as $p
    | {type:"user", agentId:$a, sessionId:"sess-main", message:{role:"user", content:(if $resumed then "The coordinator sent a message while you were working:\n" + $p + "\n\nAddress this before completing your current task." else $p end)}}
    + (if $resumed then {isMeta:true} else {} end)' >> "$(tr_of "$2")"
}
U_SMALL='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":20,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard"}'
U_LATE='{"input_tokens":4,"cache_read_input_tokens":338118,"cache_creation_input_tokens":2430,"output_tokens":67,"cache_creation":{"ephemeral_5m_input_tokens":2430,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard"}'
turn() { # agent message-id [usage]
  jq -nc --arg a "$1" --arg id "$2" --argjson u "${3:-$U_SMALL}" '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:"claude-opus-5-6", effort:"medium",
    message:{id:$id, model:"claude-opus-5-6", stop_reason:"end_turn", usage:$u, content:[{type:"text", text:"SECRET-REPORT"}]}}'
}
subagent_stop() { # agent — 캡처한 뒤 러너의 소비처럼 pending 포인터를 옮긴다
  jq -n --arg a "$1" --arg tp "$(tr_of "$1")" '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:"feature-worker", agent_transcript_path:$tp, stop_hook_active:false}' | "$REPO/.claude/hooks/feature_native_agent.sh"
  mv "$ND/pending.json" "$ND/consumed/$1.$(date +%s).pending.json"
}
accept() { # request-id — 러너의 usage 기록 함수로 행을 남기고 요청을 소비 상태로 둔다
  [ -f "$ND/results/$1.capture.json" ] || fail "$1: 훅이 캡처하지 않음: $(tail -1 "$ND/hook-trace.jsonl" 2>/dev/null)"
  ( cd "$WT" && WORK_DIR=.agent-work && source "$SKILL/scripts/lib/telemetry.sh" && source "$SKILL/scripts/native-agent-bridge.sh"
    native_capture_file() { printf '%s' "$ND/results/$ID.capture.json"; }
    native_request_field() { [ "$1" != .request_id ] || printf '%s' "$ID"; }
    ID="$1" NATIVE_USAGE_UNIT_ID=01-a NATIVE_USAGE_WORKER_GENERATION=1 USAGE_ROW_EXTRA_JSON='{"delivery":{"keep":"me"}}'
    native_log_usage WORKER claude-opus-5-6 "label-$1" "$1" 0 '' ) || fail "$1: usage 행 기록 실패"
  jq '.state = "CONSUMED"' "$ND/requests/$1.json" > "$TMP/req.json" && cp "$TMP/req.json" "$ND/requests/$1.json"
}
row() { ( source "$SKILL/scripts/lib/telemetry.sh"; jq -sc --arg id "$1" "$USAGE_JQ_DEFS"' usage_dedup | map(select(.invocation_id == $id)) | .[0]' "$WD/usage.jsonl" ); }
rows() { grep -c . "$WD/usage.jsonl"; }
child() { jq '.combined_cost_usd_estimate' "$WD/usage-summary.json"; }
seen() { jq -sc --arg id "$1" 'map(select(.request_id == $id)) | last | [.outcome, .reason, .settled]' "$ND/usage-reobservations.jsonl"; }
reads() { jq -s --arg id "$1" 'map(select(.request_id == $id)) | length' "$ND/usage-reobservations.jsonl"; }
issue() { jq -c --arg id "$1" '[.native.issues[] | select(.invocation_id == $id) | [.outcome, .reason]]' "$WD/usage-collection.json"; }
raised() { jq -en --argjson a "$1" --argjson b "$2" --argjson d "$3" '($b - $a - $d | fabs) < 1e-9' >/dev/null; }
evidence() { (cd "$ND" && find requests results -type f | LC_ALL=C sort | xargs shasum -a 256); }

# ===== N0 =====
handoff native-n0 agent0
{
  jq -nc '{type:"user", agentId:"agent0", isMeta:true, message:{role:"user", content:"<meta reminder>"}}'
  turn agent0 a1 '{"input_tokens":1,"output_tokens":1}'
  turn agent0 a1
  turn other-agent zz "$U_LATE" | jq -c '.agentId = "other-agent"'
  turn agent0 a2 "$(jq -c '. + {iterations:[(. + {type:"message"}), {type:"advisor_message", model:"claude-fable-5-2", input_tokens:5, output_tokens:6, cache_read_input_tokens:0, cache_creation_input_tokens:0}]}' <<< "$U_LATE")"
  jq -nc '{type:"system", subtype:"compact_boundary", agentId:"agent0", compactMetadata:{preTokens:1234}}'
  turn agent0 a3 '{"input_tokens":3,"output_tokens":4,"speed":"fast mode!"}'
  turn agent0 '' '{"input_tokens":7,"cache_read_input_tokens":8,"cache_creation_input_tokens":0,"output_tokens":9}'
} >> "$(tr_of agent0)"
subagent_stop agent0
N0_WANT='{"version":1,"request_id":"native-n0","agent_id":"agent0","agent_type":"feature-worker","session_id":"sess-main","transcript_session_ids":["sess-main"],"transcript_agent_ids":["agent0"],"prompt_wrapper":"none","prompt_record_is_meta":false,"models_observed":["claude-opus-5-6"],"requested_models_observed":["claude-opus-5-6"],"efforts_observed":["medium"],"report_status":"OK","report_source":"final_message","last_stop_reason":"end_turn","closing_text_ignored":0,"usage":{"requests":[{"model":"claude-opus-5-6","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard"}},{"model":"claude-opus-5-6","usage":{"input_tokens":4,"output_tokens":67,"cache_read_input_tokens":338118,"cache_creation_input_tokens":2430,"cache_creation":{"ephemeral_5m_input_tokens":2430,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard","iterations":[{"input_tokens":4,"output_tokens":67,"cache_read_input_tokens":338118,"cache_creation_input_tokens":2430,"cache_creation":{"ephemeral_5m_input_tokens":2430,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard","model":null,"type":"message"},{"input_tokens":5,"output_tokens":6,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"cache_creation":null,"model":"claude-fable-5-2","type":"advisor_message"}]}},{"model":"claude-opus-5-6","usage":{"input_tokens":3,"output_tokens":4,"cache_read_input_tokens":null,"cache_creation_input_tokens":null,"cache_creation":null,"speed":"invalid","inference_geo":null,"service_tier":null}}],"api_requests":3,"usage_missing_requests":0,"usage_unidentified_records":1,"usage_incomplete_requests":1,"usage_side_iteration_requests":1,"input_tokens":17,"cache_read_input_tokens":339118,"cache_creation_input_tokens":2430,"output_tokens":91,"cache_write_5m_input_tokens":2430,"cache_write_1h_input_tokens":0,"speeds":["fast mode!","standard"],"inference_geos":["global","unreported"]},"context_last_turn":15,"context_last_turn_source":"last_request_usage","context_first_turn":1010,"context_peak":340552,"compaction_observed":true,"compaction_count":1,"compaction_pre_tokens":1234,"report_wait_tries":0,"captured_from_state":"DISPATCHED"}'
n0_got="$(jq -c 'del(.captured_at, .agent_transcript_path, .message_path, .dispatch_sha256_observed)' "$ND/results/native-n0.capture.json")"
[ "$n0_got" = "$N0_WANT" ] || fail "N0: 훅 캡처가 이전과 다름: $n0_got"
pass "N0(TST-006): 공용 모듈로 옮긴 뒤에도 훅 캡처가 같다"

# ===== N1 =====
handoff native-n1 agent1
for i in $(seq 1 37); do turn agent1 "m$i"; done >> "$(tr_of agent1)"
subagent_stop agent1; accept native-n1
stop
[ "$(row native-n1 | jq -c '[.num_turns, .usage_observation_status, .observation_revision]')" = '[37,"transcript",null]' ] && [ "$(seen native-n1)" = '["unchanged",null,false]' ] || fail "N1: 그대로인 전사가 unchanged 로 확인되지 않음: $(seen native-n1)"
before="$(child)"; files="$(evidence)"; n="$(rows)"
turn agent1 m38 "$U_LATE" >> "$(tr_of agent1)"
stop
row native-n1 | jq -e '.num_turns == 38 and .observation_revision == 1 and .label == "label-native-n1" and .role == "WORKER" and .unit_id == "01-a" and .worker_generation == 1 and .delivery == {keep:"me"} and .success == true
  and .parent_session_id == "sess-main" and .context_last_turn == 1010 and .usage_breakdown.api_requests == 38' >/dev/null || fail "N1: 보정 행 불일치: $(row native-n1)"
raised "$before" "$(child)" 0.0811296 || fail "N1: 자식 확인액이 0.0811296 USD 오르지 않음: $before → $(child)"
[ "$(rows)" = $((n + 1)) ] && jq -e '.invocations == 1 and .duplicate_usage_rows == 1' "$WD/usage-summary.json" >/dev/null || fail "N1: 보정이 호출을 늘림"
after="$(child)"; ledger="$(shasum -a 256 < "$ND/usage-reobservations.jsonl")"
stop
[ "$(rows)" = $((n + 1)) ] && [ "$(child)" = "$after" ] && [ "$(shasum -a 256 < "$ND/usage-reobservations.jsonl")" = "$ledger" ] || fail "N1: 같은 전사의 재집계가 행·금액·관측 기록을 바꿈"
[ "$(evidence)" = "$files" ] || fail "N1: 캡처·보고·요청 파일이 바뀜"
keys="$( source "$SKILL/scripts/lib/telemetry.sh"; source "$SKILL/scripts/lib/usage-collect.sh"; native_usage_verified_keys "$WD" )"
jq -e 'length == 38 and index("sess-main:m38") != null' <<< "$keys" >/dev/null || fail "N1: 확인된 요청 키 불일치: $keys"
pass "N1(TST-005): 늦은 38번째 요청은 다음 중단에서 0.0811296 USD 로 한 번만 반영, 같은 중단은 0"

# ===== N2 =====
handoff native-r1 agent2; { turn agent2 x1; turn agent2 x2; } >> "$(tr_of agent2)"; subagent_stop agent2; accept native-r1
turn agent2 x3 "$U_LATE" >> "$(tr_of agent2)"
handoff native-r2 agent2 RESUME; turn agent2 y1 >> "$(tr_of agent2)"; subagent_stop agent2; accept native-r2
turn agent2 y2 >> "$(tr_of agent2)"
stop
[ "$(row native-r1 | jq '.num_turns')" = 3 ] && [ "$(row native-r2 | jq '.num_turns')" = 2 ] || fail "N2: 인계 범위가 섞임: r1 $(row native-r1 | jq '.num_turns') r2 $(row native-r2 | jq '.num_turns')"
[ "$(seen native-r1)" = '["accepted",null,true]' ] && [ "$(seen native-r2)" = '["accepted",null,false]' ] || fail "N2: 확정 표시 불일치: $(seen native-r1) $(seen native-r2)"
turn agent2 y3 >> "$(tr_of agent2)"
stop
[ "$(row native-r2 | jq -c '[.num_turns, .observation_revision]')" = '[3,2]' ] && [ "$(row native-r1 | jq '.num_turns')" = 3 ] && [ "$(reads native-r1)" = 1 ] && [ "$(reads native-r2)" = 2 ] || fail "N2: 확정된 범위를 다시 읽었거나 뒤 인계의 요청을 놓침"
pass "N2(TST-006): 재사용한 Agent 의 두 인계는 각자의 범위, 확정된 범위는 다시 읽지 않음"

# ===== N3 =====
handoff native-d1 agent3; { turn agent3 p1; turn agent3 p2; } >> "$(tr_of agent3)"; subagent_stop agent3; accept native-d1
handoff native-d2 agent4; turn agent4 q1 >> "$(tr_of agent4)"; subagent_stop agent4
jq 'del(.usage.requests)' "$ND/results/native-d2.capture.json" > "$TMP/cap.json" && cp "$TMP/cap.json" "$ND/results/native-d2.capture.json"; accept native-d2
handoff native-d3 agent5; turn agent5 s1 >> "$(tr_of agent5)"; subagent_stop agent5; accept native-d3
handoff native-d4 agent6; turn agent6 t1 >> "$(tr_of agent6)"; subagent_stop agent6; accept native-d4
files="$(evidence)"; n="$(rows)"
prompt_of() { head -1 "$(tr_of "$1")"; }
swap() { cat > "$TMP/swap.jsonl"; cp "$TMP/swap.jsonl" "$(tr_of "$1")"; }
{ prompt_of agent1; for i in $(seq 1 38); do turn agent1 "z$i"; done; } | swap agent1
{ prompt_of agent3; turn agent3 p1; turn agent3 p9 "$U_LATE"; } | swap agent3
turn agent4 q2 >> "$(tr_of agent4)"
mv "$(tr_of agent5)" "$TMP/agent5.gone"
late="$(turn agent6 t2 "$U_LATE")"
printf '%s' "${late:0:80}" >> "$(tr_of agent6)"
stop
for want in 'native-n1 ["rejected","REPLACED",false]' 'native-d1 ["rejected","REPLACED",false]' 'native-d2 ["rejected","BASELINE_UNVERIFIABLE",false]' 'native-d3 ["unavailable","TRANSCRIPT_MISSING",false]' 'native-d4 ["rejected","LAST_LINE_INCOMPLETE",false]'; do
  id="${want%% *}"
  [ "$(seen "$id")" = "${want#* }" ] && [ "$(issue "$id")" = "[$(jq -c '.[:2]' <<< "${want#* }")]" ] || fail "N3: $id 의 사유 불일치: $(seen "$id") $(issue "$id")"
done
[ "$(rows)" = "$n" ] && [ "$(row native-n1 | jq '.num_turns')" = 38 ] && [ "$(row native-d1 | jq '.num_turns')" = 2 ] || fail "N3: 거부한 관측이 사용량 행을 바꿈"
before="$(child)"; ledger="$(shasum -a 256 < "$ND/usage-reobservations.jsonl")"
stop
[ "$(child)" = "$before" ] && [ "$(shasum -a 256 < "$ND/usage-reobservations.jsonl")" = "$ledger" ] && [ "$(issue native-d3)" = '[["unavailable","TRANSCRIPT_MISSING"]]' ] || fail "N3: 바뀌지 않은 전사를 다시 읽었거나 열린 사유를 잃음"
printf '%s\n' "${late:80}" >> "$(tr_of agent6)"
{ prompt_of agent3; turn agent3 p1; } | swap agent3
stop
raised "$before" "$(child)" 0.0811296 && [ "$(row native-d4 | jq '.num_turns')" = 2 ] && [ "$(issue native-d4)" = '[]' ] || fail "N3: 다 쓰인 마지막 줄이 반영되지 않음: $(seen native-d4)"
[ "$(seen native-d1)" = '["rejected","FEWER_REQUESTS",false]' ] && [ "$(row native-d1 | jq '.num_turns')" = 2 ] || fail "N3: 줄어든 전사가 확인액을 바꿈: $(seen native-d1)"
[ "$(evidence)" = "$files" ] || fail "N3: 캡처·보고·요청 파일이 바뀜"
frozen="$(cd "$WD" && shasum -a 256 usage.jsonl usage-collection.json usage-summary.json native-agent/usage-reobservations.jsonl run-state.json)"
turn agent6 t3 >> "$(tr_of agent6)"
(cd "$REPO" && bash .claude/skills/feature/scripts/feature-run.sh --feature fa --cost-report --json) > "$TMP/report.json" 2>&1 || fail "N3: --cost-report 실패: $(cat "$TMP/report.json")"
[ "$(cd "$WD" && shasum -a 256 usage.jsonl usage-collection.json usage-summary.json native-agent/usage-reobservations.jsonl run-state.json)" = "$frozen" ] || fail "N3: 읽기 전용 조회가 원장·요약·상태를 바꿈"
[ ! -e "$TMP/model-calls.log" ] || fail "N3: 모델 CLI 가 호출됨"
grep -l SECRET "$WD/usage.jsonl" "$WD/usage-collection.json" "$ND/usage-reobservations.jsonl" "$TMP/run.log" && fail "N3: 원장·로그에 본문이 들어감"
pass "N3(TST-006): 교체·감소·기준 없음·삭제·미완성 마지막 줄은 확인액 유지와 사유 기록, 증거 파일 불변, 읽기 전용 조회는 쓰기 0"
echo "[SMOKE DONE] tests/smoke-native-reobserve.sh"
