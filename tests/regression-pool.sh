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

# ---------- 회귀 전용 역할 설정 (tests/regression.config.sh) ----------
# 운영 config.sh($SRC_CONFIG)에 회귀 덮어쓰기를 합친 유효 config 를 임시 파일로 만들고 SRC_CONFIG 를 그 파일로 바꾼다.
# 호출자는 SRC_CONFIG 를 정하고 이 파일을 source 한 직후, 승인 파일을 소모하기 전에 부른다. 이후 코드는 SRC_CONFIG 만 읽으므로 그대로다.
# 덮어쓰기 파일은 source 하지 않는다(값만 읽는다 — 임의 코드 실행 없음). 덮어쓴 값이 없으면 SRC_CONFIG 를 바꾸지 않는다.
REGRESSION_CONFIG_SUMMARY=""
regression_apply_config() {
  local file="${REGRESSION_CONFIG_FILE:-$SOURCE_ROOT/tests/regression.config.sh}" line key val role field prod merged="" changed="" bad=""
  REGRESSION_CONFIG_SUMMARY="[REGRESSION CONFIG] 운영 config.sh 의 역할 설정 그대로(덮어쓰기 없음)"
  if [ ! -f "$file" ]; then
    [ -z "${REGRESSION_CONFIG_FILE:-}" ] || { echo "[FAIL] REGRESSION_CONFIG_FILE 이 가리키는 파일이 없음: $file" >&2; exit 1; }
    echo "$REGRESSION_CONFIG_SUMMARY"; return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"; line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -n "$line" ] || continue
    case "$line" in *=*) ;; *) bad="$bad\n  형식 오류: $line"; continue;; esac
    key="${line%%=*}"; val="${line#*=}"; val="${val#\"}"; val="${val%\"}"
    case "$key" in
      REGRESSION_VALIDATOR_*|REGRESSION_REVIEWER_*|REGRESSION_FIXER_*|REGRESSION_WORKER_*) ;;
      *) bad="$bad\n  모르는 키: $key"; continue;;
    esac
    role="${key#REGRESSION_}"; field="${role##*_}"; role="${role%_*}"
    case "$field" in MODEL|EFFORT|CLI) ;; *) bad="$bad\n  모르는 키: $key"; continue;; esac
    [ -n "$val" ] || continue
    printf '%s' "$val" | grep -Eq '^[A-Za-z0-9._:/-]+$' || { bad="$bad\n  값 형식 오류: $key=\"$val\""; continue; }
    if [ "$field" = CLI ]; then case "$val" in claude|codex) ;; *) bad="$bad\n  CLI 는 claude 또는 codex: $key=\"$val\""; continue;; esac; fi
    prod="$(sed -n "s/^${role}_${field}=\"\{0,1\}\([^\"#]*\)\"\{0,1\}[[:space:]]*\(#.*\)\{0,1\}\$/\1/p" "$SRC_CONFIG" | tail -1 | sed 's/[[:space:]]*$//')"
    # 운영 값이 CHANGE_ME 면 덮어쓰지 않는다 — "CHANGE_ME 인 설정으로는 실제 호출이 나가지 않는다"는 회귀 스크립트의 CHANGE_ME 검사를 덮어쓰기가 우회하지 못하게 한다
    case "$prod" in *CHANGE_ME*) bad="$bad\n  운영 config.sh 의 ${role}_${field} 가 CHANGE_ME 다 — 운영 값을 먼저 채운다(회귀 설정으로 대신하지 않는다): $key"; continue;; esac
    if [ -z "$merged" ]; then merged="$(mktemp "${TMPDIR:-/tmp}/regression-config.XXXXXX")"; cp "$SRC_CONFIG" "$merged"; fi
    if grep -q "^${role}_${field}=" "$merged"; then
      sed -i.bak "s|^${role}_${field}=.*|${role}_${field}=\"$val\"   # tests/regression.config.sh 덮어쓰기|" "$merged" && rm -f "$merged.bak"
    else
      printf '%s_%s="%s"   # tests/regression.config.sh 덮어쓰기\n' "$role" "$field" "$val" >> "$merged"
    fi
    changed="$changed ${role}_${field}=$val(운영 ${prod:-빈 값})"
  done < "$file"
  if [ -n "$bad" ]; then printf '[FAIL] 회귀 설정 %s 오류 — 승인 파일을 소모하지 않고 멈춘다:%b\n' "$file" "$bad" >&2; exit 1; fi
  if [ -n "$changed" ]; then
    SRC_CONFIG="$merged"
    REGRESSION_CONFIG_SUMMARY="[REGRESSION CONFIG] 운영과 다른 역할 설정($file):$changed — 이 결과는 운영 설정의 판정 증거가 아니다"
  fi
  echo "$REGRESSION_CONFIG_SUMMARY"
}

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
