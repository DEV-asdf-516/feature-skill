#!/usr/bin/env bash
# =============================================================
# 스모크: 피처 확인액 하나(usage_summary 의 feature_total)와 그 값을 옮기는 종료 로그·--cost-report·사후 보고서·예산. 모델 호출 0회 — 실제 feature-run.sh·훅, 합성 원장·전사.
# 파일 경로: tests/smoke-feature-total.sh
# 사용법: bash tests/smoke-feature-total.sh
#
#   F1(TST-008). 자식 10 + 부모 귀속 2 + Explore 귀속 3 = 15 USD. 공유 4·미귀속 5·단가 미확인 1건·자식과 겹친 부모 요청 1건은 더하지 않고, 모든 보고가 같은 값·부분 집계를 낸다
#   F2(TST-009). 중단·예산 검사 뒤 중단·완료·재조회에서 두 번 세지 않는다. 그대로인 재조회는 보고서를 바꾸지 않고, 늦은 native 요청은 세 보고에 같은 값으로 반영된다. 동결·읽기 전용은 쓰기 0
#   F3(TST-009). 단가를 모르는 부모 공유·창 안 미귀속 요청 하나만으로 stop 은 COST_BUDGET_UNOBSERVED, warn 은 경고·진행
#   F4(TST-008). 단가 미확인 자식 호출 하나뿐이어도 보고서의 combined_known_cost_usd_estimate 는 feature_total 의 확인액(0, 부분 집계)과 같다
# =============================================================
set -u
export TZ=UTC
unset CLAUDE_CODE_SESSION_ID CLAUDE_PID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC FEATURE_PROJECT_ROOT CONTRACT_FEATURE_ID FEATURE_ID WORK_DIR
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
want() { [ "$2" = "$3" ] || fail "$1: 실제 $2 / 기대 $3"; }
export CLAUDE_CONFIG_DIR="$TMP/claude" CLAUDE_PROJECT_DIR="$TMP/claude-project-dir" FEATURE_NATIVE_REPORT_WAIT_TRIES=1
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p" "$TMP/bin"
for b in claude codex; do printf '%s\n' '#!/usr/bin/env bash' "echo $b >> \"$TMP/model-calls.log\"" 'exit 1' > "$TMP/bin/$b"; chmod +x "$TMP/bin/$b"; done

REPO="$TMP/repo"; SKILL="$REPO/.claude/skills/feature"
mkdir -p "$REPO/.claude/hooks" "$REPO/.claude/skills" "$REPO/src"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$SKILL" && config_fixture_reset "$SKILL/config.sh" || fail "스킬 복사 실패"
config_fixture_set "$SKILL/config.sh" CLAUDE_BACKEND legacy_cli CLAUDE_BIN "$TMP/bin/claude" CODEX_BACKEND legacy_exec CODEX_BIN "$TMP/bin/codex" TEST_CMD true LINT_CMD true
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$REPO/.claude/hooks/" && echo "core rules" > "$REPO/.claude/hooks/core_rules.md" || fail "훅 복사 실패"
printf '.claude/\n.agent-work/\n' > "$REPO/.gitignore"; echo base > "$REPO/src/x.txt"
(cd "$REPO" && git init -q -b main && git add -A && git -c user.email=s@t -c user.name=s commit -qm base) || fail "저장소 초기화 실패"

run() { (cd "$REPO" && bash .claude/skills/feature/scripts/feature-run.sh --feature "$FID" "$@") < /dev/null; }
stop() { # 문서가 없는 피처의 일반 중단(NEED_DOCS)
  local rc=0
  run > "$TMP/run.log" 2>&1 || rc=$?
  [ "$rc" = 3 ] && [ "$(jq -r .status "$WD/run-state.json")" = NEED_DOCS ] || { tail -20 "$TMP/run.log" >&2; fail "중단이 NEED_DOCS(3)가 아님: rc $rc"; }
}
use() { FID="$1"; WT="$REPO-feature-$1"; WD="$WT/.agent-work"; ND="$WD/native-agent"; }
for fn in report_usage_on_exit post_run_report_ensure report_terminal_usage; do sed -n "/^${fn}() {/,/^}/p" "$SKILL/scripts/feature-run.sh" "$SKILL/scripts/run-control.sh"; done > "$TMP/end-functions.sh"
terminal() { # 러너의 완료 보고 함수를 실제 런타임 위에서 부른다 [앞 문장]
  ( cd "$WT" && export WORK_DIR=.agent-work && for m in telemetry parent-usage usage-collect explore-usage runtime; do source "$SKILL/scripts/lib/$m.sh"; done
    ROOT="$WT"; BASELINE_NOTICE="$WD/baseline-notice.json"; log() { printf '%s\n' "$*"; }; baseline_notice_write() { :; }
    eval "$(declare -f parent_usage_collect | sed '1s/parent_usage_collect/real_collect/')"; parent_usage_collect() { echo x >> "$TMP/collects"; real_collect "$@"; }
    source "$SKILL/scripts/post-run-report.sh"; source "$TMP/end-functions.sh"
    eval "${1:-report_terminal_usage}" ) > "$TMP/run.log" 2>&1 || fail "완료 보고 실패: $(cat "$TMP/run.log")"
}
spend() { ( cd "$WT" && export WORK_DIR=.agent-work && for m in telemetry parent-usage usage-collect explore-usage cost-budget; do source "$SKILL/scripts/lib/$m.sh"; done; PROJECT_ROOT="$WT"; cost_budget_spend "$WD" "$@" ); }
budget() { # limits policy role → RC, $TMP/budget.out, $TMP/budget.err (PreToolUse 재검사 진입점)
  jq -n --argjson l "$1" --arg p "$2" --arg r "$3" --arg wt "$WT" --arg f "$FID" '{request_id:"req-budget", cost_budget:{limits:$l, policy:$p}, worktree_root:$wt, feature_id:$f, role:$r, model:"claude-opus-5-5", effort:"high", label:"l"}' > "$ND/requests/req-budget.json"
  RC=0; bash "$SKILL/scripts/cost-budget.sh" check "$ND/requests/req-budget.json" > "$TMP/budget.out" 2> "$TMP/budget.err" || RC=$?
}
feature_line() { grep -o '피처 확인액.*단가 미확인 [0-9]*건' "$TMP/${1:-run.log}"; }
sums() { (cd "$WD" && for f in usage.jsonl parent-usage.jsonl explore-usage.jsonl native-agent/usage-reobservations.jsonl usage-collection.json usage-summary.json run-state.json post-run-report.json; do [ ! -f "$f" ] || shasum -a 256 "$f"; done); }
done_state() { printf '%s\n' '{"status":"DONE","updated_at":"2026-01-01T01:00:00Z"}' > "$WD/run-state.json"; }

# ---------- 합성 원장 행 ----------
child() { # invocation role usd [parent-session agent]
  jq -nc --arg i "$1" --arg r "$2" --argjson e "$3" --arg s "${4:-}" --arg a "${5:-}" '{invocation_id:$i, role:$r, label:$i, backend:"claude_native", cli:"claude_native", cost_usd:null, estimated_cost_usd:$e, usage_observation_status:"transcript", success:true}
    + (if $s == "" then {} else {parent_session_id:$s, agent_id:$a} end)' >> "$WD/usage.jsonl"
}
parent() { # message-id 초 usd|null 귀속 JSON
  jq -nc --arg id "$1" --arg at "2026-01-01T00:00:$2Z" --argjson e "$3" --argjson a "$4" '{schema_version:1, request_key:("sess-a:" + $id), session_id:"sess-a", message_id:$id, request_at:$at, observed_at:"2026-01-01T00:30:00Z",
    estimated_cost_usd:$e, cost_kind:(if $e == null then "unknown" else "estimated" end), usage_error:(if $e == null then "PRICING_MODEL_UNKNOWN" else null end), usage_observation_status:"transcript", attribution:$a,
    side_iterations:{count:0, estimated_cost_usd:0, cost_unknown_iterations:0}, context_calls:[], compactions:[], reference_reads:[], envelope_ids:[], purpose:"exploration"}' >> "$WD/parent-usage.jsonl"
}
explore() { # agent usd 귀속 JSON
  jq -nc --arg a "$1" --argjson e "$2" --argjson attr "$3" '("sess-a:" + $a) as $k
    | {row:"request", request_key:("sess-a:m-" + $a), session_id:"sess-a", message_id:("m-" + $a), request_index:0, agent_key:$k, agent_id:$a, tool_use_id:("tu-" + $a), attribution:$attr, input_uncached:1, cache_read:2, cache_write:3, output:4,
       cost_kind:"estimated", estimated_cost_usd:$e, usage_error:null, side_iterations:{count:0, estimated_cost_usd:0, cost_unknown_iterations:0, unknown_reasons:[]}, usage_sha:$a},
      {row:"agent", agent_key:$k, session_id:"sess-a", agent_id:$a, tool_use_id:("tu-" + $a), outcome:"linked", attribution:$attr, incomplete:[]}' >> "$WD/explore-usage.jsonl"
}
OWN='{"kind":"feature","feature_ids":["FID"]}'; SHARED='{"kind":"shared","feature_ids":["FID","fz"]}'; NONE='{"kind":"unattributed","feature_ids":[]}'

# ===== F1 =====
use fa; stop
OWN_A="${OWN/FID/fa}"; SHARED_A="${SHARED/FID/fa}"
mkdir -p "$ND/requests"
child inv-w WORKER 7 sess-a w1; child inv-r REVIEWER 3
jq -nc '{request_id:"req-w", invocation_id:"inv-w", outcome:"accepted", message_ids:["dup"]}' > "$ND/usage-reobservations.jsonl"
parent p1 01 1.5 "$OWN_A"; parent dup 02 1 "$OWN_A"; parent s1 03 1 "$SHARED_A"; parent s2 04 null "$SHARED_A"; parent u1 05 2 "$NONE"; parent p2 06 0.5 "$OWN_A"
explore xa 3 "$OWN_A"; explore xs 3 "$SHARED_A"; explore xu 3 "$NONE"
TOTAL='[15,10,2,3,false,["parent_shared_cost_unknown"],[2,1,1],[1,2,0],[1,3,0],[1,3,0],{"child_invocations":0,"parent_requests":1,"explore_requests":0},0]'
total() { jq -c "$1"' | def x: [.requests, .estimated_cost_usd, .cost_unknown_requests];
  [.confirmed_cost_usd, .child_confirmed_cost_usd, .parent_confirmed_cost_usd, .explore_confirmed_cost_usd, .complete, .incomplete_reasons,
   (.excluded | (.parent_shared | x), (.parent_unattributed_in_window | x), (.explore_shared | x), (.explore_unattributed | x), .cost_unknown, .unobserved_parent_sessions)]' "$2"; }
LINE='피처 확인액 $15(자식 $10 + 부모 $2 + Explore $3, 부분 집계: parent_shared_cost_unknown) / 제외 공유 $4·미귀속 $5·단가 미확인 1건'
stop
want "F1 usage-summary.json" "$(total .feature_total "$WD/usage-summary.json")" "$TOTAL"
want "F1 자식·부모·Explore 묶음" "$(jq -c '[.scope, .combined_cost_usd_estimate, .main_orchestrator.attributed.requests, .main_orchestrator.child_recorded, .main_orchestrator.status, .explore.status]' "$WD/usage-summary.json")" '["child_invocations",10,2,1,"partial","observed"]'
want "F1 종료 로그" "$(feature_line)" "$LINE"
before="$(sums)"
run --cost-report --json > "$TMP/report.json" 2> "$TMP/report.err" || fail "F1: --cost-report --json 실패: $(cat "$TMP/report.err")"
run --cost-report > "$TMP/report.txt" 2>&1 || fail "F1: --cost-report 실패: $(cat "$TMP/report.txt")"
want "F1 --cost-report --json" "$(total .summary.feature_total "$TMP/report.json")" "$TOTAL"
want "F1 --cost-report 의 기존 항목" "$(jq -c '[.child.combined_cost_usd_estimate, .parent.main_orchestrator.attributed.requests, .parent.main_orchestrator.child_recorded, .parent.status]' "$TMP/report.json")" '[10,2,1,"partial"]'
want "F1 --cost-report 본문" "$(feature_line report.txt)" "$LINE"
want "F1 읽기 전용" "$(sums)" "$before"
done_state; terminal
want "F1 post-run-report.json" "$(total .cost_summary.feature_total "$WD/post-run-report.json")" "$TOTAL"
jq -e --slurpfile s "$WD/usage-summary.json" '.cost_summary | .combined_known_cost_usd_estimate == 15 and .observed.combined_cost_usd_estimate == 10 and .explore == $s[0].explore and .parent.main_orchestrator.child_recorded == 1' "$WD/post-run-report.json" >/dev/null \
  || fail "F1: 사후 보고서의 합계 불일치: $(jq -c '.cost_summary | [.combined_known_cost_usd_estimate, .explore]' "$WD/post-run-report.json")"
want "F1 완료 로그" "$(feature_line)" "$LINE"
want "F1 피처 지출" "$(spend | jq -c '[.total_known, .child, .parent_attributed, .explore_attributed, .shared, .explore_shared, .unattributed, .unknown_rows]')" '[15,10,2,3,1,3,2,1]'
want "F1 WORKER 지출" "$(spend WORKER | jq -c '[.total_known, .child, .parent_attributed, .explore_attributed, .unknown_rows]')" '[7,7,null,null,0]'
budget '{"feature_max":15,"role_max":{"WORKER":8},"role_warn":{}}' warn WORKER
[ "$RC" = 1 ] && grep -q '^COST_BUDGET_EXCEEDED: 비용 예산 도달(FEATURE_MAX_COST_USD=15)' "$TMP/budget.out" && grep -qF '피처 확정 추정 $15 = 자식 $10 + 부모 귀속 $2 + Explore 귀속 $3 / 옆에 따로: 부모 공유 $1 · Explore 공유 $3' "$TMP/budget.out" \
  || fail "F1: 피처 상한 판정 불일치(rc $RC): $(cat "$TMP/budget.out")"
budget '{"feature_max":15.01,"role_max":{"WORKER":7},"role_warn":{}}' warn WORKER
[ "$RC" = 1 ] && grep -q '^COST_BUDGET_EXCEEDED: 비용 예산 도달(ROLE_MAX_COST_USD WORKER=7)' "$TMP/budget.out" || fail "F1: 역할 상한 판정 불일치(rc $RC): $(cat "$TMP/budget.out")"
budget '{"feature_max":15.01,"role_max":{"WORKER":7.01},"role_warn":{}}' warn WORKER
[ "$RC" = 0 ] || fail "F1: 상한 아래인데 거부됨(rc $RC): $(cat "$TMP/budget.out")"
pass "F1(TST-008): 확인액 15 = 자식 10 + 부모 2 + Explore 3, 겹친 요청은 child_recorded, 로그·--cost-report·보고서·예산이 같은 값과 부분 집계"

# ===== F2 =====
use fb; stop
mkdir -p "$ND/requests" "$ND/consumed"
TR="$TMP/agent.jsonl"; REQ="$ND/requests/native-1.json"; PARENT_TR="$CLAUDE_CONFIG_DIR/projects/p/sess-b.jsonl"
jq -nc '{session_id:"sess-b", kind:"run", started_at:"2026-01-01T00:00:00Z"}' > "$WD/parent-sessions.jsonl"
usage='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":20,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global","service_tier":"standard"}'
record() { # message-id [agent] — 전사의 요청 하나. 부모는 이 피처의 파일을 읽는다
  jq -nc --arg id "$1" --arg a "${2:-}" --arg cwd "$WT" --argjson u "$usage" '{type:"assistant", sessionId:"sess-b", cwd:$cwd, timestamp:"2026-01-01T00:00:00Z", effort:"medium",
    message:{id:$id, model:"claude-opus-5-5", stop_reason:"end_turn", usage:$u, content:(if $a == "" then [{type:"tool_use", id:("tu-" + $id), name:"Read", input:{file_path:($cwd + "/src/x.txt")}}] else [{type:"text", text:"SECRET-REPORT"}] end)}}
    + (if $a == "" then {} else {agentId:$a} end)'
}
{ record b1; record b2; } > "$PARENT_TR"
jq -n --arg p "$REQ" '{version:1, backend:"claude_native", request_id:"native-1", request_path:$p, role:"WORKER", label:"w1", state:"DISPATCHED", session_intent:"NEW", agent_definition:"feature-worker", owner_session_id:"sess-b", dispatch_sha256:"x", dispatched_agent_id:"agent1"}' > "$REQ"
jq -n --arg p "$REQ" '{version:1, request_id:"native-1", request_path:$p, role:"WORKER"}' > "$ND/pending.json"
{ jq -nc --arg r "$REQ" '{type:"user", agentId:"agent1", sessionId:"sess-b", message:{role:"user", content:("FEATURE-NATIVE-REQUEST " + $r + "\nSECRET-PROMPT")}}'; record w1 agent1; } > "$TR"
jq -n --arg tp "$TR" '{hook_event_name:"SubagentStop", session_id:"sess-b", agent_id:"agent1", agent_type:"feature-worker", agent_transcript_path:$tp, stop_hook_active:false}' | "$REPO/.claude/hooks/feature_native_agent.sh"
mv "$ND/pending.json" "$ND/consumed/native-1.pending.json"
( cd "$WT" && WORK_DIR=.agent-work && source "$SKILL/scripts/lib/telemetry.sh" && source "$SKILL/scripts/native-agent-bridge.sh"
  native_capture_file() { printf '%s' "$ND/results/native-1.capture.json"; }; native_request_field() { [ "$1" != .request_id ] || printf native-1; }
  native_log_usage WORKER claude-opus-5-5 w1 native-1 0 '' ) || fail "F2: usage 행 기록 실패"
jq '.state = "CONSUMED"' "$REQ" > "$TMP/req.json" && cp "$TMP/req.json" "$REQ"
parts() { jq -c "$1"' | [.confirmed_cost_usd, .child_confirmed_cost_usd, .parent_confirmed_cost_usd, .explore_confirmed_cost_usd | . * 1000000 | round] + [.complete]' "$2"; }
stop; want "F2 예산 없는 중단" "$(parts .feature_total "$WD/usage-summary.json")" '[1920,640,1280,0,true]'
grep -qF '완전 집계) / 제외 공유 $0·미귀속 $0·단가 미확인 0건' "$TMP/run.log" || fail "F2: 온전한 관측이 완전 집계로 보고되지 않음: $(feature_line)"
rows="$(grep -c . "$WD/usage.jsonl") $(grep -c . "$WD/parent-usage.jsonl")"
budget '{"feature_max":1,"role_max":{},"role_warn":{}}' stop WORKER
[ "$RC" = 0 ] && [ ! -s "$TMP/budget.err" ] || fail "F2: 온전한 관측의 예산 검사가 통과하지 않음(rc $RC): $(cat "$TMP/budget.out" "$TMP/budget.err")"
stop; want "F2 예산 검사 뒤 중단" "$(parts .feature_total "$WD/usage-summary.json") $(grep -c . "$WD/usage.jsonl") $(grep -c . "$WD/parent-usage.jsonl")" "[1920,640,1280,0,true] $rows"
done_state; : > "$TMP/collects"
terminal; want "F2 완료" "$(parts .cost_summary.feature_total "$WD/post-run-report.json") $(grep -c x "$TMP/collects")" '[1920,640,1280,0,true] 1'
cp "$WD/post-run-report.json" "$TMP/report.before"
terminal "STATE_WRITES_FROZEN=1; report_terminal_usage"
cmp -s "$WD/post-run-report.json" "$TMP/report.before" || fail "F2: 바뀐 것이 없는 재조회가 보고서를 다시 씀: $(diff "$WD/post-run-report.json" "$TMP/report.before")"
record w2 agent1 >> "$TR"
before="$(sums)"
terminal "STATE_WRITES_FROZEN=1; report_usage_on_exit"
[ ! -s "$TMP/run.log" ] && [ "$(sums)" = "$before" ] || fail "F2: 동결된 일반 종료가 기록을 바꿈"
run --cost-report --json > "$TMP/report.json" 2>&1 || fail "F2: --cost-report 실패: $(cat "$TMP/report.json")"
run --contract-impact > /dev/null 2>&1 || true
echo '{}' > "$TMP/bad-decision.json"; run --record-decision "$TMP/bad-decision.json" > /dev/null 2>&1 || true
want "F2 읽기 전용 조회" "$(sums)" "$before"
want "F2 읽기 전용 조회의 늦은 요청" "$(parts .summary.feature_total "$TMP/report.json")" '[2560,1280,1280,0,true]'
: > "$TMP/collects"; terminal "STATE_WRITES_FROZEN=1; report_terminal_usage"
want "F2 늦은 요청의 보고서" "$(parts .cost_summary.feature_total "$WD/post-run-report.json") $(grep -c x "$TMP/collects")" '[2560,1280,1280,0,true] 1'
want "F2 늦은 요청의 요약" "$(parts .feature_total "$WD/usage-summary.json")" '[2560,1280,1280,0,true]'
grep -qF '피처 확인액 $0.0026(자식 $0.0013 + 부모 $0.0013 + Explore $0, 완전 집계)' "$TMP/run.log" || fail "F2: 늦은 요청이 종료 로그에 없음: $(feature_line)"
[ "$(jq -r .status "$WD/run-state.json")" = DONE ] || fail "F2: 재조회가 상태를 바꿈"
pass "F2(TST-009): 중단·예산·완료·재조회에서 한 번씩만 세고, 그대로인 재조회는 보고서 불변, 늦은 요청은 보고서·로그·요약에 같은 값, 동결·읽기 전용은 쓰기 0"

# ===== F3 =====
unpriced() { # 피처 귀속 — 확인된 자식 1 USD·부모 귀속 0.5 USD 두 건 사이의 단가 미확인 요청 하나
  use "$1"; stop; mkdir -p "$ND/requests"
  child inv-1 WORKER 1
  parent a1 01 0.5 "${OWN/FID/$1}"; parent x 02 null "${2/FID/$1}"; parent a2 03 0.5 "${OWN/FID/$1}"
  budget '{"feature_max":100,"role_max":{},"role_warn":{}}' stop WORKER
  [ "$RC" = 1 ] && grep -q '^COST_BUDGET_UNOBSERVED: 비용을 모르는 부분이 있어 멈춘다(추정 불가 행·미관측 세션·불완전 관측 세션·계산 실패 1건' "$TMP/budget.out" || fail "F3($1): stop 정책이 멈추지 않거나 모르는 부분이 1건이 아님(rc $RC): $(cat "$TMP/budget.out")"
  budget '{"feature_max":100,"role_max":{},"role_warn":{}}' warn WORKER
  [ "$RC" = 0 ] && grep -q '\[WARN\] COST_BUDGET: 비용을 모르는 부분이 있다(.* 1건' "$TMP/budget.err" || fail "F3($1): warn 정책이 경고하고 진행하지 않음(rc $RC): $(cat "$TMP/budget.out" "$TMP/budget.err")"
}
unpriced fc "$SHARED"
unpriced fd "$NONE"
pass "F3(TST-009): 단가 미확인 공유·창 안 미귀속 요청 하나로 stop=COST_BUDGET_UNOBSERVED, warn=경고·진행"

# ===== F4 =====
use fe; stop
child inv-1 WORKER null
stop; done_state; terminal
UNPRICED='[0,0,false,true]' # 확인액, 자식 확인액, complete, child_cost_unknown 사유
unpriced_total() { jq -c "$1"' | [.confirmed_cost_usd, .child_confirmed_cost_usd, .complete, (.incomplete_reasons | index("child_cost_unknown") != null)]' "$2"; }
want "F4 usage-summary.json" "$(unpriced_total .feature_total "$WD/usage-summary.json")" "$UNPRICED"
want "F4 post-run-report.json" "$(unpriced_total .cost_summary.feature_total "$WD/post-run-report.json")" "$UNPRICED"
want "F4 보고서의 합계" "$(jq -c '.cost_summary.combined_known_cost_usd_estimate' "$WD/post-run-report.json")" 0
[ ! -e "$TMP/model-calls.log" ] || fail "모델 CLI 가 호출됨"
pass "F4(TST-008): 자식 호출이 단가 미확인 하나뿐이면 보고서의 합계와 확인액이 모두 0 이고 부분 집계"
echo "[SMOKE DONE] tests/smoke-feature-total.sh"
