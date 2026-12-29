#!/usr/bin/env bash
# --apply-decision prepares the inputs of the ordinary journal, draft and scope gates.
# Run under the runner lock. Never edit the canonical contract, locks or checkpoint here.

source "$(dirname "${BASH_SOURCE[0]}")/prepare.sh" || return $?

# Publish the linked draft last. A restart may find a prefix of these writes.
# Reapplying the same event reuses the exact journal lines, base and scope request.
decision_apply_install() { # file destination
  if [ -e "$2" ] || [ -L "$2" ]; then
    [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2"
  else
    ln "$1" "$2"
  fi
}
decision_apply_run() { # input-file
  local tmp rc=0 old contract request
  [ "${STATE_WRITES_FROZEN:-0}" = 0 ] && ! native_pending_present &&
    [ ! -L "$DECISIONS_JOURNAL" ] && [ ! -L "$CONTRACT_DRAFT" ] && [ ! -L "$CONTRACT_DRAFT_BASE" ] ||
    { DECISION_RECORD_DETAIL="종료 상태·native 대기·링크 파일 위에 답을 적용할 수 없다"; return 2; }
  tmp="$(mktemp -d "$WORK_DIR/decision-apply.XXXXXX")" || return 1
  old="$(contract_file_sha "$DECISIONS_JOURNAL")" && contract="$(contract_file_sha "$CONTRACT_FILE")" &&
    request="$(contract_file_sha "$DOC_GAP_SCOPE_EXT_FILE")" &&
    decision_apply_prepare "$1" "$tmp" || rc=$?
  if [ "$rc" = 0 ]; then
    if [ "$(contract_file_sha "$DECISIONS_JOURNAL")" != "$old" ] || [ "$(contract_file_sha "$CONTRACT_FILE")" != "$contract" ] ||
       [ "$(contract_file_sha "$DOC_GAP_SCOPE_EXT_FILE")" != "$request" ] ||
       { [ -e "$CONTRACT_DRAFT" ] && ! cmp -s "$tmp/draft.toon" "$CONTRACT_DRAFT"; } ||
       { [ -e "$CONTRACT_DRAFT_BASE" ] && ! cmp -s "$tmp/base" "$CONTRACT_DRAFT_BASE"; }; then
      DECISION_RECORD_DETAIL="기존 초안·기준 sha 또는 원장·계약·요청 변경을 보존했다. 충돌을 해소한 뒤 적용한다"; rc=2
    elif ! { { cmp -s "$tmp/journal" "$DECISIONS_JOURNAL" || mv "$tmp/journal" "$DECISIONS_JOURNAL"; } &&
             { [ ! -f "$tmp/scope" ] || decision_apply_install "$tmp/scope" "$DOC_GAP_SCOPE_EXT_FILE"; } &&
             decision_apply_install "$tmp/base" "$CONTRACT_DRAFT_BASE" &&
             decision_apply_install "$tmp/draft.toon" "$CONTRACT_DRAFT"; }; then
      DECISION_RECORD_DETAIL="답 자료 게시 중 중단됐다. 같은 입력으로 --apply-decision 을 다시 실행하면 이미 기록한 답은 재사용한다"; rc=1
    fi
  fi
  rm -rf "$tmp"
  return "$rc"
}
