#!/usr/bin/env bash
# The sole scope request must match its current approval, including a partially recorded one.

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

decision_stage_scope_request() { # stage-dir, live request, kind
  local tmp="$1" live_ext="$2" kind="$3"
  decision_apply_scope "$tmp/record" "$tmp/scope" || return $?
  if [ -e "$live_ext" ] || [ -L "$live_ext" ]; then
    [ "$kind" = DOC_GAP ] && [ ! -L "$live_ext" ] && [ -f "$live_ext" ] &&
      { [ ! -f "$tmp/scope" ] ||
        jq -es 'def norm: .unit_files |= map_values(sort); length==2 and ((.[0]|norm) == (.[1]|norm))' "$tmp/scope" "$live_ext" >/dev/null; } ||
      { DECISION_RECORD_DETAIL="기존 범위 확장 요청과 다르다. 기존 파일을 덮지 않았다"; return 2; }
    # Preserve the original bytes, including whitespace, for restart checks.
    cp "$live_ext" "$tmp/scope" || return 1
  fi
}

decision_check_scope_approval() { # staged answers
  local rc=0
  if [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then
    # A partial --record-decision may already own this request. Match one
    # current answer across the whole event, then validate its exact paths.
    jq -es --slurpfile req "$DOC_GAP_SCOPE_EXT_FILE" '
      ($req|length)==1 and [.[] | select(has("scope_extension")) | .link.key]==[$req[0].gap_tag]' "$1" >/dev/null ||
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
  elif jq -se 'any(.[]; has("scope_extension"))' "$1" >/dev/null; then
    DECISION_RECORD_DETAIL="이미 기록한 확장 답의 승인 목록이 입력에 없다"; return 2
  fi
}
