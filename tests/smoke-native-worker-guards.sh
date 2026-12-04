#!/usr/bin/env bash
# =============================================================
# native Agent 워커 스모크 — F·G·H·I·J·K·L·M(세션 결속·계약 변경·backend 변경·dispatch 거부·검사 계획·검사 지문·DOC_GAP 재개) (모델 호출 0회). 사례 설명·공용 fixture 는 tests/native-worker-common.sh.
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

# ================= F. R17 부모 세션 소실 =================
reset_tree
run; expect_req 01-intake worker NEW "F"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "F: dispatch 실패"
run; expect_req 02-drop worker RESUME "F/unit02"
discard; n="$(req_count)"
RC=0; CLAUDE_CODE_SESSION_ID=sess-other bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "F: 다른 메인 세션에서 요청이 발행됨 (rc $RC, $(reason))"
pass "F. R17 — 워커 Agent 가 다른 메인 세션에 결속 → WORKER_SESSION_MISMATCH, 묵시적 fresh Agent 없음"

# ================= G. R27 claude -p 저널의 묵시적 마이그레이션 금지 =================
reset_tree
run; expect_req 01-intake worker NEW "G"
discard; n="$(req_count)"
jq 'del(.backend)' .agent-work/worker-session.json > "$TMP/j.json" && cp "$TMP/j.json" .agent-work/worker-session.json   # backend 필드 없는 저널 = claude -p 로 시작한 피처
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] || fail "G: claude -p 저널이 native 로 묵시적 이관됨 (rc $RC, $(reason))"
grep -q 'backend claude_cli→claude_native' "$TMP/run.log" || fail "G: 중단 사유에 backend 불일치가 없음"
pass "G. R27 — claude -p 로 시작한 워커 저널 → native 로 자동 이관하지 않고 WORKER_SESSION_MISMATCH"

# ================= H. 워커 실행 중 계약 문서 변경 =================
# 재실행 pass 는 프롬프트를 다시 조립하지 않는다 — 요청 발행 때 저장한 불변 입력 지문(문서·결정·범위·unit 선언·워커 규칙)과 수용 직전 값을 대조한다.
for doc in approach.md decisions.md design.md; do
  reset_tree
  cp ".agent-work/$doc" "$TMP/doc.bak"
  run; expect_req 01-intake worker NEW "H/$doc"
  idh="$(req_get '.request_id')"
  [ -n "$(req_get '.input_fingerprint')" ] || fail "H: 워커 요청에 입력 지문이 없음"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "H/$doc: dispatch 실패"
  printf '\n- 요청 뒤에 바뀐 계약 (%s)\n' "$doc" >> ".agent-work/$doc"
  run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log" \
    || fail "H/$doc: 워커 실행 중 바뀐 계약 문서의 결과가 수용됨 (rc $RC, $(status) / $(reason))"
  [ ! -e .agent-work/units/01-intake/done.json ] && [ ! -e .agent-work/.session-feature-worker.native.json ] && [ ! -s "$MOCK_LOG" ] && [ ! -s "$CLI_LOG" ] \
    || fail "H/$doc: 불수용인데 unit 완료·세션 확정·테스트·CLI 호출이 생김"
  grep -q 'worker 01' src/u01.txt || fail "H/$doc: 변경이 자동 원복됨"
  run; [ "$RC" = 2 ] && [ "$(req_get '.request_id')" = "$idh" ] && [ "$(req_count)" = 1 ] || fail "H/$doc: 불수용 뒤 재실행이 새 요청을 만듦 (rc $RC, 요청 $(req_count)개)"
  cp "$TMP/doc.bak" ".agent-work/$doc"
done
# 범위 안 소스 변경만 있는 정상 턴은 지문에 걸리지 않는다(A 가 확인). implementation-units.json 변경은 기존 UNITS_MANIFEST_CHANGED 게이트가 먼저 멈춘다.
pass "H. 워커 실행 중 approach.md·decisions.md·design.md 변경 → NATIVE_STALE_REQUEST 불수용(자동 원복·재호출·세션 확정 없음)"

# ================= I. 워커 요청 대기 중 backend 변경 =================
reset_tree
run; expect_req 01-intake worker NEW "I"
idi="$(req_get '.request_id')"; before="$(req_get '.pre_state.before_tree')"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "I: dispatch 실패"
cp "$CFG" "$TMP/cfg.bak"
sed 's|^WORKER_MODEL=.*|WORKER_MODEL="gpt-6-luna"|' "$TMP/cfg.bak" > "$CFG"
run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_PENDING_BACKEND_CHANGED' "$TMP/run.log" \
  || fail "I: 워커 모델을 codex 로 바꾼 재실행이 남은 native 요청 위에서 진행함 (rc $RC, $(status) / $(reason))"
[ ! -s "$CLI_LOG" ] && [ "$(req_get '.request_id')" = "$idi" ] && [ "$(req_get '.state')" = RESULT_READY ] && [ "$(req_count)" = 1 ] \
  || fail "I: CLI 가 호출되거나 요청 state 가 바뀜 (cli: $(cat "$CLI_LOG"), state $(req_get '.state'))"
[ "$(cat .agent-work/units/01-intake/worker-before.tree)" = "$before" ] || fail "I: backend 변경 중단이 호출 전 tree 기록을 덮어씀"
cp "$TMP/cfg.bak" "$CFG"
run; expect_req 02-drop worker RESUME "I/설정 원복 뒤 unit02"
[ -f .agent-work/units/01-intake/done.json ] || fail "I: 설정 원복 뒤 같은 요청의 결과가 수용되지 않음"
pass "I. 워커 native 요청 대기 중 WORKER_MODEL 을 codex 로 변경 → CLI 0회로 중단(호출 전 기준 보존), 설정 원복 시 같은 요청 수용"

# ================= J. 다른 PreToolUse 훅이 워커 dispatch 를 거부 =================
# 이 스킬의 훅은 allow 했지만 다른 PreToolUse 훅이 같은 호출을 거부했다 — Agent 는 실행되지 않았다.
# 러너는 그 요청을 DISPATCHED 로 굳혀 영원히 기다리지 않고, 거부를 확인해 사용자에게 올린다. 재시도는 명시적 redispatch 뒤의 같은 요청이다(새 Agent·CLI 없음).
reset_tree; BR=".claude/skills/feature/scripts/native-agent-bridge.sh"
run; expect_req 01-intake worker NEW "J"
idj="$(req_get '.request_id')"; before="$(req_get '.pre_state.before_tree')"
SIM_DENY='PreToolUse:Agent hook error: Subagent policy: parent cannot spawn same tier' sim_agent "" || fail "J: dispatch 흉내 실패"
[ "$(req_get '.state')" = DISPATCHING ] || fail "J: 거부된 호출이 DISPATCHING 이 아님: $(req_get '.state')"
run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_DISPATCH_DENIED' "$TMP/run.log" && grep -q 'parent cannot spawn same tier' "$TMP/run.log" \
  || { tail -20 "$TMP/run.log"; fail "J: 거부된 워커 dispatch 가 NEED_USER(NATIVE_DISPATCH_DENIED)로 올라오지 않음 (rc $RC, $(status) / $(reason))"; }
[ ! -s "$CLI_LOG" ] && [ "$(req_get '.request_id')" = "$idj" ] && [ "$(req_get '.state')" = DISPATCHING ] && [ "$(req_count)" = 1 ] && [ ! -e .agent-work/units/01-intake/done.json ] \
  || fail "J: CLI 가 호출됐거나 요청이 바뀜 (cli: $(cat "$CLI_LOG"), state $(req_get '.state'), 요청 $(req_count)개)"
[ "$(cat .agent-work/units/01-intake/worker-before.tree)" = "$before" ] || fail "J: 거부 중단이 호출 전 tree 기록을 덮어씀"
run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && [ "$(req_count)" = 1 ] || fail "J: 거부 뒤 재실행이 같은 사유로 멈추지 않음 (rc $RC, $(reason))"
( bash "$BR" redispatch "$idj" ) > "$TMP/redispatch.log" 2>&1 || { cat "$TMP/redispatch.log"; fail "J: redispatch 실패"; }
run; expect_req 01-intake worker NEW "J/redispatch 뒤"
[ "$(req_get '.request_id')" = "$idj" ] && [ "$(req_get '.state')" = PREPARED ] && [ "$(req_count)" = 1 ] || fail "J: redispatch 뒤 같은 요청이 PREPARED 로 재제시되지 않음"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "J: 재시도 dispatch 실패"; agentj="$SIM_LAST_AGENT"
run; expect_req 02-drop worker RESUME "J/unit02"
[ -f .agent-work/units/01-intake/done.json ] && [ "$(req_get '.resume_agent_id')" = "$agentj" ] || fail "J: 재시도한 요청의 결과가 수용되지 않았거나 unit02 가 같은 Agent 재개가 아님"
# 재개(SendMessage) dispatch 가 거부돼도 같은 Agent 의 재개로 남는다 — fresh Agent·새 요청으로 바뀌지 않는다
idj2="$(req_get '.request_id')"
SIM_DENY='PreToolUse:SendMessage hook error: blocked by another hook' sim_agent "" || fail "J: 재개 dispatch 흉내 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_DISPATCH_DENIED' "$TMP/run.log" || fail "J: 거부된 재개 dispatch 가 NEED_USER 가 아님 (rc $RC, $(reason))"
( bash "$BR" redispatch "$idj2" ) > "$TMP/redispatch.log" 2>&1 || { cat "$TMP/redispatch.log"; fail "J: 재개 요청 redispatch 실패"; }
run; expect_req 02-drop worker RESUME "J/재개 redispatch 뒤"
[ "$(req_get '.request_id')" = "$idj2" ] && [ "$(req_get '.resume_agent_id')" = "$agentj" ] || fail "J: redispatch 뒤 재개 대상이 바뀜"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "J: 재개 재시도 dispatch 실패"
run; [ "$RC" = 42 ] || fail "J: 재개 재시도 뒤 다음 요청이 발행되지 않음 (rc $RC, $(status) / $(reason))"
[ -f .agent-work/units/02-drop/done.json ] && [ ! -s "$CLI_LOG" ] || fail "J: unit02 가 완료되지 않았거나 CLI 가 호출됨"
pass "J. 다른 PreToolUse 훅이 워커 dispatch 를 거부 → NATIVE_DISPATCH_DENIED(NEED_USER, 요청·호출 전 기준 보존), 명시적 redispatch 뒤 같은 요청·같은 Agent 로 이어짐"

# ================= K. 검사 계획(check plan)과 native 재실행 pass =================
# 계획은 요청 발행(PREPARE) 전에 한 번 만들어 payload 에 실린다. 결과 없는 재실행·수용 pass 는 계획·프롬프트·호출 전 기준을 다시 만들지 않는다.
# 요청 발행 뒤 검사 설정이 바뀌면 그 결과는 낡은 안내를 받은 것이다 — 기존 입력 지문 규칙(NATIVE_STALE_REQUEST)으로 불수용하고, 요청을 새 설정으로 덮어쓰거나 새 요청을 만들지 않는다.
kcfg() { sed -i.bak "s|^$1=.*|$1=\"$2\"|" "$CFG" && rm -f "$CFG.bak" || fail "K: config 수정 실패($1)"; }
ksha() { shasum -a 256 < "$1" | cut -d' ' -f1; }
reset_tree; kcfg UNIT_CHECK_CMD "true"
kplan=".agent-work/units/01-intake/check-plan.json"
run; expect_req 01-intake worker NEW "K/unit01"
idk="$(req_get '.request_id')"
[ -f "$kplan" ] && jq -e '.unit_id=="01-intake" and .checks[0].status=="configured" and .checks[0].command=="true" and .checks[0].rule_sources=="unknown"' "$kplan" >/dev/null || fail "K: 요청 발행 전에 검사 계획이 만들어지지 않음"
grep -q '^\[CHECK PLAN — ' "$(req_get '.prompt_path')" && grep -q "계획 파일: $kplan" "$(req_get '.prompt_path')" || fail "K: native payload 에 검사 계획 블록이 없음"
k_plan="$(ksha "$kplan")"; k_prompt="$(req_get '.prompt_sha256')"; k_dispatch="$(req_get '.dispatch_sha256')"; k_before="$(cat .agent-work/units/01-intake/worker-before.tree)"; k_fp="$(req_get '.input_fingerprint')"
run; expect_req 01-intake worker NEW "K/unit01 재실행"
[ "$(req_get '.request_id')" = "$idk" ] && [ "$(req_count)" = 1 ] && [ "$(ksha "$kplan")" = "$k_plan" ] && [ "$(req_get '.prompt_sha256')" = "$k_prompt" ] && [ "$(req_get '.dispatch_sha256')" = "$k_dispatch" ] \
  && [ "$(cat .agent-work/units/01-intake/worker-before.tree)" = "$k_before" ] && [ "$(req_get '.pre_tree')" = "$k_before" ] && [ "$(req_get '.input_fingerprint')" = "$k_fp" ] \
  || fail "K: 결과 없는 재실행이 요청·프롬프트·계획·호출 전 기준을 다시 만듦"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "K: unit01 dispatch 실패"
agentk="$SIM_LAST_AGENT"
# 수용 pass: 계획을 다시 만들지 않고(파일 그대로) 결과를 받는다 → Unit 정적 검사(종전 위치) → targeted test → 다음 unit 요청(같은 Agent 재개, 그 unit 의 계획)
run; expect_req 02-drop worker RESUME "K/unit02"
[ "$(ksha "$kplan")" = "$k_plan" ] && [ -f .agent-work/units/01-intake/done.json ] && [ "$(req_get '.resume_agent_id')" = "$agentk" ] || fail "K: 수용 pass 가 계획을 다시 썼거나 unit01 완료·세션 재개가 아님"
grep -q '\[unit-check\] #0001 통과' "$TMP/run.log" && [ "$(jq -r '.status' .agent-work/units/01-intake/unit-check/last.json)" = PASS ] || fail "K: 수용 뒤 Unit 정적 검사가 종전 위치에서 돌지 않음"
grep -q '계획 파일: .agent-work/units/02-drop/check-plan.json' "$(req_get '.prompt_path')" || fail "K: 다음 unit 의 요청이 그 unit 의 계획을 싣지 않음"
# 요청 발행 뒤 검사 설정 변경 → 수용 직전 입력 지문이 달라 불수용. 요청·계획 파일은 그대로, 새 요청·CLI 호출·세션 변경 없음
idk2="$(req_get '.request_id')"; k_plan2="$(ksha .agent-work/units/02-drop/check-plan.json)"; : > "$MOCK_LOG"; : > "$CLI_LOG"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "K: unit02 dispatch 실패"
kcfg UNIT_CHECK_CMD "true --strict"
run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log" && grep -q '입력 지문' "$TMP/run.log" \
  || fail "K: 요청 뒤 검사 설정이 바뀌었는데 결과가 수용됨 (rc $RC, $(status) / $(reason))"
[ "$(req_get '.request_id')" = "$idk2" ] && [ "$(req_count)" = 2 ] && [ "$(ksha .agent-work/units/02-drop/check-plan.json)" = "$k_plan2" ] && [ ! -e .agent-work/units/02-drop/done.json ] \
  && [ ! -s "$MOCK_LOG" ] && [ ! -s "$CLI_LOG" ] && [ "$(jq -r '.agent_id' .agent-work/.session-feature-worker.native.json)" = "$agentk" ] && grep -q 'worker 02' src/u02.txt \
  || fail "K: 불수용인데 요청·계획이 덮어써졌거나 새 요청·unit 완료·검사·CLI 호출·세션 변경·자동 원복이 생김"
kcfg UNIT_CHECK_CMD ""
pass "K. 검사 계획 — 요청 발행 전 1회 구성·payload 전달, 재실행 pass 는 계획·프롬프트·호출 전 기준 불변, 요청 뒤 검사 설정 변경은 NATIVE_STALE_REQUEST(요청·계획 보존, 새 요청 없음)"

# ================= L. 검사 입력 지문 — 제한 시간·안내 문서 내용·워커가 고칠 수 없는 정책 파일 내용 =================
# 요청 발행 뒤 이 값들이 바뀌면 그 결과는 다른 검사 조건을 안내받은 것이다. 다만 그 턴의 워커가 고칠 수 있는 범위(unit scope) 안의 정책 파일은
# 워커가 정상적으로 고칠 수 있으므로 입력 지문에 넣지 않는다 — 그 변경으로 결과를 불수용하지 않는다(그 변경은 Unit 정적 검사 증거 지문이 맡는다).
# 안내 문서는 gitignore 된 경로(.claude/)에 둔다: 작업 트리 스냅샷에 없어 범위 검사가 보지 못하므로 입력 지문만이 그 변경을 잡는다.
LGUIDE=".claude/check-guide.md"
mkdir -p tools && echo "rules v1" > tools/rules.txt && echo "guide v1" > "$LGUIDE"
l_setup() { # 설정을 처음 값으로 되돌리고 unit01 요청을 발행한 뒤 Agent 가 src/u01.txt(이 unit 의 scope 안에 있는 선언된 정책 파일)를 고친 상태까지
  reset_tree; echo "rules v1" > tools/rules.txt; echo "guide v1" > "$LGUIDE"
  kcfg UNIT_CHECK_CMD "true"; kcfg UNIT_CHECK_POLICY_PATHS "tools/rules.txt src/u01.txt"; kcfg CHECK_GUIDE_FILE "$LGUIDE"; kcfg UNIT_CHECK_TIMEOUT_SEC "120"; kcfg FAST_CHECK_TIMEOUT_SEC "120"
  run; expect_req 01-intake worker NEW "L/$1"
  SIM_SIDE='echo "worker 01 edits an in-scope policy file" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "L/$1: unit01 dispatch 실패"
}
l_stale() { # label — 방금 바꾼 것 때문에 수용 직전 입력 지문이 달라 불수용. 새 요청·unit 완료·CLI 호출 없음
  run; [ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log" && grep -q '입력 지문' "$TMP/run.log" \
    || { tail -8 "$TMP/run.log"; fail "L: $1 이(가) 바뀌었는데 결과가 수용됨 (rc $RC, $(status) / $(reason))"; }
  [ "$(req_count)" = 1 ] && [ ! -e .agent-work/units/01-intake/done.json ] && [ ! -s "$CLI_LOG" ] || fail "L: $1 불수용인데 새 요청·unit 완료·CLI 호출이 생김"
}
lfp() { # scope-file → 지금 설정·작업 트리의 검사 입력 지문(헬퍼 직접 호출 — 모델·검사 명령 0회)
  ( set -e; source "$LOADER"; source .claude/skills/feature/scripts/fast-check.sh; check_plan_input_fingerprint .agent-work/units/01-intake/check-plan.json "$1" )
}
# 워커가 자기 scope 안의 선언된 정책 파일을 고친 결과는 수용된다(과잉 차단 없음)
l_setup "scope 안 정책 파일"
jq -e '[.checks[0].policy_paths[].path] == ["src/u01.txt","tools/rules.txt"]' .agent-work/units/01-intake/check-plan.json >/dev/null || fail "L: 픽스처 — 계획의 선언 경로가 다름"
run; expect_req 02-drop worker RESUME "L/unit02"
[ -f .agent-work/units/01-intake/done.json ] && grep -q 'in-scope policy file' src/u01.txt || fail "L: scope 안 정책 파일을 고친 워커 결과가 수용되지 않음"
# 지문 자체(헬퍼): 쓰기 범위 안 정책 파일의 내용은 지문 밖, 범위 밖 정책 파일의 내용은 지문 안. 같은 파일도 쓰기 범위가 다르면(다른 unit 의 턴) 지문 안이다
l_scope1=".agent-work/units/01-intake/scope.json"; l_scope2=".agent-work/units/02-drop/scope.json"
f1="$(lfp "$l_scope1")"; f2="$(lfp "$l_scope2")"; [ "${#f1}" = 64 ] && [ "${#f2}" = 64 ] || fail "L: 검사 입력 지문 계산 실패"
echo "more in-scope edits" >> src/u01.txt
[ "$(lfp "$l_scope1")" = "$f1" ] || fail "L: 쓰기 범위 안 정책 파일의 변경이 입력 지문을 바꿈(정상 구현을 낡은 요청으로 만든다)"
[ "$(lfp "$l_scope2")" != "$f2" ] || fail "L: 다른 unit 의 턴에서 고칠 수 없는 정책 파일(src/u01.txt)의 변경이 입력 지문에 없음"
f1="$(lfp "$l_scope1")"; echo "rules v2" > tools/rules.txt
[ "$(lfp "$l_scope1")" != "$f1" ] || fail "L: 쓰기 범위 밖 정책 파일(tools/rules.txt)의 내용 변경이 입력 지문에 없음"
f1="$(lfp "$l_scope1")"; echo "unrelated" >> src/outside.txt
[ "$(lfp "$l_scope1")" = "$f1" ] || fail "L: 선언되지 않은 범위 밖 파일의 변경이 입력 지문을 바꿈(무관한 파일로 요청이 낡는다)"
# 파이프라인: 워커가 고칠 수 없는(scope 밖) 정책 파일이 요청 발행 뒤 바뀌면 결과를 수용하지 않는다 — 추적되는 파일이면 기존 범위 검사(SCOPE_VIOLATION)가 먼저 멈춘다
l_setup "scope 밖 정책 파일"; echo "rules v2 (changed outside the worker)" > tools/rules.txt
run; [ "$RC" = 2 ] && { [ "$(reason)" = SCOPE_VIOLATION ] || grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log"; } && [ ! -e .agent-work/units/01-intake/done.json ] && [ "$(req_count)" = 1 ] \
  || { tail -8 "$TMP/run.log"; fail "L: scope 밖 정책 파일이 바뀌었는데 결과가 수용됨 (rc $RC, $(status) / $(reason))"; }
grep -q 'rules v2' tools/rules.txt || fail "L: 범위 밖 변경이 자동 원복됨"
# 안내 문서의 내용이 바뀜(경로는 그대로, 스냅샷에 없는 파일)
l_setup "안내 문서"; echo "guide v2" > "$LGUIDE"
l_stale "안내 문서 내용"
# 제한 시간이 바뀜
l_setup "Unit 검사 제한 시간"; kcfg UNIT_CHECK_TIMEOUT_SEC "77"
l_stale "UNIT_CHECK_TIMEOUT_SEC"
l_setup "빠른 검사 제한 시간"; kcfg FAST_CHECK_TIMEOUT_SEC "77"
l_stale "FAST_CHECK_TIMEOUT_SEC"
kcfg UNIT_CHECK_CMD ""; kcfg UNIT_CHECK_POLICY_PATHS ""; kcfg CHECK_GUIDE_FILE ""; kcfg UNIT_CHECK_TIMEOUT_SEC "120"; kcfg FAST_CHECK_TIMEOUT_SEC "120"
pass "L. 검사 입력 지문 — scope 안 정책 파일을 고친 워커 결과는 수용(지문 불변), scope 밖 정책 파일은 지문 포함·불수용, 무관한 파일은 지문 밖, 안내 문서 내용·두 제한 시간의 변경은 NATIVE_STALE_REQUEST"

# ================= M. 구현 후 DOC_GAP 범위 확장 뒤 같은 Agent 의 RESUME =================
# unit 02 native 워커가 범위 밖 파일이 필요한 미결정을 낸다 → 사용자 답(답 줄에 확인한 파일 목록) + 범위 확장 요청 → 러너가 manifest 를 확장하고
# 검증자·디자이너 없이 같은 Agent 에 RESUME 요청 → 그 턴이 확장된 파일을 만들고 수용된다(NATIVE_STALE_REQUEST·WORKER_SESSION_MISMATCH 없음) → DONE.
reset_tree; [ ! -f .agent-work/doc-gap-resume.json ] || mv .agent-work/doc-gap-resume.json "$TMP/doc-gap-resume.before-M.json"
cp .agent-work/feature-scope.json "$TMP/scope.before-M.json"; cp .agent-work/implementation-units.json "$TMP/units.before-M.json"
cp .agent-work/decisions.md "$TMP/decisions.before-M.md"; cp .agent-work/approach.md "$TMP/approach.before-M.md"
GAP_JSON='{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u02.txt","paths":["src/u02.txt"],"decision_needed":"설정 위치 02","options":["범위 밖 설정 파일","코드 안"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
run; expect_req 01-intake worker NEW "M/unit01"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "M: unit01 dispatch 실패"
agentm="$SIM_LAST_AGENT"
run; expect_req 02-drop worker RESUME "M/unit02"
sim_agent "$GAP_JSON" || fail "M: unit02(gap) dispatch 실패"
run; [ "$RC" = 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(jq -r '.unit_id' .agent-work/doc-gap-resume.json)" = 02-drop ] || { tail -15 "$TMP/run.log"; fail "M: native 워커 gap 이 UNDECIDED 로 기록되지 않음 (rc $RC, $(status) / $(reason))"; }
printf -- '- [USER-QUESTION][scope=impl][worker-gap=02-drop#1] 설정 위치 02 → 범위 밖 설정 파일 [scope-ext=02-drop:src/u02-extra.txt]\n' >> .agent-work/decisions.md
printf '\n## 결정 02 (REQUIRED)\n설정은 src/u02-extra.txt 에 둔다.\n' >> .agent-work/approach.md
jq -n --arg fp "$(jq -r .gap_impl_fingerprint .agent-work/doc-gap-resume.json)" '{version:1, gap_tag:"worker-gap=02-drop#1", gap_impl_fingerprint:$fp, unit_files:{"02-drop":["src/u02-extra.txt"]}}' > .agent-work/doc-gap-scope-extension.json
: > "$CLI_LOG"
run; expect_req 02-drop worker RESUME "M/확장 뒤 unit02"
[ "$(req_get '.resume_agent_id')" = "$agentm" ] || fail "M: 확장 뒤 unit02 가 같은 Agent 재개가 아님"
jq -e '.scope_extension.state == "APPLIED" and .next_step == "WORKER_PENDING"' .agent-work/doc-gap-resume.json >/dev/null || fail "M: 확장 적용·수리 기록이 아님: $(jq -c '{next_step, scope_extension:.scope_extension.state}' .agent-work/doc-gap-resume.json)"
grep -q 'src/u02-extra.txt' "$(req_get '.prompt_path')" || fail "M: RESUME payload 에 확장된 파일이 없음"
# G2-3(V3): UNDECIDED 수용 → 사용자 답 → 재실행의 재개 턴은 사슬이 없어 규칙·문맥 full(러너 (재)실행 뒤 첫 워커 턴)
grep -q '^\[RULES RECHECK — 규칙 원문 재전달: 러너 (재)실행 뒤 첫 워커 턴' "$(req_get '.prompt_path')" && ctx_block "$(req_get '.prompt_path')" | grep -q '"completed_units"' \
  && grep -q '워커 문맥 전달 (unit 02-drop) \[worker\]: full — 러너 (재)실행 뒤 첫 워커 턴' "$TMP/run.log" \
  || fail "G2-3/M: UNDECIDED 답 뒤 재개 턴이 규칙·문맥 full 이 아님: $(grep '워커 규칙 전달\|워커 문맥 전달' "$TMP/run.log")"
! grep -q '^codex validator\|^codex other' "$CLI_LOG" || fail "M: 확장 뒤 검증자·디자이너가 호출됨: $(cat "$CLI_LOG")"
SIM_SIDE='echo "worker 02" >> src/u02.txt; echo "extra" > src/u02-extra.txt' sim_agent "$DONE_JSON" || fail "M: 확장 뒤 unit02 dispatch 실패"
run; expect_req 03-reassign worker RESUME "M/unit03"
[ -f .agent-work/units/02-drop/done.json ] && [ -f src/u02-extra.txt ] && ! grep -q 'NATIVE_STALE_REQUEST\|WORKER_SESSION_MISMATCH' "$TMP/run.log" || { tail -12 "$TMP/run.log"; fail "M: 확장 뒤 RESUME 결과가 수용되지 않음"; }
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "M: unit03 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || { tail -15 "$TMP/run.log"; fail "M: DONE 이 아님 (rc $RC, $(status) / $(reason))"; }
! grep -q '^claude\|codex WORKER\|^codex validator' "$CLI_LOG" || fail "M: 워커 CLI·검증자가 불림: $(cat "$CLI_LOG")"
[ "$(jq -r '.next_step' .agent-work/doc-gap-resume.json)" = RESOLVED ] || fail "M: doc-gap 이 RESOLVED 가 아님"
pass "M. native unit 워커 gap → 답 줄 결속 + 범위 확장 → 검증자·디자이너 0회로 같은 Agent RESUME, 확장된 파일을 만든 결과 수용(NATIVE_STALE_REQUEST·세션 불일치 없음) → DONE"
mv .agent-work/doc-gap-resume.json "$TMP/doc-gap-resume.after-M.json"
cp "$TMP/scope.before-M.json" .agent-work/feature-scope.json; cp "$TMP/units.before-M.json" .agent-work/implementation-units.json
cp "$TMP/decisions.before-M.md" .agent-work/decisions.md; cp "$TMP/approach.before-M.md" .agent-work/approach.md; mv src/u02-extra.txt "$TMP/u02-extra.after-M.txt"

echo "[SMOKE OK] native worker guards (F·G·H·I·J·K·L·M)"
