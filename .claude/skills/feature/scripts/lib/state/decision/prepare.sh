#!/usr/bin/env bash
# Stage the exact replies, scope request and validated TOON candidate without publishing them.

decision_apply_scope() { # input request
  local count
  count="$(jq -r '[.answers[] | select(has("scope_extension"))] | length' "$1")" || return 2
  [ "$count" != 0 ] || return 0
  if [ "$count" != 1 ] || ! jq -e '.event.kind == "DOC_GAP"' "$1" >/dev/null || [ ! -f "$DOC_GAP_RESUME" ]; then
    DECISION_RECORD_DETAIL="범위 확장은 대기 중인 unit 워커 gap 한 항목에만 지정한다"; return 2
  fi
  jq -ce --slurpfile ck "$DOC_GAP_RESUME" --argjson v "$DOC_GAP_SCOPE_EXT_VERSION" '
    .answers[] | select(has("scope_extension")) |
    {version:$v, gap_tag:.key, gap_impl_fingerprint:$ck[0].gap_impl_fingerprint,
     unit_files:(.scope_extension | map({key:.unit, value:.paths}) | from_entries)}' "$1" > "$2" ||
    { DECISION_RECORD_DETAIL="scope_extension 형식 오류"; return 2; }
}

decision_apply_answers() { # kind target → staged, validated records, in checkpoint order
  local kind="$1" target="$2" key line event
  event="$(_decision_record_event "$kind" "$target")" && [ -n "$event" ] || return 1
  while IFS= read -r key; do
    line="$(_decision_record_current "$kind" "$target" "$key")" || return 1
    if [ -z "$line" ]; then
      DECISION_RECORD_DETAIL="$key 답이 없다. 남은 답을 한 번에 제출하거나 --record-decision 으로 부분 기록한다"; return 2
    fi
    jq -e --argjson a "$line" --arg k "$key" 'any(.items[]; .key==$k and .link_kind==$a.link.kind and .question==$a.question)' <<< "$event" >/dev/null ||
      { DECISION_RECORD_DETAIL="$key 답의 원 질문 또는 link가 다르다"; return 2; }
    printf '%s\n' "$line" || return 1
  done < <(jq -r '.items[].key' <<< "$event")
}

decision_apply_draft() { # stage-dir, checkpoint, kind, target — shadow only the proposed inputs
  local tmp="$1" ck="$2" kind="$3" target="$4" accepted=0 rc=0
  local DECISIONS_JOURNAL="$1/journal" CONTRACT_DRAFT="$1/draft.toon" CONTRACT_DRAFT_BASE="$1/base" CONTRACT_DRAFT_REJECTION="$1/rejected"
  local CONTRACT_PREFLIGHT_PREVIEW=1
  decision_apply_answers "$kind" "$target" > "$tmp/answers" || return $?
  if [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then
    # A partial --record-decision may already own this request. Match one
    # current answer across the whole event, then validate its exact paths.
    jq -es --slurpfile req "$DOC_GAP_SCOPE_EXT_FILE" '
      ($req|length)==1 and [.[] | select(has("scope_extension")) | .link.key]==[$req[0].gap_tag]' "$tmp/answers" >/dev/null ||
      { DECISION_RECORD_DETAIL="기존 범위 확장 요청에 대응하는 현재 승인 답이 하나여야 한다"; return 2; }
    _doc_gap_ext_validate "$DOC_GAP_SCOPE_EXT_FILE" || rc=$?
    if [ "$rc" != 0 ]; then
      DECISION_RECORD_DETAIL="$DOC_GAP_EXT_DETAIL"
      [ "$rc" != 1 ] || return 1
      return 2
    fi
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      chain_recovery_scope_targets_permitted "$(jq -c .unit_files "$DOC_GAP_SCOPE_EXT_FILE")" ||
        { DECISION_RECORD_DETAIL="사슬 복구에서 승인할 수 없는 unit 범위다"; return 2; }
    fi
  elif jq -se 'any(.[]; has("scope_extension"))' "$tmp/answers" >/dev/null; then
    DECISION_RECORD_DETAIL="이미 기록한 확장 답의 승인 목록이 입력에 없다"; return 2
  fi
  jq -ce --slurpfile input "$tmp/input" --slurpfile checkpoint "$ck" --slurpfile answers "$tmp/answers" \
    -f "$FEATURE_SKILL_DIR/scripts/lib/state/decision/draft.jq" "$CONTRACT_FILE" > "$tmp/proposal" 2> "$tmp/error" ||
    { DECISION_RECORD_DETAIL="$(cat "$tmp/error")"; return 2; }
  feature_contract encode "$tmp/proposal" > "$CONTRACT_DRAFT" &&
    contract_file_sha "$CONTRACT_FILE" > "$CONTRACT_DRAFT_BASE" || return 1
  consensus_stage_accepted design && accepted=1
  contract_draft_accept_in "$CONTRACT_FEATURE_ID" "$accepted" "$tmp" validate || rc=$?
  case "$rc" in
    0) ;;
    1) DECISION_RECORD_DETAIL="$CONTRACT_GATE_DETAIL"; return 2;;
    *) return 1;;
  esac
  # Check the proposed closure of a review repair before recording an unrelated unit's decision.
  if [ "$kind" = DOC_GAP ] && [ -z "$(doc_gap_field .unit_id)" ] && [ -n "$(doc_gap_field .review)" ] && [ -f "$UNITS_MANIFEST_LOCK" ]; then
    local CONTRACT_FILE="$tmp/candidate.json" UNIT_CONTRACT_RENDER_ROOT="$tmp/render"
    doc_gap_repair_preflight || { DECISION_RECORD_DETAIL="${DOC_GAP_PREFLIGHT_DETAIL:-리뷰 gap의 완료 unit 근거를 확인하지 못했다}"; return 2; }
  fi
}

decision_apply_prepare() { # input-file stage-dir
  local file="$1" tmp="$2" kind target ck rc=0 live_ext="$DOC_GAP_SCOPE_EXT_FILE"
  local DOC_GAP_SCOPE_EXT_FILE="$2/scope"
  DECISION_RECORD_DETAIL="답 입력을 읽지 못했다"
  feature_contract canon "$file" > "$tmp/input" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  jq -ce 'select(type=="object" and (.answers | type=="array") and all(.answers[];
    type=="object" and (has("record_ref") == false or (.record_ref | type=="string" and test("^(DES|IMP|DEC)-[0-9]{3,}$")))))
    | del(.answers[].record_ref)' "$tmp/input" > "$tmp/record" ||
    { DECISION_RECORD_DETAIL="answers 또는 record_ref 형식 오류"; return 2; }
  kind="$(jq -r '.event.kind // ""' "$tmp/input")" && target="$(jq -r '.event.target // ""' "$tmp/input")" || return 2
  decision_apply_scope "$tmp/record" "$tmp/scope" || return $?
  if [ -e "$live_ext" ] || [ -L "$live_ext" ]; then
    [ "$kind" = DOC_GAP ] && [ ! -L "$live_ext" ] && [ -f "$live_ext" ] &&
      { [ ! -f "$tmp/scope" ] ||
        jq -es 'def norm: .unit_files |= map_values(sort); length==2 and ((.[0]|norm) == (.[1]|norm))' "$tmp/scope" "$live_ext" >/dev/null; } ||
      { DECISION_RECORD_DETAIL="기존 범위 확장 요청과 다르다. 기존 파일을 덮지 않았다"; return 2; }
    # Preserve the original bytes, including whitespace, for restart checks.
    cp "$live_ext" "$tmp/scope" || return 1
  fi
  decision_record_run "$tmp/record" "$tmp/journal" || return $?
  if [ "$kind" = DOC_GAP ]; then
    ck="$DOC_GAP_RESUME"
    [ "$(doc_gap_field .contract_base)" = "$DOC_GAP_CONTRACT_BASE" ] && [ ! -L "$DOC_GAP_CONTRACT_BASE" ] &&
      [ "$(contract_file_sha "$DOC_GAP_CONTRACT_BASE")" = "$(doc_gap_field .contract_base_sha)" ] &&
      [ "$(contract_file_sha "$CONTRACT_FILE")" = "$(doc_gap_field .contract_base_sha)" ] &&
      [ -z "$(doc_gap_field '.scope_extension.state // ""')" ] ||
      { DECISION_RECORD_DETAIL="gap 기록 이후 계약 또는 확장 상태가 달라졌다. 기존 반영을 확인한다"; return 2; }
    if [ "$(doc_gap_field .origin)" = review ]; then
      [ -f "$(doc_gap_field .review)" ] && [ "$(contract_file_sha "$(doc_gap_field .review)")" = "$(doc_gap_field .review_sha256)" ] ||
        { DECISION_RECORD_DETAIL="원본 리뷰가 달라졌다"; return 2; }
    fi
  else
    ck="$(user_escalation_file "$target")"
    [ "$(_user_escalation_stage_docs_hash "$target")" = "$(user_escalation_field "$target" .stage_docs_hash)" ] ||
      { DECISION_RECORD_DETAIL="대기 중 해당 단계의 계약이 이미 변경됐다. 기존 반영을 확인한다"; return 2; }
  fi
  decision_apply_draft "$tmp" "$ck" "$kind" "$target"
}
