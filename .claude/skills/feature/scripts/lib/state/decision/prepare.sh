#!/usr/bin/env bash
# Stage the exact replies, scope request and validated TOON candidate without publishing them.

source "$(dirname "${BASH_SOURCE[0]}")/scope.sh" || return $?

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

# 0 eligible, 1 checker unavailable, 2 invalid target, 3 possible contract conflict.
decision_build_proposal() { # stage-dir, checkpoint
  local tmp="$1" ck="$2" rc=0
  local rules="$FEATURE_SKILL_DIR/scripts/lib/state/decision"
  jq -L "$rules" -ce --slurpfile input "$tmp/input" --slurpfile checkpoint "$ck" \
    --slurpfile answers "$tmp/answers" --slurpfile ledger "$DECISIONS_JOURNAL" \
    -f "$rules/draft.jq" "$CONTRACT_FILE" > "$tmp/proposal" 2> "$tmp/error" || rc=$?
  case "$rc" in
    0) ;;
    20) DECISION_RECORD_DETAIL="기존 계약과 함께 적용할 수 있는지 확인이 필요하다. $(cat "$tmp/error") — 답을 바꾸지 말고 수동 계약 변경 절차를 따른다"
        return 3;;
    5) DECISION_RECORD_DETAIL="$(cat "$tmp/error")"; return 2;;
    *) DECISION_RECORD_DETAIL="결정 대조 실패: $(cat "$tmp/error")"; return 1;;
  esac
}

decision_apply_draft() { # stage-dir, checkpoint, kind, target — shadow only the proposed inputs
  local tmp="$1" ck="$2" kind="$3" target="$4" accepted=0 rc=0
  local DECISIONS_JOURNAL="$1/journal" CONTRACT_DRAFT="$1/draft.toon" CONTRACT_DRAFT_BASE="$1/base" CONTRACT_DRAFT_REJECTION="$1/rejected"
  local CONTRACT_PREFLIGHT_PREVIEW=1
  decision_apply_answers "$kind" "$target" > "$tmp/answers" || return $?
  decision_check_scope_approval "$tmp/answers" || return $?
  decision_build_proposal "$tmp" "$ck" || return $?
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
  decision_stage_scope_request "$tmp" "$live_ext" "$kind" || return $?
  decision_record_run "$tmp/record" "$tmp/journal" || return $?
  if [ "$kind" = DOC_GAP ]; then
    ck="$DOC_GAP_RESUME"
    [ "$(doc_gap_field .contract_base)" = "$DOC_GAP_CONTRACT_BASE" ] && [ ! -L "$DOC_GAP_CONTRACT_BASE" ] &&
      [ "$(contract_file_sha "$DOC_GAP_CONTRACT_BASE")" = "$(doc_gap_field .contract_base_sha)" ] &&
      [ "$(contract_file_sha "$CONTRACT_FILE")" = "$(doc_gap_field .contract_base_sha)" ] &&
      [ -z "$(doc_gap_field '.scope_extension.state // ""')" ] ||
      { DECISION_RECORD_DETAIL="gap 기록 이후 계약 또는 확장 상태가 달라졌다. 기존 반영을 확인한다"; return 2; }
    if [ "$(doc_gap_field .origin)" = review ]; then
      # Only key and tag can differ from the original issue ID after gap numbering.
      [ -f "$(doc_gap_field .review)" ] && [ "$(contract_file_sha "$(doc_gap_field .review)")" = "$(doc_gap_field .review_sha256)" ] &&
        doc_gap_review_items "$(doc_gap_field .review)" | jq -es --slurpfile c "$ck" '
          length == 1 and .[0] == ($c[0].gaps | map(.key=.issue | .tag=.issue))' >/dev/null ||
        { DECISION_RECORD_DETAIL="원본 리뷰와 대기 중인 gap의 질문·계약 근거·경로가 일치하지 않는다"; return 2; }
    fi
  else
    ck="$(user_escalation_file "$target")"
    [ "$(_user_escalation_stage_docs_hash "$target")" = "$(user_escalation_field "$target" .stage_docs_hash)" ] ||
      { DECISION_RECORD_DETAIL="대기 중 해당 단계의 계약이 이미 변경됐다. 기존 반영을 확인한다"; return 2; }
    # An old event fingerprint binds the question but omits the references
    # that choose the destination. Rebuild them from the hash-checked review.
    user_escalation_review_items "$(user_escalation_field "$target" .review)" |
      jq -es --slurpfile c "$ck" 'length == 1 and .[0] == $c[0].issues' >/dev/null ||
      { DECISION_RECORD_DETAIL="원본 리뷰와 대기 중인 blocker의 질문·계약 근거가 일치하지 않는다"; return 2; }
  fi
  decision_apply_draft "$tmp" "$ck" "$kind" "$target"
}
