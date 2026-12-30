#!/usr/bin/env bash
# =============================================================
# 러너 무진행 감시 (러너와 함께 Monitor/백그라운드로 띄우는 진단 도구 — 모델 호출 0회). native 결과 뒤 재개는 이 도구가 아니라
# scripts/native-continuation.sh(러너가 exit 42 전에 띄우는 감시자)가 맡는다 — 이 도구를 띄우지 않아도 자동 재개는 된다.
# 사용: bash runner-watch.sh <피처 worktree 루트> [--stall-sec N] [--also <경로>]... [--interval N] [--startup-sec N]
#   --stall-sec   진행 시각이 이만큼(초) 갱신되지 않으면 정체로 본다. 기본 1200
#   --also        .agent-work 밖의 추가 감시 파일·디렉터리(여러 번 줄 수 있다)
#   --interval    확인 주기(초). 기본 30
#   --startup-sec 러너를 아직 한 번도 보지 못했을 때 시작을 기다리는 상한(초). 기본 60
# 진행 시각 = .agent-work 아래 파일(archive/ 제외)과 --also 경로 중 가장 최근 수정 시각.
# 단계: STARTING(러너 미확인 — .agent-work·락 미생성, pid 없는 락은 시작 중) → RUNNER_ACTIVE(락 pid 생존) → 끝.
# 출력: [RUNNER-WATCH] RUNNER(러너 pid 확인·교체) / STALL(정체 한 번에 한 줄 + 러너와 자손의 pid ppid %cpu etime command 줄) / RESUMED /
#       END(본 러너가 끝났거나, 감시 시작 뒤 run-state 가 갱신된 채 락이 없음 — 감시 전에 빨리 끝난 러너) / START_TIMEOUT.
#   END 줄은 run-state 의 status·reason 과 native 자동 재개 기록(있으면 phase)을 싣는다 — exit 42 는 실패가 아니고, 그 뒤 재개는 감시자 몫이다.
# STALL 은 실패 확정이 아니다. 감시자는 어떤 프로세스에도 신호를 보내지 않고, .agent-work 에 쓰지 않고, 모델을 부르지 않는다.
# 종료 코드: 0 END / 2 잘못된 인자 / 3 START_TIMEOUT(시작 대기 상한 안에 러너도 종료 기록도 없음 — 러너가 PID 를 쓰기 전에 실패했을 수 있다).
# =============================================================
set -u

usage_error() { echo "[RUNNER-WATCH] 사용법 오류: $1 — 사용: bash runner-watch.sh <피처 worktree 루트> [--stall-sec N] [--also <경로>]... [--interval N] [--startup-sec N]" >&2; exit 2; }
positive_int() { case "$1" in ''|*[!0-9]*|0*) return 1;; esac; }

ROOT=""; STALL_SEC=1200; INTERVAL=30; STARTUP_SEC=60; ALSO=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --stall-sec) [ "$#" -ge 2 ] && positive_int "$2" || usage_error "--stall-sec 는 양의 정수(초)"; STALL_SEC="$2"; shift 2;;
    --interval) [ "$#" -ge 2 ] && positive_int "$2" || usage_error "--interval 은 양의 정수(초)"; INTERVAL="$2"; shift 2;;
    --startup-sec) [ "$#" -ge 2 ] && positive_int "$2" || usage_error "--startup-sec 는 양의 정수(초)"; STARTUP_SEC="$2"; shift 2;;
    --also) [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "--also 뒤에 경로가 필요하다"; ALSO+=("$2"); shift 2;;
    -*) usage_error "알 수 없는 인자 '$1'";;
    *) [ -z "$ROOT" ] || usage_error "worktree 루트는 하나만 준다('$1')"; ROOT="$1"; shift;;
  esac
done
[ -n "$ROOT" ] || usage_error "피처 worktree 루트가 필요하다"
[ -d "$ROOT" ] || usage_error "'$ROOT' 가 디렉터리가 아니다"
ROOT="$(cd "$ROOT" && pwd)"
WORK_DIR="$ROOT/.agent-work"
PID_FILE="$WORK_DIR/.runner.lock/pid"
WATCH_START="$(date +%s)"

# mtime 은 GNU(stat -c)·BSD(stat -f) 중 되는 쪽으로 읽는다 — 한 번 정해 두고 파일 묶음에 쓴다
if stat -c %Y "$ROOT" >/dev/null 2>&1; then STAT_ARGS=(-c '%Y %n'); STAT_ONE=(-c %Y); else STAT_ARGS=(-f '%m %N'); STAT_ONE=(-f %m); fi
epoch_fmt() { date -d "@$1" '+%F %T' 2>/dev/null || date -r "$1" '+%F %T' 2>/dev/null || printf '%s' "$1"; }
feature_name() { jq -r '.feature // "?"' "$WORK_DIR/feature.json" 2>/dev/null || echo "?"; }

runner_pid() { # → 살아 있는 러너 PID. 없거나 끝났으면 1
  local pid=""
  [ -f "$PID_FILE" ] || return 1
  IFS= read -r pid < "$PID_FILE" || [ -n "$pid" ] || return 1
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  printf '%s' "$pid"
}

latest_progress() { # → "<epoch> <경로>" (감시 대상 중 가장 최근 수정)
  {
    find "$WORK_DIR" -path "$WORK_DIR/archive" -prune -o -type f -print0 2>/dev/null
    [ "${#ALSO[@]}" -eq 0 ] || find "${ALSO[@]}" -type f -print0 2>/dev/null
  } | xargs -0 stat "${STAT_ARGS[@]}" 2>/dev/null | sort -n | tail -1
}

process_tree() { # pid → 러너와 자손의 ps 줄
  ps -axo pid=,ppid=,pcpu=,etime=,command= 2>/dev/null | awk -v root="$1" '
    { pid[NR] = $1; ppid[NR] = $2; line[NR] = $0 }
    END {
      keep[root] = 1
      do { added = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in keep) && (ppid[i] in keep)) { keep[pid[i]] = 1; added = 1 } } while (added)
      print "  pid ppid %cpu etime command"
      for (i = 1; i <= NR; i++) if (pid[i] in keep) print "  " line[i]
    }'
}

# 끝 보고: run-state 의 status·reason 과 native 자동 재개 기록. 판정 근거는 이 권위 자료뿐이다(로그·mtime 이 아니다).
end_report() {
  local st rid rec cont=""
  st="$(jq -r '"status=\(.status // "?") reason=\(.reason // "-") stage=\(.stage // "?")"' "$WORK_DIR/run-state.json" 2>/dev/null)" || st="status=? (run-state 없음)"
  rid="$(jq -r '.request_id // empty' "$WORK_DIR/native-agent/pending.json" 2>/dev/null)" || rid=""
  if [ -n "$rid" ]; then
    rec="$WORK_DIR/native-agent/continuation/$rid.json"
    if [ -f "$rec" ]; then cont=" native=$rid continuation=$(jq -r '"\(.phase)\(if .outcome then " " + .outcome.code else "" end)"' "$rec" 2>/dev/null)"
    else cont=" native=$rid continuation=없음"; fi
  fi
  printf '%s%s' "$st" "$cont"
}
runstate_mtime() { stat "${STAT_ONE[@]}" "$WORK_DIR/run-state.json" 2>/dev/null || echo 0; }
RUNSTATE_AT_START="$(runstate_mtime)"

stalled_at=""; seen_pid=""
while :; do
  if ! pid="$(runner_pid)"; then
    if [ -n "$seen_pid" ]; then
      echo "[RUNNER-WATCH] END feature=$(feature_name) — 러너(pid $seen_pid)가 끝났다. $(end_report). 감시를 마친다"
      exit 0
    fi
    # 러너를 아직 못 봤다: .agent-work·락 미생성, 또는 pid 를 쓰기 전(mkdir 직후)은 시작 중이다.
    # 조회 도중 러너가 락과 상태 파일을 만들 수 있어 같은 시각을 두 기준에 대조한 뒤 락을 확인한다.
    state_mtime="$(runstate_mtime)"
    if [ "$state_mtime" -gt "$RUNSTATE_AT_START" ] && [ "$state_mtime" -ge "$WATCH_START" ] && [ ! -d "$WORK_DIR/.runner.lock" ]; then
      echo "[RUNNER-WATCH] END feature=$(feature_name) — 감시가 러너 pid 를 보기 전에 러너가 끝났다(run-state 갱신, 락 없음). $(end_report). 감시를 마친다"
      exit 0
    fi
    if [ $(( $(date +%s) - WATCH_START )) -ge "$STARTUP_SEC" ]; then
      echo "[RUNNER-WATCH] START_TIMEOUT feature=$(feature_name) — ${STARTUP_SEC}s 동안 러너 pid 도 종료 기록도 없다($( [ -d "$WORK_DIR/.runner.lock" ] && echo "락은 있고 pid 없음/죽음" || echo "락 없음")). 러너가 pid 를 쓰기 전에 실패했을 수 있다 — 러너 출력과 $(end_report) 를 확인한다"
      exit 3
    fi
    sleep 1; continue
  fi
  if [ "$pid" != "$seen_pid" ]; then
    echo "[RUNNER-WATCH] RUNNER feature=$(feature_name) pid=$pid$( [ -z "$seen_pid" ] || echo " (이전 pid $seen_pid)")"
    seen_pid="$pid"; stalled_at=""
  fi
  progress="$(latest_progress)"
  last="${progress%% *}"; file="${progress#* }"
  case "$last" in ''|*[!0-9]*) last=0; file="(감시 대상 파일 없음)";; esac
  now="$(date +%s)"; idle=$((now - last))
  stage="$(jq -r '.stage // "?"' "$WORK_DIR/run-state.json" 2>/dev/null)" || stage="?"
  if [ -n "$stalled_at" ] && [ "$last" != "$stalled_at" ]; then
    echo "[RUNNER-WATCH] RESUMED feature=$(feature_name) stage=$stage pid=$pid last=$(epoch_fmt "$last") file=$file"
    stalled_at=""
  fi
  if [ -z "$stalled_at" ] && [ "$idle" -ge "$STALL_SEC" ]; then
    tree="$(process_tree "$pid")"
    printf '%s\n%s\n' "[RUNNER-WATCH] STALL feature=$(feature_name) stage=$stage pid=$pid idle=${idle}s last=$(epoch_fmt "$last") file=$file" "$tree"
    stalled_at="$last"
  fi
  sleep "$INTERVAL"
done
