#!/usr/bin/env bash
# =============================================================
# 컨벤션 린트 — conventions.md 의 기계 검사 두 가지(소스 파일 줄 수, 스모크 작업 시간)
# 파일 경로: tests/lint-conventions.sh
# 사용법:
#   bash tests/lint-conventions.sh                   # 줄 수: 추적 파일과 무시되지 않은 새 파일
#   bash tests/lint-conventions.sh --times <run.json> # 작업 시간: run-smokes.sh 가 쓴 run.json 의 작업별 CPU 시간(user_cpu_sec + sys_cpu_sec)
# 면제 목록: tests/lint-conventions.exempt — 탭 구분, "lines<TAB>경로<TAB>기록 줄 수" 또는 "time<TAB>작업 ID". 빈 줄과 # 줄은 건너뛴다.
# 출력: 위반마다 "LINT <규칙> <대상>: <이유>" 한 줄(stdout).
# 종료 코드: 0 위반 없음 / 1 위반 있음 / 125 판정 불가(인자·면제 목록 형식·git·run.json 오류 — 일부만 읽은 결과로 판정하지 않는다)
# =============================================================
set -u
LINE_LIMIT=1000
TIME_LIMIT_SEC=300
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXEMPT="$ROOT/tests/lint-conventions.exempt"
die() { echo "[lint-conventions] $* — 판정하지 않는다" >&2; exit 125; }

MODE=lines; RUN_JSON=""
case "$#:${1:-}" in
  0:) ;;
  2:--times) MODE=times; RUN_JSON="$2";;
  *) die "사용법: lint-conventions.sh [--times <run.json>]";;
esac

[ -f "$EXEMPT" ] || die "면제 목록이 없다: $EXEMPT"
exempt="$(awk -F'\t' '
  /^[[:space:]]*$/ || /^#/ { next }
  { ok = ($1 == "lines" && NF == 3 && $2 != "" && $3 ~ /^[0-9]+$/) || ($1 == "time" && NF == 2 && $2 != "") }
  !ok { printf "%d행: 형식이 다르다: %s\n", NR, $0 > "/dev/stderr"; bad = 1; next }
  seen[$1 FS $2]++ { printf "%d행: 같은 항목이 두 번 있다: %s\n", NR, $2 > "/dev/stderr"; bad = 1; next }
  { print }
  END { exit bad }' "$EXEMPT")" || die "면제 목록을 읽지 못했다: $EXEMPT"
export LINT_EXEMPT="$exempt"

if [ "$MODE" = times ]; then
  # -s: 빈 파일은 jq 가 값 없이 0 으로 끝나므로 문서 수까지 본다.
  # 벽시계(sec)는 같은 스모크가 장비 부하에 따라 몇 배씩 달라지므로 CPU 시간(사용자+시스템)으로 잰다
  over="$(jq -r -s --argjson limit "$TIME_LIMIT_SEC" '
    if length != 1 or (.[0] | type) != "object" or (.[0].jobs | type) != "array" then error("jobs 배열을 가진 문서 하나가 아니다")
    else .[0].jobs[] | (.id | tostring) as $id
      | if (.user_cpu_sec | type) != "number" or (.sys_cpu_sec | type) != "number" then error("작업 \($id) 에 CPU 시간이 없다") else . end
      | (.user_cpu_sec + .sys_cpu_sec) as $cpu | select($cpu > $limit) | [$id, ($cpu | floor | tostring)] | @tsv end' \
    "$RUN_JSON" 2>&1)" || die "run.json 을 읽지 못했다: $RUN_JSON ($over)"
  found="$(printf '%s\n' "$over" | awk -F'\t' -v limit="$TIME_LIMIT_SEC" '
    BEGIN { n = split(ENVIRON["LINT_EXEMPT"], e, "\n"); for (i = 1; i <= n; i++) { split(e[i], p, "\t"); if (p[1] == "time") listed[p[2]] = 1 } }
    NF && !($1 in listed) { printf "LINT time %s: CPU %s초 — 한도 %s초를 넘는다\n", $1, $2, limit }')" || die "작업 시간을 대조하지 못했다(awk)"
  [ -z "$found" ] || { printf '%s\n' "$found"; exit 1; }
  echo "lint-conventions: 작업 시간 위반 없음(CPU 한도 ${TIME_LIMIT_SEC}초)"
  exit 0
fi

paths="$(set -o pipefail; git -C "$ROOT" -c core.quotepath=off ls-files --cached --others --exclude-standard \
  | awk '/\.(sh|rs|py|mjs|js|ts|tsx|jq)$/ && $0 !~ /^tests\/(reference-js|reviewer-cases)\//')" || die "파일 목록을 읽지 못했다(git ls-files)"
counts=""
while IFS= read -r path; do
  [ -n "$path" ] && [ -f "$ROOT/$path" ] || continue
  n="$(wc -l < "$ROOT/$path")" || die "줄 수를 세지 못했다: $path"
  counts+="$path"$'\t'"$((n))"$'\n'
done <<< "$paths"
found="$(set -o pipefail; printf '%s' "$counts" | awk -F'\t' -v limit="$LINE_LIMIT" '
  BEGIN { n = split(ENVIRON["LINT_EXEMPT"], e, "\n"); for (i = 1; i <= n; i++) { split(e[i], p, "\t"); if (p[1] == "lines") max[p[2]] = p[3] + 0 } }
  ($1 in max) {
    used[$1] = 1
    if ($2 > max[$1]) printf "LINT lines %s: %d줄 — 면제 목록의 기록(%d줄)보다 늘었다\n", $1, $2, max[$1]
    else if ($2 <= limit) printf "LINT lines %s: %d줄 — 한도 안이다. tests/lint-conventions.exempt 에서 이 줄을 지운다\n", $1, $2
    next
  }
  $2 > limit { printf "LINT lines %s: %d줄 — 한도 %d줄을 넘는다\n", $1, $2, limit }
  END { for (f in max) if (!(f in used)) printf "LINT lines %s: 면제 목록에 있지만 검사 대상 파일이 아니다 — 목록에서 지운다\n", f }' | LC_ALL=C sort)" \
  || die "줄 수를 대조하지 못했다(awk)"
[ -z "$found" ] || { printf '%s\n' "$found"; exit 1; }
echo "lint-conventions: 줄 수 위반 없음(한도 ${LINE_LIMIT}줄)"
