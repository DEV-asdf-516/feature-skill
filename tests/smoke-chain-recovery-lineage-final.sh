#!/usr/bin/env bash
# =============================================================
# tests/smoke-chain-recovery-lineage-final.sh — 사슬 복구의 마지막 검사·마지막 수리·영수증 판정 회귀. 준비는 tests/chain-recovery-lineage-fixture.sh.
#   final    TST-007. 뒤 unit 이 깨뜨린 기능·바뀐 ignored 입력·보존 unit 의 마지막 검사, 소진된 마지막 수리, 영수증 version 1·2
# TST-016 은 final 의 정지마다 --contract-impact --json 을 함께 본다.
# =============================================================
# smoke-shards: baseline | final | final-repair | final-inputs
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-lineage-fixture.sh"

# ===== TST-007 마지막 검사 =====
final_feature() { # [런타임] — 01 보존, 02 재실행, 03·04 재검증, 05 미완료. 03 의 테스트는 ignored 입력을 읽고, 05 가 그 테스트에 입력 하나를 더한다
  use_runtime "${1:-current}"
  for f in k a f n e; do echo "base $f" > "src/$f.txt"; done
  echo '*.data' > tests/.gitignore; echo ready > tests/input.data; echo one > tests/extra.data
  printf '%s\n' '#!/usr/bin/env bash' 'grep -q ready tests/input.data || exit 1' 'exec bash tests/unit.sh 03-func' > tests/func.sh
  begin '.units[2].targeted_test.argv = ["bash","tests/func.sh"]' 01-keep:src/k.txt:- 02-core:src/a.txt:- 03-func:src/f.txt:- 04-next:src/n.txt:- 05-open:src/e.txt,tests/func.sh:-
  replan "$CHANGE_02"; activate
  [ "$(jq -r '[.units[].action] | join(" ")' "$DIR/plan.json")" = "preserve rerun revalidate revalidate resume" ] || fail "TST-007 준비: 계획이 다름: $(jq -c .units "$DIR/plan.json")"
  cat > "$MOCK_STATE/work-05-open.sh" <<'EOT'
echo broken >> src/e.txt
printf '%s\n' '#!/usr/bin/env bash' 'grep -q ready tests/input.data || exit 1' 'cat tests/extra.data > /dev/null' 'exec bash tests/unit.sh 03-func' > tests/func.sh
EOT
}
BROKEN='! grep -q broken src/e.txt'
exhaust() { # 03 의 마지막 수리 뒤 04 의 마지막 수리가 03 을 다시 깨뜨린다
  echo "$BROKEN || { grep -q fixed src/f.txt && ! grep -q again src/n.txt; }" | testing 03-func; echo 'echo fixed >> src/f.txt' | work 03-func
  echo "$BROKEN || grep -q again src/n.txt" | testing 04-next; echo 'echo again >> src/n.txt' | work 04-next
}
exhausted() { # 이름 — 03·04 의 마지막 수리 한 번씩 뒤 03 이 막는다
  stopped "$1" UNIT_CHECKPOINT_CHAIN_STALE
  [ "$(grep -v '^test' "$MOCK_LOG" | paste -sd'|' -)" = 'worker 02-core|worker 05-open|worker 03-func|worker 04-next' ] && [ -f "$AW/recovery/active.json" ] || fail "$1: 마지막 수리가 한 번씩이 아니거나 리뷰로 넘어감: $(paste -sd'|' "$MOCK_LOG")"
}
baseline_replan() { # 이름 — 기준은 replan 만 보이고 적용할 계획도 명령도 없이 같은 정지를 되풀이한다
  query | jq -e '.chain_recovery | .next_action == "replan" and .status == "STALE" and ([has("next_command"), has("verdict"), has("condition"), has("replan")] | any | not)' >/dev/null || fail "$1: 기준 조회가 다름: $(query)"
  run; stopped "$1 반복" UNIT_CHECKPOINT_CHAIN_STALE; ! grep -qv '^test' "$MOCK_LOG" || fail "$1: 기준의 재실행이 모델을 부름"
}
replan_stop() { # 이름 unit phase — 판정·결과·출력·조회가 같고, 되풀이해도 모델을 부르지 않는다
  local n
  for n in 1 2; do
    stopped "$1" UNIT_CHECKPOINT_CHAIN_STALE
    [ "$(verdict "$2/$3")" = "REPLAN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] && [ "$(jq -c . "$DIR/results/$2/$3/verdict.json")" = "$(recovery .)" ] && [ "$(recovery .model_call_allowed)" = false ] && line_matches || fail "$1: 판정이 다름: $(verdict "$2/$3") / $(recovery .)"
    shows "$1" "$2" replan none REPLAN_REQUIRED "$3/verdict.json"
    [ "$n" = 2 ] || run
  done
  ! grep -qv '^test' "$MOCK_LOG" && [ "$(calls "test $2")" = 0 ] || fail "$1: 같은 실패가 모델이나 그 검사를 다시 부름: $(paste -sd'|' "$MOCK_LOG")"
}
if smoke_case baseline; then
final_feature baseline; keep active; exhaust; run; exhausted "TST-007 기준 소진"; baseline_replan "TST-007 기준 소진"
jq -e '.version == 1' "$DIR/results/03-func/revalidate.json" >/dev/null || fail "TST-007 기준: 영수증이 version 1 이 아님"
restore active; echo "$BROKEN" | testing 01-keep; run; stopped "TST-007 기준 보존" UNIT_CHECKPOINT_CHAIN_STALE; baseline_replan "TST-007 기준 보존"
pass "TST-007 기준 런타임: 보존 unit 의 마지막 실패와 소진된 마지막 수리가 replan 만 보이고 적용할 명령 없이 같은 정지를 되풀이"
smoke_case_done baseline; fi

if smoke_case final || smoke_case final-repair || smoke_case final-inputs; then restore blank; final_feature; keep active; fi
if smoke_case final; then
exhaust; run; exhausted "TST-007 소진"; replan_stop "TST-007 소진" 03-func final-late
pass "TST-007: 03·04 의 마지막 수리는 한 번씩, 다시 깨진 03 은 REPLAN_REQUIRED 로 DONE 을 막고 추가 호출 없음"
restore active; echo "$BROKEN" | testing 01-keep; run; replan_stop "TST-007 보존" 01-keep final-preserve
[ "$(jq -r .attempt "$DIR/results/01-keep/final-preserve/verdict.json")" = worker ] && [ ! -e "$DIR/results/01-keep/late.json" ] || fail "TST-007 보존: 보존 unit 에 수리 권한이 생김"
pass "TST-007: 보존 unit 의 마지막 실패는 워커 없이 REPLAN_REQUIRED"
smoke_case_done final; fi

if smoke_case final-repair; then
# 깨진 기능을 마지막 수리가 고치면 그 뒤의 트리에서 다시 확인하고 끝난다
restore active; echo "$BROKEN || grep -q fixed src/f.txt" | testing 03-func; echo 'echo fixed >> src/f.txt' | work 03-func; run
[ "$RC" = 0 ] && [ "$(grep -v '^test' "$MOCK_LOG" | paste -sd'|' -)" = 'worker 02-core|worker 05-open|worker 03-func|reviewer|full-test' ] || fail "TST-007 수리: $RC $(paste -sd'|' "$MOCK_LOG")"
jq -e --arg g "$KID" '.version == 2 and .id == $g and .unit == "04-next" and .verdict == "PASS" and .test_executed == true and .unit_check == null and (.run_id | startswith("revalidate-receipt."))
  and ([.contract_binding, .unit_contract_fingerprint, .done_evidence, .lineage_sha256, .ignored_inputs_sha256, .targeted_test_log_sha256] | all(test("^[0-9a-f]{64}$")))' "$DIR/results/04-next/revalidate.json" >/dev/null || fail "TST-007: 영수증이 version 2 가 아님: $(cat "$DIR/results/04-next/revalidate.json")"
[ "$(jq -r .unit_contract_fingerprint "$DIR/results/04-next/revalidate.json")" = "$(jq -r .unit_contract_fingerprint "$AW/units/04-next/done.json")" ] || fail "TST-007: 영수증의 unit 계약 지문이 완료 기록과 다름"
pass "TST-007: 뒤 unit 이 깨뜨린 기능은 마지막 수리 1회 뒤 리뷰·전체 검증까지, 새 영수증은 version 2"
smoke_case_done final-repair; fi

if smoke_case final-inputs; then
# 검사 사이에 바뀐 ignored 입력 + 이전 런타임의 version 1 영수증
restore active; hold_at 05-open; keep at05
# 진도 기록을 읽지 못한 것과 어긋난 것을 구분하고, 지나간 정지는 조회에 남지 않는다
echo '{}' > "$DIR/progress.json"; run; stopped "TST-007 진도 불일치" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(verdict 02-core)" = "BLOCKED_UNSAFE PROGRESS_MISMATCH false null" ] && [ ! -s "$MOCK_LOG" ] || fail "TST-007 진도 불일치: $(verdict 02-core)"
shows "TST-007 진도 불일치" 02-core resolve-unsafe none STALE verdict.json
restore at05; chmod 000 "$DIR/progress.json"; run; chmod 600 "$DIR/progress.json"; stopped "TST-007 진도 읽기 실패" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(verdict 02-core)" = "RETRY_CHECK GIT_EXEC_ERROR false null" ] && [ ! -s "$MOCK_LOG" ] || fail "TST-007 진도 읽기 실패: $(verdict 02-core)"
shows "TST-007 진도 읽기 실패" 02-core retry-check none ACTIVE verdict.json
echo 'exit 125' | testing 05-open; run; stopped "TST-007 05 판정 불가" UNIT_TEST_INCONCLUSIVE
query | jq -e '.chain_recovery | .next_unit == "05-open" and .verdict == null' >/dev/null || fail "TST-007: 지나간 02 의 정지가 조회에 남음: $(query)"
pass "TST-007: 어긋난 진도는 BLOCKED_UNSAFE, 읽지 못한 진도는 RETRY_CHECK — 워커 없이 멈추고 지난 정지는 조회에 남지 않음"
restore at05; receipt_v1 03-func
echo changed > tests/input.data; run; stopped "TST-007 승인한 입력 변경" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(recovery '[.verdict, .reason] | join(" ")')" = "BLOCKED_UNSAFE APPROVED_INPUTS_CHANGED" ] && [ ! -s "$MOCK_LOG" ] || fail "TST-007 승인한 입력 변경: $(recovery .)"
foretold_inputs "TST-007 승인한 입력 변경"
echo ready > tests/input.data; echo "$BROKEN || exit 125" | testing 03-func; run; stopped "TST-007 마지막 검사 판정 불가" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(sed '/^worker 05-open$/q' "$MOCK_LOG" | grep -c '^test 03-func$')" = 0 ] || fail "TST-007: version 1 영수증을 받지 않고 03 을 처음부터 다시 검사함"
mode="$(cd "$DIR/results/03-func" && ls -d final-provisional-*)"
[ "$(verdict "03-func/$mode")" = "RETRY_CHECK TARGETED_TEST_INCONCLUSIVE true INCONCLUSIVE" ] && [ "$(jq -c . "$DIR/results/03-func/$mode/verdict.json")" = "$(recovery .)" ] || fail "TST-007 판정 불가: $(recovery .)"
shows "TST-007 마지막 검사 판정 불가" 03-func retry-check none ACTIVE "$mode/verdict.json"
rm -f "$MOCK_STATE/test-03-func.sh"; echo two > tests/extra.data; run
[ "$RC" = 0 ] && [ "$(grep -v '^test' "$MOCK_LOG" | paste -sd'|' -)" = 'reviewer|full-test' ] && [ "$(calls 'test 03-func')" = 1 ] || fail "TST-007 입력 변경: $RC $(paste -sd'|' "$MOCK_LOG")"
sum="$(shasum -a 256 < tests/extra.data | cut -d' ' -f1)"
[ "$(cat "$DIR"/results/03-func/final-provisional-*/revalidate.json | jq -r --arg s "$sum" 'select(.version == 2) | .ignored_inputs[] | select(.path == "tests/extra.data" and .sha256 == $s) | .path')" = tests/extra.data ] || fail "TST-007: 마지막 영수증이 최신 ignored 입력에 묶이지 않음"
no_recovery "TST-007 끝난 복구"
pass "TST-007: 승인한 입력의 변경은 BLOCKED_UNSAFE, 판정 불가는 RETRY_CHECK, 마지막 PASS 는 최신 소스·ignored 입력에 결속, version 1 영수증도 인정"
smoke_case_done final-inputs; fi
