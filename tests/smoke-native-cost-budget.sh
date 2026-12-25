#!/usr/bin/env bash
# =============================================================
# 비용 예산 admission 스모크(scripts/lib/cost-budget.sh) — 역할 호출 직전의 예산 판정 (모델 호출 0회 — 훅 입력·Agent 전사 fixture + mock CLI)
# 파일 경로: tests/smoke-native-cost-budget.sh
# 사용법: bash tests/smoke-native-cost-budget.sh   (어디서든 실행 가능)
# 공용 준비: tests/native-bridge-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-bridge-fixture.sh"

# ================= C13 비용 예산 admission (scripts/lib/cost-budget.sh) =================
# config.sh 의 예산 키는 평문 대입이라 환경 값이 덮인다 — 로더를 읽은 뒤 CB_* 값으로 정한다. top=1 이면 최상위 러너(stop_need_user·env_error 정의)를 흉내 낸다.
cd "$TMP/repo" || fail "C13: repo 로 이동 실패"
reset_native; : > "$MAIN_TR"; : > "$CLI_LOG"; rm -f .agent-work/cost-budget-stop.json .agent-work/parent-usage.jsonl
# 예산 없음: 요청에 cost_budget 이 실리지 않는다(요청 모양 그대로)
cb_row VALIDATOR inv-c13-1 2.0
cb_ro VALIDATOR "validator-c13-a" "design-validator-round-41" "$TMP/c13.json"
[ "$RC" = 42 ] && [ "$(req_get '.cost_budget // "none"')" = none ] && ! grep -q COST_BUDGET "$TMP/last.log" || { cat "$TMP/last.log"; fail "C13: 예산이 없는데 동작이 달라짐 (rc $RC)"; }
reset_native; rm -f .agent-work/cost-budget-stop.json
# 피처 상한 도달(하위 루프 경로): exit 44 + 기록, 요청·pending·CLI 호출 0
cb_row VALIDATOR inv-c13-1 2.0
CB_FMAX=1 cb_ro VALIDATOR "validator-c13-b" "design-validator-round-42" "$TMP/c13.json"
[ "$RC" = 44 ] && [ ! -e "$ND/pending.json" ] && [ "$(req_count)" = 0 ] && [ ! -s "$CLI_LOG" ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_EXCEEDED ] && [ "$(cb_stop_field .status)" = NEED_USER ] \
  || { cat "$TMP/last.log"; fail "C13: 상한 도달이 요청 전 exit 44(COST_BUDGET_EXCEEDED)로 멈추지 않음 (rc $RC)"; }
d="$(cb_stop_field .detail)"
for want in 'FEATURE_MAX_COST_USD=1' '자식 $2' 'role VALIDATOR' 'model claude-opus-5-5' 'label design-validator-round-42' '예산(또는 정책)을 올리고' '예산을 넘을 수 있다'; do
  printf '%s' "$d" | grep -qF "$want" || fail "C13: 멈춤 detail 에 '$want' 가 없음: $d"
done
# 최상위 러너 경로: 같은 사유의 stop_need_user
CB_TOP=1 CB_FMAX=1 cb_ro VALIDATOR "validator-c13-c" "design-validator-round-43" "$TMP/c13.json"
[ "$RC" = 2 ] && grep -q '^TOP-STOP COST_BUDGET_EXCEEDED :: 비용 예산 도달' "$TMP/last.log" && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "C13: 최상위 러너에서 stop_need_user COST_BUDGET_EXCEEDED 로 멈추지 않음 (rc $RC)"; }
# legacy CLI 경로(codex 모델): invocation 전에 멈추고 CLI·usage 행이 늘지 않는다
rows_before="$(wc -l < .agent-work/usage.jsonl | tr -d ' ')"
RC=0; ( set -e; source "$LOADER"; eval "$CB_ENV"; FEATURE_MAX_COST_USD=1; VALIDATOR_MODEL=gpt-6.2-astra; run_readonly_json_role VALIDATOR "validator-c13-x" "design-validator-round-44" "$SCHEMA" "$TMP/c13.json" p "" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 44 ] && [ ! -s "$CLI_LOG" ] && [ "$(wc -l < .agent-work/usage.jsonl | tr -d ' ')" = "$rows_before" ] || { cat "$TMP/last.log"; fail "C13: legacy CLI 경로가 예산 도달에도 CLI 를 불렀다 (rc $RC)"; }
# 형식이 틀린 값: 유료 호출 전 ENV_ERROR
CB_FMAX=abc cb_ro VALIDATOR "validator-c13-d" "design-validator-round-45" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .status)" = ENV_ERROR ] && [ ! -e "$ND/pending.json" ] || { cat "$TMP/last.log"; fail "C13: 형식이 틀린 예산이 ENV_ERROR 로 멈추지 않음 (rc $RC)"; }
CB_TOP=1 CB_RMAX="TESTER=1" cb_ro VALIDATOR "validator-c13-d" "design-validator-round-45" "$TMP/c13.json"
[ "$RC" = 1 ] && grep -q '^TOP-ENV 비용 예산 설정 오류' "$TMP/last.log" || { cat "$TMP/last.log"; fail "C13: 모르는 역할의 예산 쌍이 env_error 가 아님 (rc $RC)"; }
# 금액이 하나도 없어도 틀린 COST_BUDGET_UNOBSERVED_POLICY 는 첫 유료 호출 전에 ENV_ERROR 로 멈춘다(요청·CLI 호출 없음)
reset_native; rm -f .agent-work/cost-budget-stop.json
CB_POLICY=bogus cb_ro VALIDATOR "validator-c13-e" "design-validator-round-46" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .status)" = ENV_ERROR ] && cb_stop_field .detail | grep -q COST_BUDGET_UNOBSERVED_POLICY && [ ! -e "$ND/pending.json" ] && [ "$(req_count)" = 0 ] && [ ! -s "$CLI_LOG" ] \
  || { cat "$TMP/last.log"; fail "C13: 금액 없이 틀린 COST_BUDGET_UNOBSERVED_POLICY 가 ENV_ERROR 로 멈추지 않음 (rc $RC)"; }
rm -f .agent-work/cost-budget-stop.json; reset_native
pass "C13a. 예산 없음 = 종전 요청 모양, 상한 도달 = 요청·CLI 호출 전 멈춤(하위 루프 exit 44 + 기록 / 최상위 stop_need_user), detail 에 지출·예산·다음 호출·선택·초과 가능성, 형식 오류 ENV_ERROR"

# 역할 예산: 예산이 걸린 역할만 멈춘다(역할 지출 = 그 역할의 자식 행)
reset_native; rm -f .agent-work/cost-budget-stop.json
cb_row REVIEWER inv-c13-r1 1.0
CB_RMAX="REVIEWER=0.5" cb_ro VALIDATOR "validator-c13-e" "design-validator-round-46" "$TMP/c13.json"
[ "$RC" = 42 ] && [ "$(req_get '.cost_budget.limits.role_max.REVIEWER')" = 0.5 ] && [ "$(req_get '.cost_budget.policy')" = warn ] || { cat "$TMP/last.log"; fail "C13: 예산 없는 역할(VALIDATOR)이 막혔거나 요청에 예산이 실리지 않음 (rc $RC)"; }
reset_native; cb_row REVIEWER inv-c13-r1 1.0
CB_RMAX="REVIEWER=0.5" cb_ro REVIEWER "reviewer-c13" "impl-review-a41-round-01" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_EXCEEDED ] && cb_stop_field .detail | grep -qF 'ROLE_MAX_COST_USD REVIEWER=0.5' && [ "$(req_count)" = 0 ] \
  || { cat "$TMP/last.log"; fail "C13: 역할 예산을 넘은 REVIEWER 가 멈추지 않음 (rc $RC)"; }
# 비용을 모르는 행: warn 은 경고하고 진행, stop 은 COST_BUDGET_UNOBSERVED
reset_native; rm -f .agent-work/cost-budget-stop.json
cb_row VALIDATOR inv-c13-u1 null; cb_row VALIDATOR inv-c13-u2 0.1
CB_FMAX=100 cb_ro VALIDATOR "validator-c13-f" "design-validator-round-47" "$TMP/c13.json"
[ "$RC" = 42 ] && grep -q '\[WARN\] COST_BUDGET(VALIDATOR / design-validator-round-47): 비용을 모르는 부분' "$TMP/last.log" || { cat "$TMP/last.log"; fail "C13: warn 정책에서 경고 후 진행하지 않음 (rc $RC)"; }
reset_native; cb_row VALIDATOR inv-c13-u1 null
CB_FMAX=100 CB_POLICY=stop cb_ro VALIDATOR "validator-c13-g" "design-validator-round-48" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_UNOBSERVED ] && [ "$(req_count)" = 0 ] || { cat "$TMP/last.log"; fail "C13: stop 정책에서 COST_BUDGET_UNOBSERVED 로 멈추지 않음 (rc $RC)"; }
# 경고 수준: 경고 줄만, 진행
reset_native; cb_row VALIDATOR inv-c13-w1 3.0
CB_FMAX=100 CB_FWARN=2 cb_ro VALIDATOR "validator-c13-h" "design-validator-round-49" "$TMP/c13.json"
[ "$RC" = 42 ] && grep -qF 'FEATURE_WARN_COST_USD=2' "$TMP/last.log" || { cat "$TMP/last.log"; fail "C13: 경고 수준이 경고 후 진행하지 않음 (rc $RC)"; }
pass "C13b. 역할 예산은 그 역할만 멈춤, 추정 불가 행은 warn=경고·진행 / stop=COST_BUDGET_UNOBSERVED, 경고 수준은 경고만"

# 누적 지출: 리뷰 attempt·워커 세대가 달라도 모두 더한다(중복 행은 usage_dedup 으로 한 번), 부모 귀속 추정을 더하고 공유는 옆에 둔다
reset_native
cb_row REVIEWER inv-a1 1.0 impl-review-a01-round-01; cb_row REVIEWER inv-a2 2.0 impl-review-a02-round-01
cb_row WORKER inv-g1 4.0 u1 1; cb_row WORKER inv-g2 8.0 u2 2; cb_row WORKER inv-g2 8.0 u2 2
jq -nc '{schema_version:1, request_key:"sess-p:m1", session_id:"sess-p", request_at:"2026-12-08T00:00:00Z", observed_at:"2026-12-08T00:00:01Z", estimated_cost_usd:16, cost_kind:"estimated",
  usage_observation_status:"transcript", attribution:{kind:"feature", feature_ids:["c13"]}, context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"dispatch"}' > .agent-work/parent-usage.jsonl
jq -nc '{schema_version:1, request_key:"sess-p:m2", session_id:"sess-p", request_at:"2026-12-08T00:00:02Z", observed_at:"2026-12-08T00:00:03Z", estimated_cost_usd:32, cost_kind:"estimated",
  usage_observation_status:"transcript", attribution:{kind:"shared", feature_ids:["c13","other"]}, context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"dispatch"}' >> .agent-work/parent-usage.jsonl
# Explore: 귀속 64 USD 는 지출에 더하고 공유 128 USD 는 옆에 둔다. 단가 미확인은 귀속·공유만 세고 미귀속은 세지 않는다
jq -nc '("feature","shared","unattributed") as $kind | {feature:["c13"], shared:["c13","other"], unattributed:[]}[$kind] as $ids | {kind:$kind, feature_ids:$ids} as $attr
  | {row:"agent", agent_key:("sess-p:" + $kind), session_id:"sess-p", agent_id:$kind, tool_use_id:$kind, outcome:"linked", attribution:$attr, incomplete:[]},
    ({feature:64, shared:128, unattributed:256}[$kind], null) as $usd
    | {row:"request", request_key:"sess-p:\($kind)\($usd)", session_id:"sess-p", message_id:"\($kind)\($usd)", request_index:0, agent_key:("sess-p:" + $kind), attribution:$attr, estimated_cost_usd:$usd,
       cost_kind:(if $usd == null then "unknown" else "estimated" end), usage_error:(if $usd == null then "PRICING_MODEL_UNKNOWN" else null end)}' > .agent-work/explore-usage.jsonl
sp="$(FEATURE_ID=c13 CB_FMAX=1 cb_spend)"
jq -e '.child == 15 and .parent_attributed == 16 and .shared == 32 and .explore_attributed == 64 and .explore_shared == 128 and .unknown_rows == 2 and .total_known == 95 and .parent_unavailable == false' <<< "$sp" >/dev/null || fail "C13: 피처 누적 지출이 attempt·세대·부모 귀속을 합치지 않음: $sp"
jq -e '.child == 12 and .total_known == 12 and .parent_attributed == null' <<< "$(CB_FMAX=1 cb_spend WORKER)" >/dev/null || fail "C13: 역할 지출이 그 역할의 자식 행(세대 무관)이 아님: $(CB_FMAX=1 cb_spend WORKER)"
: > .agent-work/explore-usage.jsonl
rm -f .agent-work/parent-usage.jsonl
pass "C13c. 누적 지출은 새 리뷰 attempt·워커 세대와 무관하게 합산(중복 행 1회), 부모·Explore 귀속 추정 포함·공유는 따로, 역할 지출은 자식 행만"

# 부모의 보조 호출(side iteration) 추정은 귀속 지출에 포함하고 추정 불가는 unknown 으로 센다 / 공유·창 안 미귀속의 추정 불가 요청도 센다 / 귀속 가능한 부모 요청이 없으면(unobserved) 0 달러가 아니라 모르는 부분이다
jq -nc '{schema_version:1, request_key:"sess-p:m1", session_id:"sess-p", request_at:"2026-12-08T00:00:00Z", observed_at:"2026-12-08T00:00:01Z", estimated_cost_usd:1, cost_kind:"estimated",
  usage_observation_status:"transcript", attribution:{kind:"feature", feature_ids:["c13"]}, side_iterations:{count:2, estimated_cost_usd:2, cost_unknown_iterations:1},
  context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"dispatch"}' > .agent-work/parent-usage.jsonl
jq -nc '{schema_version:1, request_key:"sess-p:m2", session_id:"sess-p", request_at:"2026-12-08T00:00:02Z", observed_at:"2026-12-08T00:00:03Z", estimated_cost_usd:null, cost_kind:"unknown",
  usage_observation_status:"transcript", attribution:{kind:"shared", feature_ids:["c13","other"]}, side_iterations:{count:0, estimated_cost_usd:0, cost_unknown_iterations:0},
  context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"dispatch"}' >> .agent-work/parent-usage.jsonl
sp="$(FEATURE_ID=c13 CB_FMAX=1 cb_spend)"
jq -e '.parent_attributed == 3 and .parent_unobserved == false and .unknown_rows == 2' <<< "$sp" >/dev/null || fail "C13: 부모 보조 호출 추정 포함·공유 추정 불가·보조 추정 불가 계수가 맞지 않음: $sp"
reset_native; : > .agent-work/usage.jsonl
CB_FMAX=100 CB_POLICY=stop cb_ro VALIDATOR "validator-c13-p" "design-validator-round-60" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_UNOBSERVED ] && [ "$(req_count)" = 0 ] || { cat "$TMP/last.log"; fail "C13: 부모 공유·보조 호출의 추정 불가가 stop 정책에 반영되지 않음 (rc $RC)"; }
rm -f .agent-work/parent-usage.jsonl .agent-work/cost-budget-stop.json
sp="$(FEATURE_ID=c13 CB_FMAX=1 cb_spend)"
jq -e '.parent_attributed == 0 and .parent_unobserved == true and .shared == null' <<< "$sp" >/dev/null || fail "C13: 귀속 가능한 부모 요청이 없는 부모가 미관측(0 달러 아님)으로 표시되지 않음: $sp"
reset_native
CB_FMAX=100 CB_POLICY=stop cb_ro VALIDATOR "validator-c13-q" "design-validator-round-61" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_UNOBSERVED ] && [ "$(req_count)" = 0 ] || { cat "$TMP/last.log"; fail "C13: 부모 미관측이 stop 정책에 반영되지 않음 (rc $RC)"; }
rm -f .agent-work/cost-budget-stop.json
pass "C13c2. 부모 보조 호출 추정은 지출에 포함·추정 불가는 unknown, 공유 추정 불가·부모 미관측은 warn/stop 정책에 반영(0 달러 아님)"

# 과거 관측과 이번 관측의 완전성은 따로 본다: 원장에 행이 있는 결속 세션도 이번 수집이 전사를 읽지 못하거나(사라짐) 원장 요청이 지금 전사에 없거나(다시 쓰임)
# 중간 줄이 손상됐으면 불완전 관측이다 — stop 은 COST_BUDGET_UNOBSERVED, warn 은 경고·진행. 쓰는 중인 마지막 줄 하나는 손상이 아니다.
C13_CFG="$TMP/c13-claude-config"; C13_TR="$C13_CFG/projects/p/sess-p.jsonl"; mkdir -p "$C13_CFG/projects/p"
c13_ledger() {
  jq -nc '{schema_version:1, request_key:"sess-p:m1", session_id:"sess-p", request_at:"2026-12-08T00:00:00Z", observed_at:"2026-12-08T00:00:01Z", estimated_cost_usd:1, cost_kind:"estimated",
    usage_observation_status:"transcript", attribution:{kind:"feature", feature_ids:["c13"]}, context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"dispatch"}' > .agent-work/parent-usage.jsonl
  jq -nc '{session_id:"sess-p", started_at:"2026-12-08 00:00:00"}' > .agent-work/parent-sessions.jsonl
}
c13_asst() { jq -nc --arg id "$1" '{type:"assistant", timestamp:"2026-12-08T00:10:00Z", message:{id:$id, model:"claude-opus-5-5", content:[{type:"text", text:"x"}], usage:{input_tokens:1, cache_read_input_tokens:1, cache_creation_input_tokens:0, output_tokens:1}}}'; }
reset_native; : > .agent-work/usage.jsonl; rm -f "$C13_TR"; c13_ledger
sp="$(CLAUDE_CONFIG_DIR="$C13_CFG" FEATURE_ID=c13 CB_FMAX=100 cb_spend)"
jq -e '.parent_attributed == 1 and .unobserved_sessions == 0 and .parent_incomplete_sessions == 1 and .parent_incomplete[0].session_id == "sess-p"
  and (.parent_incomplete[0].reasons | join(" ") | contains("전사를 읽지 못함"))' <<< "$sp" >/dev/null || fail "C13: 원장에 행이 있고 전사가 사라진 결속 세션이 불완전 관측으로 잡히지 않음: $sp"
CLAUDE_CONFIG_DIR="$C13_CFG" CB_FMAX=100 CB_POLICY=stop cb_ro VALIDATOR "validator-c13-r" "design-validator-round-62" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .reason)" = COST_BUDGET_UNOBSERVED ] && cb_stop_field .detail | grep -q '이번 관측이 불완전한 부모 세션 1개(sess-p' && [ "$(req_count)" = 0 ] \
  || { cat "$TMP/last.log"; fail "C13: 사라진 전사(원장 행 있음)가 stop 정책을 통과함 (rc $RC)"; }
rm -f .agent-work/cost-budget-stop.json; reset_native; c13_ledger
CLAUDE_CONFIG_DIR="$C13_CFG" CB_FMAX=100 CB_POLICY=warn cb_ro VALIDATOR "validator-c13-s" "design-validator-round-63" "$TMP/c13.json"
[ "$RC" = 42 ] && grep -q '\[WARN\] COST_BUDGET(VALIDATOR / design-validator-round-63): 비용을 모르는 부분.*이번 관측이 불완전한 부모 세션 1개' "$TMP/last.log" \
  || { cat "$TMP/last.log"; fail "C13: warn 정책에서 불완전 관측을 경고하고 진행하지 않음 (rc $RC)"; }
reset_native; c13_ledger
{ c13_asst m9; } > "$C13_TR"
sp="$(CLAUDE_CONFIG_DIR="$C13_CFG" FEATURE_ID=c13 CB_FMAX=100 cb_spend)"
jq -e '.parent_incomplete_sessions == 1 and (.parent_incomplete[0].reasons == ["원장의 요청 1건이 지금 전사에 없음"])' <<< "$sp" >/dev/null || fail "C13: 다시 쓰인 전사(원장 요청 없음)가 불완전 관측으로 잡히지 않음: $sp"
c13_ledger; { echo '{"type":"assistant","message":{"id":"broken'; c13_asst m1; c13_asst m9; } > "$C13_TR"
sp="$(CLAUDE_CONFIG_DIR="$C13_CFG" FEATURE_ID=c13 CB_FMAX=100 cb_spend)"
jq -e '.parent_incomplete_sessions == 1 and (.parent_incomplete[0].reasons == ["전사 중간의 읽을 수 없는 줄 1줄"])' <<< "$sp" >/dev/null || fail "C13: 전사 중간 손상 줄이 불완전 관측으로 잡히지 않음: $sp"
c13_ledger; { c13_asst m1; c13_asst m9; printf '%s' '{"type":"assistant","message":{"id":"m-trunc'; } > "$C13_TR"
sp="$(CLAUDE_CONFIG_DIR="$C13_CFG" FEATURE_ID=c13 CB_FMAX=100 cb_spend)"
jq -e '.parent_incomplete_sessions == 0 and .parent_incomplete == []' <<< "$sp" >/dev/null || fail "C13: 쓰는 중인 마지막 줄 하나를 손상으로 셈: $sp"
rm -f .agent-work/parent-usage.jsonl .agent-work/parent-sessions.jsonl .agent-work/cost-budget-stop.json; rm -rf "$C13_CFG"; reset_native
pass "C13c3. 원장에 행이 있어도 이번 관측이 불완전한 결속 세션(전사 사라짐·다시 쓰임·중간 손상)은 stop=COST_BUDGET_UNOBSERVED / warn=경고·진행, 쓰는 중인 마지막 줄은 손상 아님"

# 준비된 결과 소비는 막지 않는다: 예산 아래에서 발행·dispatch 한 뒤 지출이 상한을 넘어도 RESULT_READY 결과는 수용된다
reset_native; rm -f .agent-work/cost-budget-stop.json; cb_row VALIDATOR inv-c13-1 0.5
CB_FMAX=5 cb_ro VALIDATOR "validator-c13-i" "design-validator-round-50" "$TMP/c13.json"
[ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "C13: 예산 아래 요청 발행 실패 (rc $RC)"; }
sim_agent "$PASS_JSON" || fail "C13: 예산 아래 dispatch 가 거부됨"
cb_row VALIDATOR inv-c13-big 50.0
CB_FMAX=5 cb_ro VALIDATOR "validator-c13-i" "design-validator-round-50" "$TMP/c13.json"
[ "$RC" = 0 ] && [ "$(jq -r '.verdict' "$TMP/c13.json")" = PASS ] && [ ! -e .agent-work/cost-budget-stop.json ] || { cat "$TMP/last.log"; fail "C13: 예산을 넘은 뒤 준비된 결과 소비가 막힘 (rc $RC)"; }
# PREPARED 요청의 지출이 dispatch 전에 예산을 넘으면 PreToolUse 재검사가 거부하고 요청은 PREPARED 그대로
reset_native; cb_row VALIDATOR inv-c13-1 0.5
CB_FMAX=5 cb_ro VALIDATOR "validator-c13-j" "design-validator-round-51" "$TMP/c13.json"
[ "$RC" = 42 ] && [ "$(req_get '.cost_budget.limits.feature_max')" = 5 ] || { cat "$TMP/last.log"; fail "C13: 요청에 발행 때의 예산이 실리지 않음 (rc $RC)"; }
cb_row VALIDATOR inv-c13-big 50.0
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] && printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'COST_BUDGET_EXCEEDED' \
  && [ "$(req_get '.state')" = PREPARED ] && [ -z "$(req_get '.dispatch_attempt // empty')" ] || fail "C13: dispatch 직전 재검사가 거부하지 않았거나 요청 state 가 바뀜: $SIM_OUT / $(req_get '.state')"
# 예산을 올리고 재실행하면 같은 PREPARED 요청의 cost_budget 만 새 예산으로 바뀌고(새 요청·다른 필드 변경 없음) 재검사가 통과한다
id_c13="$(req_get '.request_id')"; other_c13="$(jq -S 'del(.cost_budget, .last_denial)' "$(req_file)")"
CB_FMAX=100 cb_ro VALIDATOR "validator-c13-j" "design-validator-round-51" "$TMP/c13.json"
[ "$RC" = 42 ] && [ "$(req_get '.request_id')" = "$id_c13" ] && [ "$(req_count)" = 1 ] && [ "$(req_get '.cost_budget.limits.feature_max')" = 100 ] && [ "$(req_get '.state')" = PREPARED ] \
  && [ "$(jq -S 'del(.cost_budget, .last_denial)' "$(req_file)")" = "$other_c13" ] || { cat "$TMP/last.log"; fail "C13: 재실행이 PREPARED 요청의 예산만 갱신하지 않음 (rc $RC)"; }
# 예산을 지우고 재실행하면 필드가 사라진다
cb_ro VALIDATOR "validator-c13-j" "design-validator-round-51" "$TMP/c13.json"
[ "$RC" = 42 ] && [ "$(req_get '.cost_budget // "none"')" = none ] && [ "$(req_get '.request_id')" = "$id_c13" ] || { cat "$TMP/last.log"; fail "C13: 예산을 지운 재실행이 요청의 cost_budget 을 지우지 않음 (rc $RC)"; }
# 금액을 모두 지우고 정책 값만 틀리면(PREPARED 재제시) 예산 필드가 사라진 채 dispatch 되지 않고 ENV_ERROR 로 멈춘다 — 요청 state 는 그대로
rm -f .agent-work/cost-budget-stop.json
CB_POLICY=bogus cb_ro VALIDATOR "validator-c13-j" "design-validator-round-51" "$TMP/c13.json"
[ "$RC" = 44 ] && [ "$(cb_stop_field .status)" = ENV_ERROR ] && cb_stop_field .detail | grep -q COST_BUDGET_UNOBSERVED_POLICY && [ "$(req_get '.state')" = PREPARED ] && [ "$(req_get '.request_id')" = "$id_c13" ] \
  || { cat "$TMP/last.log"; fail "C13: PREPARED 재제시에서 금액 없이 틀린 정책 값이 ENV_ERROR 로 멈추지 않음 (rc $RC)"; }
rm -f .agent-work/cost-budget-stop.json
CB_FMAX=100 cb_ro VALIDATOR "validator-c13-j" "design-validator-round-51" "$TMP/c13.json"
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] && [ "$(req_get '.state')" = DISPATCHING ] || fail "C13: 예산을 올린 뒤 재검사가 통과하지 않음: $SIM_OUT"
# dispatch 직전 재검사의 경고(경고 수준 도달)는 버리지 않는다 — allow 의 사유와 hook-trace.jsonl 에 남고, 그래도 dispatch 는 승인된다
reset_native; cb_row VALIDATOR inv-c13-1 0.5
CB_FMAX=100 CB_FWARN=2 cb_ro VALIDATOR "validator-c13-k" "design-validator-round-52" "$TMP/c13.json"
[ "$RC" = 42 ] || { cat "$TMP/last.log"; fail "C13: 경고 수준 예산의 요청 발행 실패 (rc $RC)"; }
cb_row VALIDATOR inv-c13-w2 5.0
sim_pre
[ "$(printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] && [ "$(req_get '.state')" = DISPATCHING ] \
  && printf '%s' "$SIM_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -qF 'FEATURE_WARN_COST_USD=2' \
  && jq -se 'map(select(.reason == "COST_BUDGET_WARN" and (.detail.warnings | join(" ") | contains("FEATURE_WARN_COST_USD=2")))) | length >= 1' "$ND/hook-trace.jsonl" >/dev/null \
  || fail "C13: dispatch 직전 재검사의 경고가 보이지 않거나 기록되지 않음: $SIM_OUT"
reset_native; rm -f .agent-work/cost-budget-stop.json
pass "C13d. RESULT_READY 결과는 예산을 넘어도 소비, PREPARED 요청은 dispatch 직전 PreToolUse 재검사가 거부(state PREPARED 유지), 예산을 올리거나 지우고 재실행하면 그 요청의 cost_budget 만 갱신돼 재검사가 새 예산을 쓴다"

# App Server 새 turn 직전: 직전 기록(ACCEPTED)을 보관하지 않고 invocation·프롬프트·PREPARED 기록 없이 멈춘다
cb_row REVIEWER inv-c13-r1 9.0
rec_c13=".agent-work/.session-reviewer-c13app.codex-turn.json"
jq -n '{version:1, state:"ACCEPTED", role:"REVIEWER", label:"impl-review-a51-round-01", key:"reviewer-c13app", invocation_id:"inv-prev"}' > "$rec_c13"
RC=0; ( set -e; source "$LOADER"; eval "$CB_ENV"; FEATURE_MAX_COST_USD=1; REVIEWER_MODEL=gpt-6.2-astra
  codex_app_begin REVIEWER readonly reviewer-c13app impl-review-a51-round-01 "$SCHEMA" "$TMP/c13app/out.json" "p" ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 44 ] && [ "$(jq -r '.invocation_id' "$rec_c13")" = inv-prev ] && [ ! -d "$TMP/c13app" ] && [ ! -d .agent-work/codex-app-server/reviewer-c13app ] \
  || { cat "$TMP/last.log"; fail "C13: App Server 새 turn 이 예산 도달에도 기록·프롬프트를 만들었다 (rc $RC)"; }
rm -f "$rec_c13" .agent-work/cost-budget-stop.json; reset_native
# 무료 작업은 막지 않는다: 검사 지점은 정확히 네 곳(legacy CLI 두 곳·native 요청 발행·App Server 새 turn)뿐이다
SCR=".claude/skills/feature/scripts"
[ "$(grep -c '^ *cost_budget_admit ' "$SCR/lib/backend/router.sh")" = 2 ] && [ "$(grep -c '^ *cost_budget_admit ' "$SCR/native-agent-bridge.sh")" = 1 ] && [ "$(grep -c '^ *cost_budget_admit ' "$SCR/codex-app-server.sh")" = 1 ] \
  && [ -z "$(grep -rlE '^ *cost_budget_admit ' "$SCR" --include=*.sh | grep -vE 'lib/backend/router.sh|native-agent-bridge.sh|codex-app-server.sh')" ] \
  && grep -q '44) stop=' "$SCR/run-control.sh" || fail "C13: 비용 예산 검사 지점이 네 곳이 아니거나 feature-run 이 하위 루프 44 를 올리지 않음"
pass "C13e. App Server 새 turn 은 직전 기록 보관·invocation 전에 멈춤, 검사 지점은 네 곳뿐(소비·검사·체크포인트·finalize 경로 없음)"

echo "[SMOKE OK] native cost budget"
