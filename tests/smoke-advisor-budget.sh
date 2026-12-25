#!/usr/bin/env bash
# Model-free test: verified Advisor dollars count even when another component is unknown.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
lib="$root/.claude/skills/feature/scripts/lib"
source "$lib/telemetry.sh"
source "$lib/usage-collect.sh"
source "$lib/explore-usage.sh"
source "$lib/cost-budget.sh"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
printf '%s\n' '{"feature":"budget-fixture"}' > "$d/feature.json"
row='{"invocation_id":"a","cli":"claude_native","role":"WORKER","estimated_cost_usd":0.75,"usage_observation_status":"partial","usage_breakdown":{"unknown_components":2,"advisor_requests":1,"advisor_estimated_cost_usd":0.75,"reasons":{"CACHE_TTL_SPLIT_MISSING":1,"PRICING_MODEL_UNREGISTERED":1}}}'
printf '%s\n' "$row" "$row" > "$d/usage.jsonl"
parent_usage_collect() { echo '{"sessions":[]}'; }
parent_usage_summary() {
  echo '{"main_orchestrator":{"status":"partial","attributed":{"estimated_cost_usd":0.1,"total_estimated_cost_usd":0.25,"cost_unknown_requests":1,"cost_unknown_requests_including_auxiliary":1,"auxiliary":{"cost_unknown_iterations":1}}},"unobserved_sessions":[]}'
}
cost_budget_spend "$d" WORKER | jq -e '.total_known==0.75 and .unknown_rows==1' >/dev/null
cost_budget_spend "$d" | jq -e '.total_known==1 and .unknown_rows==2' >/dev/null
for p in warn stop; do
  limits='{"feature_max":1,"role_max":{"WORKER":2},"role_warn":{}}'
  _cost_budget_evaluate "$limits" "$p" WORKER model high case "$d" | jq -e '.code=="COST_BUDGET_EXCEEDED"' >/dev/null
  limits='{"role_max":{"WORKER":1},"role_warn":{}}'
  expected=ADMIT; [ "$p" != stop ] || expected=COST_BUDGET_UNOBSERVED
  _cost_budget_evaluate "$limits" "$p" WORKER model high case "$d" | jq -e --arg want "$expected" '.code==$want and (if $want=="ADMIT" then (.warnings|length)>0 else true end)' >/dev/null
done
usage_summary "$d/usage.jsonl" | jq -e '.invocations==1 and .estimated_cost_usd==0.75 and .incomplete_invocations==1 and .cost_unknown_invocations==1 and .partial_cost_invocations==1 and .advisor_requests==1 and .cost_unknown_reasons.CACHE_TTL_SPLIT_MISSING==1' >/dev/null
echo '[SMOKE PASS] Advisor known spend, partial costs and warn/stop'

# Policy uses a main-only estimate; adding Advisor spend must not change rotation.
source "$lib/../worker-session.sh"
WORK_DIR="$d"
unit_ids() { printf '%s\n' a b c; }
unit_done_valid() { [ "$1" != c ]; }
fixture='{"role":"WORKER","backend":"claude_native","model":"claude-opus-5-5","worker_generation":1,"unit_id":"a","invocation_id":"main","context_first_turn":1000,"context_last_turn":2000,"input_uncached":5,"cache_read":1000,"cache_write":100,"output":50}'
for advisor in 0 0.24; do
  jq -nc --argjson row "$fixture" --argjson advisor "$advisor" '
      (0.00172) as $cost
      | $row + {estimated_cost_usd:($cost+$advisor), usage_breakdown:{main_pricing_complete:true,
        main_priced_model:$row.model, main_estimated_cost_usd:$cost, advisor_estimated_cost_usd:$advisor}},
        ($row | .unit_id="b" | .invocation_id="latest" | .context_first_turn=null | .context_last_turn=100000)' > "$d/usage.jsonl"
  WORKER_SESSION_ROTATE_MIN_CALLS=1 worker_rotation_cost_decision b 1 |
    jq -e '.rotate and ((.inputs.p_write - 5)|fabs)<1e-9' >/dev/null
done
jq -c 'if .unit_id=="a" then .usage_breakdown.main_pricing_complete=false else . end' "$d/usage.jsonl" > "$d/incomplete"
mv "$d/incomplete" "$d/usage.jsonl"
WORKER_SESSION_ROTATE_MIN_CALLS=1 worker_rotation_cost_decision b 1 |
  jq -e '.rotate==false and (.inputs.missing | index("split"))!=null' >/dev/null

# Preserve observed Advisor counters even when another counter or price is unknown.
for missing in false true; do
  jq -nc --argjson missing "$missing" '
    {usage:{api_requests:1,requests:[{model:"claude-opus-5-5",usage:{
      input_tokens:0,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0,
      iterations:[{type:"message",input_tokens:0,output_tokens:0,cache_read_input_tokens:0,cache_creation_input_tokens:0},
        ({type:"advisor_message",model:"claude-fable-5-2",input_tokens:1000,output_tokens:300,
          cache_read_input_tokens:0,cache_creation_input_tokens:0} | if $missing then del(.output_tokens) else . end)]}}]}}' > "$d/cap.json"
  claude_native_detailed_cost "$d/cap.json" |
    jq -c '{invocation_id:"a",cli:"claude_native",model:"claude-opus-5-5",estimated_cost_usd,
            usage_observation_status:.check.status,num_turns:.usage.api_requests, output:.usage.output_tokens,usage_breakdown:.breakdown, context_peak:100000,context_compactions:1,compaction_pre_tokens:120000}' > "$d/usage.jsonl"
  usage_summary "$d/usage.jsonl" | jq -e --argjson missing "$missing" '
    .by_model["claude-fable-5-2"] as $m
    | .output==0 and $m.advisor_tokens.input==1000 and
    .by_model["claude-opus-5-5"].context_peak_max==100000 and
    $m.context_peak_max==null and $m.context_compactions==null and $m.compaction_pre_tokens_max==null and
    (if $missing then $m.advisor_tokens.output==null and $m.known_advisor_estimated_cost_usd==null
        and $m.cost_unknown_reasons.USAGE_FIELDS_INCOMPLETE==1
     else $m.output==300 and $m.advisor_tokens.output==300 and
       (($m.known_advisor_estimated_cost_usd-0.020)|fabs)<1e-12 end)' >/dev/null
done

# Reports must differentiate actual zero, no observed money and a partial estimate.
printf "%s\n" "{}" > "$d/parent-usage.jsonl"
for mode in missing zero partial; do
  parent_usage_summary() {
    jq -nc --arg mode "$mode" '
      {main_orchestrator:{status:(if $mode=="zero" then "observed" else "partial" end),
       attributed:{requests:1,total_estimated_cost_usd:(if $mode=="partial" then 2 else 0 end),
       known_cost_requests:(if $mode=="missing" then 0 else 1 end),
       cost_unknown_requests_including_auxiliary:(if $mode=="zero" then 0 else 1 end)}}}'
  }
  case "$mode" in missing) want='추정 미확인(요청';; zero) want='추정 $0(요청';; partial) want='추정 $2(요청 1건, partial · 부분 집계';; esac
  [[ "$(usage_cost_report_line "$d/usage.jsonl")" == *"$want"* ]]
done
echo '[SMOKE PASS] Advisor stays out of rotation; known counters and partial parent estimates stay visible'
