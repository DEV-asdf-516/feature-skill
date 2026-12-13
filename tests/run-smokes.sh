#!/usr/bin/env bash
# =============================================================
# 무과금 스모크 병렬 실행기 (모델 호출 0회 — 유료 회귀 *-regression.sh 는 실행하지 않는다)
# 사용: bash tests/run-smokes.sh [-j N] [이름 패턴...]
#   bash tests/run-smokes.sh                 전부(tests/smoke-*.sh + install-smoke.sh + validator-fixture-smoke.py)
#   bash tests/run-smokes.sh -j 4 native     이름에 'native' 가 들어간 것만, 동시에 4개
# 각 스모크는 자기 임시 저장소를 쓰므로 서로 독립이다. 직렬로 약 20분 걸리는 것을 동시에 돌린다.
# 스모크를 띄우기 전에 rust/ 를 한 번 검사·빌드해 Rust 런타임을 스테이징한다(cargo 필요 — 아래 'Rust 런타임' 절). 중첩 실행은 바깥 실행의 런타임을 쓴다.
# 호출 쪽의 NTFY_*·CLAUDE_PID·모델/effort 강제 변수는 지우고 실행한다(실제 알림·판정 오염 방지). 로그는 스모크별 파일로 남기고, 실패한 것은 끝 20줄을 보여 준다.
# 공용 런타임의 실제 위치도 지킨다: 스모크에는 만들 수 없는 저장소 경로(FEATURE_SKILL_HOME)를 준다 — 위치를 돌리지 않은 관리 명령은 첫 쓰기 전에 실패한다.
# 그리고 실행 전후에 호출한 사용자의 저장소·진입 문서 둘·명령 링크의 목록과 해시를 비교해, 바뀌었으면 그 위치를 적고 실패로 끝낸다.
# 스모크마다 SMOKE_TIMEOUT_SEC(초, 기본 1200) 한도를 두고, 넘은 스모크는 프로세스 그룹째 끝내 TIMEOUT 으로 적는다.
# 끝낼 때(한도 초과·신호)는 그룹에 TERM 을 보내고 그룹이 빠지기를 CLEANUP_GRACE_TICKS(0.1초 단위, 감싸는 실행기가 물려준 정리 예산 — 없으면 50 = 5초)만큼 기다린 뒤 KILL 한다.
# 스모크에는 그 절반(최소 1)을 CLEANUP_GRACE_TICKS 로 물려준다 — 스모크가 부른 중첩 실행기(이 실행기든 러너의 bounded_group_run 이든)가 바깥보다 먼저 자기 그룹을 정리하게 하는
# 공통 계약이다(scripts/fast-check.sh bounded_group_run 도 같다).
# 스모크 자신의 종료 코드도 같은 계약으로 읽는다: exit 124 → TIMEOUT(exit 124), exit 125·129 이상(신호 종료) → INCONCLUSIVE(exit N) — 일반 실패(1)로 바꾸지 않는다.
# 종료 코드: TIMEOUT(한도 초과·스모크 exit 124)이 있으면 124 → 결과 줄 누락(MISSING)·INCONCLUSIVE·설정 오류 125 → 실패·실제 홈 위치 변경 1 → 전부 통과 0. 신호로 끝나면 128+신호번호.
# =============================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
JOBS="$( (sysctl -n hw.ncpu || nproc) 2>/dev/null | head -1)"; JOBS="${JOBS:-4}"; [ "$JOBS" -le 8 ] || JOBS=8
if [ "${1:-}" = "-j" ]; then JOBS="${2:?-j 뒤에 동시 실행 수가 필요하다}"; shift 2; fi
SMOKE_TIMEOUT_SEC="${SMOKE_TIMEOUT_SEC:-1200}"
case "$SMOKE_TIMEOUT_SEC" in
  ''|*[!0-9]*) timeout_ok=0;;
  *) timeout_ok="$([ "$SMOKE_TIMEOUT_SEC" -gt 0 ] && echo 1 || echo 0)";;
esac
[ "$timeout_ok" = 1 ] || { echo "SMOKE_TIMEOUT_SEC 는 양의 정수(초)여야 한다: '$SMOKE_TIMEOUT_SEC' — 스모크를 실행하지 않는다" >&2; exit 125; }
CLEANUP_GRACE_TICKS="${CLEANUP_GRACE_TICKS:-50}"
case "$CLEANUP_GRACE_TICKS" in
  ''|*[!0-9]*) grace_ok=0;;
  *) grace_ok="$([ "$CLEANUP_GRACE_TICKS" -gt 0 ] && echo 1 || echo 0)";;
esac
[ "$grace_ok" = 1 ] || { echo "CLEANUP_GRACE_TICKS 는 양의 정수(0.1초 단위)여야 한다: '$CLEANUP_GRACE_TICKS' — 스모크를 실행하지 않는다" >&2; exit 125; }
CLEANUP_GRACE_TICKS=$((10#$CLEANUP_GRACE_TICKS))
LOGS="$(mktemp -d "${TMPDIR:-/tmp}/feature-smokes-XXXXXX")"
mkdir -p "$LOGS/pgids" && : > "$LOGS/summary.txt" && : > "$LOGS/no-store"

list() {
  local t p keep
  for t in tests/smoke-*.sh tests/install-smoke.sh tests/validator-fixture-smoke.py; do
    [ -f "$t" ] || continue
    if [ "$#" -eq 0 ]; then echo "$t"; continue; fi
    keep=0; for p in "$@"; do case "$t" in *"$p"*) keep=1;; esac; done
    [ "$keep" = 0 ] || echo "$t"
  done
}
# 소유 기록 = $LOGS/pgids/ 아래 프로세스별 파일(<스모크>.group = 스모크 그룹 ID, <스모크>.dog = 감시자 pid). 기록은 그 프로세스가 시작 즉시 스스로 쓴다 —
# run_one 이 대신 쓰면 게시 전에 run_one 이 죽을 때 최상위 정리가 그 그룹·감시자를 알 수 없다. 임시 파일에 쓴 뒤 mv 로 바꾸므로 읽는 쪽은 잘린 값을 보지 않는다.
publish_self() { # rec — 호출한 서브셸 자신의 pid 를 기록에 쓴다(bash 3.2 에는 BASHPID 가 없어 sh 의 PPID 로 얻는다)
  sh -c 'echo $PPID > "$1"' _ "${1%/*}/.${1##*/}.tmp" && mv -f "${1%/*}/.${1##*/}.tmp" "$1"
}
pid_alive() { # pid — 없거나 좀비면 1
  local st; st="$(ps -o stat= -p "$1" 2>/dev/null)"
  case "$st" in ''|Z*) return 1;; esac
}
run_one() { # test-path logs-dir timeout-sec grace-ticks
  local t="$1" name interp=bash log rec marker unowned s rc cmd_pid dog_pid tries=0 monitor_was_on=0 child_grace
  name="$(basename "$1")"; log="$2/$name.log"; rec="$2/pgids/$name"; marker="$2/$name.timeout"; unowned="$2/$name.unowned"
  s="$(date +%s)"; child_grace=$(( $4 / 2 )); [ "$child_grace" -ge 1 ] || child_grace=1
  case "$t" in *.py) interp=python3;; esac
  # 스모크가 물려받으면 실제 외부 호출·판정 오염이 되는 호출 쪽 변수를 지운다: 알림(NTFY_* 전부 — 주제·서버·토큰·curl 경로),
  # 메인 Claude Code 세션(CLAUDE_PID·CLAUDE_CODE_SESSION_ID·CLAUDE_CONFIG_DIR — 실제 세션 전사를 결속하거나 읽지 않게), 모델·effort 강제. 필요한 스모크는 자기 값을 명시한다.
  # native 자동 재개가 띄운 러너의 표식(FEATURE_CONTINUATION_PARENT·_GENERATION)과 러너 내부 변수(FEATURE_NATIVE_DEFER_PRINT·RUN_TAG 등)도 지운다 — 러너의 targeted test·verify 로 돈 스모크 안의 러너가 재개 실행 오인(75)·dispatch 미출력·태그 오염으로 끝나지 않게.
  # (run_one 은 xargs 가 띄운 새 셸에서 돈다 — 여기서 계산한다)
  local v unset_args=()
  for v in $(compgen -v NTFY_) CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL \
      FEATURE_CONTINUATION_PARENT FEATURE_CONTINUATION_GENERATION FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE FEATURE_NATIVE_DEFER_PRINT FEATURE_ORIGIN_ROOT \
      CONTRACT_FEATURE_ID RUN_TAG NATIVE_WORKER_SITE TEST_LOG WORKER_CALL_REASON; do unset_args+=(-u "$v"); done
  # 스모크를 자기 프로세스 그룹(pgid = 스모크 pid)에서 띄운다 — 스모크가 남긴 자식까지 그룹 단위로 끝내기 위해서다(fast-check.sh 와 같은 방식).
  # 서브셸이 자기 pid 를 먼저 게시하고 정지 표식을 확인한 뒤에만 스모크로 exec 한다 — 표식이 있으면 아무것도 하지 않고 끝난다.
  # 게시에 실패하면 스모크를 실행하지 않고 게시 실패 표식만 남긴다(아래에서 결과 줄 없이 MISSING 으로 집계된다).
  case "$-" in *m*) monitor_was_on=1;; esac
  set -m
  ( publish_self "$rec.group" || { : > "$unowned"; exit 1; }; [ ! -e "$2/stop" ] || exit 0; exec env "${unset_args[@]}" CLEANUP_GRACE_TICKS="$child_grace" FEATURE_SKILL_HOME="$2/no-store/feature-skill" "$interp" "$t" ) > "$log" 2>&1 < /dev/null &
  cmd_pid=$!
  [ "$monitor_was_on" = 1 ] || set +m
  # 감시자: 자기 pid 를 게시하고 표식을 확인한 뒤, 한도가 지나면 표식을 남기고 그룹에 TERM, 그룹이 빠지기를 유예(grace-ticks × 0.1초)만큼 기다린 뒤 KILL. 표준 입출력을 끊어 xargs·tee 파이프를 붙잡지 않는다.
  # TERM 을 받으면 자기 sleep 까지 끝낸다(jobs -p). 게시에 실패하면 감시 없이 스모크가 남지 않게 게시 실패 표식을 남기고 그룹에 TERM, 3초 뒤 KILL 한 다음 끝난다.
  ( set +e
    trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
    if ! publish_self "$rec.dog"; then
      : > "$unowned"
      kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
      sleep 3 & wait "$!" || exit 1
      kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
      exit 1
    fi
    [ ! -e "$2/stop" ] || exit 0
    sleep "$3" & wait "$!" || exit 0
    : > "$marker"
    kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
    n=0; while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$n" -lt "$4" ]; do sleep 0.1 & wait "$!" || exit 0; n=$((n + 1)); done
    kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
  ) > /dev/null 2>&1 < /dev/null &
  dog_pid=$!
  wait "$cmd_pid" 2>/dev/null; rc=$?
  kill -TERM "$dog_pid" 2>/dev/null; wait "$dog_pid" 2>/dev/null
  # 종료 코드는 이미 받았다 — 정상 완료여도 스모크가 남긴 자식이 있을 수 있으니 그룹 전체를 끝내고, 사라진 것을 확인했을 때만 소유 기록을 지운다.
  # 한도 초과·정지(실행기가 신호로 끝나는 중)면 리더가 먼저 끝났어도(셸 래퍼) 같은 그룹의 중첩 실행기가 자기 스모크 그룹을 정리하도록 그룹이 빠지기를 유예만큼 기다린 뒤 끝낸다.
  if [ -f "$marker" ] || [ -e "$2/stop" ]; then
    while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt "$4" ]; do sleep 0.1; tries=$((tries + 1)); done
    tries=0
  fi
  kill -KILL -- "-$cmd_pid" 2>/dev/null
  while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
  kill -0 -- "-$cmd_pid" 2>/dev/null || rm -f "$rec.group" "$rec.dog"
  # 정지 표식을 보고 스스로 끝난 스모크는 실행되지 않았으니 결과 줄이 없다
  [ ! -e "$2/stop" ] || return 0
  # 소유 기록을 게시하지 못한 스모크는 결과를 확정하지 않는다 — 결과 줄 없이 끝나 MISSING(exit 125)으로 집계된다
  if [ -e "$unowned" ]; then
    echo "[run-smokes] $t: 소유 기록 게시 실패 — 결과를 확정하지 않았다(MISSING 으로 집계)" >&2
    return 0
  fi
  if [ -f "$marker" ]; then
    printf 'FAIL %s %ss TIMEOUT(%ss)\n' "$t" "$(( $(date +%s) - s ))" "$3"
  elif [ "$rc" = 0 ]; then
    printf 'PASS %s %ss\n' "$t" "$(( $(date +%s) - s ))"
  elif [ "$rc" = 124 ]; then
    printf 'FAIL %s %ss TIMEOUT(exit 124)\n' "$t" "$(( $(date +%s) - s ))"
  elif [ "$rc" = 125 ] || [ "$rc" -ge 129 ]; then
    printf 'FAIL %s %ss INCONCLUSIVE(exit %s)\n' "$t" "$(( $(date +%s) - s ))" "$rc"
  else
    printf 'FAIL %s %ss\n' "$t" "$(( $(date +%s) - s ))"
  fi | tee -a "$2/summary.txt"
}
export -f publish_self pid_alive run_one

rec_pid() { # rec — 기록된 pid(없으면 빈 값)
  local p=""
  { read -r p; } 2>/dev/null < "$1"
  printf '%s' "$p"
}
rec_signal() { # rec signal — 그룹 기록이면 그룹에, 감시자 기록이면 그 pid 에만 보낸다
  local p; p="$(rec_pid "$1")"
  [ -n "$p" ] || return 0
  case "$1" in
    *.group) kill -"$2" -- "-$p" 2>/dev/null;;
    *) kill -"$2" "$p" 2>/dev/null;;
  esac
}
rec_alive() { # rec — 기록된 그룹이나 감시자가 살아 있으면 0
  local p; p="$(rec_pid "$1")"
  [ -n "$p" ] || return 1
  case "$1" in
    *.group) kill -0 -- "-$p" 2>/dev/null;;
    *) pid_alive "$p";;
  esac
}
owned_alive() { # 기록 중 살아 있는 것이 하나라도 있으면 0
  local rec
  for rec in "$@"; do ! rec_alive "$rec" || return 0; done
  return 1
}
# 소유 정리: 정지 표식을 먼저 세운 뒤 기록을 읽는다 — 읽은 뒤에 게시하는 프로세스는 표식을 보고 스스로 끝난다. run_one 의 후속 게시나 생존에 기대지 않는다.
# 기록에 남은 감시자와 스모크 그룹에만 TERM → 최대 유예(CLEANUP_GRACE_TICKS) → KILL → 소멸 확인(최대 5초)하고, 사라진 기록만 지운다. 남은 것은 경고하고 둔다.
owned_cleanup() {
  local rec tries=0
  : > "$LOGS/stop"
  set -- "$LOGS"/pgids/*
  [ -f "$1" ] || return 0
  for rec in "$@"; do rec_signal "$rec" TERM; done
  while owned_alive "$@" && [ "$tries" -lt "$CLEANUP_GRACE_TICKS" ]; do sleep 0.1; tries=$((tries + 1)); done
  for rec in "$@"; do rec_signal "$rec" KILL; done
  tries=0
  while owned_alive "$@" && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
  for rec in "$@"; do
    if rec_alive "$rec"; then
      echo "[WARN] 스모크 ${rec##*/} 의 소유 프로세스($(rec_pid "$rec"))가 정리 뒤에도 남아 있다 — 직접 확인하라" >&2
    else
      rm -f "$rec"
    fi
  done
}
# 신호를 받으면 새 스모크를 더 띄우지 않도록 xargs 를 멈추고, 소유한 스모크 그룹을 정리한 뒤 128+신호번호로 끝난다.
on_signal() { # exit-code
  [ -z "${xargs_pid:-}" ] || kill -TERM "$xargs_pid" 2>/dev/null
  owned_cleanup
  exit "$1"
}
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# 중첩 실행에서는 바깥 실행기가 준 FEATURE_SKILL_HOME 이 들어온다 — 기본 위치도 함께 본다
real_locations() {
  local config
  printf '%s\n' "$HOME/.local/share/feature-skill" "${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill" "${FEATURE_SKILL_HOME:-$HOME/.local/share/feature-skill}" "$HOME/.local/bin/feature-skill"
  for config in "$HOME/.claude" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; do printf '%s\n' "$config/skills/feature" "$config/skills/feature-patch"; done
}
location_state() { # path → stdout: 목록·해시. 링크는 대상 전체가 아니라 링크 자신과 그 너머의 SKILL.md(링크를 지나 쓰인 진입 문서)만 본다
  if [ -L "$1" ]; then readlink "$1"; [ ! -f "$1/SKILL.md" ] || shasum -a 256 "$1/SKILL.md"
  elif [ -d "$1" ]; then (cd "$1" && { find . ; find . -type l -exec readlink {} \; ; find . -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort)
  elif [ -e "$1" ]; then shasum -a 256 "$1"; fi
}
real_state() { # → stdout: 위치마다 "<해시>\t<경로>"
  local path
  real_locations | awk '!seen[$0]++' | while IFS= read -r path; do
    printf '%s\t%s\n' "$(location_state "$path" 2>&1 | shasum -a 256 | cut -d' ' -f1)" "$path"
  done
}

tests="$(list "$@")"
[ -n "$tests" ] || { echo "실행할 스모크가 없다(패턴: $*)" >&2; exit 1; }
# Rust 런타임: 실행마다 한 번 rust/ 에서 fmt·clippy·test·release 빌드를 하고, install.sh 와 같은 스테이징·검증 코드로 소스 스킬의 bin/ 에 둔 뒤
# FEATURE_SMOKE_RUNTIME_DIR 로 스모크에 넘긴다(스모크는 빌드하지 않고 tests/runtime-fixture.sh 로 이 런타임을 쓴다). 바깥 run-smokes 가 이미 넘겼으면 다시 빌드하지 않는다.
# cargo·스테이징·검증이 실패하면 어떤 스모크도 시작하지 않고 exit 1.
if [ -z "${FEATURE_SMOKE_RUNTIME_DIR:-}" ]; then
  source "$ROOT/.claude/skills/feature/scripts/lib/runtime-artifact.sh" || exit 1
  command -v cargo > /dev/null 2>&1 || { echo "cargo 없음 — Rust toolchain(rustup)을 설치하고 PATH 에 cargo 를 둔 뒤 다시 실행하라(예: . \"\$HOME/.cargo/env\"). 스모크를 실행하지 않는다" >&2; exit 1; }
  for cargo_step in "fmt --all -- --check" "clippy --locked --all-targets -- -D warnings" "test --locked" "build --locked --release"; do
    echo "rust/: cargo $cargo_step"
    # shellcheck disable=SC2086 # 단계 문자열을 인자로 나눈다
    (cd "$ROOT/rust" && cargo $cargo_step) > "$LOGS/cargo.log" 2>&1 \
      || { cat "$LOGS/cargo.log"; echo "cargo $cargo_step 실패 — 스모크를 실행하지 않는다" >&2; exit 1; }
  done
  runtime_artifact_stage_build "$ROOT/rust" "$ROOT/.claude/skills/feature/bin" && runtime_artifact_verify "$ROOT/.claude/skills/feature/bin" \
    || { echo "Rust 런타임 스테이징·검증 실패: $RUNTIME_ARTIFACT_DETAIL — 스모크를 실행하지 않는다" >&2; exit 1; }
  FEATURE_SMOKE_RUNTIME_DIR="$ROOT/.claude/skills/feature/bin"
  export FEATURE_SMOKE_RUNTIME_DIR
fi
# 알파벳 순으로 넘기면 오래 걸리는 스모크가 늦게 시작해 혼자 꼬리를 늘린다 — 직전 실행 시간이 긴 것부터(기록 없는 새 스모크는 맨 앞) 넘긴다
TIMINGS="$ROOT/.agent-work/smoke-timings.tsv"
tests="$(printf '%s\n' "$tests" | awk -v f="$TIMINGS" 'BEGIN { while ((getline l < f) > 0) { split(l, a, "\t"); t[a[1]] = a[2] } }
  { print (($0 in t) ? t[$0] : 999999) "\t" $0 }' | sort -t$'\t' -k1,1nr | cut -f2)"
start="$(date +%s)"
echo "스모크 $(printf '%s\n' "$tests" | wc -l | tr -d ' ')개, 동시 ${JOBS}개, 한도 ${SMOKE_TIMEOUT_SEC}s — 로그: ${LOGS}"
real_before="$(real_state)"
# 전경 명령이 끝날 때까지 trap 이 미뤄지지 않도록 xargs 를 배경에서 돌리고 wait 로 기다린다
printf '%s\n' "$tests" | xargs -P "$JOBS" -I{} bash -c 'run_one "$1" "$2" "$3" "$4"' _ {} "$LOGS" "$SMOKE_TIMEOUT_SEC" "$CLEANUP_GRACE_TICKS" &
xargs_pid=$!
wait "$xargs_pid"
# run_one 이 정리하지 못하고 끝난 스모크(셸이 죽었거나 그룹 소멸을 확인하지 못함)의 그룹·감시자를 정리한다
owned_cleanup

mkdir -p "$(dirname "$TIMINGS")" && { [ ! -f "$TIMINGS" ] || cat "$TIMINGS"; awk '{ sub(/s$/, "", $3); print $2 "\t" $3 }' "$LOGS/summary.txt"; } \
  | awk -F'\t' '{ t[$1] = $2 } END { for (k in t) print k "\t" t[k] }' > "$TIMINGS.tmp" && mv "$TIMINGS.tmp" "$TIMINGS"
fails="$(grep -c '^FAIL ' "$LOGS/summary.txt" || true)"
# watchdog 가 남긴 표식으로 센다 — 결과 줄이 쓰이기 전에 run_one 이 죽어도 TIMEOUT 이 MISSING 에 가려지지 않는다. 스모크 자신이 낸 exit 124 는 결과 줄로 더한다
timeouts=$(( $(find "$LOGS" -maxdepth 1 -name '*.timeout' | grep -c . || true) + $(grep -c ' TIMEOUT(exit 124)$' "$LOGS/summary.txt" || true) ))
inconclusive="$(grep -c ' INCONCLUSIVE(exit [0-9]*)$' "$LOGS/summary.txt" || true)"
missing="$(printf '%s\n' "$tests" | awk -v f="$LOGS/summary.txt" 'BEGIN { while ((getline l < f) > 0) { split(l, a, " "); seen[a[2]] = 1 } } !($0 in seen)')"
echo "----"
[ -z "$missing" ] || printf 'MISSING %s\n' $missing
echo "통과 $(grep -c '^PASS ' "$LOGS/summary.txt" || true) / 실패 $fails / $(( $(date +%s) - start ))s / TIMEOUT $timeouts / INCONCLUSIVE $inconclusive / MISSING $(printf '%s' "$missing" | grep -c .)"
if [ "$fails" != 0 ]; then
  grep '^FAIL ' "$LOGS/summary.txt" | while read -r _ t _ extra; do
    if [ -n "$extra" ]; then
      echo "===== $t $extra — 로그: $LOGS/$(basename "$t").log (끝 20줄) ====="
    else
      echo "===== $t (끝 20줄) ====="
    fi
    tail -20 "$LOGS/$(basename "$t").log"
  done
fi
real_changed="$({ printf '%s\n' "$real_before"; echo; real_state; } | awk -F'\t' '!after && $0 == "" { after = 1; next } !after { was[$2] = $1; next } was[$2] != $1 { print $2 }')"
[ -z "$real_changed" ] || { echo "[FAIL] 스모크가 도는 동안 실제 홈의 공용 런타임 위치가 바뀌었다:"; printf '%s\n' "$real_changed" | sed 's/^/  /'; } >&2
[ "$timeouts" = 0 ] || exit 124
[ -z "$missing" ] && [ "$inconclusive" = 0 ] || exit 125
[ "$fails" = 0 ] && [ -z "$real_changed" ] || exit 1
