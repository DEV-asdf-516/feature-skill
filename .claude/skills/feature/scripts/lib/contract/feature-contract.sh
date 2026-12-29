#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/contract/feature-contract.sh — 계약 명령(설치된 Rust 실행 파일 bin/feature-contract)의 bash 래퍼
# scripts/lib/bootstrap.sh 가 source 한다 — 직접 실행하지 않는다. 함수 정의뿐이다(source 할 때 런타임을 검사하지 않는다).
# 실행 파일 경로·검증은 scripts/lib/runtime-artifact.sh(runtime_bin·runtime_artifact_verify)만 안다.
# =============================================================

feature_contract() { # <command> [args…] → bin/feature-contract 의 stdout·stderr·종료 코드(0 성공 / 2 입력 거부 / 1 내부·환경 오류) 그대로. 런타임 검증 실패는 stderr + 1
  runtime_artifact_verify "$FEATURE_SKILL_DIR/bin" || { echo "[FAIL] RUNTIME_ARTIFACT_INVALID: $RUNTIME_ARTIFACT_DETAIL — $(runtime_repair_hint)" >&2; return 1; }
  "$(runtime_bin feature-contract)" "$@"
}

# ---------- 피처 산출물(정본·원장·state·초안) ----------
# 정본 파일 바이트가 곧 canonical 바이트다 — 정본 sha 는 파일의 sha256 이다.
# contract-state.json(러너 checkpoint, 수동 수정 금지): {version, canonical_sha256, request_txt_sha256, request_frozen(null|request 절 객체),
#   journal{lines, prefix_sha256}, pending(null|수용 marker {role, base_sha, new_sha, input_path, dispositions_path?, journal_lines_before, request_txt_sha?}), last_accept, updated_at}
CONTRACT_FILE="$WORK_DIR/feature-contract.json"
CONTRACT_STATE="$WORK_DIR/contract-state.json"
CONTRACT_REQUEST_TXT="$WORK_DIR/request.txt"
DECISIONS_JOURNAL="$WORK_DIR/decisions.jsonl"
CONTRACT_DRAFT="$WORK_DIR/contract-draft.toon"
CONTRACT_DRAFT_BASE="$WORK_DIR/contract-draft.base"
CONTRACT_DRAFT_REJECTION="$WORK_DIR/contract-draft.rejection.json"
CONTRACT_DRAFTS_DIR="$WORK_DIR/contract-drafts"
CONTRACT_GATE_DETAIL=""   # 마지막 게이트 함수의 사람용 사유(진단 앞 20개 등)

contract_file_sha() { # file → sha256 hex(없으면 빈 문자열)
  [ -f "$1" ] || return 0
  sha256_stdin < "$1"
}

contract_state_get() { # jq-filter → 값(-r). state 가 없으면 기본값(전부 null, journal 0줄) 기준
  if [ -f "$CONTRACT_STATE" ]; then jq -r "$1" "$CONTRACT_STATE"; else jq -nr --arg e "$(printf '' | sha256_stdin)" "{journal:{lines:0, prefix_sha256:\$e}} | $1"; fi
}

contract_state_update() { # jq-filter [jq 인자…] — 현재 state(없으면 기본값) 위에 적용하고 updated_at 을 갱신해 tmp+mv 로 쓴다
  local filter="$1" base
  shift
  # 기본값은 state 가 없을 때만 쓴다 — 있는 state 를 읽다 실패하면 ledger 를 기본값으로 덮지 않고 실패한다
  if [ -e "$CONTRACT_STATE" ]; then
    base="$(cat "$CONTRACT_STATE")" || return 1
  else
    base="$(jq -nc --arg e "$(printf '' | sha256_stdin)" '{version:1, canonical_sha256:null, request_txt_sha256:null, request_frozen:null,
         journal:{lines:0, prefix_sha256:$e}, pending:null}')" || return 1
  fi
  printf '%s' "$base" | jq "$@" --arg now "$(date '+%FT%T%z')" "$filter | .updated_at = \$now" > "$CONTRACT_STATE.tmp.$$" \
    && [ "$(jq -s 'length' "$CONTRACT_STATE.tmp.$$" 2>/dev/null)" = 1 ] && mv "$CONTRACT_STATE.tmp.$$" "$CONTRACT_STATE"
}

contract_stage() { # → 정본의 stage(정본이 없으면 빈 문자열)
  [ -f "$CONTRACT_FILE" ] || return 0
  jq -r '.stage' "$CONTRACT_FILE"
}

contract_legacy_detected() { # 0 이면 구 Markdown 피처(.agent-work 바로 아래 다섯 문서 중 하나 + 정본·초안 없음). archive/ 는 보지 않는다
  local f
  [ ! -f "$CONTRACT_FILE" ] && [ ! -f "$CONTRACT_DRAFT" ] || return 1
  for f in request.md design.md implementation.md approach.md decisions.md; do
    [ ! -f "$WORK_DIR/$f" ] || return 0
  done
  return 1
}

contract_journal_lines() { # → 원장 줄 수(없으면 0)
  if [ -f "$DECISIONS_JOURNAL" ]; then awk 'END { print NR }' "$DECISIONS_JOURNAL"; else echo 0; fi
}

contract_pending_finish() { # 수용 marker 의 남은 단계를 멱등으로 끝낸다: disposition append → 초안 보관 → state(정본 sha·ledger, 비어 있으면 marker 의 request.txt sha) 갱신 + marker 삭제
  # → 0 완료 / 1 원장의 기록된 앞부분이 바뀜(CONTRACT_GATE_DETAIL, 아무것도 바꾸지 않음) / 2 환경 오류
  local new_sha input dest disp before_lines disp_lines upto ledger_lines ledger_sha
  new_sha="$(contract_state_get '.pending.new_sha')" && input="$(contract_state_get '.pending.input_path // empty')" \
    && disp="$(contract_state_get '.pending.dispositions_path // empty')" && before_lines="$(contract_state_get '.pending.journal_lines_before')" || return 2
  if [ -n "$disp" ]; then
    ledger_lines="$(contract_state_get '.journal.lines')" && ledger_sha="$(contract_state_get '.journal.prefix_sha256')" || return 2
    if [ "$ledger_lines" -gt 0 ] && [ "$(head -n "$ledger_lines" "$DECISIONS_JOURNAL" 2>/dev/null | sha256_stdin)" != "$ledger_sha" ]; then
      CONTRACT_GATE_DETAIL="중단된 수용의 disposition 을 붙이기 전에 본 원장($DECISIONS_JOURNAL)의 기록된 앞 $ledger_lines 줄이 ledger sha 와 다르다"
      return 1
    fi
    # 줄 수 증가가 아니라 내용으로 반영 여부를 본다 — 원장의 marker 기록 줄 수 바로 뒤에 검증된 disposition 줄이 그대로 있어야 append 된 것이다.
    # 그 사이 오케스트레이터가 USER_DECISION 줄을 붙였으면 disposition 을 그 줄들 앞(marker 기록 줄 수 바로 뒤)에 끼워 넣는다 — 그 줄들은 ledger 밖의 새 줄로 남고 G0 가 따로 검증한다.
    disp_lines="$(awk 'END { print NR }' "$disp")" upto=$((before_lines + disp_lines))
    [ -f "$DECISIONS_JOURNAL" ] || : > "$DECISIONS_JOURNAL" || return 2
    if [ "$(contract_journal_lines)" = "$before_lines" ]; then
      cat "$disp" >> "$DECISIONS_JOURNAL" || return 2
    elif [ "$(contract_journal_lines)" -lt "$upto" ] || [ "$(sed -n "$((before_lines + 1)),${upto}p" "$DECISIONS_JOURNAL")" != "$(cat "$disp")" ]; then
      { head -n "$before_lines" "$DECISIONS_JOURNAL" && cat "$disp" && tail -n +"$((before_lines + 1))" "$DECISIONS_JOURNAL"; } > "$DECISIONS_JOURNAL.tmp.$$" \
        && mv "$DECISIONS_JOURNAL.tmp.$$" "$DECISIONS_JOURNAL" || return 2
    fi
    contract_state_update '.journal = {lines:$l, prefix_sha256:$s}' --argjson l "$upto" --arg s "$(head -n "$upto" "$DECISIONS_JOURNAL" | sha256_stdin)" || return 2
  fi
  if [ -n "$input" ] && [ -f "$input" ]; then
    dest="$CONTRACT_DRAFTS_DIR/accepted-$(date '+%Y%m%d-%H%M%S')-${new_sha:0:12}"
    mkdir -p "$CONTRACT_DRAFTS_DIR" && mv "$input" "$dest.toon" || return 2
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || mv "$CONTRACT_DRAFT_BASE" "$dest.base" || return 2
  fi
  contract_state_update '.canonical_sha256 = $n | .request_txt_sha256 = (.request_txt_sha256 // .pending.request_txt_sha // null)
      | .last_accept = (.pending | {role, stage, round, base_sha, new_sha, checkpoint_sha256}) | .pending = null' \
    --arg n "$new_sha" || return 2
}

# disposition 은 선택적이다. 완료한 수용 marker 를 체크포인트·정본에 묶어 중단된 동일 디자이너 차례만 재사용한다.
contract_designer_acceptance_matches() { # consensus checkpoint → 0 같은 candidate 수용 / 1 근거 없음·불일치
  [ -f "$1" ] && [ -f "$CONTRACT_STATE" ] || return 1
  jq -e --slurpfile cp "$1" --arg cs "$(contract_file_sha "$1")" --arg cur "$(contract_file_sha "$CONTRACT_FILE")" '
    . as $state | .last_accept as $a | $cp[0] as $c
    | $state.pending == null and $state.canonical_sha256 == $cur
      and $c.next_step == "DESIGNER_PENDING" and ($c.candidate_base | type == "string")
      and $a.role == "DESIGNER" and $a.stage == $c.target and $a.round == $c.round
      and $a.base_sha == $c.candidate_base and $a.new_sha == $cur and $a.checkpoint_sha256 == $cs' "$CONTRACT_STATE" >/dev/null 2>&1
}

contract_pending_recover() { # 0 marker 없음·복구됨 / 1 정본이 base·new 어느 쪽도 아니다(CONTRACT_TAMPERED) / 2 환경 오류 / 3 원장 앞부분이 바뀜(DECISION_JOURNAL_TAMPERED)
  local pending cur base new rc
  pending="$(contract_state_get '.pending // empty | tojson')" || return 2
  [ -n "$pending" ] || return 0
  cur="$(contract_file_sha "$CONTRACT_FILE")"
  base="$(jq -r '.base_sha // ""' <<< "$pending")"; new="$(jq -r '.new_sha' <<< "$pending")"
  if [ "$cur" = "$new" ]; then
    rc=0; contract_pending_finish || rc=$?
    case "$rc" in 0) ;; 1) return 3;; *) return 2;; esac
  elif [ "$cur" = "$base" ]; then
    contract_state_update '.pending = null' || return 2
  else
    CONTRACT_GATE_DETAIL="중단된 수용($(jq -r '.role' <<< "$pending"))의 marker 가 있는데 정본 sha(${cur:-없음})가 base(${base:-없음})·new($new) 어느 쪽도 아니다"
    return 1
  fi
}

contract_journal_sync() { # 0 유효(ledger 갱신) / 1 prefix 위반(DECISION_JOURNAL_TAMPERED) / 2 새 줄 오류(DECISION_JOURNAL_INVALID) / 3 환경 오류
  local lines sha out rc now_lines now_sha
  lines="$(contract_state_get '.journal.lines')" && sha="$(contract_state_get '.journal.prefix_sha256')" || return 3
  if [ ! -f "$DECISIONS_JOURNAL" ]; then
    [ "$lines" != 0 ] || return 0
    CONTRACT_GATE_DETAIL="$DECISIONS_JOURNAL 이 없다 — 기록된 ledger 는 $lines 줄"
    return 1
  fi
  out="$(feature_contract journal --view all --ledger-lines "$lines" --ledger-sha "$sha" "$DECISIONS_JOURNAL")"; rc=$?
  case "$rc" in
    0) ;;
    2) CONTRACT_GATE_DETAIL="$(printf '%s\n' "$out" | awk 'NR <= 20' | paste -sd' ' -)"
       if printf '%s\n' "$out" | grep -q '"rule":"JOURNAL_PREFIX_CHANGED"'; then return 1; fi
       return 2;;
    *) return 3;;
  esac
  now_lines="$(awk 'END { print NR }' "$DECISIONS_JOURNAL")"; now_sha="$(sha256_stdin < "$DECISIONS_JOURNAL")"
  [ "$now_lines" != "$lines" ] || [ "$now_sha" != "$sha" ] || return 0
  contract_state_update '.journal = {lines:$l, prefix_sha256:$s}' --argjson l "$now_lines" --arg s "$now_sha" || return 3
}

contract_check_args() { # 결과: CONTRACT_CHECK_ARGS(배열) — 있는 원장·request.txt 만 넘긴다(없으면 검사기가 빈 것으로 본다)
  CONTRACT_CHECK_ARGS=(--worktree .)
  [ ! -f "$DECISIONS_JOURNAL" ] || CONTRACT_CHECK_ARGS+=(--journal "$DECISIONS_JOURNAL")
  [ ! -f "$CONTRACT_REQUEST_TXT" ] || CONTRACT_CHECK_ARGS+=(--request-txt "$CONTRACT_REQUEST_TXT")
}

# 워커 진입 뒤(worker-baseline.tree 가 있으면) 계약의 근거·argv 경로는 그 기준선 tree 로 읽는다 — 워커가 인용 대상 파일을 줄이거나 비워도 설계 근거는
# 워커 진입 전 코드에 대한 사실이다. 모든 검사 진입점(러너 게이트·합의 루프 게이트·워커 진입 G2·오케스트레이터 초안 수용·디자이너 candidate 수용)이 이 함수 하나로 같은 규칙을 쓴다.
# 기준선 파일이 있는데 tree 객체가 없으면(손상·다른 저장소) 검사를 하지 않고 환경 오류로 멈춘다 — 작업 트리로 대신 읽지 않는다.
contract_baseline_args() { # [baseline-tree — 호출자가 이미 읽은 값] → CONTRACT_CHECK_ARGS 에 --baseline-tree 추가. 0 / 1 기준선 손상(stderr)
  local base="${1:-}"
  if [ -z "$base" ]; then base="$(read_worker_baseline_tree)" || return 1; fi
  [ -z "$base" ] || CONTRACT_CHECK_ARGS+=(--baseline-tree "$base")
}

# 버전 2 IMPL 계약의 변경 연산(CREATE·MODIFY)을 대조할 기준 tree: 기록된 워커 기준선, 없으면 그 기준선을 기록할 때와 같은 함수의 작업 트리 스냅샷 —
# 수용 때와 워커 진입 때의 판정이 같고 ignore 된 파일은 없는 것으로 본다. 버전 1 문서에는 아무 옵션도 더하지 않는다.
contract_structure_args() { # DESIGN|IMPL contract.json [baseline-tree — 호출자가 이미 읽은 값] → CONTRACT_CHECK_ARGS 에 --operations-tree 추가. 0 / 1 기준선 손상·스냅샷 실패(stderr)
  local tree
  [ "$1" = IMPL ] && [ "$(jq -r '.schema_version' "$2" 2>/dev/null)" = 2 ] || return 0
  tree="$(contract_operations_tree "${3:-}")" || return 1
  CONTRACT_CHECK_ARGS+=(--operations-tree "$tree")
}
contract_operations_tree() { # [baseline-tree — 호출자가 이미 읽은 값] → 위의 기준 tree id(계약 preflight 도 같은 값을 받는다). 0 / 1 기준선 손상·스냅샷 실패(stderr)
  local tree="${1:-}"
  if [ -z "$tree" ]; then tree="$(read_worker_baseline_tree)" || return 1; fi
  if [ -z "$tree" ]; then tree="$(snapshot_worktree_tree)" || { echo "[FAIL] 변경 연산의 기준 tree 스냅샷 실패" >&2; return 1; }; fi
  printf '%s' "$tree"
}

# 초안·candidate 수용의 검사 인자: 근거 경로와 변경 연산을 같은 tree 하나로 본다 — 기록된 워커 기준선, 없으면 워커 진입이 기록할 스냅샷(수용마다 한 번).
# 그래서 ignore 된 근거 파일이 워커 진입이 아니라 여기서 걸린다. request 출처 경로는 종전대로 작업 트리에서 읽는다.
contract_accept_args() { # DESIGN|IMPL candidate.json → CONTRACT_CHECK_ARGS. 0 / 1 기준선 손상·스냅샷 실패(stderr)
  local tree
  contract_check_args
  tree="$(contract_operations_tree)" || return 1
  contract_baseline_args "$tree" && contract_structure_args "$1" "$2" "$tree"
}

# 수용에서만 하는 보고 둘 — 이미 수용된 계약의 단계 게이트는 하지 않는다. 0 / 1 실행 실패
#   ignore 된 근거: 검사기의 EVIDENCE_MISSING_FILE 문구를 원인·결과·대안으로 바꾼다(파일은 있는데 git 이 무시할 때만)
#   출처 변경: 요구 출처 파일의 바이트는 합의 지문에 들어가므로, 이 피처가 그 파일을 고치면 합의가 무효가 된다 → CHANGE_REQUEST_SOURCE
contract_accept_reports() { # candidate.json diagnostics-file 임시-디렉터리
  local path ignored=""
  jq -r --slurpfile c "$1" 'select(.rule == "EVIDENCE_MISSING_FILE" and (.pointer | contains("/evidence/")))
    | .pointer | split("/")[1:] | map(tonumber? // .) as $p | $c[0] | getpath($p)' "$2" > "$3/missing-evidence" || return 1
  while IFS= read -r path; do
    [ ! -f "$path" ] || ! git check-ignore -q -- "./$path" 2>/dev/null || ignored="$ignored$path"$'\n'
  done < "$3/missing-evidence"
  jq -c --slurpfile c "$1" --arg ignored "$ignored" '($ignored | split("\n") | map(select(. != ""))) as $ignored
    | if .rule == "EVIDENCE_MISSING_FILE" and (.pointer | contains("/evidence/")) then
        (.pointer | split("/")[1:] | map(tonumber? // .)) as $p | ($c[0] | getpath($p)) as $path
        | if any($ignored[]; . == $path) then .message = "\($path) is ignored by git, so it is not in the baseline tree and worker entry would refuse this contract; do not cite it as evidence, write the fact in the reason or statement text instead" else . end
      else . end' "$2" > "$3/diags.reported" || return 1
  jq -c '[.request.sources[]? | objects | select(.path | type == "string")] as $sources
    | .implementation.points? | arrays | to_entries[] | .key as $i | .value | objects | .id as $id
    | .changes? | arrays | to_entries[] | .key as $j | .value | objects | .path as $path
    | $sources[] | select(.path == $path)
    | {rule:"CHANGE_REQUEST_SOURCE", pointer:"/implementation/points/\($i)/changes/\($j)/path",
       message:"\($path) is also request source \(.id); editing it would invalidate the design and implementation agreements. Keep the requirement in a separate document this feature does not change, or make this edit after finalize",
       id:$id, path:$path}' "$1" >> "$3/diags.reported" || return 1
  cat "$3/diags.reported" > "$2"
}

# 수용 직전의 프로젝트 계약 preflight(scripts/contract-preflight.sh — fast-check.sh 를 source 한 실행에만 있다). 미설정이면 그 파일 없이도 생략이고,
# 설정돼 있는데 게이트가 없으면 생략이 아니라 환경 오류다.
contract_preflight_step() { # DESIGN|IMPL candidate.json diagnostics-file → contract_preflight_gate 의 종료 코드(0 / 1 위반 / 2 환경 / 3 실행 오류)
  if declare -F contract_preflight_gate >/dev/null; then contract_preflight_gate "$@"; return; fi
  local cmd="${CONTRACT_PREFLIGHT_CMD:-}"
  [ -n "${cmd//[[:space:]]/}" ] || return 0
  echo "[FAIL] CONTRACT_PREFLIGHT_CMD 가 설정돼 있는데 이 실행에 preflight 게이트(scripts/fast-check.sh → contract-preflight.sh)가 없다 — 검사 없이 수용하지 않는다" >&2
  return 2
}

contract_stage_gate() { # DESIGN|IMPL feature-id [baseline-tree — 워커 진입 G2: 근거·argv 경로를 기준선 tree 로 본다(request 출처 경로는 작업 트리)] → 0 통과 / 1 차단 진단(CONTRACT_GATE_DETAIL) / 2 환경 오류
  local out rc
  contract_check_args
  contract_baseline_args "${3:-}" || return 2
  contract_structure_args "$1" "$CONTRACT_FILE" "${3:-}" || return 2
  out="$(feature_contract check --stage "$1" --feature-id "$2" "${CONTRACT_CHECK_ARGS[@]}" "$CONTRACT_FILE")"; rc=$?
  case "$rc" in
    0) return 0;;
    2) CONTRACT_GATE_DETAIL="$(printf '%s\n' "$out" | jq -c 'select(.stale != true)' | awk 'NR <= 20' | paste -sd' ' -)"; return 1;;
    *) return 2;;
  esac
}

# 오케스트레이터 초안 수용(design 4.6): decode·스키마·canonical → base 확인 → 검사·소유권 → preflight → marker → 정본 mv → 초안 보관 → marker 삭제.
# 거부되면 정본·state·원장을 바꾸지 않고 contract-draft.rejection.json 만 남긴다(초안은 그대로).
contract_draft_accept() { # feature-id design-accepted(0|1) → 0 수용 / 1 거부(CONTRACT_GATE_DETAIL) / 2 환경 오류 / 3 preflight 실행 오류(CONTRACT_GATE_DETAIL — 아무것도 수용·거부하지 않음)
  local fid="$1" accepted="$2" tmp rc
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-contract-accept-XXXXXX")" || return 2
  contract_draft_accept_in "$fid" "$accepted" "$tmp"; rc=$?
  rm -rf "$tmp"
  return "$rc"
}

contract_draft_accept_in() { # feature-id design-accepted 임시-디렉터리 — contract_draft_accept 의 본문(임시 디렉터리 정리는 호출자)
  local fid="$1" accepted="$2" tmp="$3" rc cur req base stage target new frozen=() gap=() before=- blocking
  cur="$(contract_file_sha "$CONTRACT_FILE")" req="$(contract_file_sha "$CONTRACT_REQUEST_TXT")"
  base=""; [ ! -f "$CONTRACT_DRAFT_BASE" ] || base="$(tr -d '[:space:]' < "$CONTRACT_DRAFT_BASE")"
  : > "$tmp/diags"
  [ "$base" = "$cur" ] || jq -nc --arg b "${base:-none}" --arg c "${cur:-none}" \
    '{rule:"OWNERSHIP_BASE_STALE", pointer:"", message:"draft base \($b) differs from the current contract sha \($c)"}' >> "$tmp/diags"
  [ -n "$cur" ] || [ -s "$CONTRACT_REQUEST_TXT" ] \
    || jq -nc '{rule:"CONTRACT_REQUEST_TXT_MISSING", pointer:"", message:"the first draft needs a non-empty .agent-work/request.txt"}' >> "$tmp/diags"
  feature_contract decode "$CONTRACT_DRAFT" > "$tmp/candidate.json"; rc=$?
  case "$rc" in
    0)
      stage="$(jq -r '.stage' "$tmp/candidate.json")" || return 2
      case "$stage" in IMPL) target=impl;; *) stage=DESIGN; target=design;; esac
      contract_accept_args "$stage" "$tmp/candidate.json" || return 2
      [ -z "$cur" ] || { before="$CONTRACT_FILE"; CONTRACT_CHECK_ARGS+=(--stale-base "$CONTRACT_FILE"); }
      CONTRACT_CHECK_ARGS+=(--before "$before")
      feature_contract check --stage "$stage" --feature-id "$fid" "${CONTRACT_CHECK_ARGS[@]}" "$tmp/candidate.json" >> "$tmp/diags"; rc=$?
      case "$rc" in 0|2) ;; *) return 2;; esac
      contract_accept_reports "$tmp/candidate.json" "$tmp/diags" "$tmp" || return 2
      if [ "$(contract_state_get '.request_frozen != null')" = true ]; then
        contract_state_get '.request_frozen | tojson' > "$tmp/request-frozen.json" || return 2
        frozen=(--request-frozen "$tmp/request-frozen.json")
      fi
      # DOC_GAP 대기·해결 중(design 4.6-c·4.11): gap 기록 때의 정본 스냅샷 대비 approach DEC 의 추가·수정(현재 gap key 결속)만 받는다
      if doc_gap_pending; then gap=(--doc-gap-base "$(doc_gap_field '.contract_base')" --gap-keys "$(doc_gap_user_keys)"); fi
      feature_contract ownership --role ORCHESTRATOR --target "$target" ${frozen[@]+"${frozen[@]}"} ${gap[@]+"${gap[@]}"} --design-accepted "$accepted" "$before" "$tmp/candidate.json" >> "$tmp/diags"; rc=$?
      case "$rc" in 0|2) ;; *) return 2;; esac;;
    2) cat "$tmp/candidate.json" >> "$tmp/diags";;
    *) return 2;;
  esac
  blocking="$(jq -c 'select(.stale != true)' "$tmp/diags")" || return 2
  if [ -z "$blocking" ]; then
    rc=0; contract_preflight_step "$stage" "$tmp/candidate.json" "$tmp/diags" || rc=$?
    case "$rc" in
      0) ;;
      1) blocking="$(jq -c 'select(.stale != true)' "$tmp/diags")" || return 2;;
      3) return 3;;
      *) return 2;;
    esac
  fi
  if [ -n "$blocking" ]; then
    jq -s --arg at "$(date '+%FT%T%z')" --arg draft "$CONTRACT_DRAFT" '{version:1, rejected_at:$at, draft:$draft, diagnostics:.}' "$tmp/diags" \
      > "$CONTRACT_DRAFT_REJECTION.tmp.$$" && mv "$CONTRACT_DRAFT_REJECTION.tmp.$$" "$CONTRACT_DRAFT_REJECTION" || return 2
    CONTRACT_GATE_DETAIL="$(printf '%s\n' "$blocking" | awk 'NR <= 20' | paste -sd' ' -)"
    return 1
  fi
  # --apply-decision stages the ledger with the draft. Validate that pair before publishing either input.
  [ "${4:-}" != validate ] || return 0
  new="$(sha256_stdin < "$tmp/candidate.json")"
  contract_state_update '.pending = {role:"ORCHESTRATOR", base_sha:(if $b == "" then null else $b end), new_sha:$n, input_path:$i, journal_lines_before:.journal.lines,
      request_txt_sha:(if $r == "" then null else $r end)}' \
    --arg b "$cur" --arg n "$new" --arg i "$CONTRACT_DRAFT" --arg r "$req" \
    && cp "$tmp/candidate.json" "$CONTRACT_FILE.tmp.$$" && mv "$CONTRACT_FILE.tmp.$$" "$CONTRACT_FILE" \
    && contract_pending_finish || return 2
  CONTRACT_GATE_DETAIL="$(jq -c 'select(.stale == true)' "$tmp/diags" | awk 'NR <= 20' | paste -sd' ' -)"
}

# ---------- 합의 루프(design 4.8·4.10) ----------
contract_guard_snapshot() { # → "<정본 sha>|<원장 sha>" — 역할 호출 전후 비교(G3). 역할은 둘 다 바꿀 수 없다
  printf '%s|%s' "$(contract_file_sha "$CONTRACT_FILE")" "$(contract_file_sha "$DECISIONS_JOURNAL")"
}

contract_fingerprint_stream() { # kind(fingerprint-input 의 --kind) → NUL 스트림 + 버전 묶음. conventions 스트림은 호출자가 붙인다
  if [ -f "$CONTRACT_FILE" ]; then
    contract_check_args
    feature_contract fingerprint-input --kind "$1" "${CONTRACT_CHECK_ARGS[@]}" "$CONTRACT_FILE" || return 1
  else
    printf 'feature-contract-v1:absent\0'
  fi
  printf 'feature-contract-v1:versions\0'
  feature_contract version | jq -c 'del(.toon)' | tr -d '\n' || return 1
  printf '\0'
}

contract_validator_payload() { # design|impl out-file — [FEATURE CONTRACT]·[REQUEST SOURCES]·[USER DECISIONS] 세 블록(표지로 구분)
  contract_check_args
  feature_contract payload --role "validator-$1" "${CONTRACT_CHECK_ARGS[@]}" "$CONTRACT_FILE" > "$2"
}

contract_payload_block() { # payload-file FEATURE_CONTRACT|REQUEST_SOURCES|USER_DECISIONS → 그 블록 본문
  awk -v m="<<<$2>>>" '/^<<<[A-Z_]+>>>$/ { on = ($0 == m); next } on' "$1"
}

contract_request_freeze() { # design 이 처음 accepted 될 때 request 절을 동결한다 — 이미 있으면 바꾸지 않는다
  [ "$(contract_state_get '.request_frozen == null')" = true ] || return 0
  contract_state_update '.request_frozen = $r' --argjson r "$(jq -c '.request' "$CONTRACT_FILE")"
}

# 디자이너 candidate 수용(design 4.6·4.8): decode → 기록한 base 확인 → 검사(downstream stale)·소유권(DESIGNER, 단계별) → disposition 검증 → preflight →
# marker → 정본 mv → disposition append·ledger → marker 삭제. 거부되면 정본·원장·state 를 바꾸지 않고 진단 파일만 쓴다.
contract_candidate_accept() { # target feature-id candidate.toon base-sha dispositions.jsonl round issue-ids(JSON 배열) rejection-file → 0 수용 / 1 거부(CONTRACT_GATE_DETAIL) / 2 환경 오류 / 3 preflight 실행 오류(CONTRACT_GATE_DETAIL — 아무것도 수용·거부하지 않음)
  local tmp rc
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-contract-candidate-XXXXXX")" || return 2
  contract_candidate_accept_in "$@" "$tmp"; rc=$?
  rm -rf "$tmp"
  return "$rc"
}

contract_candidate_accept_in() { # contract_candidate_accept 의 인자 + 임시 디렉터리
  local target="$1" fid="$2" cand="$3" base="$4" disp="$5" round="$6" ids="$7" rejection="$8" tmp="$9" cur rc stage records new blocking
  cur="$(contract_file_sha "$CONTRACT_FILE")"
  : > "$tmp/diags"; : > "$tmp/records.jsonl"
  [ "$base" = "$cur" ] || jq -nc --arg b "$base" --arg c "$cur" \
    '{rule:"OWNERSHIP_BASE_STALE", pointer:"", message:"candidate base \($b) differs from the current contract sha \($c)"}' >> "$tmp/diags"
  feature_contract decode "$cand" > "$tmp/candidate.json"; rc=$?
  case "$rc" in
    0)
      stage="$(jq -r '.stage' "$tmp/candidate.json")" || return 2
      case "$stage" in IMPL) ;; *) stage=DESIGN;; esac
      contract_accept_args "$stage" "$tmp/candidate.json" || return 2
      CONTRACT_CHECK_ARGS+=(--stale-base "$CONTRACT_FILE" --before "$CONTRACT_FILE")
      feature_contract check --stage "$stage" --feature-id "$fid" "${CONTRACT_CHECK_ARGS[@]}" "$tmp/candidate.json" >> "$tmp/diags"; rc=$?
      case "$rc" in 0|2) ;; *) return 2;; esac
      contract_accept_reports "$tmp/candidate.json" "$tmp/diags" "$tmp" || return 2
      feature_contract ownership --role DESIGNER --target "$target" "$CONTRACT_FILE" "$tmp/candidate.json" >> "$tmp/diags"; rc=$?
      case "$rc" in 0|2) ;; *) return 2;; esac;;
    2) cat "$tmp/candidate.json" >> "$tmp/diags";;
    *) return 2;;
  esac
  if [ -f "$disp" ]; then contract_dispositions_records DESIGNER "$target" "$round" "$ids" "$disp" "$tmp/records.jsonl" "$tmp/diags" "$tmp" "" || return 2; fi
  blocking="$(jq -c 'select(.stale != true)' "$tmp/diags")" || return 2
  if [ -z "$blocking" ]; then
    rc=0; contract_preflight_step "$stage" "$tmp/candidate.json" "$tmp/diags" || rc=$?
    case "$rc" in
      0) ;;
      1) blocking="$(jq -c 'select(.stale != true)' "$tmp/diags")" || return 2;;
      3) return 3;;
      *) return 2;;
    esac
  fi
  if [ -n "$blocking" ]; then
    jq -s --arg at "$(date '+%FT%T%z')" --arg c "$cand" --arg d "$disp" --arg b "$base" --arg cs "$(contract_file_sha "$cand")" \
      '{version:1, rejected_at:$at, candidate:$c, candidate_sha256:$cs, base_sha256:$b, dispositions:$d, diagnostics:.}' "$tmp/diags" \
      > "$rejection.tmp.$$" && mv "$rejection.tmp.$$" "$rejection" || return 2
    CONTRACT_GATE_DETAIL="$(printf '%s\n' "$blocking" | awk 'NR <= 20' | paste -sd' ' -)"
    return 1
  fi
  records=""
  if [ -s "$tmp/records.jsonl" ]; then
    records="${disp%.jsonl}.accepted.jsonl"
    cp "$tmp/records.jsonl" "$records.tmp.$$" && mv "$records.tmp.$$" "$records" || return 2
  fi
  new="$(sha256_stdin < "$tmp/candidate.json")"
  contract_state_update '.pending = {role:"DESIGNER", stage:$s, round:$r, base_sha:$b, new_sha:$n, checkpoint_sha256:$cp, input_path:null, dispositions_path:(if $d == "" then null else $d end), journal_lines_before:$l}' \
    --arg b "$cur" --arg n "$new" --arg d "$records" --argjson l "$(contract_journal_lines)" \
    --arg s "$target" --argjson r "$round" --arg cp "$(contract_file_sha "$WORK_DIR/consensus-$target.json")" \
    && cp "$tmp/candidate.json" "$CONTRACT_FILE.tmp.$$" && mv "$CONTRACT_FILE.tmp.$$" "$CONTRACT_FILE" \
    && contract_pending_finish || return 2
  CONTRACT_GATE_DETAIL=""
}

# disposition 파일 검증(design 4.7) — 디자이너·수정자 공용. 줄마다 {issue_id, disposition, reason}: 이번 라운드 issue id 하나, id 당 최대 하나, 역할의 enum, reason 비어 있지 않음.
# 통과한 줄은 원장 레코드(DISPOSITION — role·stage·round·attempt 는 러너가 붙인다)로 out-records 에, 위반은 진단으로 diags 에 덧붙인다. 0 = 검사 끝(진단 유무와 무관) / 2 = 환경 오류.
contract_dispositions_records() { # role stage round issue-ids(JSON) dispositions-file out-records diags tmp-dir attempt
  local role="$1" stage="$2" round="$3" ids="$4" disp="$5" records="$6" diags="$7" tmp="$8" attempt="$9" n=0 line rc enum='["ACCEPT","REJECT"]'
  [ "$role" != FIXER ] || enum='["ACCEPT","REJECT","DEFER"]'
  : > "$records" || return 2
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    printf '%s' "$line" > "$tmp/line.json"
    if ! feature_contract canon "$tmp/line.json" > "$tmp/line.canon" 2>/dev/null \
       || ! jq -e --argjson ids "$ids" --argjson enum "$enum" --slurpfile seen <(jq -c '.issue_id' "$records") '
            type == "object" and (keys == ["disposition","issue_id","reason"]) and (.issue_id | type == "string")
            and (.issue_id as $i | ($ids | any(. == $i)) and ($seen | any(. == $i) | not))
            and (.disposition as $d | $enum | any(. == $d)) and (.reason | type == "string" and test("\\S"))' "$tmp/line.canon" >/dev/null 2>&1; then
      jq -nc --arg p "/$((n - 1))" --argjson enum "$enum" '{rule:"DISPOSITION_INVALID", pointer:$p, message:"each line must be {issue_id, disposition, reason}: one current-round issue id at most once, \($enum | join(" or ")), non-empty reason"}' >> "$diags"
      continue
    fi
    jq -c --arg role "$role" --arg t "$stage" --argjson r "$round" --arg a "$attempt" --arg now "$(date '+%FT%T%z')" \
      '{type:"DISPOSITION", role:$role, stage:$t} + (if $a == "" then {} else {attempt:$a} end) + {round:$r, issue_id, disposition, reason, recorded_at:$now}' "$tmp/line.canon" >> "$records" || return 2
  done < "$disp"
  [ -s "$records" ] || return 0
  feature_contract journal --view all "$records" > /dev/null 2>&1; rc=$?
  case "$rc" in 0) ;; 2) feature_contract journal --view all "$records" >> "$diags";; *) return 2;; esac
}

# 러너가 검증한 레코드 파일을 원장 끝에 붙이고 ledger 를 갱신한다(수정자 disposition — 디자이너는 수용 marker 경로로 같은 일을 한다)
contract_journal_append() { # records.jsonl
  [ -s "$1" ] || return 0
  cat "$1" >> "$DECISIONS_JOURNAL" || return 1
  contract_state_update '.journal = {lines:$l, prefix_sha256:$s}' --argjson l "$(contract_journal_lines)" --arg s "$(contract_file_sha "$DECISIONS_JOURNAL")"
}

# ---------- DOC_GAP·리뷰(design 4.11·4.12) — 전체 계약 payload·gap key·동기화·리뷰어 ref ----------
contract_feature_payload() { # reviewer|fixer|worker-feature → [FEATURE CONTRACT] 본문 TOON(전체 IMPL 계약 + scope=design·impl 결정)
  local args=(--role "$1")
  [ ! -f "$DECISIONS_JOURNAL" ] || args+=(--journal "$DECISIONS_JOURNAL")
  feature_contract payload "${args[@]}" "$CONTRACT_FILE"
}

contract_gap_keys_taken() { # → 점유된 gap key JSON 배열(원장 WORKER_GAP/REVIEW_ISSUE 링크 key + 정본 resolved_gap_refs)
  local args=()
  [ ! -f "$DECISIONS_JOURNAL" ] || args+=(--journal "$DECISIONS_JOURNAL")
  feature_contract gap-keys-taken ${args[@]+"${args[@]}"} "$CONTRACT_FILE"
}

contract_gap_sync() { # base-contract.json gap-keys(쉼표) → {synced, violations[]}
  local args=(--base "$1" --gap-keys "$2")
  [ ! -f "$DECISIONS_JOURNAL" ] || args+=(--journal "$DECISIONS_JOURNAL")
  feature_contract gap-sync "${args[@]}" "$CONTRACT_FILE"
}

contract_review_refs() { # impl-review.json → 0 통과 / 2 REFS_UNRESOLVED 진단(stdout) / 1 환경 오류
  contract_check_args
  feature_contract refs --stage review "${CONTRACT_CHECK_ARGS[@]}" "$CONTRACT_FILE" "$1"
}

# ---------- unit 실행(design 4.9·4.10·4.12) — projection·closure·worker payload·evidence ----------
contract_project() { # out-dir [scope-extensions.json] → feature-contract project 의 종료 코드(0 / 2 거부 — 진단은 stdout / 1 환경)
  feature_contract project --out "$1" ${2:+--scope-extensions "$2"} "$CONTRACT_FILE"
}

contract_closure() { # unit-id out-dir → out-dir/{local.json,global.json}. conventions 계약 내용(없으면 '(absent)')은 stdin 으로 넘긴다
  local args=(--unit "$1" --conventions - --out "$2")
  [ ! -f "$DECISIONS_JOURNAL" ] || args+=(--journal "$DECISIONS_JOURNAL")
  { conventions_contract_content || printf '(absent)'; } | feature_contract closure "${args[@]}" "$CONTRACT_FILE"
}

contract_decision_spread() { # [contract.json — 기본 정본] → DEC 별 직접 연결 unit·전이 unit(참조 경로)·다른 unit 의 IMP 를 담은 JSON 한 줄 / 2 형식 거부(진단은 stdout) / 1 환경
  feature_contract decision-spread "${1:-$CONTRACT_FILE}"
}

contract_unit_payload() { # unit-id → [UNIT CONTRACT] 본문 TOON(unit 레코드 + closure + 결속 결정 + 미결속 전역 결정)
  local args=(--role worker-unit --unit "$1")
  [ ! -f "$DECISIONS_JOURNAL" ] || args+=(--journal "$DECISIONS_JOURNAL")
  feature_contract payload "${args[@]}" "$CONTRACT_FILE"
}

contract_evidence() { # [unit-id] → [REFERENCE CODE] 인용 후보 JSON 배열 [{path, start_line, end_line, label}] — unit 이면 closure DEC, 없으면 모든 DEC
  if [ -n "${1:-}" ]; then feature_contract evidence --unit "$1" "$CONTRACT_FILE"; else feature_contract evidence --all "$CONTRACT_FILE"; fi
}
