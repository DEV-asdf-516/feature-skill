#!/usr/bin/env bash
# =============================================================
# 러너 무진행 감시 (오케스트레이터가 백그라운드 러너와 함께 Monitor/백그라운드로 띄운다 — 모델 호출 0회)
# 사용: bash runner-watch.sh <피처 worktree 루트> [--stall-sec N] [--also <경로>]... [--interval N]
#   --stall-sec  진행 시각이 이만큼(초) 갱신되지 않으면 정체로 본다. 기본 1200
#   --also       .agent-work 밖의 추가 감시 파일·디렉터리(여러 번 줄 수 있다)
#   --interval   확인 주기(초). 기본 30
# 진행 시각 = .agent-work 아래 파일(archive/ 제외)과 --also 경로 중 가장 최근 수정 시각.
# 출력: [RUNNER-WATCH] STALL(정체 한 번에 한 줄 + 러너와 자손의 pid ppid %cpu etime command 줄) / RESUMED / END.
# STALL 은 실패 확정이 아니다. 러너 PID(.agent-work/.runner.lock/pid)가 없거나 끝나면 END 를 출력하고 exit 0 — 러너의 정상 종료(exit 42 등)도 같다.
# 감시자는 어떤 프로세스에도 신호를 보내지 않고, .agent-work 에 쓰지 않고, 모델을 부르지 않는다. 잘못된 인자는 exit 2.
# =============================================================
set -u

usage_error() { echo "[RUNNER-WATCH] 사용법 오류: $1 — 사용: bash runner-watch.sh <피처 worktree 루트> [--stall-sec N] [--also <경로>]... [--interval N]" >&2; exit 2; }
positive_int() { case "$1" in ''|*[!0-9]*|0*) return 1;; esac; }

ROOT=""; STALL_SEC=1200; INTERVAL=30; ALSO=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --stall-sec) [ "$#" -ge 2 ] && positive_int "$2" || usage_error "--stall-sec 는 양의 정수(초)"; STALL_SEC="$2"; shift 2;;
    --interval) [ "$#" -ge 2 ] && positive_int "$2" || usage_error "--interval 은 양의 정수(초)"; INTERVAL="$2"; shift 2;;
    --also) [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "--also 뒤에 경로가 필요하다"; ALSO+=("$2"); shift 2;;
    -*) usage_error "알 수 없는 인자 '$1'";;
    *) [ -z "$ROOT" ] || usage_error "worktree 루트는 하나만 준다('$1')"; ROOT="$1"; shift;;
  esac
done
[ -n "$ROOT" ] || usage_error "피처 worktree 루트가 필요하다"
[ -d "$ROOT/.agent-work" ] || usage_error "'$ROOT' 에 .agent-work 가 없다"
WORK_DIR="$(cd "$ROOT/.agent-work" && pwd)"
PID_FILE="$WORK_DIR/.runner.lock/pid"
FEATURE="$(jq -r '.feature // "?"' "$WORK_DIR/feature.json" 2>/dev/null)" || FEATURE="?"

# mtime 은 GNU(stat -c)·BSD(stat -f) 중 되는 쪽으로 읽는다 — 한 번 정해 두고 파일 묶음에 쓴다
if stat -c %Y "$WORK_DIR" >/dev/null 2>&1; then STAT_ARGS=(-c '%Y %n'); else STAT_ARGS=(-f '%m %N'); fi
epoch_fmt() { date -d "@$1" '+%F %T' 2>/dev/null || date -r "$1" '+%F %T' 2>/dev/null || printf '%s' "$1"; }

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

stalled_at=""
while :; do
  pid="$(runner_pid)" || { echo "[RUNNER-WATCH] END feature=$FEATURE — 러너 PID 가 없거나 끝났다($PID_FILE). 감시를 마친다"; exit 0; }
  progress="$(latest_progress)"
  last="${progress%% *}"; file="${progress#* }"
  case "$last" in ''|*[!0-9]*) last=0; file="(감시 대상 파일 없음)";; esac
  now="$(date +%s)"; idle=$((now - last))
  stage="$(jq -r '.stage // "?"' "$WORK_DIR/run-state.json" 2>/dev/null)" || stage="?"
  if [ -n "$stalled_at" ] && [ "$last" != "$stalled_at" ]; then
    echo "[RUNNER-WATCH] RESUMED feature=$FEATURE stage=$stage pid=$pid last=$(epoch_fmt "$last") file=$file"
    stalled_at=""
  fi
  if [ -z "$stalled_at" ] && [ "$idle" -ge "$STALL_SEC" ]; then
    tree="$(process_tree "$pid")"
    printf '%s\n%s\n' "[RUNNER-WATCH] STALL feature=$FEATURE stage=$stage pid=$pid idle=${idle}s last=$(epoch_fmt "$last") file=$file" "$tree"
    stalled_at="$last"
  fi
  sleep "$INTERVAL"
done
