#!/usr/bin/env bash
# =============================================================
# 스모크: 스모크 병렬 실행기(tests/run-smokes.sh)의 스모크별 한도·그룹 정리·누락 대조·종료 코드·런타임 빌드·환경과 홈 격리 — 모델 호출 없음
# 파일 경로: tests/smoke-run-smokes.sh
# 사용법: bash tests/smoke-run-smokes.sh   (어디서든 실행 가능)
#
# 공용 준비(사례 디렉터리·가짜 스모크·실행 도우미): tests/run-smokes-fixture.sh
#   1. SMOKE_TIMEOUT_SEC=2 + 통과·실패·멈춤·TERM 무시 자식을 남기는 멈춤 → TIMEOUT 줄 2개, 통과·실패 줄 그대로, exit 124, 멈춘 그룹·자식 잔존 없음
#   2. 통과·실패만 → exit 1
#   3. 전부 통과 → exit 0
#   4. 자기 run_one 셸을 죽이고 자식을 남긴 채 계속 도는 스모크 → MISSING, exit 125, 끝난 뒤 그룹·자식·감시자 잔존 없음
#   5. SMOKE_TIMEOUT_SEC 가 0·00·문자, CLEANUP_GRACE_TICKS 가 0 → exit 125, 어떤 스모크도 시작하지 않음
#   6. 멈춤 + TERM 무시 자식 스모크가 도는 중 실행기 최상위에 TERM → 실행기가 끝나고 그 그룹·자식 잔존 없음
#   7. 백그라운드 자식을 남기고 exit 0 으로 끝나는 스모크 → PASS·exit 0, 그 자식 잔존 없음, 소유 기록 디렉터리가 빔
#   8. 스모크가 뜨는 도중(실행기 시작 직후, 대기 없이)에 TERM 을 보내기를 여러 번 반복 → 매번 실행기가 143 으로 끝나고 스모크 그룹·자식·감시자가 남지 않음
#   9. 스모크 자신의 exit 124 → TIMEOUT(exit 124) 줄·exit 124 / exit 125·신호 종료(137) → INCONCLUSIVE(exit N) 줄·exit 125
#  10. 종료 코드 우선순위 — 실패 + 결과 불명 → 125, 여기에 시간 초과가 더해지면 124
#  11. 한도를 넘긴 스모크가 중첩 실행기를 부르는 중(셸 래퍼·exec) → 바깥 TIMEOUT·exit 124, 안쪽 스모크·TERM 무시 자식 잔존 없음
#  12. 중첩 실행기가 도는 중 바깥 실행기에 TERM(셸 래퍼·exec) → 143, 안쪽 스모크·TERM 무시 자식 잔존 없음
#  13. 서로 다른 실행기 사이 정리 예산 상속 — a: bounded_group_run 이 물려주는 CLEANUP_GRACE_TICKS 값, b: 바깥 run-smokes 한도 초과 → 스모크 안
#      bounded_group_run(유예 10초)의 TERM 무시 테스트 그룹 잔존 없음
#      c: 바로 끝나는 명령 200회 → 감시자 때문에 멈추지 않고 감시자의 sleep 잔존 없음
#  14. Rust 런타임 빌드 단계(가짜 cargo) — cargo fmt·clippy·test·release 빌드를 실행마다 한 번 순서대로, 스테이징한 런타임은 공유하고 실행별 HOME 은 분리,
#      cargo 단계 실패 → exit 1·스모크 미실행
#  15. 호출 쪽 NTFY_*(주제·서버·토큰·curl 경로)·CLAUDE_PID·모델/effort 강제 변수 → 스모크에 전달되지 않음, 다른 변수는 그대로.
#      하네스 설정(고정 목록 — config.sh 줄 모양·유무와 무관)과 CODEX_APP_SERVER_* 도 전달되지 않고, PATH 와 실행별 격리 HOME 유지, 설정 파일이 없어도 오류 출력이 없다.
#      격리 목록은 배포 설정 템플릿(HEAD 의 config.sh — 작업 트리의 사용자 설정이 아니다)과 어긋나지 않는다(템플릿의 모든 설정 이름이 목록에 있다)
#  16. 격리 홈 — 위치를 돌리지 않고 feature-skill update 를 부르면 실패, 기본 위치 쓰기는 감지, 호출자 홈·XDG·Claude 위치의 동시 갱신은 무관,
#      감시하는 위치를 바꾸는 스모크 → 스모크는 통과해도 exit 1 과 그 위치, 바꾸지 않으면 exit 0
#  21. 진행 출력(SMOKE_PROGRESS_SEC) → stderr 에만, 실행 중 작업과 마지막 통과 기록
# 사례 1~13 의 실행기 사본은 바깥 실행의 런타임(FEATURE_SMOKE_RUNTIME_DIR — tests/runtime-fixture.sh)을 물려받아 빌드하지 않는다.
# =============================================================
set -u
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes-fixture.sh"

# ---- 1. 한도 초과
new_case timeout
smoke smoke-pass.sh "$PASS_BODY"; smoke smoke-fail.sh "$FAIL_BODY"
smoke smoke-hang.sh "$HANG_BODY"; smoke smoke-ignore.sh "$IGNORE_BODY"
run_case SMOKE_TIMEOUT_SEC=2
[ "$RC" = 124 ] && ok "1: exit 124" || fail "1: exit $RC (124 기대) — $OUT"
[ "$(grep -c '^FAIL tests/smoke-[a-z]*\.sh [0-9]*s TIMEOUT(2s)$' <<< "$OUT")" = 2 ] && ok "1: TIMEOUT 줄 2개" || fail "1: TIMEOUT 줄 — $OUT"
grep -q '^FAIL tests/smoke-hang.sh [0-9]*s TIMEOUT(2s)$' <<< "$OUT" && grep -q '^FAIL tests/smoke-ignore.sh [0-9]*s TIMEOUT(2s)$' <<< "$OUT" \
  && ok "1: 멈춘 두 스모크가 TIMEOUT" || fail "1: 멈춘 스모크 TIMEOUT 표기 — $OUT"
grep -q '^PASS tests/smoke-pass.sh [0-9]*s$' <<< "$OUT" && grep -q '^FAIL tests/smoke-fail.sh [0-9]*s$' <<< "$OUT" \
  && ok "1: 통과·실패 줄 그대로" || fail "1: 통과·실패 줄 — $OUT"
grep -q 'TIMEOUT 2' <<< "$OUT" && ok "1: 요약에 TIMEOUT 수" || fail "1: 요약 TIMEOUT 수 — $OUT"
grep -q "smoke-hang.sh TIMEOUT(2s) — 로그: .*/smoke-hang.sh.log" <<< "$OUT" && ok "1: TIMEOUT 사례에 로그 경로" || fail "1: TIMEOUT 로그 경로 — $OUT"
for f in hang ignore; do
  p="$(cat "$CASE/pids/$f.pid" 2>/dev/null)"
  [ -n "$p" ] && ! group_alive "$p" && ok "1: $f 그룹 잔존 없음" || fail "1: $f 그룹($p) 잔존"
done
p="$(cat "$CASE/pids/ignore-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! alive "$p" && ok "1: TERM 무시 자식 잔존 없음" || fail "1: TERM 무시 자식($p) 잔존"

# ---- 2. 통과·실패만
new_case fail
smoke smoke-pass.sh "$PASS_BODY"; smoke smoke-fail.sh "$FAIL_BODY"
run_case
[ "$RC" = 1 ] && ok "2: exit 1" || fail "2: exit $RC (1 기대) — $OUT"
grep -q '^FAIL tests/smoke-fail.sh [0-9]*s$' <<< "$OUT" && ok "2: 실패 줄" || fail "2: 실패 줄 — $OUT"

# ---- 2b. 첫 실패 후 대기열만 중단한다. 미실행 묶음을 통과·실패·누락·실행 시간으로 세지 않는다.
new_case failfast
smoke smoke-first.sh "$FAIL_BODY"
shard_smoke smoke-next.sh 'A | B' 'echo ran > "$PIDS/late"; exit 1'
mkdir -p "$CASE/.agent-work"
printf '%s\t%s\tPASS\n' tests/smoke-first.sh 30 tests/smoke-next.sh@A 2 tests/smoke-next.sh@B 1 > "$CASE/.agent-work/smoke-timings.tsv"
bash "$CASE/tests/run-smokes.sh" -j 1 --fail-fast > "$CASE/out.txt" 2>&1; RC=$?
fflogs="$(logs_of)"
[ "$RC" = 1 ] && [ ! -e "$CASE/pids/late" ] && grep -q '^SKIP tests/smoke-next.sh ' "$fflogs/summary.txt" &&
  jq -e '.fail_fast and .exit_code==1 and .missing==[] and (.jobs|length)==1 and (.skipped|length)==2' "$fflogs/run.json" >/dev/null &&
  grep -qF $'smoke-next.sh@A\t2\tPASS' "$CASE/.agent-work/smoke-timings.tsv" &&
  ok "2b: 실패 후 미실행 작업만 SKIP" || fail "2b: 실패 후 대기열 판정 — $(cat "$CASE/out.txt")"
smoke smoke-first.sh "$PASS_BODY"
shard_smoke smoke-next.sh 'A | B' 'for c in A B; do if smoke_case "$c"; then smoke_case_done "$c"; fi; done'
bash "$CASE/tests/run-smokes.sh" -j 1 --fail-fast > "$CASE/out.txt" 2>&1; RC=$?
[ "$RC" = 0 ] && jq -e '.skipped==[] and (.jobs|length)==3 and all(.jobs[]; .result=="PASS")' "$(logs_of)/run.json" >/dev/null &&
  ok "2b: 수정 뒤 모든 작업 실행" || fail "2b: 수정 뒤 전부 검사하지 않음 — $(cat "$CASE/out.txt")"

# ---- 2c. 먼저 실행한 두 작업은 서로의 시작을 확인한다. 나중에 끝난 시간 초과도 일반 실패보다 우선한다.
new_case failfast_parallel
smoke smoke-first.sh 'for i in {1..100}; do [ ! -e "$PIDS/started" ] || exit 1; sleep 0.05; done; exit 125'
smoke smoke-timeout.sh 'touch "$PIDS/started"
for i in {1..100}; do grep -q "^FAIL tests/smoke-first.sh " out.txt && exit 124; sleep 0.05; done; exit 125'
smoke smoke-late.sh 'touch "$PIDS/late"'
mkdir -p "$CASE/.agent-work"
printf '%s\t%s\tPASS\n' tests/smoke-first.sh 30 tests/smoke-timeout.sh 20 tests/smoke-late.sh 1 > "$CASE/.agent-work/smoke-timings.tsv"
bash "$CASE/tests/run-smokes.sh" -j 2 --fail-fast > "$CASE/out.txt" 2>&1; RC=$?
[ "$RC" = 124 ] && [ ! -e "$CASE/pids/late" ] &&
  jq -e '.exit_code==124 and .missing==[] and (.jobs|length)==2 and .skipped==["tests/smoke-late.sh"]' "$(logs_of)/run.json" >/dev/null &&
  ok "2c: 실행 중이던 시간 초과도 보존" || fail "2c: 동시 실패 우선순위 — $(cat "$CASE/out.txt")"

# ---- 3. 전부 통과
new_case pass
smoke smoke-pass.sh "$PASS_BODY"; smoke smoke-pass2.sh "$PASS_BODY"
run_case
[ "$RC" = 0 ] && ok "3: exit 0" || fail "3: exit $RC (0 기대) — $OUT"
grep -q '^통과 2 / 실패 0 / ' <<< "$OUT" && ok "3: 요약 줄" || fail "3: 요약 줄 — $OUT"

# ---- 4. 결과 줄 누락
new_case missing
smoke smoke-pass.sh "$PASS_BODY"
smoke smoke-orphan.sh 'echo $$ > "$PIDS/orphan.pid"
( exec sleep 600 ) & echo $! > "$PIDS/orphan-child.pid"
sleep 1
pgrep -P "$PPID" > "$PIDS/runone-children"
kill -KILL "$PPID"
sleep 600'
run_case SMOKE_TIMEOUT_SEC=60
[ "$RC" = 125 ] && ok "4: exit 125" || fail "4: exit $RC (125 기대) — $OUT"
grep -q '^MISSING tests/smoke-orphan.sh$' <<< "$OUT" && ok "4: MISSING 줄" || fail "4: MISSING 줄 — $OUT"
grep -q 'MISSING 1' <<< "$OUT" && ok "4: 요약에 MISSING 수" || fail "4: 요약 MISSING 수 — $OUT"
p="$(cat "$CASE/pids/orphan.pid" 2>/dev/null)"
[ -n "$p" ] && ! group_alive "$p" && ok "4: 그룹 잔존 없음" || fail "4: 그룹($p) 잔존"
p="$(cat "$CASE/pids/orphan-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! alive "$p" && ok "4: 자식 잔존 없음" || fail "4: 자식($p) 잔존"
# macOS pgrep 은 자기 조상(스모크 자신)을 빼므로 감시자만 남을 수 있다
[ "$(grep -c . "$CASE/pids/runone-children" 2>/dev/null)" -ge 1 ] || fail "4: run_one 자식(감시자) 기록 실패"
while read -r p; do alive "$p" && fail "4: run_one 자식($p, 감시자 포함) 잔존"; done < "$CASE/pids/runone-children"
[ -z "$(ls -A "$(logs_of)/pgids" 2>/dev/null)" ] && ok "4: 소유 기록 비어 있음" || fail "4: 소유 기록 남음"

# ---- 5. 잘못된 한도·유예
for v in 0 00 abc; do
  new_case "bad-$v"
  smoke smoke-touch.sh 'touch "$PIDS/started"'
  run_case SMOKE_TIMEOUT_SEC="$v"
  [ "$RC" = 125 ] && ok "5($v): exit 125" || fail "5($v): exit $RC (125 기대) — $OUT"
  [ ! -e "$CASE/pids/started" ] && ok "5($v): 스모크 미실행" || fail "5($v): 스모크가 실행됨"
  grep -q 'SMOKE_TIMEOUT_SEC' <<< "$OUT" && ok "5($v): 원인 출력" || fail "5($v): 원인 없음 — $OUT"
done
new_case bad-grace
smoke smoke-touch.sh 'touch "$PIDS/started"'
run_case CLEANUP_GRACE_TICKS=0
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/started" ] && grep -q 'CLEANUP_GRACE_TICKS' <<< "$OUT" && ok "5(grace 0): exit 125·스모크 미실행·원인 출력" || fail "5(grace 0): exit $RC — $OUT"

# ---- 6. 실행기 최상위에 TERM
new_case signal
smoke smoke-ignore.sh "$IGNORE_BODY"
SMOKE_TIMEOUT_SEC=60 bash "$CASE/tests/run-smokes.sh" > "$CASE/out.txt" 2>&1 &
runner=$!
wait_file "$CASE/pids/ignore.pid" && wait_file "$CASE/pids/ignore-child.pid" || fail "6: 스모크가 시작되지 않음"
sleep 0.5
kill -TERM "$runner"
wait "$runner"; RC=$?
[ "$RC" = 143 ] && ok "6: 신호 종료 코드 143" || fail "6: exit $RC (143 기대) — $(cat "$CASE/out.txt")"
p="$(cat "$CASE/pids/ignore.pid" 2>/dev/null)"
[ -n "$p" ] && ! group_alive "$p" && ok "6: 그룹 잔존 없음" || fail "6: 그룹($p) 잔존"
p="$(cat "$CASE/pids/ignore-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! alive "$p" && ok "6: TERM 무시 자식 잔존 없음" || fail "6: 자식($p) 잔존"

# ---- 7. 자식을 남긴 정상 완료
new_case leftover
smoke smoke-leftover.sh '( exec sleep 600 ) & echo $! > "$PIDS/leftover-child.pid"
exit 0'
run_case
[ "$RC" = 0 ] && ok "7: exit 0" || fail "7: exit $RC (0 기대) — $OUT"
grep -q '^PASS tests/smoke-leftover.sh [0-9]*s$' <<< "$OUT" && ok "7: PASS 줄" || fail "7: PASS 줄 — $OUT"
p="$(cat "$CASE/pids/leftover-child.pid" 2>/dev/null)"
[ -n "$p" ] && ! alive "$p" && ok "7: 자식 잔존 없음" || fail "7: 자식($p) 잔존"
d="$(logs_of)/pgids"
[ -d "$d" ] && [ -z "$(ls -A "$d")" ] && ok "7: 소유 기록 비어 있음" || fail "7: 소유 기록 남음($d)"

# ---- 8. 스모크가 뜨는 도중의 TERM 반복
# A missed TERM must fail this case promptly. Keep the recognisable long
# sleeper in the owned group, but let its leader fail well before the outer
# suite timeout so normal group cleanup can reap the sleeper.
# 스모크 자식은 6101, 감시자는 한도 6102 의 sleep 을 쓰므로 프로세스 이름만으로 잔존을 찾을 수 있다(스모크가 아예 못 떴어도 감시자가 남으면 잡힌다).
new_case startup-signal
STARTUP_BODY='trap "" TERM
( trap "" TERM; exec sleep 6101 ) &
sleep 20
echo "startup fixture did not receive shutdown" >&2
exit 1'
smoke smoke-startup-a.sh "$STARTUP_BODY"; smoke smoke-startup-b.sh "$STARTUP_BODY"
i=0; fails_before=$fails
for d in 0 0.05 0.1 0.15 0.2 0.25 0.3 0.4 0.5; do
  i=$((i + 1))
  SMOKE_TIMEOUT_SEC=6102 bash "$CASE/tests/run-smokes.sh" -j 4 > "$CASE/out-$i.txt" 2>&1 &
  runner=$!
  sleep "$d"
  kill -TERM "$runner"
  { wait "$runner"; } 2>/dev/null; RC=$?
  [ "$RC" = 143 ] || fail "8($i): exit $RC (143 기대) — $(cat "$CASE/out-$i.txt")"
  for pat in 'sleep 6101' 'sleep 6102' 'bash tests/smoke-startup-'; do
    gone "$pat" || fail "8($i): '$pat' 프로세스 잔존"
  done
done
sleep 1
for pat in 'sleep 6101' 'sleep 6102' 'bash tests/smoke-startup-'; do
  gone "$pat" || fail "8: 반복이 끝난 뒤 '$pat' 프로세스 잔존"
done
[ "$fails" = "$fails_before" ] && ok "8: 시작 도중 TERM ${i}회 — 그룹·자식·감시자 잔존 없음"

# ---- 9. 스모크가 스스로 낸 시간 초과(124)·결과 불명(125)·신호 종료(137) — 일반 실패(1)로 바꾸지 않는다
for c in 124 125 137; do
  new_case "child-$c"
  smoke smoke-pass.sh "$PASS_BODY"
  if [ "$c" = 137 ]; then smoke smoke-child.sh 'kill -KILL $$'; else smoke smoke-child.sh "exit $c"; fi
  if [ "$c" = 124 ]; then want_rc=124; want_tag='TIMEOUT(exit 124)'; want_sum='TIMEOUT 1'; else want_rc=125; want_tag="INCONCLUSIVE(exit $c)"; want_sum='INCONCLUSIVE 1'; fi
  run_case SMOKE_TIMEOUT_SEC=60
  [ "$RC" = "$want_rc" ] && ok "9($c): exit $want_rc" || fail "9($c): exit $RC ($want_rc 기대) — $OUT"
  grep -qx "FAIL tests/smoke-child.sh [0-9]*s $want_tag" <<< "$OUT" && grep -q '^PASS tests/smoke-pass.sh [0-9]*s$' <<< "$OUT" \
    && ok "9($c): 결과 줄 $want_tag" || fail "9($c): 결과 줄 — $OUT"
  grep -q "$want_sum" <<< "$OUT" && ok "9($c): 요약에 $want_sum" || fail "9($c): 요약 — $OUT"
done

# ---- 10. 종료 코드 우선순위: 결과 불명 > 일반 실패, 시간 초과 > 결과 불명·일반 실패
new_case child-mixed
smoke smoke-fail.sh "$FAIL_BODY"; smoke smoke-c125.sh 'exit 125'
run_case SMOKE_TIMEOUT_SEC=60
[ "$RC" = 125 ] && ok "10: 실패 + 결과 불명 → exit 125" || fail "10: exit $RC (125 기대) — $OUT"
smoke smoke-c124.sh 'exit 124'
run_case SMOKE_TIMEOUT_SEC=60
[ "$RC" = 124 ] && ok "10: 실패 + 결과 불명 + 시간 초과 → exit 124" || fail "10: exit $RC (124 기대) — $OUT"

# ---- 11·12. 스모크가 중첩 실행기(run-smokes 사본)를 부른다 — 안쪽 스모크는 TERM 무시 자식을 남기고 멈춘다.
# 셸 래퍼(리더가 TERM 에 먼저 죽는다)와 exec(리더가 안쪽 정리 중이다) 모두, 바깥이 끝났을 때 안쪽 스모크·자식이 남지 않아야 한다
pid_gone() { # pid — 최대 2초 안에 없어지면 0
  local n=0; while kill -0 "$1" 2>/dev/null && [ "$n" -lt 20 ]; do sleep 0.1; n=$((n + 1)); done
  ! kill -0 "$1" 2>/dev/null
}
nest_case() { # name wrap|exec
  local inner
  new_case "$1"; inner="$CASE/inner/tests/run-smokes.sh"; copy_smoke_runner "${SRC%/*}" "$CASE/inner/tests" || exit 1
  printf '#!/usr/bin/env bash\nPIDS=%q\n%s\n' "$CASE/pids" "$IGNORE_BODY" > "$CASE/inner/tests/smoke-ignore.sh"
  if [ "$2" = exec ]; then smoke smoke-nest.sh "SMOKE_TIMEOUT_SEC=600 exec bash $(printf %q "$inner")"
  else smoke smoke-nest.sh "SMOKE_TIMEOUT_SEC=600 bash $(printf %q "$inner"); exit \$?"; fi
}
nest_gone() { # 사례 — 안쪽 스모크·자식 잔존 확인(남았으면 정리하고 실패)
  local f p
  for f in ignore ignore-child; do
    p="$(cat "$CASE/pids/$f.pid" 2>/dev/null)"
    if [ -z "$p" ]; then fail "$1: 안쪽 $f 가 시작되지 않음"; continue; fi
    pid_gone "$p" && ok "$1: 안쪽 $f 잔존 없음" || { kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; fail "$1: 안쪽 $f($p) 잔존"; }
  done
}
for form in wrap exec; do
  nest_case "nest-timeout-$form" "$form"
  run_case SMOKE_TIMEOUT_SEC=3
  [ "$RC" = 124 ] && grep -q '^FAIL tests/smoke-nest.sh [0-9]*s TIMEOUT(3s)$' <<< "$OUT" && ok "11($form): 바깥 TIMEOUT·exit 124" || fail "11($form): exit $RC — $OUT"
  nest_gone "11($form)"
done
for form in wrap exec; do
  nest_case "nest-signal-$form" "$form"
  SMOKE_TIMEOUT_SEC=600 bash "$CASE/tests/run-smokes.sh" > "$CASE/out.txt" 2>&1 &
  runner=$!
  wait_file "$CASE/pids/ignore.pid" && wait_file "$CASE/pids/ignore-child.pid" || fail "12($form): 안쪽 스모크가 시작되지 않음"
  sleep 0.5
  kill -TERM "$runner"
  wait "$runner"; RC=$?
  [ "$RC" = 143 ] && ok "12($form): 바깥 실행기 143" || fail "12($form): exit $RC (143 기대) — $(cat "$CASE/out.txt")"
  nest_gone "12($form)"
done

# ---- 13. 서로 다른 실행기 사이의 정리 예산(CLEANUP_GRACE_TICKS) 상속 — scripts/fast-check.sh bounded_group_run
SKILL_DIR="$(cd "$(dirname "$SRC")/.." && pwd)/.claude/skills/feature"; FAST_CHECK="$SKILL_DIR/scripts/fast-check.sh"
budget_of() { # 상속 예산(빈 값 = 없음) grace-sec → bounded_group_run 이 명령에 물려준 CLEANUP_GRACE_TICKS
  local d; d="$(mktemp -d "$WORK/budget-XXXXXX")"
  ( if [ -n "$1" ]; then export CLEANUP_GRACE_TICKS="$1"; else unset CLEANUP_GRACE_TICKS; fi
    WORK_DIR="$d"; FEATURE_SKILL_DIR="$SKILL_DIR"; source "$FAST_CHECK" && bounded_group_run budget 60 "$2" "$d/t.timeout" "$d/t.log" "$d" sh -c 'printf %s "${CLEANUP_GRACE_TICKS:-}"' ) > /dev/null 2>&1
  cat "$d/t.log" 2>/dev/null
}
got="$(budget_of '' 10) $(budget_of 25 10) $(budget_of 100 2) $(budget_of 1 10) $(budget_of abc 10) $(budget_of 08 10)"
[ "$got" = "50 12 10 1 50 4" ] && ok "13a: bounded_group_run 은 grace 와 상속 예산 중 짧은 쪽의 절반(최소 1)을 물려준다(잘못된 예산은 무시)" \
  || fail "13a: 물려준 예산 '$got' ('50 12 10 1 50 4' 기대)"
# 13c: 바로 끝나는 명령 — 이 사례가 직접 만든 감시자 sleep PID만 기록·검사한다.
# 다른 동시 실행의 같은 명령/한도를 소유 근거로 삼지 않는다.
quick_bin="$WORK/quick-bin"; mkdir -p "$quick_bin"
quick_pids="$WORK/quick-sleep.pids"; : > "$quick_pids"
real_sleep="$(command -v sleep)"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$$" >> "$QUICK_SLEEP_PIDS"\nexec %q "$@"\n' "$real_sleep" > "$quick_bin/sleep"
chmod +x "$quick_bin/sleep"
# 같은 이름·인자를 가진 별도 프로세스는 검사의 소유 대상이 아니다.
"$real_sleep" 6203 & quick_control=$!
( d="$(mktemp -d "$WORK/quick-XXXXXX")"; WORK_DIR="$d"; FEATURE_SKILL_DIR="$SKILL_DIR"; source "$FAST_CHECK"
  export QUICK_SLEEP_PIDS="$quick_pids"; PATH="$quick_bin:$PATH"
  for ((q = 0; q < 200; q++)); do bounded_group_run quick 6203 1 "$d/t.timeout" "$d/t.log" "$d" true; [ "$BOUNDED_TIMED_OUT:$BOUNDED_EXIT_CODE" = 0:0 ] || exit 1; done; echo "done" > "$CASE/pids/quick" ) > /dev/null 2>&1 &
quick=$!; n=0; while [ ! -e "$CASE/pids/quick" ] && kill -0 "$quick" 2>/dev/null && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done
[ -e "$CASE/pids/quick" ] && ok "13c: 바로 끝나는 명령 200회 — 멈춤·잘못된 시간 초과 없음" || { kill -KILL "$quick" 2>/dev/null; fail "13c: 바로 끝나는 명령에서 감시자가 끝나지 않음(${n}틱)"; }
wait "$quick" 2>/dev/null || :
left=""
while IFS= read -r p; do
  case "$p" in ''|*[!0-9]*) fail "13c: 잘못된 소유 PID 기록";; *) if alive "$p"; then left="$left $p"; kill -KILL "$p" 2>/dev/null; fi;; esac
done < "$quick_pids"
[ -z "$left" ] && ok "13c: 감시자의 sleep 잔존 없음" || fail "13c: 소유한 감시자 sleep 잔존:$left"
alive "$quick_control" && ok "13c: 같은 명령의 별도 프로세스를 건드리지 않음" || fail "13c: 별도 프로세스가 종료됨"
kill "$quick_control" 2>/dev/null; wait "$quick_control" 2>/dev/null || :
# 13b: 바깥 run-smokes 의 한도 초과가, 스모크 안에서 bounded_group_run(유예 10초)이 돌리는 TERM 무시 테스트 그룹을 남기지 않는다
new_case cross-runner
GROUP_BODY='trap "" TERM; ( trap "" TERM; exec sleep 600 ) & echo $! > ignore-child.pid; echo $$ > ignore.pid; sleep 600'
# Bash 3.2 can emit malformed UTF-8 for a quoted non-ASCII path in generated scripts.
smoke smoke-cross.sh "WORK_DIR=\"\$PIDS/wd\"; FEATURE_SKILL_DIR=$(LC_ALL=C; printf %q "$SKILL_DIR")
source $(LC_ALL=C; printf %q "$FAST_CHECK")
bounded_group_run inner 600 10 \"\$PIDS/inner.timeout\" \"\$PIDS/inner.log\" \"\$PIDS\" bash -c $(printf %q "$GROUP_BODY")"
run_case SMOKE_TIMEOUT_SEC=3
[ "$RC" = 124 ] && grep -q '^FAIL tests/smoke-cross.sh [0-9]*s TIMEOUT(3s)$' <<< "$OUT" && ok "13b: 바깥 TIMEOUT·exit 124" || fail "13b: exit $RC — $OUT"
nest_gone "13b"

# ---- 14. Rust 런타임 빌드 단계 — 실행마다 cargo 검사·빌드를 한 번(fmt·clippy·test·release 빌드 순) 하고 스테이징한 런타임을 모든 스모크·중첩 실행기가 같이 쓴다.
# 가짜 cargo·rustc(호출을 적는다)를 쓴다. cargo 단계가 실패하면 어떤 스모크도 시작하지 않고 exit 1.
build_case() { # name — run-smokes 사본 + 런타임 모듈 + 가짜 rust/ 와 가짜 cargo·rustc(build 는 스테이징된 실제 바이너리를 target/release 로 복사한다)
  new_case "$1"
  mkdir -p "$CASE/.claude/skills/feature/scripts/lib" "$CASE/rust" "$CASE/fakebin"
  cp "$SKILL_DIR/scripts/lib/runtime-artifact.sh" "$CASE/.claude/skills/feature/scripts/lib/"
  cp "$(dirname "$SRC")/../rust/Cargo.lock" "$CASE/rust/"
  cat > "$CASE/fakebin/cargo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$FEATURE_SKILL_HOME" >> $(printf %q "$CASE/pids/cargo-stores.log")
# cargo test 에서 실행한 도구가 등록부를 쓰려는 상황을 모사한다.
if [ "\$1" = test ] && mkdir -p "\$FEATURE_SKILL_HOME/watch" 2>/dev/null; then
  printf 'leaked\n' > "\$FEATURE_SKILL_HOME/watch/projects.json"
fi
case "\$1" in
  metadata) printf '%s\n' '{"packages":[{"name":"toon-format","version":"0.7.0","license":"MIT"}]}'; exit 0;;
esac
printf '%s\n' "\$*" >> $(printf %q "$CASE/pids/cargo.log")
[ "\$1" != "\${FAKE_CARGO_FAIL:-}" ] || { echo "fake cargo: \$1 failed"; exit 1; }
[ "\$1" != build ] || { mkdir -p target/release && cp $(LC_ALL=C; printf %q "$FEATURE_SMOKE_RUNTIME_DIR")/feature-* target/release/; }
EOF
  printf '#!/usr/bin/env bash\ncase "$1" in -vV) echo "host: %s";; *) echo "rustc 0.0.0 (fake)";; esac\n' \
    "$(jq -r .target "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" > "$CASE/fakebin/rustc"
  chmod +x "$CASE/fakebin/cargo" "$CASE/fakebin/rustc"
}
RT_BODY='name="$(basename "$0")"; printf "%s\n" "$FEATURE_SMOKE_RUNTIME_DIR" > "$PIDS/$name.rt"
printf "%s\n" "$HOME" > "$PIDS/$name.home"; [ -x "$FEATURE_SMOKE_RUNTIME_DIR/feature-contract" ]'
build_case build-once
smoke smoke-a.sh "$RT_BODY"; smoke smoke-b.sh "$RT_BODY"
copy_smoke_runner "${SRC%/*}" "$CASE/inner/tests" || exit 1
printf '#!/usr/bin/env bash\nPIDS=%q\n%s\n' "$CASE/pids" "$RT_BODY" > "$CASE/inner/tests/smoke-inner.sh"
smoke smoke-nest.sh "bash $(printf %q "$CASE/inner/tests/run-smokes.sh")"
caller_store="$CASE/caller-store"
mkdir -p "$caller_store/watch"
printf 'before\n' > "$caller_store/watch/projects.json"
(cd "$CASE" && env -u FEATURE_SMOKE_RUNTIME_DIR FEATURE_SKILL_HOME="$caller_store" PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh -j 4 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && ok "14: 빌드 뒤 스모크 전부 통과" || fail "14: exit $RC (0 기대) — $OUT"
want_steps="$(printf '%s\n' 'fmt --all -- --check' 'clippy --locked --all-targets -- -D warnings' 'test --locked' 'build --locked --release')"
[ "$(cat "$CASE/pids/cargo.log" 2>/dev/null)" = "$want_steps" ] && ok "14: cargo 단계 넷을 한 번씩·순서대로(중첩 실행기는 빌드하지 않음)" || fail "14: cargo 호출 — $(cat "$CASE/pids/cargo.log" 2>/dev/null)"
build_logs="$(logs_of)"
[ "$(cat "$caller_store/watch/projects.json")" = before ] \
  && [ "$(sort -u "$CASE/pids/cargo-stores.log")" = "$build_logs/no-store/feature-skill" ] \
  && ok "14: 모든 cargo 단계와 스테이징도 쓸 수 없는 저장소를 받음(호출자 등록부 보존)" \
  || fail "14: cargo 에 호출자 저장소가 새었음"
staged="$(cd "$CASE" && pwd)/.claude/skills/feature/bin"
for f in smoke-a.sh smoke-b.sh smoke-inner.sh; do
  [ "$(cat "$CASE/pids/$f.rt" 2>/dev/null)" = "$staged" ] || fail "14: $f 가 받은 런타임 '$(cat "$CASE/pids/$f.rt" 2>/dev/null)' ≠ '$staged'"
done
( source "$SKILL_DIR/scripts/lib/runtime-artifact.sh"; runtime_artifact_verify "$staged" ) && ok "14: 스모크·중첩 스모크가 같은 스테이징 런타임(검증 통과)을 받음" || fail "14: 스테이징된 런타임이 검증을 통과하지 못함"
outer_home="$(cat "$CASE/pids/smoke-a.sh.home")"
inner_home="$(cat "$CASE/pids/smoke-inner.sh.home")"
[ -n "$outer_home" ] && [ -n "$inner_home" ] && [ "$outer_home" != "$inner_home" ] \
  && [ "$outer_home" = "$(cat "$CASE/pids/smoke-b.sh.home")" ] \
  && ok "14: 같은 실행의 HOME 은 공유하고 중첩 실행의 HOME 은 분리" || fail "14: 중첩 실행과 HOME 을 분리하지 않음"
build_case build-fail
smoke smoke-touch.sh 'touch "$PIDS/started"'
(cd "$CASE" && env -u FEATURE_SMOKE_RUNTIME_DIR FAKE_CARGO_FAIL=clippy PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 1 ] && [ ! -e "$CASE/pids/started" ] && grep -q 'fake cargo: clippy failed' <<< "$OUT" && ! grep -q '^build' "$CASE/pids/cargo.log" \
  && ok "14: cargo 단계 실패 → exit 1·출력 표시·스모크 미실행·뒤 단계 미실행" || fail "14: cargo 실패 처리 — exit $RC — $OUT"

# ---- 15. 호출 쪽 외부 알림·세션·모델 강제 변수 격리(goal 71 R31)
new_case env-isolation
smoke smoke-env.sh 'env | grep -oE "^(NTFY_[A-Z_]*|CLAUDE_PID|CLAUDE_CODE_SUBAGENT_MODEL_FORCE|CLAUDE_CODE_EFFORT_LEVEL|KEEP_ME)=" | tr -d = | sort > "$PIDS/env.txt"'
run_case NTFY_TOPIC=leak NTFY_URL=https://example.invalid NTFY_TOKEN=secret NTFY_CURL_BIN=/bin/false CLAUDE_PID=1 CLAUDE_CODE_SUBAGENT_MODEL_FORCE=x CLAUDE_CODE_EFFORT_LEVEL=max KEEP_ME=1
[ "$RC" = 0 ] && [ "$(cat "$CASE/pids/env.txt" 2>/dev/null)" = KEEP_ME ] \
  && ok "15: NTFY_*·CLAUDE_PID·모델/effort 강제 변수는 스모크에 전달되지 않고 다른 변수는 그대로" || fail "15: 스모크가 받은 변수 '$(tr '\n' ' ' < "$CASE/pids/env.txt" 2>/dev/null)' — exit $RC — $OUT"
[ -z "$(grep -iE 'no such file|sed:' <<< "$OUT")" ] && ok "15: 설정 파일이 없는 저장소에서도 오류 출력이 없음" || fail "15: 설정 파일이 없을 때 오류 출력 — $OUT"
# 하네스 설정은 저장소 config.sh 의 줄 모양(앞 공백·export)이나 줄의 유무와 무관하게 스모크에 전달되지 않고, config.sh 가 대입한 PATH·HOME 도 읽지 않는다.
new_case env-isolation-config
mkdir -p "$CASE/.claude/skills/feature"
printf '%s\n' '  WORKER_MODEL="claude-opus-5-5"' '  export TEST_CMD="CHANGE_ME"' 'PATH="/nonexistent"' 'HOME="/nonexistent"' > "$CASE/.claude/skills/feature/config.sh"
smoke smoke-env.sh 'env | grep -oE "^(WORKER_MODEL|TEST_CMD|REVIEWER_MODEL|WORKER_SESSION_ROTATE_INPUT_TOKENS|CODEX_APP_SERVER_[A-Z_]*|KEEP_ME)=" | tr -d = | sort > "$PIDS/env.txt"; printf "%s\n" "${HOME-unset}" "${PATH:+path-set}" > "$PIDS/general.txt"'
run_case WORKER_MODEL=claude-override TEST_CMD=false REVIEWER_MODEL=leak WORKER_SESSION_ROTATE_INPUT_TOKENS=1 CODEX_APP_SERVER_RPC_TIMEOUT_SEC=1 CODEX_APP_SERVER_NODE_BIN=/bin/false KEEP_ME=1
[ "$RC" = 0 ] && [ "$(cat "$CASE/pids/env.txt" 2>/dev/null)" = KEEP_ME ] \
  && ok "15: 하네스 설정(들여쓴 대입·들여쓴 export·설정 줄 없음)과 App Server 변수는 스모크에 전달되지 않고 다른 변수는 그대로" || fail "15: 스모크가 받은 변수 '$(tr '\n' ' ' < "$CASE/pids/env.txt" 2>/dev/null)' — exit $RC — $OUT"
[ "$(cat "$CASE/pids/general.txt" 2>/dev/null)" = "$(printf '%s\npath-set' "$(cd "$(logs_of)/home" && pwd -P)")" ] \
  && ok "15: config.sh 가 PATH·HOME 을 대입해도 PATH 와 격리 HOME 유지" || fail "15: 일반 환경 변수가 바뀜 — $(tr '\n' ' ' < "$CASE/pids/general.txt" 2>/dev/null)"
# 격리 목록과 배포 설정 템플릿의 어긋남 — 로더와 같은 줄 모양(앞 공백·export 허용)으로 읽은 설정 이름이 모두 격리 목록(또는 NTFY_·CODEX_APP_SERVER_ 접두어)에 있어야 한다.
# 템플릿은 작업 트리의 config.sh 가 아니라 배포본과 같은 HEAD 의 것이다 — 사용자가 그 파일에 둔 줄(PATH·HOME 등)은 설정이 아니다
isolated_settings="$(sed -n '/local harness_settings="/,/"$/p' "${SRC%/*}/run-smokes/job.sh" | sed 's/local harness_settings=//' | tr -d '"\\')"
unlisted_settings() { # config-file → 격리 목록에 없는 설정 이름
  local name
  for name in $(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$1"); do
    case "$name" in NTFY_*|CODEX_APP_SERVER_*) continue;; esac
    case " $(echo $isolated_settings) " in *" $name "*) ;; *) printf '%s\n' "$name";; esac
  done
}
config_fixture_template > "$WORK/template-config.sh" && grep -q '^TEST_CMD=' "$WORK/template-config.sh" || fail "15: 배포 설정 템플릿을 읽지 못함"
[ -n "$isolated_settings" ] && [ -z "$(unlisted_settings "$WORK/template-config.sh")" ] \
  && ok "15: 배포 설정 템플릿의 설정 이름이 모두 격리 목록에 있음" || fail "15: 격리 목록에 없는 템플릿 설정: $(unlisted_settings "$WORK/template-config.sh" | tr '\n' ' ')"

# ---- 16. 호출자 홈과 분리 — 만들 수 없는 저장소 경로와 격리 홈 쓰기 감지
home_case() { # name — 관리 위치 넷 중 셋이 있는 가짜 홈(feature-patch 는 링크, 명령 링크는 없음)
  new_case "$1"; FAKE_HOME="$CASE/home"
  mkdir -p "$FAKE_HOME/.claude/skills/feature" "$FAKE_HOME/.local/share/feature-skill/versions" "$FAKE_HOME/.local/bin" "$CASE/elsewhere"
  echo entry > "$FAKE_HOME/.claude/skills/feature/SKILL.md"; echo '{}' > "$FAKE_HOME/.local/share/feature-skill/source.json"
  echo mine > "$CASE/elsewhere/SKILL.md"; ln -s "$CASE/elsewhere" "$FAKE_HOME/.claude/skills/feature-patch"
}
run_home() { run_case -u XDG_DATA_HOME -u CLAUDE_CONFIG_DIR -u FEATURE_SKILL_HOME HOME="$FAKE_HOME"; }
home_case home-unredirected
before="$(find "$FAKE_HOME" | sort)"
# 소스 저장소는 커밋만 있으면 된다 — ref 확정 다음이 첫 저장소 접근이다
git init -q -b main "$CASE/source" && git -C "$CASE/source" -c user.email=smoke@test -c user.name=smoke commit -q --allow-empty -m base || fail "16: 소스 저장소 준비 실패"
smoke smoke-update.sh "bash $(LC_ALL=C; printf %q "$SKILL_DIR/scripts/feature-skill.sh") update --source $(printf %q "$CASE/source") > \"\$PIDS/update.out\" 2>&1"
run_home
[ "$RC" = 1 ] && grep -q '^FAIL tests/smoke-update.sh [0-9]*s$' <<< "$OUT" && grep -q '저장소 디렉터리를 만들거나 쓸 수 없다' "$CASE/pids/update.out" \
  && ok "16: 위치를 돌리지 않은 update 는 저장소를 만들지 못하고 실패" || fail "16: 위치를 돌리지 않은 update — exit $RC — $(cat "$CASE/pids/update.out" 2>/dev/null) — $OUT"
[ "$(find "$FAKE_HOME" | sort)" = "$before" ] && ! grep -q '보호된 공용 런타임 위치에 썼다' <<< "$OUT" && ok "16: 홈에 생긴 파일 없음" || fail "16: 홈이 바뀌었다 — $(find "$FAKE_HOME" | sort)"
home_case home-untouched
smoke smoke-pass.sh "$PASS_BODY"
run_home
[ "$RC" = 0 ] && ok "16: 바뀌지 않은 홈 → exit 0" || fail "16: 바뀌지 않은 홈인데 exit $RC — $OUT"
for change in '.claude/skills/feature|mkdir -p "$HOME/.claude/skills/feature" && echo x >> "$HOME/.claude/skills/feature/SKILL.md"' '.claude/skills/feature-patch|mkdir -p "$HOME/.claude/skills/feature-patch" && echo x >> "$HOME/.claude/skills/feature-patch/SKILL.md"' \
    '.local/share/feature-skill|mkdir -p "$HOME/.local/share/feature-skill/versions" && touch "$HOME/.local/share/feature-skill/versions/new"' '.local/bin/feature-skill|mkdir -p "$HOME/.local/bin" && ln -s /nowhere "$HOME/.local/bin/feature-skill"'; do
  home_case "home-changed-$(tr '/.' '__' <<< "${change%%|*}")"
  smoke smoke-change.sh "${change#*|}"
  run_home
  [ "$RC" = 1 ] && grep -q '^PASS tests/smoke-change.sh ' <<< "$OUT" && [ "$(grep -A9 '보호된 공용 런타임 위치에 썼다' <<< "$OUT" | grep '^  /')" = "  $(cd "$(logs_of)/home" && pwd -P)/${change%%|*}" ] \
    && ok "16: ${change%%|*} 변경 → exit 1 과 그 위치" || fail "16: ${change%%|*} 변경 — exit $RC — $OUT"
done

# 같은 실행 구간에 호출자 Watch 가 등록부를 갱신해도 독립 실행 결과는 바뀌지 않는다.
home_case home-concurrent
export SMOKE_CALLER_XDG="$CASE/caller-xdg" SMOKE_CALLER_CLAUDE="$CASE/caller-claude" SMOKE_CALLER_STORE="$CASE/caller-store"
mkdir -p "$SMOKE_CALLER_XDG/feature-skill/watch"
echo before > "$SMOKE_CALLER_XDG/feature-skill/watch/projects.json"
smoke smoke-concurrent.sh '
  [ -z "${XDG_DATA_HOME+x}${CLAUDE_CONFIG_DIR+x}${CODEX_HOME+x}" ] &&
  [ -z "${XDG_CONFIG_HOME+x}${XDG_CACHE_HOME+x}${XDG_STATE_HOME+x}" ] &&
  [ "$CARGO_HOME" = "$PIDS/cargo" ] && [ "$RUSTUP_HOME" = "$PIDS/rustup" ] &&
  [ "$FEATURE_SKILL_HOME" != "$SMOKE_CALLER_STORE" ] && echo ready > "$PIDS/running" || exit 9
  for n in 1 2 3 4 5 6 7 8 9 10; do [ -e "$PIDS/changed" ] && exit 0; sleep 0.1; done
  exit 7'
(
  wait_file "$CASE/pids/running" || exit 1
  echo after > "$SMOKE_CALLER_XDG/feature-skill/watch/projects.json"
  touch "$CASE/pids/changed"
) &
writer_pid=$!
run_case HOME="$FAKE_HOME" XDG_DATA_HOME="$SMOKE_CALLER_XDG" CLAUDE_CONFIG_DIR="$SMOKE_CALLER_CLAUDE" \
  FEATURE_SKILL_HOME="$SMOKE_CALLER_STORE" CARGO_HOME="$CASE/pids/cargo" RUSTUP_HOME="$CASE/pids/rustup" \
  XDG_CONFIG_HOME="$CASE/config" XDG_CACHE_HOME="$CASE/cache" XDG_STATE_HOME="$CASE/state" CODEX_HOME="$CASE/codex"
wait "$writer_pid"; writer_rc=$?
[ "$RC" = 0 ] && [ "$writer_rc" = 0 ] && [ "$(cat "$SMOKE_CALLER_XDG/feature-skill/watch/projects.json")" = after ] \
  && ok "16: 호출자 등록부 동시 수정과 독립, 도구 경로만 유지" || fail "16: 호출자 위치와 분리 실패 — exit $RC, writer $writer_rc — $OUT"
unset SMOKE_CALLER_XDG SMOKE_CALLER_CLAUDE SMOKE_CALLER_STORE

# ---- 21. 진행 출력(SMOKE_PROGRESS_SEC) — stderr 에 완료/전체·실행 중 작업과 마지막 통과 기록, 결과 줄·summary.txt 와 섞이지 않음
new_case progress
smoke smoke-slow.sh 'echo "[SMOKE PASS] step one"; sleep 3'
smoke smoke-pass.sh "$PASS_BODY"
(cd "$CASE" && SMOKE_PROGRESS_SEC=1 bash tests/run-smokes.sh -j 4 > out.txt 2> err.txt); RC=$?
[ "$RC" = 0 ] && grep -q '^\[진행 [0-9]*s\] 완료 [0-9]/2 · 실행 [0-9] · 대기 [0-9] · 실패 0$' "$CASE/err.txt" \
  && grep -q '실행 중 tests/smoke-slow.sh [0-9]*s — 마지막 통과 기록: \[SMOKE PASS\] step one' "$CASE/err.txt" \
  && ! grep -q '진행' "$CASE/out.txt" && ! grep -q '진행' "$(sed -n 's/.*로그: //p' "$CASE/out.txt" | head -1)/summary.txt" \
  && ok "21: 진행은 stderr 에만, 실행 중 작업과 마지막 통과 기록" || fail "21: 진행 출력 — exit $RC — $(cat "$CASE/err.txt") // $(cat "$CASE/out.txt")"

# ---- 44. 바로 끝나는 스모크 200개 — TERM 을 sleep 을 띄운 직후·wait 전에 받은 감시자는 trap 을 마감까지 미룬다. run_one 이 그 감시자를 기다리다 시간 초과로 적지 않는다(경합이라 확률적으로 잡는다)
new_case quick-dogs
for ((q = 0; q < 200; q++)); do smoke "smoke-q$q.sh" "$(printf '%q 0.0%d%d' "$REAL_SLEEP" $((q % 6)) $((q % 10)))"; done
run_case SMOKE_TIMEOUT_SEC=20
[ "$RC" = 0 ] && grep -q '^통과 200 / 실패 0 / [0-9]*s / TIMEOUT 0 / ' <<< "$OUT" && ok "44: 바로 끝나는 스모크 200개 — 감시자를 기다리다 멈추거나 시간 초과로 적히지 않음" \
  || fail "44: 바로 끝나는 스모크 — exit $RC — $(grep -E 'TIMEOUT|^통과 ' <<< "$OUT" | head -5)"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-run-smokes: 모두 통과"
