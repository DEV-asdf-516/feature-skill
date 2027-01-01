#!/usr/bin/env bash
# Product/manual acceptance is independent of code approval and reviewer-risk override.
# Records attest provenance and exact inputs, not the truth of an observation or aesthetic approval.

product_acceptance_context() { # feature worktree -> pending/default summary (read-only)
  local wt="$1" c="$1/$WORK_DIR/feature-contract.json" contract hash recorded
  recorded=""
  if [ -f "$wt/$WORK_DIR/contract-state.json" ]; then
    recorded="$(jq -er '.canonical_sha256 // "" | select(type=="string")' "$wt/$WORK_DIR/contract-state.json")" || return 1
  fi
  if [ ! -f "$c" ]; then
    [ -z "$recorded" ] || { echo "[PRODUCT_ACCEPTANCE_INVALID] 기록된 계약 정본이 없다" >&2; return 1; }
    printf '%s\n' '{"status":"LEGACY_UNVERIFIED","accepted":false,"manual_acceptance_refs":[],"note":"계약 없는 구버전 산출물: 제품 인수 여부를 추정하지 않음"}'
    return 0
  fi
  hash="$(contract_file_sha "$c")" && contract="$(feature_contract canon "$c")" || return 1
  [ -n "$hash" ] && [ "$hash" = "$(contract_file_sha "$c")" ] || return 1
  [ -z "$recorded" ] || [ "$recorded" = "$hash" ] || {
    echo "[PRODUCT_ACCEPTANCE_INVALID] 계약 정본이 수용 기록과 다름 — 변경 계약을 먼저 수용·검증해야 한다" >&2; return 1; }
  jq -ce --arg sha "$hash" '
    if (.feature_id|type=="string" and length>0) and (.design.acceptance|type=="array")
      and all(.design.acceptance[]; (.id|type=="string" and test("^AC-[0-9]{3,}$")) and (.mode|IN("MANUAL","AUTOMATED")))
      and ([.design.acceptance[].id]|length)==([.design.acceptance[].id]|unique|length)
    then [.design.acceptance[] | select(.mode=="MANUAL") | .id] | sort as $ids
      | {status:(if $ids==[] then "NOT_REQUIRED" else "PENDING" end),accepted:false,manual_acceptance_refs:$ids,contract_sha256:$sha,
         note:"코드 승인과 자동 검사 통과는 제품 수동 인수의 증거가 아님"}
    else error("invalid acceptance contract") end' <<< "$contract"
}

product_acceptance_validate() { # worktree exact-feature-tree explicit-input [archive-dir] -> validated result
  local wt="$1" tree="$2" input="${3:-}" archive="${4:-}" ctx data ids hash row actual decision decisions='[]'
  ctx="$(product_acceptance_context "$wt")" || return 1
  ids="$(jq -c .manual_acceptance_refs <<< "$ctx")"
  if [ "$ids" = '[]' ] && [ -z "$input" ]; then printf '%s\n' "$ctx"; return 0; fi
  if [ -z "$input" ]; then
    echo "[PRODUCT_ACCEPTANCE_PENDING] 수동 인수 미확인: $(jq -r 'join(", ")' <<< "$ids"). 실측 증거 또는 범위가 명시된 사용자 보류 결정을 --product-acceptance <JSON> 으로 제출한다. 코드 DONE은 유지한다" >&2
    echo "  feature_id=$(jq -r .feature_id "$wt/$WORK_DIR/feature-contract.json") tree=$tree contract_sha256=$(jq -r .contract_sha256 <<< "$ctx")" >&2
    return 1
  fi
  [ -f "$input" ] || [ "$input" = /dev/stdin ] || { echo '[PRODUCT_ACCEPTANCE_INVALID] 입력 파일 없음' >&2; return 1; }
  data="$(feature_contract canon "$input")" || return 1
  hash="$(jq -r '.contract_sha256 // ""' <<< "$ctx")"
  if [ -n "$archive" ]; then
    [ -n "$hash" ] && [ "$(contract_file_sha "$archive/agent-work/feature-contract.json")" = "$hash" ] || {
      echo '[PRODUCT_ACCEPTANCE_INVALID] archive 계약이 현재 수용 계약과 다름' >&2; return 1; }
  fi
  jq -e --arg tree "$tree" --arg hash "$hash" --arg fid "$(jq -r .feature_id "$wt/$WORK_DIR/feature-contract.json")" --argjson ids "$ids" '
    def text: type=="string" and test("\\S") and (test("^<[^<>]*>$")|not);
    keys==["contract_sha256","decisions","feature_id","results","tree","version"] and .version==1 and .feature_id==$fid
    and .tree==$tree and .contract_sha256==$hash and (.results|type=="array")
    and ([.results[].id]|sort)==$ids
    and all(.results[]; if .status=="PASS" then
       keys==["evidence","id","observed_by","status","summary"] and (.observed_by|IN("USER","OPERATOR")) and (.summary|text)
       and (.evidence|type=="object" and keys==["path","sha256"] and (.path|text) and (.sha256|type=="string" and test("^[0-9a-f]{64}$")))
     elif .status=="DEFERRED" then keys==["decision_ref","id","status"] and (.decision_ref|type=="string" and test("^UD-[0-9]{3,}$"))
     else false end)' <<< "$data" >/dev/null || {
       echo '[PRODUCT_ACCEPTANCE_INVALID] 현재 feature/tree/계약 해시 및 정확한 MANUAL AC 집합과 결과 형식이 필요하다(중복·누락·추가 불가)' >&2; return 1; }
  decisions="$(product_acceptance_decisions <<< "$data")" || {
    echo '[PRODUCT_ACCEPTANCE_INVALID] 유효한 제품 인수 USER_DECISION 출처와 AC 범위가 필요하다' >&2; return 1; }
  jq -e --argjson ids "$ids" --argjson ds "$decisions" '([.results[]|select(.status=="DEFERRED")|.decision_ref]|unique)==([$ds[].id]|sort) and all($ds[].product_acceptance.acceptance_refs[]; . as $id|$ids|index($id)!=null)' <<< "$data" >/dev/null || {
    echo '[PRODUCT_ACCEPTANCE_INVALID] 결과가 참조하는 사용자 결정만 정확히 포함해야 한다' >&2; return 1; }
  while IFS= read -r row; do
    if [ "$(jq -r .status <<< "$row")" = PASS ]; then
      actual="$(product_acceptance_evidence_path "$wt" "$(jq -r .evidence.path <<< "$row")" "$archive")" || return 1
      [ "$(contract_file_sha "$actual")" = "$(jq -r .evidence.sha256 <<< "$row")" ] || { echo '[PRODUCT_ACCEPTANCE_INVALID] 증거 파일 해시 불일치' >&2; return 1; }
    else
      decision="$(jq -ce --argjson r "$row" --arg t "$tree" --arg h "$hash" '
        [.[] | select(.id==$r.decision_ref)] | select(length==1) | .[0]
        | select(.product_acceptance.status=="DEFERRED" and .product_acceptance.tree==$t and .product_acceptance.contract_sha256==$h
          and (.product_acceptance.acceptance_refs|index($r.id)!=null))' <<< "$decisions")" || {
        echo "[PRODUCT_ACCEPTANCE_INVALID] $(jq -r .id <<< "$row") 에 결속된 현재 tree/계약의 명시적 사용자 보류 결정이 필요하다" >&2; return 1; }
    fi
  done < <(jq -c '.results[]' <<< "$data")
  jq -c --argjson ctx "$ctx" --argjson decisions "$decisions" '
    . as $input | [.results[]|select(.status=="DEFERRED")|.decision_ref]|unique as $refs
    | $input + {status:(if any($input.results[];.status=="DEFERRED") then "DEFERRED" elif $input.results==[] then "NOT_REQUIRED" else "PASS" end),
      accepted:($input.results!=[] and all($input.results[];.status=="PASS")),manual_acceptance_refs:$ctx.manual_acceptance_refs,
      decisions:[$decisions[]|select(.id as $id|$refs|index($id)!=null)],
      note:"관측 또는 명시적 보류 기록을 검증한 feature tree만의 결과. 사용자 미감 승인이나 병합 tree의 제품 인수를 추정하지 않음"}' <<< "$data"
}

product_acceptance_decisions() { # receipt-local USER_DECISION provenance, not the implementation decision journal
  jq -ce '
    def text: type=="string" and test("\\S") and (test("^<[^<>]*>$")|not);
    .decisions | if type=="array" and all(.[]; keys==["answer","id","product_acceptance","question","recorded_at","scope","source","type"]
      and .type=="USER_DECISION" and .scope=="impl" and (.id|type=="string" and test("^UD-[0-9]{3,}$"))
      and (.question|text) and (.answer|text) and (.recorded_at|text)
      and (.source|keys==["kind","reference"] and (.kind|IN("USER_MESSAGE","ASK_USER_QUESTION")) and (.reference|text))
      and (.product_acceptance|keys==["acceptance_refs","contract_sha256","status","tree"] and .status=="DEFERRED"
        and (.tree|type=="string" and test("^[0-9a-f]{40,64}$")) and (.contract_sha256|type=="string" and test("^[0-9a-f]{64}$"))
        and (.acceptance_refs|type=="array" and length>0 and all(.[];type=="string" and test("^AC-[0-9]{3,}$")) and length==(unique|length))))
      and (length==([.[].id]|unique|length)) then . else error("invalid product USER_DECISION provenance") end'
}


# Resolve the same receipt path in the live worktree or its immutable archive.
product_acceptance_evidence_path() { # worktree receipt-path [archive-dir] -> safe absolute file
  local base="$1" path="$2" actual
  case "$path" in "$WORK_DIR/product-evidence/"*) ;; *) echo '[PRODUCT_ACCEPTANCE_INVALID] 증거는 .agent-work/product-evidence/ 아래 파일이어야 한다' >&2; return 1;; esac
  case "/$path/" in *'/../'*|*'/./'*|*'//'*) echo '[PRODUCT_ACCEPTANCE_INVALID] 비정규 증거 경로' >&2; return 1;; esac
  if [ -n "${3:-}" ]; then base="$3"; path="agent-work/${path#"$WORK_DIR/"}"; fi
  [ -f "$base/$path" ] && [ -s "$base/$path" ] && [ ! -L "$base/$path" ] && [ -r "$base/$path" ] || { echo '[PRODUCT_ACCEPTANCE_INVALID] 증거 파일이 없거나 읽을 수 없음' >&2; return 1; }
  actual="$(cd "$(dirname "$base/$path")" && pwd -P)/$(basename "$path")" || return 1
  [ "$actual" = "$(cd "$base" && pwd -P)/$path" ] || { echo '[PRODUCT_ACCEPTANCE_INVALID] 증거 디렉터리에 symlink가 있음' >&2; return 1; }
  printf '%s\n' "$actual"
}

product_acceptance_receipt_input() { # normalized archive result -> exact original receipt shape
  jq -ce 'select(.version==1) | {version,feature_id,tree,contract_sha256,results,decisions}'
}

# Once application has begun, the old transaction's archived receipt is the authority.
# A newly submitted, different receipt cannot retroactively replace that provenance.
product_acceptance_resume_validate() { # wt tree finalize-record explicit-input
  local wt="$1" tree="$2" rec="$3" input="${4:-}" dir old ctx data supplied validated
  dir="$(dirname "$rec")"
  old="$(jq -c '.product_acceptance // null' "$rec")" || return 1
  ctx="$(product_acceptance_context "$wt")" || return 1
  if jq -e '.version==1' <<< "$old" >/dev/null 2>&1; then
    data="$(product_acceptance_receipt_input <<< "$old")" || return 1
    if [ -n "$input" ]; then
      supplied="$(feature_contract canon "$input")" || return 1
      jq -e --argjson supplied "$supplied" '. == $supplied' <<< "$data" >/dev/null || {
        echo '[PRODUCT_ACCEPTANCE_INVALID] 진행 중인 반영의 수동 인수 receipt는 archive와 같아야 함' >&2; return 1; }
    fi
    validated="$(product_acceptance_validate "$wt" "$tree" /dev/stdin "$dir" <<< "$data")" || return 1
    jq -e --argjson validated "$validated" '. == $validated' <<< "$old" >/dev/null || {
      echo '[PRODUCT_ACCEPTANCE_INVALID] archive 인수 요약과 실제 receipt 검증 결과가 다름' >&2; return 1; }
    printf '%s\n' "$validated"; return 0
  fi

  # A historical pre-receipt application with manual acceptance cannot silently be
  # upgraded to accepted. No-manual legacy recovery remains possible and explicit.
  [ "$(jq -c .manual_acceptance_refs <<< "$ctx")" = '[]' ] && [ -z "$input" ] || {
    echo '[PRODUCT_ACCEPTANCE_INVALID] 진행 중인 반영에 수동 인수 receipt가 없거나 새 receipt로 대체하려 함 — 기존 archive 확인 필요' >&2; return 1; }
  product_acceptance_archive_check "$dir" "$ctx" || return 1
  if [ "$old" = null ]; then
    jq -c '.status="LEGACY_UNVERIFIED" | .accepted=false | .note="수동 인수 receipt 도입 전 반영 기록; 제품 인수를 추정하지 않음"' <<< "$ctx"
  else
    jq -e --argjson ctx "$ctx" '
      (.status|IN("NOT_REQUIRED","LEGACY_UNVERIFIED")) and .accepted==false and .manual_acceptance_refs==[]
      and (.contract_sha256 // "")==($ctx.contract_sha256 // "")' <<< "$old" >/dev/null || {
      echo '[PRODUCT_ACCEPTANCE_INVALID] archive 기존 인수 상태와 현재 계약이 다름' >&2; return 1; }
    printf '%s\n' "$old"
  fi
}

# Verify copied evidence before applying/deleting the worktree; retain exact receipt in finalize.json.
product_acceptance_archive_check() { # archive directory, already validated normalized receipt
  local dir="$1" receipt="$2" row path
  if jq -e 'has("contract_sha256")' <<< "$receipt" >/dev/null; then
    [ "$(contract_file_sha "$dir/agent-work/feature-contract.json")" = "$(jq -r .contract_sha256 <<< "$receipt")" ] || {
      echo '[PRODUCT_ACCEPTANCE_INVALID] archive 계약이 검증한 인수 계약과 다름' >&2; return 1; }
  fi
  while IFS= read -r row; do
    path="$(product_acceptance_evidence_path "" "$(jq -r .evidence.path <<< "$row")" "$dir")" || return 1
    [ "$(contract_file_sha "$path")" = "$(jq -r .evidence.sha256 <<< "$row")" ] || {
      echo '[PRODUCT_ACCEPTANCE_INVALID] archive 증거가 검증한 파일과 다름' >&2; return 1; }
  done < <(jq -c '.results[]? | select(.status=="PASS")' <<< "$receipt")
}

# An unapproved application preserves its worktree. Revalidate the archived receipt for its report.
# Old archives with no receipt remain pending/unknown; never infer acceptance from apply_status.
product_acceptance_report() { # worktree [archive finalize.json]
  local wt="$1" archive="${2:-}"
  if [ -n "$archive" ] && [ -f "$archive" ] && jq -e '.product_acceptance.version==1' "$archive" >/dev/null 2>&1; then
    product_acceptance_resume_validate "$wt" "$(cd "$wt" && snapshot_worktree_tree)" "$archive" ""
  else
    product_acceptance_context "$wt"
  fi
}
