#!/usr/bin/env bash
# =============================================================
# tests/smoke-chain-recovery-lineage-outcomes.sh — 사슬 복구의 정지 판정과 결과별 판정 기록 회귀. 준비는 tests/chain-recovery-lineage-fixture.sh.
#   unsafe   TST-004. 유실 객체·변조·승인 뒤 변경·심볼릭 링크·미확정 요청 → BLOCKED_UNSAFE
#   outcomes TST-005. 재검증 경로의 결과별 판정 기록
#   text     TST-005. 문구 무영향 확정 경로의 결과별 판정 기록
# TST-016 은 outcomes·text 의 정지마다 --contract-impact --json 을 함께 본다.
# =============================================================
# smoke-shards: unsafe-base | unsafe | outcomes | outcomes-stops | outcomes-dead | text
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-lineage-fixture.sh"

if smoke_case unsafe-base || smoke_case unsafe; then
# ===== TST-004 =====
object_file() { printf '.git/objects/%s/%s' "${1:0:2}" "${1:2}"; }
unsafe() { # 이름 기대-사유 [reason [검증 전]] — 지금 상태에서 한 번 돌린다
  local before listing; echo waiting > "$FLAG"; before="$(authority)"; listing="$(under_recovery)"
  run; stopped "TST-004 $1" "${3:-UNIT_CHECKPOINT_CHAIN_STALE}"
  [ "$(recovery '[.verdict, .reason, (.model_call_allowed|tostring), .next_action] | join(" ")')" = "BLOCKED_UNSAFE $2 false resolve-unsafe" ] && line_matches || fail "TST-004 $1: 판정이 다름: $(recovery .)"
  ! grep -q '^worker\|reviewer\|validator' "$MOCK_LOG" && [ "$(cat "$FLAG")" = waiting ] || fail "TST-004 $1: 모델을 불렀거나 기다리는 승인을 소비함: $(paste -sd'|' "$MOCK_LOG")"
  [ "$(authority)" = "$before" ] || { diff <(printf '%s\n' "$before") <(authority) >&2; fail "TST-004 $1: 권위 기록이 바뀜"; }
  [ -z "${4:-}" ] || { [ "$(under_recovery)" = "$listing" ] && [ "$(recovery .unit)" = null ]; } || fail "TST-004 $1: 세대 검증 전에 recovery/ 를 씀"
}
fi
if smoke_case unsafe-base; then
chain_feature baseline
mv "$(object_file "$(jq -r .tree "$AW/units/02-make/done-tree.json")")" "$TMP/lost-object"; run
[ "$(calls 'worker 02-make')" = 1 ] || fail "TST-004 기준: 유실된 DONE tree 가 워커 재실행으로 가지 않음($RC·$(reason)): $(paste -sd'|' "$MOCK_LOG")"
pass "TST-004 기준 런타임: 유실된 DONE tree 를 재실행으로 낮춰 워커를 부름"
smoke_case_done unsafe-base; fi
if smoke_case unsafe; then
restore blank; chain_feature; hold_at 02-make; keep at02
mv "$(object_file "$(jq -r .tree "$AW/units/02-make/done-tree.json")")" "$TMP/lost-object-2"; unsafe "유실 객체" EVIDENCE_OBJECT_MISSING
[ "$(recovery .generation)" = "$KID" ] && [ "$(recovery .unit)" = 02-make ] && [ "$(jq -c . "$DIR/results/02-make/verdict.json")" = "$(recovery .)" ] || fail "TST-004 유실 객체: 판정 기록과 결과가 다름"
restore at02; mv "$(object_file "$(jq -r .tree "$AW/units/03-edit/done-tree.json")")" "$TMP/lost-object-3"; unsafe "뒤 unit 의 유실 객체" EVIDENCE_OBJECT_MISSING
restore at02; printf x >> "$DIR/unit-evidence.tar"; unsafe "변조된 증거 보존본" ACTIVE_RECORD_INVALID "" early
restore at02; pack="$(ls "$DIR"/repo/objects/pack/*.pack)"; chmod u+w "$pack"; printf 'x' | dd of="$pack" bs=1 seek=40 conv=notrunc 2>/dev/null; unsafe "변조된 소스 pack" ACTIVE_RECORD_INVALID "" early
restore at02; chmod u+w "$DIR/approval.receipt"; printf '%064d\n' 1 > "$DIR/approval.receipt"; unsafe "변조된 승인 영수증" ACTIVE_RECORD_INVALID "" early
restore at02; mv "$AW/recovery/active.json" "$TMP/active.moved"; unsafe "사라진 활성 기록" ACTIVE_RECORD_MISSING "" early
restore at02; jq -c '.units[2].title = "Changed"' "$AW/implementation-units.lock.json" > "$TMP/lock" && cat "$TMP/lock" > "$AW/implementation-units.lock.json"; unsafe "바뀐 범위 lock" APPROVED_INPUTS_CHANGED
restore at02; echo outside >> src/e.txt; keep changed; unsafe "승인 뒤 소스 변경" SOURCE_CHANGED
restore changed; use_runtime baseline; run; stopped "TST-004 기준 소스 변경" UNIT_CHECKPOINT_CHAIN_STALE
! jq -e 'has("recovery")' "$AW/last-result.json" >/dev/null && ! grep -q '^  recovery: ' "$TMP/run.log" || fail "TST-004 기준: 소스 변경 정지에 판정이 있음"; use_runtime current
restore at02; git update-index --chmod=+x src/e.txt; unsafe "승인 뒤 index 변경" APPROVED_INPUTS_CHANGED
restore at02; mkdir -p "$DIR/results/02-make"; ln -s /nonexistent "$DIR/results/02-make/revalidate.json"; unsafe "링크로 바뀐 영수증" RECEIPT_MISMATCH
restore at02; echo 'exit 125' | testing 03-edit; run; [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-004 준비: 02 영수증이 없음"
rm -f "$MOCK_STATE/test-03-edit.sh"; jq -c '.targeted_test_log_sha256 |= sub("^."; "z")' "$DIR/results/02-make/revalidate.json" > "$TMP/receipt" && cat "$TMP/receipt" > "$DIR/results/02-make/revalidate.json"
unsafe "변조된 영수증" RECEIPT_MISMATCH
restore at02; mkdir -p "$AW/native-agent/requests"
jq -n --arg r "$PWD/$AW/native-agent/requests/native-smoke.json" '{version:1, request_id:"native-smoke", state:"DISPATCHED", role:"WORKER", backend:"claude_native", slot:"WORKER|03-edit|worker", request_path:$r}' > "$AW/native-agent/requests/native-smoke.json"
jq 'del(.state,.backend)' "$AW/native-agent/requests/native-smoke.json" > "$AW/native-agent/pending.json"
unsafe "미확정 native 요청" NATIVE_REQUEST_PENDING
restore at02; echo 'echo partial >> src/e.txt; kill -9 "$(cat .agent-work/.runner.lock/pid)"; exit 1' | work 05-open; run
[ "$RC" != 0 ] && [ "$(calls 'worker 05-open')" = 1 ] && [ -f "$AW/units/05-open/worker-before.tree" ] || fail "TST-004 준비: 워커 도중 중단이 아님"
sleep 1; unsafe "결과가 기록되지 않은 Codex 턴" SOURCE_CHANGED
restore at02; echo 'kill -9 "$(cat .agent-work/.runner.lock/pid)"; exit 1' | work 05-open; run
sleep 1; unsafe "변경 없이 끊긴 Codex 턴" WORKER_OUTCOME_UNCERTAIN WORKER_OUTCOME_UNCERTAIN
# 소스 확인을 지난 뒤 진도 기록이 현재 트리와 어긋난다 — git 을 감싸 후보 판정의 첫 비교 때 기록을 바꾼다. 이력까지 없어도 재실행으로 낮추지 않는다
mkdir -p "$TMP/shim"; REAL_GIT="$(command -v git)"; export REAL_GIT
cat > "$TMP/shim/git" <<'EOT'
#!/usr/bin/env bash
case " $* " in *" --name-only -z --no-renames "*)
  if [ -f "$MOCK_STATE/progress" ]; then cat "$MOCK_STATE/progress" > "$(ls .agent-work/recovery/approved/*/progress.json)"; mv "$MOCK_STATE/progress" "$MOCK_STATE/progress.used"; fi;;
esac
exec "$REAL_GIT" "$@"
EOT
chmod +x "$TMP/shim/git"
for how in other-tree invalid; do
  restore at02; reseal units/03-edit/done.json
  if [ "$how" = invalid ]; then echo '{}' > "$MOCK_STATE/progress"; else jq -c --arg t "$(jq -r .tree "$DIR/plan.json")" '.tree = $t' "$DIR/progress.json" > "$MOCK_STATE/progress"; fi
  PATH="$TMP/shim:$PATH" run; stopped "TST-004 진도 불일치($how)" UNIT_CHECKPOINT_CHAIN_STALE
  [ -f "$MOCK_STATE/progress.used" ] && [ "$(verdict 02-make)" = "BLOCKED_UNSAFE SOURCE_CHANGED_AFTER_APPROVAL false null" ] && [ "$(jq -c . "$DIR/results/02-make/verdict.json")" = "$(recovery .)" ] && line_matches \
    && [ ! -s "$MOCK_LOG" ] && [ ! -e "$DIR/results/02-make/retirement.started" ] || fail "TST-004 진도 불일치($how): $(verdict 02-make) / $(paste -sd'|' "$MOCK_LOG")"
done
pass "TST-004: 승인 뒤 진도와 현재 트리의 불일치는 이력이 없어도 재실행이 아니라 SOURCE_CHANGED_AFTER_APPROVAL"
pass "TST-004: 유실·변조·승인 뒤 변경·링크·미확정 요청 열네 가지가 BLOCKED_UNSAFE — 모델 0회, 승인 미소비, 권위 기록 불변"
smoke_case_done unsafe; fi

# ---------- TST-005 공용 ----------
KILL_RUNNER='kill -9 "$(cat .agent-work/.runner.lock/pid)"'
with_unit_check() { # 검사 도구의 실행 오류를 넣을 수 있는 정적 검사
  printf '%s\n' '#!/usr/bin/env bash' '[ ! -f "$MOCK_STATE/unit-check-error" ] || exit 7' > "$TMP/bin/unit-check"; chmod +x "$TMP/bin/unit-check"
  for rt in current baseline; do config_fixture_set "$TMP/skills/$rt/config.sh" UNIT_CHECK_CMD "$TMP/bin/unit-check"; done
}
stop_verdict() { # 이름 정지-사유 "판정 사유 실행 결과" [unit] — verdict.json = last-result.json = 출력 줄, 워커 0회, 실패 기록 없음
  local u="${4:-02-make}"; stopped "$1" "$2"
  [ "$(verdict "$u")" = "$3" ] && [ "$(jq -c . "$DIR/results/$u/verdict.json")" = "$(recovery .)" ] && line_matches || fail "$1: 판정 기록이 서로 다름: $(verdict "$u") / $(recovery .)"
  [ "$(calls "worker $u")" = 0 ] && [ ! -e "$DIR/results/$u/revalidate-failed.json" ] && [ ! -e "$DIR/results/$u/revalidate.json" ] || fail "$1: 확정되지 않은 검사가 워커나 결과 기록으로 이어짐"
  case "$3" in RETRY_CHECK*) shows "$1" "$u" retry-check none ACTIVE verdict.json;; *) shows "$1" "$u" resolve-unsafe none STALE verdict.json;; esac
}

if smoke_case outcomes || smoke_case outcomes-stops || smoke_case outcomes-dead; then
with_unit_check; CHAIN_EDIT='.units[1].targeted_test.timeout_sec = 6'
chain_feature; hold_at 02-make; keep at02
fi
if smoke_case outcomes; then
# ===== TST-005 재검증 경로 =====
reseal units/03-edit/done.json; run
[ "$(verdict 02-make)" = "RERUN_REQUIRED LINEAGE_UNPROVEN false null" ] && [ "$(calls 'worker 02-make')" = 1 ] || fail "TST-005 검사 전 거부: $(verdict 02-make)"
restore at02; echo '[ -f src/made/fixed.txt ]' | testing 02-make; echo 'echo x > src/made/fixed.txt' | work 02-make; run
[ "$(verdict 02-make)" = "RERUN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] && [ "$(calls 'worker 02-make')" = 1 ] && jq -e '.reason == "targeted-test"' "$DIR/results/02-make/revalidate-failed.json" >/dev/null || fail "TST-005 확정 실패: $(verdict 02-make)"
restore at02; run; [ "$RC" = 0 ] && [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-005 성공: $RC $(verdict 02-make)"
no_recovery "TST-016 끝난 복구"
restore at02; shows "TST-016 판정 전" 02-make revalidate conditional-worker ACTIVE
hold_at 03-edit; [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-016 준비: 02 가 통과하지 않음"
shows "TST-016 성공 뒤" 03-edit revalidate conditional-worker ACTIVE
run; [ "$RC" = 0 ] && [ "$(calls 'worker 03-edit')" = 0 ] && [ "$(calls 'test 03-edit')" -ge 1 ] || fail "TST-016: 02 통과 뒤 03 의 검사로 이어지지 않음"
restore at02; echo 'exit 1' | testing 02-make; echo 'kill -9 "$(cat .agent-work/.runner.lock/pid)"; exit 1' | work 02-make; run; sleep 1
[ "$(calls 'worker 02-make')" = 1 ] && [ "$(verdict 02-make)" = "RERUN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] || fail "TST-016 준비: 확정 실패 뒤 워커까지 가지 않음"
shows "TST-016 확정 실패" 02-make revalidate worker ACTIVE verdict.json
pass "TST-016: 판정 전 conditional-worker, 성공 뒤에는 다음 미완료 unit 과 그 판정, 확정 실패 뒤 worker, 끝난 뒤 종전 출력 — 조회는 파일·승인 불변"
smoke_case_done outcomes; fi

if smoke_case outcomes-stops; then
restore at02; echo 'sleep 60' | testing 02-make; keep timeout; run
stop_verdict "TST-005 시간 초과" UNIT_CHECKPOINT_CHAIN_STALE "RETRY_CHECK TARGETED_TEST_TIMEOUT true TIMEOUT"
grep -q '^  detail: .*RETRY_CHECK.*같은 러너 명령' "$TMP/run.log" || fail "TST-005: 정지 설명에 다음 단계가 없음"
rm -f "$MOCK_STATE/test-02-make.sh"; run; [ "$RC" = 0 ] && [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-005: 원인을 없앤 재실행이 검사부터 끝나지 않음: $RC $(verdict 02-make)"
restore at02; echo 'exit 125' | testing 02-make; run; stop_verdict "TST-005 판정 불가" UNIT_CHECKPOINT_CHAIN_STALE "RETRY_CHECK TARGETED_TEST_INCONCLUSIVE true INCONCLUSIVE"
restore at02; : > "$MOCK_STATE/unit-check-error"; run; stop_verdict "TST-005 정적 검사 실행 오류" UNIT_CHECKPOINT_CHAIN_STALE "RETRY_CHECK UNIT_CHECK_ERROR true null"
[ "$(calls 'test 02-make')" = 0 ] || fail "TST-005: 정적 검사 오류 뒤 테스트를 실행함"
restore at02; printf ' ' >> "$AW/units/02-make/context-updates.json"; keep mismatch; run
stop_verdict "TST-005 증거 불일치" UNIT_CHECKPOINT_CHAIN_STALE "BLOCKED_UNSAFE EVIDENCE_MISMATCH false null"
jq -e '.next_action.code=="INSPECT_IMPACT" and .next_action.when=="read_only"' "$AW/last-result.json" >/dev/null || fail "TST-005: no read-only next step"
run
stopped "TST-005 반복" UNIT_CHECKPOINT_CHAIN_STALE
jq -e '.next_action.code=="NO_PROGRESS" and .next_action.command==null and .recovery.reason=="EVIDENCE_MISMATCH"' "$AW/last-result.json" >/dev/null &&
  [ ! -s "$MOCK_LOG" ] || { tail -12 "$TMP/run.log"; fail "TST-005: unchanged recovery reentered a stage"; }
pass "TST-005 재검증: 검사 전 거부·실패·성공·시간 초과·판정 불가·실행 오류·증거 불일치가 각자의 판정, 기록·결과·출력이 같음"
smoke_case_done outcomes-stops; fi

if smoke_case outcomes-dead; then
# 기준 런타임과 견줄 시간 초과·증거 불일치 상태는 outcomes 묶음과 같은 순서로 다시 만든다
restore at02; echo 'sleep 60' | testing 02-make; keep timeout
restore at02; printf ' ' >> "$AW/units/02-make/context-updates.json"; keep mismatch
# 결과가 기록되기 전에 죽은 검사 — 기준 런타임도 재사용 후보로 인정하는, 범위가 그대로인 04 에서 본다
restore at02; echo "$KILL_RUNNER" | testing 04-more; run; [ "$RC" != 0 ] && [ -e "$DIR/results/04-more/revalidate-running" ] || fail "TST-005 준비: 검사 도중 중단이 아님"
sleep 1; shows "TST-016 미기록 검사" 04-more inspect none STALE verdict.json; rm -f "$MOCK_STATE/test-04-more.sh"; keep killed; nonce="$(cat "$DIR/results/04-more/revalidate-running")"; run
stop_verdict "TST-005 미기록 결과" UNIT_CHECKPOINT_CHAIN_STALE "RETRY_CHECK UNRECORDED_OUTCOME true null" 04-more
[ ! -s "$MOCK_LOG" ] && [ "$(cat "$DIR/results/04-more/interrupted-retry-$nonce")" = "$nonce" ] && [ ! -e "$DIR/results/04-more/revalidate-running" ] || fail "TST-005: 예약을 보관하지 않았거나 검사를 실행함"
run; [ "$RC" = 0 ] && [ "$(verdict 04-more)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(calls 'test 04-more')" -ge 1 ] && [ ! -e "$DIR/cancelled.json" ] && [ "$(ls "$AW/recovery/approved")" = "$KID" ] || fail "TST-005: 같은 명령이 취소·재개 없이 검사를 다시 하지 않음: $RC $(verdict 04-more)"
pass "TST-005: 죽은 검사는 UNRECORDED_OUTCOME 으로 한 번 보고하고, 같은 명령이 취소·새 승인 없이 다시 검사"
use_runtime baseline
baseline_shows() { # 이름 — 기준의 조회는 판정 없이 conditional-worker 를 보이지만 이어진 실행은 워커 없이 멈춘다
  query | jq -e '.chain_recovery | .next_unit == "02-make" and .next_role == "conditional-worker" and (has("verdict") | not)' >/dev/null || fail "$1: 기준 조회가 다름: $(query)"
  run; stopped "$1" UNIT_CHECKPOINT_CHAIN_STALE; [ "$(calls 'worker 02-make')" = 0 ] || fail "$1: 기준이 워커를 부름"
}
restore timeout; baseline_shows "TST-016 기준 시간 초과"; restore mismatch; baseline_shows "TST-016 기준 불일치"
restore timeout; run; stopped "TST-005 기준 시간 초과" UNIT_CHECKPOINT_CHAIN_STALE; text1="$(jq -r .detail "$AW/last-result.json")"; ! jq -e 'has("recovery")' "$AW/last-result.json" >/dev/null || fail "TST-005 기준: recovery 가 있음"
restore mismatch; run; stopped "TST-005 기준 불일치" UNIT_CHECKPOINT_CHAIN_STALE; [ "$(jq -r .detail "$AW/last-result.json")" = "$text1" ] && ! jq -e 'has("recovery")' "$AW/last-result.json" >/dev/null || fail "TST-005 기준: 시간 초과와 불일치의 정지가 구분됨"
restore killed; receipt_v1 02-make 03-edit; for n in 1 2; do run; stopped "TST-005 기준 미기록 $n" UNIT_CHECKPOINT_CHAIN_STALE; [ ! -s "$MOCK_LOG" ] && [ -e "$DIR/results/04-more/revalidate-running" ] || fail "TST-005 기준: 미기록 검사의 재실행 $n 이 검사를 돌림"; done
printf '%s\n' "$KID" > "$FLAG"_CANCEL; run; [ -f "$DIR/cancelled.json" ] || fail "TST-005 기준: 취소되지 않음"
bash "$RUN" --contract-impact --json 2>/dev/null | jq -r .chain_recovery.resume_approval_id > "$FLAG"; run; [ "$(calls 'test 04-more')" -ge 1 ] || fail "TST-005 기준: 취소·재개 뒤에도 검사하지 않음"
pass "TST-005 기준 런타임: 시간 초과·불일치가 같은 문장으로 멈추고, 죽은 검사는 취소·재개 승인 전까지 같은 정지만 반복"
smoke_case_done outcomes-dead; fi

if smoke_case text; then
# ===== TST-005 문구 무영향 확정 경로 =====
with_unit_check; CHAIN_EDIT='.units[1].targeted_test.timeout_sec = 6'; TEXT_ONLY=1
chain_feature; hold_at 02-make; keep at02
[ "$(jq -r '.units[1] | "\(.action) \(.text_approval != null)"' "$DIR/plan.json")" = "rerun true" ] || fail "TST-005 준비: 02 가 문구 무영향 승인이 아님"
run; [ "$RC" = 0 ] && [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(jq -r .phase "$DIR/results/02-make/verdict.json")" = text-only ] && [ "$(calls 'worker 02-make')" = 0 ] || fail "TST-005 문구 성공: $RC $(verdict 02-make)"
restore at02; reseal units/03-edit/done.json; run
[ "$(verdict 02-make)" = "RERUN_REQUIRED LINEAGE_UNPROVEN false null" ] && [ "$(calls 'worker 02-make')" = 1 ] || fail "TST-005 문구 검사 전 거부: $(verdict 02-make)"
restore at02; echo '[ -f src/made/fixed.txt ]' | testing 02-make; echo 'echo x > src/made/fixed.txt' | work 02-make; run
[ "$(verdict 02-make)" = "RERUN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] && [ "$(calls 'worker 02-make')" = 1 ] || fail "TST-005 문구 확정 실패: $(verdict 02-make)"
restore at02; echo 'sleep 60' | testing 02-make; run; stop_verdict "TST-005 문구 시간 초과" UNIT_TEST_TIMEOUT "RETRY_CHECK TARGETED_TEST_TIMEOUT true TIMEOUT"
restore at02; echo 'exit 125' | testing 02-make; run; stop_verdict "TST-005 문구 판정 불가" UNIT_TEST_INCONCLUSIVE "RETRY_CHECK TARGETED_TEST_INCONCLUSIVE true INCONCLUSIVE"
restore at02; : > "$MOCK_STATE/unit-check-error"; run; stop_verdict "TST-005 문구 정적 검사 오류" UNIT_CHECK_ERROR "RETRY_CHECK UNIT_CHECK_ERROR true null"
restore at02; echo "$KILL_RUNNER" | testing 02-make; run; [ "$RC" != 0 ] && [ -f "$DIR/results/02-make/text-started.json" ] || fail "TST-005 문구 준비: 검사 도중 중단이 아님"
sleep 1; rm -f "$MOCK_STATE/test-02-make.sh"; run
[ "$RC" = 0 ] && [ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(calls 'worker 02-make')" = 0 ] || fail "TST-005 문구 미기록: 같은 명령이 검사를 다시 하지 않음: $RC $(verdict 02-make)"
pass "TST-005 문구 확정: 성공·검사 전 거부·실패·시간 초과·판정 불가·실행 오류·죽은 검사가 재검증 경로와 같은 판정(종전 상위 사유 유지)"
smoke_case_done text; fi
