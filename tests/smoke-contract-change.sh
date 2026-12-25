#!/usr/bin/env bash
# =============================================================
# tests/smoke-contract-change.sh — 실행 중 계약 변경의 수용 전 게이트(scripts/contract-change.sh) 회귀. 모델·네트워크 호출 없음(역할 CLI 는 목).
#   G1. 구현 합의 확정·unit 01 완료 뒤 unit 01 closure 의 DEC 수정 초안 → 일반 실행이 수용 전에 CONTRACT_CHANGE_APPROVAL_REQUIRED(모델 0회, 정본·원장·완료 기록·작업 트리 불변)
#       계획: impl 재합의 + unit 01 재실행 + 사슬(뒤 완료 unit)
#   G2. 미리 보기(--contract-impact --json)가 같은 계획 ID 를 내고 반복해도 권위 상태가 그대로다. 계약과 무관한 파일(notes·live.log) 변경은 ID 를 바꾸지 않는다
#   G3. 표기만 다른 canonical no-op 초안 → NO_EFFECT
#   G4. 계획 뒤 작업 트리 변경 → 이전 계획 적용 거부(CONTRACT_CHANGE_PLAN_STALE, 정본 불변)
#   G5. 승인된 계획 적용 → 정본 = 후보, 모델 0회, 기록 보관. 같은 계획 재적용은 효과 없음. CONTRACT_PREFLIGHT_CMD 미설정 IMPL 수용은 SKIPPED(통과로 세지 않음)
#   G6. ledger 뒤에 직접 붙인 USER_DECISION(scope=impl) → 동기화 전에 같은 게이트(ledger 불변)
#   N1. native 요청 PREPARED + 충돌 변경 → 승인 계획에 DISCARD_PREPARED_REQUEST. 적용 → 요청 ABANDONED 보존·pending 치움
#   N2. native 요청 DISPATCHED·RESULT_READY + 변경 → BLOCKED, 적용 거부
#   T1. 적용 도중 중단(요청 보류 뒤 / 정본 수용 뒤) → 다음 실행이 되돌림·마저 적용(중복 효과 없음)
#   D1. 워커 진입 전(합의 전) 초안은 기존 흐름 그대로(게이트 판정 SAFE — 추가 승인 없음)
#   (AC-05 의 적용된 범위 확장 뒤 체크포인트 이동은 tests/smoke-doc-gap-scope-extension.sh S10 이 본다)
#   K1. 사슬: unit 01~03 완료 뒤 unit 01 변경 → 사슬 정지를 효과로만 안내. 적용 뒤 일반 실행도 같은 사유로 워커 호출·원복 없이 멈춘다.
#   G7·L1·L2·PF·AH·AP·A1. 바뀐 계획 파일 거부 · 러너 락·요청 락 경합 · 적용 직전 preflight 실패 · 끊긴 적용 이력·다른 파일을 가리키는 pending 위의 적용 거부(아무것도 바꾸지 않음) · 요청 ABANDONED 직후 중단의 멱등 복구
#   H1. --contract-change-hold 로 차단된 후보 보관 · H1b~g --contract-change-restore(성공·충돌 거부·중단 재실행·보관 종류와 무관한 충돌·보관본 무결성·중단 뒤 일반 실행의 G0 복구)
#   W1·D2. WORKER_PENDING gap 위의 DEC 수정은 SAFE 가 아님 · 거부되는 초안과 함께 온 새 결정도 승인 계획(DEFER 우회 없음)
#   C2. 정상 DOC_GAP 해결(gap 답 + 현재 gap key 에 결속된 최소 DEC) → 기존 재개 그대로(추가 승인·검증자 재호출 없음, 완료 unit·합의 유지)
#   C3. --supersede-doc-gap → 체크포인트를 옮기지 않고 SUPERSEDED 로 닫는다(파일·기록 보존)
# =============================================================
# 공유 상태가 필요한 절은 같은 묶음에서 실행한다: K2는 f1, P22는 P21의 피처를 이어 쓴다.
# J1(discard). 승인된 계약 변경이 폐기한 PREPARED 요청의 unit 은 사슬 복구 계획에 들어가고, 승인된 복구가 그 unit 을 새로 호출한다.
# 공용 준비: tests/contract-change-fixture.sh. 2차·3차 리뷰가 재현한 사례는 tests/smoke-contract-change-review-regressions.sh 에 있다.
# smoke-shards: lifecycle | gap | safety | discard
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/contract-change-fixture.sh"

if smoke_case lifecycle; then
# ===== D1 + 준비: 설계·구현 초안(워커 진입 전 — 기존 흐름), unit 01 완료, unit 02 워커 실패로 멈춤 =====
use f1
expect "준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f1 "${UNITS[@]}" || fail "설계 fixture 실패"
expect "D1 설계 초안" 3 IMPL_DOCS_MISSING
[ "$(calls)" = validator ] || fail "D1: 설계 초안 수용 뒤 호출이 검증자 1회가 아님: $(calls)"
[ ! -d "$AW/contract-change/plans" ] || fail "D1: 워커 진입 전 초안에 변경 계획을 남겼다"
contract_fixture_json f1 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_LOG"; : > "$MOCK_STATE/fail-02"
rc="$(run)"; [ "$rc" != 0 ] || fail "준비: unit 02 실패가 멈추지 않음"
[ -f "$AW/units/01-core/done.json" ] && [ -f "$AW/implementation-units.lock.json" ] || { tail -20 "$TMP/run.log" >&2; fail "준비: unit 01 완료·lock 이 없음: $(calls)"; }
case "$(calls)" in validator\|worker\ 01-core\|worker\ 02-more*) ;; *) fail "준비: 호출이 다름: $(calls)";; esac
rm -f "$MOCK_STATE/fail-02"
pass "D1: 워커 진입 전 설계·구현 초안은 기존 흐름(추가 승인·계획 없음) — unit 01 완료, unit 02 진행 중으로 멈춤"

# ===== G1. unit 01 closure 의 DEC 수정 → 수용 전 차단 =====
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
[ -n "$DEC1" ] && [ "$DEC1" != null ] || fail "G1: unit 01 의 DEC 를 찾지 못함"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Changed after implementation."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "G1 차단" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
[ ! -s "$MOCK_LOG" ] || fail "G1: 모델 호출이 있었다: $(calls)"
[ "$(auth_sum)" = "$before" ] || fail "G1: 권위 상태가 바뀌었다"
PLAN="$(ls "$AW"/contract-change/plans/*.json)"; PID="$(jq -r .plan_id "$PLAN")"
# 승인 대기 계획: 이 멈춤의 run-state history 항목에 후보 정본 sha 와 함께 실린다. 같은 계획의 멈춤이 이어지면 처음 시각(since)을 잇는다
stop_plan() { jq -c '.history | last | .plan' "$AW/run-state.json"; }
jq -e --arg p "$PID" --arg c "$(jq -r .binding.candidate_canonical_sha256 "$PLAN")" \
  '.history | last | .status == "NEED_USER" and .reason == "CONTRACT_CHANGE_APPROVAL_REQUIRED" and .plan.id == $p and .plan.candidate_canonical_sha256 == $c and .plan.since == .at' \
  "$AW/run-state.json" >/dev/null || fail "G1: 멈춤 항목에 기다리는 계획이 없음: $(stop_plan)"
aw_first="$(stop_plan | jq -r .since)"; sleep 1
expect "G1 반복" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
jq -e --arg p "$PID" --arg at "$aw_first" '.history | last | .plan.id == $p and .plan.since == $at and .at != $at' "$AW/run-state.json" >/dev/null \
  || fail "G1: 같은 계획의 반복 멈춤이 대기 시작을 잇지 않음: $(stop_plan)"
[ ! -e "$AW/contract-change/awaiting.json" ] || fail "G1: 따로 쓰는 대기 기록이 남았다"
[ ! -s "$MOCK_LOG" ] && [ "$(auth_sum)" = "$before" ] || fail "G1 반복: 모델 호출 또는 권위 상태 변경"
jq -e '.verdict == "APPROVAL_REQUIRED" and (.effects.reconsensus | index("impl")) and (.effects.units_rerun == ["01-core"]) and (.effects.units_kept == [])
       and (.protected | index("WORKER_ENTERED")) and .binding.draft' "$PLAN" >/dev/null || fail "G1: 계획 내용이 다름: $(jq -c '{verdict,effects,protected}' "$PLAN")"
grep -qF -- "--contract-change-apply $PID" "$TMP/run.log" || fail "G1: 적용 명령 안내가 없음"
# 재실행 unit 의 바뀐 필드와 문구만 여부(DEC-011): DEC contract 문구 = 확정 가능 / 테스트 기대(observable_assertion) = 확정 대상 아님
jq -e --arg d "$DEC1" '.effects.units_rerun_fields == [{id:"01-core", changes:[{id:$d, path:"/contract", op:"MODIFY"}], text_only:true}]' "$PLAN" >/dev/null \
  || fail "G1: 계획에 재실행 unit 의 바뀐 필드·문구만 판정이 없음: $(jq -c '.effects.units_rerun_fields' "$PLAN")"
grep -qF "01-core 의 바뀐 필드: $DEC1/contract — 문구만(확정 가능)" "$TMP/run.log" || fail "G1: 계획 요약에 바뀐 필드·문구만 표시가 없음"
TST1="$(jq -r '[.implementation.tests[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" --arg t "$TST1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Changed after implementation."
  | (.implementation.tests[] | select(.id == $t) | .observable_assertion) |= . + " Also logs it."' "$AW/feature-contract.json" > "$TMP/edit-tst.json"; put "$TMP/edit-tst.json"
plan_json | jq -e --arg t "$TST1" '.effects.units_rerun_fields[0] | .id == "01-core" and .text_only == false and any(.changes[]; .id == $t and .path == "/observable_assertion")' >/dev/null \
  || fail "G1: 테스트 기대가 바뀐 unit 이 문구만으로 판정되거나 바뀐 필드가 없음: $(plan_json | jq -c '.effects.units_rerun_fields')"
put "$TMP/edit.json"
pass "G1: 구현 합의 확정·unit 01 완료 뒤 DEC 수정 → 수용 전 CONTRACT_CHANGE_APPROVAL_REQUIRED(impl 재합의·unit 01 재실행 표시, 모델 0회, 권위 상태 불변)"

# ===== G2. 미리 보기의 결정성 =====
j1="$(plan_json)"; j2="$(plan_json)"
[ "$(jq -r .plan_id <<< "$j1")" = "$PID" ] && [ "$(jq -r .plan_id <<< "$j2")" = "$PID" ] || fail "G2: 미리 보기 계획 ID 가 게이트와 다르거나 반복마다 다름: $(jq -r .plan_id <<< "$j1") / $(jq -r .plan_id <<< "$j2") / $PID"
echo "memo" >> "$AW/notes.md"; echo "x" >> "$AW/live.log"
[ "$(plan_json | jq -r .plan_id)" = "$PID" ] || fail "G2: 계약과 무관한 파일 변경이 계획 ID 를 바꿨다"
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "G2: 미리 보기가 권위 상태를 바꾸거나 모델을 불렀다"
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -qF "판정 APPROVAL_REQUIRED (계획 ID $PID)" "$TMP/impact.txt" || fail "G2: 사람용 미리 보기에 같은 계획이 없음"
pass "G2: --contract-impact(--json)는 같은 계획 ID — 반복·무관 파일 변경에 불변, 권위 상태·모델 0회"

# ===== G3. canonical no-op =====
mv "$AW/contract-draft.toon" "$TMP/held.toon"
fc encode "$AW/feature-contract.json" | sed 's/[[:space:]]*$//' > "$AW/contract-draft.toon"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
[ "$(plan_json | jq -r .verdict)" = NO_EFFECT ] || fail "G3: 같은 정본의 초안이 NO_EFFECT 가 아님: $(plan_json | jq -c '{verdict,effects}')"
mv "$TMP/held.toon" "$AW/contract-draft.toon"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
pass "G3: 같은 canonical 바이트의 초안 → NO_EFFECT"

# ===== G4. 계획 뒤 작업 트리 변경 → 이전 계획 적용 거부 =====
echo "user edit" >> "$WT/src/c.txt"
before2="$(auth_sum)"
expect "G4 노후 계획" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$PID"
[ "$(auth_sum)" = "$before2" ] && [ ! -s "$MOCK_LOG" ] || fail "G4: 노후 계획 거부가 상태를 바꾸거나 모델을 불렀다"
(cd "$WT" && git checkout -q -- src/c.txt) || fail "G4: 테스트 파일 복원 실패"
pass "G4: 계획 뒤 작업 트리가 바뀌면 이전 계획을 적용하지 않는다(정본 불변)"

# ===== G5. 승인된 계획 적용 · 중복 적용 =====
cand="$(jq -r .binding.candidate_canonical_sha256 "$PLAN")"
expect "G5 적용" 0 - --contract-change-apply "$PID"
[ "$(sha < "$AW/feature-contract.json")" = "$cand" ] && [ ! -s "$MOCK_LOG" ] && [ -f "$AW/contract-change/applied/$PID/txn.json" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ ! -f "$AW/contract-draft.toon" ] || fail "G5: 적용 결과가 다름(정본 $(sha < "$AW/feature-contract.json") / 후보 $cand / 호출 $(calls))"
grep -q 'CONTRACT_CHANGE_APPLIED' "$TMP/run.log" || fail "G5: 적용 결과 블록이 없음"
# IMPL 계약 수용인데 CONTRACT_PREFLIGHT_CMD 미설정 — preflight 는 SKIPPED 로 이름과 이유를 남기고 통과로 세지 않는다(기록·통과 줄 없음)
[ "$(jq -r .stage "$AW/feature-contract.json")" = IMPL ] \
  && grep -q '\[contract-preflight\] 생략(SKIPPED): CONTRACT_PREFLIGHT_CMD 미설정 — 실행하지 않았다(통과로 집계하지 않음)' "$TMP/run.log" \
  && ! grep -q '\[contract-preflight\] #[0-9]* 통과' "$TMP/run.log" && [ ! -e "$AW/contract-preflight" ] \
  || fail "G5: IMPL 수용의 미설정 preflight 가 SKIPPED(통과 아님)로 남지 않음: $(grep -F '[contract-preflight]' "$TMP/run.log")"
applied="$(auth_sum)"
rc="$(run --contract-change-apply "$PID")"; [ "$rc" = 2 ] && [ "$(auth_sum)" = "$applied" ] && [ ! -s "$MOCK_LOG" ] || fail "G5: 같은 계획 재적용이 거부되지 않음(rc $rc)"
pass "G5: 승인된 계획 적용 — 정본 = 후보, 모델 0회, 기록 보관. 같은 계획 재적용은 효과 없음"

# 적용 뒤 일반 실행: 기존 게이트로 impl 재합의 → unit 01 재실행(뒤 완료 unit 없음) → 나머지 → 리뷰
expect "G5 재개" 0 - ; [ "$(calls)" = 'validator|worker 01-core|worker 02-more|worker 03-last|reviewer' ] || fail "G5: 적용 뒤 재개 호출이 계획과 다름: $(calls)"
pass "G5: 적용 뒤 일반 실행은 계획대로 impl 재합의·unit 01 재실행으로 이어진다"

# ===== G6. ledger 뒤 직접 붙인 결정 =====
use f2
expect "f2 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f2 "${UNITS[@]}" && expect "f2 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f2 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ -f "$AW/units/01-core/done.json" ] || fail "f2 준비: unit 01 미완료"
ledger="$(jq -c .journal "$AW/contract-state.json")"
CONTRACT_FIXTURE_QUESTION="Use cache?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "G6 직접 결정" 2 CONTRACT_CHANGE_UNKNOWN
[ "$(jq -c .journal "$AW/contract-state.json")" = "$ledger" ] && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "G6: ledger·권위 상태가 바뀌거나 모델을 불렀다"
jq -e '(.binding.candidate_decisions | length) == 1 and (.effects.reconsensus | index("impl")) and (.binding.draft | not) and (.effects.units_unknown == [{"id":"01-core","status":"IMPACT_REQUIRED"}])' "$(ls -t "$AW"/contract-change/plans/*.json | head -1)" >/dev/null \
  || fail "G6: 계획이 새 결정을 후보로 다루지 않음"
# 이 대기 중의 답 기록(--record-decision)은 run-state 를 쓰지 않으므로 멈춤 항목에 실린 기다리는 계획도 그대로다
g6_state="$(sha < "$AW/run-state.json")"; g6_plan="$(jq -c '.history | last | .plan' "$AW/run-state.json")"
[ "$g6_plan" != null ] || fail "G6: 멈춤 항목에 기다리는 계획이 없음"
printf '%s\n' '{"version":1}' > "$TMP/g6-record.json"
run --record-decision "$TMP/g6-record.json" > /dev/null
[ "$(sha < "$AW/run-state.json")" = "$g6_state" ] && [ ! -e "$AW/contract-change/awaiting.json" ] \
  || fail "G6: --record-decision 이 run-state 의 대기 계획을 바꿨다: $g6_plan → $(jq -c '.history | last | .plan' "$AW/run-state.json")"
pass "G6: ledger 뒤 직접 붙인 USER_DECISION(어느 unit 에도 결속되지 않은 전역 결정) → 동기화 전에 CONTRACT_CHANGE_UNKNOWN(완료 unit 01 의 영향 판정 불가, ledger 불변, 모델 0회)"

# ===== N1. native PREPARED 요청 + 충돌 변경 =====
ND="$AW/native-agent"; mkdir -p "$ND/requests"
fake_request PREPARED
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "N1 차단" 2 -
NPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"; NPID="$(jq -r .plan_id "$NPLAN")"
jq -e 'any(.actions[]; .action == "DISCARD_PREPARED_REQUEST" and .request_id == "native-smoke") and (.protected | index("ACTIVE_NATIVE_REQUEST"))' "$NPLAN" >/dev/null || fail "N1: 계획에 요청 폐기 조치가 없음"
[ "$(auth_sum)" = "$before" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] || fail "N1: 게이트가 요청·상태를 바꿨다"
expect "N1 적용" 0 - --contract-change-apply "$NPID"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] && [ ! -f "$ND/pending.json" ] && [ -f "$ND/abandoned/native-smoke.pending.json" ] \
  && [ "$(jq -r .superseded_by_plan "$ND/requests/native-smoke.json")" = "$NPID" ] && [ ! -s "$MOCK_LOG" ] || fail "N1: 요청이 보존·폐기되지 않음"
pass "N1: PREPARED 요청 + 충돌 변경 → 승인 계획에 요청 폐기, 적용 시 ABANDONED 로 보존(요청 파일 그대로)"

# ===== N2. 처리 중인 요청 → BLOCKED =====
for st in DISPATCHED RESULT_READY DISPATCHING; do
  rm -f "$ND/pending.json"; fake_request "$st"
  CONTRACT_FIXTURE_QUESTION="Q $st?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
  before="$(auth_sum)"; : > "$MOCK_LOG"
  expect "N2 $st" 2 CONTRACT_CHANGE_BLOCKED
  BPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"
  jq -e 'any(.blocked[]; .code == "NATIVE_REQUEST_ACTIVE")' "$BPLAN" >/dev/null && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "N2 $st: 차단·불변이 아님"
  expect "N2 $st 적용 거부" 2 CONTRACT_CHANGE_NOT_APPLICABLE --contract-change-apply "$(jq -r .plan_id "$BPLAN")"
  [ "$(jq -r .state "$ND/requests/native-smoke.json")" = "$st" ] && [ "$(auth_sum)" = "$before" ] || fail "N2 $st: 적용 거부가 상태를 바꿨다"
  # 다음 반복을 위해 붙인 결정을 ledger 로 넘긴다(요청을 치운 상태의 적용)
  rm -f "$ND/pending.json"
  expect "N2 $st 정리" 2 -
  expect "N2 $st 정리 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"
done
pass "N2: DISPATCHING·DISPATCHED·RESULT_READY 요청 위의 변경 → CONTRACT_CHANGE_BLOCKED, 적용 거부(요청·상태 불변, 모델 0회)"

# ===== T1. 적용 도중 중단과 복구 =====
fake_request PREPARED
jq '.approach.decisions[0].contract |= . + " T1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "T1 계획" 2 -
TPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"; base_sha="$(sha < "$AW/feature-contract.json")"
FEATURE_CONTRACT_CHANGE_FAULT=after-hold expect "T1 요청 보류 뒤 중단" 97 - --contract-change-apply "$TPID"
[ -f "$AW/contract-change/txn.json" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = HELD_FOR_CONTRACT_CHANGE ] && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] \
  || fail "T1: 중단 지점 상태가 다름"
: > "$MOCK_LOG"; expect "T1 되돌림" 2 -
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ ! -f "$AW/contract-change/txn.json" ] && ls "$AW"/contract-change/aborted-"$TPID"-*.json >/dev/null 2>&1 \
  && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ ! -s "$MOCK_LOG" ] || fail "T1: 커밋 전 중단이 되돌려지지 않음"
TPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"
FEATURE_CONTRACT_CHANGE_FAULT=after-commit expect "T1 수용 뒤 중단" 97 - --contract-change-apply "$TPID"
[ -f "$AW/contract-change/txn.json" ] && [ "$(sha < "$AW/feature-contract.json")" != "$base_sha" ] || fail "T1: 수용 뒤 중단 지점 상태가 다름"
lines="$(wc -l < "$AW/decisions.jsonl")"
: > "$MOCK_LOG"; rc="$(run --contract-impact)"
[ -f "$AW/contract-change/txn.json" ] || fail "T1: 미리 보기가 복구를 실행했다(읽기 전용 위반)"
rc="$(run)"
[ ! -f "$AW/contract-change/txn.json" ] && [ -f "$AW/contract-change/applied/$TPID/txn.json" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] \
  && [ "$(grep -c '"type":"USER_DECISION"' "$AW/decisions.jsonl")" = "$(head -n "$lines" "$AW/decisions.jsonl" | grep -c '"type":"USER_DECISION"')" ] \
  && [ "$(grep -c "$TPID" "$AW/contract-change/applied.jsonl")" = 1 ] || { tail -20 "$TMP/run.log" >&2; fail "T1: 커밋 뒤 중단이 마저 적용되지 않음(또는 중복 효과)"; }
pass "T1: 적용 중단 — 커밋 전이면 요청·정본을 되돌리고, 커밋 뒤면 남은 단계를 한 번만 마저 한다(모델 0회)"

# ----- K2. DONE 피처의 계약 변경은 차단 -----
use f1
[ "$(jq -r .status "$AW/run-state.json")" = DONE ] || fail "K2 전제: f1 이 DONE 이 아님"
jq '.approach.decisions[0].contract |= . + " After done."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "K2 DONE 차단" 2 CONTRACT_CHANGE_BLOCKED
jq -e 'any(.blocked[]; .code == "FEATURE_FINISHED")' "$(latest_plan)" >/dev/null && [ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "K2: DONE 피처의 변경이 차단되지 않음"
expect "K2 적용 거부" 2 CONTRACT_CHANGE_NOT_APPLICABLE --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
expect "K2 보관" 0 - --contract-change-hold
: > "$MOCK_LOG"; expect "K2 보관 뒤 일반 실행" 0 -
[ "$(jq -r .status "$AW/run-state.json")" = DONE ] && [ ! -s "$MOCK_LOG" ] || fail "K2: 보관 뒤 일반 실행이 DONE 그대로가 아니거나 모델을 불렀다($(jq -r .status "$AW/run-state.json") / $(calls))"
pass "K2: DONE 피처의 계약 변경 → CONTRACT_CHANGE_BLOCKED(FEATURE_FINISHED), 적용 거부(재개 경로가 없는 변경을 적용하지 않는다)"
smoke_case_done lifecycle; fi

if smoke_case gap; then
# ===== C1·C2·C3. DOC_GAP 체크포인트 =====
use f3
expect "f3 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f3 "${UNITS[@]}" && expect "f3 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f3 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; : > "$MOCK_LOG"
expect "f3 gap" 2 UNDECIDED
done_sha="$(sha < "$AW/units/01-core/done.json")"; consensus_sha="$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)"
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_LOG"
expect "C2 gap 해결" 0 -
[ "$(calls)" = 'worker 02-more|worker 03-last|reviewer' ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done_sha" ] \
  && [ "$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)" = "$consensus_sha" ] && [ ! -d "$AW/contract-change/plans" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "C2: 정상 gap 해결이 기존 흐름과 다름: $(calls)"; }
pass "C2: 정상 DOC_GAP 해결 — 추가 승인·계획·검증자 재호출 없이 기존 재개(완료 unit 01·합의 유지)"
use f4
expect "f4 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f4 "${UNITS[@]}" && expect "f4 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f4 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f4 gap" 2 UNDECIDED
gap_before="$(jq -c 'del(.updated_at, .next_step)' "$AW/doc-gap-resume.json")"; : > "$MOCK_LOG"
TOKEN="f4:$(jq -r .event_id "$AW/doc-gap-resume.json"):$(sha < "$AW/doc-gap-resume.json")"
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact) > "$TMP/impact.txt" 2>&1
grep -qF -- "--supersede-doc-gap $TOKEN" "$TMP/impact.txt" || fail "C3: 미리 보기에 닫을 체크포인트 대상이 없음"
rc="$(run --supersede-doc-gap "f3:$(jq -r .event_id "$AW/doc-gap-resume.json"):$(sha < "$AW/doc-gap-resume.json")")"
[ "$rc" = 1 ] && [ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WAITING_USER ] || fail "C3: 다른 피처의 대상으로 체크포인트를 닫았다(rc $rc)"
rc="$(run --supersede-doc-gap "f4:other-event:$(sha < "$AW/doc-gap-resume.json")")"
[ "$rc" = 1 ] && [ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WAITING_USER ] || fail "C3: 다른 gap 이벤트의 대상으로 체크포인트를 닫았다(rc $rc)"
expect "C3 supersede" 0 - --supersede-doc-gap "$TOKEN"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = SUPERSEDED ] && [ "$(jq -c 'del(.updated_at, .next_step, .superseded_from, .superseded_reason)' "$AW/doc-gap-resume.json")" = "$gap_before" ] \
  && [ ! -s "$MOCK_LOG" ] || fail "C3: supersede 가 체크포인트를 보존하지 않음"
rc="$(run --supersede-doc-gap "$TOKEN")"; [ "$rc" = 1 ] || fail "C3: 이미 닫힌 체크포인트를 다시 닫았다(rc $rc)"
pass "C3: --supersede-doc-gap — 파일을 옮기지 않고 SUPERSEDED 로 닫는다(기록 보존, 모델 0회, 두 번째는 거부)"

# ===== W1·D2. 고정된 gap 체크포인트(WORKER_PENDING) 위의 DEC 수정 · 거부된 초안과 함께 온 새 결정 =====
use f6
expect "f6 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f6 "${UNITS[@]}" && expect "f6 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f6 IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/undecided-02"; expect "f6 gap" 2 UNDECIDED
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl WORKER_GAP '02-more#1'
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
: > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
[ "$(jq -r .next_step "$AW/doc-gap-resume.json")" = WORKER_PENDING ] || { tail -20 "$TMP/run.log" >&2; fail "W1 전제: gap 체크포인트가 WORKER_PENDING 이 아님($(jq -r .next_step "$AW/doc-gap-resume.json"))"; }
jq '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Use state B after the fix was fixed."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
rc="$(run)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "W1: 지문이 고정된 gap 체크포인트 위 DEC 수정이 승인 없이 지나갔다 ($rc/$(reason))";; esac
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "W1: 상태·모델을 건드렸다"
pass "W1: WORKER_PENDING(지문 고정) gap 체크포인트 위의 gap DEC 수정 → SAFE 가 아니라 승인 계획($(reason))"
expect "W1 보관" 0 - --contract-change-hold
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
CONTRACT_FIXTURE_QUESTION="Cache?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
jq '.units[0].unexpected_field = 1' "$AW/feature-contract.json" > "$TMP/edit.json"; fc encode "$TMP/edit.json" > "$AW/contract-draft.toon" 2>/dev/null || jq . "$TMP/edit.json" > "$AW/contract-draft.toon"
sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
: > "$MOCK_LOG"; rc="$(run)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "D2: 거부되는 초안과 함께 온 새 결정이 승인 없이 지나갔다 ($rc/$(reason))";; esac
[ "$(jq -r .journal.lines "$AW/contract-state.json")" = "$ledger_lines" ] && [ ! -s "$MOCK_LOG" ] || fail "D2: 새 결정이 ledger 에 들어갔거나 모델을 불렀다"
jq -e '.binding.draft == false and (.binding.candidate_decisions | length) == 1' "$(ls -t "$AW"/contract-change/plans/*.json | head -1)" >/dev/null || fail "D2: 결정만의 계획이 아님"
pass "D2: 초안이 거부돼도 함께 붙인 새 결정은 승인 계획으로 멈춘다(ledger 불변 — DEFER 우회 없음)"
smoke_case_done gap; fi

if smoke_case safety; then
# ===== K1. 사슬: unit 01~03 완료 뒤(리뷰 전 — 피처는 DONE 이 아니다) unit 01 의 계약 변경 =====
use f5
SAFETY_BASE_UNITS=("${UNITS[@]}")
UNITS+=("04-wip:src/d.txt:tests/d.sh" "05-next:src/e.txt:tests/e.sh")
expect "f5 준비" 3 DESIGN_MISSING
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  printf 'ready\n' > "$WT/검사 자료.txt"
fi
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f5 "${UNITS[@]}" && expect "f5 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f5 IMPL "${UNITS[@]}" | jq --arg late "${RECOVERY_LATE_FIXTURE:-0}" '
 .units[0].targeted_test.argv = (if $late == "1" then ["tests/recovery-late.sh"] else ["grep","-qx","worker 01-core","src/a.txt"] end)
 | .units[1].targeted_test.argv = ["grep","-qx","worker 02-more","src/b.txt"]
 | .units[2].targeted_test.argv = ["grep","-qx","worker 03-last","src/c.txt"]
 | .units[3].targeted_test.argv = ["grep","-qx","worker 04-wip","src/d.txt"]
 | .units[4].targeted_test.argv = ["grep","-qx","worker 05-next","src/e.txt"]' > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/partial-04"; rc="$(run)"; rm -f "$MOCK_STATE/partial-04"
[ "$rc" != 0 ] && [ "$(jq -r .status "$AW/run-state.json")" != DONE ] &&
  grep -Fxq 'partial work' "$WT/src/d.txt" || fail "f5: 04의 기록된 미완료 작업이 남은 채 멈추지 않음(rc $rc)"
for u in 01-core 02-more 03-last; do [ -f "$AW/units/$u/done.json" ] || fail "f5: unit $u 미완료"; done
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Chain change."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
before="$(auth_sum)"; : > "$MOCK_LOG"
expect "K1 차단" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
KPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"
jq -e '.effects.units_rerun == ["01-core"] and .effects.units_chain_after_first_rerun == ["02-more","03-last"]
       and .effects.unit_checkpoint_chain_stop == {reason:"UNIT_CHECKPOINT_CHAIN_STALE", stale_unit:"01-core", chain_units:["02-more","03-last"], automatic_recovery:false}
       and (.actions | length) == 0
       and ([.cost.model_calls[] | select(. == "reviewer")] | length) == 1 and (.cost.model_calls | index("worker-unit:01-core")) != null
       and (.protected | index("WORKER_ENTERED"))' "$KPLAN" >/dev/null \
  || fail "K1: 사슬 계획이 다름: $(jq -c '{effects:(.effects|del(.native_request)), actions, cost}' "$KPLAN")"
[ "$(auth_sum)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || fail "K1: 권위 상태가 바뀌거나 모델을 불렀다"
grep -q '\[재개 주의\].*UNIT_CHECKPOINT_CHAIN_STALE.*계약 변경만 승인.*별도 사슬 복구 계획' "$TMP/run.log" \
  && ! grep -q 'NON_DESTRUCTIVE_RECOVERY' "$TMP/run.log" || fail "K1: 사람용 계획도 사슬 정지와 승인 범위를 보여야 한다"
chain_state() {
  ( cd "$WT" && git status --porcelain && git ls-files --stage && \
    find src .agent-work/units -type f -exec shasum -a 256 {} + | LC_ALL=C sort ) 2>/dev/null
}
chain_before="$(chain_state)"
pass "K1: 사슬 정지는 적용 조치가 아니라 예상 효과(01/02·03)로 표시한다 — 승인 범위는 계약 변경만, 모델 0회·상태 불변"
# The pre-tool hook is not involved. An older/stale flag may not authorize
# a different plan through the official runner either.
printf '%064d\n' 1 > "$P/.claude/ALLOW_CONTRACT_CHANGE"
old_token="$(sha < "$P/.claude/ALLOW_CONTRACT_CHANGE")"
rc=0
(cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --runner-approval --contract-change-apply "$(jq -r .plan_id "$KPLAN")") > "$TMP/run.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && grep -q 'reason=CONTRACT_CHANGE_APPROVAL_REQUIRED' "$TMP/run.log" &&
  [ "$(auth_sum)" = "$before" ] && [ "$(chain_state)" = "$chain_before" ] &&
  [ "$(sha < "$P/.claude/ALLOW_CONTRACT_CHANGE")" = "$old_token" ] && [ ! -s "$MOCK_LOG" ] ||
  { tail -12 "$TMP/run.log" >&2; fail "K1 승인 결속: 다른 계획 표식이 정본·작업·원장에 영향을 줌"; }
pass "K1 승인 결속: 이전 승인 표식은 다른 계획을 적용하지 않으며 그대로 보존"

# ===== G7·L1·L2·PF·A1: 적용의 승인 결속·동시성·preflight·중단 =====
ND="$AW/native-agent"; mkdir -p "$ND/requests"; fake_request PREPARED
expect "f5 계획" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
FPLAN="$(ls -t "$AW"/contract-change/plans/*.json | head -1)"; FPID="$(jq -r .plan_id "$FPLAN")"
jq -e 'any(.actions[]; .action == "DISCARD_PREPARED_REQUEST")' "$FPLAN" >/dev/null || fail "f5: 요청 폐기 조치가 없음"
base_sha="$(sha < "$AW/feature-contract.json")"
cp "$FPLAN" "$TMP/plan.keep"; jq '.actions = [.actions[] | select(.action != "DISCARD_PREPARED_REQUEST")]' "$TMP/plan.keep" > "$FPLAN"
before="$(auth_sum)"
expect "G7 바뀐 계획 파일" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
[ "$(auth_sum)" = "$before" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] || fail "G7: 바뀐 계획 파일로 무언가 적용됐다"
cp "$TMP/plan.keep" "$FPLAN"
pass "G7: 보관된 계획 파일의 조치를 바꾸면 같은 ID 라도 적용하지 않는다"
sleep 120 & holder=$!
mkdir "$AW/.runner.lock" && echo "$holder" > "$AW/.runner.lock/pid"
rc="$(run --contract-change-apply "$FPID")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -rf "$AW/.runner.lock"
[ "$rc" = 1 ] && [ "$(auth_sum)" = "$before" ] && [ ! -f "$AW/contract-change/txn.json" ] || fail "L1: 러너 락을 다른 실행이 쥔 동안 적용이 진행됐다(rc $rc)"
pass "L1: 다른 러너가 같은 트리를 쥔 동안의 적용 → 진입 거부(상태 불변)"
mkdir "$ND/requests/native-smoke.json.lock"
expect "L2 요청 락 경합" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
rmdir "$ND/requests/native-smoke.json.lock"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  || fail "L2: dispatch 훅과 겹친 적용이 요청·정본을 바꿨다"
pass "L2: dispatch 훅이 요청 락을 쥔 동안의 적용 → 요청을 건드리지 않고 거부(정본 불변)"
# 검사 설정은 계획 ID 에 들어간다 — 실패하는 preflight 설정으로 다시 받은 계획을 적용한다(미리 보기·게이트는 preflight 를 실행하지 않는다)
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD="exit 7"|' "$CFG" && rm -f "$CFG.bak"
expect "PF 계획" 2 CONTRACT_CHANGE_APPROVAL_REQUIRED
PFPID="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"; [ "$PFPID" != "$FPID" ] || fail "PF: 검사 설정이 바뀌었는데 계획 ID 가 같음"
rc="$(run --contract-change-apply "$PFPID")"; why="$(reason)"
sed -i.bak 's|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=""|' "$CFG" && rm -f "$CFG.bak"
case "$rc/$why" in 2/CONTRACT_PREFLIGHT_ERROR|2/CONTRACT_DRAFT_INVALID) ;; *) tail -20 "$TMP/run.log" >&2; fail "PF: 실패하는 preflight 가 적용을 막지 않음 ($rc/$why)";; esac
[ "$(sha < "$AW/feature-contract.json")" = "$base_sha" ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ -f "$AW/contract-draft.toon" ] || fail "PF: preflight 실패 뒤 정본·요청·초안이 그대로가 아님"
pass "PF: 적용 직전 프로젝트 preflight 실패 → 후보 미수용, 보류한 요청을 PREPARED 로 되돌림($why)"
# 적용 전 이력과 폐기할 요청의 고정 경로는 아무것도 바꾸기 전에 확정한다
hist="$AW/contract-change/applied.jsonl"; had=0; [ ! -f "$hist" ] || { had=1; cp "$hist" "$TMP/hist.keep"; }
printf '{"plan_id":"x","canonical_sha256":' >> "$hist"; h0="$(sha < "$hist")"; before="$(auth_sum)"
expect "AH 끊긴 적용 이력" 2 CONTRACT_CHANGE_INTERRUPTED --contract-change-apply "$FPID"
[ "$(auth_sum)" = "$before" ] && [ "$(sha < "$hist")" = "$h0" ] && [ ! -f "$AW/contract-change/txn.json" ] && [ ! -e "$AW/contract-change/txn-input" ] \
  && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = PREPARED ] && [ -f "$AW/contract-draft.toon" ] || fail "AH: 끊긴 적용 이력 위에서 적용이 무언가 바꿨다"
if [ "$had" = 1 ]; then cp "$TMP/hist.keep" "$hist"; else rm -f "$hist"; fi
pass "AH: 적용 이력이 끊긴 줄로 끝나면 적용을 시작하지 않는다(CONTRACT_CHANGE_INTERRUPTED — ledger·정본·요청·초안·이력 불변)"
for how in copy trail; do
  cp "$ND/requests/native-smoke.json" "$ND/requests/native-smoke.json.copy"; cp "$ND/pending.json" "$TMP/pending.keep"
  case "$how" in
    copy) jq --arg p "$ND/requests/native-smoke.json.copy" '.request_path = $p' "$TMP/pending.keep" > "$ND/pending.json";;
    trail) printf 'not json\n' >> "$ND/pending.json";;
  esac
  before="$(auth_sum)"; r0="$(sha < "$ND/requests/native-smoke.json")"
  expect "AP pending $how" 2 CONTRACT_CHANGE_PLAN_STALE --contract-change-apply "$FPID"
  [ "$(auth_sum)" = "$before" ] && [ "$(sha < "$ND/requests/native-smoke.json")" = "$r0" ] && [ "$(sha < "$ND/requests/native-smoke.json.copy")" = "$r0" ] \
    && [ ! -f "$AW/contract-change/txn.json" ] && [ -f "$AW/contract-draft.toon" ] || fail "AP: pending($how)을 따라 요청·사본·상태를 바꿨다"
  cp "$TMP/pending.keep" "$ND/pending.json"; rm -f "$ND/requests/native-smoke.json.copy"
done
pass "AP: pending 이 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙으면 적용을 시작하지 않는다(요청·사본·pending·정본 불변)"
FEATURE_CONTRACT_CHANGE_FAULT=after-abandon-state expect "A1 요청 폐기 도중 중단" 97 - --contract-change-apply "$FPID"
[ "$(jq -r .state "$ND/requests/native-smoke.json")" = ABANDONED ] && [ -f "$ND/pending.json" ] && [ -f "$AW/contract-change/txn.json" ] || fail "A1: 중단 지점 상태가 다름"
rc="$(run --supersede-doc-gap "f5:none:$(printf '0%.0s' $(seq 1 64))")"   # G0 복구만 일어나고(닫을 gap 이 없어) 모드는 거부된다
[ ! -f "$ND/pending.json" ] && [ -f "$ND/abandoned/native-smoke.pending.json" ] && [ ! -f "$AW/contract-change/txn.json" ] \
  && [ "$(grep -c "$FPID" "$AW/contract-change/applied.jsonl")" = 1 ] || fail "A1: ABANDONED 뒤 중단이 멱등으로 마저 끝나지 않음"
pass "A1: 요청을 ABANDONED 로 바꾼 직후 중단 → 다음 실행이 남은 보관만 한 번 마저 한다"
# A1이 완료한 K1 후보 적용은 계약만 바꾼다. 재합의는 기존대로, 워커·리뷰어 전에 사슬에서 멈춘다.
[ "$(chain_state)" = "$chain_before" ] && [ ! -e "$AW/recovery/active.json" ] || fail "K1: 적용이 코드·index·unit 기록을 바꾸거나 복구 마커를 만들었다"
: > "$MOCK_LOG"
expect "K1 적용 뒤 사슬 정지" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(calls)" = validator ] && [ "$(chain_state)" = "$chain_before" ] && [ ! -e "$AW/recovery/active.json" ] \
  && grep -q '자동 원복·자동 replay 없음' "$TMP/run.log" || fail "K1: 적용 뒤 일반 실행이 사슬 정책을 우회하거나 작업 상태를 바꿨다: $(calls)"
: > "$MOCK_LOG"
expect "K1 일반 실행 재시도" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ ! -s "$MOCK_LOG" ] && [ "$(chain_state)" = "$chain_before" ] || fail "K1: 다음 실행이 모델을 호출하거나 작업 상태를 바꿨다"
pass "K1: 승인 적용 후 첫 실행은 재합의만, 다음 실행은 모델 0회. 둘 다 UNIT_CHECKPOINT_CHAIN_STALE, 작업 트리·index·unit 기록 보존"


# ===== H1. 차단된 후보 보관 =====
fake_request DISPATCHED
CONTRACT_FIXTURE_QUESTION="H1?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
jq '.approach.decisions[0].contract |= . + " H1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "H1 차단" 2 CONTRACT_CHANGE_BLOCKED
ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"; canon="$(sha < "$AW/feature-contract.json")"
expect "H1 보관" 0 - --contract-change-hold
held="$(ls -d "$AW"/contract-change/held/* | tail -1)"
[ ! -f "$AW/contract-draft.toon" ] && [ -f "$held/contract-draft.toon" ] && [ "$(wc -l < "$held/decisions.tail.jsonl" | tr -d ' ')" = 1 ] \
  && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$ledger_lines" ] && [ "$(sha < "$AW/feature-contract.json")" = "$canon" ] \
  && [ "$(plan_json | jq -r .verdict)" = NO_CANDIDATE ] && [ "$(jq -r .state "$ND/requests/native-smoke.json")" = DISPATCHED ] \
  || fail "H1: 보관 결과가 다름"
pass "H1: --contract-change-hold → 초안·ledger 뒤 원장 줄을 held/ 로 옮겨 후보가 없어진다(ledger 앞부분·정본·요청 불변)"
# H1b(4차 P2-2·5차 P1-1): 보관 결과가 보인 복원 명령(--contract-change-restore <보관본>)을 다른 디렉터리에서 실행하면 처음과 같은 계획이고, 같은 보관본은 한 번만 복원된다
restore_dir() { grep -o "\-\-contract-change-restore '[^']*'" "$TMP/run.log" | head -1 | sed "s/^--contract-change-restore '//; s/'\$//"; }
held_dir="$(restore_dir)"; [ "$held_dir" = "$(cd "$held" && pwd -P)" ] || fail "H1b: 보관 결과가 보관본 복원 명령을 보이지 않음: $(grep -o '되돌리려면.*' "$TMP/run.log" | head -1)"
H1_PID_BEFORE="$(ls -t "$AW"/contract-change/plans/*.json | head -1 | xargs jq -r .plan_id)"
rc="$(run --contract-change-restore "$held_dir")"   # run 은 메인 저장소($P)에서 실행한다 — 피처 worktree 밖의 디렉터리
[ "$rc" = 0 ] && grep -q "status=CONTRACT_CHANGE_RESTORED" "$TMP/run.log" || { tail -10 "$TMP/run.log" >&2; fail "H1b: 안내된 복원 실행 실패($rc)"; }
[ "$(plan_json | jq -r .plan_id)" = "$H1_PID_BEFORE" ] || fail "H1b: 안내대로 복원했는데 계획이 처음과 다름: $(plan_json | jq -c '{verdict, defer_reason}')"
jsum="$(sha < "$AW/decisions.jsonl")"
expect "H1b 같은 보관본 재복원" 1 - --contract-change-restore "$held_dir"
[ "$(sha < "$AW/decisions.jsonl")" = "$jsum" ] && grep -q '이미 복원한 보관본' "$TMP/run.log" || fail "H1b: 같은 보관본을 다시 복원하자 원장이 바뀌었거나 거부 사유가 다름"
pass "H1b(5차 P1-1): 보관본 복원(--contract-change-restore)을 다른 디렉터리에서 실행하면 처음과 같은 계획 ID, 같은 보관본 재실행은 거부(원장 줄 중복 없음)"
# H1c(5차 P1-1): 보관 뒤 다른 작업(새 결정·새 초안)이 있으면 어떤 파일도 바꾸지 않고 거부한다 — 새 초안·원장·보관본이 모두 남는다
expect "H1c 다시 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; ledger_lines="$(jq -r .journal.lines "$AW/contract-state.json")"
h1c_state() { printf '%s|%s|%s|%s|%s\n' "$( [ -f "$AW/contract-draft.toon" ] && sha < "$AW/contract-draft.toon")" "$( [ -f "$AW/contract-draft.base" ] && sha < "$AW/contract-draft.base")" \
  "$(sha < "$AW/decisions.jsonl")" "$(cd "$held_dir" && ls | LC_ALL=C sort | paste -sd, -)" "$(cat "$held_dir"/* | sha)"; }
h1c_refused() { # 이름
  local before; before="$(h1c_state)"
  expect "$1" 1 - --contract-change-restore "$held_dir"
  [ "$(h1c_state)" = "$before" ] && [ ! -f "$held_dir/restored.json" ] || fail "$1: 충돌인데 복원이 파일을 바꿨다"
}
jq '.approach.decisions[0].contract |= . + " H1c-B."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
h1c_refused "H1c 새 초안만"; grep -q '활성 초안' "$TMP/run.log" || fail "H1c: 새 초안 충돌 사유가 없음"
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"
CONTRACT_FIXTURE_QUESTION="H1c?" CONTRACT_FIXTURE_ANSWER=other contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl   # 활성 원장 기준 다음 번호 = 보관한 결정과 같은 ID
h1c_refused "H1c 새 결정만"; grep -q '원장.*보관 뒤 바뀌었다' "$TMP/run.log" && grep -q '보관한 결정 ID' "$TMP/run.log" || fail "H1c: 원장 변경·ID 중복 사유가 없음"
put "$TMP/edit.json"
h1c_refused "H1c 새 결정 + 새 초안"
[ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1c: 원장 줄 수가 다름"
pass "H1c(5차 P1-1): 보관 뒤 새 초안·새 결정(같은 UD ID)이 있으면 복원 거부 — 새 초안·원장·보관본 모두 그대로"
# H1d: 복원 도중(원장을 덧붙인 직후) 중단 → 재실행이 남은 단계만 마저 하고 결정은 한 번만 붙는다
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"; awk -v n="$ledger_lines" 'NR <= n' "$AW/decisions.jsonl" > "$TMP/j" && mv "$TMP/j" "$AW/decisions.jsonl"   # BSD head 는 -n 0 을 거부한다
FEATURE_CONTRACT_CHANGE_FAULT=after-restore-journal expect "H1d 원장 덧붙인 직후 중단" 97 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1d: 중단 지점 상태가 다름"
expect "H1d 재실행" 0 - --contract-change-restore "$held_dir"
[ -f "$AW/contract-draft.toon" ] && [ -f "$AW/contract-draft.base" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] \
  && [ "$(plan_json | jq -r .plan_id)" = "$H1_PID_BEFORE" ] || fail "H1d: 중단 뒤 재실행이 같은 복원으로 끝나지 않음"
expect "H1d 재복원" 1 - --contract-change-restore "$held_dir"
[ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1d: 재복원이 결정을 다시 붙였다"
expect "H1d 다시 보관" 0 - --contract-change-hold
pass "H1d(5차 P1-1): 복원 도중 중단 → 재실행이 초안만 마저 옮기고 원장 줄은 한 번(재복원 거부)"
# H1e(7차 P1-1): 보관한 것이 초안뿐이든 결정뿐이든 보관 뒤 생긴 원장 줄·초안·기준 sha 는 복원을 막는다
jq '.approach.decisions[0].contract |= . + " H1e."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
expect "H1e 초안만 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; [ -f "$held_dir/contract-draft.toon" ] && [ ! -e "$held_dir/decisions.tail.jsonl" ] || fail "H1e: 초안만 보관되지 않음"
CONTRACT_FIXTURE_QUESTION="H1e?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
h1c_refused "H1e 초안만 보관 뒤 새 결정"; grep -q '원장.*보관 뒤 바뀌었다' "$TMP/run.log" || fail "H1e: 초안만 보관한 뒤 생긴 원장 줄 충돌 사유가 없음"
awk -v n="$ledger_lines" 'NR <= n' "$AW/decisions.jsonl" > "$TMP/j" && mv "$TMP/j" "$AW/decisions.jsonl"
expect "H1e 초안만 복원" 0 - --contract-change-restore "$held_dir"
[ -f "$AW/contract-draft.toon" ] && [ -f "$AW/contract-draft.base" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$ledger_lines" ] || fail "H1e: 충돌 없는 초안만 보관본이 복원되지 않음"
rm -f "$AW/contract-draft.toon" "$AW/contract-draft.base"
CONTRACT_FIXTURE_QUESTION="H1e-2?" CONTRACT_FIXTURE_ANSWER=yes contract_fixture_decision "$WT" "$(contract_fixture_next_ud "$WT")" impl
expect "H1e 결정만 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"; [ ! -e "$held_dir/contract-draft.toon" ] && [ -s "$held_dir/decisions.tail.jsonl" ] || fail "H1e: 결정만 보관되지 않음"
put "$TMP/edit.json"
h1c_refused "H1e 결정만 보관 뒤 새 초안"; grep -q '활성 초안' "$TMP/run.log" || fail "H1e: 결정만 보관한 뒤 만든 초안 충돌 사유가 없음"
rm -f "$AW/contract-draft.toon"
h1c_refused "H1e 결정만 보관 뒤 기준 sha"; grep -q '활성 기준 sha' "$TMP/run.log" || fail "H1e: 결정만 보관한 뒤 남은 기준 sha 충돌 사유가 없음"
rm -f "$AW/contract-draft.base"
expect "H1e 결정만 복원" 0 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(awk 'END{print NR}' "$AW/decisions.jsonl")" = "$((ledger_lines + 1))" ] || fail "H1e: 충돌 없는 결정만 보관본이 복원되지 않음"
pass "H1e(7차 P1-1): 초안만·결정만 보관해도 보관 뒤 새 결정·새 초안·기준 sha 가 있으면 복원 거부, 충돌이 없으면 복원"
# H1f(7차 P1-2): 보관본의 원장 줄·초안·기준 sha 가 보관 기록과 다르면(삭제·변조) 아무것도 바꾸지 않고 거부한다(restored.json 없음)
put "$TMP/edit.json"; h1f_journal="$(sha < "$AW/decisions.jsonl")"; h1f_draft="$(sha < "$AW/contract-draft.toon")"; h1f_base="$(sha < "$AW/contract-draft.base")"
expect "H1f 보관" 0 - --contract-change-hold
held_dir="$(restore_dir)"
h1f_refused() { # 이름 보관본-파일 사유-패턴 — 변조 전 파일은 $TMP/h1f.orig 에 있다
  h1c_refused "$1"; grep -q "$3" "$TMP/run.log" || fail "$1: 보관본 무결성 사유가 없음: $(grep -o '복원하지 않았다.*' "$TMP/run.log" | head -1)"
  mv "$TMP/h1f.orig" "$held_dir/$2"
}
cp -p "$held_dir/decisions.tail.jsonl" "$TMP/h1f.orig"; rm -f "$held_dir/decisions.tail.jsonl"; h1f_refused "H1f 원장 줄 삭제" decisions.tail.jsonl '보관한 원장 줄'
cp -p "$held_dir/decisions.tail.jsonl" "$TMP/h1f.orig"; jq -c '. + {tampered:true}' "$TMP/h1f.orig" > "$held_dir/decisions.tail.jsonl"; h1f_refused "H1f 결정 변조" decisions.tail.jsonl '보관한 원장 줄'
cp -p "$held_dir/contract-draft.toon" "$TMP/h1f.orig"; printf ' ' >> "$held_dir/contract-draft.toon"; h1f_refused "H1f 초안 변조" contract-draft.toon '보관한 초안.*다르다'
cp -p "$held_dir/contract-draft.base" "$TMP/h1f.orig"; printf '%064d\n' 0 > "$held_dir/contract-draft.base"; h1f_refused "H1f 기준 sha 변조" contract-draft.base '보관한 기준 sha'
cp -p "$held_dir/contract-draft.base" "$TMP/h1f.orig"; rm -f "$held_dir/contract-draft.base"; h1f_refused "H1f 기준 sha 삭제" contract-draft.base '보관한 기준 sha'
expect "H1f 복원" 0 - --contract-change-restore "$held_dir"
[ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] && [ "$(sha < "$AW/contract-draft.toon")" = "$h1f_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h1f_base" ] \
  || fail "H1f: 되돌린 보관본의 복원 결과가 보관 전과 다름"
expect "H1f 다시 보관" 0 - --contract-change-hold
pass "H1f(7차 P1-2): 보관본의 원장 줄 삭제·결정 변조·초안 변조·기준 sha 변조·삭제는 복원 거부(파일 불변), 원래대로면 보관 전 그대로 복원"
# H1g(8차 P1-2): 복원이 원장을 덧붙인 직후 중단 → 복원 명령이 아닌 일반 실행의 G0 가 복원 기록대로 마저 끝낸 뒤 계획한다(초안 없는 결정 후보를 보지 않는다)
held_dir="$(restore_dir)"
FEATURE_CONTRACT_CHANGE_FAULT=after-restore-journal expect "H1g 원장 덧붙인 직후 중단" 97 - --contract-change-restore "$held_dir"
[ ! -f "$AW/contract-draft.toon" ] && [ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] || fail "H1g: 중단 지점 상태가 다름"
# 9차 P2-1: 미리 보기는 G0 보다 앞이다 — 중단된 복원의 중간 상태를 계획으로 보이지 않고 복구도 하지 않는다(사람용·--json 모두)
h1g_auth="$(auth_sum)"
expect "H1g 미리 보기" 2 - --contract-impact
grep -q 'NEED_USER (CONTRACT_CHANGE_INTERRUPTED)' "$TMP/run.log" && ! grep -q '■■ 변경 계획' "$TMP/run.log" && [ -f "$AW/contract-change/restore.json" ] \
  && [ ! -f "$AW/contract-draft.toon" ] && [ "$(auth_sum)" = "$h1g_auth" ] || { tail -5 "$TMP/run.log" >&2; fail "H1g: 미리 보기가 중단된 복원의 중간 상태로 계획했거나 복구했다"; }
pv="$(plan_json)"; rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .verdict <<< "$pv")" = INTERRUPTED ] && [ "$(jq -r .reason <<< "$pv")" = CONTRACT_CHANGE_INTERRUPTED ] \
  && [ -f "$AW/contract-change/restore.json" ] && [ "$(auth_sum)" = "$h1g_auth" ] || fail "H1g: --json 미리 보기 판정이 INTERRUPTED 가 아님(rc $rc, $pv)"
expect "H1g 일반 실행" 2 CONTRACT_CHANGE_BLOCKED
[ ! -f "$AW/contract-change/restore.json" ] && [ -f "$held_dir/restored.json" ] && [ "$(sha < "$AW/decisions.jsonl")" = "$h1f_journal" ] \
  && [ "$(sha < "$AW/contract-draft.toon")" = "$h1f_draft" ] && [ "$(sha < "$AW/contract-draft.base")" = "$h1f_base" ] \
  || fail "H1g: 일반 실행이 중단된 복원을 마저 끝내지 않고 진행했다"
expect "H1g 다시 보관" 0 - --contract-change-hold
pass "H1g(8차 P1-2·9차 P2-1): 복원 도중 중단 뒤 미리 보기는 계획·복구 없이 CONTRACT_CHANGE_INTERRUPTED, 일반 실행 → G0 가 복원 기록(restore.json)대로 초안·기준 sha 까지 마저 옮긴 뒤 계획(부분 상태 소비 없음)"
rm -f "$ND/pending.json"

# K2 extends the stopped K1 fixture; do not start a new feature or repeat its
# setup. A different plan ID cannot authorize effects, even with a flag file.
if [ "${RECOVERY_TEXT_ONLY_FIXTURE:-0}" = 1 ]; then
  dec2="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-002"))][0].id' "$AW/feature-contract.json")"
  jq --arg d "$dec2" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " Wording only."' "$AW/feature-contract.json" > "$TMP/wording.json"
  put "$TMP/wording.json"
  stop_for_change "K2 후속 문구 변경"
  expect "K2 문구 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
  expect "K2 문구 영향 선택 전" 2 UNIT_CHECKPOINT_CHAIN_STALE
  jq -e 'any(.optional_units[]; .id=="02-more") | select(.)' "$AW/unit-contract-impact.request.json" >/dev/null || fail "K2: 02 문구 무영향 후보 없음"
  jq '{version:2,target_fingerprint,affected_units:[],unaffected_units:["02-more"]}' "$AW/unit-contract-impact.request.json" > "$AW/unit-contract-impact.json"
fi
: > "$MOCK_LOG"
expect "K2 이미 적용된 계약의 복구 계획" 2 UNIT_CHECKPOINT_CHAIN_STALE
kid="$(sed -nE 's/^.*사슬 복구 계획 ([0-9a-f]{64}):.*$/\1/p' "$TMP/run.log" | tail -1)"
[ "${#kid}" -eq 64 ] || fail "K2: 승인할 복구 계획 ID 없음"
pre_k2="$(chain_state)"
printf '%064d\n' 1 > "$P/.claude/ALLOW_CHAIN_RECOVERY"
expect "K2 다른 승인" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(chain_state)" = "$pre_k2" ] && [ ! -s "$MOCK_LOG" ] && [ ! -f "$AW/recovery/active.json" ] \
  || fail "K2: 다른 계획에 승인 효과가 있었다"
printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY"
FEATURE_CHAIN_RECOVERY_FAULT=after-activate expect "K2 승인 확보 직후 중단" 97 -
[ ! -f "$P/.claude/ALLOW_CHAIN_RECOVERY" ] && [ -f "$AW/recovery/active.json" ] && [ ! -s "$MOCK_LOG" ] &&
  [ "$(chain_state)" = "$pre_k2" ] || fail "K2: 승인 중단 전에 승인 밖 효과가 있었다"
# The just-activated transaction may not use an approval whose saved
# restoration evidence is missing or damaged. The copy is fixture-local.
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  jq -e 'any(.ignored_inputs[]; .path=="검사 자료.txt") and all(.ignored_inputs[]; .path!="검사 보고.txt")' \
    "$AW/recovery/approved/$kid/plan.json" >/dev/null || fail "K2: 실제 입력과 생성 보고서 구분 실패"
  printf 'drift\n' > "$WT/검사 자료.txt"
  expect "K2 승인한 ignored 입력 변경" 2 UNIT_CHECKPOINT_CHAIN_STALE
  [ ! -s "$MOCK_LOG" ] || fail "K2: ignored 입력이 바뀐 뒤 워커를 실행했다"
  printf 'ready\n' > "$WT/검사 자료.txt"
fi
saved="$AW/recovery/approved/$kid/unit-evidence.tar"
cp -p "$saved" "$TMP/unit-evidence.k2" || fail "K2: 보존본 사본을 만들지 못함"
printf 'corrupt' >> "$saved"
expect "K2 승인 뒤 보존 증거 손상" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ "$(chain_state)" = "$pre_k2" ] && [ ! -s "$MOCK_LOG" ] || fail "K2: 손상된 보존본 위에서 코드/워커 진행"
cp -p "$TMP/unit-evidence.k2" "$saved" || fail "K2: 보존본 사본을 되돌리지 못함"
cp "$WT/src/c.txt" "$TMP/c.before"
printf '%s\n' 'outside edit after approval' >> "$WT/src/c.txt"
expect "K2 승인 뒤 외부 소스 변경" 2 UNIT_CHECKPOINT_CHAIN_STALE
[ ! -s "$MOCK_LOG" ] && grep -Fq 'outside edit after approval' "$WT/src/c.txt" ||
  fail "K2: 외부 변경을 덮었거나 워커를 실행했다"
cp "$TMP/c.before" "$WT/src/c.txt"
if [ "${RECOVERY_CANCEL_FIXTURE:-0}" = 1 ]; then
  printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY_CANCEL"
  expect "K2 복구 취소" 2 UNIT_CHECKPOINT_CHAIN_STALE
  expect "K2 취소 뒤 자동 재개 금지" 2 UNIT_CHECKPOINT_CHAIN_STALE
  [ ! -s "$MOCK_LOG" ] && [ "$(chain_state)" = "$pre_k2" ] || fail "K2 취소가 코드를 덮거나 워커를 부름"
  resume_token="$(plan_json | jq -er 'select(.chain_recovery.status == "CANCELLED") | .chain_recovery.resume_approval_id | select(test("^[0-9a-f]{64}$"))')" ||
    fail "K2 취소 상태에 새 승인 ID가 없음"
  [ "$resume_token" != "$kid" ] || fail "K2 기존 승인 재사용"
  printf '%s\n' "$resume_token" > "$P/.claude/ALLOW_CHAIN_RECOVERY"
fi
if [ "${RECOVERY_WORKER_CRASH_FIXTURE:-0}" = 1 ]; then
  FEATURE_CHAIN_RECOVERY_FAULT=after-worker-accept expect "K2 복구 워커 수용 직후 중단" 97 -
  [ "$(calls)" = 'worker 01-core' ] && [ ! -f "$AW/units/01-core/done.json" ] &&
    [ -f "$AW/recovery/approved/$kid/results/01-core/accepted-worker" ] ||
    fail "K2: 워커 수용만 남아 있어야 함: $(calls)"
fi
k2_calls='worker 01-core|worker 04-wip|worker 05-next|reviewer'
if [ "${RECOVERY_GAP_FIXTURE:-0}" = 1 ]; then
  : > "$MOCK_STATE/recovery-gap-04"; : > "$MOCK_STATE/undecided-04"
  expect "K2 복구 중 DOC_GAP" 2 UNDECIDED
  [ "$(calls)" = 'worker 01-core|worker 04-wip' ] || fail "K2 gap 전 호출 횟수 불일치: $(calls)"
  key="$(jq -er '.gaps[0].key' "$AW/doc-gap-resume.json")"
  (cd "$WT" && source "$P/.claude/skills/feature/scripts/lib/bootstrap.sh" >/dev/null 2>&1 && decision_record_template DOC_GAP) |
    jq -e '.answers[].answer = "A"' > "$TMP/recovery-answer.json" || fail "K2 DOC_GAP 입력 템플릿 없음"
  if [ "${RECOVERY_SCOPE_FIXTURE:-0}" = 1 ]; then
    jq -n --arg key "$key" --arg impl "$(jq -r .gap_impl_fingerprint "$AW/doc-gap-resume.json")" \
      '{version:2,gap_tag:$key,gap_impl_fingerprint:$impl,unit_files:{"04-wip":["src/d-extra.txt"]}}' > "$AW/doc-gap-scope-extension.json"
    jq '.answers[].scope_extension = [{unit:"04-wip",paths:["src/d-extra.txt"]}]' "$TMP/recovery-answer.json" > "$TMP/recovery-scope-answer.json"
    mv "$TMP/recovery-scope-answer.json" "$TMP/recovery-answer.json"
  fi
  expect "K2 공식 사용자 답 기록" 0 - --record-decision "$TMP/recovery-answer.json"
  expect "K2 답과 같은 결정은 재질문하지 않음" 2 UNDECIDED
  [ "$(calls)" = 'worker 01-core|worker 04-wip' ] || fail "K2 답을 기록하며 모델을 호출함"
  jq --arg key "$key" '.approach.decisions += [{id:"DEC-903", implementation_refs:["IMP-004"], mode:"DELEGATED", category:"LOCAL_EXPRESSION", contract:"Use state A.", basis_refs:[], evidence:[], resolved_gap_refs:[$key]}]' "$AW/feature-contract.json" > "$TMP/recovery-gap-edit.json"
  put "$TMP/recovery-gap-edit.json"
  k2_calls='worker 01-core|worker 04-wip|worker 04-wip|worker 05-next|reviewer'
fi
k2_count=2
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  k2_calls="${k2_calls%|reviewer}|worker 01-core|reviewer"
  k2_count=3
fi
rc="$(run)"
[ "$rc" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] \
  || { tail -45 "$TMP/run.log" >&2; fail "K2: 승인된 복구가 DONE으로 이어지지 않음 ($rc)"; }
if [ "${RECOVERY_SCOPE_FIXTURE:-0}" = 1 ]; then
  jq -e '.scope_extension.state == "APPLIED"' "$AW/doc-gap-resume.json" >/dev/null &&
    jq -e 'any(.units[]; .id=="04-wip" and (.scope.files|index("src/d-extra.txt")!=null))' "$AW/implementation-units.lock.json" >/dev/null ||
    fail "K2: 별도 승인한 현재 gap 경로가 lock에 결속되지 않았다"
fi
[ "$(calls)" = "$k2_calls" ] || fail "K2: 직접 영향·미완료·신규 유닛 이외의 워커 또는 불필요한 재합의: $(calls)"
# Only real worker completions carry the current recovery generation. The
# unchanged successors continue to use their historic DONE plus revalidation.
for u in 01-core 04-wip 05-next; do
  jq -e --arg g "$kid" '.recovery_id == $g' "$AW/units/$u/done.json" >/dev/null  || fail "K2: worker 완료가 현재 복구 세대에 결속되지 않음 ($u)"
done
[ ! -e "$P/.claude/ALLOW_CHAIN_RECOVERY" ] && [ ! -f "$AW/recovery/active.json" ] && [ -f "$AW/recovery/approved/$kid/finished" ] \
  || fail "K2: 승인 또는 활성 마커 처리 불일치"
if [ "${RECOVERY_TEXT_ONLY_FIXTURE:-0}" = 1 ]; then
  jq -e '(.contract_determinations | last).decision == "unaffected_text_only"' "$AW/units/02-more/done.json" >/dev/null ||
    fail "K2: 02의 기존 008 문구 무영향 결정이 유지되지 않았다"
fi
for item in '02-more:b' '03-last:c'; do
  u="${item%:*}"; f="${item#*:}"
  [ "$(grep -Fxc "worker $u" "$WT/src/$f.txt")" = 1 ] || fail "K2: 기존 코드를 덮거나 중복 작성"
  jq -e '.verdict == "PASS"' "$AW/recovery/approved/$kid/results/$u/revalidate.json" >/dev/null || fail "K2: 후속 재검증 증거 없음"
done
[ "$(grep -Fxc 'worker 01-core' "$WT/src/a.txt")" = "$k2_count" ] || fail "K2: 앞 유닛이 실제로 재실행되거나 기존 코드를 보존하지 않았다"
[ "$(grep -Fxc 'partial work' "$WT/src/d.txt")" = 1 ] &&
  [ "$(grep -Fxc 'worker 04-wip' "$WT/src/d.txt")" = 1 ] &&
  [ "$(grep -Fxc 'worker 05-next' "$WT/src/e.txt")" = 1 ] || fail "K2: 미완료 작업 유실, 중복 또는 다음 유닛 미진입"
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  jq -e '.recovery_attempt==2' "$AW/units/01-core/done.json" >/dev/null &&
    [ -f "$AW/recovery/approved/$kid/results/01-core/late-retired/done.json" ] ||
    fail "K2: 마지막 실패를 재실행한 결과/보존본 없음"
  pass "K2: 뒤 unit 적용 후 확정 실패 → 같은 소스에서 01만 다시 실행, 이전 완료 보존"
fi
: > "$MOCK_LOG"
rc="$(run)"
[ "$rc" = 0 ] && [ ! -s "$MOCK_LOG" ] || fail "K2: DONE 재진입에서 복구가 중복됨"
pass "K2: 승인된 01 재실행, 02/03 무워커 재검증, 04 WIP 보존·05 진입, 리뷰·최종 DONE, 중복 실행 없음"
UNITS=("${SAFETY_BASE_UNITS[@]}")
smoke_case_done safety; fi

if smoke_case discard; then
# ===== J1. 승인된 계약 변경이 폐기한 PREPARED 요청 =====
use f30
expect "J1 준비" 3 DESIGN_MISSING
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
contract_fixture_design "$WT" f30 "${UNITS[@]}" && expect "J1 설계" 3 IMPL_DOCS_MISSING
contract_fixture_json f30 IMPL "${UNITS[@]}" | jq '.units |= map(.targeted_test.argv = ["grep", "-q", "worker " + .id, {"01-core":"src/a.txt", "02-more":"src/b.txt", "03-last":"src/c.txt"}[.id]])' > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
: > "$MOCK_STATE/fail-03"; rc="$(run)"; mv "$MOCK_STATE/fail-03" "$MOCK_STATE/fail-03.used"
U3="$AW/units/03-last"; [ -f "$AW/units/02-more/done.json" ] && [ -f "$U3/worker-before.tree" ] || fail "J1 준비: unit 02 완료·unit 03 시도가 없음(rc $rc)"
# 그 호출을 '발행만 되고 보내지 않은 native 요청'으로 바꾼다: 호출 뒤 기록을 옮기고 같은 label·tree 의 요청을 쓴다
[ ! -f "$U3/worker-after.tree" ] || mv "$U3/worker-after.tree" "$TMP/j1-after.tree"
ND="$AW/native-agent"; mkdir -p "$ND/requests"; fake_request PREPARED
jq --arg l "$(jq -r '.calls | keys_unsorted | last' "$AW/worker-delivered.json")" --arg t "$(cat "$U3/worker-before.tree")" --arg w "$WT" \
  '.label = $l | .slot = "WORKER|03-last|worker" | .pre_state = {before_tree:$t} | .worktree_root = $w | .feature_id = "f30" | .session_key = "feature-worker"' \
  "$ND/requests/native-smoke.json" > "$TMP/j1.json" && cp "$TMP/j1.json" "$ND/requests/native-smoke.json" || fail "J1: 요청 준비 실패"
jq '.slot = "WORKER|03-last|worker"' "$ND/pending.json" > "$TMP/j1.json" && cp "$TMP/j1.json" "$ND/pending.json" || fail "J1: 포인터 준비 실패"
DEC1="$(jq -r '[.approach.decisions[] | select(.implementation_refs | index("IMP-001"))][0].id' "$AW/feature-contract.json")"
jq --arg d "$DEC1" '(.approach.decisions[] | select(.id == $d) | .contract) |= . + " J1."' "$AW/feature-contract.json" > "$TMP/edit.json"; put "$TMP/edit.json"
stop_for_change "J1 계획"
expect "J1 적용" 0 - --contract-change-apply "$(jq -r .plan_id "$(latest_plan)")"
[ "$(jq -r '.state + "/" + .abandoned_from_state' "$ND/requests/native-smoke.json")" = ABANDONED/PREPARED ] && [ ! -e "$ND/pending.json" ] || fail "J1: 요청이 폐기되지 않음"
expect "J1 사슬 정지" 2 UNIT_CHECKPOINT_CHAIN_STALE
pv="$(plan_json)"; kid="$(jq -r '.chain_recovery.plan_id // empty' <<< "$pv")"
[ "$(jq -r .verdict <<< "$pv")" = NO_CANDIDATE ] && grep -q "사슬 복구 계획 $kid" "$TMP/run.log" \
  && [ "$(jq -c '[.chain_recovery.plan.units[]? | [.id, .action]]' <<< "$pv")" = '[["01-core","rerun"],["02-more","revalidate"],["03-last","resume"]]' ] \
  || fail "J1: 폐기된 요청의 unit 이 복구 계획에 없음: $(jq -c .chain_recovery <<< "$pv")"
printf '%s\n' "$kid" > "$P/.claude/ALLOW_CHAIN_RECOVERY"; : > "$MOCK_LOG"
expect "J1 복구" 0 -
[ "$(calls)" = 'worker 01-core|worker 03-last|reviewer' ] && [ -f "$AW/recovery/approved/$kid/results/03-last/retired/worker-before.tree" ] || fail "J1: 승인된 복구의 호출이 다름: $(calls)"
pass "J1: 승인된 계약 변경이 폐기한 PREPARED 요청의 unit → 복구 계획에 포함, 승인 뒤 새 호출로 완료"
smoke_case_done discard; fi

echo "[SMOKE PASS] smoke-contract-change 전체 통과"
