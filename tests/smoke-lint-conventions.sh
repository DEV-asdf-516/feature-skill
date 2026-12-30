#!/usr/bin/env bash
# =============================================================
# 스모크: 컨벤션 린트(tests/lint-conventions.sh)의 줄 수·작업 시간 판정과 run-smokes.sh 연결 — 모델 호출 없음
# 파일 경로: tests/smoke-lint-conventions.sh
# 사용법: bash tests/smoke-lint-conventions.sh   (어디서든 실행 가능)
#
# 사례마다 임시 git 저장소에 린트 사본을 두고 그 사본을 실행한다(원본 저장소는 건드리지 않는다).
#   L. 줄 수: 한도 이하 / 목록에 없는 초과 / 목록의 기록과 같음·그 아래 / 기록보다 늘어남 / 한도 안으로 들어옴 / 대상이 아닌 목록 항목
#      제외 트리·대상이 아닌 확장자·gitignore 는 세지 않고, 추적하지 않는 새 파일은 센다. 대상 확장자 전부, 위반 여러 건은 모두 보고
#   M. 면제 목록 형식 오류(모르는 종류·필드 수·정수가 아닌 기록·중복)·목록 없음·git 저장소 아님·잘못된 인자 → 125, 위반 줄 없음
#   T. 작업 시간(CPU = 사용자+시스템): 한도 초과(목록에 없음 1, 있음 0) / 경계(300 은 통과) / 벽시계만 긴 작업 0 / 목록에만 있고 빠른 작업 0 /
#      lines 항목은 시간 면제가 아님 / 읽을 수 없거나 CPU 시간이 없는 run.json 125
#   W. 실행기 연결: 줄 수 위반·목록 오류 → 스모크를 시작하지 않고 1·125 / 통과 → 0 / 시간 위반 → 0 이 1 로(run.json 의 exit_code 포함), 면제하면 0 /
#      시간 초과(124)는 그대로 / 린트 없는 트리 → 건너뛴 사실을 적고 0
# 실행기 사본은 바깥 실행의 런타임(FEATURE_SMOKE_RUNTIME_DIR — tests/runtime-fixture.sh)을 물려받아 빌드하지 않는다.
# =============================================================
set -u
TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TESTS/runtime-fixture.sh"
source "$TESTS/runner-copy-fixture.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-lint-conventions-XXXXXX")"
unset SMOKE_TIMEOUT_SEC
fails=0
T=$'\t'
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
ok() { echo "ok: $*"; }

new_repo() { # name — 결과: REPO(린트 사본과 빈 면제 목록이 있는 git 저장소)
  REPO="$WORK/$1"
  mkdir -p "$REPO/tests" && cp "$TESTS/lint-conventions.sh" "$REPO/tests/" && : > "$REPO/tests/lint-conventions.exempt" \
    && git -C "$REPO" init -q || { echo "FAIL: 픽스처 저장소를 만들지 못했다: $1" >&2; exit 1; }
}
file_lines() { # path count
  mkdir -p "$(dirname "$REPO/$1")" && awk -v n="$2" 'BEGIN { for (i = 0; i < n; i++) print "x" }' > "$REPO/$1"
}
exempt() { printf '%s\n' "$@" > "$REPO/tests/lint-conventions.exempt"; }
lint() { # 인자... — 결과: RC, OUT(stdout), ERR(stderr)
  OUT="$(bash "$REPO/tests/lint-conventions.sh" "$@" 2> "$WORK/err.txt")"; RC=$?
  ERR="$(cat "$WORK/err.txt")"
}
expect() { # 이름 기대-RC [OUT 에 있어야 할 문자열...]
  local name="$1" rc="$2" want; shift 2
  [ "$RC" = "$rc" ] || { fail "$name: exit $RC (기대 $rc) — $OUT $ERR"; return; }
  for want in "$@"; do
    grep -qF -- "$want" <<< "$OUT" || { fail "$name: 출력에 '$want' 없음 — $OUT"; return; }
  done
  ok "$name"
}
violations() { grep -c '^LINT ' <<< "$OUT"; }

# ---- L. 줄 수 ----
new_repo lines
file_lines src/a.sh 1000; git -C "$REPO" add src/a.sh
lint; expect "L1: 한도와 같은 줄 수는 통과" 0 "줄 수 위반 없음"
file_lines src/a.sh 1001
lint; expect "L2: 목록에 없는 초과" 1 "LINT lines src/a.sh: 1001줄 — 한도 1000줄을 넘는다"
exempt "# 주석" "" "lines${T}src/a.sh${T}1200"
file_lines src/a.sh 1200
lint; expect "L3: 기록과 같은 줄 수(주석·빈 줄은 건너뜀)" 0
file_lines src/a.sh 1100
lint; expect "L4: 한도와 기록 사이" 0
file_lines src/a.sh 1201
lint; expect "L5: 기록보다 늘어남" 1 "LINT lines src/a.sh: 1201줄 — 면제 목록의 기록(1200줄)보다 늘었다"
file_lines src/a.sh 1000
lint; expect "L6: 한도 안으로 들어온 목록 항목" 1 "LINT lines src/a.sh: 1000줄 — 한도 안이다" "이 줄을 지운다"
rm "$REPO/src/a.sh"
lint; expect "L7: 파일이 없는 목록 항목" 1 "LINT lines src/a.sh: 면제 목록에 있지만 검사 대상 파일이 아니다"

new_repo scope
file_lines tests/reference-js/v1/big.mjs 2000
file_lines tests/reviewer-cases/case-1/base/big.sh 2000
file_lines docs/big.md 2000
file_lines Cargo.lock 2000
printf 'gen/\n' > "$REPO/.gitignore"
file_lines gen/big.sh 2000
lint; expect "L8: 제외 트리·대상이 아닌 확장자·gitignore 는 세지 않음" 0
exempt "lines${T}tests/reference-js/v1/big.mjs${T}2000" "lines${T}docs/big.md${T}2000"
lint; expect "L9: 검사 대상이 아닌 경로의 목록 항목" 1 "LINT lines docs/big.md: 면제 목록에 있지만" "LINT lines tests/reference-js/v1/big.mjs: 면제 목록에 있지만"
exempt
for ext in sh rs py mjs js ts tsx jq; do file_lines "src/new.$ext" 1001; done
lint; expect "L10: 추적하지 않는 새 파일·대상 확장자 전부" 1 "src/new.sh" "src/new.rs" "src/new.py" "src/new.mjs" "src/new.js" "src/new.ts" "src/new.tsx" "src/new.jq"
[ "$(violations)" = 8 ] && ok "L10: 위반 8건을 모두 보고" || fail "L10: 위반 수 $(violations) — $OUT"
[ "$(grep '^LINT ' <<< "$OUT")" = "$(grep '^LINT ' <<< "$OUT" | LC_ALL=C sort)" ] && ok "L10: 위반 줄은 정렬된 순서" || fail "L10: 정렬되지 않음 — $OUT"

# ---- M. 판정 불가 ----
new_repo malformed
file_lines src/a.sh 1001
check_malformed() { # 이름 목록-줄...
  local name="$1"; shift
  exempt "$@"; lint
  [ "$RC" = 125 ] && [ -z "$OUT" ] && [ -n "$ERR" ] && ok "M: $name → 125·위반 줄 없음" || fail "M: $name — exit $RC — $OUT — $ERR"
}
check_malformed "모르는 종류" "sleep${T}src/a.sh"
check_malformed "lines 의 필드 수" "lines${T}src/a.sh"
check_malformed "정수가 아닌 기록" "lines${T}src/a.sh${T}12x"
check_malformed "time 의 필드 수" "time${T}tests/smoke-a.sh${T}300"
check_malformed "빈 대상" "time${T}"
check_malformed "중복 항목" "lines${T}src/a.sh${T}1200" "lines${T}src/a.sh${T}1300"
check_malformed "공백으로 구분한 줄" "lines src/a.sh 1200"
exempt; lint a b c; [ "$RC" = 125 ] && ok "M: 잘못된 인자 → 125" || fail "M: 잘못된 인자 — exit $RC"
lint --times; [ "$RC" = 125 ] && ok "M: --times 에 파일 없음 → 125" || fail "M: --times 인자 — exit $RC"
rm "$REPO/tests/lint-conventions.exempt"; lint
[ "$RC" = 125 ] && [ -z "$OUT" ] && ok "M: 면제 목록 없음 → 125" || fail "M: 면제 목록 없음 — exit $RC — $OUT"
REPO="$WORK/nogit"; mkdir -p "$REPO/tests" && cp "$TESTS/lint-conventions.sh" "$REPO/tests/" && : > "$REPO/tests/lint-conventions.exempt"
GIT_CEILING_DIRECTORIES="$WORK" lint
[ "$RC" = 125 ] && [ -z "$OUT" ] && ok "M: git 저장소가 아님 → 125" || fail "M: git 저장소 아님 — exit $RC — $OUT"

# ---- T. 작업 시간 ----
new_repo times
run_json() { printf '%s' "$1" > "$WORK/run.json"; lint --times "$WORK/run.json"; }
job() { printf '{"id":"%s","sec":%s,"user_cpu_sec":%s,"sys_cpu_sec":%s}' "$@"; }   # id wall user sys
run_json "{\"jobs\":[$(job tests/smoke-a.sh 300 250 50),$(job tests/smoke-b.sh@C1+C2 900 10 2.5)]}"
expect "T1: 한도와 같은 CPU 시간·벽시계만 긴 작업은 통과" 0 "작업 시간 위반 없음"
run_json "{\"jobs\":[$(job tests/smoke-a.sh 10 250 50.5),$(job tests/smoke-b.sh@C1+C2 40 400 12.9),$(job tests/smoke-c.sh 3 1 1)]}"
expect "T2: 목록에 없는 초과(파일·묶음, 사용자+시스템 합)" 1 "LINT time tests/smoke-a.sh: CPU 300초 — 한도 300초를 넘는다" "LINT time tests/smoke-b.sh@C1+C2: CPU 412초"
[ "$(violations)" = 2 ] && ok "T2: 빠른 작업은 보고하지 않음" || fail "T2: 위반 수 $(violations) — $OUT"
exempt "time${T}tests/smoke-a.sh" "time${T}tests/smoke-b.sh@C1+C2" "time${T}tests/smoke-fast.sh"
lint --times "$WORK/run.json"; expect "T3: 목록에 있는 초과·목록에만 있는 작업" 0
exempt "time${T}tests/smoke-b.sh@C1+C2" "lines${T}tests/smoke-a.sh${T}1200"
lint --times "$WORK/run.json"; expect "T4: lines 항목은 시간 면제가 아님" 1 "LINT time tests/smoke-a.sh"
[ "$(violations)" = 1 ] && ok "T4: 면제한 묶음은 보고하지 않음" || fail "T4: 위반 수 $(violations) — $OUT"
check_unreadable() { # 이름 run.json-내용
  run_json "$2"
  [ "$RC" = 125 ] && [ -z "$OUT" ] && [ -n "$ERR" ] && ok "T5: $1 → 125" || fail "T5: $1 — exit $RC — $OUT — $ERR"
}
check_unreadable "JSON 이 아님" 'not json'
check_unreadable "jobs 배열 없음" '{"wall_sec":1}'
check_unreadable "빈 파일" ''
check_unreadable "CPU 시간이 없는 작업" '{"jobs":[{"id":"tests/smoke-a.sh","sec":900}]}'
check_unreadable "숫자가 아닌 CPU 시간" '{"jobs":[{"id":"tests/smoke-a.sh","sec":1,"user_cpu_sec":"400","sys_cpu_sec":0}]}'
lint --times "$WORK/absent.json"; [ "$RC" = 125 ] && [ -z "$OUT" ] && ok "T5: 없는 파일 → 125" || fail "T5: 없는 파일 — exit $RC — $OUT"

# ---- W. 실행기 연결 ----
new_runner() { # name — 린트·실행기 사본과 통과하는 스모크 하나
  new_repo "$1"; copy_smoke_runner "$TESTS" "$REPO/tests" || exit 1
  printf '#!/usr/bin/env bash\n: > %q\n' "$REPO/ran" > "$REPO/tests/smoke-a.sh"
}
run_runner() { # env-assignments... — 결과: RC, OUT
  env "$@" bash "$REPO/tests/run-smokes.sh" -j 2 > "$REPO/out.txt" 2>&1; RC=$?
  OUT="$(cat "$REPO/out.txt")"
}
run_json_code() { jq -r .exit_code "$(sed -n 's/^기록: \(.*run\.json\) .*/\1/p' "$REPO/out.txt")"; }

new_runner wire-lines
file_lines src/a.sh 1001
run_runner SMOKE_PROGRESS_SEC=0
expect "W1: 줄 수 위반 → 1" 1 "LINT lines src/a.sh: 1001줄" "스모크를 실행하지 않는다"
[ ! -e "$REPO/ran" ] && ok "W1: 스모크를 시작하지 않음" || fail "W1: 줄 수 위반인데 스모크가 돌았다"
exempt "lines${T}src/a.sh"
run_runner SMOKE_PROGRESS_SEC=0
[ "$RC" = 125 ] && [ ! -e "$REPO/ran" ] && ok "W2: 면제 목록 형식 오류 → 125·스모크 미실행" || fail "W2: exit $RC — $OUT"
exempt "lines${T}src/a.sh${T}1001"
run_runner SMOKE_PROGRESS_SEC=0
expect "W3: 위반 없음 → 0" 0 "줄 수 위반 없음" "작업 시간 위반 없음" "PASS tests/smoke-a.sh"
[ -e "$REPO/ran" ] && [ "$(run_json_code)" = 0 ] && ok "W3: 스모크 실행·run.json exit_code 0" || fail "W3: 스모크 미실행 또는 run.json — $OUT"

new_runner wire-times
sed 's/^TIME_LIMIT_SEC=300$/TIME_LIMIT_SEC=1/' "$TESTS/lint-conventions.sh" > "$REPO/tests/lint-conventions.sh"
grep -q '^TIME_LIMIT_SEC=1$' "$REPO/tests/lint-conventions.sh" || { echo "FAIL: 린트 사본의 시간 한도를 바꾸지 못했다" >&2; exit 1; }
# 한도는 CPU 시간이라 기다리는 스모크로는 넘지 않는다 — 2초 동안 셸을 돌린다
printf '#!/usr/bin/env bash\nend=$((SECONDS + 2)); while [ "$SECONDS" -lt "$end" ]; do :; done\n' > "$REPO/tests/smoke-slow.sh"
printf '#!/usr/bin/env bash\nsleep 1.5\n' > "$REPO/tests/smoke-wait.sh"
run_runner SMOKE_PROGRESS_SEC=0
expect "W4: 시간 위반 → 통과가 1 로" 1 "PASS tests/smoke-slow.sh" "LINT time tests/smoke-slow.sh: CPU " "한도 1초를 넘는다"
[ "$(run_json_code)" = 1 ] && ok "W4: run.json exit_code 도 1" || fail "W4: run.json exit_code $(run_json_code)"
grep -q 'LINT time tests/smoke-\(a\|wait\).sh' <<< "$OUT" && fail "W4: 빠른 작업·기다리기만 한 작업을 위반으로 보고" || ok "W4: 빠른 작업·기다리기만 한 작업은 보고하지 않음"
exempt "time${T}tests/smoke-slow.sh"
run_runner SMOKE_PROGRESS_SEC=0
expect "W5: 면제한 시간 위반 → 0" 0 "작업 시간 위반 없음"
[ "$(run_json_code)" = 0 ] && ok "W5: run.json exit_code 0" || fail "W5: run.json exit_code $(run_json_code)"
exempt
printf '#!/usr/bin/env bash\nwhile :; do :; done\n' > "$REPO/tests/smoke-slow.sh"
run_runner SMOKE_PROGRESS_SEC=0 SMOKE_TIMEOUT_SEC=2 CLEANUP_GRACE_TICKS=10
expect "W6: 시간 초과(124)는 시간 위반이 덮지 않음" 124 "TIMEOUT" "LINT time tests/smoke-slow.sh"
[ "$(run_json_code)" = 124 ] && ok "W6: run.json exit_code 124" || fail "W6: run.json exit_code $(run_json_code)"

new_runner wire-absent
rm "$REPO/tests/lint-conventions.sh"
file_lines src/a.sh 1001
run_runner SMOKE_PROGRESS_SEC=0
expect "W7: 린트 없는 트리 → 건너뛴 사실을 적고 0" 0 "컨벤션 린트를 건너뛴다" "PASS tests/smoke-a.sh"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
rm -rf "$WORK"
echo "smoke-lint-conventions: 모두 통과"
