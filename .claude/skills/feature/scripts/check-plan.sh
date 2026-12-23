#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/check-plan.sh
# 검사 계획(check-plan.json) 사전 전달 — 준비·워커 프롬프트 블록·입력 지문, 오케스트레이터용 계약 작성 계획(contract-plan.json) — 준비·요약
# fast-check.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: CHECK_PLAN_VERSION·CHECK_PLAN_STATUS·CONTRACT_PLAN_VERSION·CONTRACT_PLAN_FILE 등(fast-check.sh 가 정한다).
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
  local out="$1" id="${2:-}" unit_dir="${3:-}" tree guide guide_sha="" unit_rows fast_rows declared="" tok p prev="" ttest="null" conv_rel fp base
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
  [ -z "$unit_dir" ] || [ ! -f "$unit_dir/unit.json" ] || ttest="$(jq -c '.targeted_test.argv // null' "$unit_dir/unit.json")" || { CHECK_PLAN_ERROR="unit.json 의 targeted_test.argv 읽기 실패"; return 1; }
  conv_rel="${CONVENTIONS_FILE#"$PROJECT_ROOT"/}"
  [ ! -f "$out" ] || prev="$(jq -r '.fingerprint // ""' "$out" 2>/dev/null || true)"
  base="$(jq -n --argjson v "$CHECK_PLAN_VERSION" --arg id "$id" --arg scope "${unit_dir:+$unit_dir/scope.json}" \
    --arg ucmd "${UNIT_CHECK_CMD:-}" --argjson uon "$(unit_check_configured && echo true || echo false)" --arg uto "${UNIT_CHECK_TIMEOUT_SEC:-120}" --argjson urows "$unit_rows" \
    --arg fcmd "$(fast_check_cmd)" --argjson fon "$(fast_check_configured && echo true || echo false)" --arg fto "${FAST_CHECK_TIMEOUT_SEC:-120}" --argjson frows "$fast_rows" \
    --arg guide "$guide" --arg gsha "$guide_sha" --arg conv "$conv_rel" --argjson convp "$([ -f "$CONVENTIONS_FILE" ] && echo true || echo false)" \
    --argjson ttest "$ttest" --argjson risk "$(risk_verify_configured && echo true || echo false)" '
    def check(name; setting; on; cmd; to; rows; when; this_turn):
      { name: name, setting: setting, status: (if on then "configured" else "disabled" end) }
      + (if on then { command: cmd, timeout_sec: (to | tonumber? // to), when: when, runs_after_this_turn: this_turn, policy_paths: rows,
                      rule_sources: (if (rows | length) > 0 then "declared" else "unknown" end) }
         else { note: "not configured — this check does not run (skipped, not passed)" } end);
    { version: $v, kind: "check-plan", advisory: true,
      note: "Advance guidance, not a verdict. The harness runs each check at the point given by when and judges it by exit code. A command string is not a description of the rules — rule_sources unknown means the harness does not know which rule/config paths the checker reads (do not guess).",
      unit_id: (if $id == "" then null else $id end), unit_scope: (if $scope == "" then null else $scope end),
      checks: [
        check("unit-check"; "UNIT_CHECK_CMD"; $uon; $ucmd; $uto; $urows; "after the worker turn of each unit, before the targeted test of that unit (per unit; violations go to the fix turn of that unit)"; ($id != "")),
        check("fast-check"; "FAST_CHECK_CMD"; $fon; $fcmd; $fto; $frows; "after all units finish, right before every implementation reviewer call (not per unit; violations go to a check-fix turn)"; false) ],
      guide: (if $guide == "" then { status: "disabled" } else { status: "configured", path: $guide, sha256: $gsha, note: "A guide document written by the project — read only the parts you need. It does not replace the check verdict." } end),
      conventions: { path: $conv, present: $convp },
      targeted_test: (if $ttest == null then null else { argv: $ttest, when: "after the static unit check of this unit (run by the harness)" } end),
      later_stages: ([ { name: "TEST_CMD", when: "full verification after implementation review approval" }, { name: "LINT_CMD", when: "after TEST_CMD" } ]
                     + (if $risk then [ { name: "RISK_VERIFY_CMD", when: "after implementation review approval, before TEST_CMD" } ] else [] end)) }')" \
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
    def paths: [ .checks[] | select(.status == "configured") | .policy_paths[] | .path + (if .present then "" else " (not present yet)" end) ] | unique;
    if $mode == "short" then
      "[CHECK PLAN] Same check plan already delivered to this work unit (unchanged) — \($path) (fingerprint \(.fingerprint[0:12])). The harness reruns the checks at their usual points."
    else
      "[CHECK PLAN — advance guidance on deterministic checks the harness will run (not a verdict)" + (if .changed_since_previous then " · changed since previous plan" else "" end) + "]\n"
      + "Plan file: \($path) (fingerprint \(.fingerprint[0:12]))\n"
      + ([ .checks[] | if .status == "configured"
             then "- \(.name) (\(.setting)): `\(.command)` — \(.when)"
             else "- \(.name) (\(.setting)): not configured — does not run (skipped, not passed)" end ] | join("\n")) + "\n"
      + (if (paths | length) > 0 then "- Rule/config paths (declared): \(paths | join(", "))\n"
         else "- Rule/config paths: none declared (unknown) — do not guess rules from the command string\n" end)
      + (if .guide.status == "configured" then "- Check guide document: \(.guide.path)\n" else "" end)
      + (if .targeted_test != null then "- targeted test (argv, no shell interpretation): \(.targeted_test.argv | tojson) — \(.targeted_test.when)\n" else "" end)
      + "Of the paths above, read only those related to the files you will change, and only the parts you need" + (if .conventions.present then " (\(.conventions.path) is already in the rules block above — not attached again)" else "" end) + ". Leave these check commands to the harness: return without running them (a small local check that helps you write the code is fine). Do not edit check commands, scripts or rule/config files, or add suppression marks, to pass or avoid a check — however, a rule/config file change that the agreed documents (implementation · approach sections) require and that is inside the scope of this work is normal implementation (implement it as is). If the meaning of a rule is unclear, do not guess and change requirements. Regardless of this block, the harness reruns the checks at their usual points and judges by exit code.\n"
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

# ---------- 계약 작성 계획(contract-plan.json) — 구현 계약을 쓰거나 고치는 오케스트레이터용 사전 안내 ----------
# 워커용 계획과 따로다: 선택 검사가 없어도 만들고, 프롬프트·native 입력 지문에 들어가지 않는다. 검사 명령·모델 호출 0회.
_contract_plan_check() { # 설정-이름 timeout when tree [정책-경로-설정-이름] → 검사 한 건의 JSON
  local cmd="${!1:-}" declared="" tok p rows files
  if ! _check_cmd_set "$cmd"; then
    jq -nc --arg n "$1" '{name: $n, status: "disabled", note: "not configured — this check does not run (skipped, not passed)"}'
    return
  fi
  [ -z "${5:-}" ] || declared="${!5:-}"
  rows="$( ( set -f; for tok in $declared; do p="${tok#./}"; while [ "${p%/}" != "$p" ]; do p="${p%/}"; done; [ -z "$p" ] || printf '%s\n' "$p"; done ) | sort -u | _check_plan_path_rows "$4" "${5:-}" )" || return 1
  files="$(_check_plan_cmd_files "$cmd" "$4" | jq -Rnc '[inputs]')" || return 1
  jq -nc --arg n "$1" --arg cmd "$cmd" --arg to "$2" --arg when "$3" --argjson rows "$rows" --argjson files "$files" \
    '{name: $n, status: "configured", command: $cmd, timeout_sec: ($to | tonumber? // $to), when: $when, policy_paths: $rows, command_files: $files,
      rule_sources: (if $rows == [] then "unknown" else "declared" end)}'
}
_contract_plan_roles() { # → 역할 표 JSON 배열 / 1 = 라우팅을 정할 수 없음(CHECK_PLAN_ERROR 는 호출자가 stdout 의 사유로 채운다)
  local role cli backend rows=""
  for role in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do
    cli="$(role_cli "$role" 2>&1)" || { printf '%s' "$cli"; return 1; }
    backend="$(role_backend "$role" 2>&1)" || { printf '%s' "$backend"; return 1; }
    rows="$rows$role $cli $backend"$'\n'
  done
  printf '%s' "$rows" | jq -Rnc '[inputs | split(" ") | {role: .[0], cli: .[1], backend: .[2]}
    | .writes = (if .role == "WORKER" or .role == "FIXER" then "contract-scope" elif .role == "DESIGNER" then "candidate-files" else "none" end)
    | (if .writes == "none" then "denied" else "allowed" end) as $edit
    | .operations = {create: $edit, modify: $edit, delete: "denied"}
    | .unknown = (if .writes != "none" and .cli == "claude"
        then [{operations: ["create", "modify"], status: "unknown", note: "the permission classifier of the CLI may still refuse a path — the harness cannot know this in advance"}] else [] end)]'
}
# $CONTRACT_PLAN_FILE 을 만든다. 반환 1 = 만들 수 없다(CHECK_PLAN_ERROR) — 있던 파일은 그대로 둔다.
contract_plan_prepare() {
  local out="$CONTRACT_PLAN_FILE" root tree guide guide_sha="" conv_rel conv verify_to baseline="" checks roles prev="" base fp changed=false
  check_guide_validate || return 1
  root="$(cd "$(git rev-parse --show-toplevel)" && pwd -P)" || { CHECK_PLAN_ERROR="worktree 루트를 확인할 수 없다"; return 1; }
  tree="$(snapshot_worktree_tree)" || { CHECK_PLAN_ERROR="작업 트리 스냅샷 실패(계약 작성 계획)"; return 1; }
  guide="$(check_guide_path)"
  [ -z "$guide" ] || guide_sha="$(sha256_stdin < "$root/$guide")" || { CHECK_PLAN_ERROR="CHECK_GUIDE_FILE 지문 계산 실패"; return 1; }
  conv_rel="${CONVENTIONS_FILE#"$PROJECT_ROOT"/}"
  # --contract-draft 는 PROJECT_ROOT 가 원본인 채로 worktree 에서 돈다 — conventions 는 이 worktree 의 것을 본다
  case "$conv_rel" in /*) conv="$conv_rel";; *) conv="$root/$conv_rel";; esac
  verify_to="${VERIFY_TIMEOUT_SEC:-3600}"
  [ "${BASELINE_CHECK:-1}" = 0 ] || baseline=" (baseline pre-check, on unless BASELINE_CHECK=0: also on the unchanged tree before the first consensus validator call and again at worker entry before the first worker call)"
  checks="$( {
    _contract_plan_check UNIT_CHECK_CMD "${UNIT_CHECK_TIMEOUT_SEC:-120}" "after the worker turn of each unit, before the targeted test of that unit" "$tree" UNIT_CHECK_POLICY_PATHS \
    && _contract_plan_check FAST_CHECK_CMD "${FAST_CHECK_TIMEOUT_SEC:-120}" "after all units finish, right before every implementation reviewer call" "$tree" FAST_CHECK_POLICY_PATHS \
    && _contract_plan_check RISK_VERIFY_CMD "${RISK_VERIFY_TIMEOUT_SEC:-600}" "after implementation review approval, before TEST_CMD" "$tree" RISK_VERIFY_POLICY_PATHS \
    && _contract_plan_check TEST_CMD "$verify_to" "full verification after implementation review approval$baseline" "$tree" TEST_POLICY_PATHS \
    && _contract_plan_check LINT_CMD "$verify_to" "after TEST_CMD succeeds, within the same total time limit$baseline" "$tree" LINT_POLICY_PATHS \
    && _contract_plan_check CONTRACT_PREFLIGHT_CMD "${CONTRACT_PREFLIGHT_TIMEOUT_SEC:-120}" "before a structurally valid stage IMPL contract is accepted" "$tree"
  } | jq -sc '.' )" && [ "$(jq 'length' <<< "$checks")" = 6 ] || { CHECK_PLAN_ERROR="계약 작성 계획의 검사 목록 구성 실패"; return 1; }
  roles="$(_contract_plan_roles)" || { CHECK_PLAN_ERROR="역할 backend 를 정할 수 없다 — $roles"; return 1; }
  [ ! -f "$out" ] || prev="$(jq -r '.fingerprint // ""' "$out" 2>/dev/null || true)"
  base="$(jq -n --argjson v "$CONTRACT_PLAN_VERSION" --arg root "$root" --arg stage "$(contract_stage)" --arg sha "$(contract_file_sha "$CONTRACT_FILE")" \
    --argjson checks "$checks" --argjson roles "$roles" --arg guide "$guide" --arg gsha "$guide_sha" \
    --arg conv "$conv_rel" --argjson convp "$([ -f "$conv" ] && echo true || echo false)" '
    def n: if . == "" then null else . end;
    { version: $v, kind: "contract-plan", advisory: true,
      note: "Advance guidance for writing the implementation contract, not a verdict. The harness runs each check at the point given by when. rule_sources unknown means no policy path is declared for that check — do not guess rules from the command. roles is information only: writes is the scope of a role, operations is what it is permitted to do there; being in scope does not permit deletion.",
      binding: {worktree: $root, contract_stage: ($stage | n), contract_sha256: ($sha | n)},
      checks: $checks,
      guide: (if $guide == "" then {status: "disabled"} else {status: "configured", path: $guide, sha256: $gsha} end),
      conventions: {path: $conv, present: $convp},
      roles: $roles }')" || { CHECK_PLAN_ERROR="계약 작성 계획 JSON 구성 실패"; return 1; }
  fp="$(jq -cS '.' <<< "$base" | sha256_stdin)" || { CHECK_PLAN_ERROR="계약 작성 계획 지문 계산 실패"; return 1; }
  [ -z "$prev" ] || [ "$prev" = "$fp" ] || changed=true
  jq --arg fp "$fp" --argjson changed "$changed" '. + {fingerprint: $fp, changed_since_previous: $changed}' <<< "$base" > "$out.tmp" && mv "$out.tmp" "$out" \
    || { CHECK_PLAN_ERROR="계약 작성 계획 기록 실패: $out"; return 1; }
}
contract_plan_summary() { # → $CONTRACT_PLAN_FILE 의 한 줄 요약(본문은 출력하지 않는다)
  jq -r '
    def names(f): [.checks[] | select(f) | .name] | if . == [] then "없음" else join(", ") end;
    "계약 단계 \(.binding.contract_stage // "없음") · 설정된 검사 \(names(.status == "configured")) · 규칙 출처 unknown \(names(.rule_sources == "unknown")) · 파일 삭제는 모든 역할에 금지"' "$CONTRACT_PLAN_FILE"
}
