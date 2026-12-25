#!/usr/bin/env bash
# =============================================================
# 스모크: Claude 요청별 단일·구간 요금(scripts/lib/telemetry.sh · claude-usage.jq · parent-usage.sh). 모델 호출 없음.
# 파일 경로: tests/smoke-usage-pricing.sh
# 사용법: bash tests/smoke-usage-pricing.sh
#
#   T1. 합성 구간 요금표: 경계 이하·같음·초과, TTL 별 캐시 쓰기, 구간을 정할 수 없는 Advisor·다중 iteration
#   T2. 실제 요금표로 부모 전사 환산: 요청별 금액·구간·사유, 합계는 partial, 단일 요금 행의 usage_sha 는 구간 요금 도입 전과 같다
#   T3. 같은 요청의 native 캡처 환산: 금액·사유·토큰·usage 행의 pricing_basis, 합계는 부분 집계
#   T4. 집계 캡처와 세션 교체 판단은 구간 요금 모델을 가격 없음으로 다룬다
# =============================================================
set -euo pipefail
export TZ=UTC
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/.claude/skills/feature/scripts/lib"
source "$lib/telemetry.sh"
source "$lib/parent-usage.sh"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
export CLAUDE_CONFIG_DIR="$d/claude"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# ===== T1 =====
jq -nc -L "$lib" 'include "claude-usage";
  {kind:"tiered", basis:"synthetic", threshold_prompt_tokens:100,
   low:{input:1, cache_read:10, cache_write_5m:100, cache_write_1h:1000, output:10000},
   high:{input:2, cache_read:20, cache_write_5m:200, cache_write_1h:2000, output:20000}} as $rate
  | def usage($in): {input_tokens:$in, cache_read_input_tokens:20, cache_creation_input_tokens:30, output_tokens:500,
      cache_creation:{ephemeral_5m_input_tokens:10, ephemeral_1h_input_tokens:20}};
    def main($u): claude_usage_parts("synthetic"; $u)[0] | claude_rate_cost($rate);
  {below: main(usage(49)), at: main(usage(50)), above: main(usage(51)),
   one: main(usage(50) + {iterations:[usage(50) + {type:"message"}]}),
   two: main(usage(100) + {cache_read_input_tokens:40, cache_creation_input_tokens:60, output_tokens:1000,
     cache_creation:{ephemeral_5m_input_tokens:20, ephemeral_1h_input_tokens:40}, iterations:[range(0;2) | usage(50) + {type:"message"}]}),
   advisor: (claude_usage_parts("main"; usage(1) + {iterations:[usage(1) + {type:"message"}, usage(1) + {type:"advisor_message", model:"synthetic"}]})[1]
     | claude_rate_cost($rate))}' > "$d/synthetic.json"
jq -e 'def close($micro): (. * 1000000 - $micro | fabs) < 1e-6;
  (.below | .tier == "low" and .error == null and (.cost | close(5021249)))
  and (.at | .tier == "low" and (.cost | close(5021250)))
  and (.above | .tier == "high" and (.cost | close(10042502)))
  and .one == .at
  and .two == {cost:null, tier:null, error:"PRICING_TIER_ITERATIONS_UNVERIFIED"}
  and .advisor == {cost:null, tier:null, error:"PRICING_TIER_ADVISOR_UNVERIFIED"}' "$d/synthetic.json" >/dev/null || fail "T1: 합성 구간 요금 불일치: $(cat "$d/synthetic.json")"
pass "T1: 합성 구간 요금표의 경계·TTL·구간 미확인 사유"

# ===== 요청 fixture =====
jq -nc '
  def u($in; $read; $w5; $w1; $out): {input_tokens:$in, cache_read_input_tokens:$read, cache_creation_input_tokens:($w5 + $w1), output_tokens:$out,
    cache_creation:{ephemeral_5m_input_tokens:$w5, ephemeral_1h_input_tokens:$w1}};
  def msg: . + {type:"message"};
  def adv($m): . + {type:"advisor_message", model:$m};
  "claude-haiku-5-5" as $h | "claude-opus-5-5" as $o
  | [{id:"below", model:$h, usage:u(9999; 60000; 20000; 10000; 1000)},
     {id:"at", model:$h, usage:u(10000; 60000; 20000; 10000; 1000)},
     {id:"above", model:$h, usage:u(10001; 60000; 20000; 10000; 1000)},
     {id:"advised", model:$h, usage:(u(1000; 0; 0; 0; 100) | . + {iterations:[msg, (u(2000; 0; 0; 0; 300) | adv($o))]})},
     {id:"multi", model:$h, usage:(u(1000; 0; 0; 0; 100) + {iterations:[range(0;2) | u(500; 0; 0; 0; 50) | msg]})},
     {id:"tiered_advisor", model:$o, usage:(u(1000; 0; 0; 0; 100) | . + {iterations:[msg, (u(700; 0; 0; 0; 70) | adv($h))]})},
     {id:"unregistered", model:"claude-unregistered-1", usage:u(1000; 0; 0; 0; 100)},
     {id:"incomplete", model:$h, usage:(u(1000; 0; 0; 0; 100) | del(.output_tokens))}]' > "$d/requests.json"
transcript() { # requests.json → 전사
  jq -c '.[] | {type:"assistant", isSidechain:false, timestamp:"2026-01-01T00:00:00Z", requestId:("req_" + .id), version:"9.9.9",
    message:{id, model, role:"assistant", usage, content:[{type:"tool_use", id:("tu_" + .id), name:"Agent", input:{}}]}}' "$1"
}
capture() { # requests.json → native 캡처
  jq -c '{agent_id:"agent-1", session_id:"sess-main", usage:{api_requests:length, requests:map({model, usage})}}' "$1"
}

# ===== T2 =====
jq -c '{features:[], dispatch:(map({key:("tu_" + .id), value:"fa"}) | from_entries)}' "$d/requests.json" > "$d/fm.json"
transcript "$d/requests.json" > "$d/parent.jsonl"
parent_usage_rows "$d/parent.jsonl" sess-1 "$d/fm.json" > "$d/rows.jsonl" || fail "T2: 행 생성 실패"
jq -se 'def close($micro): (. * 1000000 - $micro | fabs) < 1e-6;
  "anthropic-api-standard-2026-12-24" as $tiered | (map({key:.message_id, value:.}) | from_entries) as $r
  | def priced($tier; $micro): .cost_kind == "estimated" and .pricing_tier == $tier and .pricing_basis == $tiered and (.estimated_cost_usd | close($micro));
    def unknown($why): .cost_kind == "unknown" and .estimated_cost_usd == null and .pricing_tier == null and .pricing_basis == null and .usage_error == $why and .input_uncached == 1000;
  length == 8
  and ($r.below | priced("low"; 6599.9)) and ($r.at | priced("low"; 6600)) and ($r.above | priced("high"; 33000.5))
  and ($r.advised | priced("low"; 150) and .side_iterations.advisor_count == 1 and (.side_iterations.estimated_cost_usd | close(14000)))
  and ($r.multi | unknown("PRICING_TIER_ITERATIONS_UNVERIFIED") and .output == 100)
  and ($r.tiered_advisor | (.estimated_cost_usd | close(6000)) and .pricing_tier == null and .pricing_basis == "anthropic-api-standard-2026-11-24"
       and .side_iterations.unknown_reasons == ["PRICING_TIER_ADVISOR_UNVERIFIED"] and .side_iterations.input_uncached == 700 and .side_iterations.output == 70)
  and ($r.unregistered | unknown("PRICING_MODEL_UNKNOWN") and .output == 100)
  and ($r.incomplete | unknown("USAGE_FIELDS_INCOMPLETE") and .output == null)' "$d/rows.jsonl" >/dev/null \
  || fail "T2: 요청별 환산 불일치: $(jq -c '{message_id,estimated_cost_usd,cost_kind,pricing_tier,pricing_basis,usage_error,side_iterations}' "$d/rows.jsonl")"
: > "$d/bound.jsonl"
_parent_usage_aggregate fa "$d/rows.jsonl" "$d/bound.jsonl" '{}' smoke | jq -e '.main_orchestrator | .status == "partial" and (.attributed
  | .requests == 8 and .known_cost_requests == 5 and .cost_unknown_requests_including_auxiliary == 4
    and (.total_estimated_cost_usd * 1000000 - 66350.4 | fabs) < 1e-6)' >/dev/null || fail "T2: 피처 합계가 요청별 금액의 합·partial 이 아님"
jq -nc '{input_tokens:157, output_tokens:4003, cache_read_input_tokens:99263, cache_creation_input_tokens:3807,
    cache_creation:{ephemeral_5m_input_tokens:2671, ephemeral_1h_input_tokens:1136}} as $u
  | [{id:"flat", model:"claude-opus-5-5", usage:$u},
     {id:"flat_advised", model:"claude-sonnet-5", usage:($u + {iterations:[$u + {type:"message"},
       {type:"advisor_message", model:"claude-fable-5-2", input_tokens:475531, output_tokens:16654, cache_read_input_tokens:0, cache_creation_input_tokens:0}]})}]' > "$d/flat.json"
transcript "$d/flat.json" > "$d/flat.jsonl"
flat_sha="$(parent_usage_rows "$d/flat.jsonl" sess-1 "$d/fm.json" | jq -r '.usage_sha')"
[ "$flat_sha" = "68ea39fcea849b7b75f7de61a515680885e661475c9594029b64379e0f9636b9
06ca2c003fc980954f64d5dc1cbd643a3e1f13bc1f5aa6ff930e48abe4cd63f0" ] || fail "T2: 단일 요금 행의 usage_sha 가 바뀜: $flat_sha"
pass "T2: 부모 요청별 구간 환산·부분 합계·단일 요금 행 usage_sha 유지"

# ===== T3 =====
capture "$d/requests.json" > "$d/cap.json"
claude_native_detailed_cost "$d/cap.json" > "$d/native.json"
jq -e 'def close($micro): (. * 1000000 - $micro | fabs) < 1e-6;
  (.estimated_cost_usd | close(66350.4)) and .check.status == "partial"
  and .pricing_basis == "anthropic-api-standard-2026-11-24+anthropic-api-standard-2026-12-24"
  and (.breakdown | .api_requests == 8 and .unknown_components == 4 and .main_pricing_complete == false and (.advisor_estimated_cost_usd | close(14000))
    and .reasons == {PRICING_MODEL_UNREGISTERED:1, PRICING_TIER_ADVISOR_UNVERIFIED:1, PRICING_TIER_ITERATIONS_UNVERIFIED:1, USAGE_FIELDS_INCOMPLETE:1}
    and (.by_model | map({key:.model, value:.}) | from_entries
      | (.["claude-haiku-5-5"] | .main_requests == 6 and .advisor_requests == 1 and .advisor_tokens.input == 700 and (.estimated_cost_usd | close(46350.4)))
        and (.["claude-unregistered-1"] | .estimated_cost_usd == null and .main_tokens.input == 1000 and .main_tokens.output == 100)))' "$d/native.json" >/dev/null \
  || fail "T3: native 환산 불일치: $(cat "$d/native.json")"
# 요청 하나는 각각 구간 안이지만 합계는 경계를 넘는다 — 합계로 구간을 고르지 않는다
jq -c '[.[] | select(.id == "at" or .id == "below")]' "$d/requests.json" > "$d/low.json"
capture "$d/low.json" > "$d/low-cap.json"
(
  source "$root/.claude/skills/feature/scripts/native-agent-bridge.sh"
  WORK_DIR="$d/native"; mkdir -p "$WORK_DIR"
  native_request_field() { printf ''; }
  native_capture_file() { printf '%s' "$d/low-cap.json"; }
  native_log_usage REVIEWER claude-haiku-5-5 low inv-low 0 ''
  native_capture_file() { printf '%s' "$d/cap.json"; }
  native_log_usage REVIEWER claude-haiku-5-5 mixed inv-mixed 0 ''
) || fail "T3: usage 행 기록 실패"
jq -se '(.[0] | .cost_kind == "estimated" and .pricing_basis == "anthropic-api-standard-2026-12-24" and (.estimated_cost_usd * 1000000 - 13199.9 | fabs) < 1e-6)
  and (.[1].pricing_basis == "anthropic-api-standard-2026-11-24+anthropic-api-standard-2026-12-24")' "$d/native/usage.jsonl" >/dev/null \
  || fail "T3: usage 행의 금액·pricing_basis 불일치: $(cat "$d/native/usage.jsonl")"
usage_summary "$d/native/usage.jsonl" | jq -e '.partial_cost_invocations == 1 and .cost_unknown_invocations == 1 and .cost_unknown_reasons.PRICING_TIER_ITERATIONS_UNVERIFIED == 1' >/dev/null \
  || fail "T3: 미확인 구성이 있는 호출이 부분 집계가 아님"
pass "T3: native 요청별 환산·pricing_basis·부분 집계"

# ===== T4 =====
haiku="$(claude_model_pricing claude-haiku-5-5)"
aggregate='{"input_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":10}'
jq -e '. == {estimated_cost_usd:null, assumptions:"요청별 프롬프트 길이가 없는 집계 캡처라 구간 요금을 정할 수 없다"}' <<< "$(claude_native_estimate_cost "$aggregate" "$haiku")" >/dev/null \
  || fail "T4: 집계 캡처를 구간 요금으로 추정함"
source "$lib/../worker-session.sh"
WORK_DIR="$d/rotation"; mkdir -p "$WORK_DIR"
unit_ids() { printf '%s\n' a b c; }
unit_done_valid() { [ "$1" != c ]; }
jq -nc '{role:"WORKER", backend:"claude_native", model:"claude-haiku-5-5", worker_generation:1, unit_id:"a", invocation_id:"i1", context_first_turn:1000, context_last_turn:2000,
    input_uncached:5, cache_read:1000, cache_write:100, output:50, estimated_cost_usd:0.0000480}
  | ., (.unit_id = "b" | .invocation_id = "i2" | .context_first_turn = null | .context_last_turn = 500000)' > "$WORK_DIR/usage.jsonl"
WORKER_SESSION_ROTATE_MIN_CALLS=1 worker_rotation_cost_decision b 1 > "$d/decision.json" || fail "T4: 세션 교체 판단 실패"
jq -e '.rotate == false and (.inputs.missing | index("price")) != null and .inputs.pricing_basis == null' "$d/decision.json" >/dev/null || fail "T4: 구간 요금 모델이 가격 없음으로 판단되지 않음: $(cat "$d/decision.json")"
pass "T4: 집계 캡처·세션 교체 판단의 구간 요금 처리"
echo "[SMOKE DONE] tests/smoke-usage-pricing.sh"
