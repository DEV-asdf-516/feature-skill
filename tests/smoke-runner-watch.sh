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
#   5. 잠금 파일 없음 → 즉시 END·exit 0 / 잘못된 인자 → exit 2
# =============================================================
set -u
WATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/skills/feature/scripts/runner-watch.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-runner-watch-XXXXXX")"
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

# 5. 잠금 없음 → 즉시 END / 잘못된 인자 → exit 2
mkdir -p "$WORK/nolock/.agent-work"
out="$(bash "$WATCH" "$WORK/nolock" --interval 1 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q '^\[RUNNER-WATCH\] END' && ok "잠금 없음 → END·exit 0" || fail "잠금 없음: rc=$rc out=$out"
for args in "--stall-sec 0" "--stall-sec x" "--interval" "--bogus" ""; do
  # shellcheck disable=SC2086
  bash "$WATCH" ${args:+"$ROOT"} $args > /dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || fail "잘못된 인자('$args') rc=$rc (2 기대)"
done
ok "잘못된 인자 → exit 2"

[ "$fails" = 0 ] || { echo "runner-watch 스모크 실패 ${fails}건 (작업 디렉터리: $WORK)" >&2; exit 1; }
echo "runner-watch 스모크 전부 통과"
