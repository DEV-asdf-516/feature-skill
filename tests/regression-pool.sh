#!/usr/bin/env bash
# =============================================================
# tests/regression-pool.sh — 유료 회귀 스크립트(validator-/reviewer-/worker-regression.sh) 공용 사례 실행기. source 해서 쓴다(실행 파일 아님).
#
# 사례 하나 = 호출자가 정한 함수 하나(인자: case_dir). 그 함수는 사람이 읽을 출력을 stdout 에 쓰고 판정을 결과 파일에 남긴다:
#   regression_note key=value     보조 집계(예: gate=1, invalid=1, skipped=1)
#   regression_result STATUS      PASS | FAIL | ERROR(실행·출력 오류 — 판정이 아니다)
# 실행기는 사례마다 서브셸을 띄워 출력을 $SCRATCH/<사례>.out 에 모으고, 끝난 사례의 출력을 통째로 보여 준다(사례끼리 섞이지 않는다).
# 결과 파일이 없거나 status 가 없으면 ERROR 로 집계한다(사례 서브셸이 중간에 죽은 경우).
#
# 동시 실행 수: -j N (기본 1, 최대 4). 1 이면 종전처럼 한 번에 하나다.
# 병렬(2 이상)일 때는 첫 사례를 혼자 먼저 돌리고, 그 사례가 ERROR 로 끝나면 나머지를 띄우지 않는다 —
#   하네스·환경 결함이 동시에 여러 유료 호출을 태우지 않게 한다. 직렬은 종전처럼 끝까지 진행한다.
# 부모가 INT/TERM 을 받으면 아직 도는 사례 서브셸과 그 자식(codex·claude 포함)을 함께 끝낸다.
# bash 3.2 호환(wait -n · 연관 배열 없음). 사례 경로는 인자 그대로 받는다(호출자는 배열 "${a[@]}" 로 넘긴다 — 경로에 공백이 있을 수 있다).
# 실행 중 목록(_RP_RUNNING)만 공백 구분 문자열이다 — 항목은 pid:사례 이름이고 사례 이름(case-*)에는 공백이 없다.
# =============================================================

REGRESSION_JOBS=1
REGRESSION_SHIFT=0
REGRESSION_STOPPED=0
_RP_RUNNING=""
_RP_CANARY_DONE=0

regression_parse_jobs() { # "$@" → REGRESSION_JOBS, REGRESSION_SHIFT(앞에서 소비한 인자 수 — 호출자가 shift 한다)
  REGRESSION_JOBS=1; REGRESSION_SHIFT=0
  if [ "${1:-}" = "-j" ]; then
    [ "$#" -ge 2 ] || { echo "[FAIL] -j 뒤에 동시 실행 수(1~4)가 필요하다" >&2; exit 1; }
    REGRESSION_JOBS="$2"; REGRESSION_SHIFT=2
  fi
  case "$REGRESSION_JOBS" in
    1|2|3|4) ;;
    *) echo "[FAIL] -j 는 1~4 만 허용한다(받은 값: '$REGRESSION_JOBS') — 유료 호출을 한꺼번에 많이 띄우지 않는다" >&2; exit 1;;
  esac
}

regression_note() { printf '%s\n' "$@" >> "$REGRESSION_RESULT_FILE"; }
regression_result() { printf 'status=%s\n' "$1" >> "$REGRESSION_RESULT_FILE"; }

regression_status_of() { # case-name → PASS|FAIL|ERROR (결과 없음 = ERROR)
  local f="$SCRATCH/$1.result" s=""
  [ -f "$f" ] && s="$(sed -n 's/^status=//p' "$f" | tail -1)"
  case "$s" in PASS|FAIL|ERROR) printf '%s' "$s";; *) printf 'ERROR';; esac
}
regression_note_of() { # case-name key → 값(없으면 빈 문자열)
  [ -f "$SCRATCH/$1.result" ] && sed -n "s/^$2=//p" "$SCRATCH/$1.result" | tail -1
  return 0
}

_rp_launch() { # runner case_dir
  local name; name="$(basename "$2")"
  echo "[시작] $name"
  # 사례 서브셸은 조건문 문맥(|| · if · !) 밖에서 '평범한 명령'으로 돌려야 set -e 가 살아 있다 — bash 는 그 문맥 안의
  # 함수·서브셸 전부에서 errexit 를 끄고, 안에서 set -e 를 다시 해도 켜지지 않는다. 그래서 바깥 서브셸만 set +e 로 rc 를 받는다.
  (
    set +e
    ( set -e; REGRESSION_RESULT_FILE="$SCRATCH/$name.result"; : > "$REGRESSION_RESULT_FILE"; "$1" "$2" ) > "$SCRATCH/$name.out" 2>&1
    echo "$?" > "$SCRATCH/$name.rc"
  ) &
  _RP_RUNNING="$_RP_RUNNING $!:$name"
}

_rp_reap() { # 끝난 사례(rc 파일이 생겼거나 프로세스가 없음)의 출력을 보여 주고 목록에서 뺀다
  local entry pid name keep=""
  for entry in $_RP_RUNNING; do
    pid="${entry%%:*}"; name="${entry#*:}"
    if [ ! -f "$SCRATCH/$name.rc" ] && kill -0 "$pid" 2>/dev/null; then keep="$keep $entry"; continue; fi
    wait "$pid" 2>/dev/null || true
    cat "$SCRATCH/$name.out" 2>/dev/null || true
    if ! grep -q '^status=' "$SCRATCH/$name.result" 2>/dev/null; then
      echo "  [FAIL] 사례가 판정을 남기기 전에 끝났다(exit $(cat "$SCRATCH/$name.rc" 2>/dev/null || echo '?')) — ERROR 로 집계. 출력: $SCRATCH/$name.out"
    fi
  done
  _RP_RUNNING="$keep"
}

_rp_count() { set -- $_RP_RUNNING; echo "$#"; }
_rp_wait_all() { while [ "$(_rp_count)" -gt 0 ]; do sleep 1; _rp_reap; done; }

_rp_kill_tree() { # pid — 자식부터 끝낸다(서브셸만 죽이면 codex·claude 가 고아로 남는다)
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do _rp_kill_tree "$c"; done
  kill -TERM "$1" 2>/dev/null || true
}
_rp_kill_all() {
  local entry
  for entry in $_RP_RUNNING; do _rp_kill_tree "${entry%%:*}"; done
  _RP_RUNNING=""
}

regression_run_cases() { # runner case_dir... — 항상 0 을 반환한다(호출자는 평범한 명령으로 부른다: '|| …' 로 부르면 위 _rp_launch 의
  # 사례 서브셸까지 errexit 가 꺼진다). 병렬 첫 사례가 ERROR 면 나머지를 띄우지 않고 REGRESSION_STOPPED=1 로 알린다.
  local runner="$1" case_dir
  shift
  trap '_rp_kill_all; exit 130' INT
  trap '_rp_kill_all; exit 143' TERM
  for case_dir in "$@"; do
    [ "$REGRESSION_STOPPED" = 0 ] || break
    if [ "$REGRESSION_JOBS" -gt 1 ] && [ "$_RP_CANARY_DONE" = 0 ]; then
      _RP_CANARY_DONE=1
      _rp_launch "$runner" "$case_dir"; _rp_wait_all
      if [ "$(regression_status_of "$(basename "$case_dir")")" = ERROR ]; then
        echo "[STOP] 첫 사례 $(basename "$case_dir") 가 실행·출력 오류로 끝났다 — 나머지 사례를 병렬로 띄우지 않는다(하네스·환경부터 확인한 뒤 다시 실행)"
        REGRESSION_STOPPED=1
      fi
      continue
    fi
    while [ "$(_rp_count)" -ge "$REGRESSION_JOBS" ]; do sleep 1; _rp_reap; done
    _rp_launch "$runner" "$case_dir"
  done
  _rp_wait_all
  trap - INT TERM
  return 0
}
