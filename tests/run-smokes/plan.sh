#!/usr/bin/env bash
# 프로파일과 선택자에 해당하는 작업 집합을 확정한다.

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

smoke_select_jobs() {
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
}

print_plan() {
  echo "계획: 요청 프로파일 $REQUESTED_PROFILE → 실행 프로파일 $PROFILE, 파일 ${n_files}개 · 작업 ${n_jobs}개 · 동시 ${JOBS}개 · 한도 ${SMOKE_TIMEOUT_SEC}s"
  [ -z "$AFFECTED_REASONS" ] || printf '%s' "$AFFECTED_REASONS" | sed 's/^/  영향: /'
  if [ "${#CARGO_STEPS[@]}" -gt 0 ]; then printf '  Rust: cargo %s\n' "${CARGO_STEPS[@]}"; else echo "  Rust: 바깥 실행의 런타임을 쓴다(빌드 없음)"; fi
  printf '%s\n' "$ordered" | while IFS= read -r j; do echo "  작업 $(job_id "$j")"; done
  [ "$PROFILE" = full ] || [ "$PROFILE" = release ] || echo "  선택 실행: 위 작업만 돈다(전체 검증 아님 — 전체는 인자 없이 또는 --full)"
}
