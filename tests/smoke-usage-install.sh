#!/usr/bin/env bash
# =============================================================
# 스모크: 조립한 버전이 새 사용량 집계 모듈을 싣고 작업 트리와 같은 결과를 내는지. 모델 호출 없음 — 임시 HOME·FEATURE_SKILL_HOME·CLAUDE_CONFIG_DIR 와 합성 전사
# 파일 경로: tests/smoke-usage-install.sh
# 사용법: bash tests/run-smokes.sh smoke-usage-install
#
#   I1(TST-012). 버전에 usage-evidence.jq·native-usage.jq·usage-collect.sh·explore-usage.sh 가 작업 트리와 같은 내용으로 있고 release_verify 를 통과한다
#   I2(TST-012). 그 버전의 라이브러리로 수집한 Explore 원장·구간 요금·요약이 기대값이고 작업 트리의 결과와 같다. 재수집은 전사를 열지 않고, 실행이 버전을 바꾸지 않는다
# =============================================================
set -u
export TZ=UTC
unset CLAUDE_CODE_SESSION_ID CLAUDE_PROJECT_DIR WORK_DIR
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-usage-install-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
want() { [ "$2" = "$3" ] || fail "$1: 실제 $2 / 기대 $3"; }
shared_layout_home "$TMP" || fail "격리 홈 생성 실패"

# ===== I1 =====
SOURCE_LIB="$PROJECT_SRC/.claude/skills/feature/scripts/lib"
VERSION="$(shared_layout_version "$FEATURE_SKILL_HOME")" || fail "버전 조립 실패"
release_verify "$VERSION" || fail "I1: release_verify 실패: $RELEASE_DETAIL"
for module in usage-evidence.jq native-usage.jq usage-collect.sh explore-usage.sh; do
  cmp -s "$SOURCE_LIB/$module" "$VERSION/scripts/lib/$module" || fail "I1: 버전의 $module 이 없거나 작업 트리와 다름"
  jq -e --arg p "scripts/lib/$module" 'any(.files[]; .path == $p)' "$VERSION/release-manifest.json" >/dev/null || fail "I1: manifest 에 $module 이 없음"
done
pass "I1(TST-012): 버전이 새 모듈 네 개를 싣고 release_verify 통과"

# ===== 합성 전사 =====
PROJ="$CLAUDE_CONFIG_DIR/projects/p"; REPO="$TMP/app"; FA="$REPO-feature-fa"; WD="$FA/.agent-work"; FA_FILE="$FA/src/a.sh"
mkdir -p "$PROJ" "$REPO"
(cd "$REPO" && git init -q -b main && printf '.agent-work/\n' > .gitignore && git add -A && git -c user.email=s@t -c user.name=s commit -qm base \
  && git worktree add -q -b feature/fa "$FA") || fail "저장소 초기화 실패"
mkdir -p "$WD/native-agent/requests"
echo '{"feature":"fa"}' > "$WD/feature.json"
for sid in sess-1 sess-2 sess-price; do jq -nc --arg s "$sid" '{session_id:$s, kind:"run", started_at:"2026-01-01T00:00:00Z"}'; done > "$WD/parent-sessions.jsonl"

U_LOW='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":100,"output_tokens":20,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":0}}'
U_HIGH='{"input_tokens":1,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0,"output_tokens":100,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0}}'
assistant() { # session message-id content usage model [agent-id]
  jq -nc --arg s "$1" --arg id "$2" --argjson c "$3" --argjson u "$4" --arg m "$5" --arg a "${6:-}" --arg cwd "$REPO" '{type:"assistant", isSidechain:($a != ""), sessionId:$s, cwd:$cwd,
    timestamp:"2026-01-01T00:00:00Z", message:{id:$id, role:"assistant", model:$m, content:$c, usage:$u}} + (if $a == "" then {} else {agentId:$a} end)'
}
read_block() { jq -nc --arg id "$1" --arg p "$2" '{type:"tool_use", id:$id, name:"Read", input:{file_path:$p}}'; }
launch() { # session tool-use-id agent-id type [추가 블록] — 부모의 Agent 호출과 결과
  assistant "$1" "p-$2" "$(jq -nc --arg id "$2" --arg t "$4" --argjson x "${5:-null}" '[$x // empty, {type:"tool_use", id:$id, name:"Agent", input:{subagent_type:$t}}]')" "$U_LOW" claude-opus-5-5
  jq -nc --arg s "$1" --arg id "$2" --arg a "$3" '{type:"user", isSidechain:false, sessionId:$s, message:{role:"user", content:[{type:"tool_result", tool_use_id:$id, content:"ok"}]},
    toolUseResult:(if $a == "" then "Error" else {status:"async_launched", agentId:$a} end)}'
}
agent() { # session agent meta 의 tool-use-id [type]
  mkdir -p "$PROJ/$1/subagents"
  jq -nc --arg t "${4:-Explore}" --arg id "$3" '{agentType:$t, toolUseId:$id}' > "$PROJ/$1/subagents/agent-$2.meta.json"
  jq -nc --arg s "$1" --arg a "$2" '{type:"user", isSidechain:true, sessionId:$s, agentId:$a, message:{role:"user", content:"go"}}' > "$PROJ/$1/subagents/agent-$2.jsonl"
}
say() { # session agent message-id path(빈 값이면 text 만) [usage] [model]
  local content='[{"type":"text","text":"-"}]'
  [ -z "$4" ] || content="[$(read_block "t-$2-$3" "$4")]"
  assistant "$1" "$3" "$content" "${5:-$U_LOW}" "${6:-claude-haiku-5-5}" "$2" >> "$PROJ/$1/subagents/agent-$2.jsonl"
}

# AC-004: 연결된 Explore, 러너 자식, 다른 세션, meta 없음·충돌·연결 없음, 증거 없음, 다른 저장소, 두 저장소를 함께 읽은 Explore
{
  launch sess-1 tu-a a1 Explore; launch sess-1 tu-w w1 feature-worker; launch sess-1 tu-miss amiss Explore; launch sess-1 tu-conf aconf Explore
  launch sess-1 tu-none anone Explore "$(read_block tu-pr "$FA_FILE")"; launch sess-1 tu-other aother Explore; launch sess-1 tu-mix amix Explore; launch sess-1 tu-err '' Explore
} > "$PROJ/sess-1.jsonl"
launch sess-2 tu-b w1 Explore > "$PROJ/sess-2.jsonl"
launch sess-x tu-x ax Explore > "$PROJ/sess-x.jsonl"
OTHER_FILE="$TMP/other-feature-fb/src/x.sh"
agent sess-1 a1 tu-a; say sess-1 a1 e1 ""; say sess-1 a1 e1 "$FA_FILE"; say sess-1 a1 e1 "$FA_FILE"; say sess-1 a1 k1 ""; say sess-1 a1 p-tu-a ""
agent sess-2 w1 tu-b; say sess-2 w1 e1 "$FA_FILE"; say sess-2 w1 e2 "" "$U_HIGH"
agent sess-1 w1 tu-w feature-worker; say sess-1 w1 k1 "$FA_FILE"
agent sess-1 aconf tu-elsewhere; say sess-1 aconf c1 "$FA_FILE"
agent sess-1 anone tu-none; say sess-1 anone n1 ""
agent sess-1 aother tu-other; say sess-1 aother o1 "$OTHER_FILE"
agent sess-1 amix tu-mix; say sess-1 amix x1 "$FA_FILE"; say sess-1 amix x2 "$OTHER_FILE" "$U_LOW" claude-unlisted-1
agent sess-1 aunl tu-nobody; say sess-1 aunl u1 "$FA_FILE"
agent sess-x ax tu-x; say sess-x ax z1 "$FA_FILE"
jq -nc --arg tp "$PROJ/sess-1.jsonl" '{request_id:"req-w", dispatch_attempt:{tool_use_id:"tu-w", session_id:"sess-1", transcript_path:$tp, at:"2026-01-01T00:00:00Z"}}' > "$WD/native-agent/requests/req-w.json"
jq -nc '{invocation_id:"inv-w", backend:"claude_native", cli:"claude_native", role:"WORKER", request_id:"req-w", agent_id:"w1", parent_session_id:"sess-1", estimated_cost_usd:0.5, usage_observation_status:"transcript"}' > "$WD/usage.jsonl"
jq -nc '{request_id:"req-w", invocation_id:"inv-w", outcome:"accepted", message_ids:["k1"]}' > "$WD/native-agent/usage-reobservations.jsonl"

# AC-005: 구간 경계 앞·같음·뒤, Opus Advisor, 다중 iteration, 미등록 모델, 불완전 usage
jq -nc '
  def u($in; $read; $w5; $w1; $out): {input_tokens:$in, cache_read_input_tokens:$read, cache_creation_input_tokens:($w5 + $w1), output_tokens:$out,
    cache_creation:{ephemeral_5m_input_tokens:$w5, ephemeral_1h_input_tokens:$w1}};
  def msg: . + {type:"message"};
  "claude-haiku-5-5" as $h
  | {id:"below", model:$h, usage:u(9999; 60000; 20000; 10000; 1000)},
    {id:"at", model:$h, usage:u(10000; 60000; 20000; 10000; 1000)},
    {id:"above", model:$h, usage:u(10001; 60000; 20000; 10000; 1000)},
    {id:"advised", model:$h, usage:(u(1000; 0; 0; 0; 100) | . + {iterations:[msg, (u(2000; 0; 0; 0; 300) + {type:"advisor_message", model:"claude-opus-5-5"})]})},
    {id:"multi", model:$h, usage:(u(1000; 0; 0; 0; 100) + {iterations:[range(0;2) | u(500; 0; 0; 0; 50) | msg]})},
    {id:"unregistered", model:"claude-unregistered-1", usage:u(1000; 0; 0; 0; 100)},
    {id:"incomplete", model:$h, usage:(u(1000; 0; 0; 0; 100) | del(.output_tokens))}' > "$TMP/requests.jsonl"
while IFS= read -r request; do
  id="$(jq -r .id <<< "$request")"
  assistant sess-price "$id" "[$(read_block "tp-$id" "$FA_FILE")]" "$(jq -c .usage <<< "$request")" "$(jq -r .model <<< "$request")"
done < "$TMP/requests.jsonl" > "$PROJ/sess-price.jsonl"
jq -sc '{agent_id:"agent-1", session_id:"sess-price", usage:{api_requests:length, requests:map({model, usage})}}' "$TMP/requests.jsonl" > "$TMP/capture.json"

# ===== I2 =====
# 단독 도구 scripts/parent-usage.sh 가 읽는 라이브러리를 lib 디렉터리 하나에서만 읽어 수집·요약·환산한다. 결과에서 관측 시각만 뺀다
cat > "$TMP/observe.sh" <<'OBSERVE'
set -euo pipefail
lib="$1"; worktree="$2"; wd="$3"; capture="$4"
WORK_DIR=.agent-work
for module in telemetry parent-usage usage-collect explore-usage; do source "$lib/$module.sh"; done
first="$(usage_collect "$worktree" "$wd")"
second="$(usage_collect "$worktree" "$wd")"
summary="$(usage_summary "$wd/usage.jsonl" "$wd")"
native="$(claude_native_detailed_cost "$capture")"
synthetic="$(jq -c -L "$lib" 'include "claude-usage";
  {kind:"tiered", basis:"synthetic", threshold_prompt_tokens:100000, low:{input:1, cache_read:2, cache_write_5m:3, cache_write_1h:4, output:5},
   high:{input:10, cache_read:20, cache_write_5m:30, cache_write_1h:40, output:50}} as $rate
  | [.usage.requests[:3][] | claude_usage_parts(.model; .usage)[0] | claude_rate_cost($rate)]' "$capture")"
printf '%s\n' "$first" "$second" "$summary" "$native" "$synthetic" | jq -n --slurpfile parent "$wd/parent-usage.jsonl" --slurpfile explore "$wd/explore-usage.jsonl" '
  {first: input, second: input, summary: input, native: input, synthetic: input, parent: $parent, explore: $explore}
  | walk(if type == "object" then del(.observed_at, .collected_at) else . end)'
OBSERVE
observe() { # 이름 lib
  cp -R "$WD" "$TMP/wd" && bash "$TMP/observe.sh" "$2" "$FA" "$TMP/wd" "$TMP/capture.json" > "$TMP/$1.json" 2> "$TMP/$1.err" || fail "I2: $1 의 수집 실패: $(tail -5 "$TMP/$1.err")"
  mv "$TMP/wd" "$TMP/wd-$1" # 결과에 원장 경로가 들어가므로 두 실행이 같은 경로를 쓴다
}
observe source "$SOURCE_LIB"
observe version "$VERSION/scripts/lib"
got() { jq -c "def tenths: . * 10000000 | round; $1" "$TMP/version.json"; } # tenths = 0.1 마이크로달러 단위
want "I2 Explore 상태별 수" "$(got '.summary.explore.agents')" '{"linked":5,"feature":2,"shared":1,"unattributed":2,"agent_id_missing":1,"transcript_missing":1,"id_conflict":1,"unlinked":1,"child_excluded":1,"child_recorded_requests":1,"duplicate_requests":1}'
want "I2 Explore 귀속" "$(got '.summary.explore.attributed | [.agents, .requests, .input_uncached, .cache_read, .cache_write, .output, .cost_unknown_requests, (.confirmed_cost_usd | tenths)]')" '[2,3,21,102000,200,140,0,53175]'
want "I2 재수집" "$(got '[.first.explore.read, .second.explore.read, .second.explore.skipped, .second.explore.appended]')" '[5,0,5,0]'
want "I2 구간 요금" "$(got '[.parent[] | select(.session_id == "sess-price") | [.message_id, .pricing_tier, (.estimated_cost_usd | if . == null then null else tenths end), .usage_error]]')" \
  '[["below","low",65999,null],["at","low",66000,null],["above","high",330005,null],["advised","low",1500,null],["multi",null,null,"PRICING_TIER_ITERATIONS_UNVERIFIED"],["unregistered",null,null,"PRICING_MODEL_UNKNOWN"],["incomplete",null,null,"USAGE_FIELDS_INCOMPLETE"]]'
want "I2 native 환산" "$(got '[(.native.estimated_cost_usd | tenths), .native.check.status, .native.breakdown.unknown_components]')" '[603504,"partial",3]'
want "I2 합성 요금표" "$(got '[.synthetic[] | [.tier, (.cost | tenths)]]')" '[["low",2349990],["low",2350000],["high",23500100]]'
want "I2 합계" "$(got '.summary.feature_total | [.complete, (.incomplete_reasons | index("parent_cost_unknown") != null)]')" '[false,true]'
cmp -s "$TMP/source.json" "$TMP/version.json" || fail "I2: 버전과 작업 트리의 결과가 다름: $(diff "$TMP/source.json" "$TMP/version.json" | head -10)"
release_verify "$VERSION" || fail "I2: 실행 뒤 버전이 바뀜: $RELEASE_DETAIL"
pass "I2(TST-012): 버전의 Explore 원장·구간 요금·요약이 기대값이고 작업 트리와 같다"
