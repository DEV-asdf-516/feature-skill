#!/usr/bin/env bash
# =============================================================
# native Agent 워커 스모크 — A·B·C·D·G2·G3·E·G7(unit 진행·범위·결과 불명·test-fix·전달 사슬·세대 교체·후속 경계 교체) (모델 호출 0회). 사례 설명·공용 fixture 는 tests/native-worker-common.sh.
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

# ================= A. R16 unit 1→2→3 + verify worker-fix =================
reset_tree; touch "$MOCK_STATE/fail-full"
run; expect_req 01-intake worker NEW "A/unit01"
[ -f .claude/agents/feature-worker.md ] && grep -q '^model: claude-opus-5-5$' .claude/agents/feature-worker.md || fail "A: feature-worker 정의가 WORKER_MODEL 로 생성되지 않음"
grep -q 'REQ-01' "$(req_get '.prompt_path')" && grep -q '"context_updates"' "$(req_get '.prompt_path')" && grep -q 'core rules\|CORE RULES' "$(req_get '.prompt_path')" \
  || fail "A: payload 에 unit 계약·워커 규칙·결과 스키마가 없음"
# agent_definition_written 이 없는 PREPARED 요청 — native-agent.md 는 정상 왕복 절의 줄 범위
[ "$(req_get '.state')" = PREPARED ] && [ -z "$(req_get '.agent_definition_written // ""')" ] || fail "A: unit01 요청이 정의를 쓰지 않은 PREPARED 가 아님"
grep '^\[SKILL REFERENCE\] NATIVE_AGENT_REQUIRED' "$TMP/run.log" | grep -qE 'native-agent\.md:L[0-9]+-L[0-9]+ \(## 정상 왕복' \
  || fail "A: 정의를 쓰지 않은 PREPARED 요청의 안내에 정상 왕복 절 줄 범위가 없음: $(grep 'SKILL REFERENCE' "$TMP/run.log")"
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
[ "$(jq -sr '[.[] | select(.role=="WORKER")] | length' .agent-work/usage.jsonl)" = 4 ] \
  && [ "$(jq -sr '[.[] | select(.role=="WORKER") | .agent_id] | unique | length' .agent-work/usage.jsonl)" = 1 ] \
  && [ "$(jq -sr '[.[] | select(.role=="WORKER") | .cost_kind] | unique | join(",")' .agent-work/usage.jsonl)" = unknown ] \
  || fail "A: WORKER usage 4행·agent id 1개·비용 unknown 이 아님"
# 워커 행 표식: unit 호출은 그 unit id, unit 밖 호출(verify worker-fix)은 null. 교체가 없었으므로 세대는 모두 1
[ "$(jq -sc '[.[] | select(.role=="WORKER") | [.unit_id, .worker_generation]]' .agent-work/usage.jsonl)" = '[["01-intake",1],["02-drop",1],["03-reassign",1],[null,1]]' ] \
  || fail "A: WORKER 행의 unit_id·worker_generation 표식이 맞지 않음: $(jq -sc '[.[] | select(.role=="WORKER") | {unit_id, worker_generation}]' .agent-work/usage.jsonl)"
# 세대·unit 집계(usage_summary)와 사후 보고서의 worker_sessions — 같은 숫자를 옮긴다
jq -e '(.by_unit | .["01-intake"].invocations == 1 and .["02-drop"].invocations == 1 and .["03-reassign"].invocations == 1)
  and .by_worker_generation["1"].invocations == 4 and has("cache_write") and (.by_worker_generation["1"] | has("cache_write") and has("context_peak_max") and has("num_turns_unobserved_invocations"))' \
  .agent-work/usage-summary.json >/dev/null || fail "A: usage-summary.json 의 by_unit·by_worker_generation·cache_write 가 맞지 않음: $(jq -c '{by_unit, by_worker_generation}' .agent-work/usage-summary.json)"
jq -e '.version == 3 and (.worker_sessions.generations | length == 1 and .[0].generation == 1 and .[0].invocations == 4)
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

# ================= G2. native 정상 수용 뒤 전달 사슬 — 같은 unit 은 규칙 short·문맥 same, 새 unit 은 문맥 delta(후보가 전문보다 작을 때만), 압축 관측(불명 포함)은 full =================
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
! grep -q '\[RULES RECHECK' "$p" && ! grep -q '\[문맥 생략' "$p" && ctx_block "$p" | grep -q '"completed_units"' \
  || fail "G2-1: test-fix-01 payload 가 규칙 short·문맥 전문이 아님: $(ctx_block "$p")"
grep -q '워커 규칙 전달 (unit 01-intake) \[test-fix-01\]: short — 같은 작업 단위의 후속 턴' "$TMP/run.log" \
  && grep -q '워커 문맥 전달 (unit 01-intake) \[test-fix-01\]: full — 같은 작업 단위 — 직전 턴에 전달한 문맥과 같음 — 후보(same [0-9]* bytes)가 전문([0-9]* bytes)보다 작지 않아 전문' "$TMP/run.log" \
  || fail "G2-1: 규칙·문맥 전달 로그가 short·full(same 후보가 작지 않음)이 아님: $(grep '워커 규칙 전달\|워커 문맥 전달' "$TMP/run.log")"
[ "$(req_count)" = 2 ] || fail "G2-1: 자식 요청 수가 사례 D 와 다름($(req_count))"
# G2-2(V2·V7·V12): 수용 뒤 unit 02 는 규칙 full(작업 단위 변경) + 문맥 delta 후보 → 전문이 더 작아 전문 — 전문의 facts == canonical(같은 키 교체·remove 반영)
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$G2_F01" || fail "G2-2: test-fix dispatch 실패"
run; expect_req 02-drop worker RESUME "G2-2"
p="$(req_get '.prompt_path')"
grep -q '^\[RULES RECHECK — 규칙 원문 재전달: 작업 단위 변경' "$p" && ! grep -q '\[문맥 변화분\]' "$p" \
  && grep -q '워커 문맥 전달 (unit 02-drop) \[worker\]: full — 새 작업 단위 — 문맥 사슬 snapshot 대비 변화분 — 후보(delta [0-9]* bytes)가 전문([0-9]* bytes)보다 작지 않아 전문' "$TMP/run.log" \
  || fail "G2-2: unit 02 payload 가 규칙 full + 문맥 전문(delta 후보가 작지 않음)이 아님: $(ctx_block "$p")"
g2_full="$(ctx_block "$p" | jq -Sc '.facts')"
[ -n "$g2_full" ] && [ "$g2_full" = "$(jq -Sc '.facts' .agent-work/implementation-context.json)" ] && [ "$(jq -r '[.facts[].note] | join(",")' .agent-work/implementation-context.json)" = "fix-note,inv" ] \
  || fail "G2-2: 전문의 facts 가 canonical 과 다름: $g2_full / $(jq -c '.facts' .agent-work/implementation-context.json)"
[ "$(req_count)" = 3 ] || fail "G2-2: 자식 요청 수가 사례 D 와 다름($(req_count))"
# G0(V10·V5 일부): 수용된 두 워커 행의 공통 필드와 전달 기록(delivery) — 요청 발행 때 잰 값을 재실행 pass 가 복원(native_resume_pass=true). 수용 표식은 수용된 요청에만
# native 행의 prompt_bytes 는 요청 payload 파일(역할 프롬프트 + 인계 안내·결과 스키마)의 bytes 라 렌더링한 워커 프롬프트(delivery.prompt_bytes)보다 크다
# delivery.context 는 실제로 보낸 모드다(test-fix-01 은 same 후보가 작지 않아 full)
[ "$(jq -sc '[.[] | select(.role == "WORKER") | [.backend, (.prompt_bytes > 0), .delivery.call.stage, .delivery.call.reason, .delivery.call.attempt, .delivery.call.native_resume_pass,
    .delivery.rules.mode, .delivery.context.mode, .delivery.reference.mode, (.delivery.context.bytes > 0), (.prompt_bytes > .delivery.prompt_bytes)]]' .agent-work/usage.jsonl)" \
  = '[["claude_native",true,"worker","unit_implement",1,true,"full","full","none",true,true],["claude_native",true,"test-fix-01","unit_test_fix",1,true,"short","full","none",true,true]]' ] \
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
ctx_block "$p" | head -1 | grep -q '^\[문맥 생략 — 직전 턴과 같음\] snapshot [0-9a-f]\{12\}$' && ! ctx_block "$p" | grep -q '"completed_units"' \
  && grep -q '워커 문맥 전달 (unit 02-drop) \[test-fix-01\]: same — 같은 작업 단위 — 직전 턴에 전달한 문맥과 같음, [0-9]* bytes$' "$TMP/run.log" \
  || fail "G2-L: 큰 문맥의 같은 unit test-fix 가 same 이 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
SIM_SIDE='echo "fix 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "G2-L: test-fix dispatch 실패"
run; expect_req 03-reassign worker RESUME "G2-L/unit03"
p="$(req_get '.prompt_path')"
ctx_block "$p" | head -1 | grep -q '^\[문맥 변화분\] base ' && ! ctx_block "$p" | grep -qF "$g2l_big" \
  && grep -q '워커 문맥 전달 (unit 03-reassign) \[worker\]: delta — 새 작업 단위 — 문맥 사슬 snapshot 대비 변화분, [0-9]* bytes$' "$TMP/run.log" \
  || fail "G2-L: 큰 문맥의 다음 unit 이 delta 가 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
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
      grep -q '^\[RULES RECHECK — 규칙 원문 재전달: 직전 워커 호출에서 컨텍스트 압축 관측' "$(req_get '.prompt_path')" \
        || fail "$g2: test-fix 에 규칙 원문(압축 관측)이 재전달되지 않음"
      g2_log='워커 문맥 전달 (unit 01-intake) \[test-fix-01\]: full — 직전 워커 호출에서 컨텍스트 압축 관측'
    else
      expect_req 02-drop worker RESUME "$g2"
      [ ! -e .agent-work/worker-handoff.json ] || fail "$g2: 픽스처 — 압축 사례에서 세션이 교체됨"
      grep -q '워커 규칙 전달 (unit 02-drop) \[worker\]: full — 작업 단위 변경' "$TMP/run.log" || fail "$g2: 다음 unit 의 규칙 사유가 작업 단위 변경이 아님"
      g2_log='워커 문맥 전달 (unit 02-drop) \[worker\]: full — 직전 워커 호출에서 컨텍스트 압축 관측'
    fi
    p="$(req_get '.prompt_path')"
    ! grep -q '\[문맥 변화분\]\|\[문맥 생략' "$p" && ctx_block "$p" | grep -q '"completed_units"' || fail "$g2: 문맥이 전문이 아님: $(ctx_block "$p")"
    grep -q "$g2_log" "$TMP/run.log" || fail "$g2: 문맥 전달 로그가 압축 관측 full 이 아님: $(grep '워커 문맥 전달' "$TMP/run.log")"
    [ "$g2_cap" = true ] && g2_val=true || g2_val=null
    grep -q "컨텍스트 압축 관측 — 다음 워커 턴에 규칙 원문 재전달 (캡처의 compaction_observed=$g2_val)" "$TMP/run.log" || fail "$g2: 캡처 값을 밝힌 압축 관측 로그가 없음"
  done
done
pass "G2-3/4. 캡처 compaction_observed true·누락 → 같은 unit test-fix 와 다음 unit 모두 규칙·문맥 full(delta·same 없음), 세션 교체 없음"

# ================= G3. 참조 코드 전달 사슬 — 확인 집합(key·sha)에 있는 블록만 생략, unit 경계는 새 블록만, 압축 관측 뒤는 전부 =================
# fixture: approach.md 에 unit 별 절과 백틱 인용을 넣고 unit references 에 그 절을 넣는다(이 사례 끝에서 원래 문서·합의로 되돌린다).
#   u01: docs/ref.txt L1-L3 · L20-L22(공통) · L30-L31 + L32-L33(맞닿아 L30-L33 한 블록)
#   u02: L20-L22(공통, 홀로 — 같은 key) · L10-L12(새) · L32-L33(u01 에서는 합쳐졌고 여기서는 홀로 — key 가 달라 다시 실림, A3-1 한계) · src/u02.txt:L1-L2(워커가 바꿀 파일)
#   u03: L1-L3
mkdir -p docs && for i in $(seq 1 40); do echo "ref-line-$i"; done > docs/ref.txt
git add docs/ref.txt && git -c user.email=smoke@test -c user.name=smoke commit -qm "ref fixture" || fail "G3: 픽스처 커밋 실패"
cp .agent-work/approach.md "$TMP/approach.before-g3"; cp .agent-work/implementation-units.json "$TMP/units.before-g3"
printf '\n## U01 참조 {#ref-u01}\n- `docs/ref.txt:L1-L3` `docs/ref.txt:L20-L22` `docs/ref.txt:L30-L31` `docs/ref.txt:L32-L33`\n\n## U02 참조 {#ref-u02}\n- `docs/ref.txt:L20-L22` `docs/ref.txt:L10-L12` `docs/ref.txt:L32-L33` `src/u02.txt:L1-L2`\n\n## U03 참조 {#ref-u03}\n- `docs/ref.txt:L1-L3`\n' >> .agent-work/approach.md
jq '.units |= map(.references += ["approach.md#ref-u" + (.id[0:2])])' "$TMP/units.before-g3" > .agent-work/implementation-units.json
g3_consensus() { local t; for t in design impl; do bash .claude/skills/feature/scripts/consensus-loop.sh "$t" > "$TMP/consensus-$t.log" 2>&1 || { cat "$TMP/consensus-$t.log"; fail "G3: 픽스처 — $t 합의 PASS 체크포인트 생성 실패"; }; done; : > "$CLI_LOG"; }
reset_tree; g3_consensus
refs_of() { grep -o '^--- [^ ]* \[인용' "$1" | sed 's/^--- //; s/ \[인용$//' | paste -sd' ' -; }   # payload 에 본문이 실린 블록 key(순서대로)
omits_of() { sed -n '/^\[이미 이 세션에 전달한 블록/,/^$/p' "$1" | grep '^- ' | sed 's/^- //; s/ (sha [0-9a-f]*)$//' | paste -sd' ' -; }
reset_tree; touch "$MOCK_STATE/fail-test-01" "$MOCK_STATE/fail-test-02"
run; expect_req 01-intake worker NEW "G3/unit01"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L1-L3 docs/ref.txt:L20-L22 docs/ref.txt:L30-L33" ] && [ -z "$(omits_of "$p")" ] \
  || fail "G3: unit 01 최초 payload 가 01 절 블록만이 아님: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "G3: unit 01 dispatch 실패"
run; expect_req 01-intake test-fix-01 RESUME "G3/unit01 test-fix"
p="$(req_get '.prompt_path')"
[ -z "$(refs_of "$p")" ] && [ "$(omits_of "$p")" = "docs/ref.txt:L1-L3 docs/ref.txt:L20-L22 docs/ref.txt:L30-L33" ] || fail "G3: 같은 unit test-fix 가 생략 안내만이 아님: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "G3: test-fix dispatch 실패"
# 블록을 싣지 않은 test-fix 를 수용한 뒤에도 사슬(known_after)이 이어진다 — 다른 Agent 프로세스가 아니라 러너 재실행 pass 가 복원한다
run; expect_req 02-drop worker RESUME "G3/unit02"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L10-L12 docs/ref.txt:L32-L33 src/u02.txt:L1-L2" ] && [ "$(omits_of "$p")" = "docs/ref.txt:L20-L22" ] \
  || fail "G3: unit 02 경계가 새 블록만 싣고 공통 블록을 생략하지 않음: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "G3: unit 02 dispatch 실패"
run; expect_req 02-drop test-fix-01 RESUME "G3/unit02 test-fix"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "src/u02.txt:L1-L2" ] && grep -q '^worker 02$' "$p" && [ "$(omits_of "$p")" = "docs/ref.txt:L20-L22 docs/ref.txt:L10-L12 docs/ref.txt:L32-L33" ] \
  || fail "G3: 워커가 바꾼 파일의 블록이 다시 실리지 않음(sha 다름): 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
SIM_MID="$G2_COMPACT" SIM_SIDE='echo "fix 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "G3: unit 02 test-fix dispatch 실패"
run; expect_req 03-reassign worker RESUME "G3/unit03(압축 관측 뒤)"
p="$(req_get '.prompt_path')"
[ "$(refs_of "$p")" = "docs/ref.txt:L1-L3" ] && [ -z "$(omits_of "$p")" ] || fail "G3: 압축 관측 뒤 호출이 후보 전체를 싣지 않음: 본문 [$(refs_of "$p")] / 생략 [$(omits_of "$p")]"
[ "$(jq -sc '[.[] | select(.role == "WORKER") | .delivery.reference | [.mode, .reason, .omitted, (.known_after | length)]]' .agent-work/usage.jsonl)" \
  = '[["full","fresh 세션 최초 턴",0,3],["omitted","확인 집합 대비 생략 3개",3,3],["partial","확인 집합 대비 생략 1개",1,6],["partial","확인 집합 대비 생략 3개",3,6]]' ] \
  || fail "G3: 워커 행의 delivery.reference(mode·reason·omitted·known_after)가 다름: $(jq -sc '[.[] | select(.role == "WORKER") | .delivery.reference | del(.block_keys, .known_after)]' .agent-work/usage.jsonl)"
jq -se '[.[] | select(.role == "WORKER")][1].delivery.reference | .omitted_bytes > 0 and .bytes > 0 and .blocks == 3' .agent-work/usage.jsonl >/dev/null \
  || fail "G3: 생략 행의 omitted_bytes·bytes·blocks 가 다름"
pass "G3. 참조 사슬 — unit 01 은 그 절 블록만, 같은 unit test-fix 는 생략 안내, 블록 없는 test-fix 수용 뒤에도 사슬 유지, unit 02 는 새 블록만(합쳐짐이 달라진 같은 인용은 다시), 바뀐 파일 블록은 다시, 압축 관측 뒤 전부"
discard; reset_tree
cp "$TMP/approach.before-g3" .agent-work/approach.md; cp "$TMP/units.before-g3" .agent-work/implementation-units.json
g3_consensus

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
# unit 03(마지막)의 호출 하나가 native 절대 상한(기본 400000)을 넘는다 — unit 경계에서는 다음 unit 이 없어 교체하지 않고, 첫 후속 경계(verify-fix)에서 판단한다.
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
grep -q '세션 교체 예약: context_peak(호출 안 최대 컨텍스트 — 누적 과금 입력 아님, unit 03-reassign generation 1 호출 [0-9]*건) 850000tok ≥ native 절대 상한 400000tok — generation 2, verify-fix 부터 fresh claude_native 세션.*\[설정 .*WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=400000(config).*, config .*config.sh\]' "$TMP/run.log" \
  || fail "G7-교체: 후속 경계 교체 로그(근거·지점·설정 출처)가 다름: $(grep '세션 교체' "$TMP/run.log")"
g7_payload="$(req_get '.prompt_path')"
grep -qF '[IMPLEMENTATION CONTEXT]' "$g7_payload" && grep -qF '"completed_units"' "$g7_payload" && grep -qF '판단 우선순위는 design.md / implementation.md / approach.md > 현재 코드 > 이 블록' "$g7_payload" \
  || fail "G7-교체: fresh 후속 호출 payload 에 문맥 블록 전문이 없음"
grep -qF '워커 문맥 전달 [worker]: full — fresh 세션 최초 턴(후속 단계)' "$TMP/run.log" || fail "G7-교체: 후속 호출의 문맥 전달 로그가 없음"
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

echo "[SMOKE OK] native worker (A·B·C·D·G2·G3·E·G7) — check-fix·review-gap 호출 지점은 tests/smoke-native-pipeline.sh"
