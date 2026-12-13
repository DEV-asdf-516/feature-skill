#!/usr/bin/env bash
# =============================================================
# 스모크: 스모크 병렬 실행기(tests/run-smokes.sh)의 스모크별 한도·그룹 정리·누락 대조·종료 코드 — 모델 호출 없음
# 파일 경로: tests/smoke-run-smokes.sh
# 사용법: bash tests/smoke-run-smokes.sh   (어디서든 실행 가능)
#
# 사례마다 임시 디렉터리에 run-smokes.sh 사본과 가짜 스모크를 두고 그 사본을 실행한다(원본 tests/ 는 건드리지 않는다).
#   1. SMOKE_TIMEOUT_SEC=2 + 통과·실패·멈춤·TERM 무시 자식을 남기는 멈춤 → TIMEOUT 줄 2개, 통과·실패 줄 그대로, exit 124, 멈춘 그룹·자식 잔존 없음
#   2. 통과·실패만 → exit 1
#   3. 전부 통과 → exit 0
#   4. 자기 run_one 셸을 죽이고 자식을 남긴 채 계속 도는 스모크 → MISSING, exit 125, 끝난 뒤 그룹·자식·감시자 잔존 없음
#   5. SMOKE_TIMEOUT_SEC 가 0·문자, CLEANUP_GRACE_TICKS 가 0 → exit 125, 어떤 스모크도 시작하지 않음
#   6. 멈춤 + TERM 무시 자식 스모크가 도는 중 실행기 최상위에 TERM → 실행기가 끝나고 그 그룹·자식 잔존 없음
#   7. 백그라운드 자식을 남기고 exit 0 으로 끝나는 스모크 → PASS·exit 0, 그 자식 잔존 없음, 소유 기록 디렉터리가 빔
#   8. 스모크가 뜨는 도중(실행기 시작 직후, 대기 없이)에 TERM 을 보내기를 여러 번 반복 → 매번 실행기가 143 으로 끝나고 스모크 그룹·자식·감시자가 남지 않음
#   9. 스모크 자신의 exit 124 → TIMEOUT(exit 124) 줄·exit 124 / exit 125·신호 종료(137) → INCONCLUSIVE(exit N) 줄·exit 125
#  10. 종료 코드 우선순위 — 실패 + 결과 불명 → 125, 여기에 시간 초과가 더해지면 124
#  11. 한도를 넘긴 스모크가 중첩 실행기를 부르는 중(셸 래퍼·exec) → 바깥 TIMEOUT·exit 124, 안쪽 스모크·TERM 무시 자식 잔존 없음
#  12. 중첩 실행기가 도는 중 바깥 실행기에 TERM(셸 래퍼·exec) → 143, 안쪽 스모크·TERM 무시 자식 잔존 없음
#  13. 서로 다른 실행기 사이 정리 예산 상속 — a: bounded_group_run 이 물려주는 CLEANUP_GRACE_TICKS 값, b: 바깥 run-smokes 한도 초과 → 스모크 안
#      bounded_group_run(유예 10초)의 TERM 무시 테스트 그룹 잔존 없음
#  14. Rust 런타임 빌드 단계(가짜 cargo) — cargo fmt·clippy·test·release 빌드를 실행마다 한 번 순서대로, 스테이징한 런타임을 스모크·중첩 실행기가 같이 받음,
#      cargo 단계 실패 → exit 1·스모크 미실행
#  15. 호출 쪽 NTFY_*(주제·서버·토큰·curl 경로)·CLAUDE_PID·모델/effort 강제 변수 → 스모크에 전달되지 않음, 다른 변수는 그대로
#  16. 실제 홈 보호(가짜 홈) — 위치를 돌리지 않고 feature-skill update 를 부르는 스모크 → 그 명령이 실패하고 홈에 파일이 생기지 않음,
#      감시하는 위치를 바꾸는 스모크 → 스모크는 통과해도 exit 1 과 그 위치, 바꾸지 않으면 exit 0
# 사례 1~13 의 실행기 사본은 바깥 실행의 런타임(FEATURE_SMOKE_RUNTIME_DIR — tests/runtime-fixture.sh)을 물려받아 빌드하지 않는다.
# =============================================================
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes.sh"
source "$(dirname "$SRC")/runtime-fixture.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-run-smokes-XXXXXX")"
unset SMOKE_TIMEOUT_SEC
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
ok() { echo "ok: $*"; }
alive() { kill -0 "$1" 2>/dev/null; }
group_alive() { kill -0 -- "-$1" 2>/dev/null; }

# 사례 디렉터리를 만들고 run-smokes 사본을 둔다. 가짜 스모크는 PIDS 디렉터리에 자기 pid·자식 pid 를 적는다.
new_case() { # name
  CASE="$WORK/$1"; mkdir -p "$CASE/tests" "$CASE/pids"
  cp "$SRC" "$CASE/tests/run-smokes.sh"
}
smoke() { # file-name body
  printf '#!/usr/bin/env bash\nPIDS=%q\n%s\n' "$CASE/pids" "$2" > "$CASE/tests/$1"
}
run_case() { # env-assignments... — 결과: RC, OUT
  env "$@" bash "$CASE/tests/run-smokes.sh" -j 4 > "$CASE/out.txt" 2>&1; RC=$?
  OUT="$(cat "$CASE/out.txt")"
}
logs_of() { sed -n 's/.*로그: //p' "$CASE/out.txt" | head -1; }
wait_file() { # path — 최대 10초
  local n=0; while [ ! -s "$1" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -s "$1" ]
}

PASS_BODY='exit 0'
FAIL_BODY='exit 1'
HANG_BODY='echo $$ > "$PIDS/hang.pid"; sleep 600'
IGNORE_BODY='trap "" TERM
( trap "" TERM; exec sleep 600 ) & echo $! > "$PIDS/ignore-child.pid"
echo $$ > "$PIDS/ignore.pid"
sleep 600'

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
for v in 0 abc; do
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
# 스모크 자식은 6101, 감시자는 한도 6102 의 sleep 을 쓰므로 프로세스 이름만으로 잔존을 찾을 수 있다(스모크가 아예 못 떴어도 감시자가 남으면 잡힌다).
gone() { # pgrep-pattern — 최대 5초 안에 하나도 없으면 0
  local n=0
  while pgrep -f "$1" > /dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  ! pgrep -f "$1" > /dev/null
}
new_case startup-signal
STARTUP_BODY='trap "" TERM
( trap "" TERM; exec sleep 6101 ) &
sleep 6101'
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
  new_case "$1"; inner="$CASE/inner/tests/run-smokes.sh"; mkdir -p "$CASE/inner/tests"; cp "$SRC" "$inner"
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
# 13b: 바깥 run-smokes 의 한도 초과가, 스모크 안에서 bounded_group_run(유예 10초)이 돌리는 TERM 무시 테스트 그룹을 남기지 않는다
new_case cross-runner
GROUP_BODY='trap "" TERM; ( trap "" TERM; exec sleep 600 ) & echo $! > ignore-child.pid; echo $$ > ignore.pid; sleep 600'
smoke smoke-cross.sh "WORK_DIR=\"\$PIDS/wd\"; FEATURE_SKILL_DIR=$(printf %q "$SKILL_DIR")
source $(printf %q "$FAST_CHECK")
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
case "\$1" in
  metadata) printf '%s\n' '{"packages":[{"name":"toon-format","version":"0.7.0","license":"MIT"}]}'; exit 0;;
esac
printf '%s\n' "\$*" >> $(printf %q "$CASE/pids/cargo.log")
[ "\$1" != "\${FAKE_CARGO_FAIL:-}" ] || { echo "fake cargo: \$1 failed"; exit 1; }
[ "\$1" != build ] || { mkdir -p target/release && cp $(printf %q "$FEATURE_SMOKE_RUNTIME_DIR")/feature-* target/release/; }
EOF
  printf '#!/usr/bin/env bash\ncase "$1" in -vV) echo "host: %s";; *) echo "rustc 0.0.0 (fake)";; esac\n' \
    "$(jq -r .target "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" > "$CASE/fakebin/rustc"
  chmod +x "$CASE/fakebin/cargo" "$CASE/fakebin/rustc"
}
RT_BODY='printf "%s\n" "$FEATURE_SMOKE_RUNTIME_DIR" > "$PIDS/$(basename "$0").rt"; [ -x "$FEATURE_SMOKE_RUNTIME_DIR/feature-contract" ]'
build_case build-once
smoke smoke-a.sh "$RT_BODY"; smoke smoke-b.sh "$RT_BODY"
mkdir -p "$CASE/inner/tests"; cp "$SRC" "$CASE/inner/tests/run-smokes.sh"
printf '#!/usr/bin/env bash\nPIDS=%q\n%s\n' "$CASE/pids" "$RT_BODY" > "$CASE/inner/tests/smoke-inner.sh"
smoke smoke-nest.sh "bash $(printf %q "$CASE/inner/tests/run-smokes.sh")"
(cd "$CASE" && env -u FEATURE_SMOKE_RUNTIME_DIR PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh -j 4 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && ok "14: 빌드 뒤 스모크 전부 통과" || fail "14: exit $RC (0 기대) — $OUT"
want_steps="$(printf '%s\n' 'fmt --all -- --check' 'clippy --locked --all-targets -- -D warnings' 'test --locked' 'build --locked --release')"
[ "$(cat "$CASE/pids/cargo.log" 2>/dev/null)" = "$want_steps" ] && ok "14: cargo 단계 넷을 한 번씩·순서대로(중첩 실행기는 빌드하지 않음)" || fail "14: cargo 호출 — $(cat "$CASE/pids/cargo.log" 2>/dev/null)"
staged="$(cd "$CASE" && pwd)/.claude/skills/feature/bin"
for f in smoke-a.sh smoke-b.sh smoke-inner.sh; do
  [ "$(cat "$CASE/pids/$f.rt" 2>/dev/null)" = "$staged" ] || fail "14: $f 가 받은 런타임 '$(cat "$CASE/pids/$f.rt" 2>/dev/null)' ≠ '$staged'"
done
( source "$SKILL_DIR/scripts/lib/runtime-artifact.sh"; runtime_artifact_verify "$staged" ) && ok "14: 스모크·중첩 스모크가 같은 스테이징 런타임(검증 통과)을 받음" || fail "14: 스테이징된 런타임이 검증을 통과하지 못함"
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

# ---- 16. 실제 홈의 공용 런타임 위치 — 만들 수 없는 저장소 경로와 실행 전후 비교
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
smoke smoke-update.sh "bash $(printf %q "$SKILL_DIR/scripts/feature-skill.sh") update --source $(printf %q "$CASE/source") > \"\$PIDS/update.out\" 2>&1"
run_home
[ "$RC" = 1 ] && grep -q '^FAIL tests/smoke-update.sh [0-9]*s$' <<< "$OUT" && grep -q '저장소 디렉터리를 만들거나 쓸 수 없다' "$CASE/pids/update.out" \
  && ok "16: 위치를 돌리지 않은 update 는 저장소를 만들지 못하고 실패" || fail "16: 위치를 돌리지 않은 update — exit $RC — $(cat "$CASE/pids/update.out" 2>/dev/null) — $OUT"
[ "$(find "$FAKE_HOME" | sort)" = "$before" ] && ! grep -q '실제 홈' <<< "$OUT" && ok "16: 홈에 생긴 파일 없음" || fail "16: 홈이 바뀌었다 — $(find "$FAKE_HOME" | sort)"
home_case home-untouched
smoke smoke-pass.sh "$PASS_BODY"
run_home
[ "$RC" = 0 ] && ok "16: 바뀌지 않은 홈 → exit 0" || fail "16: 바뀌지 않은 홈인데 exit $RC — $OUT"
for change in '.claude/skills/feature|echo x >> "$HOME/.claude/skills/feature/SKILL.md"' '.claude/skills/feature-patch|echo x >> "$HOME/.claude/skills/feature-patch/SKILL.md"' \
    '.local/share/feature-skill|touch "$HOME/.local/share/feature-skill/versions/new"' '.local/bin/feature-skill|ln -s /nowhere "$HOME/.local/bin/feature-skill"'; do
  home_case "home-changed-$(tr '/.' '__' <<< "${change%%|*}")"
  smoke smoke-change.sh "${change#*|}"
  run_home
  [ "$RC" = 1 ] && grep -q '^PASS tests/smoke-change.sh ' <<< "$OUT" && [ "$(grep -A9 '실제 홈의 공용 런타임 위치가 바뀌었다' <<< "$OUT" | grep '^  /')" = "  $FAKE_HOME/${change%%|*}" ] \
    && ok "16: ${change%%|*} 변경 → exit 1 과 그 위치" || fail "16: ${change%%|*} 변경 — exit $RC — $OUT"
done

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-run-smokes: 모두 통과"
