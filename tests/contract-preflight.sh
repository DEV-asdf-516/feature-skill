#!/usr/bin/env bash
# =============================================================
# 이 저장소의 계약 preflight(CONTRACT_PREFLIGHT_CMD) — unit 의 targeted_test 가 고르는 스모크를 수용 전에 확인한다
# 파일 경로: tests/contract-preflight.sh (.claude/feature/config.sh 가 등록한다. 입력·결과 계약은 .claude/skills/feature/config.sh 의 CONTRACT_PREFLIGHT_CMD 설명)
#
# tests/run-smokes.sh 를 직접 부르는 argv 만 본다. 그 인자를 같은 실행기의 --plan --json 에 그대로 넘기고(셸 해석·빌드·스모크·모델 호출 0회),
# 선택 규칙은 여기서 다시 해석하지 않는다. 계약의 다른 명령은 실행하지 않는다.
#   PASS    실행기가 작업 집합을 정했다(항목에 작업 ID 를 남긴다)
#   FAIL    지금 있는 파일로 이미 틀린 선택
#   UNKNOWN 이 unit 이나 앞 unit 이 그 파일을 만들거나 고치기로 계약에 적혀 있어 아직 정할 수 없음, 또는 확인할 수 없는 래퍼
# 앞 unit 이 선택 파일이나 실행기를 고칠 때는 지금 계획이 유효해도 UNKNOWN 으로 남겨 기존 진입 재확인을 예약한다.
# CONTRACT_PREFLIGHT_UNIT 이 있으면 그 unit 만 본다 — 앞 unit 은 끝났으므로 그 unit 자신이 만드는 것만 UNKNOWN 으로 남는다.
# =============================================================
set -u -o pipefail
RUNNER=tests/run-smokes.sh
die() { echo "contract-preflight: $*" >&2; exit 2; }
contract="${CONTRACT_PREFLIGHT_CONTRACT:?}"; result="${CONTRACT_PREFLIGHT_RESULT:?}"; only="${CONTRACT_PREFLIGHT_UNIT:-}"
cd "${CONTRACT_PREFLIGHT_ROOT:?}" || die "worktree 루트를 열 수 없다"
work="$(mktemp -d "${TMPDIR:-/tmp}/contract-preflight-XXXXXX")" || die "임시 디렉터리를 만들지 못했다"
trap 'rm -rf "$work"' EXIT
: > "$work/items"

item() { # status code unit-id message
  jq -nc --arg s "$1" --arg c "$2" --arg u "$3" --arg m "$4" '{status:$s, code:$c, record_id:$u, check:"targeted_test", message:$m}' >> "$work/items" || die "결과 항목을 쓰지 못했다"
}
planned() { # path operations(JSON 배열) → 이 unit 이나 앞 unit 의 IMP 가 그 연산으로 그 경로를 바꾸면 0, 단순 불일치는 1
  local rc=0
  jq -e --arg p "$1" --argjson ops "$2" --argjson from "$first" --argjson to "$index" '
    [.units[$from:($to + 1)][].implementation_refs[]] as $refs
    | any(.implementation.points[] | select(.id | IN($refs[])) | .changes[] | select(.operation | IN($ops[]));
        . as $change | .path == $p or (.kind == "NEW_FILE_ROOT" and ($p | startswith($change.path))) )' "$contract" > /dev/null 2> "$work/planned.err" || rc=$?
  case "$rc" in 0|1) return "$rc";; *) die "변경 예정 경로를 읽지 못했다: $(cat "$work/planned.err")";; esac
}
selection_changes_before() { # 성공한 계획의 파일·실행기가 앞 unit 의 변경 범위에 있으면 진입 재확인이 필요하다
  [ -z "$only" ] && [ "$index" -gt 0 ] || return 1
  local rc=0
  jq -e --argjson to "$index" --arg runner "$RUNNER" --slurpfile plan "$work/plan.json" '
    [.units[:$to][].implementation_refs[]] as $refs
    | ([$plan[0].jobs[].file] + [$runner] | unique) as $paths
    | any(.implementation.points[] | select(.id | IN($refs[])) | .changes[];
        . as $change | (.path | startswith("tests/run-smokes/")) or any($paths[]; . == $change.path or ($change.kind == "NEW_FILE_ROOT" and startswith($change.path))))' "$contract" > /dev/null 2> "$work/planned.err" || rc=$?
  case "$rc" in 0|1) return "$rc";; *) die "선택 파일의 선행 변경을 읽지 못했다: $(cat "$work/planned.err")";; esac
}

if [ -n "$only" ]; then
  jq -e --arg u "$only" 'any(.units[]; .id == $u)' "$contract" > /dev/null || die "계약에 unit $only 이 없다"
fi
units="$(jq -c '.units | to_entries[] | {index:.key, id:.value.id, argv:.value.targeted_test.argv}' "$contract")" || die "계약을 읽지 못했다"
while IFS= read -r unit; do
  [ -n "$unit" ] || continue
  id="$(jq -r .id <<< "$unit")"; index="$(jq -r .index <<< "$unit")"; first=0
  if [ -n "$only" ]; then [ "$id" = "$only" ] || continue; first="$index"; fi
  argv=(); while IFS= read -r -d '' a; do argv+=("$a"); done < <(jq -j '.argv[] | ., "\u0000"' <<< "$unit")
  shown="$(jq -c .argv <<< "$unit")"; at="/units/$index/targeted_test/argv"
  args=()
  case "${argv[0]##*/}:${argv[1]:-}" in
    bash:"$RUNNER"|bash:"./$RUNNER") args=("${argv[@]:2}");;
    *) case "${argv[0]}" in
         "$RUNNER"|"./$RUNNER") args=("${argv[@]:1}");;
         *) case "$shown" in
              *run-smokes.sh*) item UNKNOWN SMOKE_WRAPPER_UNVERIFIED "$id" "$at $shown: 실행기를 다른 명령으로 감싸 선택을 확인하지 못했다. [\"bash\",\"$RUNNER\",\"--strict-selectors\",…] 로 직접 부르면 확인한다";;
            esac
            continue;;
       esac;;
  esac
  strict=0; plan_only=0; selectors=0; option_value=0; after_options=0
  # 옵션 값(-j/--base)은 선택자가 아니다. 실제 파일·사례 해석은 아래 실행기의 계획만 사용한다.
  for a in ${args[@]+"${args[@]}"}; do
    if [ "$after_options" = 1 ]; then selectors=1; continue; fi
    if [ "$option_value" = 1 ]; then option_value=0; continue; fi
    case "$a" in
      --) after_options=1;; -j|--base) option_value=1;;
      --strict-selectors) strict=1;; --plan|--json) plan_only=1;;
      -*) ;; *) selectors=1;;
    esac
  done
  if [ "$plan_only" = 1 ]; then item FAIL SMOKE_PLAN_ONLY "$id" "$at $shown: --plan 은 계획만 내고 테스트를 실행하지 않는다"; continue; fi
  if [ "$selectors:$strict" = 1:0 ]; then
    item FAIL SMOKE_STRICT_REQUIRED "$id" "$at $shown: 계약의 스모크 선택에는 --strict-selectors 가 필요하다 — 미래 파일 여부와 무관하다. $RUNNER 바로 뒤에 넣는다"
    continue
  fi

  plan() { rc=0; bash "$RUNNER" "$@" ${args[@]+"${args[@]}"} > "$work/plan.json" 2> "$work/plan.err" || rc=$?; }
  if [ "$strict" = 1 ]; then plan --plan --json; else plan --plan --json --strict-selectors; fi
  if [ "$strict" = 0 ] && jq -e 'any(.errors[]; .code == "NO_SELECTORS")' "$work/plan.json" > /dev/null 2>&1; then plan --plan --json; strict=1; fi
  jq -e '.version == 1 and (.jobs | type) == "array" and (.errors | type) == "array"' "$work/plan.json" > /dev/null 2>&1 \
    || die "unit $id: $RUNNER 가 계획을 내지 못했다(exit $rc): $(tail -3 "$work/plan.err" | paste -sd' ' -)"
  if [ "$rc" = 0 ]; then
    if [ "$strict" = 1 ]; then
      if selection_changes_before; then item UNKNOWN SMOKE_PLAN_MAY_CHANGE "$id" "$at 지금 계획은 유효하지만 앞 unit 이 선택 파일이나 실행기를 변경하므로 이 unit 의 첫 워커 호출 전에 다시 확인한다"
      else item PASS SMOKE_PLAN "$id" "작업 $(jq -r '(.jobs | length | tostring) + "개: " + ([.jobs[].id] | join(" "))' "$work/plan.json")"; fi
    else item FAIL SMOKE_STRICT_REQUIRED "$id" "$at $shown: 계약의 스모크 선택에는 --strict-selectors 가 필요하다 — 없으면 뒤늦은 선택 오류가 코드 실패로 처리된다. $RUNNER 바로 뒤에 넣는다"; fi
    continue
  fi
  while IFS= read -r err; do
    [ -n "$err" ] || continue
    code="$(jq -r .code <<< "$err")"; sel="$(jq -r '.selector // ""' <<< "$err")"
    file="${sel%:*}"; case "$file" in */*) ;; *) file="tests/$file";; esac
    pending=0
    case "$code" in
      NO_MATCH|NOT_EXACT) ! planned "$file" '["CREATE"]' || pending=1;;
      CASE_NOT_FOUND|CASE_NOT_SPLIT|DUPLICATE_CASE) ! planned "$file" '["CREATE","MODIFY"]' || pending=1;;
      OPTION_INVALID) ! planned "$RUNNER" '["CREATE","MODIFY"]' || pending=1;;
    esac
    why="$(jq -r '(if .selector then "\u0027" + .selector + "\u0027: " else "" end) + .message + (if .candidates == [] then "" else " — 쓸 수 있는 선택자: " + (.candidates | join(" ")) end)' <<< "$err")"
    if [ "$pending" = 1 ]; then item UNKNOWN "SMOKE_$code" "$id" "$at $why. 계약의 앞선 변경이나 이 unit 이 만들 것으로 적혀 있어 구현 뒤에 다시 확인한다"
    else item FAIL "SMOKE_$code" "$id" "$at $why. 받은 argv: $shown"; fi
  done < <(jq -c '.errors[]' "$work/plan.json")
done <<< "$units"

jq -sc '{version:1, items:.}' "$work/items" > "$result" || die "결과를 쓰지 못했다"
jq -r '.items[] | select(.status != "PASS") | "\(.status) \(.code) [\(.record_id)] \(.message)"' "$result"
! jq -e 'any(.items[]; .status == "FAIL")' "$result" > /dev/null
