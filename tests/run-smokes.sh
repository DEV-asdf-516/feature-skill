#!/usr/bin/env bash
# =============================================================
# 무과금 스모크 병렬 실행기 (모델 호출 0회 — 유료 회귀 *-regression.sh 는 어떤 프로파일에서도 실행하지 않는다)
# 사용: bash tests/run-smokes.sh [-j N] [--fail-fast] [--quick | --affected [--base <ref>] | --compatibility | --full | --release] [--plan [--json]] [이름 패턴[:사례]...]
#   --fail-fast 첫 실패 이후 대기 중인 작업은 SKIP으로 기록한다. 실행 중인 작업은 정리까지 기다린다. 성공에 필요한 작업은 그대로다.
#       bash tests/run-smokes.sh --strict-selectors [-j N] [--plan [--json]] tests/smoke-<이름>.sh[:<사례>]...
#   bash tests/run-smokes.sh                       전체(= --full): tests/smoke-*.sh + install-smoke.sh + validator-fixture-smoke.py, Rust 검사·빌드 전부
#   bash tests/run-smokes.sh -j 4 native           경로에 'native' 가 들어간 파일만(합집합), 동시에 4개. 분할된 파일은 묶음 전부를 돈다
#   bash tests/run-smokes.sh smoke-native-continuation.sh:C13   그 사례가 든 묶음만(앞 사례와 묶인 준비·시나리오 포함)
#   --quick 핵심 빠른 사례 / --affected 기준점 대비 바뀐 파일이 닿는 사례(확정할 수 없으면 — git·grep 조회 실패 포함 — 이유를 적고 전체로) / --compatibility 기준 JS·legacy·업그레이드 호환
#   --release 전체 + 배포 산출물 검사 / --plan 실행하지 않고 계획(프로파일·작업·빌드 단계·제외 사유)만 출력. 자세한 규칙은 docs/testing.md.
#   --strict-selectors 구현 계약의 targeted_test 용: 선택자마다 파일 하나로 정해져야 한다. 무매칭·모호한 축약·없는 사례·빈 사례·나뉘지 않은 파일의 사례가 하나라도 있으면
#     모든 오류를 적고 125 로 끝난다(빌드·스모크 0회 — 코드 실패가 아니라 실행 사양 오류다). --json 은 --plan 과 함께 같은 계획을 JSON 으로 낸다.
# 분할: 스모크 머리 주석의 "# smoke-shards: C1 | C2 C3 | …" 한 줄이 있으면 '|' 로 나뉜 묶음마다 작업 하나를 만들어 같은 동시 실행 예산(-j)으로 돌린다.
#   묶음은 SMOKE_CASES(사례 ID)·SMOKE_CASE_LOG(끝낸 사례 기록)를 받는다(tests/case-select.sh). 기록이 묶음의 사례와 정확히 같지 않으면(누락·중복) 통과로 세지 않는다.
#   파일의 결과 줄은 묶음이 모두 끝난 뒤에만 쓴다. 파일 한도(SMOKE_TIMEOUT_SEC)는 묶음마다 새로 주지 않는다 — 한도는 그 파일의 묶음이 하나라도 도는 시간(구간 합집합)에 건다 — 대기열 시간은 넣지 않고, 동시에 도는 묶음이 겹쳐 쓰지도 않는다.
# 스모크를 띄우기 전에 rust/ 를 검사·빌드해 Rust 런타임을 스테이징한다(cargo 필요 — 아래 'Rust 런타임' 절). 전체·배포 프로파일은 fmt·clippy·test·release 빌드,
#   패턴·quick·compatibility 는 release 빌드·스테이징만(--affected 는 rust/ 가 바뀌었을 때만 넷 다). 중첩 실행은 바깥 실행의 런타임을 쓴다.
# 컨벤션 린트(tests/lint-conventions.sh): 줄 수 위반이면 스모크를 띄우지 않고 1, 작업 시간 위반이면 통과(0)를 1 로 바꾼다. 린트가 판정하지 못하면 125 다.
# 호출 쪽의 NTFY_*·CLAUDE_PID·모델/effort 강제 변수는 지우고 실행한다(실제 알림·판정 오염 방지). 로그는 작업별 파일로 남기고, 실패한 것은 끝 20줄과 재현 명령을 보여 준다.
# 진행: SMOKE_PROGRESS_SEC(초, 기본 30, 0 이면 끔)마다 stderr 에 완료/전체·실행·대기·실패 수와 오래 도는 작업(마지막 통과 기록·경과)을 적는다 — 결과 줄·summary.txt 와 섞이지 않는다.
# 기록: 로그 디렉터리에 plan.json(계획)·run.json(작업별 시작·끝·종료 코드·CPU·로그, 최대 동시 작업 수, cargo 단계 시간)을 남긴다.
# 공용 런타임의 실제 위치도 지킨다: 스모크와 Rust 검사에는 만들 수 없는 저장소 경로(FEATURE_SKILL_HOME)를 준다 — 위치를 돌리지 않은 관리 명령은 첫 쓰기 전에 실패한다.
# 실행마다 빈 HOME 을 주고, 공용 런타임 기본 위치·진입 문서·명령 링크가 거기에 생겼으면 그 위치를 적고 실패로 끝낸다.
# 스모크마다 SMOKE_TIMEOUT_SEC(초, 기본 1200) 한도를 두고, 넘은 스모크는 프로세스 그룹째 끝내 TIMEOUT 으로 적는다.
#   한도는 작업 시작 때 단조 시계로 정한 마감 시각이다(묶음은 남은 한도를 소수점까지 센다). 감시자는 마감까지 남은 시간만 자고,
#   스모크가 스스로 끝났어도 끝 시각이 마감을 넘었으면 TIMEOUT 이다 — 통과한 파일의 구간 합집합은 한도를 넘지 않는다.
#   한도·마감·끝 시각 판정의 계산과 비교는 외부 명령 없이 셸 정수 산술(밀리초)로 한다. 묶음이 쓴 시간은 구간을 자기 시작 시각에서 잘라 센다(그 뒤는 자기 구간이 센다).
#   감시자의 sleep 이 실패하면(마감까지 잤는지 모른다) 그룹을 끝내고 INCONCLUSIVE(감시 실패)다 — 스모크의 종료 코드와 무관하다.
# 끝낼 때(한도 초과·신호)는 그룹에 TERM 을 보내고 그룹이 빠지기를 CLEANUP_GRACE_TICKS(0.1초 단위, 감싸는 실행기가 물려준 정리 예산 — 없으면 50 = 5초)만큼 기다린 뒤 KILL 한다.
# 스모크에는 그 절반(최소 1)을 CLEANUP_GRACE_TICKS 로 물려준다 — 스모크가 부른 중첩 실행기(이 실행기든 러너의 bounded_group_run 이든)가 바깥보다 먼저 자기 그룹을 정리하게 하는
# 공통 계약이다(scripts/fast-check.sh bounded_group_run 도 같다).
# 스모크 자신의 종료 코드도 같은 계약으로 읽는다: exit 124 → TIMEOUT(exit 124), exit 125·129 이상(신호 종료) → INCONCLUSIVE(exit N) — 일반 실패(1)로 바꾸지 않는다.
# 종료 코드: TIMEOUT(한도 초과·스모크 exit 124)이 있으면 124 → 결과 줄 누락(MISSING)·INCONCLUSIVE·설정 오류·집계 실패 125 → 실패·격리 홈의 공용 런타임 위치 쓰기·선택된 작업 0건 1 → 전부 통과 0.
#   작업 집합은 실행 순서를 정하기 전에 확정하고 MISSING·결과 단위 대조의 기준으로 쓴다. 순서 정렬이 실패하거나 집합과 다른 목록을 내면 계획 순서로 돈다.
#   계획·판정·집계의 목록 계산은 중간 명령의 실패까지 본다 — 일부만 낸 목록을 정상으로 읽지 않는다(실행 전 실패 125, 사례 기록을 읽지 못한 묶음 INCONCLUSIVE).
#   TIMEOUT 은 감시자의 마감 도달(종료 코드)·끝 시각 초과·한도 소진·스모크 exit 124 로 정하고 표식 파일은 run_one 이 죽었을 때를 위한 사본이다 — 집계는 표식과 결과 줄을 작업 ID 로 합쳐 한 번씩 센다.
#   MISSING 은 작업 줄(jobs.txt)과 결과 단위 줄(summary.txt — 파일, 일부만 고른 묶음) 둘 다 대조한다. 묶음 집계·구간 잠금은 SMOKE_LOCK_WAIT_TICKS(0.1초 단위, 기본 300)까지 기다린다.
#   묶음 한도 계산(잠금·단조 시계·구간 기록 읽기·해석·계산·시작 기록) 중 하나라도 실패한 묶음은 쓴 시간을 셀 수 없으니 실행하지 않고 INCONCLUSIVE 로 적는다.
#   구간 기록은 묶음마다 정확히 하나다(계획 때 '-' 자리 기록과 이름 목록을 둔다): 목록 실패·이름 목록과 다른 기록·빈 기록·여러 줄 기록도 읽기·해석 실패다.
#   단조 시계는 종료 코드 0 과 숫자 형식을 함께 요구하고, 끝 시각이 시작 시각보다 앞서면 시계 실패다. 끝 시각·끝 기록에 실패한 묶음도 INCONCLUSIVE 다. 한 작업에 사유가 겹치면 TIMEOUT(한도 초과·exit 124) > INCONCLUSIVE > 일반 실패 순으로 하나만 적는다.
#   신호로 끝나면 128+신호번호.
# =============================================================
set -u
# Handle cancellation before the first subprocess. Until the job directories
# and cleanup functions exist there is no smoke group to signal.
smoke_cleanup_ready=0
xargs_pid=""
on_signal() {
  if [ "$smoke_cleanup_ready" = 1 ]; then
    [ -z "${xargs_pid:-}" ] || kill -TERM "$xargs_pid" 2>/dev/null
    progress_stop
    owned_cleanup
  fi
  exit "$1"
}
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
JOBS="$( (sysctl -n hw.ncpu || nproc) 2>/dev/null | head -1)"; JOBS="${JOBS:-4}"; [ "$JOBS" -le 8 ] || JOBS=8
PROFILE=""; BASE_REF=""; PLAN_ONLY=0; PLAN_JSON=0; STRICT=0; FAIL_FAST=0; patterns=()
config_error() { echo "$* — 스모크를 실행하지 않는다" >&2; exit 125; }
usage_error() { # code message — 인자 오류. --json 이면 같은 내용을 계획 JSON 의 errors 로도 낸다(파일을 읽지 못한 실행 오류와 구분된다)
  [ "$PLAN_JSON" = 0 ] || jq -nc --arg c "$1" --arg m "$2" '{version:1, jobs:[], errors:[{selector:null, code:$c, message:$m, candidates:[]}]}'
  config_error "$2"
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    -j) [ "$#" -ge 2 ] || usage_error OPTION_INVALID "-j 뒤에 동시 실행 수가 필요하다"; JOBS="$2"; shift 2;;
    --quick|--affected|--compatibility|--full|--release)
      [ -z "$PROFILE" ] || usage_error OPTION_INVALID "프로파일은 하나만 고른다: --$PROFILE, $1"; PROFILE="${1#--}"; shift;;
    --base) [ "$#" -ge 2 ] || usage_error OPTION_INVALID "--base 뒤에 기준 ref 가 필요하다"; BASE_REF="$2"; shift 2;;
    --plan) PLAN_ONLY=1; shift;;
    --fail-fast) FAIL_FAST=1; shift;;
    --json) PLAN_JSON=1; shift;;
    --strict-selectors) STRICT=1; shift;;
    --) shift; patterns+=("$@"); break;;
    -*) usage_error OPTION_INVALID "알 수 없는 옵션: $1";;
    *) patterns+=("$1"); shift;;
  esac
done
# 0 으로만 된 값(00 등)도 막는다 — xargs -P 0 은 동시 실행 무제한이다. 앞자리 0 은 떼어 십진수로 쓴다
case "$JOBS" in ''|*[!0-9]*) usage_error OPTION_INVALID "-j 는 양의 정수여야 한다: '$JOBS'";; esac
[ "${#JOBS}" -le 6 ] && [ "$((10#$JOBS))" -ge 1 ] || usage_error OPTION_INVALID "-j 는 양의 정수여야 한다: '$JOBS'"
JOBS="$((10#$JOBS))"
[ -z "$BASE_REF" ] || [ "$PROFILE" = affected ] || usage_error OPTION_INVALID "--base 는 --affected 와만 쓴다"
if [ "${#patterns[@]}" -gt 0 ]; then
  [ -z "$PROFILE" ] || usage_error OPTION_INVALID "이름 패턴과 프로파일(--$PROFILE)을 함께 쓸 수 없다"
  PROFILE=pattern
fi
[ "$PLAN_JSON" = 0 ] || [ "$PLAN_ONLY" = 1 ] || usage_error OPTION_INVALID "--json 은 --plan 과만 쓴다"
[ "$STRICT" = 0 ] || [ "$PROFILE" = pattern ] || usage_error NO_SELECTORS "--strict-selectors 에는 선택자(tests/smoke-<이름>.sh[:<사례>])가 하나 이상 필요하다"
REQUESTED_PROFILE="${PROFILE:-full}"; PROFILE="$REQUESTED_PROFILE"
SMOKE_TIMEOUT_SEC="${SMOKE_TIMEOUT_SEC:-1200}"
case "$SMOKE_TIMEOUT_SEC" in
  ''|*[!0-9]*) timeout_ok=0;;
  *) timeout_ok="$([ "$SMOKE_TIMEOUT_SEC" -gt 0 ] && echo 1 || echo 0)";;
esac
[ "$timeout_ok" = 1 ] || { echo "SMOKE_TIMEOUT_SEC 는 양의 정수(초)여야 한다: '$SMOKE_TIMEOUT_SEC' — 스모크를 실행하지 않는다" >&2; exit 125; }
# 숫자 입력은 검증 직후 10진수로 바꾼다 — 0 으로 시작하는 값(08·010)을 셸 산술이 8진수로 읽지 않게
SMOKE_TIMEOUT_SEC=$((10#$SMOKE_TIMEOUT_SEC))
CLEANUP_GRACE_TICKS="${CLEANUP_GRACE_TICKS:-50}"
case "$CLEANUP_GRACE_TICKS" in
  ''|*[!0-9]*) grace_ok=0;;
  *) grace_ok="$([ "$CLEANUP_GRACE_TICKS" -gt 0 ] && echo 1 || echo 0)";;
esac
[ "$grace_ok" = 1 ] || { echo "CLEANUP_GRACE_TICKS 는 양의 정수(0.1초 단위)여야 한다: '$CLEANUP_GRACE_TICKS' — 스모크를 실행하지 않는다" >&2; exit 125; }
CLEANUP_GRACE_TICKS=$((10#$CLEANUP_GRACE_TICKS))
SMOKE_PROGRESS_SEC="${SMOKE_PROGRESS_SEC:-30}"
case "$SMOKE_PROGRESS_SEC" in ''|*[!0-9]*) config_error "SMOKE_PROGRESS_SEC 는 0 이상의 정수(초)여야 한다: '$SMOKE_PROGRESS_SEC'";; esac
[ "$SMOKE_PROGRESS_SEC" -ge 0 ] 2>/dev/null || config_error "SMOKE_PROGRESS_SEC 는 0 이상의 정수(초)여야 한다: '$SMOKE_PROGRESS_SEC'"
SMOKE_PROGRESS_SEC=$((10#$SMOKE_PROGRESS_SEC))

# 단조 시계: perl 이 0 으로 끝나고 숫자 하나를 냈을 때만 시각이다 — 형식만 맞는 실패 출력을 시각으로 쓰지 않는다
mono() {
  local v
  v="$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%.3f", clock_gettime(CLOCK_MONOTONIC)')" && [[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] && printf '%s' "$v"
}
# 한도·마감·끝 시각 판정의 계산과 비교는 외부 명령 없이 셸 정수 산술(밀리초)로 한다 — 명령의 실패가 '거짓'·빈 값으로 읽혀 판정이 바뀌지 않게
to_ms() { # var "초.소수" → var 에 정수 밀리초(넷째 자리부터는 버린다). 형식이 다르면 1
  [[ "$2" =~ ^([0-9]+)\.([0-9]+)$ ]] || return 1
  local frac="${BASH_REMATCH[2]}000"
  printf -v "$1" '%d' "$(( 10#${BASH_REMATCH[1]} * 1000 + 10#${frac:0:3} ))"
}
ms_secs() { # 밀리초(음수 가능) → "초.소수"
  local v="$1" sign=""
  [ "$v" -ge 0 ] || { sign=-; v=$(( -v )); }
  printf '%s%d.%03d' "$sign" $(( v / 1000 )) $(( v % 1000 ))
}
RUN_MONO0="$(mono)" || config_error "단조 시계(perl Time::HiRes)를 읽지 못했다"

# ---------------- 계획: 파일 → 작업 ----------------
# 작업 한 줄 = "<파일>|<사례(+로 이음, 없으면 파일 전체)>". 작업 ID = 파일 전체면 파일 경로, 묶음이면 "<파일>@<사례+…>".
all_tests() { # 없는 파일은 건너뛴다 — 마지막 후보가 없어도 0 이다(쓰기 실패만 1)
  local t
  for t in tests/smoke-*.sh tests/install-smoke.sh tests/validator-fixture-smoke.py; do [ ! -f "$t" ] || echo "$t" || return 1; done
}
# 작업 집합과 판정 기준값은 모든 단계가 성공한 계산에서만 나온다 — 파이프 중간 명령이 일부만 내고 실패하면 줄어든 목록이 '정상'으로 읽히므로,
# 계산은 명령 하나(awk)로 하거나 pipefail 을 건 치환의 종료 코드까지 본다. 실패하면 실행 전에는 125, 판정에서는 INCONCLUSIVE·125 다
shards_of() { # file → stdout: 묶음마다 한 줄(사례 ID 를 공백으로). 파일을 읽지 못하면 실패
  awk '/^# smoke-shards:/ { sub(/^# smoke-shards:[ \t]*/, ""); n = split($0, s, "|"); for (i = 1; i <= n; i++) { $0 = s[i]; if (NF) { $1 = $1; print } }; exit }' "$1"
}
shard_errors() { # file → stdout: 선언 오류(같은 사례가 두 번). 선언을 읽지 못하면 실패
  local shards
  shards="$(shards_of "$1")" || return 1
  printf '%s\n' "$shards" | awk '{ for (i = 1; i <= NF; i++) if (c[$i]++ == 1) print $i }'
}
jobs_of() { # file [case] → stdout: 작업 줄. case 가 있으면 그 사례가 든 묶음만. 사례 선택 실패 1, 선언을 읽지 못하면 125
  local shards shard hit=0
  shards="$(shards_of "$1")" || { echo "$1 의 # smoke-shards 선언을 읽지 못했다" >&2; return 125; }
  if [ -z "$shards" ]; then
    [ -z "${2:-}" ] || { echo "사례 선택 실패: $1 은 사례로 나뉘어 있지 않다(# smoke-shards 없음) — 파일 이름으로 고른다" >&2; return 1; }
    echo "$1|"; return 0
  fi
  while IFS= read -r shard; do
    if [ -n "${2:-}" ]; then case " $shard " in *" $2 "*) ;; *) continue;; esac; fi
    hit=1; echo "$1|${shard// /+}"
  done <<< "$shards"
  [ "$hit" = 1 ] || { echo "사례 선택 실패: $1 에 사례 '$2' 가 없다(# smoke-shards: $(printf '%s\n' "$shards" | tr '\n' '|'))" >&2; return 1; }
}
# 엄격 선택(--strict-selectors): 선택자 → 파일 하나. 결과는 전역 STRICT_FILE·STRICT_CASE, 오류는 STRICT_ERRORS 에 "<선택자>\t<코드>\t<설명>\t<후보(공백 구분)>" 한 줄
STRICT_ERRORS=""
strict_error() { STRICT_ERRORS+="$1"$'\t'"$2"$'\t'"$3"$'\t'"${4:-}"$'\n'; }
strict_with_case() { # case file... → stdout: 그 사례를 선언한 파일의 정확한 선택자(공백 구분)
  local c="$1" f shards out=""
  shift
  for f in "$@"; do
    shards="$(shards_of "$f")" || return 1
    [[ " ${shards//$'\n'/ } " != *" $c "* ]] || out+="${out:+ }$f:$c"
  done
  printf '%s' "$out"
}
strict_resolve() { # selector → 0 정해짐 / 1 오류 기록 / 2 선언을 읽지 못함
  local sel="$1" fp cs="" has_case=0 t near="" exact="" shards hint dup
  case "$sel" in *$'\t'*|*$'\n'*|*'|'*) strict_error "$(printf '%q' "$sel")" INVALID "선택자에 탭·줄바꿈·'|' 를 쓸 수 없다"; return 1;; esac
  case "$sel" in *[[:space:]]*) strict_error "$sel" INVALID "선택자에 공백을 쓸 수 없다 — 파일·사례마다 인자를 하나씩 쓴다"; return 1;; esac
  fp="$sel"
  case "$sel" in *:*) fp="${sel%:*}"; cs="${sel##*:}"; has_case=1;; esac
  if [ -z "$fp" ]; then strict_error "$sel" INVALID "파일 이름이 비었다"; return 1; fi
  while IFS= read -r t; do
    [ "$t" != "$fp" ] && [ "${t##*/}" != "$fp" ] || exact="$t"
    case "$t" in *"$fp"*) near+="${near:+ }$t";; esac
  done <<< "$ALL_TESTS"
  if [ -n "$exact" ]; then
    dup="$(shard_errors "$exact")" || return 2
    if [ -n "$dup" ]; then strict_error "$sel" DUPLICATE_CASE "$exact 의 # smoke-shards 에 같은 사례가 두 번 있다: ${dup//$'\n'/ }"; return 1; fi
  fi
  if [ -z "$exact" ]; then
    hint="$near"
    # shellcheck disable=SC2086 # 저장소의 스모크 경로에는 공백이 없다
    if [ -n "$cs" ] && [ -n "$near" ]; then hint="$(strict_with_case "$cs" $near)" || return 2; fi
    if [ -z "$near" ]; then strict_error "$sel" NO_MATCH "맞는 스모크 파일이 없다"
    else strict_error "$sel" NOT_EXACT "파일이 하나로 정해지지 않는다 — 확장자까지 쓴 저장소 상대 경로로 적는다(이름이 겹치는 파일: $near)" "$hint"; fi
    return 1
  fi
  if [ "$has_case" = 1 ]; then
    if [ -z "$cs" ]; then strict_error "$sel" EMPTY_CASE "사례 ID 가 비었다" "$exact"; return 1; fi
    shards="$(shards_of "$exact")" || return 2
    if [ -z "$shards" ]; then strict_error "$sel" CASE_NOT_SPLIT "$exact 은 사례로 나뉘어 있지 않다(# smoke-shards 없음)" "$exact"; return 1; fi
    if [[ " ${shards//$'\n'/ } " != *" $cs "* ]]; then
      # shellcheck disable=SC2086
      hint="$(strict_with_case "$cs" $near)" || return 2
      strict_error "$sel" CASE_NOT_FOUND "$exact 에 사례 '$cs' 가 없다(# smoke-shards: ${shards//$'\n'/ | })" "$hint"; return 1
    fi
  fi
  STRICT_FILE="$exact"; STRICT_CASE="$cs"
}
plan_jobs_json() { # 작업 줄(stdin) → [{id,file,cases}] — plan.json 과 --plan --json 이 함께 쓴다
  while IFS= read -r j; do [ -z "$j" ] || printf '%s\t%s\t%s\n' "$(job_id "$j")" "${j%%|*}" "${j#*|}"; done \
    | jq -Rnc '[inputs | split("\t") | {id:.[0], file:.[1], cases:(.[2] | split("+") | map(select(. != "")))}]'
}
job_id() { case "$1" in *"|") printf '%s\n' "${1%|}";; *) printf '%s@%s\n' "${1%%|*}" "${1#*|}";; esac; }

# 프로파일 목록 — 근거는 docs/testing.md '프로파일'. 파일이 사라지면 계획 단계에서 실패한다(등록 누락을 조용히 건너뛰지 않는다).
QUICK_SET="tests/smoke-runtime-loader.sh tests/smoke-runtime-artifact.sh tests/smoke-node-free.sh tests/smoke-bash-guard.sh tests/smoke-tool-output.sh
  tests/smoke-parent-usage.sh tests/smoke-feature-contract.sh tests/smoke-feature-patch.sh tests/validator-fixture-smoke.py tests/smoke-native-background-capture.sh
  tests/smoke-worker-guard.sh tests/smoke-delivery-record.sh tests/smoke-delivery-report.sh tests/smoke-delivery-compare.sh tests/smoke-runner-watch.sh"
COMPAT_SET="tests/smoke-contract-parity.sh tests/smoke-app-server-parity.sh tests/smoke-runtime-upgrade.sh tests/smoke-node-free.sh tests/smoke-codex-resume.sh
  tests/smoke-claude-result-events.sh tests/smoke-cli-exit-mismatch.sh tests/smoke-worker-tool-policy.sh tests/smoke-codex-usage.sh"

# --affected: 기준점 대비 바뀐 경로 → 사례. 확정할 수 없으면 AFFECTED_FULL 에 이유를 남기고 전체로 바꾼다.
AFFECTED_BASE=""; AFFECTED_FULL=""; AFFECTED_CARGO=0; AFFECTED_REASONS=""
affected_note() { AFFECTED_REASONS="${AFFECTED_REASONS}$1"$'\n'; }
affected_full() { [ -n "$AFFECTED_FULL" ] || AFFECTED_FULL="$1"; affected_note "전체로 전환: $1"; }
# 영향 분석의 조회(git·grep)는 실패를 '변경 없음'·'참조 없음'과 가른다 — 실패하면 일부만 읽은 목록으로 고르지 않고 전체로 바꾼다
grep_tests() { # grep 인자... → stdout: 맞는 스모크 파일. grep 이 오류(2 이상)로 끝나면 1
  local rc=0
  grep -l "$@" $(all_tests) 2>/dev/null || rc=$?
  [ "$rc" -le 1 ]
}
refs_to() { grep_tests -F -- "$1"; } # 경로·이름 → stdout: 그 문자열을 담은 스모크 파일(직접 참조)
helper_refs() { # grep 인자... → 그 문자열을 담은 tests/ 도우미를 affected_select 의 helpers 에 더한다(그것을 source 하는 스모크는 전이 단계가 고른다). HELPER_HITS = 이번에 찾은 것. grep 오류면 1
  local h rc
  HELPER_HITS=""
  for h in tests/*.sh; do
    case "$h" in tests/smoke-*.sh|tests/install-smoke.sh|tests/run-smokes.sh|tests/case-select.sh|tests/*-regression.sh|tests/regression-pool.sh|tests/regression.config.sh) continue;; esac
    rc=0; grep -l "$@" "$h" > /dev/null 2>&1 || rc=$?
    [ "$rc" -le 1 ] || return 1
    [ "$rc" = 1 ] || HELPER_HITS="$HELPER_HITS $h"
  done
  helpers="$helpers$HELPER_HITS"
}
affected_select() { # → stdout: 선택한 스모크 파일. 전역 AFFECTED_*
  local ref lookup base status path old helpers closure changed diffs untracked f h new st hits hrc=0
  # 명시한 ref 는 사용자가 지정한 대로 해석한다. 기본 기준점은 표시 이름(ref)과 조회 경로(lookup)를 구분한다.
  # origin/main 같은 짧은 이름으로 다시 조회하면 같은 이름의 로컬 브랜치나 태그가 원격 추적 ref 보다 우선할 수 있다.
  if [ -n "$BASE_REF" ]; then ref="$BASE_REF"; lookup="$BASE_REF"
  else
    lookup=refs/remotes/origin/HEAD
    ref="$(git symbolic-ref -q "$lookup" 2>/dev/null)" || hrc=$?
    case "$hrc" in
      0) ref="${ref#refs/remotes/}";;
      1) # 심볼릭이 아닌 직접 참조도 1을 반환한다. 실제로 없을 때만 원격 main으로 대체한다.
        hrc=0
        git rev-parse --verify -q "$lookup" >/dev/null 2>&1 || hrc=$?
        case "$hrc" in
          0) ref=origin/HEAD;;
          1) ref=origin/main; lookup=refs/remotes/origin/main;;
          *) affected_full "기본 기준점 origin/HEAD 를 읽지 못했다(git rev-parse exit $hrc)"; return 0;;
        esac;;
      *) affected_full "기본 기준점 origin/HEAD 를 읽지 못했다(git symbolic-ref exit $hrc)"; return 0;;
    esac
  fi
  if ! base="$(git rev-parse --verify -q "$lookup^{commit}")"; then affected_full "기준점을 찾을 수 없다: $ref"; return 0; fi
  # 명시한 --base 는 그 커밋 자체와 비교한다(그 커밋에만 있는 변경도 차이다). 기본값만 공통 조상으로 바꿔, 원격이 앞서 나간 변경을 섞지 않는다
  if [ -n "$BASE_REF" ]; then affected_note "기준점: $ref → $base (지정한 커밋 그대로)"
  elif ! base="$(git merge-base "$base" HEAD 2>/dev/null)"; then affected_full "기준점 $ref 와 HEAD 의 공통 조상이 없다"; return 0
  else affected_note "기준점: $ref → 공통 조상 $base"; fi
  AFFECTED_BASE="$base"
  diffs="$(git diff --name-status -M "$base" -- . 2>/dev/null)" || { affected_full "변경 목록을 읽지 못했다(git diff exit $?)"; return 0; }
  untracked="$(git ls-files --others --exclude-standard 2>/dev/null)" || { affected_full "untracked 목록을 읽지 못했다(git ls-files exit $?)"; return 0; }
  changed="$diffs"
  while IFS= read -r path; do [ -z "$path" ] || changed+=$'\n'"A"$'\t'"$path"; done <<< "$untracked"
  [ -n "$changed" ] || { affected_full "기준점과 차이가 없다(커밋·staged·unstaged·untracked 모두 없음)"; return 0; }
  # tests/ 공용 도우미를 고치면 그것을 source 하는 다른 도우미까지 따라간다(전이)
  helpers=""
  while IFS=$'\t' read -r status path old; do
    [ -n "$status" ] || continue
    case "$status" in
      D*|R*|C*) affected_full "삭제·이름 변경: $path${old:+ → $old}"; continue;;
    esac
    case "$path" in
      tests/run-smokes.sh|tests/case-select.sh|tests/runtime-fixture.sh) affected_full "실행기·공용 런타임 픽스처 변경: $path";;
      tests/smoke-*.sh|tests/install-smoke.sh|tests/validator-fixture-smoke.py) echo "$path"; affected_note "$path: 스모크 자신";;
      tests/*-regression.sh|tests/regression-pool.sh|tests/regression.config.sh) affected_note "$path: 유료 회귀 — 자동 선택하지 않는다"
        hits="$(refs_to "${path##*/}")" || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        [ -z "$hits" ] || { printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"; };;
      tests/*) helpers="$helpers $path";;
      rust/crates/feature-codex-app-server/*) AFFECTED_CARGO=1
        hits="$(grep_tests -E 'codex-app-server|app_server|CODEX_BACKEND')" && helper_refs -E 'codex-app-server|app_server|CODEX_BACKEND' || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        printf '%s\n' "$hits"; affected_note "$path: App Server Rust — cargo 검사 + 스모크 $(echo $hits)";;
      rust/*) AFFECTED_CARGO=1; affected_full "Rust 계약 엔진·공용 코드 변경(모든 러너 호출이 쓴다): $path";;
      .claude/skills/feature/*|.claude/skills/feature-patch/*) affected_full "스킬 런타임 변경(대부분의 스모크가 스킬 전체를 복사해 러너를 돈다): $path";;
      .claude/hooks/*|.claude/settings.json)
        hits="$(set -o pipefail; { refs_to "${path##*/}" && refs_to ".claude/hooks"; } | sort -u)" && helper_refs -F -e "${path##*/}" -e ".claude/hooks" || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"; elif [ -z "$HELPER_HITS" ]; then affected_full "훅 변경을 참조하는 스모크가 없다: $path"; fi
        [ -z "$HELPER_HITS" ] || affected_note "$path: 참조하는 도우미$HELPER_HITS";;
      README.md|CHANGELOG.md|LICENSE|docs/*|install.sh|feature-live|*.sh)
        # docs/ 는 이름 대신 glob(docs/*.md)으로 검사하는 스모크가 있다(smoke-prompt-docs-contract 의 문서 크기·절·명령 검사) — 디렉터리 참조도 본다
        hits="$(set -o pipefail; { refs_to "${path##*/}" && { [ "${path#docs/}" = "$path" ] || refs_to "docs/"; }; } | sort -u)" && helper_refs -F -e "${path##*/}" \
          || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"
        else case "$path" in *.sh|install.sh|feature-live) [ -n "$HELPER_HITS" ] || affected_full "실행 파일을 참조하는 스모크가 없다: $path";; *) affected_note "$path: 검사하는 스모크 없음";; esac; fi;;
      *) affected_full "미분류 경로: $path";;
    esac
  done <<< "$changed"
  [ -z "$helpers" ] || {
    closure="$helpers"
    while :; do
      new=""
      for f in $closure; do
        for h in tests/*.sh; do
          case " $closure $new " in *" $h "*) continue;; esac
          case "$h" in tests/smoke-*.sh|tests/install-smoke.sh) continue;; esac
          st=0; grep -qF -- "${f##*/}" "$h" 2>/dev/null || st=$?
          [ "$st" -le 1 ] || { affected_full "참조 검색 실패(grep 오류): $h"; return 0; }
          [ "$st" = 1 ] || new="$new $h"
        done
      done
      [ -n "$new" ] || break
      closure="$closure$new"
    done
    for f in $closure; do
      { hits="$(refs_to "${f#tests/}")" && { [ -n "$hits" ] || hits="$(refs_to "${f##*/}")"; }; } || { affected_full "참조 검색 실패(grep 오류): $f"; return 0; }
      if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$f: 참조하는 스모크 $(echo $hits)"; else affected_full "참조하는 스모크가 없는 tests/ 파일: $f"; fi
    done
  }
}

ALL_TESTS="$(all_tests)" || config_error "스모크 목록을 읽지 못했다"
# 선택 = "<파일>|<사례>" 줄. 파일 목록(picked)을 줄로 바꾸는 일은 셸 안에서 한다 — 파이프 단계가 목록을 잘라 먹지 않게
selection=""; picked=""
case "$PROFILE" in
  pattern)
    if [ "$STRICT" = 1 ]; then
      for p in "${patterns[@]}"; do
        src=0; strict_resolve "$p" || src=$?
        case "$src" in
          0) selection+="$STRICT_FILE|$STRICT_CASE"$'\n';;
          1) ;;
          *) config_error "# smoke-shards 선언을 읽지 못했다(선택자 '$p')";;
        esac
      done
      if [ -n "$STRICT_ERRORS" ]; then
        if [ "$PLAN_JSON" = 1 ]; then
          printf '%s' "$STRICT_ERRORS" | jq -Rnc '{version:1, strict:true, jobs:[], errors:[inputs | split("\t")
            | {selector:.[0], code:.[1], message:.[2], candidates:(.[3] | split(" ") | map(select(. != "")))}]}' || config_error "선택자 오류를 JSON 으로 쓰지 못했다(jq)"
        else
          printf '%s' "$STRICT_ERRORS" | while IFS=$'\t' read -r sel code why hint; do
            echo "[run-smokes] SELECTOR_INVALID $code '$sel': $why${hint:+ — 쓸 수 있는 선택자: $hint}"
          done >&2
        fi
        config_error "선택자 오류 $(printf '%s' "$STRICT_ERRORS" | grep -c .)건 — 테스트 결과가 아니라 실행 사양 오류다"
      fi
    else
    for p in "${patterns[@]}"; do
      fp="${p%:*}"; cs=""; [ "$fp" = "$p" ] || cs="${p##*:}"
      # 종전처럼 합집합이다 — 맞는 파일이 없는 패턴은 알리고 넘어가며, 모든 패턴이 아무것도 고르지 못할 때만 실패한다(아래)
      mrc=0; matched="$(printf '%s\n' "$ALL_TESTS" | grep -F -- "$fp")" || mrc=$?
      [ "$mrc" -le 1 ] || config_error "패턴 '$p' 검색 실패(grep exit $mrc)"
      [ -n "$matched" ] || { echo "[run-smokes] 패턴 '$p' 에 맞는 스모크가 없다 — 다른 패턴의 합집합만 돈다" >&2; continue; }
      while IFS= read -r t; do selection+="$t|$cs"$'\n'; done <<< "$matched"
    done
    fi;;
  quick|compatibility)
    set_list="$QUICK_SET"; [ "$PROFILE" = quick ] || set_list="$COMPAT_SET"
    for t in $set_list; do [ -f "$t" ] || config_error "--$PROFILE 목록의 파일이 없다: $t (tests/run-smokes.sh 의 목록을 고친다)"; picked+="$t"$'\n'; done;;
  affected)
    # 함수가 전역(AFFECTED_*)을 채우므로 치환(서브셸)이 아니라 리다이렉트로 부른다
    picked_f="$(mktemp "${TMPDIR:-/tmp}/run-smokes-affected-XXXXXX")" || exit 1
    affected_select > "$picked_f"
    picked="$(set -o pipefail; awk NF "$picked_f" | sort -u)" || affected_full "선택 목록을 읽지 못했다: $picked_f"
    rm -f "$picked_f"
    if [ -n "$AFFECTED_FULL" ]; then PROFILE=full; picked="$ALL_TESTS"; fi;;
  full|release) picked="$ALL_TESTS";;
esac
while IFS= read -r t; do [ -z "$t" ] || selection+="$t|"$'\n'; done <<< "$picked"
sel_files="$(printf '%s' "$selection" | awk -F'|' 'NF && !seen[$1]++ { print $1 }')" || config_error "선택 목록을 읽지 못했다(awk)"
for t in $sel_files; do
  dup="$(shard_errors "$t")" || config_error "$t 의 # smoke-shards 선언을 읽지 못했다"
  [ -z "$dup" ] || config_error "$t 의 # smoke-shards 에 같은 사례가 두 번 있다: $(echo $dup)"
done
# 사례 선택은 그 파일의 해당 묶음만, 사례 없는 선택은 파일의 묶음 전부 — 둘이 겹치면 합집합. 이 목록이 실행·누락 대조의 기준(작업 집합)이다
job_lines="$(while IFS='|' read -r t c; do [ -z "$t" ] || jobs_of "$t" "$c" || exit $?; done <<< "$selection")" || exit $?
job_lines="$(printf '%s\n' "$job_lines" | awk 'NF && !seen[$0]++')" || config_error "작업 목록을 정리하지 못했다(awk)"
if [ -z "$job_lines" ]; then
  [ "$PROFILE" != pattern ] || { echo "실행할 스모크가 없다(패턴: ${patterns[*]})" >&2; exit 1; }
  echo "선택된 검사가 0건이다(프로파일 $REQUESTED_PROFILE) — 통과로 처리하지 않는다" >&2
  [ -z "$AFFECTED_REASONS" ] || printf '%s' "$AFFECTED_REASONS" | sed 's/^/  /' >&2
  exit 1
fi
# 파일 단위 집계: 파일의 묶음이 모두 선택됐으면 파일 결과 줄 하나로, 일부만이면 묶음 ID 그대로 결과 줄을 쓴다
complete_files="$(set -o pipefail; printf '%s\n' "$job_lines" | awk -F'|' '$2 != "" { n[$1]++ } END { for (f in n) print f "\t" n[f] }' | while IFS=$'\t' read -r f n; do
  shards="$(shards_of "$f")" || exit 1
  [ "$n" != "$(printf '%s\n' "$shards" | grep -c .)" ] || echo "$f" || exit 1; done)" || config_error "묶음을 모두 고른 파일을 정하지 못했다"

# Rust 단계: 전체·배포는 fmt·clippy·test·release 빌드, 그 밖은 release 빌드·스테이징만(affected 는 rust/ 변경이면 넷 다)
CARGO_STEPS=("fmt --all -- --check" "clippy --locked --all-targets -- -D warnings" "test --locked" "build --locked --release")
case "$PROFILE" in
  full|release) ;;
  affected) [ "$AFFECTED_CARGO" = 1 ] || CARGO_STEPS=("build --locked --release");;
  *) CARGO_STEPS=("build --locked --release");;
esac
[ -z "${FEATURE_SMOKE_RUNTIME_DIR:-}" ] || CARGO_STEPS=()

# 오래 걸린 작업부터 넘긴다(기록 없는 새 작업은 맨 앞). 기록은 "<작업 ID>\t<초>\t<상태>" — 통과 시간이 있으면 그것을 쓴다.
# 한 파일의 선택된 묶음 시간이 파일 한도에 닿으면 그 파일을 가장 긴 묶음 순위에 모은다.
# 서로 떨어져 돌면 한도를 직렬로 소진한다. 동시 실행 구간은 종전과 같이 한 번만 센다.
# 정렬이 실패하거나 결과가 작업 집합의 순열이 아니면 알리고 계획 순서(job_lines)로 돈다.
TIMINGS="$ROOT/.agent-work/smoke-timings.tsv"
if ! ordered="$(set -o pipefail; printf '%s\n' "$job_lines" | while IFS= read -r j; do printf '%s\t%s\n' "$(job_id "$j")" "$j"; done \
    | awk -F'\t' -v f="$TIMINGS" -v parallel="$JOBS" -v limit="$SMOKE_TIMEOUT_SEC" '
      BEGIN { while ((getline l < f) > 0) { split(l, a, "\t"); if (a[3] == "" || a[3] == "PASS" || !(a[1] in t)) t[a[1]] = a[2] } }
      {
        split($2, a, "[|]"); file[NR]=a[1]; job[NR]=$2
        sec[NR]=($1 in t ? t[$1]+0 : 999999)
        if ($1 in t) total[a[1]]+=sec[NR]
        if (sec[NR]>peak[a[1]]) peak[a[1]]=sec[NR]
      }
      END { for (i=1; i<=NR; i++) {
        name=file[i]
        print (parallel>1 && total[name]>=limit ? peak[name] : sec[i]) "\t" name "\t" sec[i] "\t" job[i]
      } }' | sort -t$'\t' -k1,1nr -k2,2 -k3,3nr | cut -f4)" \
  || ! printf '%s\n' "$job_lines" | ORDERED="$ordered" awk 'BEGIN { n = split(ENVIRON["ORDERED"], o, "\n"); for (i = 1; i <= n; i++) c[o[i]]++ }
      { c[$0]-- } END { for (k in c) if (c[k] != 0) exit 1 }'; then
  echo "[run-smokes] 실행 순서를 정하지 못했다(정렬 실패 또는 작업 집합과 다름) — 계획 순서로 돈다" >&2
  ordered="$job_lines"
fi
counts="$(printf '%s\n' "$job_lines" | awk -F'|' 'NF { j++; if (!f[$1]++) n++ } END { print j + 0, n + 0 }')" || config_error "작업 수를 세지 못했다(awk)"
read -r n_jobs n_files <<< "$counts"

print_plan() {
  echo "계획: 요청 프로파일 $REQUESTED_PROFILE → 실행 프로파일 $PROFILE, 파일 ${n_files}개 · 작업 ${n_jobs}개 · 동시 ${JOBS}개 · 한도 ${SMOKE_TIMEOUT_SEC}s"
  [ -z "$AFFECTED_REASONS" ] || printf '%s' "$AFFECTED_REASONS" | sed 's/^/  영향: /'
  if [ "${#CARGO_STEPS[@]}" -gt 0 ]; then printf '  Rust: cargo %s\n' "${CARGO_STEPS[@]}"; else echo "  Rust: 바깥 실행의 런타임을 쓴다(빌드 없음)"; fi
  printf '%s\n' "$ordered" | while IFS= read -r j; do echo "  작업 $(job_id "$j")"; done
  [ "$PROFILE" = full ] || [ "$PROFILE" = release ] || echo "  선택 실행: 위 작업만 돈다(전체 검증 아님 — 전체는 인자 없이 또는 --full)"
}
if [ "$PLAN_ONLY" = 1 ]; then
  if [ "$PLAN_JSON" = 0 ]; then print_plan; exit 0; fi
  ( set -o pipefail; printf '%s\n' "$job_lines" | plan_jobs_json \
      | jq -c --arg req "$REQUESTED_PROFILE" --arg prof "$PROFILE" --argjson strict "$([ "$STRICT" = 1 ] && echo true || echo false)" \
          '{version:1, requested_profile:$req, profile:$prof, strict:$strict, jobs:., errors:[]}' ) || config_error "계획을 JSON 으로 쓰지 못했다(jq)"
  exit 0
fi

LOGS="$(mktemp -d "${TMPDIR:-/tmp}/feature-smokes-XXXXXX")" || config_error "로그 디렉터리를 만들지 못했다"
LOGS="$(cd "$LOGS" && pwd -P)" || config_error "로그 경로를 찾지 못했다"
# 빌드 도구만 기존 설치·캐시를 계속 쓴다. 나머지는 실행마다 빈 경로여야
# 실제 홈의 Watch 등록부에 쓰지도, 사용자의 정상 갱신을 실패로 오인하지도 않는다.
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
mkdir "$LOGS/home" || config_error "격리 홈을 만들지 못했다: $LOGS/home"
HOME="$(cd "$LOGS/home" && pwd -P)" || config_error "격리 홈 경로를 찾지 못했다"
export HOME
# 명시한 위치를 지워야 스모크가 자체 HOME 으로 바꿀 때에도 기본 경로가 따라간다.
unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_STATE_HOME CLAUDE_CONFIG_DIR CODEX_HOME
mkdir -p "$LOGS/pgids" "$LOGS/running" "$LOGS/cases" "$LOGS/shards" "$LOGS/times" && : > "$LOGS/summary.txt" && : > "$LOGS/jobs.txt" && : > "$LOGS/jobs.detail.tsv" && : > "$LOGS/no-store" \
  && : > "$LOGS/cargo.tsv" || config_error "스모크 로그와 격리 경로를 준비하지 못했다: $LOGS"
# 자식 스모크뿐 아니라 Rust 테스트와 스테이징에서도 호출자의 저장소를 쓰면 안 된다.
export FEATURE_SKILL_HOME="$LOGS/no-store/feature-skill"
printf '%s\n' "$complete_files" | awk NF > "$LOGS/complete-files"
shard_files="$(printf '%s\n' "$job_lines" | awk -F'|' '$2 != "" && !seen[$1]++ { print $1 }')" || { echo "[run-smokes] 묶음 목록을 읽지 못했다(awk)" >&2; exit 125; }
for f in $shard_files; do
  # 구간 디렉터리는 여기서 한 번만 만든다 — 묶음이 시작할 때 만들면 사라진 기록을 빈 디렉터리로 되살려 쓴 시간을 0 으로 센다.
  # 묶음마다 '아직 시작 전' 자리 기록(-)과 이름 목록(.iv.names)도 여기서 둔다 — 읽는 쪽이 기록 이름을 목록과 대조해 지워지거나 끼어든 기록을 0 으로 세지 않게.
  # 이름(= 작업 ID 의 basename)과 기대 결과 수는 작업 집합에서 한 번 계산해 둘 다 그 값으로 쓴다
  ivdir="$LOGS/shards/$(basename "$f").iv"
  { iv_names="$(set -o pipefail; printf '%s\n' "$job_lines" | awk -F'|' -v f="$f" '$1 == f { n = split($1, p, "/"); print p[n] "@" $2 }' | LC_ALL=C sort)" \
      && printf '%s\n' "$iv_names" | grep -c . > "$LOGS/shards/$(basename "$f").expected" \
      && mkdir "$ivdir" && printf '%s\n' "$iv_names" > "$ivdir.names" \
      && printf '%s\n' "$iv_names" | while IFS= read -r n; do echo - > "$ivdir/$n" || exit 1; done; } \
    || { echo "[run-smokes] $f: 묶음 구간 기록을 준비하지 못했다" >&2; exit 125; }
done

# 소유 기록 = $LOGS/pgids/ 아래 프로세스별 파일(<작업>.group = 스모크 그룹 ID, <작업>.dog = 감시자 pid). 기록은 그 프로세스가 시작 즉시 스스로 쓴다 —
# run_one 이 대신 쓰면 게시 전에 run_one 이 죽을 때 최상위 정리가 그 그룹·감시자를 알 수 없다. 임시 파일에 쓴 뒤 mv 로 바꾸므로 읽는 쪽은 잘린 값을 보지 않는다.
publish_self() { # rec — 호출한 서브셸 자신의 pid 를 기록에 쓴다(bash 3.2 에는 BASHPID 가 없어 sh 의 PPID 로 얻는다)
  sh -c 'echo $PPID > "$1"' _ "${1%/*}/.${1##*/}.tmp" && mv -f "${1%/*}/.${1##*/}.tmp" "$1"
}
pid_alive() { # pid — 없거나 좀비면 1
  local st; st="$(ps -o stat= -p "$1" 2>/dev/null)"
  case "$st" in ''|Z*) return 1;; esac
}
secs_of_times() { # "XmY.YYYs" → 초
  awk -v v="$1" 'BEGIN { split(v, a, "m"); sub(/s$/, "", a[2]); printf "%.2f", a[1] * 60 + a[2] }'
}
lock_dir() { # dir — mkdir 잠금(SMOKE_LOCK_WAIT_TICKS × 0.1초, 기본 300 = 30초까지 기다린다. 잠금 실패 경로를 시험하는 스모크가 줄인다)
  local n=0 max="${SMOKE_LOCK_WAIT_TICKS:-300}"
  case "$max" in ''|*[!0-9]*) max=300;; esac
  [ "${#max}" -le 6 ] || max=300; max=$((10#$max))
  until mkdir "$1" 2>/dev/null; do n=$((n + 1)); [ "$n" -lt "$max" ] || return 1; sleep 0.1; done
}
# 결과 줄 하나를 기록한다: 작업 줄은 jobs.txt, 결과 단위(파일 전체·일부 선택한 묶음)의 줄은 stdout 과 summary.txt
emit_result() { # logs-dir job-id file is-shard status-line(PASS|FAIL|SKIP) secs extra
  local logs="$1" id="$2" file="$3" shard="$4" st="$5" secs="$6" extra="$7" line fname n want worst
  line="$st $id ${secs}s${extra:+ $extra}"
  printf '%s\n' "$line" >> "$logs/jobs.txt"
  if [ "$st" = FAIL ]; then : > "$logs/failed"; fi
  if [ "$shard" = 0 ] || ! grep -qxF "$file" "$logs/complete-files"; then
    printf '%s\n' "$line" | tee -a "$logs/summary.txt"
    return 0
  fi
  printf '  · %s\n' "$line"
  fname="$(basename "$file")"
  lock_dir "$logs/shards/$fname.lock" || { echo "[run-smokes] $file: 묶음 집계 잠금을 얻지 못했다(결과 줄 없음 → MISSING)" >&2; return 0; }
  printf '%s\t%s\n' "$line" "$(mono)" >> "$logs/shards/$fname.results"
  n="$(grep -c . "$logs/shards/$fname.results")"; want="$(cat "$logs/shards/$fname.expected")"
  if [ "$n" = "$want" ]; then
    # 묶음이 모두 끝났다 — 가장 나쁜 결과(TIMEOUT > INCONCLUSIVE > 실패 > 통과)를 파일 결과로, 시간은 첫 묶음 시작부터
    # 집계를 읽지 못하면 파일 결과 줄을 쓰지 않는다(MISSING) — 일부만 읽은 결과로 통과를 쓰지 않게
    if ! worst="$(awk -F'\t' '{ m = split($1, w, " "); r = 0; x = ""; for (i = 4; i <= m; i++) x = x (x == "" ? "" : " ") w[i]
        if (w[1] == "SKIP") r = 1; if (w[1] == "FAIL") r = 2; if (x ~ /^INCONCLUSIVE/) r = 3; if (x ~ /^TIMEOUT/) r = 4
        if (r > best || NR == 1) { best = r; bx = x } } END { print best "\t" bx }' "$logs/shards/$fname.results")"; then
      echo "[run-smokes] $file: 묶음 결과를 읽지 못했다(파일 결과 줄 없음 → MISSING)" >&2; rmdir "$logs/shards/$fname.lock"; return 0
    fi
    secs=0
    if [ -f "$logs/shards/$fname.start" ]; then secs=$(( $(date +%s) - $(cat "$logs/shards/$fname.start") )); fi
    case "${worst%%$'\t'*}" in
      0) line="PASS $file ${secs}s";;
      1) line="SKIP $file ${secs}s (fail-fast)";;
      2) line="FAIL $file ${secs}s";;
      *) line="FAIL $file ${secs}s ${worst#*$'\t'}";;
    esac
    printf '%s\n' "$line" | tee -a "$logs/summary.txt"
  fi
  rmdir "$logs/shards/$fname.lock"
}
run_one() { # job-line logs-dir timeout-sec grace-ticks fail-fast
  local job="$1" t id name interp=bash log rec marker unowned s rc cmd_pid dog_pid dog_rc=0 dog_stops=0 tries=0 monitor_was_on=0 child_grace
  local cases="" shard=0 limit ivdir ivs ivls ive ivrec ivf iv_fail="" ivp="" m0 m1 tm user sys status extra want got ivsorted ivnames
  local m0_ms m1_ms now_ms used_ms=0 limit_ms deadline_ms a b timed_out=0
  local ivre='^(-|[0-9]+\.[0-9]+( [0-9]+\.[0-9]+)?)$'
  t="${job%%|*}"; cases="${job#*|}"
  if [ -n "$cases" ]; then shard=1; id="$t@$cases"; ivp="묶음 구간 "; else id="$t"; fi
  if [ "${5:-0}" = 1 ] && [ -f "$2/failed" ]; then
    emit_result "$2" "$id" "$t" "$shard" SKIP 0 "(fail-fast)" >/dev/null
    return 0
  fi
  name="$(basename "$id")"; log="$2/$name.log"; rec="$2/pgids/$name"; marker="$2/$name.timeout"; unowned="$2/$name.unowned"
  s="$(date +%s)"; m0="$(mono)"; child_grace=$(( $4 / 2 )); [ "$child_grace" -ge 1 ] || child_grace=1
  case "$t" in *.py) interp=python3;; esac
  # 파일 한도는 묶음마다 새로 주지 않는다: 한도는 그 파일의 묶음이 하나라도 도는 시간(묶음 구간의 합집합 — 나누지 않은 파일이 도는 벽시계와 같은 뜻)에 건다.
  # 묶음은 시작할 때 끝난 묶음과 도는 묶음의 구간 합집합을 뺀 나머지를 받는다 — 대기열 시간은 들어가지 않고, 동시에 도는 묶음이 한도를 겹쳐 쓰지도 않는다
  # (나머지만큼 돌아도 합집합은 그만큼만 늘어난다). 첫 묶음의 시작 시각은 파일 결과 줄의 경과에 쓴다
  limit="$3"
  if [ "$shard" = 1 ]; then
    ( set -C; echo "$s" > "$2/shards/$(basename "$t").start" ) 2>/dev/null
    # 구간은 단조 시계(mono)로 적는다. 시작 시각 취득·읽기·계산·자기 시작 기록은 모두 파일별 잠금 안에서 한다 — 동시에 시작한 묶음이 서로의 구간을 못 본 채
    # 한도를 받지 않게, 그리고 잠금을 기다리기 전에 잰 시각이 그동안 먼저 잠금을 얻은 묶음의 시작보다 과거가 되어 그 구간을 음수로 세지 않게.
    # 한도는 실패 쪽으로 닫는다: 잠금·시각·기록 읽기(디렉터리 목록·일반 파일·cat)·해석·계산·기록 중 하나라도 실패하면
    # 쓴 시간을 셀 수 없으니 실행하지 않고 INCONCLUSIVE 로 적는다 — 읽지 못한 구간을 0 으로 세어 한도를 늘리지 않게.
    # 장부 불변조건: 기록 이름은 계획 때 적은 이름 목록과 같고, 기록 하나는 정확히 한 줄 '-'(시작 전)·'<시작>'(도는 중)·'<시작> <끝>'(끝남)이며 시작 ≤ 끝, 시작 ≤ 지금이다.
    # 기록은 임시 파일(.<이름>.tmp — 목록에서 빠지는 점 파일)에 쓴 뒤 mv 로 바꾼다 — 읽는 쪽이 덮어쓰는 중인 빈 파일을 보고 그 구간을 빼먹지 않는다
    ivdir="$2/shards/$(basename "$t").iv"
    if ! lock_dir "$ivdir.lock"; then
      iv_fail="묶음 구간 잠금 실패"
    else
      ivs=""
      if ! { m0="$(mono)" && to_ms m0_ms "$m0"; }; then
        iv_fail="묶음 구간 시계 실패"
      elif [ ! -d "$ivdir" ] || [ -L "$ivdir" ]; then
        iv_fail="묶음 구간 읽기 실패(구간 디렉터리 없음)"
      elif [ ! -r "$ivdir" ] || [ ! -x "$ivdir" ] || ! ivls="$(ls "$ivdir" 2>/dev/null)"; then
        # 권한은 ls 와 따로 본다 — GNU ls 는 검색 권한 없는 디렉터리(0600)에서도 이름 목록을 내고 성공한다
        iv_fail="묶음 구간 읽기 실패(목록)"
      else
        while IFS= read -r ive; do
          [ -n "$ive" ] || continue
          ivf="$ivdir/$ive"
          if ! { [ -f "$ivf" ] && [ ! -L "$ivf" ] && ivrec="$(cat "$ivf")"; }; then iv_fail="묶음 구간 읽기 실패($ive)"; break; fi
          [[ "$ivrec" =~ $ivre ]] || { iv_fail="묶음 구간 해석 실패"; break; }
          [ "$ivrec" != - ] || continue
          # 도는 묶음(시작만)은 지금(m0)까지 센다. 끝난 묶음도 끝을 지금에서 자른다 — 지금 뒤는 이 묶음의 구간(m0 부터)이 합집합에 넣으므로,
          # 잠금 안에서 m0 를 잰 뒤 끝을 적은 묶음의 지금 뒤 시간까지 빼면 같은 시간을 두 번 센다. 검사(시작 ≤ 끝, 시작 ≤ 지금)는 자르기 전 기록 그대로 한다
          to_ms a "${ivrec%% *}"; b="$m0_ms"; [ "$ivrec" = "${ivrec%% *}" ] || to_ms b "${ivrec#* }"
          [ "$a" -le "$b" ] && [ "$a" -le "$m0_ms" ] || { iv_fail="묶음 구간 해석 실패"; break; }
          [ "$b" -le "$m0_ms" ] || b="$m0_ms"
          ivs+="$a $b"$'\n'
        done <<< "$ivls"
      fi
      if [ -z "$iv_fail" ]; then
        used_ms="$(set -o pipefail; printf '%s' "$ivs" | sort -n \
          | awk '{ if (NR == 1 || $1 > ce) { tot += ce - cs; cs = $1; ce = $2 } else if ($2 > ce) ce = $2 } END { if (NR) tot += ce - cs; printf "%.0f\n", tot }')" \
          && [[ "$used_ms" =~ ^[0-9]+$ ]] || iv_fail="묶음 구간 계산 실패"
      fi
      # 이름 대조는 기록 내용 검사 뒤에 한다 — 깨진 기록은 이름과 무관하게 읽기·해석 실패로 적힌다. 두 목록을 모두 읽은 뒤에만 비교한다
      if [ -n "$iv_fail" ]; then :
      elif ! ivsorted="$(set -o pipefail; printf '%s\n' "$ivls" | LC_ALL=C sort)" || ! ivnames="$(cat "$ivdir.names" 2>/dev/null)"; then iv_fail="묶음 구간 읽기 실패(이름 목록)"
      elif [ "$ivsorted" != "$ivnames" ]; then iv_fail="묶음 구간 기록 목록 불일치"; fi
      if [ -z "$iv_fail" ]; then
        { echo "$m0" > "$ivdir/.$name.tmp" && mv -f "$ivdir/.$name.tmp" "$ivdir/$name"; } 2>/dev/null || iv_fail="묶음 구간 기록 실패"
      fi
      rmdir "$ivdir.lock"
    fi
  elif ! to_ms m0_ms "$m0"; then
    iv_fail="시계 실패"
  fi
  # 한도는 마감 시각(시작 시각 + 남은 한도, 단조 시계)으로 건다 — 쓴 시간을 반올림해 덜 빼거나, 감시자가 늦게 떠서 마감을 넘기지 않게
  if [ -z "$iv_fail" ]; then
    limit_ms=$(( $3 * 1000 - used_ms )); deadline_ms=$(( m0_ms + limit_ms )); limit="$(ms_secs "$limit_ms")"
  else
    limit=""
  fi
  printf '%s\t%s\t%s\n' "$s" "$id" "$log" > "$2/running/$name"
  # 스모크가 물려받으면 실제 외부 호출·판정 오염이 되는 호출 쪽 변수를 지운다: 알림(NTFY_* 전부 — 주제·서버·토큰·curl 경로),
  # 메인 Claude Code 세션(CLAUDE_PID·CLAUDE_CODE_SESSION_ID — 실제 세션 전사를 결속하거나 읽지 않게), 모델·effort 강제. 필요한 스모크는 자기 값을 명시한다.
  # native 자동 재개가 띄운 러너의 표식(FEATURE_CONTINUATION_PARENT·_GENERATION)과 러너 내부 변수(FEATURE_NATIVE_DEFER_PRINT·RUN_TAG 등)도 지운다 — 러너의 targeted test·verify 로 돈 스모크 안의 러너가 재개 실행 오인(75)·dispatch 미출력·태그 오염으로 끝나지 않게.
  # 호출 쪽이 준 사례 선택(SMOKE_CASES·SMOKE_CASE_LOG)도 지운다 — 묶음 작업만 자기 값을 받는다.
  # (run_one 은 xargs 가 띄운 새 셸에서 돈다 — 여기서 계산한다)
  local v unset_args=() case_env=()
  for v in $(compgen -v NTFY_) CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL \
      FEATURE_CONTINUATION_PARENT FEATURE_CONTINUATION_GENERATION FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE FEATURE_NATIVE_DEFER_PRINT FEATURE_ORIGIN_ROOT \
      CONTRACT_FEATURE_ID RUN_TAG NATIVE_WORKER_SITE TEST_LOG WORKER_CALL_REASON SMOKE_CASES SMOKE_CASE_LOG; do unset_args+=(-u "$v"); done
  # 하네스 설정(config.sh 템플릿의 설정 이름 전부, NTFY_*·CODEX_APP_SERVER_* 는 접두어)도 지운다 — 런타임은 환경 값을 config.sh 보다 우선하므로(줄이 없는 설정도),
  # 사용자 셸 프로필이 export 한 값이 스모크 픽스처의 설정을 덮지 않게. 설정 파일을 읽지 않는 고정 집합이라 PATH·격리 HOME 은 건드리지 않는다.
  # 템플릿에 설정이 늘면 이 목록도 늘린다 — tests/smoke-run-smokes.sh 사례 15 가 템플릿과 이 목록의 어긋남을 잡는다.
  local harness_settings="DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT VALIDATOR_PROFILE WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT \
      CLAUDE_BIN CODEX_BIN DESIGNER_CLI VALIDATOR_CLI WORKER_CLI REVIEWER_CLI FIXER_CLI CLAUDE_BACKEND CODEX_BACKEND CODEX_APP_GUARD_REVIEWED_SHA256 \
      DESIGNER_SERVICE_TIER VALIDATOR_SERVICE_TIER WORKER_SERVICE_TIER REVIEWER_SERVICE_TIER FIXER_SERVICE_TIER \
      MAX_SPEC_ROUNDS MAX_IMPL_ROUNDS MAX_TEST_RETRIES WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS \
      WORKER_SESSION_ROTATE_POLICY WORKER_SESSION_ROTATE_COST_MARGIN WORKER_SESSION_ROTATE_MIN_CALLS WORK_DIR TEST_CMD LINT_CMD TARGETED_TEST_TIMEOUT_SEC VERIFY_TIMEOUT_SEC TEST_ENV_FAILURE_PATTERN \
      BASELINE_CHECK FAST_CHECK_CMD FAST_CHECK_TIMEOUT_SEC UNIT_CHECK_CMD UNIT_CHECK_TIMEOUT_SEC UNIT_CHECK_POLICY_PATHS CHECK_GUIDE_FILE RISK_VERIFY_CMD RISK_VERIFY_TIMEOUT_SEC \
      CONTRACT_PREFLIGHT_CMD CONTRACT_PREFLIGHT_TIMEOUT_SEC TEST_POLICY_PATHS LINT_POLICY_PATHS FAST_CHECK_POLICY_PATHS RISK_VERIFY_POLICY_PATHS REQUIRED_CHECKS \
      ORCHESTRATOR_AUTO_COMPACT_WINDOW FEATURE_MAX_COST_USD FEATURE_WARN_COST_USD ROLE_MAX_COST_USD ROLE_WARN_COST_USD COST_BUDGET_UNOBSERVED_POLICY \
      CORE_RULES_FILE CONVENTIONS_FILE WORKER_SKILLS FEATURE_TEST_RUN FEATURE_WORKER_TARGETED_GUARD FEATURE_TOOL_OUTPUT_COMPACT"
  for v in $harness_settings $(compgen -v CODEX_APP_SERVER_); do unset_args+=(-u "$v"); done
  [ "$shard" = 0 ] || { : > "$2/cases/$name"; case_env=(SMOKE_CASES="$(printf '%s' "$cases" | tr '+' ' ')" SMOKE_CASE_LOG="$2/cases/$name"); }
  if [ -n "$iv_fail" ]; then
    echo "[run-smokes] $id: $iv_fail — 한도를 정할 수 없어 실행하지 않는다(INCONCLUSIVE)" >&2; rc=125
  elif [ "$limit_ms" -le 0 ]; then
    # 앞 묶음들이 이 파일의 한도를 다 썼다 — 시작하지 않고 한도 초과로 적는다
    timed_out=1; rc=124
    { : > "$marker"; } 2>/dev/null || echo "[run-smokes] $id: 시간 초과 표식을 쓰지 못했다 — 결과 줄로 센다" >&2
  else
  # 스모크를 자기 프로세스 그룹(pgid = 스모크 pid)에서 띄운다 — 스모크가 남긴 자식까지 그룹 단위로 끝내기 위해서다(fast-check.sh 와 같은 방식).
  # 서브셸이 자기 pid 를 먼저 게시하고 정지 표식을 확인한 뒤에만 스모크로 exec 한다 — 표식이 있으면 아무것도 하지 않고 끝난다.
  # 게시에 실패하면 스모크를 실행하지 않고 게시 실패 표식만 남긴다(아래에서 결과 줄 없이 MISSING 으로 집계된다). 표식도 못 쓰면 exit 125 가 INCONCLUSIVE 로 남는다.
  case "$-" in *m*) monitor_was_on=1;; esac
  set -m
  ( publish_self "$rec.group" || { : > "$unowned"; exit 125; }; [ ! -e "$2/stop" ] || exit 0
    exec env "${unset_args[@]}" ${case_env[@]+"${case_env[@]}"} CLEANUP_GRACE_TICKS="$child_grace" "$interp" "$t" ) > "$log" 2>&1 < /dev/null &
  cmd_pid=$!
  [ "$monitor_was_on" = 1 ] || set +m
  # 감시자: 자기 pid 를 게시하고 표식을 확인한 뒤 마감까지 남은 시간을 잔다. 다 자면 마감 도달(exit 2)이고 시간 초과 표식도 남긴다. sleep 이 실패하면 마감까지 잤는지 모르니
  # 감시 실패(exit 3)다 — 어느 쪽이든 그룹에 TERM, 그룹이 빠지기를 유예(grace-ticks × 0.1초)만큼 기다린 뒤 KILL 한다. 유예 중 sleep 이 실패하면 기다리지 않고 KILL 한다.
  # 표준 입출력을 끊어 xargs·tee 파이프를 붙잡지 않는다. 시계를 못 읽으면 시작 시각부터 남은 한도 전체를 자고, 넘친 만큼은 아래 끝 시각 판정이 잡는다.
  # TERM 을 받으면(스모크가 끝나 run_one 이 감시를 거둔다) 자기 sleep 까지 끝내고 그때까지의 결과 코드로 끝난다 — 결과 코드는 그룹에 TERM 을 보내기 전에 정하므로
  # 마감 도달·감시 실패 뒤 유예 중에 거둬도 2·3 이 남는다. 표식 파일은 run_one 이 죽었을 때 최상위 집계용이고, 판정은 이 종료 코드로 한다(표식 쓰기가 실패해도 TIMEOUT).
  # 게시에 실패하면(exit 1) 감시 없이 스모크가 남지 않게 게시 실패 표식을 남기고 그룹에 TERM, 3초 뒤(sleep 이 실패해도) KILL 한 다음 끝난다 — 표식을 못 써도 run_one 이 이 코드로 MISSING 처리한다.
  ( set +e; wrc=0
    # 자기 sleep 은 KILL 로 끝낸다 — 갓 갈라져 아직 exec 하지 않은 자식은 부모의 trap 을 물려받은 상태라 TERM 을 잃고 고아 sleep 으로 남는다
    trap 'kill -KILL $(jobs -p) 2>/dev/null; exit $wrc' TERM
    if ! publish_self "$rec.dog"; then
      wrc=1
      : > "$unowned"
      kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
      sleep 3 & wait "$!"
      kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
      exit 1
    fi
    [ ! -e "$2/stop" ] || exit 0
    now="$(mono)" && to_ms now_ms "$now" || now_ms="$m0_ms"
    rem=$(( deadline_ms - now_ms )); [ "$rem" -gt 0 ] || rem=0
    sleep "$(ms_secs "$rem")" &
    if wait "$!"; then wrc=2; : > "$marker"; else wrc=3; fi
    kill -TERM -- "-$cmd_pid" 2>/dev/null; kill -TERM "$cmd_pid" 2>/dev/null
    n=0; while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$n" -lt "$4" ]; do sleep 0.1 & wait "$!" || break; n=$((n + 1)); done
    kill -KILL -- "-$cmd_pid" 2>/dev/null; kill -KILL "$cmd_pid" 2>/dev/null
    exit "$wrc"
  ) > /dev/null 2>&1 < /dev/null &
  dog_pid=$!
  wait "$cmd_pid" 2>/dev/null; rc=$?
  while kill -TERM "$dog_pid" 2>/dev/null; do dog_stops=$((dog_stops + 1)); [ "$dog_stops" -lt 200 ] || sleep 0.02; done
  wait "$dog_pid" 2>/dev/null; dog_rc=$?
  [ "$dog_rc" != 2 ] || timed_out=1
  # 종료 코드는 이미 받았다 — 정상 완료여도 스모크가 남긴 자식이 있을 수 있으니 그룹 전체를 끝내고, 사라진 것을 확인했을 때만 소유 기록을 지운다.
  # 한도 초과·감시 실패·정지(실행기가 신호로 끝나는 중)면 리더가 먼저 끝났어도(셸 래퍼) 같은 그룹의 중첩 실행기가 자기 스모크 그룹을 정리하도록 그룹이 빠지기를 유예만큼 기다린 뒤 끝낸다.
  if [ "$timed_out" = 1 ] || [ -f "$marker" ] || [ "$dog_rc" = 3 ] || [ -e "$2/stop" ]; then
    while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt "$4" ]; do sleep 0.1; tries=$((tries + 1)); done
    tries=0
  fi
  kill -KILL -- "-$cmd_pid" 2>/dev/null
  while kill -0 -- "-$cmd_pid" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
  kill -0 -- "-$cmd_pid" 2>/dev/null || rm -f "$rec.group" "$rec.dog"
  fi
  rm -f "$2/running/$name"
  # 정지 표식을 보고 스스로 끝난 스모크는 실행되지 않았으니 결과 줄이 없다
  [ ! -e "$2/stop" ] || return 0
  # 소유 기록을 게시하지 못한 스모크는 결과를 확정하지 않는다 — 결과 줄 없이 끝나 MISSING(exit 125)으로 집계된다.
  # 감시자의 게시 실패는 표식 파일 없이도 그 종료 코드(1)로 안다 — 감시자가 끝낸 스모크가 TERM 에 0 으로 끝나도 통과로 세지 않게
  if [ -e "$unowned" ] || [ "$dog_rc" = 1 ]; then
    echo "[run-smokes] $id: 소유 기록 게시 실패 — 결과를 확정하지 않았다(MISSING 으로 집계)" >&2
    return 0
  fi
  m1="$(mono)" && to_ms m1_ms "$m1" || m1=""
  # 끝 기록은 잠금 없이 원자적 교체(mv)로 한다 — 읽는 쪽은 옛 기록(도는 중: 읽는 시각까지)이나 새 기록 중 하나를 보고, 어느 쪽이든 쓴 시간을 덜 세지 않는다.
  # 옛 기록을 본 쪽은 끝 시각을 잰 뒤 기록을 바꾸기까지(셸 비교 두 번과 echo·mv)만큼 더 센다 — 그만큼 한도가 짧아지는 쪽으로만 어긋난다.
  # 기록에 실패하면 뒤 묶음의 한도가 어긋날 수 있으니 결과를 INCONCLUSIVE 로 적는다(시간 초과가 함께 나면 TIMEOUT 이 앞선다 — 아래 판정 순서).
  # 끝 시각이 시작 시각보다 앞서면(시계 역행) 끝을 적지 않는다 — 시작만 남은 기록은 읽는 쪽이 지금까지 쓴 것으로 센다
  # 끝 시각이 마감을 넘었으면 감시자가 깨기 전에 스스로 끝났어도 한도 초과다(판정은 이 셸의 변수로, 표식은 최상위 집계용으로 함께 남긴다)
  if [ -z "$iv_fail" ]; then
    if [ -z "$m1" ] || [ "$m1_ms" -lt "$m0_ms" ]; then
      iv_fail="${ivp}끝 시계 실패"
    else
      if [ "$m1_ms" -gt "$deadline_ms" ]; then
        timed_out=1
        { : > "$marker"; } 2>/dev/null || echo "[run-smokes] $id: 시간 초과 표식을 쓰지 못했다 — 결과 줄로 센다" >&2
      fi
      if [ "$shard" = 1 ]; then
        { echo "$m0 $m1" > "$ivdir/.$name.tmp" && mv -f "$ivdir/.$name.tmp" "$ivdir/$name"; } 2>/dev/null || iv_fail="묶음 구간 끝 기록 실패"
      fi
    fi
    [ -z "$iv_fail" ] || echo "[run-smokes] $id: $iv_fail" >&2
  fi
  # 감시자가 sleep 에 실패해 그룹을 끝냈다 — 한도를 지켰는지 모르니 스모크의 종료 코드와 무관하게 결과 불명이다(끝 기록은 위에서 그대로 남긴다)
  if [ -z "$iv_fail" ] && [ "$dog_rc" = 3 ]; then iv_fail="감시 실패"; echo "[run-smokes] $id: 감시자의 sleep 실패 — 그룹을 끝냈다" >&2; fi
  # times 는 현재 셸에서 불러야 자식(스모크 그룹)의 누적 CPU 가 보인다 — 파이프·치환은 새 프로세스라 0 이 된다
  times > "$2/times/$name"; tm="$(tail -1 "$2/times/$name")"
  user="$(secs_of_times "${tm%% *}")"; sys="$(secs_of_times "${tm##* }")"
  status=PASS; extra=""
  # 판정 순서가 곧 우선순위다: TIMEOUT(감시자의 마감 도달·끝 시각 초과·한도 소진·표식·스모크 exit 124) > INCONCLUSIVE(구간 실패·사례 기록 불일치·exit 125·신호) > 일반 실패
  if [ "$timed_out" = 1 ] || [ -f "$marker" ]; then status=FAIL; extra="TIMEOUT(${3}s)"
  elif [ "$rc" = 124 ]; then status=FAIL; extra="TIMEOUT(exit 124)"
  elif [ -n "$iv_fail" ]; then status=FAIL; extra="INCONCLUSIVE($iv_fail)"
  elif [ "$rc" = 0 ]; then
    if [ "$shard" = 1 ]; then
      # 묶음은 맡은 사례를 정확히 한 번씩 끝냈다고 기록해야 통과다(누락·중복·남의 사례 → 결과 불명). 기대 목록과 기록을 모두 읽은 뒤에만 비교한다
      if ! want="$(set -o pipefail; printf '%s' "$cases" | tr '+' '\n' | sort)" || ! got="$(sort "$2/cases/$name" 2>/dev/null)"; then
        status=FAIL; extra="INCONCLUSIVE(cases: 기록을 읽지 못했다)"
      elif [ "$want" != "$got" ]; then
        status=FAIL; extra="INCONCLUSIVE(cases: 기대 $(echo $want) / 기록 $(echo $got))"
      fi
    fi
  elif [ "$rc" = 125 ] || [ "$rc" -ge 129 ]; then status=FAIL; extra="INCONCLUSIVE(exit $rc)"
  else status=FAIL; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$t" "$cases" "$m0" "$m1" "$rc" "$status${extra:+ $extra}" "$user" "$sys" "$log" "$limit" >> "$2/jobs.detail.tsv"
  emit_result "$2" "$id" "$t" "$shard" "$status" "$(( $(date +%s) - s ))" "$extra"
}
export -f publish_self pid_alive run_one mono to_ms ms_secs secs_of_times lock_dir emit_result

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
# 진행 출력: 결과 줄과 섞이지 않게 stderr 로, 관측한 것만 적는다(작업의 마지막 통과 기록과 경과 — 기다리는 이유는 추측하지 않는다)
progress_loop() { # every total
  local every="$1" total="$2" now done_n fail_n run_n f s id lg last
  trap 'kill -KILL $(jobs -p) 2>/dev/null; exit 0' TERM
  while :; do
    sleep "$every" & wait "$!" || return 0
    now="$(date +%s)"; done_n="$(grep -c . "$LOGS/jobs.txt")"; fail_n="$(grep -c '^FAIL ' "$LOGS/jobs.txt")"
    run_n="$(find "$LOGS/running" -type f | grep -c .)"
    printf '[진행 %ss] 완료 %s/%s · 실행 %s · 대기 %s · 실패 %s\n' "$(( now - start ))" "$done_n" "$total" "$run_n" "$(( total - done_n - run_n ))" "$fail_n" >&2
    for f in "$LOGS"/running/*; do [ -f "$f" ] && cat "$f"; done 2>/dev/null | sort -n | head -3 | while IFS=$'\t' read -r s id lg; do
      last="$(grep -E '^\[SMOKE PASS\]|^ok[: ]|^PASS |^\[PASS\]' "$lg" 2>/dev/null | tail -1 | cut -c1-90)"
      printf '  실행 중 %s %ss — 마지막 통과 기록: %s\n' "$id" "$(( now - s ))" "${last:-(아직 없음)}" >&2
    done
  done
}
progress_pid=""
progress_stop() { # 갓 갈라진 진행 출력은 자기 trap 을 걸기 전까지 이 셸의 처리기를 물려받아 TERM 을 잃는다 — 사라질 때까지 다시 보낸다
  [ -n "$progress_pid" ] || return 0
  while kill -TERM "$progress_pid" 2>/dev/null; do sleep 0.02; done
  wait "$progress_pid" 2>/dev/null; progress_pid=""
}
smoke_cleanup_ready=1

# 중첩 실행도 자기 빈 홈과 no-store 를 쓴다. 평소에는 보호 경로가 모두 없으므로
# 대규모 설치본의 목록과 해시를 훑지 않고, 쓰기 흔적(깨진 링크 포함)의 유무만 본다.
home_writes() {
  local path
  for path in "$HOME/.local/share/feature-skill" "$HOME/.claude/skills/feature" \
      "$HOME/.claude/skills/feature-patch" "$HOME/.local/bin/feature-skill" "$LOGS/no-store/feature-skill"; do
    if [ -e "$path" ] || [ -L "$path" ]; then printf '%s\n' "$path"; fi
  done
}

# 계획을 실행별 JSON 으로 남긴다
( set -o pipefail; printf '%s\n' "$ordered" | plan_jobs_json \
  | jq --arg req "$REQUESTED_PROFILE" --arg prof "$PROFILE" --arg base "$AFFECTED_BASE" --arg reasons "$AFFECTED_REASONS" --argjson jobs "$JOBS" \
      --argjson limit "$SMOKE_TIMEOUT_SEC" --arg logs "$LOGS" --arg cargo "$(printf '%s\n' ${CARGO_STEPS[@]+"${CARGO_STEPS[@]}"})" \
      '{caller:($ENV.FEATURE_TEST_RUN // null), requested_profile:$req, profile:$prof, affected_base:$base, affected_reasons:($reasons | split("\n") | map(select(. != ""))),
        parallel:$jobs, timeout_sec:$limit, logs:$logs, cargo_steps:($cargo | split("\n") | map(select(. != ""))),
        jobs:.}' ) \
  > "$LOGS/plan.json" 2>/dev/null || echo "[run-smokes] plan.json 을 쓰지 못했다(jq) — 실행은 계속한다" >&2

# 컨벤션 린트(conventions.md): 줄 수는 스모크를 띄우기 전에, 작업 시간은 run.json 을 쓴 뒤에 본다.
# 실행기 사본만 둔 픽스처 트리에는 린트가 없으므로 건너뛴 사실만 적는다
LINT="$ROOT/tests/lint-conventions.sh"
if [ -f "$LINT" ]; then
  bash "$LINT" || { lint_rc=$?; [ "$lint_rc" = 1 ] || lint_rc=125; echo "컨벤션 린트(줄 수) 실패 — 스모크를 실행하지 않는다" >&2; exit "$lint_rc"; }
else
  echo "[run-smokes] tests/lint-conventions.sh 없음 — 컨벤션 린트를 건너뛴다"
fi

# Rust 런타임: 실행마다 한 번 rust/ 를 검사·빌드하고, install.sh 와 같은 스테이징·검증 코드로 소스 스킬의 bin/ 에 둔 뒤
# FEATURE_SMOKE_RUNTIME_DIR 로 스모크에 넘긴다(스모크는 빌드하지 않고 tests/runtime-fixture.sh 로 이 런타임을 쓴다). 바깥 run-smokes 가 이미 넘겼으면 다시 빌드하지 않는다.
# cargo·스테이징·검증이 실패하면 어떤 스모크도 시작하지 않고 exit 1.
if [ -z "${FEATURE_SMOKE_RUNTIME_DIR:-}" ]; then
  source "$ROOT/.claude/skills/feature/scripts/lib/runtime-artifact.sh" || exit 1
  command -v cargo > /dev/null 2>&1 || { echo "cargo 없음 — Rust toolchain(rustup)을 설치하고 PATH 에 cargo 를 둔 뒤 다시 실행하라(예: . \"\$HOME/.cargo/env\"). 스모크를 실행하지 않는다" >&2; exit 1; }
  for cargo_step in "${CARGO_STEPS[@]}"; do
    echo "rust/: cargo $cargo_step"
    c0="$(mono)"
    # shellcheck disable=SC2086 # 단계 문자열을 인자로 나눈다
    (cd "$ROOT/rust" && cargo $cargo_step) > "$LOGS/cargo.log" 2>&1 \
      || { cat "$LOGS/cargo.log"; echo "cargo $cargo_step 실패 — 스모크를 실행하지 않는다" >&2; exit 1; }
    printf '%s\t%s\n' "$cargo_step" "$(awk -v a="$c0" -v b="$(mono)" 'BEGIN { printf "%.2f", b - a }')" >> "$LOGS/cargo.tsv"
  done
  c0="$(mono)"
  runtime_artifact_stage_build "$ROOT/rust" "$ROOT/.claude/skills/feature/bin" && runtime_artifact_verify "$ROOT/.claude/skills/feature/bin" \
    || { echo "Rust 런타임 스테이징·검증 실패: $RUNTIME_ARTIFACT_DETAIL — 스모크를 실행하지 않는다" >&2; exit 1; }
  printf '%s\t%s\n' "stage+verify" "$(awk -v a="$c0" -v b="$(mono)" 'BEGIN { printf "%.2f", b - a }')" >> "$LOGS/cargo.tsv"
  FEATURE_SMOKE_RUNTIME_DIR="$ROOT/.claude/skills/feature/bin"
  export FEATURE_SMOKE_RUNTIME_DIR
fi
if [ "$PROFILE" = release ]; then
  # 배포 검사: 추적하는 셸 파일 전부의 문법(설치본에 들어가는 스크립트 포함). 스모크와 겹치지 않는 검사만 둔다
  echo "release: bash -n (추적하는 *.sh 전부)"
  ( set -o pipefail; git ls-files -z '*.sh' | xargs -0 -n1 bash -n ) > "$LOGS/release-syntax.log" 2>&1 || { cat "$LOGS/release-syntax.log"; echo "배포 검사(bash -n) 실패 — 스모크를 실행하지 않는다" >&2; exit 1; }
fi
start="$(date +%s)"
if [ "$n_jobs" = "$n_files" ]; then
  echo "스모크 ${n_files}개, 동시 ${JOBS}개, 한도 ${SMOKE_TIMEOUT_SEC}s — 로그: ${LOGS}"
else
  echo "스모크 ${n_files}개(작업 ${n_jobs}개 — 사례 묶음으로 나눔), 동시 ${JOBS}개, 한도 ${SMOKE_TIMEOUT_SEC}s, 프로파일 ${PROFILE} — 로그: ${LOGS}"
fi
[ "$PROFILE" = full ] || [ "$PROFILE" = release ] || echo "선택 실행($PROFILE): 고른 작업만 돈다 — 전체 검증은 인자 없이 또는 --full"
if [ "$SMOKE_PROGRESS_SEC" -gt 0 ]; then progress_loop "$SMOKE_PROGRESS_SEC" "$n_jobs" & progress_pid=$!; fi
# 전경 명령이 끝날 때까지 trap 이 미뤄지지 않도록 xargs 를 배경에서 돌리고 wait 로 기다린다
printf '%s\n' "$ordered" | xargs -P "$JOBS" -I{} bash -c 'run_one "$1" "$2" "$3" "$4" "$5"' _ {} "$LOGS" "$SMOKE_TIMEOUT_SEC" "$CLEANUP_GRACE_TICKS" "$FAIL_FAST" &
xargs_pid=$!
wait "$xargs_pid"
xargs_pid=""
progress_stop
# run_one 이 정리하지 못하고 끝난 스모크(셸이 죽었거나 그룹 소멸을 확인하지 못함)의 그룹·감시자를 정리한다
owned_cleanup

# 시간 기록: "<작업 ID>\t<초>\t<상태>". 통과 시간은 덮어쓰고, 실패·중단 시간은 통과 기록이 없을 때만 남긴다. 동시 실행끼리 잠금 뒤 합친다
mkdir -p "$(dirname "$TIMINGS")" && if lock_dir "$TIMINGS.lock"; then
  tmp_timings="$(mktemp "$TIMINGS.XXXXXX")"
  { [ ! -f "$TIMINGS" ] || cat "$TIMINGS"; awk '$1 != "SKIP" { s = ($1 == "PASS") ? "PASS" : "FAIL"; sub(/s$/, "", $3); print $2 "\t" $3 "\t" s }' "$LOGS/jobs.txt"; } \
    | awk -F'\t' '{ st = ($3 == "") ? "PASS" : $3; if (st == "PASS" || !($1 in t) || s[$1] != "PASS") { t[$1] = $2; s[$1] = st } } END { for (k in t) print k "\t" t[k] "\t" s[k] }' \
    > "$tmp_timings" && mv "$tmp_timings" "$TIMINGS"
  rm -f "$tmp_timings"; rmdir "$TIMINGS.lock"
fi
# 집계: 기대 집합은 계획의 작업 집합(job_lines)이다 — 실행 순서 목록이 아니다. 각 계산은 명령 하나로 하고 그 종료 코드를 본다.
# 집계 계산이 실패하면(agg_err) 결과를 확정하지 않는다 — 125(시간 초과가 확인됐으면 124)
agg_err=""
fails="$(grep -c '^FAIL ' "$LOGS/summary.txt")"; [ "$?" -le 1 ] || agg_err+=" summary.txt"
passes="$(grep -c '^PASS ' "$LOGS/summary.txt")"; [ "$?" -le 1 ] || agg_err+=" summary.txt"
job_fails="$(grep -c '^FAIL ' "$LOGS/jobs.txt")"; [ "$?" -le 1 ] || agg_err+=" jobs.txt"
skipped="$(awk '$1=="SKIP" {print $2}' "$LOGS/jobs.txt")" || agg_err+=" skipped"
if [ -n "$skipped" ]; then
  [ "$FAIL_FAST" = 1 ] && [ "$job_fails" -gt 0 ] || agg_err+=" unexpected-skip"
  echo "실패 뒤 미실행 작업 $(printf '%s\n' "$skipped" | grep -c .)개 (SKIP) — 다음 실행에서 다시 검사한다"
fi
inconclusive="$(grep -c ' INCONCLUSIVE(' "$LOGS/jobs.txt")"; [ "$?" -le 1 ] || agg_err+=" jobs.txt"
# 시간 초과는 작업 ID(basename)로 합쳐 한 번씩 센다: 감시자·실행기가 남긴 표식(결과 줄이 쓰이기 전에 run_one 이 죽어도 남는다) ∪ 작업 결과 줄의 TIMEOUT(표식을 못 써도 남는다)
timeout_ids="$(set -o pipefail; { find "$LOGS" -maxdepth 1 -name '*.timeout'; s1=$?; awk '/ TIMEOUT\(/ { print $2 }' "$LOGS/jobs.txt"; s2=$?; [ "$s1$s2" = 00 ]; } \
  | awk '{ n = split($0, p, "/"); sub(/\.timeout$/, "", p[n]); if (!seen[p[n]]++) print p[n] }')" || agg_err+=" timeout"
timeouts=0; while IFS= read -r x; do [ -z "$x" ] || timeouts=$((timeouts + 1)); done <<< "$timeout_ids"
all_ids=""; units=""
# 결과 단위(파일 전체, 묶음이 다 고른 파일은 그 파일, 일부만 고른 묶음은 그 묶음)마다 summary.txt 에도 결과 줄이 있어야 한다 — 작업 줄이 다 있어도
# 파일 집계 줄이 빠졌으면(집계 잠금 실패 등) 그 결과는 확정되지 않았다
while IFS= read -r j; do
  all_ids+="$(job_id "$j")"$'\n'
  u="${j%%|*}"
  [ -z "${j#*|}" ] || case $'\n'"$complete_files"$'\n' in *$'\n'"$u"$'\n'*) ;; *) u="$(job_id "$j")";; esac
  case $'\n'"$units" in *$'\n'"$u"$'\n'*) ;; *) units+="$u"$'\n';; esac
done <<< "$job_lines"
missing="$(printf '%s' "$all_ids" | awk -v f="$LOGS/jobs.txt" 'BEGIN { while ((r = (getline l < f)) > 0) { split(l, a, " "); seen[a[2]] = 1 }; if (r < 0) exit 2 } NF && !($0 in seen)')" || agg_err+=" jobs.txt"
unit_missing="$(printf '%s' "$units" | awk -v f="$LOGS/summary.txt" 'BEGIN { while ((r = (getline l < f)) > 0) { split(l, a, " "); seen[a[2]] = 1 }; if (r < 0) exit 2 } NF && !($0 in seen)')" || agg_err+=" summary.txt"
missing="$(printf '%s\n%s\n' "$missing" "$unit_missing" | awk 'NF && !seen[$0]++')" || agg_err+=" missing"
dups="$(awk '{ if (c[$2]++ == 1) print $2 }' "$LOGS/jobs.txt")" || agg_err+=" jobs.txt"
wall="$(awk -v a="$RUN_MONO0" -v b="$(mono)" 'BEGIN { printf "%.1f", b - a }')"
echo "----"
[ -z "$missing" ] || printf 'MISSING %s\n' $missing
[ -z "$dups" ] || printf 'DUPLICATE %s\n' $dups
[ -z "$agg_err" ] || echo "[run-smokes] 결과를 집계하지 못했다(${agg_err# }) — 결과를 확정하지 않는다" >&2
echo "통과 $passes / 실패 $fails / $(( $(date +%s) - start ))s / TIMEOUT $timeouts / INCONCLUSIVE $inconclusive / MISSING $(printf '%s' "$missing" | grep -c .)"
if [ "$fails" != 0 ] || [ "$job_fails" != 0 ]; then
  grep '^FAIL ' "$LOGS/jobs.txt" | while read -r _ id _ extra; do
    lg="$LOGS/$(basename "$id").log"
    if [ -n "$extra" ]; then
      echo "===== $id $extra — 로그: $lg (끝 20줄) ====="
    else
      echo "===== $id (끝 20줄) ====="
    fi
    tail -20 "$lg"
    # 끝 20줄에 원인이 밀려나는 일이 잦다(실패 뒤에 러너 출력 꼬리를 붙이는 스모크) — 첫 실패 표시를 따로 보인다
    first="$(grep -m 2 -E '^\[SMOKE FAIL\]|^FAIL: |^\[FAIL\]' "$lg" 2>/dev/null | cut -c1-300)"
    [ -z "$first" ] || printf '%s\n' "$first" | sed 's/^/  첫 실패 표시: /'
    case "$id" in
      *@*) first_case="${id##*@}"; echo "  재현: bash tests/run-smokes.sh --strict-selectors ${id%@*}:${first_case%%+*}";;
      *) echo "  재현: bash tests/run-smokes.sh --strict-selectors $id";;
    esac
  done
fi
# 시간 초과가 하나라도 있으면 종료 코드는 124 다 — 같은 실행의 일반 실패가 그 뒤에 묻히지 않게 종류별로 한 줄에 모은다
awk '/^FAIL / { k = "일반 실패"; if ($0 ~ / TIMEOUT\(/) k = "시간 초과"; else if ($0 ~ / INCONCLUSIVE\(/) k = "결과 불명"; v[k] = v[k] " " $2; any = 1 }
  END { if (any) { printf "실패 종류:"; for (i = split("일반 실패|시간 초과|결과 불명", o, "|"); i > 0; i--) if (o[i] in v) printf " [%s]%s", o[i], v[o[i]]; print "" } }' "$LOGS/jobs.txt"
home_changed="$(home_writes)"
[ -z "$home_changed" ] || { echo "[FAIL] 스모크가 격리 홈의 보호된 공용 런타임 위치에 썼다:"; printf '%s\n' "$home_changed" | sed 's/^/  /'; } >&2
exit_code=0
if [ "$timeouts" != 0 ]; then exit_code=124
elif [ -n "$agg_err" ] || [ -n "$missing" ] || [ -n "$dups" ] || [ "$inconclusive" != 0 ]; then exit_code=125
elif [ "$fails" != 0 ] || [ "$job_fails" != 0 ] || [ -n "$home_changed" ]; then exit_code=1; fi
# 실행 결과를 JSON 으로 남긴다(작업별 시작·끝·CPU·로그, 최대 동시 작업 수, cargo 단계 시간)
jq -R -s --arg plan "$LOGS/plan.json" --arg wall "$wall" --argjson rc "$exit_code" --arg missing "$missing" --arg cargo "$(cat "$LOGS/cargo.tsv")" --arg mono0 "$RUN_MONO0" \
  --arg skipped "$skipped" --argjson fast "$FAIL_FAST" '
  (split("\n") | map(select(. != "") | split("\t") | {id:.[0], file:.[1], cases:(.[2] | split("+") | map(select(. != ""))),
     start:((.[3] | tonumber) - ($mono0 | tonumber)), end:((.[4] | tonumber) - ($mono0 | tonumber)), exit:(.[5] | tonumber), result:.[6],
     user_cpu_sec:(.[7] | tonumber), sys_cpu_sec:(.[8] | tonumber), log:.[9], limit_sec:(.[10] // "" | if . == "" then null else tonumber end)}
     | .sec = (.end - .start))) as $jobs
  | {caller:($ENV.FEATURE_TEST_RUN // null), wall_sec:($wall | tonumber), exit_code:$rc, plan:$plan,
     cargo:($cargo | split("\n") | map(select(. != "") | split("\t") | {step:.[0], sec:(.[1] | tonumber)})),
     missing:($missing | split("\n") | map(select(. != ""))), fail_fast:($fast==1), skipped:($skipped | split("\n") | map(select(. != ""))),
     max_concurrent:([$jobs[] | [.start, 1], [.end, -1]] | sort | reduce .[] as $e ({n:0, m:0}; .n += $e[1] | .m = ([.m, .n] | max)) | .m),
     job_sec_total:([$jobs[].sec] | add // 0), cpu_sec_total:([$jobs[] | .user_cpu_sec + .sys_cpu_sec] | add // 0),
     longest:([$jobs[]] | sort_by(-.sec) | .[0:5] | map({id, sec})), jobs:$jobs}' "$LOGS/jobs.detail.tsv" > "$LOGS/run.json" 2>/dev/null \
  && echo "기록: $LOGS/run.json (계획 $LOGS/plan.json)" || echo "[run-smokes] run.json 을 쓰지 못했다(jq)" >&2
# 작업 시간 린트: 위반은 통과(0)만 실패(1)로 바꾸고, 판정 불가는 시간 초과(124)가 아니면 125 다. 바뀐 종료 코드는 run.json 에도 적는다
if [ -f "$LINT" ]; then
  final_code="$exit_code"
  bash "$LINT" --times "$LOGS/run.json"; lint_rc=$?
  if [ "$lint_rc" = 1 ]; then [ "$exit_code" != 0 ] || final_code=1
  elif [ "$lint_rc" != 0 ] && [ "$exit_code" != 124 ]; then final_code=125; fi
  if [ "$final_code" != "$exit_code" ]; then
    exit_code="$final_code"
    [ ! -f "$LOGS/run.json" ] || { jq --argjson rc "$exit_code" '.exit_code = $rc' "$LOGS/run.json" > "$LOGS/run.json.tmp" && mv "$LOGS/run.json.tmp" "$LOGS/run.json"; } \
      || echo "[run-smokes] run.json 의 종료 코드를 고치지 못했다(jq)" >&2
  fi
fi
exit "$exit_code"
