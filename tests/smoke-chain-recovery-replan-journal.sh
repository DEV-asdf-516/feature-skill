#!/usr/bin/env bash
# =============================================================
# tests/smoke-chain-recovery-replan-journal.sh — 사슬 복구 세대의 교체 단계·가드·해제 회귀. 준비는 tests/chain-recovery-replan-fixture.sh.
#   journal   TST-009. 교체 단계마다 강제 종료 → 같은 기록으로 재개
#   guards    TST-011. 기록 없이 멈추는 가드(활성 기록·승인 입력·소스·링크로 바뀐 판정 경로)를 조회가 실행과 같은 판정으로 먼저 보인다
#   release   TST-010. 해제 → 계약 변경 → 의무 unit 재검증, 해제 두 번의 의무, 해제 도중 종료
# =============================================================
# smoke-shards: journal-a | journal-b | journal-c | journal-stops | journal-seal | guards | release | release-change | release-twice
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-replan-fixture.sh"

# journal 은 다섯 묶음으로 돈다(한 묶음의 CPU 시간을 한도 안에 두려는 것) — 준비는 같고, 강제 종료 지점 아홉은 셋씩 나눈다
if smoke_case journal-a || smoke_case journal-b || smoke_case journal-c || smoke_case journal-stops || smoke_case journal-seal; then
feature; preserve_failure; preview "TST-009"; keep ready; before="$(records "$KID")"
fi
journal_steps() { # 단계… — 그 단계에서 강제 종료한 뒤 같은 기록으로 재개한다
  local step want
  for step in "$@"; do
    restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT="supersede-$step" run
    [ "$RC" = 97 ] && [ -z "$(models)" ] || fail "TST-009 $step: 그 단계에서 끝나지 않음($RC·$(reason)) $(models)"
    case "$step" in VERIFIED|*SEALED|*PREDECESSOR_MARKED) want="$KID";; *) want="$NEXT";; esac
    [ "$(active)" = "$want" ] && [ "$(records "$KID")" = "$before" ] || fail "TST-009 $step: 활성 세대가 하나가 아니거나 이전 기록이 바뀜: $(active)"
    if [ "$step" != TOKEN_CONSUMED ]; then query | jq -e --arg n "$NEXT" '.verdict == "RECOVERY_ACTIVE" and (.chain_recovery | .state == "SUPERSEDING" and .plan_id == $n and .next_command != null and .condition != null)' >/dev/null || fail "TST-009 $step 조회: $(query)"; fi
    run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] && [ "$(records "$KID")" = "$before" ] && [ ! -e "$RTOKEN" ] && [ "$(cat "$AW/recovery/approved/$NEXT/consumed.token")" = "$NEXT" ] \
      && [ "$(jq -r '.steps | join(" ")' "$AW/recovery/supersede/$NEXT/journal.json")" = "VERIFIED SEALED PREDECESSOR_MARKED POINTER_SWITCHED TOKEN_CONSUMED" ] || fail "TST-009 $step 재개: $RC·$(reason) $(models)"
  done
}
if smoke_case journal-a; then
journal_steps VERIFIED before-SEALED SEALED
pass "TST-009: 교체 단계 앞 세 지점의 강제 종료 — 활성 세대는 언제나 하나, 다음 실행이 같은 기록으로 끝내고 워커는 한 번"
smoke_case_done journal-a; fi
if smoke_case journal-b; then
journal_steps before-PREDECESSOR_MARKED PREDECESSOR_MARKED before-POINTER_SWITCHED
pass "TST-009: 교체 단계 가운데 세 지점의 강제 종료 — 활성 세대는 언제나 하나, 다음 실행이 같은 기록으로 끝내고 워커는 한 번"
smoke_case_done journal-b; fi
if smoke_case journal-c; then
journal_steps POINTER_SWITCHED before-TOKEN_CONSUMED TOKEN_CONSUMED
pass "TST-009: 교체 단계 뒤 세 지점의 강제 종료 — 활성 세대는 언제나 하나, 다음 실행이 같은 기록으로 끝내고 워커는 한 번"
smoke_case_done journal-c; fi
if smoke_case journal-stops; then
# 소비할 승인이 없으면 교체는 끝나지 않는다 — 포인터를 옮기기 전에 죽었든 옮긴 뒤에 죽었든 같다
for step in before-POINTER_SWITCHED POINTER_SWITCHED; do
  restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT="supersede-$step" run; [ "$RC" = 97 ] || fail "TST-009 $step 준비: $RC"
  printf '%064d\n' 1 > "$RTOKEN"; run; stopped "TST-009 $step 승인 없는 재개" UNIT_CHECKPOINT_CHAIN_STALE
  [ "$(recovery '[.verdict, .reason] | join(" ")')" = "BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE" ] && [ -z "$(models)" ] && [ ! -e "$AW/recovery/approved/$NEXT/consumed.token" ] && [ "$(cat "$RTOKEN")" = "$(printf '%064d' 1)" ] \
    && [ "$(jq -r '.steps | join(" ")' "$AW/recovery/supersede/$NEXT/journal.json")" = "VERIFIED SEALED PREDECESSOR_MARKED POINTER_SWITCHED" ] || fail "TST-009 $step 승인 없는 재개: 소비 없이 끝남 $(recovery .)"
  foretold "TST-009 $step 승인 없는 교체" - initial "BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE" resolve-unsafe SUPERSEDING
  printf '%s\n' "$NEXT" > "$RTOKEN"; run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] && [ "$(cat "$AW/recovery/approved/$NEXT/consumed.token")" = "$NEXT" ] || fail "TST-009 $step 되돌린 승인: $RC·$(reason) $(models)"
done
pass "TST-009: 승인 소비를 확인하지 못하면 TOKEN_CONSUMED 를 적지 않고, 승인을 되돌리면 이어서 끝낸다"
restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT=supersede-SEALED run; printf x >> "$AW/recovery/approved/$NEXT/unit-evidence.tar"; run
stopped "TST-009 이어 갈 수 없는 교체" UNIT_CHECKPOINT_CHAIN_STALE; [ "$(recovery '[.verdict, .reason] | join(" ")')" = "BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE" ] && [ -z "$(models)" ] && [ "$(active)" = "$KID" ] || fail "TST-009 이어 갈 수 없는 교체: $(recovery .)"
pass "TST-009: 봉인이 훼손된 교체는 BLOCKED_UNSAFE 로 멈추고 아무 권한도 쓰지 않음"
smoke_case_done journal-stops; fi
if smoke_case journal-seal; then
# SEALED 를 적기 전에는 살아 있는 상태가 승인한 계획과 같을 때만 잇는다 — 후속 디렉터리가 이미 게시됐어도 같다
sealed_files() { find "$AW/recovery/approved/$NEXT" -type f -exec shasum -a 256 {} + 2>/dev/null | LC_ALL=C sort; }
for step in VERIFIED before-SEALED; do
  restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT="supersede-$step" run; [ "$RC" = 97 ] || fail "TST-009 $step 준비: $RC"
  sealed="$(sealed_files)"; cp src/n.txt "$TMP/n.txt"; echo outside >> src/n.txt
  foretold "TST-009 $step 뒤 바뀐 소스" - initial "BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE" resolve-unsafe SUPERSEDING
  [ "$(active)" = "$KID" ] && [ "$(cat "$RTOKEN")" = "$NEXT" ] && [ "$(records "$KID")" = "$before" ] && [ ! -e "$AW/recovery/approved/$KID/superseded.json" ] && [ "$(sealed_files)" = "$sealed" ] \
    && [ "$(jq -r '.steps | join(" ")' "$AW/recovery/supersede/$NEXT/journal.json")" = VERIFIED ] || fail "TST-009 $step 뒤 바뀐 소스: 봉인·활성 기록·토큰 중 하나가 바뀜"
  cat "$TMP/n.txt" > src/n.txt; run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] || fail "TST-009 $step 되돌린 소스: $RC·$(reason) $(models)"
done
for marker in started finished superseded.json; do
  restore ready; printf '%s\n' "$NEXT" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT=supersede-before-SEALED run; echo '{}' > "$AW/recovery/approved/$NEXT/$marker"
  foretold "TST-009 $marker 가 있는 후속" - initial "BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE" resolve-unsafe SUPERSEDING
  [ "$(active)" = "$KID" ] && [ "$(cat "$AW/recovery/approved/$NEXT/$marker")" = '{}' ] && [ -f "$RTOKEN" ] || fail "TST-009: $marker 가 있는 후속을 채택하거나 고침"
done
pass "TST-009: SEALED 기록 전에는 소스가 승인한 계획과 같고 표식 없는 봉인만 채택하며, 아니면 아무것도 바꾸지 않고 멈춘다"
smoke_case_done journal-seal; fi

if smoke_case guards; then
feature; keep activated; mkdir -p "$TMP/elsewhere"
printf x >> "$DIR/unit-evidence.tar"; foretold "TST-011 변조된 봉인" - initial "BLOCKED_UNSAFE ACTIVE_RECORD_INVALID" resolve-unsafe STALE INDETERMINATE
restore activated; chmod u+w "$DIR/approval.receipt"; printf '%064d\n' 1 > "$DIR/approval.receipt"; foretold "TST-011 변조된 승인" - initial "BLOCKED_UNSAFE ACTIVE_RECORD_INVALID" resolve-unsafe STALE INDETERMINATE
restore activated; git update-index --chmod=+x src/n.txt; foretold "TST-011 바뀐 index" - initial "BLOCKED_UNSAFE APPROVED_INPUTS_CHANGED" resolve-unsafe STALE
restore activated; echo outside >> src/n.txt; foretold "TST-011 바뀐 소스" 02-core initial "BLOCKED_UNSAFE SOURCE_CHANGED" resolve-unsafe STALE
[ "$(query | jq -c .chain_recovery.verdict)" = "$(jq -c . "$DIR/results/02-core/verdict.json")" ] || fail "TST-011: 기록된 뒤의 조회가 그 기록이 아님: $(query)"
pass "TST-011: 활성 기록·승인 입력·소스 가드의 판정을 조회가 먼저 보이고 실행이 같은 판정으로 멈춤"
linked() { # 이름 unit phase 링크 — 링크를 따라 쓰지 않고 근거가 그 링크를 가리킨다
  foretold "$1" "$2" "$3" "BLOCKED_UNSAFE RECORD_SYMLINKED" resolve-unsafe STALE
  [ "$(recovery '.evidence[-1]')" = "$4" ] && [ -L "$4" ] && [ -z "$(ls -A "$TMP/elsewhere")" ] || fail "$1: 링크를 따라 쓰거나 근거가 링크가 아님: $(recovery .)"
}
restore activated; mkdir -p "$DIR/results"; ln -s "$TMP/elsewhere" "$DIR/results/02-core"; linked "TST-011 링크된 결과 디렉터리" 02-core initial "$DIR/results/02-core"
restore activated; mkdir -p "$DIR/results/02-core"; ln -s "$TMP/elsewhere/verdict.json" "$DIR/results/02-core/verdict.json"; linked "TST-011 링크된 판정 파일" 02-core initial "$DIR/results/02-core/verdict.json"
restore activated; preserve_failure; keep failed
mv "$DIR/results/01-keep/final-preserve" "$TMP/final-preserve.kept"; ln -s "$TMP/elsewhere" "$DIR/results/01-keep/final-preserve"; linked "TST-011 링크된 마지막 검사 경로" 01-keep final-preserve "$DIR/results/01-keep/final-preserve"
restore failed; echo outside >> src/n.txt; foretold "TST-011 끝난 unit 뒤의 바뀐 소스" - initial "BLOCKED_UNSAFE SOURCE_CHANGED" resolve-unsafe STALE
# 다른 사유의 정지도 자기 경로가 링크면 결과에만 싣고 근거에 그 링크를 더한다
restore failed; mv "$DIR/results/02-core" "$TMP/core.kept"; ln -s "$TMP/core.kept" "$DIR/results/02-core"; listing="$(ls -A "$TMP/core.kept")"; echo '{}' > "$DIR/progress.json"; run; stopped "TST-011 링크된 진도 정지" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(recovery '[.verdict, .reason, .unit, .evidence[-1]] | join(" ")')" = "BLOCKED_UNSAFE PROGRESS_MISMATCH 02-core $DIR/results/02-core" ] && [ "$(ls -A "$TMP/core.kept")" = "$listing" ] && [ -z "$(models)" ] || fail "TST-011 링크된 진도 정지: $(recovery .)"
pass "TST-011: 링크로 바뀐 판정 경로에는 쓰지 않고 unit·phase·세대를 지닌 판정을 결과와 조회에만 실으며 근거가 링크를 가리킴"
smoke_case_done guards; fi

if smoke_case release || smoke_case release-change || smoke_case release-twice; then
approve_plan() { # 이름 — 일반 실행이 제시한 계획을 승인한다(해제 뒤에는 version 2)
  run; stopped "$1" UNIT_CHECKPOINT_CHAIN_STALE; [ -z "$(models)" ] || fail "$1: 승인 전에 모델을 부름: $(models)"
  Q="$(query)"; KID="$(jq -r .chain_recovery.plan_id <<< "$Q")"; DIR="$AW/recovery/approved/$KID"
  jq -e '.verdict == "NO_CANDIDATE" and (keys == ["chain_recovery","verdict","version"]) and (.chain_recovery | .state == "RELEASED" and .plan.version == 2 and .plan.kind == "successor")' <<< "$Q" >/dev/null || fail "$1 계획: $Q"
  printf '%s\n' "$KID" > "$FLAG"
}
feature; preserve_failure; preview "TST-010 해제"; keep ready; gen1="$KID"; before="$(records "$gen1")"
release_steps() { # 단계… — 그 단계에서 죽은 해제가 같은 기록으로 끝난다
  local step
  for step in "$@"; do
    restore ready; KID="$gen1"; printf '%s\n' "$FREE" > "$RTOKEN"; FEATURE_CHAIN_RECOVERY_FAULT="supersede-$step" run; [ "$RC" = 97 ] || fail "TST-010 해제 $step: $RC·$(reason)"
    query | jq -e '.chain_recovery.state == "SUPERSEDING"' >/dev/null || fail "TST-010 해제 $step 조회: $(query)"
    run; stopped "TST-010 해제 $step" UNIT_CHECKPOINT_CHAIN_STALE
    [ "$(active)" = none ] && [ ! -e "$RTOKEN" ] && [ "$(records "$gen1")" = "$before" ] && [ -z "$(models)" ] && [ "$(jq -c .units "$AW/recovery/obligations/$gen1.json")" = '["01-keep","02-core","03-func","04-next","05-open"]' ] || fail "TST-010 해제 $step 재개: $(active) $(models)"
  done
}
fi
if smoke_case release; then
release_steps before-PREDECESSOR_MARKED before-POINTER_SWITCHED
pass "TST-010: 해제는 의무 기록을 남기고 활성 기록을 거두며, 도중에 죽어도 같은 기록으로 끝나고 이전 완료를 쓰지 않음"
smoke_case_done release; fi
if smoke_case release-change || smoke_case release-twice; then release_steps POINTER_SWITCHED; keep released; first_record="$(cat "$AW/recovery/obligations/$gen1.json")"; fi
if smoke_case release-change; then
contract_fixture_edit "$TMP/repo" "$CHANGE_FIRST"; run; [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || fail "TST-010: 해제 뒤 계약 변경 계획이 나오지 않음: $(reason)"
change="$(jq -r .plan_id "$(ls -t "$AW"/contract-change/plans/*.json | head -1)")"; contract_fixture_approved_run "$RUN" --contract-change-apply "$change" > "$TMP/run.log" 2>&1 || fail "TST-010: 계약 변경 적용 실패"
consensus; approve_plan "TST-010 계약 변경 뒤"
jq -e --arg g "$gen1" '.chain_recovery.plan | [.units[] | .action] == ["rerun","revalidate","revalidate","revalidate","revalidate"] and .predecessor.id == $g and [.obligations[].released] == [$g] and .carried["02-core"].worker_attempts == 2' <<< "$Q" >/dev/null || fail "TST-010 해제 뒤 계획: $Q"
run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] || fail "TST-010 해제 뒤 완료: $RC·$(reason) $(models)"
for u in 02-core 03-func 04-next 05-open; do [ "$(verdict "$u")" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-010: 의무 unit $u 를 다시 검사하지 않음: $(verdict "$u")"; done
[ "$(jq -c .units "$AW/recovery/obligations/$gen1.closed-$KID.json")" = '["01-keep","02-core","03-func","04-next","05-open"]' ] && [ "$(cat "$AW/recovery/obligations/$gen1.json")" = "$first_record" ] || fail "TST-010: 의무가 닫히지 않거나 해제 기록이 바뀜"
pass "TST-010: 해제 뒤 계약 변경 → 의무 unit 은 재검증 뒤에만 재사용, 예산 누적과 의무 종결"
smoke_case_done release-change; fi
if smoke_case release-twice; then
# 두 번 해제하면 의무가 따로 남고, 두 해제를 묶은 세대가 끝나야 모두 닫힌다
restore released; approve_plan "TST-010 첫 해제 뒤"; jq -e '[.chain_recovery.plan.units[] | [.action, .reason]] | all(. == ["revalidate","RELEASE_OBLIGATION"])' <<< "$Q" >/dev/null || fail "TST-010: 의무 unit 이 모두 재검증이 아님: $Q"
echo 'echo no >> src/k.txt' | work 01-keep; run; stopped "TST-010 수정 한도 소진" UNIT_TEST_RETRIES_EXHAUSTED; gen2="$KID"
[ "$(models)" = 'worker 01-keep|worker 01-keep' ] && [ "$(verdict 01-keep)" = "REPLAN_REQUIRED BUDGET_EXHAUSTED true FAIL" ] && [ "$(recovery .reason)" = BUDGET_EXHAUSTED ] || fail "TST-010 수정 한도 소진: $(verdict 01-keep) $(models)"
preview "TST-010 두 번째 해제"; printf '%s\n' "$FREE" > "$RTOKEN"; approve_plan "TST-010 두 번째 해제 뒤"
jq -e --arg a "$gen1" --arg b "$gen2" '.chain_recovery.plan | .predecessor.id == $b and ([.obligations[] | {(.released): (.units | length)}] | add) == {($a):5, ($b):4} and .units[0].action == "resume" and (.units[1:] | all(.action == "revalidate"))' <<< "$Q" >/dev/null || fail "TST-010 두 해제의 의무: $Q"
[ "$(cat "$AW/recovery/obligations/$gen1.json")" = "$first_record" ] || fail "TST-010: 첫 해제 기록이 바뀜"
echo 'echo fixed >> src/k.txt' | work 01-keep; run; [ "$RC" = 0 ] && [ "$(models)" = 'worker 01-keep|reviewer|full-test' ] || fail "TST-010 두 해제 뒤 완료: $RC·$(reason) $(models)"
[ -f "$AW/recovery/obligations/$gen1.closed-$KID.json" ] && [ -f "$AW/recovery/obligations/$gen2.closed-$KID.json" ] || fail "TST-010: 두 해제의 의무가 함께 닫히지 않음"
pass "TST-010: 해제마다 의무 기록이 따로 남고, 둘을 묶은 세대가 끝난 뒤에만 모두 닫힘"
smoke_case_done release-twice; fi
