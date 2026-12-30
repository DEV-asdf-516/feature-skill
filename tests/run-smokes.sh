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

source "$ROOT/tests/run-smokes/affected.sh" || config_error "변경 영향 분석 모듈을 불러오지 못했다"
source "$ROOT/tests/run-smokes/plan.sh" || config_error "계획 모듈을 불러오지 못했다"
source "$ROOT/tests/run-smokes/order.sh" || config_error "작업 순서 모듈을 불러오지 못했다"
smoke_select_jobs

# Rust 단계: 전체·배포는 fmt·clippy·test·release 빌드, 그 밖은 release 빌드·스테이징만(affected 는 rust/ 변경이면 넷 다)
CARGO_STEPS=("fmt --all -- --check" "clippy --locked --all-targets -- -D warnings" "test --locked" "build --locked --release")
case "$PROFILE" in
  full|release) ;;
  affected) [ "$AFFECTED_CARGO" = 1 ] || CARGO_STEPS=("build --locked --release");;
  *) CARGO_STEPS=("build --locked --release");;
esac
[ -z "${FEATURE_SMOKE_RUNTIME_DIR:-}" ] || CARGO_STEPS=()

smoke_order_jobs
counts="$(printf '%s\n' "$job_lines" | awk -F'|' 'NF { j++; if (!f[$1]++) n++ } END { print j + 0, n + 0 }')" || config_error "작업 수를 세지 못했다(awk)"
read -r n_jobs n_files <<< "$counts"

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

source "$ROOT/tests/run-smokes/job.sh" || config_error "작업 실행 모듈을 불러오지 못했다"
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

source "$ROOT/tests/run-smokes/report.sh" || config_error "결과 집계 모듈을 불러오지 못했다"
