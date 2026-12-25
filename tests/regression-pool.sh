#!/usr/bin/env bash
# =============================================================
# tests/regression-pool.sh — 유료 회귀 스크립트(validator-/reviewer-/worker-regression.sh) 공용 사례 실행기. source 해서 쓴다(실행 파일 아님).
#
# 사례 하나 = 호출자가 정한 함수 하나(인자: case_dir). 그 함수는 사람이 읽을 출력을 stdout 에 쓰고 판정을 결과 파일에 남긴다:
#   regression_note key=value     보조 집계(예: gate=1, invalid=1, skipped=1)
#   regression_result STATUS      PASS | FAIL | ERROR(실행·출력 오류 — 판정이 아니다)
# NOT_RUN 은 사례 함수가 아니라 실행기가 정한다: 그 조건의 backend 를 헤드리스로 몰 수 없는 사례는 띄우지 않고 이유와 함께 남긴다(아래 '실행 조건과 실행 기록').
# 실행기는 사례마다 서브셸을 띄워 출력을 $SCRATCH/<사례>.out 에 모으고, 끝난 사례의 출력을 통째로 보여 준다(사례끼리 섞이지 않는다).
# 결과 파일이 없거나 status 가 없으면 ERROR 로 집계한다(사례 서브셸이 중간에 죽은 경우).
#
# 동시 실행 수: -j N (기본 1, 최대 4). 1 이면 종전처럼 한 번에 하나다.
# 병렬(2 이상)일 때는 첫 사례를 혼자 먼저 돌리고, 그 사례가 ERROR 로 끝나면 나머지를 띄우지 않는다 —
#   하네스·환경 결함이 동시에 여러 유료 호출을 태우지 않게 한다. 직렬은 종전처럼 끝까지 진행한다.
# 부모가 INT/TERM 을 받으면(regression_record_start 부터 regression_finish 까지) 아직 도는 사례 서브셸과 그 자식(codex·claude 포함)을 함께 끝내고
#   run-record.json 을 interrupted 로 확정한다 — 끝난 사례는 결과 그대로, 돌던 사례는 INTERRUPTED, 띄우지 않은 사례는 NOT_STARTED.
# bash 3.2 호환(wait -n · 연관 배열 없음). 사례 경로는 인자 그대로 받는다(호출자는 배열 "${a[@]}" 로 넘긴다 — 경로에 공백이 있을 수 있다).
# 실행 중 목록(_RP_RUNNING)만 공백 구분 문자열이다 — 항목은 pid:사례 이름이고 사례 이름(case-*)에는 공백이 없다.
# =============================================================

# ---------- 운영 설정 스냅샷 ----------
# 회귀가 기록하고 사례에 넣는 설정은 이 프로젝트에서 러너의 로더가 줄 설정이어야 한다. 그래서 실행마다 한 번, 로더를 흉내 낸 새 bash 에서 얻는다:
#   cwd 는 프로젝트 루트($SOURCE_ROOT), 지금 환경을 상속, 운영 paths.sh 의 feature_paths_establish 로 설정 파일과 로더 경로 변수를 정하고,
#   bootstrap.sh 처럼 소유권 판정(source 전) 뒤 러너의 셸 옵션(set -euo pipefail)으로 source 한다(출력 버림, stdin 은 /dev/null).
#   bootstrap 의 CHANGE_ME 가드는 거치지 않는다 — 사례가 TEST_CMD·LINT_CMD 를 true 로 채운다(모델·effort 의 CHANGE_ME 는 regression_change_me 가 본다).
# 결과는 정적 스냅샷이다: source 가 만들거나 바꾼 셸 변수만 다시 source 해도 같은 값이 되는 대입(%q, export 는 그대로, 사라진 이름은 unset)으로 적는다.
#   셸 내부 변수와 로더 경로 변수는 빼고, 값 안의 로더 경로(FEATURE_SKILL_DIR·PROJECT_ROOT)는 그 변수 참조로 남긴다 — 사례의 로더가 사례 경로로 채운다.
#   역할 라우팅 값(*_MODEL·*_EFFORT·*_CLI·*_SERVICE_TIER·CLAUDE_/CODEX_BACKEND·CLAUDE_/CODEX_BIN)만은 참조 없이 운영 값 그대로 적는다 — 사례도 운영에서 정해진 모델·CLI 로 돈다.
#   그래서 사례에 복사한 뒤에도, 어느 cwd 에서 읽어도 값이 같다. 함수·연관 배열·특수 속성처럼 옮길 수 없는 것이 있으면 승인 파일을 소모하기 전에 멈춘다.
# 같은 셸에서 그 설정의 PATH·변수로 CLAUDE_BIN·CODEX_BIN 을 절대 경로로 정해 둔다(상대 경로는 프로젝트 루트 기준) — regression_require_bins 가 쓴다.
REGRESSION_PROD_CONFIG=""   # 덮어쓰기 전의 운영 설정 스냅샷
REGRESSION_PROJECT_ROOT=""  # 로더가 정한 PROJECT_ROOT·FEATURE_SKILL_DIR — 스냅샷의 두 참조를 하네스에서 읽을 때 쓴다
REGRESSION_FEATURE_SKILL_DIR=""
_RP_TEMPS=""                # 이번 실행의 임시 파일(%q 목록)
_rp_temp() { # 변수이름 → 그 변수에 새 임시 파일. 어떤 종료(정상·오류·신호 — _rp_interrupt 도 exit 한다)에서도 지운다. 남으면 다음 실행의 후보 tree 에 든다
  # 명령 치환 안에서 부르지 않는다 — 목록과 trap 이 서브셸에만 남는다
  local f dir
  f="$(mktemp "${TMPDIR:-/tmp}/regression-config.XXXXXX")" || { echo "[FAIL] 임시 설정 파일을 만들지 못했다 — 승인 파일은 소모하지 않았다" >&2; exit 1; }
  # 상대 TMPDIR 이면 cd 한 셸(스냅샷)이 다른 파일을 쓴다 — 만든 자리에서 절대 경로로 굳힌다
  dir="$(cd "$(dirname "$f")" && pwd -P)" || { echo "[FAIL] 임시 설정 파일 $f 의 절대 경로를 정하지 못했다 — 승인 파일은 소모하지 않았다" >&2; rm -f "$f"; exit 1; }
  f="$dir/$(basename "$f")"
  _RP_TEMPS="$_RP_TEMPS $(printf '%q' "$f")"
  trap "rm -f $_RP_TEMPS" EXIT
  printf -v "$1" '%s' "$f"
}
_RP_SNAPSHOT_CODE='
__rp_root="$1" __rp_snap="$2" __rp_bins="$3"
set -euo pipefail
source "$__rp_root/.claude/skills/feature/scripts/lib/paths.sh"
feature_paths_establish
source "$FEATURE_SKILL_DIR/scripts/lib/config-layout.sh"
[ -f "$FEATURE_CONFIG_FILE" ] || { echo "config.sh 없음: $FEATURE_CONFIG_FILE" >&2; exit 1; }
__rp_rc=0; __rp_bad="$(feature_config_runtime_lines "$FEATURE_CONFIG_FILE")" || __rp_rc=$?
[ "$__rp_rc" = 0 ] || { echo "로더가 source 전에 거부하는 config 다(런타임 소유 줄 또는 판정 실패, 코드 $__rp_rc): $FEATURE_CONFIG_FILE ${__rp_bad}" >&2; exit 1; }
__rp_names() { compgen -v | while IFS= read -r __rp_n; do
  case "$__rp_n" in __rp_*|BASH|BASH_*|BASHOPTS|BASHPID|FUNCNAME|LINENO|RANDOM|SRANDOM|SECONDS|EPOCHSECONDS|EPOCHREALTIME|PIPESTATUS|_|PWD|OLDPWD|SHLVL|SHELLOPTS|HISTCMD|COLUMNS|LINES|DIRSTACK|GROUPS|COMP_*|FEATURE_SKILL_DIR|PROJECT_ROOT|FEATURE_CONFIG_FILE|FEATURE_LAYOUT|FEATURE_ORIGIN_ROOT|FEATURE_PROJECT_ROOT) ;;
    *) printf "%s\n" "$__rp_n";; esac; done; }
__rp_q() { local v="$1" out="" tok val pre best besttok
  while :; do
    besttok=""
    for tok in FEATURE_SKILL_DIR PROJECT_ROOT; do
      val="${!tok}"; [ -n "$val" ] || continue
      case "$v" in *"$val"*) pre="${v%%"$val"*}"; if [ -z "$besttok" ] || [ "${#pre}" -lt "${#best}" ]; then best="$pre"; besttok="$tok"; fi;; esac
    done
    [ -n "$besttok" ] || break
    [ -z "$best" ] || out="$out$(printf "%q" "$best")"
    out="$out\"\$$besttok\""; val="${!besttok}"; v="${v#*"$val"}"
  done
  [ -z "$v" ] || out="$out$(printf "%q" "$v")"
  printf "%s" "${out:-\"\"}"
}
__rp_bin() { local p=""
  case "$1" in "") ;; /*) p="$1";; */*) p="$PROJECT_ROOT/$1";; *) p="$(type -P "$1")";; esac
  case "$p" in ""|/*) ;; *) p="$PROJECT_ROOT/$p";; esac
  printf "%q" "$p"
}
__rp_w() { printf "$@" || __rp_wf=1; }
__rp_before=" "
for __rp_n in $(__rp_names); do __rp_before="$__rp_before$__rp_n "; printf -v "__rp_b_$__rp_n" "%s" "$(declare -p "$__rp_n")"; done
__rp_funcs="$(declare -f)" __rp_fnames="$(declare -F)"
source "$FEATURE_CONFIG_FILE" < /dev/null > /dev/null 2>&1
__rp_rc=$?
set +euo pipefail
# config 가 set +e 를 하면 return N 뒤에도 여기 온다 — bootstrap.sh 처럼 source 의 종료 코드로 가린다
[ "$__rp_rc" = 0 ] || { echo "config source 가 종료 코드 $__rp_rc 로 끝났다: $FEATURE_CONFIG_FILE" >&2; exit 1; }
[ "$__rp_funcs" = "$(declare -f)" ] || { echo "config 가 함수를 정의하거나 바꿨다 — 정적 스냅샷으로 옮길 수 없다(새 이름: $(declare -F | grep -vxF "$__rp_fnames" | sed "s/^declare -f //" | tr "\n" " "))" >&2; exit 1; }
__rp_after=" " __rp_bad="" __rp_wf=0
{
  for __rp_n in $(__rp_names); do
    __rp_after="$__rp_after$__rp_n "
    __rp_p="$(declare -p "$__rp_n")"; __rp_bv="__rp_b_$__rp_n"
    case "$__rp_before" in *" $__rp_n "*) [ "${!__rp_bv}" != "$__rp_p" ] || continue;; esac
    __rp_a="${__rp_p#declare -}"; __rp_a="${__rp_a%% *}"
    case "$__rp_a" in
      -|x) if [ -z "${!__rp_n+set}" ]; then __rp_bad="$__rp_bad $__rp_n(값 없는 선언)"; continue; fi
           [ "$__rp_a" = - ] || __rp_w "export "
           # 라우팅 값은 운영에서 정해진 값 그대로다 — 사례 경로로 다시 풀리면 계획과 다른 모델·CLI 가 된다
           case "$__rp_n" in
             *_MODEL|*_EFFORT|*_CLI|*_SERVICE_TIER|CLAUDE_BACKEND|CODEX_BACKEND|CLAUDE_BIN|CODEX_BIN) __rp_w "%s=%q\n" "$__rp_n" "${!__rp_n}";;
             *) __rp_w "%s=%s\n" "$__rp_n" "$(__rp_q "${!__rp_n}")";;
           esac;;
      a) eval "__rp_keys=(\"\${!$__rp_n[@]}\")"; __rp_w "%s=(" "$__rp_n"
         for __rp_k in ${__rp_keys[@]+"${__rp_keys[@]}"}; do eval "__rp_v=\"\${$__rp_n[$__rp_k]}\""; __rp_w " [%s]=%s" "$__rp_k" "$(__rp_q "$__rp_v")"; done
         __rp_w " )\n";;
      *) __rp_bad="$__rp_bad $__rp_n(속성 -$__rp_a)";;
    esac
  done
  for __rp_n in $__rp_before; do case "$__rp_after" in *" $__rp_n "*) ;; *) __rp_w "unset %s\n" "$__rp_n";; esac; done
} > "$__rp_snap" || __rp_wf=1
[ "$__rp_wf" = 0 ] || { echo "스냅샷을 쓰지 못했다: $__rp_snap" >&2; exit 1; }
[ -z "$__rp_bad" ] || { echo "정적 스냅샷으로 옮길 수 없는 변수:$__rp_bad" >&2; exit 1; }
printf "_RP_BIN_RAW_claude=%q\n_RP_BIN_claude=%s\n_RP_BIN_RAW_codex=%q\n_RP_BIN_codex=%s\nREGRESSION_PROJECT_ROOT=%q\nREGRESSION_FEATURE_SKILL_DIR=%q\n" \
  "${CLAUDE_BIN-}" "$(__rp_bin "${CLAUDE_BIN-}")" "${CODEX_BIN-}" "$(__rp_bin "${CODEX_BIN-}")" "$PROJECT_ROOT" "$FEATURE_SKILL_DIR" > "$__rp_bins" \
  || { echo "실행 파일 정보를 쓰지 못했다: $__rp_bins" >&2; exit 1; }
printf "sourced\n"'
_rp_snapshot() { # → REGRESSION_PROD_CONFIG·SRC_CONFIG(스냅샷), CLI 실행 파일 해석값. 실패하면 승인 파일을 소모하기 전에 exit 1
  local snap bins out rc=0
  _rp_temp snap; _rp_temp bins
  out="$(cd "$SOURCE_ROOT" && bash -c "$_RP_SNAPSHOT_CODE" _ "$SOURCE_ROOT" "$snap" "$bins")" || rc=$?
  # 도중 exit 0 도 끝까지 읽은 것이 아니다 — 마지막 표식으로 가린다
  [ "$rc" = 0 ] && [ "$out" = sourced ] || { echo "[FAIL] CONFIG_SOURCE_FAILED: 이 프로젝트의 운영 설정을 로더처럼 끝까지 source 하지 못했다(경로 확정 실패·소유권 판정·문법 오류·return N·마지막 명령이나 set -e 아래 명령의 실패·도중 exit, 종료 코드 $rc) — 승인 파일은 소모하지 않았다" >&2; exit 1; }
  source "$bins"
  REGRESSION_PROD_CONFIG="$snap"; SRC_CONFIG="$snap"
}

# ---------- 회귀 전용 역할 설정 (tests/regression.config.sh) ----------
# 운영 설정 스냅샷에 회귀 덮어쓰기를 합친 유효 config 를 임시 파일로 만들고 SRC_CONFIG 를 그 파일로 바꾼다.
# 호출자는 이 파일을 source 한 직후, 승인 파일을 소모하기 전에 부른다. 이후 코드는 SRC_CONFIG 만 읽는다.
# 덮어쓰기 파일은 source 하지 않는다(값만 읽는다 — 임의 코드 실행 없음). 덮어쓴 값이 없으면 SRC_CONFIG 는 스냅샷 그대로다.
REGRESSION_CONFIG_SUMMARY=""
regression_apply_config() {
  _rp_snapshot
  if [ "$REGRESSION_CONDITIONS" = production ]; then
    [ -z "${REGRESSION_CONFIG_FILE:-}" ] || { echo "[FAIL] --conditions production 은 덮어쓰기를 쓰지 않는데 REGRESSION_CONFIG_FILE 이 지정됐다: $REGRESSION_CONFIG_FILE" >&2; exit 1; }
    REGRESSION_CONFIG_SUMMARY="[REGRESSION CONFIG] 운영 조건(production) — 운영 config.sh 의 역할 모델·effort·CLI·backend 그대로"
    echo "$REGRESSION_CONFIG_SUMMARY"; return 0
  fi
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
    prod="$(regression_config_value "$SRC_CONFIG" "${role}_${field}")" || { bad="$bad\n  운영 설정 스냅샷을 끝까지 source 하지 못했다: $SRC_CONFIG"; continue; }
    # 운영 값이 CHANGE_ME 면 덮어쓰지 않는다 — "CHANGE_ME 인 설정으로는 실제 호출이 나가지 않는다"는 회귀 스크립트의 CHANGE_ME 검사를 덮어쓰기가 우회하지 못하게 한다
    case "$prod" in *CHANGE_ME*) bad="$bad\n  운영 config.sh 의 ${role}_${field} 가 CHANGE_ME 다 — 운영 값을 먼저 채운다(회귀 설정으로 대신하지 않는다): $key"; continue;; esac
    if [ -z "$merged" ]; then _rp_temp merged; cp "$SRC_CONFIG" "$merged"; fi
    config_fixture_set "$merged" "${role}_${field}" "$val"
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
REGRESSION_CONDITIONS=override
REGRESSION_RESOLVE=0
REGRESSION_ARGS=()
REGRESSION_STOPPED=0
_RP_RUNNING=""
_RP_CANARY_DONE=0

regression_parse_args() { # "$@" → REGRESSION_JOBS · REGRESSION_CONDITIONS · REGRESSION_RESOLVE · REGRESSION_ARGS(옵션을 뺀 인자)
  # 옵션은 위치와 무관하게 읽는다 — 사례 이름 뒤에 적은 --resolve 를 놓치면 무과금으로 물은 실행이 유료 호출로 간다
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -j) [ "$#" -ge 2 ] || { echo "[FAIL] -j 뒤에 동시 실행 수(1~4)가 필요하다" >&2; exit 1; }
          REGRESSION_JOBS="$2"; shift 2;;
      --conditions) [ "$#" -ge 2 ] || { echo "[FAIL] --conditions 뒤에 production 또는 override 가 필요하다" >&2; exit 1; }
          REGRESSION_CONDITIONS="$2"; shift 2;;
      --resolve) REGRESSION_RESOLVE=1; shift;;
      -*) echo "[FAIL] 모르는 옵션: $1 (쓸 수 있는 옵션: -j N, --conditions production|override, --resolve)" >&2; exit 1;;
      *) REGRESSION_ARGS+=("$1"); shift;;
    esac
  done
  case "$REGRESSION_JOBS" in
    1|2|3|4) ;;
    *) echo "[FAIL] -j 는 1~4 만 허용한다(받은 값: '$REGRESSION_JOBS') — 유료 호출을 한꺼번에 많이 띄우지 않는다" >&2; exit 1;;
  esac
  case "$REGRESSION_CONDITIONS" in
    production|override) ;;
    *) echo "[FAIL] --conditions 는 production 또는 override 다(받은 값: '$REGRESSION_CONDITIONS')" >&2; exit 1;;
  esac
}

# ---------- 실행 조건과 실행 기록 ----------
# 조건은 둘이다: override(기본 — tests/regression.config.sh 덮어쓰기, 스크립트에 따라 legacy backend 강제) / production(덮어쓰기도 강제도 없음).
# 호출자 순서: regression_parse_args → regression_apply_config → regression_conditions_init ROLE → 고른 사례마다 regression_plan_case
#   → regression_conditions_begin(승인 게이트 앞 — --resolve 이거나 띄울 사례가 없으면 여기서 끝난다) → 승인 파일 확인 → regression_require_bins → 승인 파일 소모
#   → regression_scratch → regression_record_start
#   → regression_run_cases → regression_finish
# 기록은 $SCRATCH/run-record.json 이다. 요청값(requested)과 관측값(observed)을 따로 적고, 이미 있는 산출물에서 관측하지 못한 값은 "unobserved" 로 둔다.
# 헤드리스로 몰 수 없는 경우:
#   claude_native — 러너는 요청을 발행하고 exit 42 로 끝난다. 실행은 대화형 메인 세션의 Agent 도구가, 결과 캡처는 그 세션의 훅이 한다(scripts/native-agent-bridge.sh).
#   Round 2 사례의 codex_app_server — 가짜 Round 1 호출이 CLI 규약(codex exec -o · claude -p)만 흉내 낸다.
REGRESSION_NOT_RUN_EXIT=4   # 실패는 없지만 NOT_RUN 사례가 있다(1 = 실패·실행 오류, 3 = 승인 없음)
REGRESSION_NOT_RUN=0
REGRESSION_ROLE=""
REGRESSION_PLAN=""          # 고른 사례마다 JSON 한 줄
REGRESSION_CANDIDATE=null

# 설정값은 스냅샷(또는 덮어쓰기를 합친 것)을 새 bash 에서 source 해 얻는다 — 지금 환경을 상속(사례 실행이 물려받는 것과 같다), 스냅샷의 $PROJECT_ROOT·$FEATURE_SKILL_DIR 는 로더가 정한 값.
# 하네스 셸에는 설정 이름의 변수를 만들지 않는다(사례 안에서 source 하는 로더의 ${X:-기본값} 이 그 값을 집어 가지 않게).
_rp_effective() { # config code [인자...] → config 를 끝까지 source 한 셸에서 router.sh 와 함께 돈 code 의 stdout. 끝까지 source 하지 못하면 1
  local out rc=0
  out="$(PROJECT_ROOT="$REGRESSION_PROJECT_ROOT" FEATURE_SKILL_DIR="$REGRESSION_FEATURE_SKILL_DIR" bash -c '__rp_code="$3"; source "$1" < /dev/null > /dev/null 2>&1 || exit 1; printf "sourced\n"
    source "$2"; shift 3; eval "$__rp_code"' _ "$1" "$SOURCE_ROOT/.claude/skills/feature/scripts/lib/backend/router.sh" "$2" "${@:3}")" || rc=$?
  # 도중 exit 0 도 끝까지 읽은 것이 아니다 — source 뒤의 표식으로 가린다
  [ "$rc" = 0 ] && [ "${out%%$'\n'*}" = sourced ] || return 1
  out="${out#sourced}"; printf '%s' "${out#$'\n'}"
}
regression_config_value() { _rp_effective "$1" 'printf "%s" "${!1-}"' "$2"; } # config NAME → 유효 값
_RP_FORCE='if [ "$1" = legacy ]; then CLAUDE_BACKEND=legacy_cli; CODEX_BACKEND=legacy_exec; fi; '
regression_route() { _rp_effective "$SRC_CONFIG" "$_RP_FORCE"'"$2" "$3"' "$1" "$2" "$3"; } # configured|legacy 라우터함수 ROLE → 그 설정에서 함수의 출력
_rp_binding() { # ROLE config configured|legacy → {model,effort,cli,backend[,error]} — 라우팅은 production router.sh 에 묻는다
  _rp_effective "$2" "$_RP_FORCE"'__rp_cli=""; __rp_backend=""; __rp_error=""
    if ! __rp_cli="$(role_cli "$2" 2>&1)"; then __rp_error="$__rp_cli"; __rp_cli=""
    elif ! __rp_backend="$(role_backend "$2" 2>&1)"; then __rp_error="$__rp_backend"; __rp_backend=""; fi
    jq -nc --arg m "$(role_model "$2")" --arg e "$(role_effort "$2")" --arg c "$__rp_cli" --arg b "$__rp_backend" --arg err "$__rp_error" "$3"' "$3" "$1" '
    def known: if . == "" then "unresolved" else . end;
    {model:($m|known), effort:($e|known), cli:($c|known), backend:($b|known)} + (if $err == "" then {} else {error:$err} end)' \
  || jq -nc --arg f "$2" '{model:"unresolved", effort:"unresolved", cli:"unresolved", backend:"unresolved",
       error:"CONFIG_SOURCE_FAILED: \($f) 를 끝까지 source 하지 못했다(문법 오류·return N·마지막 명령의 실패·도중 exit)"}'
}
regression_conditions_init() { # ROLE
  REGRESSION_ROLE="$1"
  case "${REGRESSION_EVALUATED_EXECUTOR:-}" in
    ""|mock) ;;
    *) echo "[FAIL] REGRESSION_EVALUATED_EXECUTOR 는 비우거나 mock 이다(받은 값: '$REGRESSION_EVALUATED_EXECUTOR') — 승인 파일은 소모하지 않았다" >&2; exit 1;;
  esac
  _RP_PROD_BINDING="$(_rp_binding "$1" "$REGRESSION_PROD_CONFIG" configured)"
  _RP_BINDING="$(_rp_binding "$1" "$SRC_CONFIG" configured)"
  _RP_LEGACY_BINDING="$(_rp_binding "$1" "$SRC_CONFIG" legacy)"
}
_rp_case_binding() { # force_legacy → 이 사례가 요청하는 설정
  if [ "$REGRESSION_CONDITIONS" = override ] && [ "$1" = 1 ]; then printf '%s' "$_RP_LEGACY_BINDING"; else printf '%s' "$_RP_BINDING"; fi
}
regression_blocked_reason() { # force_legacy(0|1: override 에서 legacy backend 로 돌린다) fake_routes → NOT_RUN 이유(띄울 수 있으면 빈 문자열)
  # fake_routes: 빈 값 = 가짜 CLI 없음. "ROLE:claude|codex|any ..." = 가짜가 CLI 규약으로 대신 받는 역할과 그 가짜가 받는 CLI
  local backend route role want cli
  backend="$(_rp_case_binding "$1" | jq -r .backend)"
  if [ "$backend" = claude_native ]; then printf 'BACKEND_NOT_HEADLESS:native'; return 0; fi
  [ -n "$2" ] || return 0
  case "$backend" in
    codex_cli|claude_cli) ;;
    *) printf 'FIXTURE_NEEDS_CLI_BACKEND:%s' "${backend#codex_}"; return 0;;
  esac
  for route in $2; do
    role="${route%%:*}"; want="${route#*:}"
    # 가짜를 쓰는 사례는 두 backend 를 legacy 로 강제한 설정에서 돈다 — 가짜가 받지 않는 CLI 로 간 호출은 가짜의 실제 CLI 통과로 유료 호출이 된다
    cli="$(_rp_binding "$role" "$SRC_CONFIG" legacy | jq -r .cli)"
    case "$want:$cli" in
      any:claude|any:codex|claude:claude|codex:codex) ;;
      *) printf 'FIXTURE_ROLE_NOT_COVERED:%s=%s(fake:%s)' "$role" "$cli" "$want"; return 0;;
    esac
  done
}
regression_plan_case() { # name round force_legacy fake_routes mocked_json([{role,step,replaced_by}])
  REGRESSION_PLAN="$REGRESSION_PLAN$(jq -nc --arg case "$1" --argjson round "$2" --arg role "$REGRESSION_ROLE" --argjson req "$(_rp_case_binding "$3")" \
    --argjson conf "$_RP_BINDING" --arg reason "$(regression_blocked_reason "$3" "$4")" --argjson mocked "$5" '
    {case:$case, round:$round, evaluated_role:$role, requested:$req, backend_forced:($req.backend != $conf.backend),
     not_run_reason:(if $reason == "" then null else $reason end), mocked:$mocked}')"$'\n'
}
regression_not_run_reason() { # name → 이유(띄울 수 있으면 빈 문자열)
  jq -r --arg c "$1" 'select(.case == $c) | .not_run_reason // empty' <<< "$REGRESSION_PLAN"
}
regression_case_cli() { jq -r --arg c "$1" 'select(.case == $c) | .requested.cli' <<< "$REGRESSION_PLAN"; } # name → 평가 역할의 요청 CLI

# 실제 CLI 실행 파일 — 래퍼(regression_capture_wrapper)가 이 경로로 넘긴다. 쓰지 않는 CLI 이고 설치돼 있지 않으면 빈 값(래퍼가 호출을 거절한다)
REGRESSION_REAL_CLAUDE=""
REGRESSION_REAL_CODEX=""
regression_require_bins() { # 공용 도구... — 승인 파일을 소모하기 직전에 부른다. 띄울 사례의 평가 역할 CLI 실행 파일은 반드시 있어야 한다
  local tool cli name bin path needed
  for tool in "$@"; do command -v "$tool" >/dev/null 2>&1 || { echo "[FAIL] '$tool' 미설치 — 승인 파일은 소모하지 않았다" >&2; exit 1; }; done
  needed=" $(jq -rs 'map(select(.not_run_reason == null) | .requested.cli) | unique | join(" ")' <<< "$REGRESSION_PLAN") "
  for cli in claude codex; do
    if [ "$cli" = claude ]; then name=CLAUDE_BIN; else name=CODEX_BIN; fi
    # 경로는 스냅샷을 만든 셸이 그 설정의 PATH·변수로 정한 절대 경로다(_rp_snapshot) — 여기서는 있는지·실행할 수 있는지만 본다
    bin="_RP_BIN_RAW_$cli"; bin="${!bin}"; path="_RP_BIN_$cli"; path="${!path}"
    [ -f "$path" ] && [ -x "$path" ] || path=""
    case "$needed" in
      *" $cli "*) [ -n "$path" ] || { echo "[FAIL] 평가 역할 $REGRESSION_ROLE 의 CLI 실행 파일 '$bin'($name, 프로젝트 루트 $SOURCE_ROOT 기준)이 없거나 실행할 수 없다 — 승인 파일은 소모하지 않았다" >&2; exit 1; };;
    esac
    if [ "$cli" = claude ]; then REGRESSION_REAL_CLAUDE="$path"; else REGRESSION_REAL_CODEX="$path"; fi
  done
}
regression_change_me() { # NAME... → SRC_CONFIG 에서 유효 값에 CHANGE_ME 가 든 이름(공백 구분). source 하지 못하면 1
  _rp_effective "$SRC_CONFIG" 'for n; do case "${!n-}" in *CHANGE_ME*) printf "%s " "$n";; esac; done' "$@"
}
# target ROLE=실행파일... → 사례 config 를 러너의 로더로 사례 디렉터리에서 읽어 role_bin 이 모두 같고, 평가 역할($REGRESSION_ROLE)이면 model·effort·cli·backend 가
#   계획의 그 사례(target 의 이름) requested 와도 같으면 0, 아니면 차이를 stdout 에 쓰고 1. 실행 파일이 같아도 backend 가 다를 수 있어 role_bin 만으로는 가리지 못한다.
#   평가 역할에 닿는 호출 바로 앞에서 부른다 — 사례 준비(파일 복사·계약 수용·가짜 합의와 임시 설정 복원)가 끝난 뒤의 사례 디렉터리가 로더가 읽는 그것이다
#   (예: 사례 파일이 로더의 설정 파일 선택을 바꿀 수 있다)
regression_fixture_routes() {
  local target="$1" pair role want got diff="" planned
  shift
  for pair in "$@"; do
    role="${pair%%=*}"; want="${pair#*=}"
    got="$(cd "$target" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh < /dev/null > /dev/null 2>&1; role_bin "$1"' _ "$role" 2>&1)" || got="라우팅 실패($got)"
    [ "$got" = "$want" ] || diff="$diff $role=$got(기대 $want)"
    [ "$role" = "$REGRESSION_ROLE" ] || continue
    planned="$(jq -c --arg c "$(basename "$target")" 'select(.case == $c) | .requested' <<< "$REGRESSION_PLAN")"
    got="$(cd "$target" && bash -c 'source .claude/skills/feature/scripts/lib/bootstrap.sh < /dev/null > /dev/null 2>&1
      jq -nc --arg m "$(role_model "$1")" --arg e "$(role_effort "$1")" --arg c "$(role_cli "$1" 2>/dev/null)" --arg b "$(role_backend "$1" 2>/dev/null)" "{model:\$m, effort:\$e, cli:\$c, backend:\$b}"' _ "$role" 2>/dev/null)" || got=""
    got="$(jq -rn --argjson g "${got:-null}" --argjson w "${planned:-null}" '
      [["model", "effort", "cli", "backend"][] as $k | select($g[$k] != $w[$k]) | "\($k)=\($g[$k] // "로드 실패")(계획 \($w[$k] // "없음"))"] | join(",")')"
    [ -z "$got" ] || diff="$diff $role 요청 설정 $got"
  done
  [ -z "$diff" ] || { printf 'FIXTURE_ROUTE_MISMATCH:%s' "$diff"; return 1; }
}

regression_scratch() { # 상위 디렉터리(빈 값이면 임시) → SCRATCH. 같은 상위를 반복 지정해도 이전 실행 산출물이 섞이지 않게 실행마다 하위 디렉터리를 만든다
  if [ -n "$1" ]; then mkdir -p "$1"; SCRATCH="$(mktemp -d "$1/run.XXXXXX")"; else SCRATCH="$(mktemp -d)"; fi
  # 사례는 cwd 를 바꾼 뒤 이 경로(캡처 래퍼·캡처 위치)를 쓴다 — 상대 경로로 두지 않는다
  SCRATCH="$(cd "$SCRATCH" && pwd -P)"
}

_rp_candidate() { # 후보 커밋과 작업 트리 tree. index·object 는 이번 실행의 $SCRATCH 안에 쓰고, $SCRATCH 와 이번 실행의 임시 설정(스냅샷·덮어쓰기를 합친 것)은 tree 에서 뺀다(TMPDIR 위치와 무관)
  local top commit tree head_tree tmp path exclude=() temps=()
  top="$(git -C "$SOURCE_ROOT" rev-parse --show-toplevel 2>/dev/null)" && [ "$top" -ef "$SOURCE_ROOT" ] \
    && commit="$(git -C "$SOURCE_ROOT" rev-parse --verify -q HEAD)" && head_tree="$(git -C "$SOURCE_ROOT" rev-parse 'HEAD^{tree}')" \
    || { printf '{"commit":"unobserved","tree":"unobserved","dirty":"unobserved"}'; return 0; }
  top="$(cd "$top" && pwd -P)"
  eval "temps=($_RP_TEMPS)"
  for path in "$SCRATCH" ${temps[@]+"${temps[@]}"}; do
    path="$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")"
    case "$path/" in "$top"/*) exclude+=(":(exclude,literal)${path#"$top"/}");; esac
  done
  tmp="$SCRATCH/candidate-git"; rm -rf "$tmp"; mkdir -p "$tmp/objects"
  tree="$(cd "$SOURCE_ROOT" && objects="$(cd "$(git rev-parse --git-common-dir)" && pwd)/objects" \
    && export GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" GIT_OBJECT_DIRECTORY="$tmp/objects" GIT_INDEX_FILE="$tmp/index" \
    && git read-tree HEAD && git add -A -- . ${exclude[@]+"${exclude[@]}"} 2>/dev/null && git write-tree)" || tree=unobserved
  rm -rf "$tmp"
  jq -nc --arg c "$commit" --arg t "$tree" --arg h "$head_tree" '{commit:$c, tree:$t, dirty:(if $t == "unobserved" then $t else $t != $h end)}'
}

_rp_observe() { # name round → {execution, execution_reason[, observed, observed_from, prompt]} — 이미 있는 기록(usage 행·App Server 호출 기록·claude 응답)만 읽는다
  local work="$SCRATCH/$1/.agent-work" rows='[]' count row inv label session backend="" model="" effort="" from="" prompt="" f execution reason
  if [ -f "$work/usage.jsonl" ]; then rows="$(jq -R 'fromjson? | objects' "$work/usage.jsonl" | jq -sc --arg r "$REGRESSION_ROLE" 'map(select(.role == $r))')"; fi
  count="$(jq length <<< "$rows")"
  if [ "$count" -lt "$2" ]; then
    # Round 2 사례에서 평가 역할의 행이 모자라면 앞선 가짜 호출만 끝난 것이다
    if [ "$count" -gt 0 ]; then printf '{"execution":"mock","execution_reason":"EVALUATED_CALL_NOT_REACHED"}'; else printf '{"execution":"not-run","execution_reason":"NO_CALL_RECORDED"}'; fi
    return 0
  fi
  row="$(jq -c --argjson n "$2" '.[$n - 1]' <<< "$rows")"
  inv="$(jq -r '.invocation_id // ""' <<< "$row")"; label="$(jq -r '.label // ""' <<< "$row")"; session="$(jq -r '.session // ""' <<< "$row")"
  # 행의 model·effort·backend 는 요청값이다. source 는 그 행을 쓴 실행 경로가 남기는 값이라 backend 의 관측으로 쓴다
  case "$(jq -r '.source // ""' <<< "$row")" in
    codex-app-server) backend=codex_app_server;; codex-events) backend=codex_cli;; claude-result|claude-stream) backend=claude_cli;;
  esac
  case "$backend" in
    codex_app_server)
      for f in "$work"/.session-*.codex-turn.json "$work"/codex-app-server/*/*.json; do
        [ -f "$f" ] && jq -e --arg i "$inv" '.invocation_id == $i' "$f" >/dev/null 2>&1 || continue
        from="$f"
        model="$(jq -r '.model_observed.rerouted_to // .model_observed.thread_echo // .settings_echo.model // ""' "$f")"
        effort="$(jq -r '.settings_echo.reasoning_effort // ""' "$f")"
        prompt="$(jq -r '.prompt_file // ""' "$f")"
        case "$prompt" in ""|/*) ;; *) prompt="$SCRATCH/$1/$prompt";; esac
        [ -f "$prompt" ] || prompt=""
        break
      done;;
    claude_cli)
      for f in "$work"/units/*/"$label.log.stream.jsonl"; do
        [ -f "$f" ] || continue
        from="$f"; model="$(jq -Rr 'fromjson? | objects | select(.type == "assistant" and .parent_tool_use_id == null) | .message.model // empty' "$f" | LC_ALL=C sort -u | paste -sd, -)"
      done
      for f in "$work"/reviews/*.raw "$work"/reviews/*/*.raw; do
        [ -n "$session" ] && [ -f "$f" ] && jq -e --arg s "$session" '.session_id == $s' "$f" >/dev/null 2>&1 || continue
        from="$f"; model="$(jq -r '.modelUsage // {} | keys | join(",")' "$f")"
      done;;
  esac
  case "$backend" in codex_cli|claude_cli) prompt="$(_rp_captured_prompt "$SCRATCH/$1.captures" "$backend" "$(jq -r '.prompt_bytes // ""' <<< "$row")")";; esac
  # provider 는 행이 완료를 보일 때만(성공 종료 + 사용량 관측). 실행기를 가짜로 바꾼 쪽은 REGRESSION_EVALUATED_EXECUTOR=mock 으로 알린다 — 하네스는 가짜 실행 파일을 스스로 가리지 못한다
  execution=provider; reason=""
  if [ "$(jq -r '.success == true and .exit_code == 0 and .usage_observation_status == "complete"' <<< "$row")" != true ]; then
    execution=unconfirmed; reason="$(jq -r '"EVALUATED_CALL_UNCONFIRMED:exit=\(.exit_code),usage=\(.usage_observation_status)"' <<< "$row")"
  elif [ "${REGRESSION_EVALUATED_EXECUTOR:-}" = mock ]; then
    execution=mock; reason=EVALUATED_EXECUTOR_DECLARED_MOCK
  fi
  jq -nc --arg x "$execution" --arg r "$reason" --arg m "$model" --arg e "$effort" --arg b "$backend" --arg from "$from" --arg usage "$work/usage.jsonl" --arg p "$prompt" '
    def seen: if . == "" then "unobserved" else . end;
    {execution:$x, execution_reason:(if $r == "" then null else $r end), observed:{model:($m|seen), effort:($e|seen), backend:($b|seen)},
     observed_from:([$usage, $from] | map(select(. != ""))), prompt:($p|seen)}'
}
_rp_captured_prompt() { # captures_dir codex_cli|claude_cli prompt_bytes → 행의 prompt_bytes 와 맞는 캡처가 정확히 하나일 때 그 프롬프트 파일
  local d size conv found="" n=0
  [ -n "$3" ] && [ "$3" != null ] || return 0
  for d in "$1"/call.*; do
    [ -f "$d/argv.json" ] && [ -f "$d/prompt" ] || continue
    size="$(LC_ALL=C wc -c < "$d/prompt" | tr -d ' ')"
    case "$2:$(jq -r '.[0]' "$d/argv.json")" in
      # codex 는 conventions 를 프롬프트 앞에 "conv\n\n" 으로 붙인 한 인자로 받는다(prompt_bytes 는 두 텍스트의 합)
      codex_cli:exec) [ "$size" = "$3" ] || [ "$size" = "$(($3 + 2))" ] || continue;;
      claude_cli:-p)
        conv="$(jq -j '[range(length) as $i | select(.[$i] == "--append-system-prompt") | .[$i + 1]] | first // ""' "$d/argv.json" | LC_ALL=C wc -c | tr -d ' ')"
        [ "$((size + conv))" = "$3" ] || continue;;
      *) continue;;
    esac
    found="$d/prompt"; n=$((n + 1))
  done
  if [ "$n" = 1 ]; then printf '%s' "$found"; fi
}

_rp_record_write() { # resolved|running|finished|interrupted → $SCRATCH/run-record.json
  local state="$1" line name round status seen reason log cases=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    name="$(jq -r .case <<< "$line")"; round="$(jq -r .round <<< "$line")"; reason="$(jq -r '.not_run_reason // ""' <<< "$line")"
    status=PLANNED; seen='{"execution":"not-run","execution_reason":null}'
    if [ -n "$reason" ]; then status=NOT_RUN; seen="$(jq -nc --arg r "$reason" '{execution:"not-run", execution_reason:$r}')"
    # 신호 때 돌던 사례가 먼저다 — 죽어 가는 사례 서브셸이 그 뒤에 .rc 를 남길 수 있다
    elif [ "$state" = interrupted ] && case " $_RP_INTERRUPTED " in *" $name "*) true;; *) false;; esac; then
      status=INTERRUPTED; seen='{"execution":"unconfirmed","execution_reason":"INTERRUPTED"}'
    elif [ "$state" = interrupted ] && [ ! -f "$SCRATCH/$name.rc" ]; then status=NOT_STARTED; seen='{"execution":"not-run","execution_reason":"INTERRUPTED_BEFORE_START"}'
    elif [ "$state" = finished ] && [ ! -f "$SCRATCH/$name.rc" ]; then status=NOT_STARTED; seen='{"execution":"not-run","execution_reason":"STOPPED_AFTER_FIRST_CASE"}'
    elif [ "$state" = finished ] || [ "$state" = interrupted ]; then
      status="$(regression_status_of "$name")"
      if [ "$(regression_note_of "$name" skipped)" = 1 ]; then seen='{"execution":"not-run","execution_reason":"PREREQUISITE_FAILED"}'; else seen="$(_rp_observe "$name" "$round")"; fi
    fi
    log=unobserved; if [ -f "$SCRATCH/$name.run.log" ]; then log="$SCRATCH/$name.run.log"; fi
    cases="$cases$(jq -c --arg s "$status" --argjson seen "$seen" --arg log "$log" '
      del(.not_run_reason) + {status:$s, observed:{model:"unobserved", effort:"unobserved", backend:"unobserved"}, observed_from:[], prompt:"unobserved", run_log:$log} + $seen' <<< "$line")"$'\n'
  done <<< "$REGRESSION_PLAN"
  printf '%s' "$cases" | jq -s --arg script "$(basename "$0")" --arg state "$state" --arg mode "$REGRESSION_CONDITIONS" --arg config "$REGRESSION_CONFIG_SUMMARY" \
    --argjson cand "$REGRESSION_CANDIDATE" --arg role "$REGRESSION_ROLE" --argjson prod "$_RP_PROD_BINDING" --argjson conf "$_RP_BINDING" '
    . as $cases
    | {version:1, script:$script, state:$state, conditions:{mode:$mode, config:$config, backend_forced:any($cases[]; .backend_forced)}, candidate:$cand,
       evaluated_role:$role, production_binding:$prod, configured_binding:$conf, cases:$cases,
       counts:{provider:([$cases[] | select(.execution == "provider")] | length),
               mock:([$cases[] | select(.execution == "mock")] | length),
               unconfirmed:([$cases[] | select(.execution == "unconfirmed")] | length),
               mock_steps:([$cases[] | select(.execution != "not-run") | .mocked[]] | length),
               not_run:([$cases[] | select(.execution == "not-run")] | length)}}' > "$SCRATCH/run-record.json.tmp"
  mv "$SCRATCH/run-record.json.tmp" "$SCRATCH/run-record.json"
}

regression_conditions_begin() { # 출력 상위 디렉터리(빈 값이면 임시)
  echo "[REGRESSION CONDITIONS] $REGRESSION_CONDITIONS — 평가 역할 $REGRESSION_ROLE, 운영 설정 $(jq -r '"\(.model)/\(.effort) cli=\(.cli) backend=\(.backend)"' <<< "$_RP_PROD_BINDING")"
  jq -rs 'group_by([.requested.backend, .backend_forced, .not_run_reason, (.mocked | tostring)])[]
    | "  요청 \(.[0].requested | "\(.model)/\(.effort) cli=\(.cli) backend=\(.backend)")"
      + (if .[0].backend_forced then " [backend 강제 — 운영 증거가 아니다]" else "" end)
      + (if .[0].not_run_reason then " [NOT_RUN \(.[0].not_run_reason)]" else "" end) + ": " + (map(.case) | join(" ")),
      (.[0].mocked[] | "    대체: \(.role) \(.step) ← \(.replaced_by)")' <<< "$REGRESSION_PLAN"
  # 띄울 사례의 요청 설정을 정하지 못했으면(config.sh source 실패·빈 값·라우팅 오류) 무엇으로 어느 backend 에 갈지 모른다 — 띄우지 않고 멈춘다
  local unresolved
  unresolved="$(jq -rs 'map(select(.not_run_reason == null and (.requested.error != null or any(.requested[]; . == "unresolved"))))
    | if length == 0 then empty else "\(map(.case) | join(" ")) — \(.[0].requested | .error // "model=\(.model) effort=\(.effort) cli=\(.cli) backend=\(.backend)")" end' <<< "$REGRESSION_PLAN")"
  if [ "$REGRESSION_RESOLVE" = 1 ]; then
    regression_scratch "$1"; REGRESSION_CANDIDATE="$(_rp_candidate)"; _rp_record_write resolved
    if [ -n "$unresolved" ]; then echo "[FAIL] 평가 역할 $REGRESSION_ROLE 의 요청 설정을 정하지 못했다(기록의 requested 가 unresolved): $unresolved — 기록: $SCRATCH/run-record.json" >&2; exit 1; fi
    echo "[RESOLVE] 모델 호출 0회, 승인 파일은 소모하지 않음 — 기록: $SCRATCH/run-record.json"; exit 0
  fi
  if [ -n "$unresolved" ]; then
    echo "[FAIL] 평가 역할 $REGRESSION_ROLE 의 요청 설정을 정하지 못했다: $unresolved — config.sh 의 그 설정을 고친다(회귀는 러너처럼 config.sh 를 source 한 값을 쓴다). 승인 파일은 소모하지 않았다" >&2; exit 1
  fi
  jq -se 'all(.[]; .not_run_reason != null)' <<< "$REGRESSION_PLAN" >/dev/null || return 0
  regression_scratch "$1"; REGRESSION_CANDIDATE="$(_rp_candidate)"
  regression_finish
  echo "고른 사례를 모두 이 조건으로 띄울 수 없다 — 다른 backend 로 바꿔 돌리지 않았고 승인 파일도 소모하지 않았다."
  exit "$REGRESSION_NOT_RUN_EXIT"
}
regression_record_start() { # 기록을 running 으로 열고, 기록을 확정할 때까지(regression_finish) 신호를 받으면 interrupted 로 확정한다 — 두 단계 사이·집계 중도 포함
  REGRESSION_CANDIDATE="$(_rp_candidate)"; _rp_record_write running
  trap '_rp_interrupt 130' INT
  trap '_rp_interrupt 143' TERM
}
_RP_INTERRUPTED=""   # 신호를 받을 때 돌던 사례 이름(공백 구분)
_rp_interrupt() { # exit code — 돌던 사례(아직 .rc 가 없는 것)를 적고 끝낸 뒤 기록을 확정한다
  local entry name
  set +e; trap '' INT TERM
  for entry in $_RP_RUNNING; do name="${entry#*:}"; [ -f "$SCRATCH/$name.rc" ] || _RP_INTERRUPTED="$_RP_INTERRUPTED $name"; done
  _rp_kill_all
  _rp_record_write interrupted || echo "[FAIL] 중단 기록 확정 실패: $SCRATCH/run-record.json" >&2
  echo "[INTERRUPTED] 신호로 멈췄다 — 돌던 사례:${_RP_INTERRUPTED:- 없음} — 기록: $SCRATCH/run-record.json" >&2
  exit "$1"
}
regression_finish() { # 기록을 확정하고 마지막 집계 줄을 낸다 → REGRESSION_NOT_RUN(NOT_RUN 사례 수)
  local record="$SCRATCH/run-record.json"
  _rp_record_write finished
  trap - INT TERM
  REGRESSION_NOT_RUN="$(jq '[.cases[] | select(.status == "NOT_RUN")] | length' "$record")"
  jq -r '.cases[] | "  \(.case): \(.status) \(.execution)\(if .execution_reason then "(\(.execution_reason))" else "" end) 요청 \(.requested | "\(.model)/\(.effort)/\(.backend)") 관측 \(.observed | "\(.model)/\(.effort)/\(.backend)")"' "$record"
  jq -r --arg f "$record" --arg n "$REGRESSION_NOT_RUN" '"[REGRESSION RUN] 조건 \(.conditions.mode)\(if .conditions.backend_forced then "(backend 강제)" else "" end) / provider 실행 \(.counts.provider) / mock 실행 \(.counts.mock) / 완료 미확인 \(.counts.unconfirmed) / mock·fixture 단계 \(.counts.mock_steps) / not-run \(.counts.not_run)(이 중 NOT_RUN \($n)) — 기록: \($f)"' "$record"
}

regression_note() { printf '%s\n' "$@" >> "$REGRESSION_RESULT_FILE"; }
regression_result() { printf 'status=%s\n' "$1" >> "$REGRESSION_RESULT_FILE"; }

regression_status_of() { # case-name → PASS|FAIL|ERROR|NOT_RUN (결과 없음 = ERROR)
  local f="$SCRATCH/$1.result" s=""
  [ -f "$f" ] && s="$(sed -n 's/^status=//p' "$f" | tail -1)"
  case "$s" in PASS|FAIL|ERROR|NOT_RUN) printf '%s' "$s";; *) printf 'ERROR';; esac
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
    ( set -e; REGRESSION_RESULT_FILE="$SCRATCH/$name.result"; : > "$REGRESSION_RESULT_FILE"
      export REGRESSION_CAPTURE_DIR="$SCRATCH/$name.captures"; mkdir -p "$REGRESSION_CAPTURE_DIR"   # regression_capture_wrapper 가 이 사례의 CLI 호출을 남기는 곳
      "$1" "$2" ) > "$SCRATCH/$name.out" 2>&1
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
  local runner="$1" case_dir name reason
  shift
  for case_dir in "$@"; do
    [ "$REGRESSION_STOPPED" = 0 ] || break
    name="$(basename "$case_dir")"; reason="$(regression_not_run_reason "$name")"
    if [ -n "$reason" ]; then
      printf 'status=NOT_RUN\n' > "$SCRATCH/$name.result"; echo 0 > "$SCRATCH/$name.rc"
      echo "[NOT_RUN] $name — $reason (다른 backend 로 바꾸지 않는다)"; continue
    fi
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
  return 0
}

regression_capture_wrapper() { # real_bin wrapper — 실제 CLI 앞에 둘 실행 파일을 쓴다. codex exec·claude -p 호출마다 넘기는 인자(argv.json)·프롬프트(마지막 인자)·
  # stdin(일반 파일일 때만 — App Server 의 JSON-RPC 같은 스트림은 읽지 않는다)을 $REGRESSION_CAPTURE_DIR/call.*/ 에 남기고, 같은 인자·stdin 으로 실제 CLI 를 exec 한다.
  # 중첩 실행 차단 변수는 Claude Code 세션 안에서 돌릴 때만 의미가 있다(밖에서는 무해).
  cat > "$2" <<EOF
#!/usr/bin/env bash
set -euo pipefail
real=$(printf '%q' "$1")
[ -n "\$real" ] || { echo "[FAIL] 이 회귀 실행은 \$0 를 부르지 않는다(설치되지 않은, 평가 역할이 쓰지 않는 CLI)" >&2; exit 97; }
case "\${1:-}" in exec|-p) ;; *) exec env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "\$real" "\$@";; esac
dir="\$(mktemp -d "\${REGRESSION_CAPTURE_DIR:?회귀 실행기가 정한 캡처 위치가 없다}/call.XXXXXX")"
jq -n '\$ARGS.positional' --args -- "\$@" > "\$dir/argv.json"
printf '%s' "\${@: -1}" > "\$dir/prompt"
if [ -f /dev/stdin ]; then cat > "\$dir/stdin"; exec env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "\$real" "\$@" < "\$dir/stdin"; fi
exec env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION "\$real" "\$@"
EOF
  chmod +x "$2"
}
