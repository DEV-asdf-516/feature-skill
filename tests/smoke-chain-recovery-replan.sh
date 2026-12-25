#!/usr/bin/env bash
# =============================================================
# tests/smoke-chain-recovery-replan.sh — 사슬 복구 세대의 후속 계획과 이관되는 예산·보류 회귀. 준비는 tests/chain-recovery-replan-fixture.sh.
#   preserve  TST-008. 보존 unit 의 마지막 실패 → 후속 계획 승인 → 유지 unit 호출 0회로 완료, 기준은 명령 없는 replan 반복
#   late      TST-008. 소진된 마지막 수리 → 후속 계획에서도 소진된 채, 승인한 호출 한도 집행, 다 쓴 토큰 무효
#   stale     TST-009. 다른 ID·바뀐 소스/index/계약·동시 실행
#   holds     TST-010·011. 취소와 같은 계획 재개, 미완료 작업의 보류, RECOVERY_ACTIVE, 미기록 검사
# =============================================================
# smoke-shards: preserve-base | preserve | late-base | late | stale | holds
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-replan-fixture.sh"

if smoke_case preserve-base; then
feature baseline; preserve_failure; baseline_replan "TST-008 보존"
pass "TST-008 기준 런타임: 보존 unit 의 마지막 실패는 계획·명령 없는 replan 과 같은 정지의 반복"
smoke_case_done preserve-base; fi
if smoke_case preserve; then
restore blank; feature; preserve_failure; preview "TST-008 보존"
jq -e '.chain_recovery.replan | [.units[] | [.id, .action, .effect, .reason]] == [["01-keep","rerun","call-worker","TARGETED_TEST_FAILED"],["02-core","revalidate","recheck","EARLIER_UNIT_CHANGES"],
    ["03-func","revalidate","recheck","EARLIER_UNIT_CHANGES"],["04-next","revalidate","recheck","EARLIER_UNIT_CHANGES"],["05-open","revalidate","recheck","EARLIER_UNIT_CHANGES"]]
  and .plan.grants["01-keep"] == {worker_calls:2, final_repair:1} and .plan.carried["02-core"].worker_attempts == 2 and .plan.obligations == [] and .max_worker_turns == 20' <<< "$Q" >/dev/null || fail "TST-008 보존 계획: $Q"
run; stopped "TST-008 승인 없음" UNIT_CHECKPOINT_CHAIN_STALE; [ -z "$(models)" ] || fail "TST-008: 승인 없이 모델을 부름"
grep -q 'ALLOW_CHAIN_RECOVERY_REPLAN' <<< "$(jq -r .detail "$AW/last-result.json")" || fail "TST-008: 정지 설명에 승인 방법이 없음"
preview "TST-008 다시 보기"; printf '%s\n' "$NEXT" > "$RTOKEN"; id="$NEXT"; preview "TST-008 토큰 있는 조회"; [ "$NEXT" = "$id" ] && [ -f "$RTOKEN" ] || fail "TST-008: 토큰이 계획을 바꾸거나 조회가 소비함"
keep approved; before="$(records "$KID")"; run
[ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] || fail "TST-008 보존: $RC·$(reason) $(models)"
[ "$(records "$KID")" = "$before" ] && [ ! -e "$RTOKEN" ] && [ -f "$AW/recovery/approved/$NEXT/finished" ] && jq -e --arg n "$NEXT" '. == {version:1, successor:$n, kind:"successor"}' "$AW/recovery/approved/$KID/superseded.json" >/dev/null || fail "TST-008: 이전 세대 기록·토큰·종결 표시가 다름"
query | jq -e 'keys == ["verdict","version"]' >/dev/null || fail "TST-008: 끝난 뒤의 조회가 다름: $(query)"
pass "TST-008: 승인한 후속 계획이 01 만 워커로 고치고 유지 unit 은 호출 0회, 이전 세대 기록 불변"
# 검사 전에 재사용이 거부된 revalidate unit 도 승인한 호출 한도 안에서 워커로 간다
restore approved; first="$id"; printf '%s\n' "$first" > "$RTOKEN"; echo '{"upsert":[{"kind":"INVARIANT","subject":"keep.limit","note":"Limit is now 3."}],"remove":[]}' > "$MOCK_STATE/context-01-keep.json"; run; DIR="$AW/recovery/approved/$first"
[ "$RC" = 0 ] && [ "$(jq -r '.version, .units[1].action, .grants["02-core"].worker_calls' "$DIR/plan.json" | paste -sd' ' -)" = "2 revalidate 2" ] && [ "$(verdict 02-core)" = "RERUN_REQUIRED CONTEXT_CHANGED false null" ] \
  && [ "$(models)" = 'worker 01-keep|worker 02-core|worker 03-func|worker 04-next|worker 05-open|reviewer|full-test' ] || fail "TST-008 검사 전 거부: $RC·$(reason) $(verdict 02-core) $(models)"
pass "TST-008: version 2 계획의 revalidate unit 은 검사 전 거부(CONTEXT_CHANGED)에도 승인한 워커를 쓴다"
smoke_case_done preserve; fi

if smoke_case late-base; then
feature baseline; exhausted; baseline_replan "TST-008 소진"
pass "TST-008 기준 런타임: 소진된 마지막 수리도 계획·명령 없는 replan"
smoke_case_done late-base; fi
if smoke_case late; then
restore blank; feature; exhausted; preview "TST-008 소진"; keep exhausted
jq -e '.chain_recovery.replan | [.units[] | [.id, .action, .final_repair]] == [["01-keep","preserve",0],["02-core","preserve",0],["03-func","rerun",0],["04-next","revalidate",0],["05-open","revalidate",1]]
  and .plan.carried["03-func"].late_repairs == 1 and .plan.grants["03-func"] == {worker_calls:2, final_repair:0}' <<< "$Q" >/dev/null || fail "TST-008 소진 계획: $Q"
old="$KID"; first="$NEXT"; printf '%s\n' "$NEXT" > "$RTOKEN"; echo 'echo fixed2 >> src/f.txt' | work 03-func
echo 'grep -q again2 src/n.txt' | testing 04-next; echo 'echo again2 >> src/n.txt' | work 04-next; run
stopped "TST-008 이관된 소진" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(models)" = 'worker 03-func|worker 04-next' ] && [ "$(active)" = "$first" ] && [ ! -e "$AW/recovery/approved/$first/results/03-func/late.json" ] || fail "TST-008: 쓴 마지막 수리가 새 세대에서 되살아남: $(models)"
[ "$(recovery '[.verdict, .unit, .phase, .generation] | join(" ")')" = "REPLAN_REQUIRED 03-func final-worker $first" ] || fail "TST-008 이관된 소진: $(recovery .)"
KID="$first"; printf '%s\n' "$first" > "$RTOKEN"; run; [ "$(active)" = "$first" ] && [ -z "$(models)" ] && [ -f "$RTOKEN" ] || fail "TST-009: 다 쓴 토큰이 효과를 냄"
rm -f "$RTOKEN"; preview "TST-008 두 번째 후속"; jq -e --arg p "$first" '.chain_recovery.replan.plan | .predecessor.id == $p and .carried["03-func"].late_repairs == 1 and .carried["03-func"].worker_attempts == 3' <<< "$Q" >/dev/null || fail "TST-008: 세대를 넘은 누적이 다름: $Q"
pass "TST-008·009: 쓴 마지막 수리는 후속 세대에서도 소진된 채이고 다 쓴 토큰은 효과가 없음"
# 승인한 호출 한도는 설정이 커져도 넘지 않는다
restore exhausted; KID="$old"; printf '%s\n' "$first" > "$RTOKEN"; echo 'echo no >> src/f.txt' | work 03-func
FEATURE_CHAIN_RECOVERY_FAULT=supersede-TOKEN_CONSUMED run; [ "$RC" = 97 ] || fail "TST-008 한도 준비: $RC"
config_fixture_set "$TMP/repo/.claude/skills/feature/config.sh" MAX_TEST_RETRIES 4; run; stopped "TST-008 한도" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(models)" = 'worker 03-func|worker 03-func' ] && [ "$(recovery '[.verdict, .reason, .unit, .model_call_allowed] | map(tostring) | join(" ")')" = "REPLAN_REQUIRED BUDGET_EXHAUSTED 03-func false" ] || fail "TST-008 한도: $(models) $(recovery .)"
use_runtime current; KID="$first"; preview "TST-008 미완료 시도"
jq -e '.chain_recovery | .next_unit == "03-func" and .reason == "BUDGET_EXHAUSTED" and (.replan.units[2] | .action == "resume" and .reason == "BUDGET_EXHAUSTED") and (.replan.plan.units[2].prior_evidence | test("^[0-9a-f]{64}$"))' <<< "$Q" >/dev/null || fail "TST-008 미완료 시도: $Q"
printf '%s\n' "$NEXT" > "$RTOKEN"; echo 'echo fixed2 >> src/f.txt' | work 03-func; rm -f "$MOCK_STATE/test-04-next.sh"; run
[ "$RC" = 0 ] && [ "$(models)" = 'worker 03-func|reviewer|full-test' ] || fail "TST-008 미완료 시도 재개: $RC·$(reason) $(models)"
pass "TST-008: 승인한 호출 한도에서 BUDGET_EXHAUSTED 로 멈추고, 완료 기록 없는 unit 은 resume 으로 이어진다"
smoke_case_done late; fi

if smoke_case stale; then
feature; preserve_failure; preview "TST-009"; keep ready
printf '%064d\n' 1 > "$RTOKEN"; ignored_token "TST-009 다른 ID"
restore ready; printf '%s\nmore\n' "$NEXT" > "$RTOKEN"; ignored_token "TST-009 두 줄 토큰"
restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; echo outside >> src/n.txt; ignored_token "TST-009 바뀐 소스"; no_replan "TST-009 바뀐 소스"
restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; git update-index --chmod=+x src/n.txt; ignored_token "TST-009 바뀐 index"
restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; jq -c '.units[2].title = "Changed"' "$AW/implementation-units.lock.json" > "$TMP/lock" && cat "$TMP/lock" > "$AW/implementation-units.lock.json"; ignored_token "TST-009 바뀐 계약 lock"
restore ready; contract_fixture_edit "$TMP/repo" "$CHANGE_FIRST"; run
[ "$(reason)" = CONTRACT_CHANGE_BLOCKED ] && grep -q RECOVERY_ACTIVE "$TMP/run.log" && [ -z "$(models)" ] || fail "TST-010: 활성 복구 중 계약 변경이 막히지 않음: $(reason)"
rm -f "$RTOKEN"
pass "TST-009·010: 다른 ID·형식이 다른 토큰·바뀐 소스/index/계약에는 승인이 효과가 없고, 해제 전에는 RECOVERY_ACTIVE 가 계약 변경을 막음"
restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; before="$(records "$KID")"; : > "$MOCK_LOG"
bash "$RUN" > "$TMP/one.log" 2>&1 & one=$!
bash "$RUN" > "$TMP/two.log" 2>&1 & two=$!
rc1=0; wait "$one" || rc1=$?; rc2=0; wait "$two" || rc2=$?
[ "$(calls 'worker 01-keep')" = 1 ] && { [ "$rc1" = 0 ] || [ "$rc2" = 0 ]; } && [ "$(records "$KID")" = "$before" ] && [ "$(ls "$AW/recovery/supersede")" = "$NEXT" ] || fail "TST-009 동시 실행: $rc1/$rc2 $(models)"
pass "TST-009: 동시에 뜬 두 실행 중 하나만 교체하고 워커는 한 번"
smoke_case_done stale; fi

if smoke_case holds; then
feature; keep activated; no_replan "TST-010 활성"
echo 'kill -9 "$(cat .agent-work/.runner.lock/pid)"' | testing 03-func; run; sleep 1; [ -e "$DIR/results/03-func/revalidate-running" ] || fail "TST-010 준비: 검사 도중 중단이 아님"
rm -f "$MOCK_STATE/test-03-func.sh"; keep killed; no_replan "TST-010 미기록 검사"; run; stopped "TST-010 미기록 검사" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(recovery '[.verdict, .reason] | join(" ")')" = "RETRY_CHECK UNRECORDED_OUTCOME" ] && query | jq -e '.chain_recovery | .next_action == "retry-check" and .next_command != null and .condition != null' >/dev/null || fail "TST-011 미기록 검사: $(query)"
run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 05-open|reviewer|full-test' ] || fail "TST-010: 미기록 검사 뒤 같은 명령이 끝내지 못함: $RC $(models)"
restore killed; use_runtime baseline
for n in 1 2; do run; stopped "TST-011 기준 미기록 $n" UNIT_CHECKPOINT_CHAIN_STALE; [ ! -s "$MOCK_LOG" ] || fail "TST-011 기준: 미기록 검사가 다시 돎"; done
use_runtime current
pass "TST-010·011: 미기록 검사는 한 번 보고한 뒤 다시 검사되고, 기준은 같은 정지만 반복"
restore activated; preserve_failure; preview "TST-010"; keep ready
printf '%s\n' "$KID" > "$FLAG"_CANCEL; run; stopped "TST-010 취소" UNIT_CHECKPOINT_CHAIN_STALE; no_replan "TST-010 취소"
printf '%s\n' "$NEXT" > "$RTOKEN"; run; [ "$(active)" = "$KID" ] && [ -f "$RTOKEN" ] && [ -f "$DIR/cancelled.json" ] || fail "TST-010: 취소된 세대에 후속 승인이 적용됨"
resume="$(query | jq -r .chain_recovery.resume_approval_id)"; printf '%s\n' "$resume" > "$RTOKEN"; run; [ -f "$DIR/cancelled.json" ] || fail "TST-010: 후속 승인 파일로 같은 계획이 재개됨"
rm -f "$RTOKEN"; printf '%s\n' "$resume" > "$FLAG"; run; stopped "TST-010 재개" UNIT_CHECKPOINT_CHAIN_STALE
[ ! -e "$DIR/cancelled.json" ] && [ "$(recovery .verdict)" = REPLAN_REQUIRED ] && [ -z "$(models)" ] || fail "TST-010 재개: $(recovery .) $(models)"
preview "TST-010 재개 뒤"
pass "TST-010: 취소·같은 계획 재개는 종전 승인으로만, 후속 승인은 그 상태에서 효과 없음"
held() { # 이름 사유
  printf '%s\n' "$NEXT" > "$RTOKEN"
  query | jq -e --arg r "$2" '.chain_recovery | .state == "REPLAN_REQUIRED" and .next_action == null and .replan.blocked.reason == $r and .release.blocked.reason == $r and .condition != null' >/dev/null || fail "$1 조회: $(query)"
  run; [ "$RC" != 0 ] && [ "$(active)" = "$KID" ] && [ -f "$RTOKEN" ] && [ ! -e "$AW/recovery/supersede" ] && [ -z "$(models)" ] || fail "$1: 끝나지 않은 작업 위에서 교체함($RC·$(reason)) $(models)"
}
restore ready; mkdir -p "$DIR/results/04-next"; printf '%s\n' "$KID" > "$DIR/results/04-next/retirement.started"; held "TST-010 미완료 보관" RETIREMENT_UNFINISHED
restore ready; mkdir -p "$DIR/results/04-next/final-worker"; echo revalidate-receipt.abcdef > "$DIR/results/04-next/final-worker/revalidate-running"; touch -t 200001010000 "$DIR/results/04-next/final-worker/revalidate-running"; held "TST-010 예약된 검사" UNRECORDED_TEST_OUTCOME
restore ready; gap_version="$(sed -nE 's/^DOC_GAP_RESUME_VERSION=([0-9]+).*/\1/p' .claude/skills/feature/scripts/lib/state/doc-gap.sh)"
jq -n --argjson v "$gap_version" '{version:$v, next_step:"WAITING_USER", unit_id:"04-next"}' > "$AW/doc-gap-resume.json"; held "TST-010 열린 질문" QUESTION_PENDING
restore ready; mkdir -p "$AW/native-agent/requests"; printf '%s\n' "$NEXT" > "$RTOKEN"
jq -n --arg r "$PWD/$AW/native-agent/requests/native-smoke.json" '{version:1, request_id:"native-smoke", state:"DISPATCHED", role:"WORKER", backend:"claude_native", slot:"WORKER|04-next|worker", request_path:$r}' > "$AW/native-agent/requests/native-smoke.json"
jq 'del(.state,.backend)' "$AW/native-agent/requests/native-smoke.json" > "$AW/native-agent/pending.json"; no_replan "TST-010 미확정 요청"; run
[ "$(active)" = "$KID" ] && [ -f "$RTOKEN" ] && [ ! -e "$AW/recovery/supersede" ] && [ -z "$(models)" ] || fail "TST-010 미확정 요청: 요청이 열린 채 교체함"
rm -f "$RTOKEN"; restore ready; printf x >> "$DIR/unit-evidence.tar"; run; stopped "TST-011 증거 유실" UNIT_CHECKPOINT_CHAIN_STALE
query | jq -e '.chain_recovery | .status == "INDETERMINATE" and .condition != null and .verdict.reason == "ACTIVE_RECORD_INVALID"' >/dev/null && [ "$(recovery .verdict)" = BLOCKED_UNSAFE ] || fail "TST-011 증거 유실: $(query)"
pass "TST-010·011: 미완료 보관·예약된 검사·열린 질문·미확정 요청이 교체를 보류하고, 되살릴 수 없는 증거는 사유와 조건을 남김"
smoke_case_done holds; fi
