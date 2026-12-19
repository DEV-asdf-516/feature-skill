#!/usr/bin/env bash
# =============================================================
# 스모크 공용 계약 fixture 작성기 — source 전용(실행하지 않는다). 모델 호출 0회.
# 초안 파일(request.txt·contract-draft.toon·.base)과 원장 줄만 쓴다 — 정본(feature-contract.json)은 쓰지 않는다(수용은 러너의 G1 이 한다).
# 출력 초안은 계약 명령(bin/feature-contract) check 를 통과한다. 초안 인코딩은 스테이징된 Rust 런타임(CONTRACT_FIXTURE_BIN)이 한다.
#
#   contract_fixture_design <worktree> <feature-id> [unit-spec…]
#       request.txt 와 stage DESIGN 초안. unit-spec 을 주면 그 수만큼 DES·AC 를 만든다(같은 spec 의 IMPL 초안과 design 절이 같다). 없으면 1개.
#   contract_fixture_impl <worktree> <feature-id> <unit-spec>…
#       unit-spec = <unit-id>:<파일[,파일]>:<test-argv 경로> — unit 마다 DES·AC·IMP·TST·DEC 1개씩, targeted_test argv = ["bash", <경로>].
#       '/' 로 끝나는 파일 항목은 NEW_FILE_ROOT(projection 의 new_file_roots), 나머지는 EXACT_FILE 이다.
#   contract_fixture_decision <worktree> <UD-id> <design|impl> [<link-kind> <link-key>]
#       decisions.jsonl 에 USER_DECISION 1줄을 append 한다(질문·답은 CONTRACT_FIXTURE_QUESTION·CONTRACT_FIXTURE_ANSWER 로 바꿀 수 있다).
#   contract_fixture_accept <worktree> <feature-id> [design-accepted 0|1]
#       러너 없이 루프만 도는 스모크용 — 러너의 수용 함수(contract_draft_accept)로 초안을 정본으로 만든다(스킬은 <worktree>/.claude/skills/feature).
#       DOC_GAP 이 대기 중이면 같은 함수가 gap 기록 때의 스냅샷 대비 제한(gap key 를 가진 DEC 의 추가·수정만)을 적용한다.
#   contract_fixture_next_ud <worktree> → 원장에 아직 없는 다음 UD id
#   contract_fixture_edit <worktree> <jq-식> → 현재 정본에 jq 식을 적용한 초안(+ .base)
#   contract_fixture_gap_dec <worktree> <DEC-id> <IMP-id> <gap-key> → 그 gap key 를 resolved_gap_refs 로 가진 DEC 를 더하거나 바꾼 초안
#   CONTRACT_FIXTURE_SCOPE_EXTENSION='[{"unit":…,"paths":[…]}]' 이면 contract_fixture_decision 이 scope_extension 을 단다.
# 계약 버전: 기본은 2 이고 CONTRACT_FIXTURE_SCHEMA_VERSION=1 이면 버전 1 계약을 낸다(이전 런타임이 남긴 피처용).
#   CONTRACT_FIXTURE_TO_V1 = 버전 2 계약 JSON 을 버전 1 로 줄이는 jq 식(schema_version·operation·change_refs).
#   contract_fixture_write 는 버전 2 계약에서 operation 이 빠진 change 에만 CREATE·MODIFY 를 채운다(DELETE 등 이미 있는 값은 그대로).
#   새 규칙의 거부를 보는 스모크는 이 정규화를 거치지 않고 초안을 직접 쓴다.
#   contract_fixture_accept 는 정본이 없는 버전 1 초안을 '이전 런타임이 이미 수용한 계약'으로 심는다(contract_fixture_seed) — 새 런타임의 수용 함수는 그런 첫 초안을 거부한다.
# 정본이 이미 있으면 초안과 함께 그 sha 를 contract-draft.base 에 쓴다.
# =============================================================
CONTRACT_FIXTURE_BIN="${CONTRACT_FIXTURE_BIN:-${FEATURE_SMOKE_RUNTIME_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/skills/feature/bin}/feature-contract}"
CONTRACT_FIXTURE_TO_V1='.schema_version = 1 | del(.implementation.points[]?.changes[]?.operation) | del(.approach.decisions[]?.change_refs)'
CONTRACT_FIXTURE_REQUEST='Build the widget feature. The widget must answer within one second.'

contract_fixture_json() { # feature-id stage(DESIGN|IMPL) [unit-spec…] → 계약 JSON(stdout)
  local fid="$1" stage="$2" specs
  shift 2
  [ "$#" -gt 0 ] || set -- "01-core:src/widget.sh:tests/widget-test.sh"
  specs="$(printf '%s\n' "$@" | jq -Rc 'split(":") | {unit:.[0], files:(.[1] | split(",")), test:.[2]}' | jq -sc .)" || return 1
  jq -n --arg fid "$fid" --arg stage "$stage" --argjson specs "$specs" --argjson v "${CONTRACT_FIXTURE_SCHEMA_VERSION:-2}" '
    def n($i): ($i + 1 | tostring) as $s | ("00" + $s)[-3:];
    [range(0; $specs | length)] as $ix
    | {schema_version:$v, feature_id:$fid, stage:$stage,
       request:{
         sources:[{id:"SRC-001", kind:"USER_REQUEST", verbatim:"The widget must answer within one second."}],
         requirements:[{id:"REQ-001", kind:"BEHAVIOR", statement:"The widget answers within one second.", source_refs:["SRC-001"]}],
         amendments:[]},
       design:{
         contracts:[$ix[] | {id:"DES-\(n(.))", kind:"BEHAVIOR", requirement_refs:["REQ-001"],
           statement:"Unit \($specs[.].unit) makes the widget answer within one second.", basis_refs:["REQ-001"], evidence:[]}],
         acceptance:[$ix[] | {id:"AC-\(n(.))", design_refs:["DES-\(n(.))"], mode:"AUTOMATED",
           scenario:"Run \($specs[.].test).", observable:"The test exits 0."}]}}
    | if $stage == "IMPL" then
        .implementation = {
          points:[$ix[] | {id:"IMP-\(n(.))", design_refs:["DES-\(n(.))"],
            changes:[$specs[.].files[] | {kind:(if endswith("/") then "NEW_FILE_ROOT" else "EXACT_FILE" end), path:., purpose:"Implement the widget behavior."}],
            symbols:[], responsibility:"Owns the widget behavior of this unit.", behavior:"Answers within one second.", evidence:[]}],
          tests:[$ix[] | {id:"TST-\(n(.))", acceptance_refs:["AC-\(n(.))"], implementation_refs:["IMP-\(n(.))"],
            input_fixture:"Default widget input.", observable_assertion:"The test exits 0."}]}
        | .approach = {decisions:[$ix[] | {id:"DEC-\(n(.))", implementation_refs:["IMP-\(n(.))"], mode:"DELEGATED", category:"LOCAL_EXPRESSION",
            contract:"Local naming inside the unit files.", basis_refs:[], evidence:[]}]}
        | .units = [$ix[] | {id:$specs[.].unit, title:"Unit \($specs[.].unit)", goal:"Implement \($specs[.].unit).",
            implementation_refs:["IMP-\(n(.))"], test_refs:["TST-\(n(.))"],
            targeted_test:{argv:["bash", $specs[.].test], cwd:"WORKTREE_ROOT", env_policy:"PROJECT_ISOLATED"}}]
      else . end'
}

contract_fixture_path_exists() { # worktree path — 변경 연산의 기준 tree 에 있는가: 기록된 워커 기준선이 있으면 그 tree, 없으면 ignore 된 파일을 뺀 작업 트리
  local base="$1/.agent-work/worker-baseline.tree"
  if [ -f "$base" ]; then [ -n "$(git -C "$1" ls-tree "$(cat "$base")" -- ":(literal)$2")" ]; return; fi
  { [ -e "$1/$2" ] || [ -L "$1/$2" ]; } && ! git -C "$1" check-ignore -q -- "$2" 2>/dev/null
}

contract_fixture_operations() { # worktree contract-json-file → 버전 2 계약의 빠진 operation 을 채운 JSON(stdout). 그 밖의 계약은 그대로
  local path existing=""
  while IFS= read -r path; do
    ! contract_fixture_path_exists "$1" "$path" || existing="$existing$path"$'\n'
  done < <(jq -r 'select(.schema_version == 2) | .implementation.points[]?.changes[]? | select(has("operation") | not) | select(.kind == "EXACT_FILE") | .path' "$2")
  jq --arg existing "$existing" '($existing | split("\n")) as $e
    | if .schema_version != 2 or .implementation == null then . else
        .implementation.points[].changes[] |= (if has("operation") then . else
          .operation = (.path as $p | if .kind == "EXACT_FILE" and any($e[]; . == $p) then "MODIFY" else "CREATE" end) end) end' "$2"
}

contract_fixture_write() { # worktree contract-json-file — request.txt(없을 때)·초안·.base 를 쓴다
  local aw="$1/.agent-work" tmp
  mkdir -p "$aw" || return 1
  [ -f "$aw/request.txt" ] || printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$aw/request.txt" || return 1
  tmp="$(mktemp "${TMPDIR:-/tmp}/contract-fixture-XXXXXX")" || return 1
  contract_fixture_operations "$1" "$2" > "$tmp" && "$CONTRACT_FIXTURE_BIN" encode "$tmp" > "$aw/contract-draft.toon" || return 1
  if [ -f "$aw/feature-contract.json" ]; then
    { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } < "$aw/feature-contract.json" | awk '{print $1}' > "$aw/contract-draft.base"
  fi
}

contract_fixture_design() { # worktree feature-id [unit-spec…]
  local wt="$1" fid="$2" tmp
  shift 2
  tmp="$(mktemp "${TMPDIR:-/tmp}/contract-fixture-XXXXXX")" || return 1
  contract_fixture_json "$fid" DESIGN "$@" > "$tmp" && contract_fixture_write "$wt" "$tmp"
}

contract_fixture_impl() { # worktree feature-id unit-spec…
  local wt="$1" fid="$2" tmp
  shift 2
  tmp="$(mktemp "${TMPDIR:-/tmp}/contract-fixture-XXXXXX")" || return 1
  contract_fixture_json "$fid" IMPL "$@" > "$tmp" && contract_fixture_write "$wt" "$tmp"
}

# 스킬 사본이 계약 버전 2 를 아는가 — 이전 판 사본(delivery-compare 의 기준)은 버전 1 초안을 그대로 수용한다
contract_fixture_skill_has_v2() { # skill-dir
  "$1/bin/feature-contract" --runtime-info 2>/dev/null | jq -e '(.contract_schema_versions // []) | index(2) != null' >/dev/null 2>&1
}

# 로더를 source 한 셸에서: 초안을 검사(새 옵션 없는 check)만 하고 정본으로 둔 뒤, 수용 marker 완료(contract_pending_finish)로 과거의 수용이 남겼을 state·보관본을 만든다
contract_fixture_seed() { # feature-id
  local tmp stage
  tmp="$(mktemp "${TMPDIR:-/tmp}/contract-fixture-XXXXXX")" || return 1
  feature_contract decode "$CONTRACT_DRAFT" > "$tmp" || { cat "$tmp" >&2; return 1; }
  stage="$(jq -r .stage "$tmp")" && contract_check_args && contract_baseline_args || return 1
  feature_contract check --stage "$stage" --feature-id "$1" "${CONTRACT_CHECK_ARGS[@]}" "$tmp" >&2 || return 1
  contract_state_update '.pending = {role:"ORCHESTRATOR", base_sha:null, new_sha:$n, input_path:$i, journal_lines_before:.journal.lines, request_txt_sha:$r}' \
    --arg n "$(contract_file_sha "$tmp")" --arg i "$CONTRACT_DRAFT" --arg r "$(contract_file_sha "$CONTRACT_REQUEST_TXT")" \
    && cp "$tmp" "$CONTRACT_FILE" && contract_pending_finish
}

contract_fixture_accept() { # worktree feature-id [design-accepted 0|1 — IMPL 초안을 바로 수용할 때 1]
  ( cd "$1" && source .claude/skills/feature/scripts/lib/bootstrap.sh && {
      if [ ! -f "$CONTRACT_FILE" ] && grep -qx 'schema_version: 1' "$CONTRACT_DRAFT" && contract_fixture_skill_has_v2 "$FEATURE_SKILL_DIR"; then contract_fixture_seed "$2"
      else contract_draft_accept "$2" "${3:-0}"; fi; } ) \
    || { echo "[contract-fixture] 초안 수용 실패: $1 $(cat "$1/.agent-work/contract-draft.rejection.json" 2>/dev/null)" >&2; return 1; }
}

contract_fixture_decision() { # worktree UD-id scope [link-kind link-key]
  mkdir -p "$1/.agent-work" || return 1
  jq -nc --arg id "$2" --arg scope "$3" --arg kind "${4:-}" --arg key "${5:-}" --arg q "${CONTRACT_FIXTURE_QUESTION:-}" --arg a "${CONTRACT_FIXTURE_ANSWER:-}" \
    --argjson ext "${CONTRACT_FIXTURE_SCOPE_EXTENSION:-null}" '
    {type:"USER_DECISION", id:$id, scope:$scope, question:(if $q == "" then "Fixture question \($id)?" else $q end),
     answer:(if $a == "" then "Fixture answer \($id)." else $a end),
     source:{kind:"USER_MESSAGE"}, recorded_at:"2026-01-01T00:00:00+0000"}
    + (if $kind == "" then {} else {link:{kind:$kind, key:$key}} end)
    + (if $ext == null then {} else {scope_extension:$ext} end)' >> "$1/.agent-work/decisions.jsonl"
}

#   contract_fixture_next_ud <worktree>  → 원장에 아직 없는 다음 UD id(UD-001 …)
contract_fixture_next_ud() {
  local n=0
  [ ! -f "$1/.agent-work/decisions.jsonl" ] || n="$(jq -s '[.[] | select(.type == "USER_DECISION")] | length' "$1/.agent-work/decisions.jsonl")"
  printf 'UD-%03d' "$((n + 1))"
}

#   contract_fixture_edit <worktree> <jq-식>  → 현재 정본에 jq 식을 적용한 초안(+ .base)을 쓴다(수용은 러너의 G1 또는 contract_fixture_accept)
contract_fixture_edit() {
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/contract-fixture-XXXXXX")" || return 1
  jq "$2" "$1/.agent-work/feature-contract.json" > "$tmp" && contract_fixture_write "$1" "$tmp"
}

#   contract_fixture_gap_dec <worktree> <DEC-id> <IMP-id> <gap-key>
#       DOC_GAP 해결의 정본 반영(design.md 4.11): 그 gap key 를 resolved_gap_refs 로 가진 DEC 를 더한(같은 id 가 있으면 바꾼) 초안을 쓴다
contract_fixture_gap_dec() {
  contract_fixture_edit "$1" "$(jq -nc --arg d "$2" --arg imp "$3" --arg k "$4" '{id:$d, implementation_refs:[$imp], mode:"DELEGATED", category:"LOCAL_EXPRESSION",
    contract:"Apply the user decision for gap \($k).", basis_refs:[], evidence:[], resolved_gap_refs:[$k]}' | jq -r '"(.approach.decisions | map(.id) | index(\(.id | tojson))) as $i | if $i == null then .approach.decisions += [\(tojson)] else .approach.decisions[$i] = \(tojson) end"')"
}


# Simulate the user's one-shot approval in runner fixtures only. A mismatch
# test must invoke the runner directly instead of this helper.
contract_fixture_approved_run() { # runner path, args...
  local script="$1" i target="" root; shift
  local args=("$@")
  for ((i=0; i<${#args[@]}; i++)); do
    case "${args[i]}" in
      --contract-change-apply|--supersede-doc-gap)
        [ -z "$target" ] || return 1
        target="${args[i+1]:-}";;
    esac
  done
  if [ -n "$target" ]; then
    root="$(pwd -P)" || return 1
    mkdir -p "$root/.claude" && (umask 077; printf '%s\n' "$target" > "$root/.claude/ALLOW_CONTRACT_CHANGE") || return 1
    bash "$script" --runner-approval "$@"
  else
    bash "$script" "$@"
  fi
}
