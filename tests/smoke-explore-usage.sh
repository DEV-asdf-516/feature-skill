#!/usr/bin/env bash
# =============================================================
# 스모크: 결속된 부모 세션이 직접 띄운 Explore 의 사용량(scripts/lib/explore-usage.sh). 모델 호출 없음 — 합성 전사와 임시 저장소·CLAUDE_CONFIG_DIR, 진입점은 usage_collect 와 usage_summary.
# 파일 경로: tests/smoke-explore-usage.sh
# 사용법: bash tests/smoke-explore-usage.sh
#
#   X1(TST-007). 호출·결과·meta 가 맞는 Explore 만 연결하고 귀속·제외·중복을 각각 한 번 센다. 늦게 온 자식 관측도 반영한다. 두 번째 수집은 0행·전사 0개
#   X2(TST-007). 부모 귀속이 나중에 바뀌면 전사를 다시 열지 않고 귀속만 고친다. 늘거나 잘리거나 사라진 전사는 확인액을 잃지 않고 사유를 남긴다
#   X3(TST-011). 큰 전사의 첫 수집과 변경 없는 재수집 — 전사 읽기 수와 시간을 출력한다
#   X4(TST-007). tool_result 가 둘인 레코드의 agentId 는 어느 호출의 것인지 알 수 없어 잇지 않는다
# =============================================================
set -u
export TZ=UTC WORK_DIR=.agent-work
unset CLAUDE_CODE_SESSION_ID
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/skills/feature/scripts/lib"
source "$LIB/telemetry.sh"
source "$LIB/parent-usage.sh"
source "$LIB/usage-collect.sh"
source "$LIB/explore-usage.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export CLAUDE_CONFIG_DIR="$TMP/claude"
PROJ="$CLAUDE_CONFIG_DIR/projects/p"
mkdir -p "$PROJ"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

REPO="$TMP/app"; FA="$REPO-feature-fa"; FB="$REPO-feature-fb"; OFB="$TMP/other-feature-fb"; WD="$FA/.agent-work"
mkdir -p "$REPO"
(cd "$REPO" && git init -q -b main && printf '.agent-work/\n' > .gitignore && git add -A && git -c user.email=s@t -c user.name=s commit -qm base) || fail "저장소 초기화 실패"
for f in fa fb; do
  git -C "$REPO" worktree add -q -b "feature/$f" "$REPO-feature-$f" || fail "worktree 생성 실패"
  mkdir -p "$REPO-feature-$f/.agent-work/native-agent/requests"
  printf '{"feature":"%s"}\n' "$f" > "$REPO-feature-$f/.agent-work/feature.json"
done
bind() { local s; for s in "$@"; do jq -nc --arg s "$s" '{session_id:$s, kind:"run", started_at:"2026-01-01T00:00:00Z"}'; done > "$WD/parent-sessions.jsonl"; }

U_LOW='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":100,"output_tokens":20,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":0}}'
U_HIGH='{"input_tokens":1,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0,"output_tokens":100,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0}}'
assistant() { # session message-id content-json [usage] [model] [agent-id]
  jq -nc --arg s "$1" --arg id "$2" --argjson c "$3" --argjson u "${4:-$U_LOW}" --arg m "${5:-claude-opus-5-5}" --arg a "${6:-}" --arg cwd "$REPO" '{type:"assistant", isSidechain:($a != ""), sessionId:$s, cwd:$cwd,
    timestamp:"2026-01-01T00:00:00Z", message:{id:$id, role:"assistant", model:$m, content:$c, usage:$u}} + (if $a == "" then {} else {agentId:$a} end)'
}
read_block() { jq -nc --arg id "$1" --arg p "$2" '{type:"tool_use", id:$id, name:"Read", input:{file_path:$p}}'; }
launch() { # session tool-use-id agent-id(빈 값이면 id 없는 결과) type [추가 블록] — 부모의 Agent 호출과 결과
  assistant "$1" "p-$2" "$(jq -nc --arg id "$2" --arg t "$4" --argjson x "${5:-null}" '[$x // empty, {type:"tool_use", id:$id, name:"Agent", input:{subagent_type:$t, prompt:"SECRET-PROMPT"}}]')"
  jq -nc --arg s "$1" --arg id "$2" --arg a "$3" '{type:"user", isSidechain:false, sessionId:$s, message:{role:"user", content:[{type:"tool_result", tool_use_id:$id, content:"SECRET-RESULT"}]},
    toolUseResult:(if $a == "" then "Error: SECRET-ERROR" else {status:"async_launched", agentId:$a, prompt:"SECRET-PROMPT"} end)}'
}
agent_file() { printf '%s/%s/subagents/agent-%s.jsonl' "$PROJ" "$1" "$2"; }
prompt() { jq -nc --arg s "$1" --arg a "$2" '{type:"user", isSidechain:true, sessionId:$s, agentId:$a, message:{role:"user", content:"SECRET-PROMPT"}}' > "$(agent_file "$1" "$2")"; }
agent() { # session agent meta 의 tool-use-id [type] — meta 와 새 전사
  mkdir -p "$PROJ/$1/subagents"
  jq -nc --arg t "${4:-Explore}" --arg id "$3" '{agentType:$t, description:"SECRET-DESC", toolUseId:$id}' > "$PROJ/$1/subagents/agent-$2.meta.json"
  prompt "$1" "$2"
}
turn() { # session agent message-id path(빈 값이면 text 만) [usage] [model]
  local c='[{"type":"text","text":"SECRET-TEXT"}]'
  [ -z "$4" ] || c="[$(read_block "t-$2-$3" "$4")]"
  assistant "$1" "$3" "$c" "${5:-$U_LOW}" "${6:-claude-haiku-5-5}" "$2"
}
say() { turn "$@" >> "$(agent_file "$1" "$2")"; }
collect() {
  usage_collect "$FA" "$WD" > /dev/null && jq -e '.explore.failed == false' "$WD/usage-collection.json" >/dev/null || fail "수집 실패: $(cat "$WD/usage-collection.json")"
}
part() { jq -c ".explore | $1" "$WD/usage-collection.json"; }
explore() { usage_summary "$WD/usage.jsonl" | jq -c ".explore | $1"; }
want() { [ "$2" = "$3" ] || fail "$1: 실제 $2 / 기대 $3"; }
reset_ledgers() { : > "$WD/explore-usage.jsonl"; : > "$WD/parent-usage.jsonl"; }
cost='(.confirmed_cost_usd * 10000000 | round)' # 0.1 마이크로달러 단위

# ===== X1 =====
FA_FILE="$FA/src/a.sh"
{
  launch sess-1 tu-a a1 Explore
  launch sess-1 tu-w w1 feature-worker
  launch sess-1 tu-miss amiss Explore
  launch sess-1 tu-conf aconf Explore
  launch sess-1 tu-none anone Explore "$(read_block tu-pr "$FA_FILE")"
  launch sess-1 tu-other aother Explore
  launch sess-1 tu-mix amix Explore
  launch sess-1 tu-err '' Explore
} > "$PROJ/sess-1.jsonl"
launch sess-2 tu-b w1 Explore > "$PROJ/sess-2.jsonl"
launch sess-x tu-x ax Explore > "$PROJ/sess-x.jsonl"
bind sess-1 sess-2
jq -nc --arg tp "$PROJ/sess-1.jsonl" '{request_id:"req-w", dispatch_attempt:{tool_use_id:"tu-w", session_id:"sess-1", transcript_path:$tp, at:"2026-01-01T00:00:00Z"}}' > "$WD/native-agent/requests/req-w.json"
jq -nc '{invocation_id:"inv-w", backend:"claude_native", cli:"claude_native", role:"WORKER", request_id:"req-w", agent_id:"w1", parent_session_id:"sess-1", estimated_cost_usd:0.5, usage_observation_status:"transcript"}' > "$WD/usage.jsonl"

agent sess-1 a1 tu-a
say sess-1 a1 e1 ""; say sess-1 a1 e1 "$FA_FILE"; say sess-1 a1 e1 "$FA_FILE"
say sess-1 a1 k1 ""; say sess-1 a1 p-tu-a ""
agent sess-2 w1 tu-b; say sess-2 w1 e1 "$FA_FILE"; say sess-2 w1 e2 "" "$U_HIGH"
agent sess-1 w1 tu-w feature-worker; say sess-1 w1 k1 "$FA_FILE"
agent sess-1 aconf tu-elsewhere; say sess-1 aconf c1 "$FA_FILE"
agent sess-1 anone tu-none; say sess-1 anone n1 ""
agent sess-1 aother tu-other; say sess-1 aother o1 "$OFB/src/x.sh"
agent sess-1 amix tu-mix; say sess-1 amix x1 "$FA_FILE"; say sess-1 amix x2 "$OFB/src/x.sh" "$U_LOW" claude-unlisted-1
agent sess-1 aunl tu-nobody; say sess-1 aunl u1 "$FA_FILE"
agent sess-x ax tu-x; say sess-x ax z1 "$FA_FILE"

collect
want "X1 자식 관측 전" "$(explore '[.attributed.requests, .agents.child_recorded_requests]')" '[4,0]'
jq -nc '{request_id:"req-w", invocation_id:"inv-w", outcome:"accepted", message_ids:["k1"]}' > "$WD/native-agent/usage-reobservations.jsonl"
want "X1 상태별 수" "$(explore '.agents')" '{"linked":5,"feature":2,"shared":1,"unattributed":2,"agent_id_missing":1,"transcript_missing":1,"id_conflict":1,"unlinked":1,"child_excluded":1,"child_recorded_requests":1,"duplicate_requests":1}'
want "X1 귀속 토큰" "$(explore '.attributed | [.agents, .requests, .input_uncached, .cache_read, .cache_write, .output, .cost_unknown_requests]')" '[2,3,21,102000,200,140,0]'
want "X1 귀속 금액" "$(explore ".attributed | $cost")" 53175
want "X1 공유" "$(explore ".shared | [.agents, .requests, $cost, .cost_unknown_requests, .unknown_reasons]")" '[1,2,335,1,["PRICING_MODEL_UNKNOWN"]]'
want "X1 미귀속" "$(explore ".unattributed | [.agents, .requests, $cost]")" '[2,2,670]'
want "X1 상태" "$(explore '.status')" '"partial"'
usage_summary "$WD/usage.jsonl" | jq -e '.scope == "child_invocations" and .invocations == 1 and .combined_cost_usd_estimate == 0.5' >/dev/null || fail "X1: Explore 가 자식 합계를 바꿈"
jq -se 'all(.[]; .session_id != "sess-x") and ([.[] | select(.row == "request") | .agent_key] | unique) == ["sess-1:a1","sess-1:amix","sess-1:anone","sess-1:aother","sess-2:w1"]' "$WD/explore-usage.jsonl" >/dev/null \
  || fail "X1: 연결되지 않은 전사가 원장에 들어감"
! grep -q SECRET "$WD/explore-usage.jsonl" "$WD/usage-collection.json" || fail "X1: 원장·기록에 본문이 들어감"
lines="$(grep -c . "$WD/explore-usage.jsonl")"
chmod 000 "$(agent_file sess-1 a1)" # 열면 실패한다 — 크기·mtime 은 그대로다
collect
chmod 600 "$(agent_file sess-1 a1)"
want "X1 재수집" "$(part '[.read, .skipped, .appended, (.issues | length)]')" '[0,5,0,0]'
want "X1 원장 줄 수" "$(grep -c . "$WD/explore-usage.jsonl")" "$lines"
pass "X1(TST-007): 연결된 Explore 만 읽고 귀속 2개·요청 3건, 공유·미귀속·누락·충돌·제외·중복은 따로 한 번씩, 재수집은 0행·전사 0개"

# ===== X2 =====
sums() { explore "[.agents.feature, .attributed.requests, (.attributed | $cost), .agents.shared, .status]"; }
bind sess-3
echo '{"request_id":"req-w"}' > "$WD/native-agent/requests/req-w.json" # sess-1 의 결속을 푼다
launch sess-3 tu-c a3 Explore > "$PROJ/sess-3.jsonl"
agent sess-3 a3 tu-c; say sess-3 a3 f1 "$FA_FILE"; say sess-3 a3 f2 ""
reset_ledgers
collect; want "X2 처음" "$(sums)" '[1,2,670,0,"observed"]'
say sess-3 a3 f3 ""; collect
want "X2 늘어난 전사" "$(sums)$(part '[.read, .appended]')" '[1,3,1005,0,"observed"][1,2]'
assistant sess-3 p-tu-c "[$(read_block tu-fb "$FB/src/b.sh")]" >> "$PROJ/sess-3.jsonl"; collect
want "X2 부모 증거 변경" "$(sums)$(part '[.read, .skipped, .appended]')" '[0,0,0,1,"observed"][0,1,4]'
want "X2 공유 금액" "$(explore ".shared | [.requests, $cost]")" '[3,1005]'
launch sess-3 tu-c a3 Explore > "$PROJ/sess-3.jsonl"; collect
want "X2 귀속 복원" "$(sums)" '[1,3,1005,0,"observed"]'
prompt sess-3 a3; say sess-3 a3 f3 ""; collect
want "X2 잘린 전사" "$(sums)$(part '.issues[0].reasons')" '[1,3,1005,0,"partial"]["원장의 요청 2건이 지금 전사에 없음"]'
collect; want "X2 잘린 전사 재수집" "$(sums)$(part '[.read, .appended, (.issues | length)]')" '[1,3,1005,0,"partial"][0,0,1]'
mv "$(agent_file sess-3 a3)" "$TMP/a3.jsonl"; collect
want "X2 사라진 전사" "$(sums)$(part '[.appended, .issues[0].reasons[-1]]')" '[1,3,1005,0,"partial"][0,"이번 수집에서 다시 확인하지 못함(transcript_missing)"]'
turn sess-other a3 g1 "$FA_FILE" > "$(agent_file sess-3 a3)"; collect
want "X2 다른 세션의 전사로 교체" "$(sums)$(part '.outcomes | [.linked, .id_conflict]')" '[1,3,1005,0,"partial"][1,0]'
mv "$PROJ/sess-3.jsonl" "$TMP/sess-3.jsonl"; collect
want "X2 사라진 부모 전사" "$(sums)$(part '.sessions[0].status')" '[1,3,1005,0,"partial"]"unobserved"'
pass "X2(TST-007): 부모 귀속 변경은 전사를 열지 않고 반영, 늘어난 요청만 추가, 잘리거나 사라지거나 바뀐 전사는 확인액 유지·partial"

# ===== X3 =====
bind sess-4
launch sess-4 tu-d a4 Explore > "$PROJ/sess-4.jsonl"
agent sess-4 a4 tu-d
turn sess-4 a4 big "$FA_FILE" | jq -c '. as $r | range(0; 3000) as $i | $r | .message.id = "big\($i)" | .message.content[0].id = "t\($i)" | .pad = ("x" * 1000)' >> "$(agent_file sess-4 a4)"
reset_ledgers
SECONDS=0; collect; t1=$SECONDS; r1="$(part .read)"
want "X3 첫 수집" "$(explore '.attributed.requests')" 3000
before="$(shasum -a 256 < "$WD/explore-usage.jsonl")"
SECONDS=0; collect; t2=$SECONDS; r2="$(part .read)"
want "X3 전사 읽기" "[$r1,$r2]" '[1,0]'
want "X3 원장" "$(shasum -a 256 < "$WD/explore-usage.jsonl")" "$before"
pass "X3(TST-011): 요청 3000건 전사 — 첫 수집 전사 읽기 ${r1}회 ${t1}초, 변경 없는 재수집 ${r2}회 ${t2}초"

# ===== X4 =====
both() { # session 첫 tool-use-id 둘째 tool_use 블록 agent-id — 호출 둘의 결과가 한 레코드, agentId 는 하나
  assistant "$1" "p-$2" "[$(jq -nc --arg id "$2" '{type:"tool_use", id:$id, name:"Agent", input:{subagent_type:"Explore"}}'),$3]"
  jq -nc --arg s "$1" --arg a "$2" --argjson b "$3" --arg g "$4" '{type:"user", isSidechain:false, sessionId:$s, message:{role:"user", content:[{type:"tool_result", tool_use_id:$a}, {type:"tool_result", tool_use_id:$b.id}]},
    toolUseResult:{status:"async_launched", agentId:$g}}'
}
bind sess-5
{
  both sess-5 tu-e "$(jq -nc '{type:"tool_use", id:"tu-f", name:"Agent", input:{subagent_type:"Explore"}}')" a5
  both sess-5 tu-g "$(read_block tu-h "$FA_FILE")" a6
} > "$PROJ/sess-5.jsonl"
agent sess-5 a5 tu-e; say sess-5 a5 h1 "$FA_FILE"
agent sess-5 a6 tu-g; say sess-5 a6 h2 "$FA_FILE"
reset_ledgers
collect
want "X4 모호한 결과" "$(explore '[.agents.linked, .agents.agent_id_missing, .agents.id_conflict, .agents.unlinked, .attributed.requests, .status]')" '[0,3,0,0,0,"partial"]'
jq -se 'all(.[]; .row == "agent")' "$WD/explore-usage.jsonl" >/dev/null || fail "X4: 잇지 못한 전사의 요청이 원장에 들어감"
pass "X4(TST-007): 결과가 둘인 레코드의 agentId 는 어느 호출에도 잇지 않고 agent_id_missing"
