#!/usr/bin/env bash
# =============================================================
# 스모크: 워커 규칙 블록 전달 — 수용된 전달 기록(.agent-work/worker-delivered.json, lib/state/delivery-record.sh)으로 CORE_RULES·CONVENTIONS·WORKER_SKILL 를 정한다
# 모델 호출 0회 — native Agent 워커 fixture(tests/native-worker-common.sh 의 sim_agent)와 codex mock. 매 `run` 이 새 러너 프로세스다(러너 재실행 경계).
#
#   W1. unit 01 fresh → 규칙 블록 전문(재개 문단 없음), 수용 기록 = 실제 Agent id·마지막 수용 call·압축 false·generation·runtime_id·블록 3개
#   W2. unit 01 이 conventions.md 를 바꿈 → test-fix-01 은 바뀐 블록만 대체 머리말과 전문, 나머지는 생략 안내(사본 경로·사본 sha 일치)·짧은 불변식·unit 계약
#   W3. test-fix 가 conventions.md 를 지움 → 다음 unit(새 러너 프로세스)은 철회 줄 1회, 나머지 생략
#   W4. 그다음 호출은 대체 머리말·철회 줄 없이 생략만 — 재실행 pass 는 발행 기록(calls)을 다시 만들지 않는다
#   W5. 기록 삭제·손상 → 다음 호출 규칙 전문
#   W6. 게이트 중단(범위 밖 변경)으로 수용되지 않은 호출 → 세션 항목 불변(calls 에만 발행 기록)
#   고정 역할 지시(ROLE_RULES, key = 템플릿 이름)는 세션에서 템플릿마다 한 번 전문, 그다음은 안내 — 첫 작업 문단·unit 계약·출력 계약 문단은 매 호출에 있다
#   W7·W8. 문맥은 수용 호출의 extras(지문·작업 영역 사본)로 delta·same, 사본이 지워졌거나 바뀌면 full
#   검사 계획(CHECK_PLAN, CHECK_GUIDE_FILE 로 켠다)은 같은 계획을 이미 실었으면 한 줄(short), 새 unit 의 계획(다른 key)은 전문
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

REC=.agent-work/worker-delivered.json
NOTICE='[BLOCKS ALREADY DELIVERED IN THIS SESSION — same content fingerprint, so not resent. If you do not remember them or are unsure, read the copy before acting]'
# conventions.md 를 unit 01·02 범위에 넣은 계약 + 워커 스킬 하나
printf '# conventions\n- CONV-V1 rule\n' > conventions.md
git add conventions.md && git -c user.email=smoke@test -c user.name=smoke commit -qm "conventions fixture" || fail "픽스처: conventions 커밋 실패"
mkdir -p .claude/skills/sk && printf -- '---\nname: sk\n---\nSKILL-SENTINEL text\n' > .claude/skills/sk/SKILL.md
mkdir -p docs && printf '# check guide\n' > docs/check-guide.md
git add docs/check-guide.md && git -c user.email=smoke@test -c user.name=smoke commit -qm "check guide fixture" || fail "픽스처: 검사 안내 문서 커밋 실패"
sed -i.bak 's/^WORKER_SKILLS=.*/WORKER_SKILLS=(sk)/; s|^CHECK_GUIDE_FILE=.*|CHECK_GUIDE_FILE="docs/check-guide.md"|' "$CFG" && rm -f "$CFG.bak"
contract_fixture_json "$FID" IMPL "01-intake:src/u01.txt,conventions.md:$TMP/bin/test-01" "02-drop:src/u02.txt,conventions.md:$TMP/bin/test-02" "03-reassign:src/u03.txt:$TMP/bin/test-03" > "$TMP/contract.wd.json"
contract_accept_file "$TMP/contract.wd.json"
consensus_pass
reset_tree
copy_ok() { # prompt kind — 생략 안내 줄의 사본이 있고 그 내용의 sha 가 줄의 sha 와 같다
  local line sha path
  line="$(grep "^- $2 " "$1")" || return 1
  sha="$(printf '%s' "$line" | sed -n 's/.*(sha \([0-9a-f]\{12\}\)): .*/\1/p')"; path="$(printf '%s' "$line" | sed 's/.*): //')"
  [ -f "$path" ] && [ "$(shasum -a 256 < "$path" | cut -c1-12)" = "$sha" ]
}

# 역할 지시가 생략되는 후속 unit에서도 쓰기 경계와 재사용 확인을 함께 전달한다.
check_unit_reuse() { # prompt case
  grep -Fq '[UNIT SCOPE] limits writes' "$1" || fail "$2: 읽기와 쓰기 경계를 구분하지 않음"
  [ "$(grep -Fxc "$(cat .claude/skills/feature/prompts/role-rules/worker-reuse.md)" "$1")" = 1 ] \
    || fail "$2: 구현 전 검색과 범위 밖 변경 처리 지시가 정확히 한 번 전달되지 않음"
  ! grep -Fq 'do not search the whole repository' "$1" || fail "$2: 저장소 검색 금지 지시가 남음"
}

# ---- W1 ----
touch "$MOCK_STATE/fail-test-01" "$MOCK_STATE/fail-test-02"
run; expect_req 01-intake worker NEW "W1"
p="$(req_get '.prompt_path')"
check_unit_reuse "$p" W1
grep -qx '\[PROJECT CONVENTIONS\]' "$p" && grep -q 'CONV-V1 rule' "$p" && grep -qx '\[WORKER SKILL: sk\]' "$p" && grep -q 'SKILL-SENTINEL' "$p" \
  && ! grep -q 'Mandatory constraints restated' "$p" && ! grep -qF '[BLOCKS ALREADY DELIVERED' "$p" || fail "W1: fresh 첫 턴이 규칙 블록 전문이 아님"
grep -qF 'local implementation expression (you decide)' "$p" && grep -q '^\*\*Reading\.\*\* ' "$p" && grep -q '^You are the implementation worker for this feature' "$p" \
  && grep -q '^Output only the specified JSON schema' "$p" && grep -q '^\[CHECK PLAN — ' "$p" || fail "W1: 역할 지시 전문·작업 문단·출력 계약·검사 계획 전문이 아님"
SIM_SIDE='echo "worker 01" >> src/u01.txt; printf "# conventions\n- CONV-V2 rule\n" > conventions.md' sim_agent "$DONE_JSON" || fail "W1: dispatch 실패"
agent="$SIM_LAST_AGENT"
run; expect_req 01-intake test-fix-01 RESUME "W1/test-fix"
jq -e --arg sid "native:$agent" '.version == 3 and (.sessions["feature-worker"] | .session_id == $sid and .compaction == "false" and .generation == "1" and .runtime_id == ""
    and ((.call | test("^worker-[0-9]{8}-[0-9]{6}$"))) and ([.blocks[] | select(.kind != "REFERENCE") | "\(.kind) \(.key)"]
         == ["CORE_RULES .claude/hooks/core_rules.md","CONVENTIONS conventions.md","WORKER_SKILL sk","ROLE_RULES worker-unit.md","CHECK_PLAN units/01-intake/check-plan.json"]))' "$REC" >/dev/null \
  || fail "W1: unit 01 수용 기록이 다름: $(jq -c .sessions "$REC")"
[ "$(jq -r '.sessions["feature-worker"].call' "$REC")" = "$(jq -r .last_accepted_label .agent-work/.session-feature-worker.native.json)" ] || fail "W1: 기록의 call 이 원장의 마지막 수용 label 이 아님"
pass "W1. fresh unit 01 → 규칙 전문, 수용 기록이 실제 Agent·수용 call·압축 false·generation·runtime 에 결속"

# ---- W2 ----
p="$(req_get '.prompt_path')"
check_unit_reuse "$p" W2
grep -qx '\[CONVENTIONS conventions.md — replaces the version delivered earlier in this session\]' "$p" && grep -q 'CONV-V2 rule' "$p" && ! grep -q 'CONV-V1 rule' "$p" \
  || fail "W2: 바뀐 conventions 가 대체 머리말과 전문으로 오지 않음"
grep -qxF "$NOTICE" "$p" && copy_ok "$p" CORE_RULES && copy_ok "$p" WORKER_SKILL && ! grep -q 'SKILL-SENTINEL' "$p" \
  || fail "W2: 바뀌지 않은 블록이 생략 안내(사본 경로·sha)로 오지 않음: $(grep '^- ' "$p" | head -5)"
grep -q 'Mandatory constraints restated' "$p" && grep -qx '\[UNIT CONTRACT\]' "$p" && grep -q '^\[UNIT SCOPE\] ' "$p" || fail "W2: 짧은 불변식·unit 계약·범위가 빠짐"
[ "$(req_get '.pre_state.delivery' | jq -c '[.rules.mode, [.rules.blocks[] | [.kind, .mode, (.bytes > 0)]]]')" \
  = '["partial",[["CORE_RULES","omitted",true],["CONVENTIONS","changed",true],["WORKER_SKILL","omitted",true]]]' ] \
  || fail "W2: delivery.rules 가 다름: $(req_get '.pre_state.delivery' | jq -c '.rules')"
grep -q '^Fix the cause of the failure \*\*only within the current unit scope\*\*' "$p" && grep -q '^You are the implementation worker. The code of the implementation unit below failed' "$p" \
  && grep -q '^Output only the specified JSON schema' "$p" && ! grep -q '^- ROLE_RULES ' "$p" || fail "W2: 처음 쓰는 수정 턴 역할 지시가 전문이 아니거나 작업 문단·출력 계약이 빠짐"
grep -q '^\[CHECK PLAN\] Same check plan already delivered to this work unit (unchanged) — .agent-work/units/01-intake/check-plan.json' "$p" && ! grep -q '^\[CHECK PLAN — ' "$p" \
  || fail "W2: 같은 계획인데 검사 계획이 한 줄(short)이 아님"
[ "$(req_get '.pre_state.delivery' | jq -c '[.role_rules.key, .role_rules.mode, .check_plan.mode]')" = '["worker-unit-fix.md","full","short"]' ] \
  || fail "W2: delivery.role_rules·check_plan 이 다름: $(req_get '.pre_state.delivery' | jq -c '{role_rules, check_plan}')"
pass "W2. 같은 Agent test-fix — 바뀐 conventions 만 대체 머리말로 전문, 나머지는 사본 경로 안내, unit 계약·불변식 유지"

# ---- W3 ----
SIM_SIDE='echo "fix 01" >> src/u01.txt; rm -f conventions.md' sim_agent "$DONE_JSON" || fail "W3: dispatch 실패"
run; expect_req 02-drop worker RESUME "W3"
p="$(req_get '.prompt_path')"
check_unit_reuse "$p" W3
[ "$(grep -cxF '[WITHDRAWN — CONVENTIONS conventions.md delivered earlier in this session no longer applies]' "$p")" = 1 ] && ! grep -qx '\[PROJECT CONVENTIONS\]' "$p" \
  && grep -qxF "$NOTICE" "$p" && copy_ok "$p" CORE_RULES && copy_ok "$p" WORKER_SKILL || fail "W3: 삭제된 conventions 의 철회 줄·나머지 생략이 아님"
[ "$(req_get '.pre_state.delivery' | jq -c '[.rules.mode, [.rules.blocks[] | select(.mode == "removed") | [.kind, .mode, .bytes]]]')" = '["omitted",[["CONVENTIONS","removed",null]]]' ] \
  || fail "W3: delivery.rules 가 omitted·removed 가 아님: $(req_get '.pre_state.delivery' | jq -c '.rules')"
copy_ok "$p" ROLE_RULES && ! grep -q '^\*\*Reading\.\*\* ' "$p" && grep -q '^You are the implementation worker for this feature' "$p" && grep -qx '\[UNIT CONTRACT\]' "$p" \
  && grep -q '^\[CHECK PLAN — ' "$p" || fail "W3: 이미 실은 unit 역할 지시가 안내가 아니거나 새 unit 계획이 전문이 아님"
[ "$(req_get '.pre_state.delivery' | jq -c '[.role_rules.mode, .check_plan.mode]')" = '["omitted","full"]' ] || fail "W3: delivery.role_rules·check_plan 이 다름"
pass "W3. 새 unit(새 러너 프로세스) — 지운 conventions 는 철회 줄 1회, 나머지는 생략"

# ---- W4 ----
jq -e '.units[1].scope.files | index("src/u01.txt")==null' .agent-work/implementation-units.lock.json >/dev/null || fail "W4: 이전 unit 파일에 쓰기 권한이 생김"
SIM_SIDE='grep -qx "worker 01" src/u01.txt && echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "W4: dispatch 실패"
run; expect_req 02-drop test-fix-01 RESUME "W4"
grep -qx "worker 02" src/u02.txt || fail "W4: 앞 unit을 읽고 현재 unit만 수정하지 못함"
p="$(req_get '.prompt_path')"
check_unit_reuse "$p" W4
! grep -q 'WITHDRAWN\|replaces the version delivered' "$p" && grep -qxF "$NOTICE" "$p" && [ "$(grep -c '^- \(CORE_RULES\|WORKER_SKILL\) ' "$p")" = 2 ] \
  || fail "W4: 철회 뒤 다음 호출이 생략만이 아님"
copy_ok "$p" ROLE_RULES && ! grep -q '^Fix the cause of the failure' "$p" && grep -q '^\[CHECK PLAN\] Same check plan already delivered' "$p" \
  || fail "W4: 이미 실은 수정 턴 역할 지시가 안내가 아니거나 같은 계획이 한 줄이 아님"
[ "$(jq '.calls | length' "$REC")" = "$(req_count)" ] || fail "W4: 발행 기록 수($(jq '.calls | length' "$REC"))가 발행 요청 수($(req_count))와 다름 — 재실행 pass 가 다시 발행함"
pass "W4. 그다음 호출은 생략만, 재실행 pass 는 발행 기록을 다시 만들지 않음"

# ---- W5 ----
for mode in deleted corrupt; do
  reset_tree; git checkout -q -- conventions.md; touch "$MOCK_STATE/fail-test-01"
  run; expect_req 01-intake worker NEW "W5/$mode"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "W5/$mode: dispatch 실패"
  if [ "$mode" = deleted ]; then rm -f "$REC"; else printf '{"version":3, broken' > "$REC"; fi
  run; expect_req 01-intake test-fix-01 RESUME "W5/$mode"
  p="$(req_get '.prompt_path')"
  ! grep -qF '[BLOCKS ALREADY DELIVERED' "$p" && grep -q 'CONV-V1 rule' "$p" && grep -q 'SKILL-SENTINEL' "$p" && grep -q 'Mandatory constraints restated' "$p" \
    || fail "W5/$mode: 기록이 없거나 손상됐는데 규칙 전문이 아님"
done
pass "W5. 기록 삭제·손상 → 다음 호출은 규칙 전문"

# ---- W6 ----
reset_tree; git checkout -q -- conventions.md
run; expect_req 01-intake worker NEW "W6"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "W6: dispatch 실패"
run; expect_req 02-drop worker RESUME "W6/unit02"
entry="$(jq -c '.sessions["feature-worker"]' "$REC")"; calls_before="$(jq '.calls | length' "$REC")"
SIM_SIDE='echo "outside" >> src/outside.txt' sim_agent "$DONE_JSON" || fail "W6: unit02 dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = SCOPE_VIOLATION ] || fail "W6: 범위 밖 변경이 SCOPE_VIOLATION 으로 멈추지 않음 (rc $RC, $(reason))"
[ "$(jq -c '.sessions["feature-worker"]' "$REC")" = "$entry" ] && [ "$(jq '.calls | length' "$REC")" = "$calls_before" ] \
  || fail "W6: 수용되지 않은 호출이 세션 항목을 바꿈: $(jq -c .sessions "$REC")"
pass "W6. 게이트 중단(미수용) 호출 → 세션 항목 불변"

# ---- W7·W8 문맥: 수용 호출의 extras(context_sha·사본)로 러너 재실행 뒤에도 same·delta, 사본이 지워졌거나 바뀌면 full ----
BIG="$(printf 'large-note-%.0s' $(seq 1 100))"
BIG_W01="$(jq -nc --arg big "$BIG" '{status:"DONE",undecided:[],delegated_choices:[],tests:[],context_updates:{upsert:[{kind:"REUSE",subject:"Ticket.isAssignable",note:$big}],remove:[]}}')"
ctx_log() { grep "워커 문맥 전달 (unit $1) \[$2\]: " "$TMP/run.log" | tail -1; }
ctx_copy() { req_get '.pre_state.delivery' | jq -r '.record_extras.context_copy'; }
SMALL_W02='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"INVARIANT","subject":"Ticket.version","note":"inv"}],"remove":[]}}'
w78_start() { # 사례 — unit 01(큰 문맥 사실) 수용 → unit 02(문맥 전문 수용, extras = unit 02·사본) → unit 02 가 작은 사실을 남김
  reset_tree; git checkout -q -- conventions.md; touch "$MOCK_STATE/fail-test-03"
  run; expect_req 01-intake worker NEW "$1"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$BIG_W01" || fail "$1: unit 01 dispatch 실패"
  run; expect_req 02-drop worker RESUME "$1/unit02"
  copy="$(ctx_copy)"
  [ -f "$copy" ] && [ "$(req_get '.pre_state.delivery' | jq -r '.record_extras.unit_id')" = 02-drop ] \
    && [ "$(shasum -a 256 < "$copy" | cut -d' ' -f1)" = "$(req_get '.pre_state.delivery' | jq -r '.record_extras.context_sha')" ] || fail "$1: 발행 때 extras(문맥 사본·지문·unit)가 없음"
  SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$SMALL_W02" || fail "$1: unit 02 dispatch 실패"
}
w78_start W7
run; expect_req 03-reassign worker RESUME "W7/unit03"
ctx_block "$(req_get '.prompt_path')" | head -1 | grep -q '^\[CONTEXT DELTA\] base ' && ! ctx_block "$(req_get '.prompt_path')" | grep -qF "$BIG" \
  && ctx_log 03-reassign worker | grep -q ': delta — 새 작업 단위 — 수용 호출의 문맥 사본 대비 변화분, ' || fail "W7: 새 러너 프로세스의 unit 03 문맥이 사본 대비 delta 가 아님: $(ctx_log 03-reassign worker)"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "W7: unit 03 dispatch 실패"
run; expect_req 03-reassign test-fix-01 RESUME "W7/test-fix"
ctx_block "$(req_get '.prompt_path')" | head -1 | grep -q '^\[CONTEXT OMITTED — same as previous turn\] snapshot ' \
  && ctx_log 03-reassign test-fix-01 | grep -q ': same — 수용 호출에 전달한 문맥과 같음, ' || fail "W7: 같은 문맥이 same 이 아님: $(ctx_log 03-reassign test-fix-01)"
pass "W7. 러너 재실행 경계마다 수용 기록의 사본으로 다음 unit 은 delta, 같은 unit 수정은 same"
w78_start W8
rm -f "$copy"
run; expect_req 03-reassign worker RESUME "W8/unit03"
ctx_block "$(req_get '.prompt_path')" | grep -q '"completed_units"' && ctx_log 03-reassign worker | grep -q ': full — 수용 호출의 문맥 사본이 없거나 지문이 다름, ' \
  || fail "W8: 문맥이 바뀌었고 사본이 지워졌는데 full 이 아님: $(ctx_log 03-reassign worker)"
copy="$(ctx_copy)"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "W8: unit 03 dispatch 실패"
printf 'tampered' >> "$copy"
run; expect_req 03-reassign test-fix-01 RESUME "W8/test-fix"
ctx_block "$(req_get '.prompt_path')" | grep -q '"completed_units"' && ctx_log 03-reassign test-fix-01 | grep -q ': full — 수용 호출의 문맥 사본이 없거나 지문이 다름, ' \
  || fail "W8: 사본이 바뀌었는데(문맥은 그대로) full 이 아님: $(ctx_log 03-reassign test-fix-01)"
pass "W8. 사본 삭제(문맥 변경)·사본 변조(문맥 그대로) → same·delta 대신 full"
