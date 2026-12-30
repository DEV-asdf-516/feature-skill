#!/usr/bin/env bash
# =============================================================
# 스모크: 러너 무진행 감시(.claude/skills/feature/scripts/runner-watch.sh) — 모델 호출 없음
# 파일 경로: tests/smoke-runner-watch.sh
# 사용법: bash tests/smoke-runner-watch.sh   (어디서든 실행 가능)
#
# 임시 worktree 모양 디렉터리와 가짜 러너(자식 sleep 을 둔 bash)의 PID 를 잠금 파일에 두고 --stall-sec 2 --interval 1 로 감시한다.
#   1. 진행이 없으면 STALL 1회(러너·자손 ps 줄 포함), 같은 정체에 두 번째 STALL 없음
#   2. --also 파일 갱신 → RESUMED, 다시 정체 → STALL, .agent-work 파일 갱신 → RESUMED
#   3. 감시 중 가짜 러너·자식이 살아 있음(감시자가 신호를 보내지 않음) → 가짜 러너 종료 → END·exit 0
#   4. .agent-work 의 파일 목록·내용 불변(감시자가 쓰지 않음)
#   5. 시작 경쟁(R18): 러너 없음 → 시작 대기 뒤 START_TIMEOUT·exit 3 / 감시자 먼저 → pid 없는 락에서 END 없음 → RUNNER → END(run-state 상태) /
#      pid 를 보기 전에 끝난 러너 → END(상태 포함) / 잘못된 인자 → exit 2
# =============================================================
set -u
WATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/skills/feature/scripts/runner-watch.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-runner-watch-XXXXXX")" || exit 1
WORK="$(cd "$WORK" && pwd)" || exit 1
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
ok() { echo "ok: $*"; }
alive() { kill -0 "$1" 2>/dev/null; }
count() { grep -c "^\[RUNNER-WATCH\] $1" "$OUT" 2>/dev/null || true; }
wait_count() { # 머리 최소개수 — 최대 20초
  local n=0; while [ "$(count "$1")" -lt "$2" ] && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
  [ "$(count "$1")" -ge "$2" ]
}
snapshot() { (cd "$ROOT/.agent-work" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(cksum < "$f")" "$f"; done); }

ROOT="$WORK/wt"; ALSO_FILE="$WORK/outside/test.log"; OUT="$WORK/out.txt"
mkdir -p "$ROOT/.agent-work/.runner.lock" "$ROOT/.agent-work/archive" "$WORK/outside"
printf '{"feature":"fake-feat"}\n' > "$ROOT/.agent-work/feature.json"
printf '{"stage":"worker"}\n' > "$ROOT/.agent-work/run-state.json"
printf 'log\n' > "$ROOT/.agent-work/live.log"
printf 'x\n' > "$ALSO_FILE"

bash -c 'sleep 300 & echo $! > "$1"; wait' _ "$WORK/child.pid" &
RUNNER=$!
n=0; while [ ! -s "$WORK/child.pid" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
CHILD="$(cat "$WORK/child.pid")"
printf '%s\n' "$RUNNER" > "$ROOT/.agent-work/.runner.lock/pid"
before="$(snapshot)"

bash "$WATCH" "$ROOT" --stall-sec 2 --interval 1 --also "$ALSO_FILE" > "$OUT" 2>&1 &
WATCHER=$!

# 1. 첫 정체
if wait_count STALL 1; then
  stall_line="$(grep '^\[RUNNER-WATCH\] STALL' "$OUT" | head -1)"
  case "$stall_line" in *"feature=fake-feat stage=worker pid=$RUNNER idle="*"s last="*" file="*) ok "STALL 줄 필드";; *) fail "STALL 줄 형식: $stall_line";; esac
  grep -Eq "^  +$RUNNER +[0-9]+ " "$OUT" || fail "STALL 뒤에 러너 ps 줄이 없음"
  grep -Eq "^  +$CHILD +$RUNNER " "$OUT" || fail "STALL 뒤에 러너 자손 ps 줄이 없음"
else
  fail "정체인데 STALL 이 나오지 않음"
fi
sleep 3
[ "$(count STALL)" = 1 ] && ok "같은 정체에 STALL 1회" || fail "같은 정체에 STALL 이 $(count STALL)회"
[ "$(count RESUMED)" = 0 ] || fail "진행이 없는데 RESUMED 가 나옴"

# 2. --also 갱신 → RESUMED → 다시 정체 → .agent-work 갱신 → RESUMED
touch "$ALSO_FILE"
wait_count RESUMED 1 && ok "--also 갱신 뒤 RESUMED" || fail "--also 갱신 뒤 RESUMED 없음"
wait_count STALL 2 && ok "재개 뒤 다시 정체하면 STALL" || fail "재개 뒤 정체에 STALL 없음"
touch "$ROOT/.agent-work/live.log"
wait_count RESUMED 2 && ok ".agent-work 갱신 뒤 RESUMED" || fail ".agent-work 갱신 뒤 RESUMED 없음"
grep '^\[RUNNER-WATCH\] RESUMED' "$OUT" | tail -1 | grep -Fq "file=$(cd "$ROOT/.agent-work" && pwd)/live.log" || fail "RESUMED 의 file 이 갱신한 live.log 가 아님"
[ "$(count END)" = 0 ] || fail "러너가 살아 있는데 END 가 나옴"

# 3. 감시자는 신호를 보내지 않는다 → 러너 종료 뒤 END·exit 0
alive "$RUNNER" && alive "$CHILD" && ok "감시 중 가짜 러너·자식 생존" || fail "감시 중 가짜 러너나 자식이 죽음"
kill "$CHILD" "$RUNNER" 2>/dev/null; wait "$RUNNER" 2>/dev/null
n=0; while alive "$WATCHER" && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
if alive "$WATCHER"; then fail "러너가 끝났는데 감시자가 끝나지 않음"; kill "$WATCHER" 2>/dev/null; fi
wait "$WATCHER"; rc=$?
[ "$rc" = 0 ] && [ "$(count END)" = 1 ] && ok "러너 종료 → END·exit 0" || fail "러너 종료 뒤 rc=$rc, END $(count END)회"

# 4. .agent-work 불변
[ "$(snapshot)" = "$before" ] && ok ".agent-work 파일 목록·내용 불변" || fail "감시자가 .agent-work 를 바꿈"

# 5. 시작 경쟁(R18) — 러너를 한 번도 못 봤으면 즉시 END 하지 않는다
# 5a. .agent-work·락이 끝내 생기지 않음 → 시작 대기 상한 뒤 START_TIMEOUT·exit 3 (조기 END·무한 대기 없음)
mkdir -p "$WORK/nolock"
t0="$(date +%s)"; out="$(bash "$WATCH" "$WORK/nolock" --interval 1 --startup-sec 2 2>&1)"; rc=$?
[ "$rc" = 3 ] && printf '%s\n' "$out" | grep -q '^\[RUNNER-WATCH\] START_TIMEOUT' && ! printf '%s\n' "$out" | grep -q '^\[RUNNER-WATCH\] END' && [ $(( $(date +%s) - t0 )) -ge 2 ] \
  && ok "러너 없음 → 시작 대기 뒤 START_TIMEOUT·exit 3" || fail "러너 없음: rc=$rc out=$out"
# 시작 검사에서만 폴링 지점을 표시한다. 실행기가 초기 상태를 읽기 전에 파일을 쓰는 경합을 피한다.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/sleep" <<'SH'
#!/bin/sh
if [ -d "$WATCH_ROOT/.agent-work/.runner.lock" ]; then echo poll-lock; else echo poll-start; fi
exec /bin/sleep 0.1
SH
# 상태 파일을 조회하는 순간 러너가 락을 만들고 RUNNING을 쓰는 순서를 고정한다.
cat > "$WORK/bin/stat" <<'SH'
#!/bin/sh
state="$WATCH_ROOT/.agent-work/run-state.json"
if [ "${3:-}" = "$state" ] && [ -f "$WATCH_ROOT/start-on-stat" ] && [ ! -e "$state" ]; then
  mkdir -p "$WATCH_ROOT/.agent-work/.runner.lock" || exit 1
  printf '{"stage":"design","status":"RUNNING"}\n' > "$state" || exit 1
fi
command -p stat "$@"
SH
chmod +x "$WORK/bin/sleep" "$WORK/bin/stat"
wait_for_line() {
  local n=0
  until grep -qF "$2" "$1" 2>/dev/null; do
    [ "$n" -lt 100 ] || { fail "감시자가 '$2' 에 도달하지 않음: $(cat "$1")"; return 1; }
    sleep 0.1; n=$((n + 1))
  done
}
# 5b. 감시자가 먼저 시작 → .agent-work·pid 없는 락(mkdir 직후) → pid 기록 → 러너 종료: 조기 END 없이 RUNNER 다음 END
SR="$WORK/startrace"; mkdir -p "$SR"; OUT2="$WORK/out2.txt"
PATH="$WORK/bin:$PATH" WATCH_ROOT="$SR" bash "$WATCH" "$SR" --interval 1 --startup-sec 20 > "$OUT2" 2>&1 & W2=$!
wait_for_line "$OUT2" poll-start
: > "$SR/start-on-stat"
wait_for_line "$OUT2" poll-lock
alive "$W2" && ! grep -q '^\[RUNNER-WATCH\] END' "$OUT2" && ok "pid 없는 락(시작 중)에서 END 없음" || fail "pid 기록 전에 감시자가 끝남: $(cat "$OUT2")"
sleep 300 & R2=$!; printf '%s\n' "$R2" > "$SR/.agent-work/.runner.lock/pid"
wait_for_line "$OUT2" "[RUNNER-WATCH] RUNNER feature=? pid=$R2"
printf '{"stage":"design","status":"NATIVE_AGENT_REQUIRED","reason":"PREPARED"}\n' > "$SR/.agent-work/run-state.json"; mv "$SR/.agent-work/.runner.lock" "$WORK/lock.done"
kill "$R2" 2>/dev/null; wait "$R2" 2>/dev/null
n=0; while alive "$W2" && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
wait "$W2"; rc=$?
[ "$rc" = 0 ] && grep -q "^\[RUNNER-WATCH\] RUNNER .*pid=$R2" "$OUT2" && grep -q '^\[RUNNER-WATCH\] END .*status=NATIVE_AGENT_REQUIRED' "$OUT2" \
  && ok "감시자 먼저 시작 → RUNNER → END(run-state 상태 포함)" || fail "시작 경쟁: rc=$rc $(cat "$OUT2")"
# 5c. 감시가 pid 를 보기 전에 러너가 끝남(아주 빠른 exit 42) → 종료 상태를 잃지 않는 END
FR="$WORK/fastrun"; mkdir -p "$FR"; OUT3="$WORK/out3.txt"
PATH="$WORK/bin:$PATH" WATCH_ROOT="$FR" bash "$WATCH" "$FR" --interval 1 --startup-sec 20 > "$OUT3" 2>&1 & W3=$!
wait_for_line "$OUT3" poll-start
mkdir -p "$FR/.agent-work"; printf '{"stage":"review","status":"NATIVE_AGENT_REQUIRED","reason":"PREPARED"}\n' > "$FR/.agent-work/run-state.json"
n=0; while alive "$W3" && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
wait "$W3"; rc=$?
[ "$rc" = 0 ] && grep -q '^\[RUNNER-WATCH\] END .*pid 를 보기 전에 .*status=NATIVE_AGENT_REQUIRED' "$OUT3" && ok "pid 미확인 빠른 종료 → END(상태 포함)" || fail "빠른 종료: rc=$rc $(cat "$OUT3")"
# 잘못된 인자 → exit 2
for args in "--stall-sec 0" "--stall-sec x" "--interval" "--bogus" "--startup-sec 0" ""; do
  # shellcheck disable=SC2086
  bash "$WATCH" ${args:+"$ROOT"} $args > /dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || fail "잘못된 인자('$args') rc=$rc (2 기대)"
done
ok "잘못된 인자 → exit 2"

[ "$fails" = 0 ] || { echo "runner-watch 스모크 실패 ${fails}건 (작업 디렉터리: $WORK)" >&2; exit 1; }
echo "runner-watch 스모크 전부 통과"
