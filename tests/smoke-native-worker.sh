#!/usr/bin/env bash
# =============================================================
# native Agent 워커 스모크 — A·B·C·D·G2·G3·E·G7·K(unit 진행·범위·결과 불명·test-fix·전달 사슬·세대 교체·후속 경계 교체·문맥 compact 검증) (모델 호출 0회). 사례 설명·공용 fixture 는 tests/native-worker-common.sh.
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: flow | delivery | rotation
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/case-select.sh"   # 공용 준비가 작업 디렉터리를 옮기기 전에 읽는다
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

if smoke_case flow; then
# ================= A. R16 unit 1→2→3 + verify worker-fix =================
reset_tree; touch "$MOCK_STATE/fail-full"
run; expect_req 01-intake worker NEW "A/unit01"
[ -f .claude/agents/feature-worker.md ] && grep -q '^model: claude-opus-5-5$' .claude/agents/feature-worker.md || fail "A: feature-worker 정의가 WORKER_MODEL 로 생성되지 않음"
grep -q '^\[UNIT CONTRACT\]$' "$(req_get '.prompt_path')" && grep -q '^  id: 01-intake$' "$(req_get '.prompt_path')" && grep -q 'IMP-001' "$(req_get '.prompt_path')" \
  && grep -q '"context_updates"' "$(req_get '.prompt_path')" && grep -q 'core rules\|CORE RULES' "$(req_get '.prompt_path')" \
  || fail "A: payload 에 unit 계약·워커 규칙·결과 스키마가 없음"
# agent_definition_written 이 없는 PREPARED 요청 — native-agent.md 는 정상 왕복 절의 줄 범위
[ "$(req_get '.state')" = PREPARED ] && [ -z "$(req_get '.agent_definition_written // ""')" ] || fail "A: unit01 요청이 정의를 쓰지 않은 PREPARED 가 아님"
grep '^\[SKILL REFERENCE\] NATIVE_AGENT_REQUIRED' "$TMP/run.log" | grep -qE 'native-agent\.md:L[0-9]+-L[0-9]+ \(## 정상 왕복' \
  || fail "A: 정의를 쓰지 않은 PREPARED 요청의 안내에 정상 왕복 절 줄 범위가 없음: $(grep 'SKILL REFERENCE' "$TMP/run.log")"
# 정상 PREPARED 의 참조 줄은 출력된 dispatch 를 그대로 수행하게 하고 native-agent.md 는 다른 state·경고·거부 때만 읽게 한다(반드시 읽기 문구 없음)
ref_line="$(grep '^\[SKILL REFERENCE\] NATIVE_AGENT_REQUIRED' "$TMP/run.log")"
printf '%s' "$ref_line" | grep -q '출력된 dispatch 를 그대로 한 번 수행한다 — 이 파일은 다른 state·경고·거부 때만 읽는다' && ! printf '%s' "$ref_line" | grep -q '반드시 읽는다' \
  || fail "A: 정상 PREPARED 의 참조 줄이 조건부 읽기 문구가 아님: $ref_line"
# 러너 출력의 마지막은 결과 블록 하나이고, exit 42 블록의 dispatch 안내는 [NATIVE_AGENT_REQUIRED] 안내와 바이트 단위로 같다
[ "$(grep -c '^\[FEATURE-RESULT v1\] exit=42 status=NATIVE_AGENT_REQUIRED reason=PREPARED' "$TMP/run.log")" = 1 ] && [ "$(tail -1 "$TMP/run.log")" = '[/FEATURE-RESULT v1]' ] \
  || fail "A: exit 42 실행의 마지막 출력이 결과 블록 하나가 아님: $(tail -12 "$TMP/run.log")"
disp_print="$(sed -n '/^\[NATIVE_AGENT_REQUIRED\]/,/^  금지:/p' "$TMP/run.log" | sed 1d)"
disp_block="$(sed -n '/^  dispatch:$/,/^  금지:/p' "$TMP/run.log" | sed 1d)"
[ -n "$disp_print" ] && [ "$disp_print" = "$disp_block" ] && [ "$disp_block" = "$(bash .claude/skills/feature/scripts/native-envelope.sh dispatch "$(req_file)")" ] \
  && jq -e '.exit_code == 42 and .status == "NATIVE_AGENT_REQUIRED" and (.dispatch | type) == "string" and (.skill_reference | length) == 1' .agent-work/last-result.json >/dev/null \
  || fail "A: 결과 블록·last-result.json 의 dispatch 안내가 러너 출력과 다름: [$disp_print] vs [$disp_block]"
# delivery.contract(USAGE v6): unit 턴은 [UNIT CONTRACT] TOON 블록 — bytes 는 payload 의 그 블록(끝 개행 제외)
[ "$(req_get '.pre_state.delivery' | jq -c '.contract | [.format, .block, .bytes]')" \
  = "$(jq -nc --argjson b "$(printf '%s' "$(sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' "$(req_get '.prompt_path')")" | LC_ALL=C wc -c | tr -d ' ')" '["toon","unit",$b]')" ] \
  || fail "A: unit01 요청의 delivery.contract 가 [UNIT CONTRACT] 블록과 다름: $(req_get '.pre_state.delivery' | jq -c '.contract')"
id1="$(req_get '.request_id')"
run; expect_req 01-intake worker NEW "A/unit01 재실행"
[ "$(req_get '.request_id')" = "$id1" ] && [ "$(req_count)" = 1 ] && [ ! -s "$MOCK_LOG" ] || fail "A: 결과 없는 재실행이 새 요청을 만들거나 테스트를 돌림 (요청 $(req_count)개, calls: $(cat "$MOCK_LOG"))"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "A: unit01 dispatch 실패"
agent1="$SIM_LAST_AGENT"; [ "$SIM_LAST_TOOL" = Agent ] || fail "A: unit01 이 Agent 호출이 아님"
run; expect_req 02-drop worker RESUME "A/unit02"
# 정의를 쓰지 않은 PREPARED 요청 — native-agent.md 는 정상 왕복 절의 줄 범위
[ "$(req_get '.state')" = PREPARED ] && [ -z "$(req_get '.agent_definition_written // ""')" ] || fail "A: unit02 요청이 정의를 쓰지 않은 PREPARED 가 아님"
grep '^\[SKILL REFERENCE\] NATIVE_AGENT_REQUIRED' "$TMP/run.log" | grep -qE 'native-agent\.md:L[0-9]+-L[0-9]+ \(## 정상 왕복' \
  || fail "A: 정의를 쓰지 않은 PREPARED 요청의 안내에 정상 왕복 절 줄 범위가 없음: $(grep 'SKILL REFERENCE' "$TMP/run.log")"
[ "$(req_get '.resume_agent_id')" = "$agent1" ] || fail "A: unit02 가 같은 Agent 재개가 아님"
[ -f .agent-work/units/01-intake/done.json ] && [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] || fail "A: unit01 완료·targeted test 1회가 아님"
jq -e --arg a "$agent1" '.backend=="claude_native" and .session_bound==true' .agent-work/worker-session.json >/dev/null \
  && [ "$(jq -r '.agent_id' .agent-work/.session-feature-worker.native.json)" = "$agent1" ] || fail "A: 저널(backend·결속)·native 원장이 맞지 않음"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "A: unit02 dispatch 실패"
[ "$SIM_LAST_TOOL" = SendMessage ] && [ "$SIM_LAST_AGENT" = "$agent1" ] || fail "A: unit02 가 SendMessage 재개가 아님"
run; expect_req 03-reassign worker RESUME "A/unit03"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "A: unit03 dispatch 실패"
# unit 03 수용 → review(codex APPROVE) → verify: TEST_CMD 1회 실패 → worker-fix 요청(unit 밖 호출 지점)
run; expect_req verify-fix worker RESUME "A/verify-fix"
[ "$(grep -c '^full-test$' "$MOCK_LOG")" = 1 ] && [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 1 ] || fail "A: verify 실패 1회·test_retries 1 이 아님"
[ "$(seq 1 3 | while read -r n; do :; done; grep -c '^test-0' "$MOCK_LOG")" = 3 ] || fail "A: targeted test 가 unit 당 1회가 아님: $(cat "$MOCK_LOG")"
idv="$(req_get '.request_id')"
run; expect_req verify-fix worker RESUME "A/verify-fix 재실행"
[ "$(req_get '.request_id')" = "$idv" ] && [ "$(grep -c '^full-test$' "$MOCK_LOG")" = 1 ] && [ "$(jq -r '.test_retries' .agent-work/run-state.json)" = 1 ] \
  || fail "A: 결과 없는 재실행이 TEST_CMD 를 다시 돌리거나 한도를 또 올림 (full-test $(grep -c '^full-test$' "$MOCK_LOG")회, test_retries $(jq -r '.test_retries' .agent-work/run-state.json))"
SIM_SIDE='echo "fix after verify" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "A: verify-fix dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "A: verify worker-fix 수용 뒤 DONE 이 아님 (rc $RC, $(status) / $(reason))"
[ "$(grep -c '^full-test$' "$MOCK_LOG")" = 2 ] || fail "A: 최종 TEST_CMD 가 실패 1 + 통과 1 이 아님"
! grep -q '^claude\|codex WORKER' "$CLI_LOG" || fail "A(R01): 워커에 CLI 가 불림: $(cat "$CLI_LOG")"
# 각 워커 호출: TTL 분류 없는 쓰기 요청은 미확인, 두 번째 Opus 요청은 (5×4 + 2000×0.2 + 70×20) / 10^6.
jq -se 'map(select(.role=="WORKER")) | length==4 and (map(.agent_id)|unique|length)==1
  and all(.[]; .cost_kind=="estimated" and .cost_usd==null and ((.estimated_cost_usd-0.00182)|fabs)<1e-10
    and .num_turns==2 and .usage_observation_status=="transcript"
    and (.usage_breakdown | .api_requests==2 and .advisor_requests==0 and .unknown_components==1
      and .main_pricing_complete==false and .main_priced_model=="claude-opus-5-5"
      and .reasons.CACHE_TTL_SPLIT_MISSING==1))' .agent-work/usage.jsonl >/dev/null \
  || fail "A: WORKER 4행·같은 Agent·요청별 확인 비용과 미확인 분리가 맞지 않음: $(jq -c 'select(.role=="WORKER")|{agent_id,num_turns,cost_kind,estimated_cost_usd,usage_breakdown}' .agent-work/usage.jsonl)"
# 워커 행 표식: unit 호출은 그 unit id, unit 밖 호출(verify worker-fix)은 null. 교체가 없었으므로 세대는 모두 1
[ "$(jq -sc '[.[] | select(.role=="WORKER") | [.unit_id, .worker_generation]]' .agent-work/usage.jsonl)" = '[["01-intake",1],["02-drop",1],["03-reassign",1],[null,1]]' ] \
  || fail "A: WORKER 행의 unit_id·worker_generation 표식이 맞지 않음: $(jq -sc '[.[] | select(.role=="WORKER") | {unit_id, worker_generation}]' .agent-work/usage.jsonl)"
# 워커 행의 delivery.contract: unit 호출은 [UNIT CONTRACT], unit 밖 호출(verify worker-fix)은 [FEATURE CONTRACT]
[ "$(jq -sc '[.[] | select(.role=="WORKER") | .delivery.contract | [.format, .block, (.bytes > 0)]]' .agent-work/usage.jsonl)" \
  = '[["toon","unit",true],["toon","unit",true],["toon","unit",true],["toon","feature",true]]' ] \
  || fail "A: WORKER 행의 delivery.contract 가 다름: $(jq -sc '[.[] | select(.role=="WORKER") | .delivery.contract]' .agent-work/usage.jsonl)"
# 세대·unit 집계(usage_summary)와 사후 보고서의 worker_sessions — 같은 숫자를 옮긴다
jq -e '(.by_unit | .["01-intake"].invocations == 1 and .["02-drop"].invocations == 1 and .["03-reassign"].invocations == 1)
  and .by_worker_generation["1"].invocations == 4 and has("cache_write") and (.by_worker_generation["1"] | has("cache_write") and has("context_peak_max") and has("num_turns_unobserved_invocations"))' \
  .agent-work/usage-summary.json >/dev/null || fail "A: usage-summary.json 의 by_unit·by_worker_generation·cache_write 가 맞지 않음: $(jq -c '{by_unit, by_worker_generation}' .agent-work/usage-summary.json)"
jq -e '.version == 4 and (.worker_sessions.generations | length == 1 and .[0].generation == 1 and .[0].invocations == 4)
  and ([.worker_sessions.units[].unit_id] == ["01-intake","02-drop","03-reassign"]) and .worker_sessions.rotations == []' .agent-work/post-run-report.json >/dev/null \
  || fail "A: post-run-report.json 의 버전·worker_sessions 가 맞지 않음: $(jq -c '{version, worker_sessions}' .agent-work/post-run-report.json)"
# 세대 묶음은 native 워커 행뿐이라 api_requests 는 그 묶음의 num_turns 그대로다. 수용된 워커 호출 4건은 accepted 로 분류된다
jq -e --slurpfile s .agent-work/usage-summary.json '.worker_sessions.generations[0].api_requests == $s[0].by_worker_generation["1"].num_turns
  and $s[0].by_worker_generation["1"].backends == ["claude_native"] and .cost_summary.scope == "child_invocations" and .cost_summary.main_orchestrator.status == "unobserved"
  and .cost_summary.duplicate_usage_rows == 0 and .cost_summary.num_turns_by_backend.claude_native.invocations == 4
  and (.cost_summary.native_acceptance | .accepted == 4 and .consumed_not_accepted == 0 and .rejected == 0 and .request_missing == 0)' .agent-work/post-run-report.json >/dev/null \
  || fail "A: 보고서의 api_requests·자식 호출 범위·native 수용 분류가 맞지 않음: $(jq -c '{g: .worker_sessions.generations, c: (.cost_summary | {scope, duplicate_usage_rows, num_turns_by_backend, native_acceptance})}' .agent-work/post-run-report.json)"
pass "A. R16 — unit 01(NEW)→02→03(같은 Agent 재개) + verify worker-fix 가 exit 42 를 거쳐 DONE, 결과 없는 재실행은 같은 요청 재제시, 워커 CLI 0회"

# ================= B. 범위 위반 =================
reset_tree
run; expect_req 01-intake worker NEW "B"
before="$(req_get '.pre_state.before_tree')"
SIM_SIDE='echo "worker 01" >> src/u01.txt; echo leak >> src/outside.txt' sim_agent "$DONE_JSON" || fail "B: dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = SCOPE_VIOLATION ] || fail "B: 범위 밖 변경이 SCOPE_VIOLATION 으로 멈추지 않음 (rc $RC, $(reason))"
[ "$(cat .agent-work/units/01-intake/worker-before.tree)" = "$before" ] || fail "B: 재실행 pass 가 호출 전 tree 기록을 덮어씀"
grep -q leak src/outside.txt || fail "B: 변경이 자동 원복됨"
pass "B. native 워커의 범위 밖 변경 → SCOPE_VIOLATION (호출 전 tree 는 요청에 저장된 값 그대로, 자동 원복 없음)"

# ================= C. R15 결과 없이 코드만 바꿈 =================
reset_tree
run; expect_req 01-intake worker NEW "C"
SIM_SIDE='echo "half done" >> src/u01.txt' sim_agent "작업을 일부 했다. JSON 은 없다." || fail "C: dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] || fail "C: 결과 없는 변경이 WORKER_OUTCOME_UNCERTAIN 이 아님 (rc $RC, $(reason))"
jq -e '.active==true' .agent-work/worker-outcome.guard.json >/dev/null 2>&1 || fail "C: worker-outcome 가드가 기록되지 않음"
grep -q 'half done' src/u01.txt || fail "C: 변경이 자동 원복됨"
n="$(req_count)"
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "C: 미복구 재실행이 새 요청을 만들거나 다른 사유로 끝남 (rc $RC, $(reason), 요청 $(req_count)개)"
[ ! -e .agent-work/.session-feature-worker.native.json ] || fail "C: 수용되지 않은 턴의 세션이 확정됨"
jq -se 'length == 1 and .[0].state == "CONSUMED" and (.[0] | has("acceptance") | not)' "$ND/requests"/*.json >/dev/null || fail "C(G0): 소비됐지만 수용되지 않은 요청에 수용 표식이 있음"
pass "C. R15 — 유효 결과 없이 코드 변경 → WORKER_OUTCOME_UNCERTAIN, 가드 기록, 자동 재호출·원복·세션 확정 없음"

# ================= D. test-fix 턴 =================
reset_tree; touch "$MOCK_STATE/fail-test-01"
run; expect_req 01-intake worker NEW "D"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "D: dispatch 실패"
run; expect_req 01-intake test-fix-01 RESUME "D/test-fix"
[ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] || fail "D: targeted test 1회 실패 뒤가 아님"
run; expect_req 01-intake test-fix-01 RESUME "D/test-fix 재실행"
[ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] || fail "D: 결과 없는 재실행이 targeted test 를 다시 돌림"
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "D: test-fix dispatch 실패"
run; expect_req 02-drop worker RESUME "D/unit02"
[ "$(grep -c '^test-01$' "$MOCK_LOG")" = 2 ] && [ -f .agent-work/units/01-intake/done.json ] && [ -f .agent-work/units/01-intake/test-fix-01-result.json ] \
  || fail "D: 수정 턴 수용 뒤 재검증(총 2회)·unit 완료가 아님"
pass "D. test-fix — targeted test 실패 → test-fix-01 요청(같은 Agent 재개), 결과 없는 재실행은 테스트를 다시 돌리지 않음, 수용 뒤 재검증"
smoke_case_done flow; fi

if smoke_case delivery; then
# ================= G2. native 정상 수용 뒤 전달 사슬 — 같은 unit 은 규칙 short·문맥 same, 새 unit 은 문맥 delta(후보가 전문보다 작을 때만), 압축 관측(불명 포함)은 full =================
hangul_free() { [ -z "$(printf '%s' "$1" | perl -CSD -ne 'print if /\p{Hangul}/')" ]; }   # 모델 입력 블록에 한글이 없다(사용자 원문·결정 인용 값은 예외라 블록 머리·지시문만 본다)
ctx_apply_delta() { # base-facts-json payload → payload 의 변화분 블록 updates 를 base 에 적용한 facts(remove → upsert, 같은 키 제자리 교체)
  ctx_block "$2" | tail -1 | jq -Sc --argjson base "$1" '
    reduce .[] as $unit ($base; reduce $unit.updates[] as $u (.;
      reduce ($u.remove // [])[] as $r (.; map(select((.kind == $r.kind and .subject == $r.subject) | not)))
      | reduce ($u.upsert // [])[] as $f (.; {kind:$f.kind, subject:$f.subject, note:$f.note, source_unit:$unit.unit_id} as $n
          | if any(.[]; .kind == $f.kind and .subject == $f.subject) then map(if .kind == $f.kind and .subject == $f.subject then $n else . end) else . + [$n] end)))'
}
G2_W01='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"REUSE","subject":"Ticket.isAssignable","note":"worker-note"},{"kind":"ENTRY_POINT","subject":"Ticket.assign","note":"entry"}],"remove":[]}}'
G2_F01='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"REUSE","subject":"Ticket.isAssignable","note":"fix-note"},{"kind":"INVARIANT","subject":"Ticket.version","note":"inv"}],"remove":[{"kind":"ENTRY_POINT","subject":"Ticket.assign"}]}}'
# 작은 문맥(G2-1/2): same·delta 후보가 전문보다 작지 않으면 전문을 보낸다 — 판정 경로(사슬 근거)는 그대로 돌고 사유 끝에 크기 비교가 붙는다
# G2-1(V1): unit 01 NEW → 수용 → targeted test 실패 → test-fix-01 은 규칙 short·문맥 same 후보 → 빈 문맥이라 전문, 요청 수는 사례 D 와 같다
reset_tree; touch "$MOCK_STATE/fail-test-01"
run; expect_req 01-intake worker NEW "G2-1"
g2_base="$(ctx_block "$(req_get '.prompt_path')")"
jq -e '.completed_units == [] and .facts == []' <<<"$g2_base" >/dev/null || fail "G2-1: unit 01 최초 턴의 문맥이 전문(빈 문맥)이 아님: $g2_base"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$G2_W01" || fail "G2-1: dispatch 실패"
run; expect_req 01-intake test-fix-01 RESUME "G2-1/test-fix"
p="$(req_get '.prompt_path')"
! grep -q '\[RULES RECHECK' "$p" && ! grep -q '\[CONTEXT OMITTED' "$p" && ctx_block "$p" | grep -q '"completed_units"' \
  || fail "G2-1: test-fix-01 payload 가 규칙 short·문맥 전문이 아님: $(ctx_block "$p")"
grep -q '워커 규칙 전달 (unit 01-intake) \[test-fix-01\]: omitted — ' "$TMP/run.log" && grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$p" \
  && grep -q '워커 문맥 전달 (unit 01-intake) \[test-fix-01\]: full — 수용 호출에 전달한 문맥과 같음 — 후보(same [0-9]* bytes)가 전문([0-9]* bytes)보다 작지 않아 전문' "$TMP/run.log" \
  || fail "G2-1: 규칙·문맥 전달 로그가 omitted·full(same 후보가 작지 않음)이 아님: $(grep '워커 규칙 전달\|워커 문맥 전달' "$TMP/run.log")"
[ "$(req_count)" = 2 ] || fail "G2-1: 자식 요청 수가 사례 D 와 다름($(req_count))"
# 크기 비교의 전문은 실제로 보낼 compact 블록이다 — 사유의 전문 bytes == delivery.context.bytes == payload 문맥 블록 bytes == jq -c 바이트
g2_compact_b="$(jq -c . .agent-work/implementation-context.json | tr -d '\n' | LC_ALL=C wc -c | tr -d ' ')"
[ "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" = "$g2_compact_b" ] \
  && [ "$(req_get '.pre_state.delivery' | jq -r '.context | [.mode, .bytes, (.reason | capture("전문\\((?<n>[0-9]+) bytes\\)보다").n)] | join(",")')" = "full,$g2_compact_b,$g2_compact_b" ] \
  || fail "G2-1: same 후보와 비교한 전문 bytes·delivery.context.bytes 가 compact 블록 bytes($g2_compact_b)가 아님: $(req_get '.pre_state.delivery' | jq -c '.context')"
# G2-2(V2·V7·V12): 수용 뒤 unit 02 는 규칙 생략(같은 수용 세션·압축 없음) + 문맥 delta 후보 → 전문이 더 작아 전문 — 전문의 facts == canonical(같은 키 교체·remove 반영)
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$G2_F01" || fail "G2-2: test-fix dispatch 실패"
run; expect_req 02-drop worker RESUME "G2-2"
p="$(req_get '.prompt_path')"
grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$p" && ! grep -q '\[RULES RECHECK' "$p" && ! grep -q '\[CONTEXT DELTA\]' "$p" \
  && grep -q '워커 규칙 전달 (unit 02-drop) \[worker\]: omitted — ' "$TMP/run.log" \
  && grep -q '워커 문맥 전달 (unit 02-drop) \[worker\]: full — 새 작업 단위 — 수용 호출의 문맥 사본 대비 변화분 — 후보(delta [0-9]* bytes)가 전문([0-9]* bytes)보다 작지 않아 전문' "$TMP/run.log" \
  || fail "G2-2: unit 02 payload 가 규칙 생략(같은 수용 세션) + 문맥 전문(delta 후보가 작지 않음)이 아님: $(ctx_block "$p")"
hangul_free "$(sed -n '/^FEATURE-NATIVE-REQUEST /,/^\[\/FEATURE-NATIVE-REQUEST\]$/p' "$p")" && hangul_free "$(sed -n '/^\[OUTPUT CONTRACT\]$/,/^\[\/OUTPUT CONTRACT\]$/p' "$p")" \
  && hangul_free "$(grep -A3 '^\[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$p")" && hangul_free "$(grep '^(The \[CORE RULES\]' "$p")" \
  && hangul_free "$(sed -n '/^\[UNIT TURN\]$/,/^\[\/CHANGED CONTRACT\]$/p' "$p")" && [ -n "$(grep '^\[UNIT TURN\]$' "$p")" ] \
  || fail "G2-2: native wrapper·OUTPUT CONTRACT·규칙 재확인·[UNIT TURN]·[CHANGED CONTRACT] 블록에 한글이 남음"
g2_full="$(ctx_block "$p" | jq -Sc '.facts')"
[ -n "$g2_full" ] && [ "$g2_full" = "$(jq -Sc '.facts' .agent-work/implementation-context.json)" ] && [ "$(jq -r '[.facts[].note] | join(",")' .agent-work/implementation-context.json)" = "fix-note,inv" ] \
  || fail "G2-2: 전문의 facts 가 canonical 과 다름: $g2_full / $(jq -c '.facts' .agent-work/implementation-context.json)"
[ "$(req_count)" = 3 ] || fail "G2-2: 자식 요청 수가 사례 D 와 다름($(req_count))"
# full 블록은 compact JSON(jq -c) — 공백이 든 저장 파일보다 작고, delivery.context.bytes 는 실제 블록 bytes, snapshot_sha 는 저장 파일 기준 그대로
[ "$(ctx_block "$p")" = "$(jq -c . .agent-work/implementation-context.json)" ] \
  && [ "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" -lt "$(LC_ALL=C wc -c < .agent-work/implementation-context.json | tr -d ' ')" ] \
  && [ "$(req_get '.pre_state.delivery' | jq -r '.context.bytes')" = "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" ] \
  && [ "$(req_get '.pre_state.delivery' | jq -r '.context.snapshot_sha')" = "$(printf '%s' "$(cat .agent-work/implementation-context.json)" | shasum -a 256 | cut -d' ' -f1)" ] \
  || fail "G2-2: full 블록이 compact 가 아니거나 원본보다 작지 않음, 또는 delivery.context.bytes·snapshot_sha 가 다름: $(ctx_block "$p" | head -3) / $(req_get '.pre_state.delivery' | jq -c '.context')"
# G0(V10·V5 일부): 수용된 두 워커 행의 공통 필드와 전달 기록(delivery) — 요청 발행 때 잰 값을 재실행 pass 가 복원(native_resume_pass=true). 수용 표식은 수용된 요청에만
# native 행의 prompt_bytes 는 요청 payload 파일(역할 프롬프트 + 인계 안내·결과 스키마)의 bytes 라 렌더링한 워커 프롬프트(delivery.prompt_bytes)보다 크다
# delivery.context 는 실제로 보낸 모드다(test-fix-01 은 same 후보가 작지 않아 full)
[ "$(jq -sc '[.[] | select(.role == "WORKER") | [.backend, (.prompt_bytes > 0), .delivery.call.stage, .delivery.call.reason, .delivery.call.attempt, .delivery.call.native_resume_pass,
    .delivery.rules.mode, .delivery.context.mode, .delivery.reference.mode, (.delivery.context.bytes > 0), (.prompt_bytes > .delivery.prompt_bytes)]]' .agent-work/usage.jsonl)" \
  = '[["claude_native",true,"worker","unit_implement",1,true,"full","full","none",true,true],["claude_native",true,"test-fix-01","unit_test_fix",1,true,"omitted","full","none",true,true]]' ] \
  || fail "G0: 워커 행의 backend·prompt_bytes·delivery 가 다름: $(jq -sc '[.[] | select(.role == "WORKER") | {backend, prompt_bytes, delivery}]' .agent-work/usage.jsonl)"
[ "$(jq -sc '[.[] | select(.role == "WORKER") | .delivery.context | [(.reason | test("후보\\(same [0-9]+ bytes\\)가 전문\\([0-9]+ bytes\\)보다 작지 않아 전문$")), .base_sha]][1]' .agent-work/usage.jsonl)" = '[true,null]' ] \
  || fail "G0: test-fix-01 행의 delivery.context 사유·base_sha 가 실제로 보낸 전문을 기록하지 않음: $(jq -sc '[.[] | select(.role == "WORKER") | .delivery.context]' .agent-work/usage.jsonl)"
[ "$(jq -sc '[.[] | {label:(.label | sub("-[0-9]{8}-[0-9]{6}$"; "")), state, accepted:has("acceptance")}] | sort_by([.label, .state])' "$ND/requests"/*.json)" \
  = '[{"label":"test-fix-01","state":"CONSUMED","accepted":true},{"label":"worker","state":"CONSUMED","accepted":true},{"label":"worker","state":"PREPARED","accepted":false}]' ] \
  || fail "G0: 수용 표식이 수용된 요청에만 있지 않음: $(jq -sc '[.[] | {label, state, acceptance}]' "$ND/requests"/*.json)"
pass "G2-1/2. 작은 문맥 — 같은 unit test-fix 의 same 후보와 다음 unit 의 delta 후보가 전문보다 작지 않아 전문(로그 사유·delivery 기록), 전문 facts == canonical, 요청 수 불변"
# G2-L: 큰 문맥 — unit 01 이 남긴 큰 사실(note 약 1KB)을 unit 02 가 건드리지 않으면, unit 02 test-fix 는 same, unit 03 은 delta 가 그대로 선택되고
# delta(같은 키 교체·remove 포함)를 base(unit 02 가 받은 전문)에 적용한 결과 == canonical
g2l_big="$(printf 'large-note-%.0s' $(seq 1 100))"
G2L_W01="$(jq -nc --arg big "$g2l_big" '{status:"DONE",undecided:[],delegated_choices:[],tests:[],context_updates:{upsert:[{kind:"REUSE",subject:"Ticket.isAssignable",note:$big},{kind:"ENTRY_POINT",subject:"Ticket.assign",note:"entry"},{kind:"REUSE",subject:"Ticket.status",note:"status-01"}],remove:[]}}')"
G2L_W02='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"REUSE","subject":"Ticket.status","note":"status-02"},{"kind":"INVARIANT","subject":"Ticket.version","note":"inv"}],"remove":[{"kind":"ENTRY_POINT","subject":"Ticket.assign"}]}}'
reset_tree; touch "$MOCK_STATE/fail-test-02"
run; expect_req 01-intake worker NEW "G2-L"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$G2L_W01" || fail "G2-L: unit 01 dispatch 실패"
run; expect_req 02-drop worker RESUME "G2-L/unit02"
g2l_base="$(ctx_block "$(req_get '.prompt_path')" | jq -c '.facts')"
jq -e --arg big "$g2l_big" 'any(.[]; .note == $big)' <<<"$g2l_base" >/dev/null || fail "G2-L: unit 02 가 큰 사실을 실은 전문을 받지 않음: $(ctx_block "$(req_get '.prompt_path')" | head -3)"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$G2L_W02" || fail "G2-L: unit 02 dispatch 실패"
run; expect_req 02-drop test-fix-01 RESUME "G2-L/test-fix"
p="$(req_get '.prompt_path')"
ctx_block "$p" | head -1 | grep -q '^\[CONTEXT OMITTED — same as previous turn\] snapshot [0-9a-f]\{12\}$' && ! ctx_block "$p" | grep -q '"completed_units"' \
  && grep -q '워커 문맥 전달 (unit 02-drop) \[test-fix-01\]: same — 수용 호출에 전달한 문맥과 같음, [0-9]* bytes$' "$TMP/run.log" \
  || fail "G2-L: 큰 문맥의 같은 unit test-fix 가 same 이 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
hangul_free "$(ctx_block "$p" | head -2)" || fail "G2-L: 문맥 same 머리에 한글이 남음: $(ctx_block "$p" | head -2)"
[ "$(req_get '.pre_state.delivery' | jq -r '.context.bytes')" = "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" ] \
  && [ "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" -lt "$(jq -c . .agent-work/implementation-context.json | tr -d '\n' | LC_ALL=C wc -c | tr -d ' ')" ] \
  || fail "G2-L: same 의 delivery.context.bytes 가 실제 블록 bytes 가 아니거나 compact 전문보다 작지 않음: $(req_get '.pre_state.delivery' | jq -c '.context')"
SIM_SIDE='echo "fix 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "G2-L: test-fix dispatch 실패"
run; expect_req 03-reassign worker RESUME "G2-L/unit03"
p="$(req_get '.prompt_path')"
ctx_block "$p" | head -1 | grep -q '^\[CONTEXT DELTA\] base ' && ! ctx_block "$p" | grep -qF "$g2l_big" \
  && grep -q '워커 문맥 전달 (unit 03-reassign) \[worker\]: delta — 새 작업 단위 — 수용 호출의 문맥 사본 대비 변화분, [0-9]* bytes$' "$TMP/run.log" \
  || fail "G2-L: 큰 문맥의 다음 unit 이 delta 가 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
hangul_free "$(ctx_block "$p" | head -2)" || fail "G2-L: 문맥 delta 머리에 한글이 남음: $(ctx_block "$p" | head -2)"
[ "$(req_get '.pre_state.delivery' | jq -r '.context.bytes')" = "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" ] \
  && [ "$(printf '%s' "$(ctx_block "$p")" | LC_ALL=C wc -c | tr -d ' ')" -lt "$(jq -c . .agent-work/implementation-context.json | tr -d '\n' | LC_ALL=C wc -c | tr -d ' ')" ] \
  || fail "G2-L: delta 의 delivery.context.bytes 가 실제 블록 bytes 가 아니거나 compact 전문보다 작지 않음: $(req_get '.pre_state.delivery' | jq -c '.context')"
g2l_applied="$(ctx_apply_delta "$g2l_base" "$p")"
[ -n "$g2l_applied" ] && [ "$g2l_applied" = "$(jq -Sc '.facts' .agent-work/implementation-context.json)" ] \
  && [ "$(jq -r '[.facts[].note | .[0:11]] | join(",")' .agent-work/implementation-context.json)" = "large-note-,status-02,inv" ] \
  || fail "G2-L: delta 를 base 에 적용한 결과가 canonical 과 다름: $g2l_applied / $(jq -c '.facts' .agent-work/implementation-context.json)"
[ "$(jq -sc '[.[] | select(.role == "WORKER") | [.delivery.call.stage, .delivery.context.mode]]' .agent-work/usage.jsonl)" = '[["worker","full"],["worker","full"],["test-fix-01","same"]]' ] \
  || fail "G2-L: 워커 행의 delivery.context.mode 가 실제로 보낸 모드와 다름: $(jq -sc '[.[] | select(.role == "WORKER") | .delivery.context]' .agent-work/usage.jsonl)"
pass "G2-L. 큰 문맥 — 같은 unit test-fix 는 same, 다음 unit 은 delta 그대로(적용 결과 == canonical), delivery 는 보낸 모드"
# G2-3·G2-4(V3·V4): 캡처의 compaction_observed 가 true 이거나 없으면 다음 턴(같은 unit test-fix·다음 unit)은 규칙·문맥 full.
# 압축 레코드는 교체 임계치 미만의 작은 요청이라 unit 경계 교체가 없다(다음 unit 도 같은 Agent RESUME — 압축 관측 자체는 교체 사유가 아니다).
G2_COMPACT='{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto","preTokens":3000}}'
for g2_next in test-fix next-unit; do
  for g2_cap in true missing; do
    g2="G2-$g2_next-$g2_cap"
    reset_tree; [ "$g2_next" = next-unit ] || touch "$MOCK_STATE/fail-test-01"
    run; expect_req 01-intake worker NEW "$g2"
    if [ "$g2_cap" = true ]; then
      SIM_MID="$G2_COMPACT" SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "$g2: dispatch 실패"
      jq -e '.compaction_observed == true' "$ND/results/$(req_get '.request_id').capture.json" >/dev/null || fail "$g2: 픽스처 — 캡처의 compaction_observed 가 true 가 아님"
    else
      SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "$g2: dispatch 실패"
      g2_capf="$ND/results/$(req_get '.request_id').capture.json"
      jq 'del(.compaction_observed)' "$g2_capf" > "$g2_capf.tmp" && mv "$g2_capf.tmp" "$g2_capf" || fail "$g2: 픽스처 — 캡처 필드 삭제 실패"
    fi
    run
    if [ "$g2_next" = test-fix ]; then
      expect_req 01-intake test-fix-01 RESUME "$g2"
      ! grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$(req_get '.prompt_path')" && grep -q '워커 규칙 전달 (unit 01-intake) \[test-fix-01\]: full — ' "$TMP/run.log" \
        || fail "$g2: test-fix 에 규칙 원문(압축 true·불명)이 재전달되지 않음"
      g2_log='워커 문맥 전달 (unit 01-intake) \[test-fix-01\]: full — 재사용할 수용 전달 기록 없음'
    else
      expect_req 02-drop worker RESUME "$g2"
      [ ! -e .agent-work/worker-handoff.json ] || fail "$g2: 픽스처 — 압축 사례에서 세션이 교체됨"
      ! grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$(req_get '.prompt_path')" && grep -q '워커 규칙 전달 (unit 02-drop) \[worker\]: full — ' "$TMP/run.log" || fail "$g2: 압축 true·불명 뒤 다음 unit 이 규칙 전문을 받지 않음"
      g2_log='워커 문맥 전달 (unit 02-drop) \[worker\]: full — 재사용할 수용 전달 기록 없음'
    fi
    p="$(req_get '.prompt_path')"
    ! grep -q '\[CONTEXT DELTA\]\|\[CONTEXT OMITTED' "$p" && ctx_block "$p" | grep -q '"completed_units"' || fail "$g2: 문맥이 전문이 아님: $(ctx_block "$p")"
    grep -q "$g2_log" "$TMP/run.log" || fail "$g2: 문맥 전달 로그가 압축 관측 full 이 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
    [ "$g2_cap" = true ] && g2_val=true || g2_val=null
    grep -q "컨텍스트 압축 관측 — 다음 워커 턴에 규칙 원문 재전달 (캡처의 compaction_observed=$g2_val)" "$TMP/run.log" || fail "$g2: 캡처 값을 밝힌 압축 관측 로그가 없음"
  done
done
pass "G2-3/4. 캡처 compaction_observed true·누락 → 같은 unit test-fix 와 다음 unit 모두 규칙·문맥 full(delta·same 없음), 세션 교체 없음"

# ================= G3. 참조 코드 전달 사슬 — 확인 집합(key·sha)에 있는 블록만 생략, unit 경계는 새 블록만, 압축 관측 뒤는 전부 =================
# fixture: unit 별 DEC 의 evidence 에 인용을 넣는다(초안 수용 — 이 사례 끝에서 원래 정본·합의로 되돌린다).
#   u01: docs/ref.txt L1-L3 · L20-L22(공통) · L30-L31 + L32-L33(맞닿아 L30-L33 한 블록)
#   u02: L20-L22(공통, 홀로 — 같은 key) · L10-L12(새) · L32-L33(u01 에서는 합쳐졌고 여기서는 홀로 — key 가 달라 다시 실림, A3-1 한계) · src/u02.txt:L1-L1(워커가 바꿀 줄)
#   u03: L1-L3
mkdir -p docs && for i in $(seq 1 40); do echo "ref-line-$i"; done > docs/ref.txt
git add docs/ref.txt && git -c user.email=smoke@test -c user.name=smoke commit -qm "ref fixture" || fail "G3: 픽스처 커밋 실패"
cp .agent-work/feature-contract.json "$TMP/contract.before-g3"
g3_ev() { jq -n '[$ARGS.positional[] | capture("^(?<path>.+):L(?<a>[0-9]+)-L(?<b>[0-9]+)$") | {kind:"FACT", path, start_line:(.a | tonumber), end_line:(.b | tonumber), fact:"Reference."}]' --args "$@"; }
jq --argjson e1 "$(g3_ev docs/ref.txt:L1-L3 docs/ref.txt:L20-L22 docs/ref.txt:L30-L31 docs/ref.txt:L32-L33)" \
   --argjson e2 "$(g3_ev docs/ref.txt:L20-L22 docs/ref.txt:L10-L12 docs/ref.txt:L32-L33 src/u02.txt:L1-L1)" --argjson e3 "$(g3_ev docs/ref.txt:L1-L3)" \
   '.approach.decisions[0].evidence = $e1 | .approach.decisions[1].evidence = $e2 | .approach.decisions[2].evidence = $e3' "$TMP/contract.before-g3" > "$TMP/contract.g3.json"
reset_tree; contract_accept_file "$TMP/contract.g3.json"
consensus_pass
refs_of() { grep -o '^--- [^ ]* \[cited' "$1" | sed 's/^--- //; s/ \[cited$//' | paste -sd' ' -; }   # payload 에 본문이 실린 블록 key(순서대로)
omits_of() { sed -n '/^\[BLOCKS ALREADY DELIVERED IN THIS SESSION.*read the copy listed next to each block/,/^$/p' "$1" | grep '^- ' | grep '/delivered/[0-9a-f]\{12\}\.txt$' | sed 's/^- //; s/ (sha [0-9a-f]*): .*$//' | paste -sd' ' -; }
reset_tree; touch "$MOCK_STATE/fail-test-01" "$MOCK_STATE/fail-test-02"
run; expect_req 01-intake worker NEW "G3/unit01"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L1-L3 docs/ref.txt:L20-L22 docs/ref.txt:L30-L33" ] && [ -z "$(omits_of "$p")" ] \
  || fail "G3: unit 01 최초 payload 가 01 절 블록만이 아님: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
hangul_free "$(grep -A1 '^\[REFERENCE CODE — ' "$p"; grep '^--- .* \[cited: ' "$p")" || fail "G3: [REFERENCE CODE] 머리·블록 머리에 한글이 남음"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "G3: unit 01 dispatch 실패"
run; expect_req 01-intake test-fix-01 RESUME "G3/unit01 test-fix"
p="$(req_get '.prompt_path')"
[ -z "$(refs_of "$p")" ] && [ "$(omits_of "$p")" = "docs/ref.txt:L1-L3 docs/ref.txt:L20-L22 docs/ref.txt:L30-L33" ] || fail "G3: 같은 unit test-fix 가 생략 안내만이 아님: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
hangul_free "$(grep '^\[BLOCKS ALREADY DELIVERED IN THIS SESSION' "$p")" || fail "G3: 참조 생략 안내에 한글이 남음"
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "G3: test-fix dispatch 실패"
# 블록을 싣지 않은 test-fix 를 수용한 뒤에도 생략이 이어진다 — 수용된 전달 기록(worker-delivered.json)의 세션 항목이 앞서 실은 블록을 유지한다
run; expect_req 02-drop worker RESUME "G3/unit02"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L10-L12 docs/ref.txt:L32-L33 src/u02.txt:L1-L1" ] && [ "$(omits_of "$p")" = "docs/ref.txt:L20-L22" ] \
  || fail "G3: unit 02 경계가 새 블록만 싣고 공통 블록을 생략하지 않음: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_SIDE='echo "worker 02" > src/u02.txt' sim_agent "$DONE_JSON" || fail "G3: unit 02 dispatch 실패"   # 인용된 줄(L1)을 바꾼다
run; expect_req 02-drop test-fix-01 RESUME "G3/unit02 test-fix"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "src/u02.txt:L1-L1" ] && grep -q '^worker 02$' "$p" && [ "$(omits_of "$p")" = "docs/ref.txt:L20-L22 docs/ref.txt:L10-L12 docs/ref.txt:L32-L33" ] \
  || fail "G3: 워커가 바꾼 파일의 블록이 다시 실리지 않음(sha 다름): 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_MID="$G2_COMPACT" SIM_SIDE='echo "fix 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "G3: unit 02 test-fix dispatch 실패"
run; expect_req 03-reassign worker RESUME "G3/unit03(압축 관측 뒤)"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L1-L3" ] && [ -z "$(omits_of "$p")" ] || fail "G3: 압축 관측 뒤 호출이 후보 전체를 싣지 않음: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
[ "$(jq -sc '[.[] | select(.role == "WORKER") | .delivery.reference | [.mode, (.reason | sub("수용 호출 [^ ]+ 대비"; "수용 호출 대비")), .omitted]]' .agent-work/usage.jsonl)" \
  = '[["full","fresh 세션 최초 턴",0],["omitted","수용 호출 대비 생략 3개",3],["partial","수용 호출 대비 생략 1개",1],["partial","수용 호출 대비 생략 3개",3]]' ] \
  || fail "G3: 워커 행의 delivery.reference(mode·reason·omitted)가 다름: $(jq -sc '[.[] | select(.role == "WORKER") | .delivery.reference | del(.block_keys)]' .agent-work/usage.jsonl)"
jq -se '[.[] | select(.role == "WORKER")][1].delivery.reference | .omitted_bytes > 0 and .bytes > 0 and .blocks == 3' .agent-work/usage.jsonl >/dev/null \
  || fail "G3: 생략 행의 omitted_bytes·bytes·blocks 가 다름"
pass "G3. 참조 사슬 — unit 01 은 그 절 블록만, 같은 unit test-fix 는 생략 안내, 블록 없는 test-fix 수용 뒤에도 사슬 유지, unit 02 는 새 블록만(합쳐짐이 달라진 같은 인용은 다시), 바뀐 파일 블록은 다시, 압축 관측 뒤 전부"
discard; reset_tree
contract_accept_file "$TMP/contract.before-g3"
consensus_pass
smoke_case_done delivery; fi

if smoke_case rotation; then
# ================= E. R18 세대 교체 =================
reset_tree
export WORKER_SESSION_ROTATE_INPUT_TOKENS=100   # sim 의 마지막 턴 컨텍스트(2005) ≥ 100 → unit 경계마다 교체
run; expect_req 01-intake worker NEW "E"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "E: dispatch 실패"; agent_e1="$SIM_LAST_AGENT"
run; expect_req 02-drop worker NEW "E/unit02(새 세대)"
jq -e '.generation==2 and .next_unit=="02-drop"' .agent-work/worker-handoff.json >/dev/null && [ -f .agent-work/.session-feature-worker.native.json.gen1 ] \
  && [ "$(jq -r '.generation' .agent-work/worker-session.json)" = 2 ] || fail "E: handoff·은퇴한 원장(.gen1)·세대 2 가 아님"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "E: 새 세대 dispatch 실패"
[ "$SIM_LAST_TOOL" = Agent ] && [ "$SIM_LAST_AGENT" != "$agent_e1" ] || fail "E: 새 세대가 새 Agent 가 아님"
run; [ "$RC" = 42 ] && [ -f .agent-work/units/02-drop/done.json ] || fail "E: 새 세대의 재실행 pass 가 handoff 의 source tree 대조 등에 걸림 (rc $RC, $(status) / $(reason))"
# 워커 행 표식: 교체 전 unit 01 행은 세대 1, 교체 뒤 새 Agent 의 unit 02 행은 세대 2
[ "$(jq -sc '[.[] | select(.role=="WORKER") | [.unit_id, .worker_generation]]' .agent-work/usage.jsonl)" = '[["01-intake",1],["02-drop",2]]' ] \
  || fail "E: 교체 뒤 unit 02 워커 행의 worker_generation 이 2 가 아님: $(jq -sc '[.[] | select(.role=="WORKER") | {unit_id, worker_generation}]' .agent-work/usage.jsonl)"
# handoff 변조: unit 03 의 (또 새 세대) 요청을 치우고 handoff 를 깨뜨린다 → 검증 없는 fresh Agent 금지
discard; n="$(req_count)"; echo '{}' > .agent-work/worker-handoff.json
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "E: 변조된 handoff 로 fresh Agent 요청이 나감 (rc $RC, $(reason), 요청 $(req_count)개)"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS
pass "E. R18 — 유효한 handoff 뒤에만 새 Agent(재실행 pass 는 source tree 대조에 안 걸림), 변조된 handoff → WORKER_SESSION_MISMATCH"

# ================= G7. 모든 unit 완료 뒤 후속 워커 호출 직전의 세션 교체(결속된 경계에서만) =================
# unit 03(마지막)의 호출 하나가 native 절대 상한(기본 240000)을 넘는다 — unit 경계에서는 다음 unit 이 없어 교체하지 않고, 첫 후속 경계(verify-fix)에서 판단한다.
G7_BIG='{"input_tokens":0,"cache_read_input_tokens":850000,"cache_creation_input_tokens":0,"output_tokens":5}'
g7_to_verify_fix() { # 마지막 unit 까지 수용시키고 verify-fix 지점까지 돌린다 — MOCK_STATE 표식은 호출자가 둔다
  run; expect_req 01-intake worker NEW "$1/01"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "$1: unit01 dispatch 실패"; g7_agent="$SIM_LAST_AGENT"
  run; expect_req 02-drop worker RESUME "$1/02"
  SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "$1: unit02 dispatch 실패"
  run; expect_req 03-reassign worker RESUME "$1/03"
  SIM_USAGE_1="$G7_BIG" SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "$1: unit03 dispatch 실패"
  run
}
# (교체) 승인 지문이 그 자리에서 다시 통과 → handoff v2·새 Agent(NEW)·fresh 후속 호출에 문맥 전문, 설정 출처 기록, 새 세대 검증 뒤 DONE
reset_tree; touch "$MOCK_STATE/fail-full"
g7_to_verify_fix "G7-교체"
expect_req verify-fix worker NEW "G7-교체/verify-fix"
jq -e '.version == 2 and .generation == 2 and .last_completed_unit == "03-reassign" and .next_site == "verify-fix"
  and .source_evidence.kind == "approval" and (.source_evidence.ref | endswith("approved.fingerprint")) and (.source_tree | test("^[0-9a-f]{40,64}$"))
  and (has("next_unit") | not)' .agent-work/worker-handoff.json >/dev/null || fail "G7-교체: handoff v2 가 아님: $(cat .agent-work/worker-handoff.json 2>/dev/null)"
[ -f .agent-work/.session-feature-worker.native.json.gen1 ] && [ "$(jq -r '.generation' .agent-work/worker-session.json)" = 2 ] || fail "G7-교체: 원장 은퇴(.gen1)·저널 세대 2 가 아님"
jq -e '.rotations | length == 1 and (.[0] | .boundary == "followup" and .next_site == "verify-fix" and .last_completed_unit == "03-reassign" and .reasons == ["native_absolute_cap"]
  and (.thresholds_source.config_file | endswith("config.sh")) and .thresholds_source.settings.WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS.source == "config"
  and .thresholds_source.settings.WORKER_SESSION_ROTATE_INPUT_TOKENS.value == "1000000")' .agent-work/worker-session.json >/dev/null \
  || fail "G7-교체: rotations 항목에 followup 경계·next_site·설정 출처가 없음: $(jq -c '.rotations' .agent-work/worker-session.json)"
grep -q '세션 교체 예약: context_peak(호출 안 최대 컨텍스트 — 누적 과금 입력 아님, unit 03-reassign generation 1 호출 [0-9]*건) 850000tok ≥ native 절대 상한 240000tok — generation 2, verify-fix 부터 fresh claude_native 세션.*\[설정 .*WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=240000(config).*, config .*config.sh\]' "$TMP/run.log" \
  || fail "G7-교체: 후속 경계 교체 로그(근거·지점·설정 출처)가 다름: $(grep '세션 교체' "$TMP/run.log")"
g7_payload="$(req_get '.prompt_path')"
grep -qF '[IMPLEMENTATION CONTEXT]' "$g7_payload" && grep -qF '"completed_units"' "$g7_payload" && grep -qF 'The judgment priority is the contract (design · implementation · approach sections) > current code > this block' "$g7_payload" \
  || fail "G7-교체: fresh 후속 호출 payload 에 문맥 블록 전문이 없음"
grep -qF '워커 문맥 전달 [worker]: full — fresh 세션 최초 턴(후속 단계)' "$TMP/run.log" || fail "G7-교체: 후속 호출의 문맥 전달 로그가 없음"
[ "$(ctx_block "$g7_payload")" = "$(jq -c . .agent-work/implementation-context.json)" ] || fail "G7-교체: fresh 후속 호출의 문맥 블록이 compact JSON 이 아님: $(ctx_block "$g7_payload" | head -3)"
[ -s .agent-work/last-worker-usage-label ] || fail "G7-교체: 마지막 워커 호출 label 이 남지 않음"
SIM_SIDE='echo "fix after verify" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "G7-교체: verify-fix dispatch 실패"
[ "$SIM_LAST_TOOL" = Agent ] && [ "$SIM_LAST_AGENT" != "$g7_agent" ] || fail "G7-교체: 새 세대가 새 Agent 가 아님"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "G7-교체: 새 세대 verify-fix 수용 뒤 DONE 이 아님 (rc $RC, $(status) / $(reason))"
pass "G7-교체. 마지막 unit 의 초과 → unit 경계에선 유지, verify-fix 직전 승인 지문 재통과로 교체(handoff v2·rotations followup·설정 출처), 새 Agent 의 후속 호출에 문맥 전문, DONE"
# (보류) TEST 가 작업 트리를 바꿔 승인 지문이 어긋남 → 결속 근거 없음: 보류 로그와 같은 Agent RESUME, handoff 없음
reset_tree; touch "$MOCK_STATE/fail-full" "$MOCK_STATE/touch-on-fail"
g7_to_verify_fix "G7-보류"
expect_req verify-fix worker RESUME "G7-보류/verify-fix"
[ "$(req_get '.resume_agent_id')" = "$g7_agent" ] && [ ! -e .agent-work/worker-handoff.json ] || fail "G7-보류: 승인 지문이 어긋났는데 교체됨"
grep -qF '후속 경계(verify-fix) 세션 교체 판단 보류 — 승인 지문 불일치' "$TMP/run.log" || fail "G7-보류: 보류 사유 로그가 없음"
! grep -qF '[IMPLEMENTATION CONTEXT]' "$(req_get '.prompt_path')" || fail "G7-보류: 세션을 잇는 후속 호출에 문맥 블록이 실림"
pass "G7-보류. 승인 지문 불일치(결속된 tree 없음) → 보류 로그, 같은 Agent RESUME(문맥 블록 없음)"

# ================= K. 문맥 파일의 compact 전송 검증(design.md 4.12) — 다중 JSON·빈 파일·손상·중복 key·2^53 이상 정수 → 모델 호출 전 env_error =================
# 주입 지점: unit 진입 때 재구성된 implementation-context.json 을 unit 01 targeted test(실패)가 바꾼다 → 같은 실행의 test-fix-01 워커 호출 직전 검증
cp "$TMP/bin/test-01" "$TMP/test-01.orig"
printf '%s\n' '#!/usr/bin/env bash' "echo test-01 >> \"$MOCK_LOG\"" \
  "[ ! -f \"$MOCK_STATE/fail-test-01\" ] || { rm -f \"$MOCK_STATE/fail-test-01\"; [ ! -f \"$MOCK_STATE/ctx-inject\" ] || cp \"$MOCK_STATE/ctx-inject\" \"$TMP/repo/.agent-work/implementation-context.json\"; echo \"unit 01 test failed\"; exit 1; }" \
  > "$TMP/bin/test-01"
for k_case in multi empty broken dupkey bigint; do
  case "$k_case" in
    multi) printf '{"version":1,"completed_units":[],"facts":[]}\n{"version":1}\n';;
    empty) printf '';;
    broken) printf '{"version":1,"completed_units":[';;
    dupkey) printf '{"version":1,"version":1,"completed_units":[],"facts":[]}\n';;
    bigint) printf '{"version":1,"completed_units":[],"facts":[],"n":9007199254740993}\n';;
  esac > "$MOCK_STATE/ctx-inject"
  reset_tree; touch "$MOCK_STATE/fail-test-01"
  run; expect_req 01-intake worker NEW "K-$k_case"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "K-$k_case: dispatch 실패"
  n="$(req_count)"
  run; [ "$RC" = 1 ] && grep -qF 'implementation-context.json 을 compact JSON 으로 보낼 수 없다' "$TMP/run.log" \
    || fail "K-$k_case: 손상된 문맥 파일이 env_error 로 멈추지 않음 (rc $RC): $(tail -5 "$TMP/run.log")"
  [ "$(req_count)" = "$n" ] && [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] && [ ! -s "$CLI_LOG" ] \
    || fail "K-$k_case: 멈춘 실행이 새 요청을 만들거나 CLI 를 부름 (요청 $n→$(req_count)개, CLI $(cat "$CLI_LOG"))"
done
rm -f "$MOCK_STATE/ctx-inject"; cp "$TMP/test-01.orig" "$TMP/bin/test-01"
pass "K. 문맥 파일 다중 JSON·빈 파일·손상·중복 key·2^53 이상 정수 → test-fix 워커 호출 전 env_error(새 요청·CLI 0회)"

# ================= L. 생략한 블록의 사본이 재실행 pass 전에 사라짐 → 불수용 =================
# 재실행 pass 는 프롬프트를 다시 조립하지 않는다 — 사본 상태를 입력 지문에 넣어, 생략 안내가 가리키던 사본이 없어졌으면 결과를 수용하지 않는다(기록 유실과 다르다)
reset_tree; touch "$MOCK_STATE/fail-test-01"
run; expect_req 01-intake worker NEW "L"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "L: dispatch 실패"
run; expect_req 01-intake test-fix-01 RESUME "L/test-fix"
p="$(req_get '.prompt_path')"
l_copy="$(grep -m1 '^- CORE_RULES .*(sha [0-9a-f]\{12\}): .*/delivered/[0-9a-f]\{12\}\.txt$' "$p" | sed 's/.*): //')"
[ -n "$l_copy" ] && [ -f "$l_copy" ] || fail "L: test-fix-01 이 규칙을 생략하지 않았거나 사본이 없음: $(grep -A3 '^\[BLOCKS ALREADY DELIVERED' "$p")"
rm -f "$l_copy"
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "L: test-fix dispatch 실패"
run; [ "$RC" != 0 ] && grep -qF 'NATIVE_RESULT_REJECTED(NATIVE_STALE_REQUEST)' "$TMP/run.log" && grep -qF '생략한 블록의 사본이 없거나 바뀜' "$TMP/run.log" \
  && [ ! -f .agent-work/units/01-intake/test-fix-01-result.json ] || fail "L: 생략한 규칙 사본이 사라졌는데 test-fix-01 결과를 수용함 (rc $RC): $(tail -3 "$TMP/run.log")"
pass "L. 생략한 규칙 블록의 사본이 재실행 pass 전에 사라짐 → NATIVE_STALE_REQUEST 불수용"
smoke_case_done rotation; fi

echo "[SMOKE OK] native worker (A·B·C·D·G2·G3·E·G7·K·L) — check-fix·review-gap 호출 지점은 tests/smoke-native-pipeline.sh"
