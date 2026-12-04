#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/check-plan.sh
# 검사 계획(check-plan.json) 사전 전달 — 준비·워커 프롬프트 블록·입력 지문
# fast-check.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: CHECK_PLAN_VERSION·CHECK_PLAN_STATUS 등(fast-check.sh 가 정한다).
# =============================================================

check_guide_path() { # CHECK_GUIDE_FILE 의 앞뒤 공백을 뗀 값(미설정이면 빈 출력)
  local g="${CHECK_GUIDE_FILE:-}"
  g="${g#"${g%%[![:space:]]*}"}"; g="${g%"${g##*[![:space:]]}"}"
  printf '%s' "$g"
}
check_plan_enabled() { unit_check_configured || fast_check_configured || [ -n "$(check_guide_path)" ]; }
check_guide_validate() { # 0 = 미설정 또는 유효 / 1 = 틀림(CHECK_PLAN_ERROR)
  local g root dir; g="$(check_guide_path)"; CHECK_PLAN_ERROR=""
  [ -n "$g" ] || return 0
  case "/$g/" in
    //*|*/./*|*/../*|*//*|*'*'*|*'?'*)
      CHECK_PLAN_ERROR="CHECK_GUIDE_FILE('$g')이 worktree 상대 경로가 아니다(절대 경로·'./'·'..'·빈 세그먼트·glob 불가) — config.sh 를 고친 뒤 재실행"; return 1;;
  esac
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || { CHECK_PLAN_ERROR="worktree 루트를 확인할 수 없다(CHECK_GUIDE_FILE 검증)"; return 1; }
  if [ -L "$root/$g" ] || [ ! -f "$root/$g" ]; then
    CHECK_PLAN_ERROR="CHECK_GUIDE_FILE('$g')이 이 worktree($root)의 일반 파일이 아니다(없음·디렉터리·심볼릭 링크) — 원본 저장소나 다른 위치의 같은 이름 파일로 대신하지 않는다. 파일을 이 worktree 에 두거나 config.sh 를 고친 뒤 재실행"; return 1
  fi
  dir="$(cd "$(dirname "$root/$g")" && pwd -P)" || { CHECK_PLAN_ERROR="CHECK_GUIDE_FILE('$g')의 디렉터리를 확인할 수 없다"; return 1; }
  case "$dir/" in "$(cd "$root" && pwd -P)"/*) ;; *) CHECK_PLAN_ERROR="CHECK_GUIDE_FILE('$g')이 worktree($root) 밖을 가리킨다(상위 디렉터리의 심볼릭 링크) — worktree 안의 파일만 쓴다"; return 1;; esac
}
# 명령 문자열의 토큰 중 그 tree 의 파일(blob)인 것 — 정책 지문(unit_check_policy_extra_paths ②)과 같은 규칙이다. 셸 문법을 해석하지 않는다(공백 분리, glob 없음).
_check_plan_cmd_files() { # cmd tree
  local tok p
  ( set -f
    for tok in $1; do
      p="${tok#./}"
      case "$p" in ''|/*|-*) continue;; esac
      [ "$(git cat-file -t "$2:$p" 2>/dev/null)" != blob ] || printf '%s\n' "$p"
    done ) | sort -u
}
_check_plan_path_rows() { # tree source  (stdin: 한 줄에 경로 하나) → JSON 배열
  local tree="$1" src="$2" p obj
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    obj="$(git rev-parse -q --verify "$tree:$p" 2>/dev/null || true)"
    jq -nc --arg p "$p" --arg s "$src" --arg o "$obj" '{path: $p, source: $s, present: ($o != ""), object: (if $o == "" then null else $o end)}'
  done | jq -sc '.'
}
# check_plan_prepare <out-file> [unit-id unit-dir [with-risk]] — with-risk(수정자 계획)면 위험도별 검증만 설정돼 있어도 만든다. 계획을 만들고 CHECK_PLAN_STATUS(disabled|enabled)·CHECK_PLAN_FP·CHECK_PLAN_CHANGED(직전 계획과 지문이 다름)를 채운다.
#   반환 1 = 만들 수 없다(CHECK_PLAN_ERROR — 호출자는 워커를 부르지 않는다). 검사 명령·모델 호출 0회.
check_plan_prepare() {
  local out="$1" id="${2:-}" unit_dir="${3:-}" tree guide guide_sha="" unit_rows fast_rows declared="" tok p prev="" ttest="" conv_rel fp base
  CHECK_PLAN_STATUS=disabled; CHECK_PLAN_FP=""; CHECK_PLAN_CHANGED=0; CHECK_PLAN_ERROR=""
  check_guide_validate || return 1
  check_plan_enabled || { [ "${4:-}" = with-risk ] && risk_verify_configured; } || return 0
  guide="$(check_guide_path)"
  tree="$(snapshot_worktree_tree)" || { CHECK_PLAN_ERROR="작업 트리 스냅샷 실패(검사 계획)"; return 1; }
  [ -z "$guide" ] || guide_sha="$(sha256_stdin < "$(git rev-parse --show-toplevel)/$guide")" || { CHECK_PLAN_ERROR="CHECK_GUIDE_FILE 지문 계산 실패"; return 1; }
  # 선언된 정책 경로는 적힌 그대로(정규화만) 싣는다 — 없는 경로를 지우거나 채우지 않는다(없음은 present:false. 오타 판정은 기존 unit_check_policy_preflight 가 한다).
  if unit_check_configured; then
    declared="$( ( set -f; for tok in ${UNIT_CHECK_POLICY_PATHS:-}; do p="${tok#./}"; while [ "${p%/}" != "$p" ]; do p="${p%/}"; done; [ -z "$p" ] || printf '%s\n' "$p"; done ) | sort -u )"
    unit_rows="$( { printf '%s\n' "$declared" | _check_plan_path_rows "$tree" UNIT_CHECK_POLICY_PATHS
                    _check_plan_cmd_files "${UNIT_CHECK_CMD:-}" "$tree" | _check_plan_path_rows "$tree" command-token; } | jq -sc 'add | unique_by(.path)' )" || { CHECK_PLAN_ERROR="검사 계획 경로 목록 구성 실패"; return 1; }
  else unit_rows='[]'; fi
  if fast_check_configured; then
    fast_rows="$(_check_plan_cmd_files "$(fast_check_cmd)" "$tree" | _check_plan_path_rows "$tree" command-token)" || { CHECK_PLAN_ERROR="검사 계획 경로 목록 구성 실패"; return 1; }
  else fast_rows='[]'; fi
  [ -z "$unit_dir" ] || [ ! -f "$unit_dir/unit.json" ] || ttest="$(jq -r '.targeted_test // ""' "$unit_dir/unit.json")"
  conv_rel="${CONVENTIONS_FILE#"$PROJECT_ROOT"/}"
  [ ! -f "$out" ] || prev="$(jq -r '.fingerprint // ""' "$out" 2>/dev/null || true)"
  base="$(jq -n --argjson v "$CHECK_PLAN_VERSION" --arg id "$id" --arg scope "${unit_dir:+$unit_dir/scope.json}" \
    --arg ucmd "${UNIT_CHECK_CMD:-}" --argjson uon "$(unit_check_configured && echo true || echo false)" --arg uto "${UNIT_CHECK_TIMEOUT_SEC:-120}" --argjson urows "$unit_rows" \
    --arg fcmd "$(fast_check_cmd)" --argjson fon "$(fast_check_configured && echo true || echo false)" --arg fto "${FAST_CHECK_TIMEOUT_SEC:-120}" --argjson frows "$fast_rows" \
    --arg guide "$guide" --arg gsha "$guide_sha" --arg conv "$conv_rel" --argjson convp "$([ -f "$CONVENTIONS_FILE" ] && echo true || echo false)" \
    --arg ttest "$ttest" --argjson risk "$(risk_verify_configured && echo true || echo false)" '
    def check(name; setting; on; cmd; to; rows; when; this_turn):
      { name: name, setting: setting, status: (if on then "configured" else "disabled" end) }
      + (if on then { command: cmd, timeout_sec: (to | tonumber? // to), when: when, runs_after_this_turn: this_turn, policy_paths: rows,
                      rule_sources: (if (rows | length) > 0 then "declared" else "unknown" end) }
         else { note: "미설정 — 이 검사는 실행되지 않는다(통과가 아니라 생략이다)" } end);
    { version: $v, kind: "check-plan", advisory: true,
      note: "사전 안내다(판정 아님). 검사는 하네스가 아래 when 의 위치에서 실행하고 종료 코드로 판정한다. 명령 문자열은 규칙의 설명이 아니다 — rule_sources 가 unknown 이면 검사기가 읽는 규칙·설정 경로를 하네스가 모른다는 뜻이다(추측하지 않는다).",
      unit_id: (if $id == "" then null else $id end), unit_scope: (if $scope == "" then null else $scope end),
      checks: [
        check("unit-check"; "UNIT_CHECK_CMD"; $uon; $ucmd; $uto; $urows; "각 unit 의 워커 턴 뒤, 그 unit 의 targeted test 앞(unit 마다, 위반은 그 unit 의 수정 턴으로)"; ($id != "")),
        check("fast-check"; "FAST_CHECK_CMD"; $fon; $fcmd; $fto; $frows; "모든 unit 이 끝난 뒤, 구현 리뷰어 호출 직전마다(unit 마다 실행하지 않는다, 위반은 check-fix 수정 턴으로)"; false) ],
      guide: (if $guide == "" then { status: "disabled" } else { status: "configured", path: $guide, sha256: $gsha, note: "프로젝트가 쓴 안내 문서다 — 필요한 부분만 읽는다. 검사 판정을 대신하지 않는다." } end),
      conventions: { path: $conv, present: $convp },
      targeted_test: (if $ttest == "" then null else { command: $ttest, when: "이 unit 의 Unit 정적 검사 뒤(하네스가 실행)" } end),
      later_stages: ([ { name: "TEST_CMD", when: "구현 리뷰 승인 뒤 전체 검증" }, { name: "LINT_CMD", when: "TEST_CMD 뒤" } ]
                     + (if $risk then [ { name: "RISK_VERIFY_CMD", when: "구현 리뷰 승인 뒤, TEST_CMD 앞" } ] else [] end)) }')" \
    || { CHECK_PLAN_ERROR="검사 계획 JSON 구성 실패"; return 1; }
  fp="$(printf '%s' "$base" | jq -cS '.' | sha256_stdin)" || { CHECK_PLAN_ERROR="검사 계획 지문 계산 실패"; return 1; }
  [ -z "$prev" ] || [ "$prev" = "$fp" ] || CHECK_PLAN_CHANGED=1
  mkdir -p "$(dirname "$out")" && printf '%s' "$base" | jq --arg fp "$fp" --argjson changed "$([ "$CHECK_PLAN_CHANGED" = 1 ] && echo true || echo false)" \
    '. + {fingerprint: $fp, changed_since_previous: $changed}' > "$out.tmp" && mv "$out.tmp" "$out" || { CHECK_PLAN_ERROR="검사 계획 기록 실패: $out"; return 1; }
  CHECK_PLAN_STATUS=enabled; CHECK_PLAN_FP="$fp"
}
# check_plan_prompt_block <plan-file> <full|short> → 워커 프롬프트에 넣을 짧은 블록(경로·요약만 — 검사 스크립트·안내 문서 본문은 넣지 않는다)
check_plan_prompt_block() {
  jq -r --arg path "$1" --arg mode "$2" '
    def paths: [ .checks[] | select(.status == "configured") | .policy_paths[] | .path + (if .present then "" else "(아직 없음)" end) ] | unique;
    if $mode == "short" then
      "[CHECK PLAN] 이 작업 단위에 이미 전달한 검사 계획 그대로다(변경 없음) — \($path) (지문 \(.fingerprint[0:12])). 하네스가 종전 위치에서 검사를 다시 실행한다."
    else
      "[CHECK PLAN — 하네스가 실행할 결정론적 검사의 사전 안내(판정 아님)" + (if .changed_since_previous then " · 직전 계획에서 바뀜" else "" end) + "]\n"
      + "계획 파일: \($path) (지문 \(.fingerprint[0:12]))\n"
      + ([ .checks[] | if .status == "configured"
             then "- \(.name) (\(.setting)): `\(.command)` — \(.when)"
             else "- \(.name) (\(.setting)): 미설정 — 실행되지 않는다(통과가 아니라 생략)" end ] | join("\n")) + "\n"
      + (if (paths | length) > 0 then "- 규칙·설정 경로(선언된 것): \(paths | join(", "))\n"
         else "- 규칙·설정 경로: 선언된 것 없음(unknown) — 명령 문자열에서 규칙을 추측하지 않는다\n" end)
      + (if .guide.status == "configured" then "- 검사 안내 문서: \(.guide.path)\n" else "" end)
      + (if .targeted_test != null then "- targeted test: `\(.targeted_test.command)` — \(.targeted_test.when)\n" else "" end)
      + "위 경로 가운데 이번에 고칠 파일과 관련된 것만, 필요한 부분만 읽는다" + (if .conventions.present then "(\(.conventions.path) 는 이미 위 규칙 블록에 있다 — 다시 붙이지 않았다)" else "" end) + ". 검사 명령을 직접 실행하지 않는다. 검사를 통과시키거나 피하려고 검사 명령·스크립트·규칙/설정 파일을 고치거나 억제 표시를 넣지 않는다 — 다만 합의 문서(implementation.md · approach.md)가 요구하고 이번 작업 scope 안에 있는 규칙·설정 파일 변경은 정상 구현이다(그대로 구현한다). 규칙의 뜻이 불명확하면 추측해 요구사항을 바꾸지 않는다. 이 블록과 무관하게 하네스가 종전 위치에서 검사를 다시 실행해 종료 코드로 판정한다.\n"
      + "[/CHECK PLAN]"
    end' "$1"
}
# native 워커 요청의 입력 지문에 접는 값: 검사 설정(명령·제한 시간·선언 경로·안내 문서 경로) + 그 호출에 전달한 계획 파일 + 안내 문서의 현재 내용
# + 선언된 규칙·설정 경로(계획의 policy_paths) 가운데 **그 턴의 워커가 고칠 수 없는 것**의 현재 내용. 요청 발행 뒤 이 중 하나라도 바뀌면 캡처된 결과는 낡은 안내를 받은 것이다.
#   둘째 인자 = 그 턴의 쓰기 범위(unit 턴은 units/<id>/scope.json, 그 밖은 feature-scope.json). 이 범위 안의 경로는 내용 지문에서 뺀다 — 워커가 합의된 scope 안의
#   규칙 파일을 정상적으로 고칠 수 있고, 지문은 수용 직전(워커가 고친 뒤)에 다시 계산되기 때문이다(그 변경은 Unit 정적 검사 증거 지문이 맡는다).
#   범위 밖 경로 전부를 넣지 않는다(선언된 경로만) — 무관한 파일로 요청을 낡게 만들지 않는다. 안내 문서는 gitignore 된 파일일 수 있어 디스크에서 읽는다.
# 검사·안내 문서가 전부 미설정이면 빈 출력이다(스냅샷도 없다 — 미설정 설치의 지문은 이 기능 이전과 같다).
check_plan_input_fingerprint() { # plan-file [writable-scope-file]
  check_plan_enabled || return 0
  local plan="$1" scope="${2:-}" tree empty guide root ps guide_writable=0
  local paths=() excl=()
  tree="$(snapshot_worktree_tree)" || return 1
  empty="$(git hash-object -t tree /dev/null)" || return 1
  guide="$(check_guide_path)"
  if [ -n "$scope" ] && [ -f "$scope" ]; then
    while IFS= read -r ps; do [ -z "$ps" ] || excl+=(":(exclude,literal)$ps"); done \
      < <(jq -r '.files[]?, ((.new_file_roots // [])[] | sub("/+$"; "") + "/")' "$scope") || return 1
    [ -z "$guide" ] || ! jq -e --arg p "$guide" '((.files // []) | index($p) != null) or ([(.new_file_roots // [])[] | sub("/+$"; "")] | any(. as $r | $p | startswith($r + "/")))' "$scope" >/dev/null 2>&1 \
      || guide_writable=1
  fi
  if [ -f "$plan" ]; then
    while IFS= read -r ps; do [ -z "$ps" ] || paths+=(":(literal)$ps"); done < <(jq -r '[.checks[]? | .policy_paths[]? | .path] | unique | .[]' "$plan") || return 1
  fi
  { printf 'check-plan-input-v2\0%s\0%s\0%s\0%s\0%s\0%s\0' "${UNIT_CHECK_CMD:-}" "$(fast_check_cmd)" "${UNIT_CHECK_POLICY_PATHS:-}" "$guide" \
      "${UNIT_CHECK_TIMEOUT_SEC:-120}" "${FAST_CHECK_TIMEOUT_SEC:-120}"
    [ ! -f "$plan" ] || cat "$plan"
    printf '\0policy\0'
    [ "${#paths[@]}" -eq 0 ] || git diff --raw -z --no-renames --no-abbrev "$empty" "$tree" -- "${paths[@]}" ${excl[@]+"${excl[@]}"} || exit 1
    printf '\0guide\0'
    if [ -n "$guide" ] && [ "$guide_writable" = 0 ]; then
      root="$(git rev-parse --show-toplevel)" || exit 1
      if [ -f "$root/$guide" ]; then cat "$root/$guide"; else printf 'absent'; fi
    fi; } | sha256_stdin
}
