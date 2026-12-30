#!/usr/bin/env bash
# =============================================================
# 스모크 병렬 실행기(tests/run-smokes.sh) 스모크의 공용 준비 — 사례 디렉터리·가짜 스모크·실행 도우미
# 파일 경로: tests/run-smokes-fixture.sh
# tests/smoke-run-smokes*.sh 가 source 한다(set -u 뒤). 직접 실행하지 않는다.
#   사례마다 임시 디렉터리에 run-smokes.sh 사본과 가짜 스모크를 두고 그 사본을 실행한다(원본 tests/ 는 건드리지 않는다).
#   실행기 사본은 바깥 실행의 런타임(FEATURE_SMOKE_RUNTIME_DIR — tests/runtime-fixture.sh)을 물려받아 빌드하지 않는다.
# =============================================================
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes.sh"
source "$(dirname "$SRC")/runtime-fixture.sh"
source "$(dirname "$SRC")/runner-copy-fixture.sh"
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
  copy_smoke_runner "${SRC%/*}" "$CASE/tests" || exit 1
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

gone() { # pgrep-pattern — 최대 5초 안에 하나도 없으면 0
  local n=0
  while pgrep -f "$1" > /dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  ! pgrep -f "$1" > /dev/null
}
shard_smoke() { # file-name shards-line body — 사례 선택 도우미를 쓰는 가짜 스모크
  cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
  printf '#!/usr/bin/env bash\n# smoke-shards: %s\nPIDS=%q\nsource "$(dirname "$0")/case-select.sh"\n%s\n' "$2" "$CASE/pids" "$3" > "$CASE/tests/$1"
}
jump_perl() {
  mkdir -p "$CASE/fakebin"
  printf '#!/bin/sh\n[ -e %q ] || exec %q "$@"\n%q "$@" | awk %q\n' "$CASE/pids/jump" "$(command -v perl)" "$(command -v perl)" '{ printf "%.3f", $1 + 100 }' > "$CASE/fakebin/perl"
  chmod +x "$CASE/fakebin/perl"
}
REAL_SLEEP="$(command -v sleep)"
