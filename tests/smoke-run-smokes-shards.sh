#!/usr/bin/env bash
# =============================================================
# 스모크: 스모크 병렬 실행기(tests/run-smokes.sh)의 사례 묶음(# smoke-shards) — 묶음 작업·사례 기록·파일 한도와 구간·시계 — 모델 호출 없음
# 파일 경로: tests/smoke-run-smokes-shards.sh
# 사용법: bash tests/smoke-run-smokes-shards.sh   (어디서든 실행 가능)
#
# 공용 준비(사례 디렉터리·가짜 스모크·실행 도우미): tests/run-smokes-fixture.sh
#  17. 사례 묶음(# smoke-shards) → 묶음마다 작업 하나가 같은 예산에서 동시에, 파일 결과 줄은 하나(묶음 줄은 들여 씀), summary.txt 는 파일 단위, plan.json·run.json
#  18. 묶음의 사례 기록 누락·중복 → INCONCLUSIVE(cases)·exit 125, 다른 묶음은 통과
#  19. 사례 선택(<패턴>:<사례>) → 그 묶음만·결과 줄은 묶음 ID, 없는 사례·나뉘지 않은 파일의 사례 선택·같은 사례 두 번 선언 → 실행 전 거부
#  20. 파일 한도는 묶음마다 새로 주지 않는다(-j 1 에서 뒤 묶음은 남은 시간만 받아 TIMEOUT), 그룹 잔존 없음
#  23. 묶음 결과의 파일 집계 잠금 실패 → 작업 줄이 다 있어도 MISSING·exit 125
#  24. 구간 잠금 경합 → 기다린 묶음은 잠금 안에서 잰 시각으로 한도(기다리는 동안 쓴 시간 차감, 소수)를 받음(run.json limit_sec)
#  25. 구간 잠금 실패 → 그 묶음은 실행하지 않고 INCONCLUSIVE·exit 125
#  26. 구간 기록 실패 → 다음 묶음 미실행, 끝을 적지 못한 묶음도 INCONCLUSIVE·exit 125
#  27. 판정 우선순위 — 끝 기록 실패와 exit 0·1·124·125·한도 초과가 겹치면 TIMEOUT > INCONCLUSIVE > 일반 실패(실행 결과 124, 시간 초과가 없으면 125)
#  28. 구간 읽기(디렉터리 항목·권한·끊긴 링크·디렉터리 없음·목록 불가 0300·0600, 0600 을 GNU 처럼 이름만 읽는 ls 로도)·쓰기 불가 0500(시작 기록 실패)·
#      해석(숫자 아님·시작 > 끝·미래 시작·필드 셋·빈 기록·공백·두 줄)·이름 목록에 없는 기록 실패 → 뒤 묶음 미실행·INCONCLUSIVE·exit 125
#  29. 단조 시계 실패(시작·끝) — 출력 없는 실패·형식 맞는 출력 + exit 7·exit 0 + 숫자 아님·역행 → INCONCLUSIVE·exit 125, 시작 시각을 못 잰 묶음은 실행하지 않음.
#      나누지 않은 파일도 같다(끝 시계 실패, 시작 시각을 못 잰 파일은 미실행)
#  30. 끝난 묶음의 구간 기록이 뒤에 비거나·사라지거나·두 줄이 됨(A | B | C, -j 1, 두 번째 묶음이 첫 묶음 기록을 깨뜨림) → 세 번째 묶음 미실행·INCONCLUSIVE·exit 125
#  31. SMOKE_TIMEOUT_SEC 가 0 으로 시작(08·010·0008) → 10진수 한도(8·10·8)로 계획·묶음 한도, exit 0, 구간 잠금 잔존 없음
#  32. 남은 한도는 소수점까지 세고 단조 시계 마감 시각으로 건다 — a: 반올림하면 남는 시간(한도 3초, A 1.25초 뒤 B 1.88초) → B TIMEOUT·exit 124,
#      b: 감시자보다 먼저 스스로 끝났어도 끝 시각이 마감을 넘으면 TIMEOUT(나누지 않은 파일·묶음)
#  33. 종료 경합 — 시작 시각을 잰 뒤 다른 묶음이 끝을 적어도(끝 > 시작) 쓴 시간은 그 시각에서 잘라 센다: 남은 한도 = 한도 − (B 시작 − A 시작), exit 0
#  34. 감시 실패(감시자의 sleep 실패) → 그룹 정리·INCONCLUSIVE(감시 실패)·exit 125 — a: TERM 에 exit 0 하는 스모크도, b: 유예 sleep 도 실패하면 바로 KILL(TERM 무시 자식 포함),
#      c: 묶음(끝 기록은 남아 뒤 묶음 한도에 반영)
# =============================================================
set -u
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes-fixture.sh"

# ---- 17. 사례 묶음(# smoke-shards) — 묶음마다 작업 하나, 같은 예산에서 동시에, 파일 결과 줄은 묶음이 모두 끝난 뒤 하나
# 두 묶음은 서로의 표식을 기다린다(동시에 돌지 않으면 10초 안에 끝나지 않는다)
WAIT_OTHER='await() { local n=0; while [ ! -e "$PIDS/$1" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done; [ -e "$PIDS/$1" ]; }'
new_case shards
shard_smoke smoke-sh.sh 'A | B C' "$WAIT_OTHER
if smoke_case A; then touch \"\$PIDS/a\"; await b || exit 1; smoke_case_done A; fi
if smoke_case B; then touch \"\$PIDS/b\"; await a || exit 1; smoke_case_done B; fi
if smoke_case C; then echo \"\$SMOKE_CASES\" > \"\$PIDS/c-env\"; smoke_case_done C; fi"
smoke smoke-pass.sh "$PASS_BODY"
run_case
[ "$RC" = 0 ] && ok "17: 묶음 두 개가 동시에 돌고 exit 0" || fail "17: exit $RC (0 기대) — $OUT"
[ "$(grep -c '^PASS tests/smoke-sh.sh [0-9]*s$' <<< "$OUT")" = 1 ] && [ "$(grep -c '^  · PASS tests/smoke-sh.sh@' <<< "$OUT")" = 2 ] \
  && grep -q '^  · PASS tests/smoke-sh.sh@B+C ' <<< "$OUT" && ok "17: 파일 결과 줄 하나 + 묶음 줄 둘" || fail "17: 결과 줄 — $OUT"
[ "$(cat "$CASE/pids/c-env" 2>/dev/null)" = "B C" ] && ok "17: 묶음이 자기 사례만 받음" || fail "17: SMOKE_CASES '$(cat "$CASE/pids/c-env" 2>/dev/null)'"
[ "$(grep -c . "$(logs_of)/summary.txt")" = 2 ] && ! grep -q '@' "$(logs_of)/summary.txt" && ok "17: summary.txt 에는 파일 단위 줄만" || fail "17: summary.txt — $(cat "$(logs_of)/summary.txt")"
grep -q '^통과 2 / 실패 0 / ' <<< "$OUT" && grep -q '작업 3개' <<< "$OUT" && ok "17: 요약은 파일 수, 계획 줄에 작업 수" || fail "17: 요약 — $OUT"
jq -e '(.jobs | length) == 3 and .max_concurrent >= 2 and all(.jobs[]; .user_cpu_sec >= 0)' "$(logs_of)/run.json" > /dev/null \
  && jq -e '(.jobs | map(.id) | sort) == ["tests/smoke-pass.sh", "tests/smoke-sh.sh@A", "tests/smoke-sh.sh@B+C"]' "$(logs_of)/plan.json" > /dev/null \
  && ok "17: plan.json·run.json(작업 3개, 최대 동시 2 이상, CPU)" || fail "17: JSON — $(cat "$(logs_of)/run.json" 2>/dev/null | head -c 600)"

# ---- 18. 묶음의 사례 기록이 맡은 사례와 다르면(누락·중복) 통과로 세지 않는다 → INCONCLUSIVE·exit 125
new_case shard-cases
shard_smoke smoke-miss.sh 'A B' 'if smoke_case A; then smoke_case_done A; fi
if smoke_case B; then :; fi'
shard_smoke smoke-dup.sh 'A | B' 'if smoke_case A; then smoke_case_done A; smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
run_case
[ "$RC" = 125 ] && ok "18: exit 125" || fail "18: exit $RC (125 기대) — $OUT"
grep -q '^FAIL tests/smoke-miss.sh [0-9]*s INCONCLUSIVE(cases: 기대 A B / 기록 A)$' <<< "$OUT" && ok "18: 누락된 사례 → INCONCLUSIVE" || fail "18: 누락 — $OUT"
grep -q '^  · FAIL tests/smoke-dup.sh@A [0-9]*s INCONCLUSIVE(cases: 기대 A / 기록 A A)$' <<< "$OUT" && grep -q '^FAIL tests/smoke-dup.sh [0-9]*s INCONCLUSIVE(' <<< "$OUT" \
  && grep -q '^  · PASS tests/smoke-dup.sh@B ' <<< "$OUT" && ok "18: 중복 기록 → 그 묶음과 파일이 INCONCLUSIVE, 다른 묶음은 통과" || fail "18: 중복 — $OUT"

# ---- 19. 사례 선택(<패턴>:<사례>) — 그 사례가 든 묶음만, 결과 줄은 묶음 ID. 없는 사례·나뉘지 않은 파일의 사례 선택은 실행 전 exit 1
new_case shard-select
shard_smoke smoke-sel.sh 'A | B C' 'if smoke_case A; then touch "$PIDS/ran-a"; smoke_case_done A; fi
if smoke_case B; then touch "$PIDS/ran-b"; smoke_case_done B; fi
if smoke_case C; then smoke_case_done C; fi'
smoke smoke-pass.sh "$PASS_BODY"
(cd "$CASE" && bash tests/run-smokes.sh -j 4 smoke-sel:C > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && [ -e "$CASE/pids/ran-b" ] && [ ! -e "$CASE/pids/ran-a" ] && grep -q '^PASS tests/smoke-sel.sh@B+C [0-9]*s$' <<< "$OUT" && grep -q '선택 실행' <<< "$OUT" \
  && ok "19: C 를 고르면 B+C 묶음만, 결과 줄은 묶음 ID, 선택 실행 표시" || fail "19: 사례 선택 — exit $RC — $OUT"
for sel in smoke-sel:Z smoke-pass:A; do
  (cd "$CASE" && bash tests/run-smokes.sh -j 4 "$sel" > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  [ "$RC" = 1 ] && grep -q '사례 선택 실패' <<< "$OUT" && ! grep -q '로그: ' <<< "$OUT" && ok "19: $sel → exit 1·실행 안 함" || fail "19: $sel — exit $RC — $OUT"
done
dup_case() { new_case shard-dup-decl; shard_smoke smoke-dd.sh 'A | A' 'touch "$PIDS/started"'; }
dup_case; run_case
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/started" ] && grep -q '같은 사례가 두 번' <<< "$OUT" && ok "19: 같은 사례를 두 묶음에 선언 → exit 125·실행 안 함" || fail "19: 중복 선언 — exit $RC — $OUT"

# ---- 20. 파일 한도는 묶음마다 새로 주지 않는다 — 끝난 묶음이 쓴 실행 시간을 뺀다(-j 1 이라 B 는 A 뒤에 남은 시간만 받는다)
new_case shard-deadline
shard_smoke smoke-dl.sh 'A | B' 'if smoke_case A; then sleep 2; smoke_case_done A; fi
if smoke_case B; then echo $$ > "$PIDS/b.pid"; sleep 600; fi'
(cd "$CASE" && SMOKE_TIMEOUT_SEC=3 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
b_line="$(grep '^  · FAIL tests/smoke-dl.sh@B ' <<< "$OUT")"; b_secs="$(awk '{ sub(/s$/, "", $4); print $4 }' <<< "$b_line")"
[ "$RC" = 124 ] && grep -q '^FAIL tests/smoke-dl.sh [0-9]*s TIMEOUT(3s)$' <<< "$OUT" && [ -n "$b_secs" ] && [ "$b_secs" -le 2 ] \
  && ok "20: 앞 묶음이 쓴 시간만큼 뒤 묶음의 한도가 줄어 TIMEOUT(${b_secs}s), exit 124" || fail "20: 공유 한도 — exit $RC — $OUT"
p="$(cat "$CASE/pids/b.pid" 2>/dev/null)"; [ -z "$p" ] || ! group_alive "$p" && ok "20: 한도를 넘긴 묶음 그룹 잔존 없음" || fail "20: 그룹($p) 잔존"
# 20b. 대기열 시간은 한도에 넣지 않는다 — 기록된 시간으로 순서를 A(1초) → 다른 파일(6초) → B(1초) 로 정한다. 한도 8초에서 B 는 첫 묶음 시작 7초 뒤에 시작하지만
#      이 파일이 돈 시간은 A 의 1초뿐이라 통과해야 한다(첫 묶음 시작부터 재면 B 는 1초 남짓만 받는다). 부하에서도 흔들리지 않게 여유를 둔다
new_case shard-queued
shard_smoke smoke-q.sh 'A | B' 'if smoke_case A; then sleep 1; smoke_case_done A; fi
if smoke_case B; then sleep 1; smoke_case_done B; fi'
smoke smoke-wait.sh 'sleep 6'
mkdir -p "$CASE/.agent-work"; printf 'tests/smoke-q.sh@A\t30\tPASS\ntests/smoke-wait.sh\t20\tPASS\ntests/smoke-q.sh@B\t10\tPASS\n' > "$CASE/.agent-work/smoke-timings.tsv"
(cd "$CASE" && SMOKE_TIMEOUT_SEC=8 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && grep -q '^PASS tests/smoke-q.sh [0-9]*s$' <<< "$OUT" && [ "$(grep -n 'smoke-q.sh@B\|smoke-wait.sh' <<< "$OUT" | head -1 | grep -c 'smoke-wait')" = 1 ] \
  && ok "20: 다른 파일 뒤에서 기다린 묶음이 대기 시간 때문에 한도를 잃지 않음" || fail "20: 대기열 시간 — exit $RC — $OUT"
# 20c. 동시에 돈 묶음은 한도를 겹쳐 쓰지 않는다 — -j 2 로 A·B 가 함께 6초씩 돌면 이 파일이 쓴 시간은 6초(합 12초가 아님)라, 그 뒤 시작한 C(8초)는
#      한도 20초의 나머지 14초 안에 끝난다(실행 시간 합으로 재면 8초 남짓만 받아 한도를 넘는다). 부하에서도 흔들리지 않게 여유를 둔다
new_case shard-parallel
shard_smoke smoke-par.sh 'A | B | C' 'if smoke_case A; then sleep 6; smoke_case_done A; fi
if smoke_case B; then sleep 6; smoke_case_done B; fi
if smoke_case C; then sleep 8; smoke_case_done C; fi'
mkdir -p "$CASE/.agent-work"; printf 'tests/smoke-par.sh@A\t30\tPASS\ntests/smoke-par.sh@B\t20\tPASS\ntests/smoke-par.sh@C\t10\tPASS\n' > "$CASE/.agent-work/smoke-timings.tsv"
(cd "$CASE" && SMOKE_TIMEOUT_SEC=20 bash tests/run-smokes.sh -j 2 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && grep -q '^PASS tests/smoke-par.sh [0-9]*s$' <<< "$OUT" \
  && ok "20: 동시에 돈 묶음의 시간은 한 번만 센다(구간 합집합)" || fail "20: 동시 묶음 한도 — exit $RC — $OUT"

# ---- 23. 묶음 결과를 파일 집계에 넣지 못하면(집계 잠금 실패) 작업 줄이 다 있어도 그 파일은 MISSING·exit 125 — 성공으로 세지 않는다
new_case shard-lock
shard_smoke smoke-lk.sh 'A | B' 'logs="$(dirname "$(dirname "$SMOKE_CASE_LOG")")"; mkdir -p "$logs/shards/smoke-lk.sh.lock"
if smoke_case A; then smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
run_case SMOKE_LOCK_WAIT_TICKS=3
[ "$RC" = 125 ] && grep -q '^MISSING tests/smoke-lk.sh$' <<< "$OUT" && grep -q '^  · PASS tests/smoke-lk.sh@A ' <<< "$OUT" && grep -q 'MISSING 1$' <<< "$OUT" \
  && ok "23: 묶음은 통과했어도 파일 집계 줄이 없으면 MISSING·exit 125" || fail "23: 집계 누락 — exit $RC — $OUT"

# 24와 33은 A를 먼저 시작한 뒤 다른 파일이 끝나야 B가 시작되는 조건이 필요하다.
# 모의 기록의 합은 두 파일 한도보다 작게 둔다. 실행 시간과 한도 판정은 실제 구간으로 한다.
interleave_shards() { # split-file other-file
  mkdir -p "$CASE/.agent-work"
  printf '%s\t%s\tPASS\n' "tests/$1@A" 3 "tests/$2" 2 "tests/$1@B" 1 > "$CASE/.agent-work/smoke-timings.tsv"
}

# ---- 24. 구간 잠금 경합 — 순서를 A → 다른 파일(2초) → B 로 정하고(-j 2), A 는 구간 잠금을 6초 쥐었다가 푼 뒤 3초 더 돈다.
#      B 는 잠금을 기다린 뒤 잠금 안에서 잰 시각으로 한도를 받아야 한다 — 기다리는 동안 A 가 쓴 6초를 뺀다.
#      A 가 잠금을 풀고도 도는 중이어야 B 가 A 의 구간을 읽는 시각까지로 세므로 잠금 밖 시각(A 의 2초만 빼 18 안팎)과 갈린다
new_case shard-contend
shard_smoke smoke-ct.sh 'A | B' 'iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-ct.sh.iv"
if smoke_case A; then mkdir "$iv.lock" || exit 1; sleep 6; rmdir "$iv.lock"; sleep 3; smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
smoke smoke-q2.sh 'sleep 2'
interleave_shards smoke-ct.sh smoke-q2.sh
(cd "$CASE" && SMOKE_TIMEOUT_SEC=20 bash tests/run-smokes.sh -j 2 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
b_limit="$(jq -r '.jobs[] | select(.id == "tests/smoke-ct.sh@B") | .limit_sec' "$(logs_of)/run.json" 2>/dev/null)"
[ "$RC" = 0 ] && awk -v l="$b_limit" 'BEGIN { exit !(l ~ /^[0-9]+(\.[0-9]+)?$/ && l + 0 <= 16) }' \
  && ok "24: 잠금을 기다린 묶음은 그동안 쓴 시간을 뺀 한도(${b_limit}s ≤ 16)를 받음" || fail "24: 경합 한도 '$b_limit' — exit $RC — $OUT"

# ---- 25. 구간 잠금을 얻지 못한 묶음은 잠금 없이 한도를 계산하지 않는다 — 실행하지 않고 INCONCLUSIVE·exit 125(-j 1, 먼저 돈 묶음이 잠금을 남긴다)
new_case shard-ivlock
shard_smoke smoke-il.sh 'A | B' 'mkdir "$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-il.sh.iv.lock"
for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c"; smoke_case_done $c; fi; done'
(cd "$CASE" && SMOKE_LOCK_WAIT_TICKS=3 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 125 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 1 ] \
  && [ "$(grep -c '^  · FAIL tests/smoke-il.sh@[AB] [0-9]*s INCONCLUSIVE(묶음 구간 잠금 실패)$' <<< "$OUT")" = 1 ] \
  && grep -q '^FAIL tests/smoke-il.sh [0-9]*s INCONCLUSIVE(묶음 구간 잠금 실패)$' <<< "$OUT" \
  && ok "25: 구간 잠금 실패 → 그 묶음은 실행하지 않고 INCONCLUSIVE, 파일 결과도 INCONCLUSIVE·exit 125" || fail "25: 잠금 실패 — exit $RC — $OUT"

# ---- 26. 구간 기록 실패(두 묶음의 임시 기록 자리에 디렉터리) — 다음 묶음은 시작을 적지 못해 실행하지 않고, 끝을 적지 못한 앞 묶음도 INCONCLUSIVE·exit 125
new_case shard-ivrec
shard_smoke smoke-ir.sh 'A | B' 'iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-ir.sh.iv"; mkdir -p "$iv/.smoke-ir.sh@A.tmp" "$iv/.smoke-ir.sh@B.tmp"
for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c"; smoke_case_done $c; fi; done'
(cd "$CASE" && bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 125 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 1 ] \
  && [ "$(grep -c '^  · FAIL tests/smoke-ir.sh@[AB] [0-9]*s INCONCLUSIVE(묶음 구간 끝 기록 실패)$' <<< "$OUT")" = 1 ] \
  && [ "$(grep -c '^  · FAIL tests/smoke-ir.sh@[AB] [0-9]*s INCONCLUSIVE(묶음 구간 기록 실패)$' <<< "$OUT")" = 1 ] \
  && ok "26: 구간 기록 실패 → 다음 묶음 미실행·끝 기록 실패 묶음 모두 INCONCLUSIVE·exit 125" || fail "26: 기록 실패 — exit $RC — $OUT"

# ---- 27. 판정 우선순위 — 묶음마다 자기 끝 기록을 깨뜨린 채(끝 기록 실패 = INCONCLUSIVE 사유) exit 0·1·124·125·한도 초과로 끝난다.
#      TIMEOUT(감시자·exit 124) > INCONCLUSIVE > 일반 실패: exit 124 묶음과 한도 초과 묶음은 TIMEOUT, 나머지는 INCONCLUSIVE, 실행 결과 124.
#      시간 초과가 없으면 끝 기록 실패(exit 0·1)는 일반 실패 파일보다 앞서 125
BREAK_END='iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/$(basename "$0").iv"; mkdir "$iv/.$(basename "$SMOKE_CASE_LOG").tmp" || exit 3
for c in $SMOKE_CASES; do smoke_case_done "$c"; done'
new_case shard-combo
shard_smoke smoke-cb.sh 'K0 | K1 | K124 | K125 | KT' "$BREAK_END"'
case "$SMOKE_CASES" in K0) exit 0;; K1) exit 1;; K124) exit 124;; K125) exit 125;; KT) echo $$ > "$PIDS/kt.pid"; sleep 600;; esac'
(cd "$CASE" && SMOKE_TIMEOUT_SEC=4 bash tests/run-smokes.sh -j 5 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
c27=""
for k in K0 K1 K125; do grep -q "^  · FAIL tests/smoke-cb.sh@$k [0-9]*s INCONCLUSIVE(묶음 구간 끝 기록 실패)$" <<< "$OUT" || c27="$c27 $k"; done
grep -q '^  · FAIL tests/smoke-cb.sh@K124 [0-9]*s TIMEOUT(exit 124)$' <<< "$OUT" || c27="$c27 K124"
grep -q '^  · FAIL tests/smoke-cb.sh@KT [0-9]*s TIMEOUT(4s)$' <<< "$OUT" || c27="$c27 KT"
grep -q '^FAIL tests/smoke-cb.sh [0-9]*s TIMEOUT(' <<< "$OUT" || c27="$c27 파일줄"
[ "$RC" = 124 ] && [ -z "$c27" ] && ok "27: 끝 기록 실패와 겹쳐도 exit 124·한도 초과는 TIMEOUT, 나머지는 INCONCLUSIVE, 실행 결과 124" || fail "27: 우선순위(틀린 줄:$c27) — exit $RC — $OUT"
p="$(cat "$CASE/pids/kt.pid" 2>/dev/null)"; [ -z "$p" ] || ! group_alive "$p" || fail "27: 한도를 넘긴 묶음 그룹($p) 잔존"
new_case shard-combo2
shard_smoke smoke-cb.sh 'K0 | K1' "$BREAK_END"'
case "$SMOKE_CASES" in K0) exit 0;; K1) exit 1;; esac'
smoke smoke-fail.sh "$FAIL_BODY"
(cd "$CASE" && bash tests/run-smokes.sh -j 3 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 125 ] && [ "$(grep -c '^  · FAIL tests/smoke-cb.sh@K[01] [0-9]*s INCONCLUSIVE(묶음 구간 끝 기록 실패)$' <<< "$OUT")" = 2 ] && grep -q '^FAIL tests/smoke-fail.sh [0-9]*s$' <<< "$OUT" \
  && ok "27: 시간 초과가 없으면 끝 기록 실패(exit 0·1)는 INCONCLUSIVE 로 일반 실패보다 앞서 125" || fail "27: INCONCLUSIVE > 일반 실패 — exit $RC — $OUT"

# ---- 28. 한도 계산의 읽기·해석 실패는 실패 쪽으로 닫힌다 — 리뷰 재현과 같은 모양(한도 3초, 묶음 A·B 각 2초, -j 1)에서 먼저 돈 묶음이 구간 기록을 깨뜨리면
#      뒤 묶음은 읽지 못한 구간을 0 으로 세어 한도를 다시 받는 대신 실행하지 않고 INCONCLUSIVE·exit 125(통과 0 도, 남은 1초로 인한 124 도 아님)
#      읽기: 디렉터리 항목·읽기 권한 없는 파일(root 가 아닐 때)·끊긴 심볼릭 링크·구간 디렉터리 없음·목록을 못 읽는 디렉터리(0300 — 쓰기는 되는데 목록은 안 됨, 0600)
#      0600 은 GNU ls 처럼 검색 권한 없이도 이름 목록을 내는 ls(세 번째 칸 readdir-ls)로도 같은 진단이어야 한다 — 플랫폼마다 진단이 갈리지 않게
#      쓰기: 쓰기 권한 없는 디렉터리(0500) → 뒤 묶음은 시작 기록 실패
#      해석: 숫자가 아닌 값·시작 > 끝·지금보다 뒤의 시작·필드 셋·빈 기록·공백만·두 줄 / 이름 목록에 없는 기록(형식은 맞음)
r28_cases=(
  'chmod 300 "$iv"|묶음 구간 읽기 실패(목록)'
  'chmod 600 "$iv"|묶음 구간 읽기 실패(목록)'
  'chmod 600 "$iv"|묶음 구간 읽기 실패(목록)|readdir-ls'
  'chmod 500 "$iv"|묶음 구간 기록 실패'
  ': > "$iv/zz-bad"|묶음 구간 해석 실패'
  'echo " " > "$iv/zz-bad"|묶음 구간 해석 실패'
  'printf "1.000\n2.000\n" > "$iv/zz-bad"|묶음 구간 해석 실패'
  'echo "1.000 1.500" > "$iv/zz-extra"|묶음 구간 기록 목록 불일치'
  'mkdir "$iv/zz-dir"|묶음 구간 읽기 실패(zz-dir)'
  'printf "1.000\n" > "$iv/zz-perm"; chmod 000 "$iv/zz-perm"|묶음 구간 읽기 실패(zz-perm)'
  'ln -s "$iv/no-such" "$iv/zz-link"|묶음 구간 읽기 실패(zz-link)'
  'mv "$iv" "$iv.gone"|묶음 구간 읽기 실패(구간 디렉터리 없음)'
  'echo abc > "$iv/zz-bad"|묶음 구간 해석 실패'
  'echo "5.000 3.000" > "$iv/zz-bad"|묶음 구간 해석 실패'
  'perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e "printf q(%.3f), clock_gettime(CLOCK_MONOTONIC) + 100" > "$iv/zz-bad"|묶음 구간 해석 실패'
  'echo "1.000 2.000 3.000" > "$iv/zz-bad"|묶음 구간 해석 실패'
)
r28=""; i=0
for c in "${r28_cases[@]}"; do
  i=$((i + 1)); inject="${c%%|*}"; want="${c#*|}"; lsmode=""
  case "$want" in *'|readdir-ls') lsmode=1; want="${want%|readdir-ls}";; esac
  case "$inject" in *chmod*) [ "$(id -u)" != 0 ] || { ok "28.$i: root 라 읽기 권한 실패를 만들 수 없어 건너뜀"; continue; };; esac
  new_case "shard-ivread-$i"
  mkdir -p "$CASE/fakebin"
  if [ -n "$lsmode" ]; then
    cat > "$CASE/fakebin/ls" <<'LS'
#!/bin/sh
exec perl -e 'opendir(my $d, $ARGV[-1]) or exit 2; print "$_\n" for sort grep { !/^\./ } readdir $d' "$@"
LS
    chmod +x "$CASE/fakebin/ls"
  fi
  shard_smoke smoke-rf.sh 'A | B' 'iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-rf.sh.iv"
if [ ! -e "$PIDS/injected" ]; then : > "$PIDS/injected"; '"$inject"'; fi
for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c"; sleep 2; smoke_case_done $c; fi; done'
  (cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_TIMEOUT_SEC=3 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  chmod 700 "$(logs_of)/shards/smoke-rf.sh.iv" 2>/dev/null
  if [ "$RC" = 125 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 1 ] \
     && [ "$(grep '^  · FAIL tests/smoke-rf.sh@' <<< "$OUT" | grep -cF "s INCONCLUSIVE($want)")" = 1 ]; then :; else r28="$r28 [$i: $want — exit $RC — $(grep 'smoke-rf.sh' <<< "$OUT" | tr '\n' ' ')]"; fi
done
[ -z "$r28" ] && ok "28: 구간 읽기·해석 실패 주입 ${#r28_cases[@]}종 → 뒤 묶음 미실행·INCONCLUSIVE·exit 125" || fail "28:$r28"

# ---- 29. 단조 시계 실패 — 먼저 돈 묶음이 시계를 끊으면 그 묶음은 끝 시각을 못 재 INCONCLUSIVE, 뒤 묶음은 시작 시각을 못 재 실행하지 않고 INCONCLUSIVE·exit 125.
#      시계의 결과는 종료 코드·출력 형식·시간 순서를 함께 본다: 출력 없는 실패·형식 맞는 출력 + exit 7·exit 0 + 숫자 아님은 시계 실패,
#      역행(끝 < 시작)은 끝 시계 실패이고 끝을 적지 않으니 뒤 묶음은 지금보다 뒤의 시작 기록을 보고 해석 실패
r29_modes=(
  'exit 1|묶음 구간 시계 실패'
  '"$REAL_PERL" "$@"; exit 7|묶음 구간 시계 실패'
  'printf abc; exit 0|묶음 구간 시계 실패'
  'printf 1.000; exit 0|묶음 구간 해석 실패'
)
r29=""; i=0
for c in "${r29_modes[@]}"; do
  i=$((i + 1)); off="${c%%|*}"; want="${c#*|}"
  new_case "shard-clock-$i"
  mkdir -p "$CASE/fakebin"
  printf '#!/bin/sh\nREAL_PERL=%q\nif [ -e %q ]; then %s; fi\nexec "$REAL_PERL" "$@"\n' "$(command -v perl)" "$CASE/pids/clock-off" "$off" > "$CASE/fakebin/perl"; chmod +x "$CASE/fakebin/perl"
  shard_smoke smoke-ck.sh 'A | B' 'for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c" "$PIDS/clock-off"; smoke_case_done $c; fi; done'
  (cd "$CASE" && PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  if [ "$RC" = 125 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 1 ] \
     && [ "$(grep -c '^  · FAIL tests/smoke-ck.sh@[AB] [0-9]*s INCONCLUSIVE(묶음 구간 끝 시계 실패)$' <<< "$OUT")" = 1 ] \
     && [ "$(grep -c "^  · FAIL tests/smoke-ck.sh@[AB] [0-9]*s INCONCLUSIVE($want)\$" <<< "$OUT")" = 1 ]; then :; else r29="$r29 [$i: $off — exit $RC — $(grep 'smoke-ck.sh' <<< "$OUT" | tr '\n' ' ')]"; fi
done
[ -z "$r29" ] && ok "29: 시계 실패 ${#r29_modes[@]}종 → 끝 시각을 못 잰 묶음·시작 시각을 못 잰 묶음(미실행) 모두 INCONCLUSIVE·exit 125" || fail "29:$r29"
# 나누지 않은 파일도 마감 시각을 쓰므로 같다 — 먼저 돈 파일은 끝 시계 실패, 뒤 파일(-j 1, 기록된 시간으로 순서를 정함)은 시작 시각을 못 재 실행하지 않음
new_case file-clock
mkdir -p "$CASE/fakebin" "$CASE/.agent-work"
printf '#!/bin/sh\nREAL_PERL=%q\nif [ -e %q ]; then exit 1; fi\nexec "$REAL_PERL" "$@"\n' "$(command -v perl)" "$CASE/pids/clock-off" > "$CASE/fakebin/perl"; chmod +x "$CASE/fakebin/perl"
smoke smoke-ka.sh 'touch "$PIDS/clock-off"'; smoke smoke-kb.sh 'touch "$PIDS/ran-b"'
printf 'tests/smoke-ka.sh\t30\tPASS\ntests/smoke-kb.sh\t10\tPASS\n' > "$CASE/.agent-work/smoke-timings.tsv"
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/ran-b" ] && grep -q '^FAIL tests/smoke-ka.sh [0-9]*s INCONCLUSIVE(끝 시계 실패)$' <<< "$OUT" \
  && grep -q '^FAIL tests/smoke-kb.sh [0-9]*s INCONCLUSIVE(시계 실패)$' <<< "$OUT" \
  && ok "29: 나누지 않은 파일도 끝 시계 실패·시작 시계 실패(미실행) → INCONCLUSIVE·exit 125" || fail "29: 파일 시계 실패 — exit $RC — $OUT"

# ---- 30. 끝난 묶음의 구간 기록이 뒤에 깨지는 경우 — A | B | C, -j 1, 한도 20초. 두 번째로 시작한 묶음이 첫 묶음의 끝난 기록을 비우거나·옮기거나·한 줄 덧붙이면
#      세 번째 묶음은 그 구간을 0 으로 세어 한도를 다시 받는 대신 실행하지 않고 INCONCLUSIVE·exit 125(실행 순서와 무관하게 '첫 묶음'을 기록으로 정한다)
r30_cases=(
  ': > "$r"|묶음 구간 해석 실패'
  'mv "$r" "$PIDS/moved"|묶음 구간 기록 목록 불일치'
  'echo 1.000 >> "$r"|묶음 구간 해석 실패'
)
r30=""; i=0
for c in "${r30_cases[@]}"; do
  i=$((i + 1)); inject="${c%%|*}"; want="${c#*|}"
  new_case "shard-ivlater-$i"
  shard_smoke smoke-fc.sh 'A | B | C' 'iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-fc.sh.iv"
for c in A B C; do if smoke_case $c; then
  first="$(head -1 "$PIDS/order" 2>/dev/null)"; echo $c >> "$PIDS/order"; touch "$PIDS/ran-$c"
  if [ -n "$first" ] && [ ! -e "$PIDS/injected" ]; then : > "$PIDS/injected"; r="$iv/smoke-fc.sh@$first"; '"$inject"'; fi
  smoke_case_done $c; fi; done'
  (cd "$CASE" && SMOKE_TIMEOUT_SEC=20 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  if [ "$RC" = 125 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 2 ] \
     && [ "$(grep -c '^  · PASS tests/smoke-fc.sh@' <<< "$OUT")" = 2 ] \
     && [ "$(grep -c "^  · FAIL tests/smoke-fc.sh@[ABC] [0-9]*s INCONCLUSIVE($want)\$" <<< "$OUT")" = 1 ]; then :; else r30="$r30 [$i: $want — exit $RC — $(grep 'smoke-fc.sh' <<< "$OUT" | tr '\n' ' ')]"; fi
done
[ -z "$r30" ] && ok "30: 끝난 기록 비움·사라짐·두 줄 ${#r30_cases[@]}종 → 세 번째 묶음 미실행·INCONCLUSIVE·exit 125" || fail "30:$r30"

# ---- 31. 0 으로 시작하는 한도는 10진수다 — 08 은 8진수 오류(잠금 잔존·125)가, 010 은 8초가 되면 안 된다. 묶음 A·B 는 곧바로 끝나므로
#      첫 묶음은 전체 한도를, 뒤 묶음은 앞 묶음이 쓴 1초 미만을 뺀 소수 한도를 받는다
r31=""
for v in 08:8 010:10 0008:8; do
  new_case "timeout-dec-${v%%:*}"
  shard_smoke smoke-oc.sh 'A | B' 'for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c"; smoke_case_done $c; fi; done'
  (cd "$CASE" && SMOKE_TIMEOUT_SEC="${v%%:*}" bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  L="$(logs_of)"
  if [ "$RC" = 0 ] && jq -e --argjson n "${v#*:}" '[.jobs[].limit_sec] | length == 2 and max == $n and min > $n - 1' "$L/run.json" > /dev/null 2>&1 \
     && [ "$(jq '.timeout_sec' "$L/plan.json" 2>/dev/null)" = "${v#*:}" ] && grep -q "한도 ${v#*:}s" <<< "$OUT" \
     && [ -z "$(find "$L/shards" -name '*.lock' 2>/dev/null)" ]; then :; else r31="$r31 [${v%%:*}: exit $RC — $(grep 'smoke-oc.sh\|한도' <<< "$OUT" | tr '\n' ' ')]"; fi
done
[ -z "$r31" ] && ok "31: SMOKE_TIMEOUT_SEC 08·010·0008 → 한도 8·10·8(계획·묶음), exit 0, 구간 잠금 잔존 없음" || fail "31:$r31"

# ---- 32. 남은 한도는 소수점까지 세고 단조 시계 마감 시각으로 건다
#      a: 리뷰 재현 — 한도 3초, -j 1. A 가 1.25초 남짓 쓰면 B 의 남은 한도는 1.75초 미만(반올림하면 2초). B 가 1.88초 돌면 구간 합집합이 3초를 넘으니
#         통과가 아니라 B·파일 모두 TIMEOUT·exit 124 이고, run.json 의 B 한도는 1.75 이하의 소수다
new_case shard-fraction
shard_smoke smoke-fr.sh 'A | B' 'if smoke_case A; then sleep 1.25; smoke_case_done A; fi
if smoke_case B; then sleep 1.88; smoke_case_done B; fi'
(cd "$CASE" && SMOKE_TIMEOUT_SEC=3 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
b_limit="$(jq -r '.jobs[] | select(.id == "tests/smoke-fr.sh@B") | .limit_sec' "$(logs_of)/run.json" 2>/dev/null)"
[ "$RC" = 124 ] && grep -q '^  · FAIL tests/smoke-fr.sh@B [0-9]*s TIMEOUT(3s)$' <<< "$OUT" && grep -q '^FAIL tests/smoke-fr.sh [0-9]*s TIMEOUT(3s)$' <<< "$OUT" \
  && awk -v l="$b_limit" 'BEGIN { exit !(l ~ /^[0-9]+\.[0-9]+$/ && l + 0 > 0 && l + 0 <= 1.75) }' \
  && ok "32a: 쓴 시간을 반올림하지 않음 — B 의 남은 한도 ${b_limit}s, 넘긴 B 는 TIMEOUT·exit 124" || fail "32a: 소수 한도 '$b_limit' — exit $RC — $OUT"
#      b: 끝 시각 판정 — 스모크는 1초 뒤(감시자가 마감까지 남은 시간을 잰 뒤) 시계를 100초 앞으로 옮기고 스스로 끝난다. 감시자가 깨기 전에 끝났어도
#         끝 시각이 마감을 넘었으니 TIMEOUT·exit 124. 나누지 않은 파일과 묶음 A 가 같고, 묶음 B 는 쓴 시간이 한도를 넘어 시작하지 않고 TIMEOUT
new_case clock-jump-file; jump_perl
smoke smoke-cj.sh 'sleep 1; touch "$PIDS/jump"'
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_TIMEOUT_SEC=5 bash tests/run-smokes.sh > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 124 ] && grep -q '^FAIL tests/smoke-cj.sh [0-9]*s TIMEOUT(5s)$' <<< "$OUT" && grep -q 'TIMEOUT 1 /' <<< "$OUT" \
  && ok "32b: 스스로 끝났어도 끝 시각이 마감을 넘은 스모크 → TIMEOUT·exit 124" || fail "32b: 끝 시각 판정(파일) — exit $RC — $OUT"
new_case clock-jump-shard; jump_perl
shard_smoke smoke-cs.sh 'A | B' 'for c in A B; do if smoke_case $c; then touch "$PIDS/ran-$c"; sleep 1; touch "$PIDS/jump"; smoke_case_done $c; fi; done'
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_TIMEOUT_SEC=5 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 124 ] && [ "$(find "$CASE/pids" -name 'ran-*' | grep -c .)" = 1 ] \
  && [ "$(grep -c '^  · FAIL tests/smoke-cs.sh@[AB] [0-9]*s TIMEOUT(5s)$' <<< "$OUT")" = 2 ] && grep -q '^FAIL tests/smoke-cs.sh [0-9]*s TIMEOUT(5s)$' <<< "$OUT" \
  && ok "32b: 묶음도 끝 시각이 마감을 넘으면 TIMEOUT, 뒤 묶음은 시작하지 않고 TIMEOUT·exit 124" || fail "32b: 끝 시각 판정(묶음) — exit $RC — $OUT"

# ---- 33. 종료 경합 — 묶음 B 가 잠금 안에서 시작 시각을 잰 뒤 구간 목록(ls)이 4초 늦어지고, 그사이 A 가 끝을 적는다(A 의 끝 > B 의 시작).
#      B 는 A 의 구간을 자기 시작 시각에서 잘라 세야 한다: 한도 8초, B 의 남은 한도 = 8 − (B 시작 − A 시작), 구간 합집합이 한도 안이니 exit 0.
#      순서는 A → 다른 파일 → B(-j 2): 다른 파일은 A 의 스모크가 뜬 표식(slow)을 기다렸다 끝나므로 B 는 A 가 시작을 적은 뒤에 뜬다
new_case shard-endrace; mkdir -p "$CASE/fakebin"
printf '#!/bin/sh\nif [ -e %q ]; then case "$*" in *smoke-er.sh.iv) %q 4;; esac; fi\nexec /bin/ls "$@"\n' "$CASE/pids/slow" "$REAL_SLEEP" > "$CASE/fakebin/ls"; chmod +x "$CASE/fakebin/ls"
shard_smoke smoke-er.sh 'A | B' 'if smoke_case A; then touch "$PIDS/slow"; sleep 3; smoke_case_done A; fi
if smoke_case B; then sleep 2.2; smoke_case_done B; fi'
smoke smoke-ex.sh 'n=0; while [ ! -e "$PIDS/slow" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done'
interleave_shards smoke-er.sh smoke-ex.sh
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_TIMEOUT_SEC=8 bash tests/run-smokes.sh -j 2 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
c33="$(jq -r '[.jobs[] | select(.id == "tests/smoke-er.sh@A")][0] as $a | [.jobs[] | select(.id == "tests/smoke-er.sh@B")][0] as $b
  | "\($a.end > $b.start) \((($b.limit_sec - (8 - ($b.start - $a.start))) | fabs) < 0.002) B 한도 \($b.limit_sec)s"' "$(logs_of)/run.json" 2>&1)"
[ "$RC" = 0 ] && [[ "$c33" == "true true "* ]] && ok "33: 시작 시각 뒤에 끝을 적은 묶음은 그 시각에서 잘라 셈(${c33#true true }), 통과" || fail "33: 종료 경합 — $c33 — exit $RC — $OUT"

# ---- 34. 감시 실패 — 감시자의 sleep 이 실패하면 마감까지 잤는지 모르니 그룹을 끝내고 INCONCLUSIVE(감시 실패)·exit 125(스모크의 종료 코드와 무관)
#      a: 마감 sleep 만 실패(0.1 은 진짜) — TERM 에 exit 0 하는 스모크도 통과가 아니고, 한도 1초에 4초 끝까지 돌지 않음
fake_sleep() { # 진짜로 잘 인자(없으면 전부 실패)
  mkdir -p "$CASE/fakebin"
  printf '#!/bin/sh\n[ -n %q ] && [ "$1" = %q ] && exec %q "$@"\nexit 1\n' "$1" "$1" "$REAL_SLEEP" > "$CASE/fakebin/sleep"; chmod +x "$CASE/fakebin/sleep"
}
new_case watch-fail; fake_sleep 0.1
smoke smoke-wf.sh "trap 'exit 0' TERM; echo \$\$ > \"\$PIDS/wf.pid\"; $REAL_SLEEP 4 & wait \$!; touch \"\$PIDS/finished\""
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_PROGRESS_SEC=0 SMOKE_TIMEOUT_SEC=1 bash tests/run-smokes.sh > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
p="$(cat "$CASE/pids/wf.pid" 2>/dev/null)"
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/finished" ] && grep -q '^FAIL tests/smoke-wf.sh [0-9]*s INCONCLUSIVE(감시 실패)$' <<< "$OUT" && { [ -z "$p" ] || ! group_alive "$p"; } \
  && ok "34a: 마감 sleep 실패 → 그룹 정리·INCONCLUSIVE(감시 실패)·exit 125(TERM 에 exit 0 한 스모크도)" || fail "34a: 감시 실패 — exit $RC — $OUT"
#      b: sleep 이 모두 실패(유예 대기 포함) — TERM 을 무시하는 스모크·자식도 유예를 건너뛰고 KILL 로 정리, 6초 끝까지 돌지 않음
new_case watch-kill; fake_sleep ""
smoke smoke-wk.sh "trap '' TERM
( trap '' TERM; exec $REAL_SLEEP 6 ) & echo \$! > \"\$PIDS/child.pid\"
echo \$\$ > \"\$PIDS/wk.pid\"; $REAL_SLEEP 6; touch \"\$PIDS/finished\""
s34="$(date +%s)"
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_PROGRESS_SEC=0 SMOKE_TIMEOUT_SEC=2 bash tests/run-smokes.sh > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
el=$(( $(date +%s) - s34 )); p="$(cat "$CASE/pids/wk.pid" 2>/dev/null)"; c="$(cat "$CASE/pids/child.pid" 2>/dev/null)"
[ "$RC" = 125 ] && [ "$el" -lt 5 ] && [ ! -e "$CASE/pids/finished" ] && grep -q '^FAIL tests/smoke-wk.sh [0-9]*s INCONCLUSIVE(감시 실패)$' <<< "$OUT" \
  && { [ -z "$p" ] || ! group_alive "$p"; } && { [ -z "$c" ] || ! alive "$c"; } \
  && ok "34b: 유예 sleep 도 실패 → KILL 로 정리(${el}s), TERM 무시 자식 잔존 없음" || fail "34b: 감시 실패 정리 — ${el}s — exit $RC — $OUT"
#      c: 묶음 — 두 묶음 모두 INCONCLUSIVE(감시 실패), 끝 기록은 남아 뒤 묶음은 앞 묶음이 쓴 시간을 뺀 한도를 받음
new_case watch-shard; fake_sleep 0.1
shard_smoke smoke-ws.sh 'A | B' "trap 'exit 0' TERM
for c in A B; do if smoke_case \$c; then $REAL_SLEEP 3 & wait \$!; smoke_case_done \$c; fi; done"
(cd "$CASE" && PATH="$CASE/fakebin:$PATH" SMOKE_PROGRESS_SEC=0 SMOKE_TIMEOUT_SEC=20 bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
lim="$(jq -r '[.jobs[].limit_sec] | sort | "\(.[0]) \(.[1])"' "$(logs_of)/run.json" 2>/dev/null)"
[ "$RC" = 125 ] && [ "$(grep -c '^  · FAIL tests/smoke-ws.sh@[AB] [0-9]*s INCONCLUSIVE(감시 실패)$' <<< "$OUT")" = 2 ] && grep -q '^FAIL tests/smoke-ws.sh [0-9]*s INCONCLUSIVE(감시 실패)$' <<< "$OUT" \
  && awk -v l="$lim" 'BEGIN { split(l, a, " "); exit !(a[1] < 20 && a[2] == 20) }' \
  && ok "34c: 묶음 감시 실패 → 두 묶음·파일 INCONCLUSIVE(감시 실패), 끝 기록이 남아 뒤 묶음 한도 ${lim% *}s" || fail "34c: 묶음 감시 실패 — 한도 '$lim' — exit $RC — $OUT"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-run-smokes-shards: 모두 통과"
