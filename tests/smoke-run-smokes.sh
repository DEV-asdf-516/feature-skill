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
#  17. 사례 묶음(# smoke-shards) → 묶음마다 작업 하나가 같은 예산에서 동시에, 파일 결과 줄은 하나(묶음 줄은 들여 씀), summary.txt 는 파일 단위, plan.json·run.json
#  18. 묶음의 사례 기록 누락·중복 → INCONCLUSIVE(cases)·exit 125, 다른 묶음은 통과
#  19. 사례 선택(<패턴>:<사례>) → 그 묶음만·결과 줄은 묶음 ID, 없는 사례·나뉘지 않은 파일의 사례 선택·같은 사례 두 번 선언 → 실행 전 거부
#  20. 파일 한도는 묶음마다 새로 주지 않는다(-j 1 에서 뒤 묶음은 남은 시간만 받아 TIMEOUT), 그룹 잔존 없음
#  21. 진행 출력(SMOKE_PROGRESS_SEC) → stderr 에만, 실행 중 작업과 마지막 통과 기록
#  22. --plan·잘못된 옵션 조합(125, -j 0·00 포함)·--affected 의 기준점·커밋/unstaged/untracked·실행기 변경·이름 변경·미분류·기준점 오류·
#      갈라진 기준점(명시한 --base 는 그 커밋 그대로, 기본값만 공통 조상)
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
#  35. --affected 조회 실패(git diff·git ls-files·참조 grep -l 일부 파일 오류·도우미 전이 grep -qF 오류) → 일부 목록으로 고르지 않고 전체
#  36. 순서 정렬(sort -k1,1nr)이 첫 줄만 내고 실패·실패 없이 줄을 빠뜨림 → 계획 순서로 둘 다 실행(A 통과·B 실패 → exit 1), MISSING 0
#  37. 목록 대조는 두 목록을 모두 읽은 뒤에만 — a: 사례 기록(A·A)을 읽는 sort 가 일부만 내고 실패, b: 기대 목록 sort 가 기록과 같은 값을 내고 실패 → INCONCLUSIVE·125,
#      c: 구간 이름 정렬이 끼어든 기록을 빼고 실패 → 뒤 묶음 미실행·INCONCLUSIVE·125
#  38. 계획·집계 계산 실패 — a: 묶음 선언을 읽는 awk 실패 → 실행 전 125, b: 결과 줄 중복은 sort 가 중복을 지우고 실패해도 DUPLICATE·125
#  39. 시간 초과 표식을 쓸 수 없음(로그 디렉터리 0555) — 감시자의 마감 도달·끝 시각 초과(시계 점프), 나누지 않은 파일·묶음(뒤 묶음은 한도 소진) → TIMEOUT·124, 작업마다 한 번
#  40. 감시자 pid 게시 실패 + 게시 실패 표식도 못 씀 → TERM 에 exit 0 한 스모크도 통과가 아니라 MISSING·125
#  41. --affected 기본 기준점: 심볼릭 origin/HEAD·심볼릭 아닌 origin/HEAD → 그 기준, 없음 → origin/main, 읽지 못함(0000)·손상·끊긴 심볼릭 → 전체
#      기본값은 같은 이름의 로컬 브랜치·태그를 피하고, 원격 HEAD 존재 여부 조회 오류는 전체로 전환한다.
#  42. 실제 smoke-native-continuation 의 C10·C11 → 같은 묶음(C8+C9+C10+C11)으로 선택
#  43. --strict-selectors — 이름이 서로 포함되는 두 파일에서 정확한 이름만 받고, 잘못된 선택자는 모두 모아 exit 125(빌드·스모크 0회),
#      --plan --json 과 실제 실행의 작업·진단이 같고, 엄격하지 않은 실행의 결과는 그대로다
# 사례 1~13 의 실행기 사본은 바깥 실행의 런타임(FEATURE_SMOKE_RUNTIME_DIR — tests/runtime-fixture.sh)을 물려받아 빌드하지 않는다.
# =============================================================
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes.sh"
source "$(dirname "$SRC")/runtime-fixture.sh"
source "$(dirname "$SRC")/config-fixture.sh"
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
  for ((q = 0; q < 200; q++)); do bounded_group_run quick 6203 1 "$d/t.timeout" "$d/t.log" "$d" true; [ "$BOUNDED_TIMED_OUT:$BOUNDED_EXIT_CODE" = 0:0 ] || exit 1; done; echo done > "$CASE/pids/quick" ) > /dev/null 2>&1 &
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
[ "\$1" != build ] || { mkdir -p target/release && cp $(printf %q "$FEATURE_SMOKE_RUNTIME_DIR")/feature-* target/release/; }
EOF
  printf '#!/usr/bin/env bash\ncase "$1" in -vV) echo "host: %s";; *) echo "rustc 0.0.0 (fake)";; esac\n' \
    "$(jq -r .target "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" > "$CASE/fakebin/rustc"
  chmod +x "$CASE/fakebin/cargo" "$CASE/fakebin/rustc"
}
RT_BODY='name="$(basename "$0")"; printf "%s\n" "$FEATURE_SMOKE_RUNTIME_DIR" > "$PIDS/$name.rt"
printf "%s\n" "$HOME" > "$PIDS/$name.home"; [ -x "$FEATURE_SMOKE_RUNTIME_DIR/feature-contract" ]'
build_case build-once
smoke smoke-a.sh "$RT_BODY"; smoke smoke-b.sh "$RT_BODY"
mkdir -p "$CASE/inner/tests"; cp "$SRC" "$CASE/inner/tests/run-smokes.sh"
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
isolated_settings="$(sed -n '/local harness_settings="/,/"$/p' "$SRC" | sed 's/local harness_settings=//' | tr -d '"\\')"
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
printf '%s\n' 'WORKER_MODEL="x"' '  export NEW_HARNESS_SETTING=1' 'NTFY_NEW=1' > "$WORK/drift-config.sh"
[ "$(unlisted_settings "$WORK/drift-config.sh")" = NEW_HARNESS_SETTING ] \
  && ok "15: 템플릿에 새 설정(들여쓴 export 줄)이 생기면 어긋남 검사가 잡음" || fail "15: 어긋남 검사가 새 설정을 놓침: $(unlisted_settings "$WORK/drift-config.sh")"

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
smoke smoke-update.sh "bash $(printf %q "$SKILL_DIR/scripts/feature-skill.sh") update --source $(printf %q "$CASE/source") > \"\$PIDS/update.out\" 2>&1"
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

# ---- 17. 사례 묶음(# smoke-shards) — 묶음마다 작업 하나, 같은 예산에서 동시에, 파일 결과 줄은 묶음이 모두 끝난 뒤 하나
# 두 묶음은 서로의 표식을 기다린다(동시에 돌지 않으면 10초 안에 끝나지 않는다)
shard_smoke() { # file-name shards-line body — 사례 선택 도우미를 쓰는 가짜 스모크
  cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
  printf '#!/usr/bin/env bash\n# smoke-shards: %s\nPIDS=%q\nsource "$(dirname "$0")/case-select.sh"\n%s\n' "$2" "$CASE/pids" "$3" > "$CASE/tests/$1"
}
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

# ---- 21. 진행 출력(SMOKE_PROGRESS_SEC) — stderr 에 완료/전체·실행 중 작업과 마지막 통과 기록, 결과 줄·summary.txt 와 섞이지 않음
new_case progress
smoke smoke-slow.sh 'echo "[SMOKE PASS] step one"; sleep 3'
smoke smoke-pass.sh "$PASS_BODY"
(cd "$CASE" && SMOKE_PROGRESS_SEC=1 bash tests/run-smokes.sh -j 4 > out.txt 2> err.txt); RC=$?
[ "$RC" = 0 ] && grep -q '^\[진행 [0-9]*s\] 완료 [0-9]/2 · 실행 [0-9] · 대기 [0-9] · 실패 0$' "$CASE/err.txt" \
  && grep -q '실행 중 tests/smoke-slow.sh [0-9]*s — 마지막 통과 기록: \[SMOKE PASS\] step one' "$CASE/err.txt" \
  && ! grep -q '진행' "$CASE/out.txt" && ! grep -q '진행' "$(sed -n 's/.*로그: //p' "$CASE/out.txt" | head -1)/summary.txt" \
  && ok "21: 진행은 stderr 에만, 실행 중 작업과 마지막 통과 기록" || fail "21: 진행 출력 — exit $RC — $(cat "$CASE/err.txt") // $(cat "$CASE/out.txt")"

# ---- 22. 프로파일·계획 — --plan 은 실행하지 않는다, 패턴+프로파일·잘못된 -j 는 125, --affected 는 바뀐 파일만(확정 불가면 이유와 함께 전체)
new_case profiles
smoke smoke-one.sh 'touch "$PIDS/one"'; smoke smoke-two.sh 'touch "$PIDS/two"'
cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
(cd "$CASE" && bash tests/run-smokes.sh --plan smoke-one > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q 'smoke-two' <<< "$OUT" && [ ! -e "$CASE/pids/one" ] && ok "22: --plan 은 계획만" || fail "22: --plan — exit $RC — $OUT"
for args in "--quick smoke-one" "-j 0" "-j 00" "--base main" "--quick --full"; do
  (cd "$CASE" && bash tests/run-smokes.sh $args > out.txt 2>&1); RC=$?
  [ "$RC" = 125 ] && [ ! -e "$CASE/pids/one" ] && ok "22: '$args' → 125" || fail "22: '$args' — exit $RC — $(cat "$CASE/out.txt")"
done
printf 'pids/\nout.txt\nerr.txt\n.agent-work/\n' > "$CASE/.gitignore"
git -C "$CASE" init -q -b main && git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm base && git -C "$CASE" branch base || fail "22: 저장소 준비 실패"
affected_plan() { (cd "$CASE" && bash tests/run-smokes.sh --affected --base base --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
affected_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 기준점과 차이가 없다' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: 차이 없음 → 이유와 함께 전체" || fail "22: 차이 없음 — $OUT"
echo '# changed' >> "$CASE/tests/smoke-one.sh"; affected_plan
[ "$RC" = 0 ] && grep -q "실행 프로파일 affected" <<< "$OUT" && grep -q "영향: 기준점: base → $(git -C "$CASE" rev-parse base) (지정한 커밋 그대로)" <<< "$OUT" \
  && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: unstaged 스모크 변경 → 그 스모크만, 기준 SHA 출력" || fail "22: unstaged — $OUT"
git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam one; printf '#!/usr/bin/env bash\n' > "$CASE/tests/smoke-three.sh"; affected_plan
grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-three.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "22: 기본 브랜치에 커밋한 변경 + untracked 새 스모크"|| fail "22: 커밋·untracked — $OUT"
echo '# runner' >> "$CASE/tests/run-smokes.sh"; affected_plan
grep -q '전체로 전환: 실행기·공용 런타임 픽스처 변경: tests/run-smokes.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: 실행기 변경 → 전체" || fail "22: 실행기 — $OUT"
git -C "$CASE" checkout -q -- tests/run-smokes.sh; git -C "$CASE" mv tests/smoke-two.sh tests/smoke-2.sh; affected_plan
grep -q '전체로 전환: 삭제·이름 변경' <<< "$OUT" && ok "22: 이름 변경 → 전체" || fail "22: 이름 변경 — $OUT"
git -C "$CASE" mv tests/smoke-2.sh tests/smoke-two.sh
printf '#!/usr/bin/env bash\nfor f in "$ROOT"/docs/*.md; do :; done\n' > "$CASE/tests/smoke-docs.sh"
git -C "$CASE" add tests/smoke-docs.sh && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm docs-smoke && git -C "$CASE" branch -f base HEAD
mkdir -p "$CASE/docs"; echo '# 새 문서' > "$CASE/docs/guide.md"; affected_plan
grep -q '작업 tests/smoke-docs.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '전체로 전환' <<< "$OUT" \
  && ok "22: docs/ 문서 변경 → 문서를 glob 으로 검사하는 스모크(이름 참조가 없어도)" || fail "22: 문서 변경 — $OUT"
# 참조가 스모크가 아니라 그 스모크가 source 하는 도우미에만 있어도 고른다
printf '# .claude/hooks\n' > "$CASE/tests/hook-fixture.sh"; printf '#!/usr/bin/env bash\nsource tests/hook-fixture.sh\n' > "$CASE/tests/smoke-hooked.sh"
git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm hooked && git -C "$CASE" branch -f base HEAD
mkdir -p "$CASE/.claude/hooks"; echo ':' > "$CASE/.claude/hooks/guard.sh"; affected_plan
grep -q '작업 tests/smoke-hooked.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '전체로 전환' <<< "$OUT" \
  && ok "22: 훅 변경 → 참조가 도우미에만 있는 스모크도" || fail "22: 도우미를 거친 참조 — $OUT"
echo x > "$CASE/unknown.cfg"; affected_plan
grep -q '전체로 전환: 미분류 경로: unknown.cfg' <<< "$OUT" && ok "22: 미분류 경로 → 전체" || fail "22: 미분류 — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh --affected --base no-such-ref --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q '전체로 전환: 기준점을 찾을 수 없다: no-such-ref' <<< "$OUT" && ok "22: 기준점 오류 → 전체" || fail "22: 기준점 오류 — $OUT"
# 갈라진 기준점 — side 는 smoke-two 를, main 은 smoke-one 을 바꾼다. 명시한 --base side 는 그 커밋 자체와 비교해 둘 다 고르고,
# 기본값(origin/HEAD 가 없으면 origin/main = side)은 공통 조상과 비교해 이 브랜치의 smoke-one 만 고른다
git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm wip && fork="$(git -C "$CASE" rev-parse HEAD)" \
  && git -C "$CASE" checkout -q -b side && echo '# side' >> "$CASE/tests/smoke-two.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam side \
  && git -C "$CASE" checkout -q main && echo '# main' >> "$CASE/tests/smoke-one.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam main-one \
  && git -C "$CASE" update-ref refs/remotes/origin/main side || fail "22: 갈라진 기준점 준비 실패"
(cd "$CASE" && bash tests/run-smokes.sh --affected --base side --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q "영향: 기준점: side → $(git -C "$CASE" rev-parse side) (지정한 커밋 그대로)" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ! grep -q '전체로 전환' <<< "$OUT" && ok "22: 명시한 --base(갈라진 브랜치) → 그 커밋과 비교, 양쪽 변경 모두" || fail "22: 명시한 기준점 — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh --affected --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q "영향: 기준점: origin/main → 공통 조상 $fork" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "22: 기본 기준점(origin/main) → 공통 조상과 비교, 이 브랜치 변경만" || fail "22: 기본 기준점 — $OUT"

# ---- 23. 묶음 결과를 파일 집계에 넣지 못하면(집계 잠금 실패) 작업 줄이 다 있어도 그 파일은 MISSING·exit 125 — 성공으로 세지 않는다
new_case shard-lock
shard_smoke smoke-lk.sh 'A | B' 'logs="$(dirname "$(dirname "$SMOKE_CASE_LOG")")"; mkdir -p "$logs/shards/smoke-lk.sh.lock"
if smoke_case A; then smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
run_case SMOKE_LOCK_WAIT_TICKS=3
[ "$RC" = 125 ] && grep -q '^MISSING tests/smoke-lk.sh$' <<< "$OUT" && grep -q '^  · PASS tests/smoke-lk.sh@A ' <<< "$OUT" && grep -q 'MISSING 1$' <<< "$OUT" \
  && ok "23: 묶음은 통과했어도 파일 집계 줄이 없으면 MISSING·exit 125" || fail "23: 집계 누락 — exit $RC — $OUT"

# ---- 24. 구간 잠금 경합 — 순서를 A → 다른 파일(2초) → B 로 정하고(-j 2), A 는 구간 잠금을 6초 쥐었다가 푼 뒤 3초 더 돈다.
#      B 는 잠금을 기다린 뒤 잠금 안에서 잰 시각으로 한도를 받아야 한다 — 기다리는 동안 A 가 쓴 6초를 뺀다.
#      A 가 잠금을 풀고도 도는 중이어야 B 가 A 의 구간을 읽는 시각까지로 세므로 잠금 밖 시각(A 의 2초만 빼 18 안팎)과 갈린다
new_case shard-contend
shard_smoke smoke-ct.sh 'A | B' 'iv="$(dirname "$(dirname "$SMOKE_CASE_LOG")")/shards/smoke-ct.sh.iv"
if smoke_case A; then mkdir "$iv.lock" || exit 1; sleep 6; rmdir "$iv.lock"; sleep 3; smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
smoke smoke-q2.sh 'sleep 2'
mkdir -p "$CASE/.agent-work"; printf 'tests/smoke-ct.sh@A\t30\tPASS\ntests/smoke-q2.sh\t20\tPASS\ntests/smoke-ct.sh@B\t10\tPASS\n' > "$CASE/.agent-work/smoke-timings.tsv"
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
jump_perl() {
  mkdir -p "$CASE/fakebin"
  printf '#!/bin/sh\n[ -e %q ] || exec %q "$@"\n%q "$@" | awk %q\n' "$CASE/pids/jump" "$(command -v perl)" "$(command -v perl)" '{ printf "%.3f", $1 + 100 }' > "$CASE/fakebin/perl"
  chmod +x "$CASE/fakebin/perl"
}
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
REAL_SLEEP="$(command -v sleep)"
new_case shard-endrace; mkdir -p "$CASE/fakebin" "$CASE/.agent-work"
printf '#!/bin/sh\nif [ -e %q ]; then case "$*" in *smoke-er.sh.iv) %q 4;; esac; fi\nexec /bin/ls "$@"\n' "$CASE/pids/slow" "$REAL_SLEEP" > "$CASE/fakebin/ls"; chmod +x "$CASE/fakebin/ls"
shard_smoke smoke-er.sh 'A | B' 'if smoke_case A; then touch "$PIDS/slow"; sleep 3; smoke_case_done A; fi
if smoke_case B; then sleep 2.2; smoke_case_done B; fi'
smoke smoke-ex.sh 'n=0; while [ ! -e "$PIDS/slow" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done'
printf 'tests/smoke-er.sh@A\t30\tPASS\ntests/smoke-ex.sh\t20\tPASS\ntests/smoke-er.sh@B\t10\tPASS\n' > "$CASE/.agent-work/smoke-timings.tsv"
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

# ---- 35. --affected 의 조회 실패는 일부만 읽은 목록으로 고르지 않고 전체로 — git diff·git ls-files 실패, 참조 검색(grep -l)이 마지막 파일을 못 읽고 2,
#      도우미 전이 검색(grep -qF)이 2. smoke-one 은 README.md·helper-b.sh 를, smoke-two 는 README.md·helper-a.sh 를 참조하고 helper-b 는 helper-a 를 source 한다
aff_repo() { # case-name
  new_case "$1"; mkdir -p "$CASE/fakebin"
  smoke smoke-one.sh '# README.md helper-b.sh'; smoke smoke-two.sh '# README.md helper-a.sh'
  cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
  printf '# helper\n' > "$CASE/tests/helper-a.sh"; printf 'source helper-a.sh\n' > "$CASE/tests/helper-b.sh"
  printf 'pids/\nout.txt\nfakebin/\n.agent-work/\n' > "$CASE/.gitignore"; echo readme > "$CASE/README.md"
  git -C "$CASE" init -q -b main && git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm base && git -C "$CASE" branch base \
    || fail "35: 저장소 준비 실패"
}
aff_plan() { (cd "$CASE" && PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh --affected --base base --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
for sub in diff ls-files; do
  aff_repo "aff-git-$sub"; echo '# x' >> "$CASE/tests/smoke-one.sh"; smoke smoke-three.sh ':'
  printf '#!/bin/sh\n[ "$1" = %q ] && { echo "fatal: injected" >&2; exit 128; }\nexec %q "$@"\n' "$sub" "$(command -v git)" > "$CASE/fakebin/git"; chmod +x "$CASE/fakebin/git"
  aff_plan
  [ "$RC" = 0 ] && grep -q "전체로 전환: .*(git $sub exit 128)" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-three.sh' <<< "$OUT" \
    && ok "35: git $sub 실패 → 전체" || fail "35: git $sub 실패 — exit $RC — $OUT"
done
aff_repo aff-grep-l; echo more >> "$CASE/README.md"
printf '#!/usr/bin/env bash\ncase "$1" in -l*) args=("$@"); %q "${args[@]:0:$(($# - 1))}"; exit 2;; esac\nexec %q "$@"\n' "$(command -v grep)" "$(command -v grep)" > "$CASE/fakebin/grep"; chmod +x "$CASE/fakebin/grep"
aff_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 참조 검색 실패(grep 오류): README.md' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
  && ok "35: 참조 검색이 일부 파일을 못 읽음(grep -l exit 2) → 일부 목록이 아니라 전체" || fail "35: grep -l 오류 — exit $RC — $OUT"
aff_repo aff-grep-q; echo '# y' >> "$CASE/tests/helper-a.sh"
printf '#!/usr/bin/env bash\n[ "$1" = -qF ] && exit 2\nexec %q "$@"\n' "$(command -v grep)" > "$CASE/fakebin/grep"; chmod +x "$CASE/fakebin/grep"
aff_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 참조 검색 실패(grep 오류): tests/' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
  && ok "35: 도우미 전이 검색 오류(grep -qF exit 2) → helper-b 를 놓친 채 고르지 않고 전체" || fail "35: grep -qF 오류 — exit $RC — $OUT"

REAL_SORT="$(command -v sort)"
fake_tool() { # name script-body — fakebin 에 둔다(PATH 앞에 붙여 실행)
  mkdir -p "$CASE/fakebin"; printf '#!/usr/bin/env bash\n%s\n' "$2" > "$CASE/fakebin/$1"; chmod +x "$CASE/fakebin/$1"
}
run_fake() { # env-assignments... — fakebin 을 PATH 앞에 두고 -j 1 로 실행. 결과: RC, OUT
  (cd "$CASE" && env PATH="$CASE/fakebin:$PATH" SMOKE_PROGRESS_SEC=0 "$@" bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
}
# ---- 36. 작업 집합은 실행 순서를 정하기 전에 확정한다 — 순서 정렬(sort -k1,1nr)이 첫 줄만 내고 실패하거나(exit 2) 실패 없이 줄을 빠뜨려도(exit 0)
#      알리고 계획 순서로 둘 다 돈다(A 통과·B 실패 → exit 1). 누락 대조도 작업 집합 기준이라 줄어든 순서 목록이 B 를 감추지 못한다
for mode in fail drop; do
  new_case "order-$mode"
  fake_tool sort "case \"\$*\" in *-k1,1nr*) $(printf %q "$REAL_SORT") \"\$@\" | head -n 1; [ $mode = drop ] || exit 2; exit 0;; esac
exec $(printf %q "$REAL_SORT") \"\$@\""
  smoke smoke-oa.sh 'touch "$PIDS/ran-a"'; smoke smoke-ob.sh 'touch "$PIDS/ran-b"; exit 1'
  run_fake
  [ "$RC" = 1 ] && [ -e "$CASE/pids/ran-a" ] && [ -e "$CASE/pids/ran-b" ] && grep -q '실행 순서를 정하지 못했다' <<< "$OUT" && grep -q '^FAIL tests/smoke-ob.sh ' <<< "$OUT" \
    && grep -q 'MISSING 0$' <<< "$OUT" && ok "36: 순서 정렬 $mode → 계획 순서로 둘 다 실행, B 실패·exit 1" || fail "36: 순서 정렬 $mode — exit $RC — $OUT"
done

# ---- 37. 판정의 목록 대조는 두 목록을 모두 읽은 뒤에만 비교한다
#      a: 사례 기록 A·A(중복)를 읽는 sort 가 첫 줄만 내고 실패 → 기대 A 와 같아 보여도 INCONCLUSIVE·exit 125
new_case cases-got
fake_tool sort "case \"\${1:-}\" in */cases/smoke-cg.sh@A) head -n 1 \"\$1\"; exit 2;; esac
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cg.sh 'A | B' 'if smoke_case A; then smoke_case_done A; smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && grep -q '^  · FAIL tests/smoke-cg.sh@A [0-9]*s INCONCLUSIVE(cases: 기록을 읽지 못했다)$' <<< "$OUT" && grep -q '^FAIL tests/smoke-cg.sh [0-9]*s INCONCLUSIVE(' <<< "$OUT" \
  && ok "37a: 사례 기록을 읽는 sort 가 일부만 내고 실패 → 중복 A 를 통과로 세지 않음·exit 125" || fail "37a: 기록 읽기 실패 — exit $RC — $OUT"
#      b: 기대 목록을 만드는 sort 가 기록(B·B)과 같은 값을 내고 실패 → INCONCLUSIVE·exit 125(다른 묶음 A 는 통과)
new_case cases-want
fake_tool sort "if [ \"\$#\" = 0 ]; then in=\"\$(cat)\"; [ -n \"\$in\" ] || exit 0
  if [ \"\$in\" = B ]; then printf 'B\nB\n'; exit 2; fi
  printf '%s\n' \"\$in\" | $(printf %q "$REAL_SORT"); exit \$?; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cw.sh 'A | B' 'if smoke_case A; then smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && grep -q '^  · FAIL tests/smoke-cw.sh@B [0-9]*s INCONCLUSIVE(cases: 기록을 읽지 못했다)$' <<< "$OUT" && grep -q '^  · PASS tests/smoke-cw.sh@A ' <<< "$OUT" \
  && ok "37b: 기대 목록 생성이 실패 → 같은 값이어도 비교하지 않고 INCONCLUSIVE·exit 125" || fail "37b: 기대 목록 실패 — exit $RC — $OUT"
#      c: 구간 이름 대조 — A 가 이름 목록에 없는 기록(zzz)을 끼워 넣고, 이름을 정렬하는 sort 가 그 기록을 빼고 실패 → B 는 시작하지 않고 INCONCLUSIVE·exit 125
new_case names-sort
fake_tool sort "if [ \"\$#\" = 0 ] && [ -e $(printf %q "$CASE/pids/arm") ]; then in=\"\$(cat)\"
  case \"\$in\" in *zzz*) printf '%s\n' \"\$in\" | grep -vx zzz | $(printf %q "$REAL_SORT"); exit 2;; esac
  printf '%s\n' \"\$in\" | $(printf %q "$REAL_SORT"); exit \$?; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cn.sh 'A | B' 'logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"
if smoke_case A; then echo - > "$logs/shards/smoke-cn.sh.iv/zzz"; touch "$PIDS/arm"; smoke_case_done A; fi
if smoke_case B; then touch "$PIDS/ran-b"; smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/ran-b" ] && grep -q '^  · FAIL tests/smoke-cn.sh@B [0-9]*s INCONCLUSIVE(묶음 구간 읽기 실패(이름 목록))$' <<< "$OUT" \
  && ok "37c: 이름 목록 정렬 실패 → 끼어든 기록을 놓친 채 뒤 묶음을 시작하지 않음·exit 125" || fail "37c: 이름 대조 — exit $RC — $OUT"

# ---- 38. 계획·집계의 계산 실패는 확정하지 않는다
#      a: 묶음 선언을 읽는 awk 가 실패 → 실행 전 125, 아무것도 시작하지 않음
new_case decl-read
fake_tool awk "case \"\$*\" in *smoke-shards*) exit 2;; esac
exec $(printf %q "$(command -v awk)") \"\$@\""
shard_smoke smoke-dr.sh 'A | B' 'touch "$PIDS/ran"; for c in A B; do smoke_case $c && smoke_case_done $c; done'
run_fake
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/ran" ] && grep -q '선언을 읽지 못했다' <<< "$OUT" && ok "38a: 묶음 선언 읽기 실패 → 실행 전 125" || fail "38a: 선언 읽기 — exit $RC — $OUT"
#      b: 결과 줄 중복 — 스모크가 자기 작업 줄을 하나 더 쓰고, 정렬(sort)이 중복을 지우고 실패해도 DUPLICATE·exit 125
new_case dup-agg
fake_tool sort "if [ \"\$#\" = 0 ]; then $(printf %q "$REAL_SORT") -u; exit 2; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
smoke smoke-dd.sh 'logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"; printf "PASS tests/smoke-dd.sh 0s\n" >> "$logs/jobs.txt"'
run_fake
[ "$RC" = 125 ] && grep -q '^DUPLICATE tests/smoke-dd.sh$' <<< "$OUT" && ok "38b: 결과 줄 중복은 정렬 실패와 무관하게 DUPLICATE·exit 125" || fail "38b: 중복 집계 — exit $RC — $OUT"

# ---- 39. 시간 초과 판정은 표식 파일에 기대지 않는다 — 스모크가 로그 디렉터리를 0555 로 바꿔 <작업>.timeout 을 만들 수 없게 해도 TIMEOUT·exit 124,
#      작업마다 한 번씩 센다. a: 감시자가 마감에 도달(TERM 에 exit 0 하는 스모크), b: 스스로 끝났지만 끝 시각이 마감을 넘음(32b 의 시계 점프).
#      묶음(A | B, -j 1)은 A 가 한도를 다 써 B 는 시작하지 않는다(한도 소진도 표식 없이 TIMEOUT)
LOCK_LOGS='logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"; [ -f "$logs/jobs.txt" ] && chmod 0555 "$logs" || exit 9'
marker_case() { # label expect-lines expect-count
  local lg; lg="$(logs_of)"; [ -z "$lg" ] || chmod u+w "$lg"
  if [ "$(id -u)" = 0 ]; then ok "39$1: root 라 표식 쓰기 실패를 만들 수 없어 건너뜀"; return 0; fi
  [ "$RC" = 124 ] && [ "$(grep -c "$2" <<< "$OUT")" = "$3" ] && grep -q "TIMEOUT $3 /" <<< "$OUT" && [ -z "$(find "$lg" -maxdepth 1 -name '*.timeout' 2>/dev/null)" ] \
    && ok "39$1: 표식을 못 써도 TIMEOUT·exit 124(작업 $3개, 한 번씩)" || fail "39$1: 표식 쓰기 실패 — exit $RC — $OUT"
}
new_case marker-dog-file
smoke smoke-md.sh "trap 'exit 0' TERM; $LOCK_LOGS; $REAL_SLEEP 4 & wait \$!"
run_fake SMOKE_TIMEOUT_SEC=1
marker_case a-file '^FAIL tests/smoke-md.sh [0-9]*s TIMEOUT(1s)$' 1
new_case marker-dog-shard
shard_smoke smoke-ms.sh 'A | B' "trap 'exit 0' TERM
if smoke_case A; then $LOCK_LOGS; $REAL_SLEEP 4 & wait \$!; fi
if smoke_case B; then touch \"\$PIDS/ran-b\"; fi"
run_fake SMOKE_TIMEOUT_SEC=1
[ ! -e "$CASE/pids/ran-b" ] || fail "39a-shard: 한도를 다 쓴 뒤 B 가 시작됨"
marker_case a-shard '^  · FAIL tests/smoke-ms.sh@[AB] [0-9]*s TIMEOUT(1s)$' 2
new_case marker-jump-file; jump_perl
smoke smoke-mj.sh "sleep 1; $LOCK_LOGS; touch \"\$PIDS/jump\""
run_fake SMOKE_TIMEOUT_SEC=5
marker_case b-file '^FAIL tests/smoke-mj.sh [0-9]*s TIMEOUT(5s)$' 1
new_case marker-jump-shard; jump_perl
shard_smoke smoke-mk.sh 'A | B' "if smoke_case A; then sleep 1; $LOCK_LOGS; touch \"\$PIDS/jump\"; smoke_case_done A; fi
if smoke_case B; then touch \"\$PIDS/ran-b\"; smoke_case_done B; fi"
run_fake SMOKE_TIMEOUT_SEC=5
[ ! -e "$CASE/pids/ran-b" ] || fail "39b-shard: 한도를 다 쓴 뒤 B 가 시작됨"
marker_case b-shard '^  · FAIL tests/smoke-mk.sh@[AB] [0-9]*s TIMEOUT(5s)$' 2

# ---- 40. 감시자가 자기 pid 를 게시하지 못하고 게시 실패 표식도 쓰지 못하면(mv 실패 + 로그 디렉터리 0555) 감시자의 종료 코드로 알아
#      결과를 확정하지 않는다 — 감시자가 끝낸 스모크가 TERM 에 exit 0 해도 통과가 아니라 MISSING·exit 125
#      감시자의 게시는 스모크가 TERM 처리기를 건 뒤에 실패시킨다(그 전에 TERM 을 받으면 exit 143 이라 게시 실패와 무관하게 INCONCLUSIVE 다)
new_case dog-unowned
fake_tool mv "case \"\${3:-}\" in *.dog) n=0; while [ ! -e $(printf %q "$CASE/pids/ready") ] && [ \$n -lt 100 ]; do $REAL_SLEEP 0.05; n=\$((n + 1)); done
  chmod 0555 \"\${3%/pgids/*}\"; exit 1;; esac
exec /bin/mv \"\$@\""
smoke smoke-du.sh "trap 'exit 0' TERM; touch \"\$PIDS/ready\"; $REAL_SLEEP 5 & wait \$!"
run_fake
lg="$(logs_of)"; [ -z "$lg" ] || chmod u+w "$lg"
if [ "$(id -u)" = 0 ]; then ok "40: root 라 표식 쓰기 실패를 만들 수 없어 건너뜀"
else
  [ "$RC" = 125 ] && grep -q '^MISSING tests/smoke-du.sh$' <<< "$OUT" && ! grep -q '^PASS tests/smoke-du.sh' <<< "$OUT" \
    && ok "40: 감시자 게시 실패(표식 없음) → MISSING·exit 125" || fail "40: 감시자 게시 실패 — exit $RC — $OUT"
fi

# ---- 41. --affected 의 기본 기준점 — origin/HEAD 가 trunk 를 가리키고 main 은 smoke-two 를 바꾼 다음 커밋, 작업 트리는 smoke-one 을 바꿨다.
#      심볼릭(trunk)·심볼릭 아닌 ref(trunk 커밋)는 그 기준으로 둘 다, 없으면 origin/main 으로 smoke-one 만, 읽지 못함(0000)·손상·끊긴 심볼릭은 전체
aff_repo aff-head
git -C "$CASE" update-ref refs/remotes/origin/trunk HEAD && git -C "$CASE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk \
  && echo '# two' >> "$CASE/tests/smoke-two.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam two && git -C "$CASE" update-ref refs/remotes/origin/main HEAD \
  && echo '# one' >> "$CASE/tests/smoke-one.sh" || fail "41: 저장소 준비 실패"
head_plan() { (cd "$CASE" && bash tests/run-smokes.sh --affected --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
both() { grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT"; }
head_plan
[ "$RC" = 0 ] && both && grep -q '기준점: origin/trunk → 공통 조상' <<< "$OUT" && ok "41: 심볼릭 origin/HEAD → trunk 기준, 둘 다" || fail "41: 심볼릭 — $OUT"
ref="$CASE/.git/refs/remotes/origin/HEAD"
if [ ! -f "$ref" ]; then ok "41: files 참조 저장소가 아니라 권한·손상 사례를 건너뜀"
else
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$ref"; head_plan; chmod 644 "$ref"
    [ "$RC" = 0 ] && both && grep -q '전체로 전환: 기본 기준점 origin/HEAD 를 읽지 못했다(git symbolic-ref exit ' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
      && ok "41: origin/HEAD 를 읽지 못함 → origin/main 으로 바꾸지 않고 전체" || fail "41: 권한 오류 — $OUT"
  fi
  cp "$ref" "$CASE/pids/head.bak"; echo garbage > "$ref"; head_plan; cp "$CASE/pids/head.bak" "$ref"
  [ "$RC" = 0 ] && grep -q '전체로 전환: 기본 기준점 origin/HEAD 를 읽지 못했다' <<< "$OUT" && ok "41: 손상된 origin/HEAD → 전체" || fail "41: 손상 — $OUT"
fi
git -C "$CASE" update-ref --no-deref refs/remotes/origin/HEAD "$(git -C "$CASE" rev-parse origin/trunk)"; head_plan
[ "$RC" = 0 ] && both && grep -q '기준점: origin/HEAD → 공통 조상' <<< "$OUT" && ok "41: 심볼릭이 아닌 origin/HEAD → 그 커밋 기준, 둘 다" || fail "41: 심볼릭 아님 — $OUT"
git -C "$CASE" update-ref -d --no-deref refs/remotes/origin/HEAD; head_plan
[ "$RC" = 0 ] && grep -q '기준점: origin/main → 공통 조상' <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "41: origin/HEAD 없음 → origin/main 기준, smoke-one 만" || fail "41: 없음 — $OUT"
git -C "$CASE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone; head_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 기준점을 찾을 수 없다: origin/gone' <<< "$OUT" && ok "41: 끊긴 심볼릭 origin/HEAD → 전체" || fail "41: 끊긴 심볼릭 — $OUT"

# 원격 기준은 첫 커밋, 같은 이름의 로컬 브랜치·태그는 두 번째 커밋이다. 짧은 이름을 다시 조회하면 smoke-two가 빠진다.
git -C "$CASE" update-ref --no-deref refs/remotes/origin/HEAD "$(
  git -C "$CASE" rev-parse refs/remotes/origin/trunk
)" && git -C "$CASE" update-ref refs/heads/origin/HEAD HEAD || fail "41: 직접 참조 대조 준비 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 affected' <<< "$OUT" && ok "41: 원격 HEAD 직접 참조를 같은 이름의 로컬 브랜치보다 우선" || fail "41: 직접 참조 이름 충돌 — $OUT"
# origin/main은 두 번째 커밋이다. 원격 HEAD 조회가 실패하면 그쪽으로 대체하지 않는다.
fake_tool git "if [ \"\$*\" = 'rev-parse --verify -q refs/remotes/origin/HEAD' ]; then exit 128; fi
exec $(printf %q "$(command -v git)") \"\$@\""
PATH="$CASE/fakebin:$PATH" head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 full' <<< "$OUT" && grep -q 'git rev-parse exit 128' <<< "$OUT" \
  && ok "41: 직접 참조 확인 오류 → 전체" || fail "41: 직접 참조 확인 오류 — $OUT"
git -C "$CASE" update-ref --no-deref -d refs/remotes/origin/HEAD &&
  git -C "$CASE" update-ref refs/remotes/origin/main "$(git -C "$CASE" rev-parse refs/remotes/origin/trunk)" &&
  git -C "$CASE" update-ref refs/tags/origin/main HEAD || fail "41: 대체 기준 대조 준비 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 affected' <<< "$OUT" && ok "41: 원격 main을 같은 이름의 태그보다 우선" || fail "41: 대체 기준 이름 충돌 — $OUT"
git -C "$CASE" update-ref -d refs/remotes/origin/main || fail "41: 원격 main 제거 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 full' <<< "$OUT" && ok "41: 원격 기준 없이 로컬 이름만 있으면 전체" || fail "41: 원격 기준 없음 — $OUT"

# ---- 42. 실제 스모크의 사례 선언 — native-continuation 의 C11 은 C10 과 한 본문이라 같은 묶음으로 고를 수 있다
new_case real-shards
cp "$(dirname "$SRC")/smoke-native-continuation.sh" "$(dirname "$SRC")/case-select.sh" "$CASE/tests/"
for c in C10 C11; do
  (cd "$CASE" && bash tests/run-smokes.sh --plan "smoke-native-continuation:$c" > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  [ "$RC" = 0 ] && grep -qx '  작업 tests/smoke-native-continuation.sh@C8+C9+C10+C11' <<< "$OUT" && ok "42: $c 선택 → C10·C11 묶음" || fail "42: $c 선택 — exit $RC — $OUT"
done

# ---- 43. 엄격한 선택자 — safety 사례는 smoke-change.sh 에만 있고, 'smoke-change' 는 smoke-change-txn.sh 의 이름에도 들어 있다
new_case strict
shard_smoke smoke-change.sh 'safety | rest' 'if smoke_case safety; then touch "$PIDS/ran-safety"; smoke_case_done safety; fi
if smoke_case rest; then touch "$PIDS/ran-rest"; smoke_case_done rest; fi'
smoke smoke-change-txn.sh 'touch "$PIDS/ran-txn"'; smoke smoke-plain.sh 'touch "$PIDS/ran-plain"'
strict() { (cd "$CASE" && bash tests/run-smokes.sh --strict-selectors "$@" > out.txt 2> err.txt); RC=$?; OUT="$(cat "$CASE/out.txt" "$CASE/err.txt")"; }
strict_plan() { strict --plan --json "$@"; PLAN="$(cat "$CASE/out.txt")"; }
nothing_ran() { [ -z "$(ls "$CASE/pids")" ]; }
strict smoke-change:safety
[ "$RC" = 125 ] && nothing_ran && grep -q 'tests/smoke-change.sh:safety' <<< "$OUT" && ok "43: 부분 이름 smoke-change:safety → 125, 정확한 표기를 알려 주고 실행 안 함" || fail "43: 부분 이름 — exit $RC — $OUT"
strict_plan smoke-change:safety
[ "$RC" = 125 ] && jq -e '.jobs == [] and (.errors | length) == 1 and .errors[0].code == "NOT_EXACT" and .errors[0].selector == "smoke-change:safety" and (.errors[0].candidates | index("tests/smoke-change.sh:safety") != null)' <<< "$PLAN" > /dev/null \
  && ok "43: 계획도 같은 진단(NOT_EXACT)" || fail "43: 계획 진단 — exit $RC — $PLAN"
strict_plan tests/smoke-change.sh:safety
[ "$RC" = 0 ] && jq -e '[.jobs[].id] == ["tests/smoke-change.sh@safety"] and .errors == [] and .strict == true' <<< "$PLAN" > /dev/null && nothing_ran && ok "43: 정확한 경로 → 그 묶음 하나, 계획은 실행하지 않음" || fail "43: 정확한 경로 계획 — exit $RC — $PLAN"
strict tests/smoke-change.sh:safety
[ "$RC" = 0 ] && [ "$(ls "$CASE/pids")" = ran-safety ] && ok "43: 실행도 safety 묶음만(txn·rest 미실행)" || fail "43: 정확한 경로 실행 — exit $RC, $(ls "$CASE/pids") — $OUT"
jq -e '.caller == null' "$(logs_of)/run.json" > /dev/null || fail "43: 직접 돌린 실행의 caller 가 null 이 아님"
new_case strict-caller
smoke smoke-caller.sh 'printf "%s" "${FEATURE_TEST_RUN-unset}" > "$PIDS/caller"'
FEATURE_TEST_RUN=runner:units/01/targeted-test-01.log strict smoke-caller.sh
[ "$RC" = 0 ] && [ "$(cat "$CASE/pids/caller")" = unset ] && jq -e '.caller == "runner:units/01/targeted-test-01.log"' "$(logs_of)/plan.json" > /dev/null && jq -e '.caller == "runner:units/01/targeted-test-01.log"' "$(logs_of)/run.json" > /dev/null \
  && ok "43: 부른 쪽은 plan.json·run.json 에 남고 스모크에는 전달되지 않음" || fail "43: caller 기록 — exit $RC — $OUT"
smoke smoke-bad.sh "$FAIL_BODY"; strict smoke-bad.sh smoke-caller.sh
[ "$RC" = 1 ] && grep -qF 'bash tests/run-smokes.sh --strict-selectors tests/smoke-bad.sh' <<< "$OUT" && grep -q '^실패 종류: \[일반 실패\] tests/smoke-bad.sh$' <<< "$OUT" \
  && ok "43: 실패한 작업의 재현 명령은 정확한 선택자, 끝에 실패 종류" || fail "43: 재현 명령·실패 종류 — exit $RC — $OUT"
CASE="$WORK/strict"; rm -f "$CASE/pids"/*
strict_plan tests/smoke-change.sh:safety smoke-change.sh:safety tests/smoke-plain.sh
[ "$RC" = 0 ] && jq -e '([.jobs[].id] | sort) == ["tests/smoke-change.sh@safety", "tests/smoke-plain.sh"]' <<< "$PLAN" > /dev/null && ok "43: 같은 작업을 두 번 골라도 한 번" || fail "43: 중복 선택자 — exit $RC — $PLAN"
strict tests/smoke-plain.sh smoke-nope tests/smoke-plain.sh:x tests/smoke-change.sh:nope tests/smoke-change.sh:
[ "$RC" = 125 ] && nothing_ran && ok "43: 정상 선택자와 섞여도 아무것도 실행하지 않음" || fail "43: 혼합 — exit $RC, $(ls "$CASE/pids") — $OUT"
strict_plan tests/smoke-plain.sh smoke-nope tests/smoke-plain.sh:x tests/smoke-change.sh:nope tests/smoke-change.sh:
[ "$RC" = 125 ] && jq -e '[.errors[] | [.selector, .code]] == [["smoke-nope","NO_MATCH"],["tests/smoke-plain.sh:x","CASE_NOT_SPLIT"],["tests/smoke-change.sh:nope","CASE_NOT_FOUND"],["tests/smoke-change.sh:","EMPTY_CASE"]]' <<< "$PLAN" > /dev/null \
  && ok "43: 잘못된 선택자를 모두 모아 원인별로 알림" || fail "43: 진단 목록 — exit $RC — $PLAN"
strict_plan; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["NO_SELECTORS"]' <<< "$PLAN" > /dev/null && ok "43: 선택자 없는 엄격 실행 → 125" || fail "43: 선택자 없음 — exit $RC — $PLAN"
strict_plan --bogus tests/smoke-plain.sh; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["OPTION_INVALID"]' <<< "$PLAN" > /dev/null && ok "43: 알 수 없는 옵션 → 125, JSON 진단" || fail "43: 옵션 오류 — exit $RC — $PLAN"
strict_plan 'tests/smoke-change.sh:safety rest'; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["INVALID"]' <<< "$PLAN" > /dev/null && ok "43: 공백으로 이은 사례 → 125" || fail "43: 공백 사례 — exit $RC — $PLAN"
strict 'smoke-plain.sh; touch pids/injected'
[ "$RC" = 125 ] && nothing_ran && ok "43: 셸 문자가 든 선택자를 해석하지 않음" || fail "43: 셸 문자 — exit $RC, $(ls "$CASE/pids") — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh smoke-change:rest > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 1 ] && nothing_ran && grep -q '사례 선택 실패' <<< "$OUT" && ok "43: 엄격하지 않은 실행의 거부(exit 1)는 그대로" || fail "43: 기존 거부 — exit $RC — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh smoke-change > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && [ -e "$CASE/pids/ran-txn" ] && [ -e "$CASE/pids/ran-rest" ] && [ ! -e "$CASE/pids/ran-plain" ] && ok "43: 엄격하지 않은 부분 이름은 종전대로 둘 다 실행" || fail "43: 기존 부분 이름 — exit $RC — $OUT"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-run-smokes: 모두 통과"
