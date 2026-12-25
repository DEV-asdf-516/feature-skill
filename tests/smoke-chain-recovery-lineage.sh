#!/usr/bin/env bash
# =============================================================
# tests/smoke-chain-recovery-lineage.sh — 사슬 복구의 재사용 판정(봉인된 계보·확정 제거)과 판정 기록 회귀. 준비는 tests/chain-recovery-lineage-fixture.sh.
#   chain    TST-001. 뒤 unit 이 고친 새 파일의 unit: 기준은 02 에서 정지, 현재는 워커 없이 재검증 PASS · 실패/이력 없음은 워커 1회
#            TST-006. 활성 계획 안의 재실행 → 새 승인·취소·계획 없이 리뷰까지
#            TST-019. 단위 검사를 설정한 TST-001: 기준은 02 의 검사 없이 정지, 현재는 PASS 영수증이 그 실행의 단위 검사 기록을 가리킨다
#   matrix   TST-002. 뒤 변경 종류별 판정(한 줄·같은 hunk·인접·공유 경로·rename·재생성·모드·바이너리·연속 변경)
#   records  TST-002·017. 수용 기록이 없는 계보 → LINEAGE_UNPROVEN(패치는 역적용되는 상태), 기준은 역적용만으로 재사용
#   removal  TST-003. 경로 삭제·계약 REMOVE·의존/문맥 변경·실패하는 테스트와 [RECOVERY LATER CHANGES]
# =============================================================
# smoke-shards: chain | chain-check | matrix-base | matrix | records | removal
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-lineage-fixture.sh"

if smoke_case chain; then
# ===== TST-001 =====
# 워커 세션은 워커 프롬프트 지문에 묶이므로 01 의 재실행부터 보는 기준 비교는 기능 전체를 기준 런타임에서 만든다
chain_feature baseline; run
stopped "TST-001 기준" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(calls 'worker 01-core')" = 1 ] && [ "$(calls 'test 02-make')" = 0 ] && [ ! -e "$DIR/results/02-make" ] && [ ! -e "$AW/units/02-make/targeted-test-02.log" ] \
  && ! jq -e 'has("recovery")' "$AW/last-result.json" >/dev/null || fail "TST-001 기준: 재검증 결과나 테스트 없이 02 에서 멈춘 상태가 아님: $(paste -sd'|' "$MOCK_LOG")"
pass "TST-001 기준 런타임: 뒤 unit 이 고친 새 파일의 unit 02 에서 검사 없이 UNIT_CHECKPOINT_CHAIN_STALE"
restore blank; chain_feature; keep active; run
[ "$RC" = 0 ] || fail "TST-001: 복구가 끝나지 않음($RC·$(reason))"
[ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-001: 02 판정이 다름: $(verdict 02-make)"
[ "$(grep -v '^test' "$MOCK_LOG" | paste -sd'|' -)" = 'worker 01-core|worker 05-open|reviewer|full-test' ] || fail "TST-001: 모델 호출이 다름: $(paste -sd'|' "$MOCK_LOG")"
jq -e 'has("recovery") | not' "$AW/last-result.json" >/dev/null && ! grep -q '^  recovery: ' "$TMP/run.log" || fail "TST-001: 복구 정지가 아닌 결과에 recovery 가 있음"
pass "TST-001: 계보가 증명된 02 는 워커 없이 현재 검사로 REVALIDATED_PASS, 01 은 승인된 한 번만 호출"
# ===== TST-001 실패 변형 · TST-006 =====
restore active; echo 'grep -q "^fixed$" src/made/log.txt' | testing 02-make; echo 'echo fixed >> src/made/log.txt' | work 02-make; run
[ "$RC" = 0 ] && [ "$(grep -v '^test' "$MOCK_LOG" | paste -sd'|' -)" = 'worker 01-core|worker 02-make|worker 05-open|reviewer|full-test' ] || fail "TST-006: 02 워커 1회 뒤 리뷰까지 가지 않음($RC): $(paste -sd'|' "$MOCK_LOG")"
[ "$(verdict 02-make)" = "RERUN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] && [ "$(jq -r .attempt "$DIR/results/02-make/verdict.json")" = worker ] || fail "TST-001 실패 변형: $(cat "$DIR/results/02-make/verdict.json")"
[ "$(ls "$AW/recovery/approved")" = "$KID" ] && [ ! -e "$FLAG" ] && ! ls "$DIR"/cancel* "$DIR"/resumed* >/dev/null 2>&1 && [ -f "$DIR/finished" ] || fail "TST-006: 새 승인·취소·계획 없이 끝난 것이 아님"
[ "$(verdict 03-edit)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(verdict 04-more)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-006: 뒤 완료 unit 을 다시 검사하지 않음: $(verdict 03-edit) / $(verdict 04-more)"
grep -q '^two by 04$' src/made/m.txt || fail "TST-006: 재실행이 뒤 unit 의 코드를 되감음"
pass "TST-001·006: 02 의 테스트가 실패하면 같은 계획 안에서 워커 1회 → 뒤 완료 unit 재검사 → 리뷰·DONE"
# 필요한 이력이 없으면 검사 전에 승인된 재실행
restore active; reseal units/03-edit/done.json; run
[ "$(calls 'worker 02-make')" = 1 ] && [ "$(calls 'worker 01-core')" = 1 ] && [ "$(verdict 02-make)" = "RERUN_REQUIRED LINEAGE_UNPROVEN false null" ] || fail "TST-001 이력 없음: $(verdict 02-make) / $(paste -sd'|' "$MOCK_LOG")"
pass "TST-001: 뒤 unit 의 수용 기록이 없으면 검사 없이 LINEAGE_UNPROVEN → 워커 1회"
smoke_case_done chain; fi

if smoke_case chain-check; then
# ===== TST-019 단위 검사를 설정한 TST-001 =====
# 정상 완료에서도 단위 검사가 돌므로 실행 기록은 복구 실행 직전에 비우고 그 뒤 것만 센다
UNIT_CHECK_LOG="$TMP/unit-check.log"
cat > "$TMP/bin/unit-check-log" <<EOM
#!/usr/bin/env bash
echo "\$UNIT_CHECK_UNIT_ID" >> "$UNIT_CHECK_LOG"
EOM
chmod +x "$TMP/bin/unit-check-log"
for rt in current baseline; do config_fixture_set "$TMP/skills/$rt/config.sh" UNIT_CHECK_CMD "$TMP/bin/unit-check-log"; done
checked() { grep -Fxc -- "$1" "$UNIT_CHECK_LOG" || true; }
restore blank; chain_feature baseline
[ "$(checked 02-make)" != 0 ] || fail "TST-019 기준: 정상 완료에서 설정한 단위 검사가 돌지 않음"
: > "$UNIT_CHECK_LOG"; run
stopped "TST-019 기준" UNIT_CHECKPOINT_CHAIN_STALE
[ "$(calls 'worker 01-core')" = 1 ] && [ "$(checked 02-make)" = 0 ] && [ "$(calls 'test 02-make')" = 0 ] && [ ! -e "$DIR/results/02-make" ] && [ ! -e "$AW/units/02-make/targeted-test-02.log" ] \
  || fail "TST-019 기준: 02 의 단위 검사·테스트 없이 멈춘 상태가 아님: $(paste -sd'|' "$UNIT_CHECK_LOG") / $(paste -sd'|' "$MOCK_LOG")"
pass "TST-019 기준 런타임: 단위 검사를 설정해도 02 는 단위 검사·테스트 없이 UNIT_CHECKPOINT_CHAIN_STALE"
restore blank; chain_feature; : > "$UNIT_CHECK_LOG"; run
[ "$RC" = 0 ] || fail "TST-019: 복구가 끝나지 않음($RC·$(reason))"
[ "$(verdict 02-make)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(calls 'worker 02-make')" = 0 ] && [ "$(calls 'worker 01-core')" = 1 ] \
  || fail "TST-019: 02 판정·워커 호출이 다름: $(verdict 02-make) / $(paste -sd'|' "$MOCK_LOG")"
# 05 가 트리를 바꾸므로 02 는 재검증 때와 마지막 검사 때 한 번씩 검사된다. 마지막 검사가 last.json 을 덮어쓰므로 첫 영수증은 history.jsonl 의 같은 seq 와 대조한다
[ "$(checked 02-make)" = 2 ] && [ "$(calls 'test 02-make')" = 2 ] || fail "TST-019: 02 의 단위 검사·테스트가 재검증과 마지막 검사에 한 번씩 돌지 않음: $(paste -sd'|' "$UNIT_CHECK_LOG") / $(paste -sd'|' "$MOCK_LOG")"
checks="$AW/units/02-make/unit-check"; receipt="$DIR/results/02-make/revalidate.json"; log="$(jq -r .targeted_test_log "$receipt")"
names_check() { # 영수증 단위-검사-기록 — PASS 영수증이 그 실행의 PASS 기록을 경로·seq·sha256 으로 가리킨다
  jq -e --arg sha "$(shasum -a 256 <<< "$2" | cut -d' ' -f1)" --argjson rec "$2" '.verdict == "PASS" and .test_executed == true and $rec.status == "PASS" and .unit_check.status == "PASS"
    and (.unit_check.path | endswith("units/02-make/unit-check/last.json")) and .unit_check.seq == $rec.seq and .unit_check.sha256 == $sha' "$1" >/dev/null \
    || fail "TST-019: PASS 영수증이 그 실행의 단위 검사 기록을 가리키지 않음: $1 $(jq -c .unit_check "$1")"
}
names_check "$receipt" "$(jq -c --argjson seq "$(jq .unit_check.seq "$receipt")" 'select(.seq == $seq)' "$checks/history.jsonl")"
names_check "$(ls "$DIR"/results/02-make/final-provisional-*/revalidate.json)" "$(cat "$checks/last.json")"
[ -f "$log" ] && [ "$(shasum -a 256 < "$log" | cut -d' ' -f1)" = "$(jq -r .targeted_test_log_sha256 "$receipt")" ] \
  && jq -e --arg log "$log" '.evidence | length == 2 and (.[0] | endswith("results/02-make/revalidate.json")) and .[1] == $log' "$DIR/results/02-make/verdict.json" >/dev/null \
  || fail "TST-019: 판정 근거가 영수증과 테스트 로그가 아님: $(jq -c .evidence "$DIR/results/02-make/verdict.json")"
pass "TST-019: 단위 검사를 설정하면 02 의 재검증 PASS 영수증이 그 실행의 PASS 단위 검사 기록과 테스트 로그를 가리킨다"
for rt in current baseline; do config_fixture_set "$TMP/skills/$rt/config.sh" UNIT_CHECK_CMD ""; done
smoke_case_done chain-check; fi

if smoke_case matrix-base || smoke_case matrix; then
# ===== TST-002 변경 종류 =====
lines() { seq 1 9 | sed 's/^/line /'; }
echo "base a" > src/a.txt; echo "base open" > src/open.txt
for f in hunk near share again; do lines > "src/$f.txt"; done; lines > src/mode.sh
printf 'mkdir -p src/made; printf "one\\ntwo\\nthree\\n" > src/made/m.txt\n' | work 02-made
for f in hunk near share again; do case $f in hunk) u=03;; near) u=04;; share) u=05;; again) u=07;; esac
  echo "sed -i.bak 's/^line 5\$/line 5 by $u/' src/$f.txt; rm -f src/$f.txt.bak" | work "$u-$f"; done
printf 'mkdir -p src/ren; printf "alpha\\nbeta\\ngamma\\n" > src/ren/old.txt\n' | work 06-ren
echo "sed -i.bak 's/^line 5\$/line 5 by 08/' src/mode.sh; rm -f src/mode.sh.bak" | work 08-mode
printf 'printf "\\000\\001one" > src/bin.dat\n' | work 09-bin
cat > "$MOCK_STATE/work-10-later.sh" <<'EOT'
edit() { sed -i.bak "$1" "$2"; rm -f "$2.bak"; }
edit 's/^two$/two by 10/' src/made/m.txt
edit 's/^line 5 by 03$/line 5 by 10/' src/hunk.txt
edit 's/^line 6$/line 6 by 10/' src/near.txt
edit 's/^line 5 by 05$/line 5 by 10/' src/share.txt
mv src/ren/old.txt src/ren/new.txt
rm -f src/again.txt
chmod +x src/mode.sh
printf '\000\001two' > src/bin.dat
EOT
cat > "$MOCK_STATE/work-11-last.sh" <<'EOT'
sed -i.bak 's/^two by 10$/two by 11/' src/made/m.txt; rm -f src/made/m.txt.bak
sed -i.bak 's/^line 5 by 10$/line 5 by 11/' src/share.txt; rm -f src/share.txt.bak
echo "written again" > src/again.txt
EOT
LATER=src/made/m.txt,src/hunk.txt,src/near.txt,src/share.txt,src/ren/old.txt,src/ren/new.txt,src/again.txt,src/mode.sh,src/bin.dat
use_runtime current
begin . 01-core:src/a.txt:- 02-made:src/made/:- 03-hunk:src/hunk.txt:- 04-near:src/near.txt:- 05-share:src/share.txt:- 06-ren:src/ren/:- 07-again:src/again.txt:- \
  08-mode:src/mode.sh:- 09-bin:src/bin.dat:- "10-later:$LATER:-" "11-last:src/made/m.txt,src/share.txt,src/again.txt:-" 12-open:src/open.txt:-
replan "$CHANGE_01"; activate
fi
if smoke_case matrix-base; then
# 같은 fixture 를 unit 마다 그 직전 상태에서 기준 런타임으로 한 번 더 돌린다 — 되돌려지지도 병합되지도 않는 변경은 전부 검사 없이 멈춘다
for u in 02-made 03-hunk 04-near 05-share 06-ren 07-again 09-bin; do
  ! reverse_applies "$u" 2>/dev/null || fail "TST-002 전제: $u 의 패치가 역적용된다"
  hold_at "$u"; keep before; baseline_stops "TST-002 $u" "$u"; restore before
done
pass "TST-002 기준 런타임: 역적용·병합이 안 되는 뒤 변경 일곱 종류가 모두 검사 전에 정지"
smoke_case_done matrix-base; fi
if smoke_case matrix; then
run
[ "$RC" = 0 ] || fail "TST-002: 복구가 끝나지 않음($RC·$(reason))"
for u in 02-made 03-hunk 04-near 05-share 07-again 08-mode 09-bin 10-later 11-last; do
  [ "$(verdict "$u")" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-002: $u 판정이 다름: $(verdict "$u")"
done
[ "$(verdict 06-ren)" = "RERUN_REQUIRED RESULT_REMOVED false null" ] || fail "TST-002: rename 판정이 다름: $(verdict 06-ren)"
[ "$(cd "$DIR/results" && ls -d */accepted-worker | paste -sd'|' -)" = '01-core/accepted-worker|06-ren/accepted-worker|12-open/accepted-worker' ] || fail "TST-002: 이 세대에서 워커를 부른 unit 이 다름: $(cd "$DIR/results" && ls -d */accepted-worker)"
pass "TST-002: 한 줄·같은 hunk·인접·세 unit 공유·재생성·모드·바이너리·연속 변경은 REVALIDATED_PASS, rename 은 RESULT_REMOVED 재실행"
smoke_case_done matrix; fi

if smoke_case records; then
# ===== TST-002 수용 기록 =====
records_feature() { # [런타임]
use_runtime "${1:-current}"
seq 1 40 | sed 's/^/line /' > src/two.txt; echo "base a" > src/a.txt
echo "sed -i.bak 's/^line 2\$/line 2 by 02/' src/two.txt; rm -f src/two.txt.bak" | work 02-two
echo "sed -i.bak 's/^line 30\$/line 30 by 03/' src/two.txt; rm -f src/two.txt.bak" | work 03-far
# 04 는 두 번 고쳤지만 테스트가 계속 실패해 진행 중으로 남는다
echo 'exit 1' | testing 04-open; echo 'echo "attempt" >> src/two.txt' | work 04-open
OPEN_LAST=1 begin . 01-core:src/a.txt:- 02-two:src/two.txt:- 03-far:src/two.txt:- 04-open:src/two.txt:-
[ -f "$AW/units/04-open/test-fix-01-result.json" ] && [ "$(grep -c '^attempt$' src/two.txt)" = 2 ] || fail "TST-002 준비: 04 의 두 시도가 기록되지 않음"
keep stopped; replan "$CHANGE_01"; activate; keep active
}
records_feature baseline
mv "$MOCK_STATE/test-04-open.sh" "$TMP/test-04-open.kept"; reseal units/03-far/done.json
! tar -tf "$DIR/unit-evidence.tar" | grep -qx 'units/03-far/done.json' && reverse_applies 02-two || fail "TST-017 전제: 기록이 남아 있거나 02 의 패치가 역적용되지 않는다"
run; [ "$(calls 'worker 02-two')" = 0 ] && [ "$(calls 'test 02-two')" -ge 1 ] && jq -e '.verdict == "PASS"' "$DIR/results/02-two/revalidate.json" >/dev/null && [ ! -e "$DIR/results/02-two/verdict.json" ] || fail "TST-017 기준: 역적용만으로 02 를 재사용하지 않음: $RC $(paste -sd'|' "$MOCK_LOG")"
pass "TST-017 기준 런타임: 뒤 unit 의 수용 기록이 없어도 역적용만으로 02 를 검사해 워커 없이 완료를 유지"
restore blank; records_feature
rm -f "$MOCK_STATE/test-04-open.sh"; reverse_applies 02-two || fail "TST-002 전제: 02 의 패치가 역적용되지 않는다"
run; [ "$RC" = 0 ] && [ "$(verdict 02-two)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] && [ "$(calls 'worker 02-two')" = 0 ] || fail "TST-002: 진행 중 시도까지 이어진 계보를 인정하지 않음: $RC $(verdict 02-two)"
pass "TST-002: 완료 unit 과 진행 중 unit 의 기록된 시도가 이어지면 계보 증명"
restore active; rm -f "$MOCK_STATE/test-04-open.sh"; reseal units/03-far/done.json; run
[ "$(verdict 02-two)" = "RERUN_REQUIRED LINEAGE_UNPROVEN false null" ] && [ "$(calls 'worker 02-two')" = 1 ] || fail "TST-002: 수용 기록 없는 뒤 unit: $(verdict 02-two)"
restore stopped; rm -f "$AW/units/04-open/test-fix-01-result.json" "$MOCK_STATE/test-04-open.sh"; replan "$CHANGE_01"; activate
reverse_applies 02-two || fail "TST-002 전제: 02 의 패치가 역적용되지 않는다"; run
[ "$(verdict 02-two)" = "RERUN_REQUIRED LINEAGE_UNPROVEN false null" ] && [ "$(calls 'worker 02-two')" = 1 ] || fail "TST-002: 결과 기록 없는 진행 중 시도: $(verdict 02-two)"
pass "TST-002: 패치가 역적용돼도 완료·시도의 기록이 없으면 검사 없이 LINEAGE_UNPROVEN"
smoke_case_done records; fi

if smoke_case removal; then
# ===== TST-003 삭제·계약 REMOVE·의존 =====
use_runtime current
echo "base a" > src/a.txt; echo "base s" > src/sym.txt; echo "base d" > src/dep.txt; echo "base o" > src/open.txt
echo 'mkdir -p src/made; echo made > src/made/m.txt' | work 02-make
echo 'rm -f src/made/m.txt' | work 05-drop
begin '(.implementation.points[] | select(.id == "IMP-003") | .symbols) = [{action:"ADD", name:"widget_open", path:"src/sym.txt", signature:"widget_open()"}]
  | (.implementation.points[] | select(.id == "IMP-006") | .symbols) = [{action:"REMOVE", name:"widget_open", path:"src/sym.txt", signature:"widget_open()"}]
  | (.implementation.tests[] | select(.id == "TST-004") | .implementation_refs) = ["IMP-004","IMP-001"]' \
  01-core:src/a.txt:- 02-make:src/made/:- 03-symbol:src/sym.txt:- 04-depends:src/dep.txt:- 05-drop:src/made/m.txt:- 06-remove:src/sym.txt:- 07-open:src/open.txt:-
replan "$CHANGE_01"; activate
hold_at 02-make; keep before; baseline_stops "TST-003 삭제" 02-make; restore before
pass "TST-003 기준 런타임: 뒤 unit 이 지운 파일의 unit 에서 검사 없이 정지(RESULT_REMOVED 없음)"
run; [ "$RC" = 0 ] || fail "TST-003: 복구가 끝나지 않음($RC·$(reason))"
[ "$(verdict 02-make)" = "RERUN_REQUIRED RESULT_REMOVED false null" ] || fail "TST-003 삭제: $(verdict 02-make)"
[ "$(verdict 03-symbol)" = "RERUN_REQUIRED RESULT_REMOVED false null" ] || fail "TST-003 계약 REMOVE: $(verdict 03-symbol)"
[ "$(verdict 04-depends)" = "RERUN_REQUIRED DEPENDENCY_CHANGED false null" ] || fail "TST-003 의존: $(verdict 04-depends)"
[ "$(calls 'worker 02-make')$(calls 'worker 03-symbol')$(calls 'worker 04-depends')" = 111 ] || fail "TST-003: 확정 제거·의존 변경의 워커가 한 번씩이 아님: $(paste -sd'|' "$MOCK_LOG")"
[ "$(verdict 06-remove)" = "REVALIDATED_PASS CHECKS_PASSED true PASS" ] || fail "TST-003: 제거한 쪽의 unit 판정이 다름: $(verdict 06-remove)"
pass "TST-003: 삭제된 경로와 계약이 REMOVE 한 symbol 은 검사가 통과할 상태여도 RESULT_REMOVED, 의존 변경은 DEPENDENCY_CHANGED"

# ===== TST-003 rolling context · 실패하는 테스트의 프롬프트 =====
restore blank; chain_feature; keep active
echo '{"upsert":[{"kind":"INVARIANT","subject":"core.limit","note":"Limit is now 3."}],"remove":[]}' > "$MOCK_STATE/context-01-core.json"
run; [ "$(verdict 02-make)" = "RERUN_REQUIRED CONTEXT_CHANGED false null" ] && [ "$(calls 'worker 02-make')" = 1 ] || fail "TST-003 문맥: $(verdict 02-make)"
block() { sed -n '/^\[RECOVERY LATER CHANGES\]$/,/^\[\/RECOVERY LATER CHANGES\]$/p' "$MOCK_STATE/prompt-$1.txt"; }
[ "$(block 05-open | sed -n 2p)" = none ] || fail "TST-003: 재실행이 아닌 unit 에 뒤 변경 블록이 있음: $(block 05-open)"
restore active; echo 'grep -q "^fixed$" src/made/log.txt' | testing 02-make; echo 'echo fixed >> src/made/log.txt' | work 02-make; run
[ "$(verdict 02-make)" = "RERUN_REQUIRED TARGETED_TEST_FAILED true FAIL" ] && [ "$(calls 'worker 02-make')" = 1 ] || fail "TST-003 실패하는 테스트: $(verdict 02-make)"
[ "$(block 02-make | sed '1d;$d')" = 'unit=03-edit implementation_refs=IMP-003 paths=src/made/m.txt
unit=04-more implementation_refs=IMP-004 paths=src/made/m.txt' ] || fail "TST-003: 뒤 변경 블록이 다름: $(block 02-make)"
[ "$(block 01-core | sed -n 2p)" = none ] && ! block 02-make | LC_ALL=C grep -q '[^ -~]' || fail "TST-003: 겹치지 않는 unit 의 블록이 none 이 아니거나 한글이 있음: $(block 01-core)"
pass "TST-003: 문맥 변경은 CONTEXT_CHANGED, 실패하는 테스트는 뒤 unit·경로를 받은 워커 1회"
smoke_case_done removal; fi
