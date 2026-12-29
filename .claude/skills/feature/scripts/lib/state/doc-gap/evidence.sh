#!/usr/bin/env bash
# Check the approved citations and the user keys still requiring a DEC.

# gap 기록 때의 정본 스냅샷 대비 현재 정본의 동기화 판정(design 4.11) → {synced, violations[{rule: DOC_GAP_SCOPE_EXCEEDED|DOC_GAP_UNSYNCED, …}]}
doc_gap_user_keys() { doc_gap_field '[.gaps[] | select(.resolution == null) | .key] | join(",")'; }
_doc_gap_sync_json() {
  local keys
  keys="$(doc_gap_user_keys)" || return 1
  if [ -n "$keys" ]; then contract_gap_sync "$(doc_gap_field '.contract_base')" "$keys"
  elif [ "$(contract_file_sha "$CONTRACT_FILE")" = "$(doc_gap_field '.contract_base_sha')" ]; then
    printf '%s\n' '{"synced":true,"violations":[]}'
  else
    printf '%s\n' '{"synced":false,"violations":[{"rule":"DOC_GAP_SCOPE_EXCEEDED","message":"An approved citation cannot authorize a contract edit."}]}'
  fi
}
doc_gap_evidence_notes() { # contract checkpoint
  jq -ce --slurpfile contract "$1" -f "$FEATURE_SKILL_DIR/scripts/lib/state/doc-gap/evidence.jq" "$2"
}
doc_gap_evidence_valid() {
  jq -e '.gaps | type=="array" and length>0' "$DOC_GAP_RESUME" >/dev/null || return 1
  jq -e 'all(.gaps[]; .resolution == null)' "$DOC_GAP_RESUME" >/dev/null && return 0
  local base tag f
  base="$(doc_gap_field '.contract_base')" || return 1
  [ "$base" = "$DOC_GAP_CONTRACT_BASE" ] && [ -f "$base" ] && [ ! -L "$base" ] &&
    [ "$(contract_file_sha "$base")" = "$(doc_gap_field '.contract_base_sha')" ] || return 1
  for f in "$base" "$CONTRACT_FILE"; do
    doc_gap_evidence_notes "$f" "$DOC_GAP_RESUME" |
      jq -e --slurpfile ck "$DOC_GAP_RESUME" '.gaps == $ck[0].gaps' >/dev/null || return 1
  done
  while IFS= read -r tag; do
    [ -z "$(doc_gap_answer_line "$tag")" ] || return 1
  done < <(doc_gap_field '.gaps[] | select(.resolution != null) | .key')
}
