#!/usr/bin/env bash
# 보관 당시 지문이 일치하는 후보를 복원한다.

# 보관본 복원(--contract-change-restore <held 디렉터리>): 러너 락 안에서, 보관 뒤 원장·ledger·초안·기준 sha 가 그대로이고(보관한 것의 종류와 무관) 보관본 파일이 hold.json 지문과 같을 때만 보관 때 상태로 되돌린다.
#   보관 뒤 다른 작업(새 결정·새 초안)이 있으면 어떤 파일도 바꾸지 않는다 — 결정 ID 를 다시 매기면 초안의 참조가 어긋나므로 자동으로 합치지 않는다.
#   멱등: 중단 뒤 재실행은 끝난 단계(원장 덧붙임·초안 이동)를 상태로 알아보고 건너뛴다. 끝난 보관본은 restored.json 으로 표시해 다시 붙이지 않는다.
#   첫 변경 전에 복원 기록(restore.json)을 남긴다 — 중단되면 다음 실행의 G0 가 그 기록대로 마저 하므로 일반 실행이 부분 복원 상태를 후보로 보지 않는다.
# 반환: 0 / 1 충돌·이미 복원·잘못된 대상(CONTRACT_CHANGE_DETAIL) / 2 오류
CONTRACT_CHANGE_RESTORE_TXN="$WORK_DIR/contract-change/restore.json"
contract_change_restore() { # held-dir
  local dest held_root rec lines psha total jsha dsha bsha led_l led_p cur appended=0 draft_moved=0 conflicts="" dup tail_f base_f mdest=""
  held_root="$(cd "$CONTRACT_CHANGE_DIR/held" 2>/dev/null && pwd -P)" && dest="$(cd "$1" 2>/dev/null && pwd -P)" \
    || { CONTRACT_CHANGE_DETAIL="보관본 디렉터리가 없다: $1"; return 1; }
  [ "${dest%/*}" = "$held_root" ] || { CONTRACT_CHANGE_DETAIL="$1 은 이 피처의 보관본($held_root/<시각>)이 아니다"; return 1; }
  rec="$dest/hold.json"; tail_f="$dest/decisions.tail.jsonl"
  [ -f "$rec" ] || { CONTRACT_CHANGE_DETAIL="보관이 끝나지 않은 보관본이다($rec 없음) — 일반 실행으로 보관을 마저 끝낸다"; return 1; }
  _contract_change_hold_rec_ok "$rec" || { CONTRACT_CHANGE_DETAIL="보관 기록($rec)이 온전한 JSON 객체 하나가 아니거나 판정에 쓰는 필드의 형식이 다르다 — 보관본을 대조할 수 없어 복원하지 않는다. 기록을 사용자와 확인한다"; return 1; }
  [ ! -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || mdest="$(_contract_change_json "$CONTRACT_CHANGE_RESTORE_TXN" '.dest | strings')" \
    || { CONTRACT_CHANGE_DETAIL="복원 기록($CONTRACT_CHANGE_RESTORE_TXN)이 보관본 경로를 가진 온전한 JSON 객체 하나가 아니다 — 어느 보관본의 복원인지 확정할 수 없어 멈춘다. 기록을 사용자와 확인한다"; return 1; }
  [ -z "$mdest" ] || [ "$mdest" = "$dest" ] || { CONTRACT_CHANGE_DETAIL="다른 보관본($mdest)의 복원이 끝나지 않았다 — 일반 실행으로 그 복원을 먼저 마친다"; return 1; }
  if [ -e "$dest/restored.json" ]; then
    if [ -n "$mdest" ]; then   # 완료 표시 뒤 복원 기록을 치우기 전에 멈췄다 — 표시만 믿지 않고 복원한 상태를 다시 대조하고, 표시가 온전하지 않으면 대조를 마친 뒤 다시 쓴다
      _contract_change_restore_done "$dest" || return $?
      _contract_change_restored_ok "$dest" || _contract_change_restored_write "$dest" || return 2
      mv "$CONTRACT_CHANGE_RESTORE_TXN" "$dest/restore.json" || return 2
      CONTRACT_CHANGE_DETAIL="보관본($dest)의 중단된 복원을 마쳤다"; return 0
    fi
    _contract_change_restored_ok "$dest" || { CONTRACT_CHANGE_DETAIL="완료 표시($dest/restored.json)가 이 보관본·이 보관 기록을 가리키는 온전한 JSON 객체 하나가 아니다 — 복원했는지 확정할 수 없어 다시 붙이지 않는다. 표시와 보관본을 사용자와 확인한다"; return 1; }
    [ "${CONTRACT_CHANGE_RESTORE_RECOVERED:-}" != "$dest" ] || { CONTRACT_CHANGE_DETAIL="보관본($dest)의 중단된 복원을 이번 실행의 복구(G0)가 마쳤다. 다음 일반 실행이나 --contract-impact 가 다시 계획한다"; return 0; }
    CONTRACT_CHANGE_DETAIL="이미 복원한 보관본이다($(jq -r '.restored_at // ""' "$dest/restored.json")) — 다시 붙이지 않는다"; return 1
  fi
  [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] && [ ! -f "$CONTRACT_CHANGE_TXN" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관·적용 기록이 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  lines="$(jq -r '.ledger_lines' "$rec")" && psha="$(jq -r '.ledger_prefix_sha256' "$rec")" && total="$(jq -r '.journal_lines' "$rec")" \
    && jsha="$(jq -r '.journal_sha256' "$rec")" && dsha="$(jq -r '.draft_sha256' "$rec")" && bsha="$(jq -r '.base_sha256 // empty' "$rec")" || return 2
  [ -n "$bsha" ] || { CONTRACT_CHANGE_DETAIL="보관 기록($rec)에 기준 sha 지문이 없다 — 보관본을 대조할 수 없어 복원하지 않는다. 보관한 변경이 필요하면 지금 초안·결정으로 새로 옮긴다"; return 1; }
  led_l="$(contract_state_get '.journal.lines')" && led_p="$(contract_state_get '.journal.prefix_sha256')" || return 2
  [ "$led_l" = "$lines" ] && [ "$led_p" = "$psha" ] || conflicts="$conflicts ; ledger 가 보관 뒤 바뀌었다(보관 때 ${lines}줄, 지금 ${led_l}줄)"
  cur="$(contract_journal_lines)"
  if [ "$cur" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha"; then
    if [ "$total" -gt "$lines" ]; then
      [ -f "$tail_f" ] && [ "$(awk 'END { print NR }' "$tail_f")" = "$(( total - lines ))" ] \
        && [ "$( { [ ! -f "$DECISIONS_JOURNAL" ] || cat "$DECISIONS_JOURNAL"; cat "$tail_f"; } | sha256_stdin)" = "$jsha" ] \
        || conflicts="$conflicts ; 보관한 원장 줄($tail_f)이 없거나 보관 기록(끝 $(( total - lines ))줄, 붙인 뒤 원장 sha $jsha)과 다르다 — 빠지거나 바뀐 결정을 붙이지 않는다"
    else
      [ ! -e "$tail_f" ] || conflicts="$conflicts ; 보관 기록에 없는 원장 줄 파일($tail_f)이 있다"
    fi
  elif [ "$total" -gt "$lines" ] && [ "$cur" = "$total" ] && [ "$(sha256_stdin < "$DECISIONS_JOURNAL")" = "$jsha" ]; then appended=1
  else conflicts="$conflicts ; 원장($DECISIONS_JOURNAL)이 보관 뒤 바뀌었다(보관 직후 ${lines}줄, 지금 ${cur}줄) — 그 사이 기록한 결정과 보관한 결정의 ID 가 겹칠 수 있다"; fi
  if [ "$appended" = 0 ] && [ -s "$tail_f" ] && [ -f "$DECISIONS_JOURNAL" ]; then
    dup="$(jq -rs --slurpfile t "$tail_f" '[.[] | .id? // empty] as $have | [$t[] | .id? // empty | select(. as $i | $have | index($i))] | unique | join(",")' "$DECISIONS_JOURNAL")" || return 2
    [ -z "$dup" ] || conflicts="$conflicts ; 보관한 결정 ID($dup)가 지금 원장에 이미 있다"
  fi
  base_f="$dest/contract-draft.base"
  if [ "$dsha" != MISSING ]; then
    if [ -f "$dest/contract-draft.toon" ]; then
      [ "$(contract_file_sha "$dest/contract-draft.toon")" = "$dsha" ] || conflicts="$conflicts ; 보관한 초안($dest/contract-draft.toon)이 보관 기록(sha $dsha)과 다르다"
      [ ! -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 초안($CONTRACT_DRAFT)이 있다 — 보관 뒤 만든 초안을 덮어쓰지 않는다"
      [ ! -f "$CONTRACT_DRAFT_BASE" ] || [ -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
    elif [ -f "$CONTRACT_DRAFT" ] && [ "$(sha256_stdin < "$CONTRACT_DRAFT")" = "$dsha" ]; then draft_moved=1
      [ ! -f "$base_f" ] || [ ! -f "$CONTRACT_DRAFT_BASE" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
      [ -f "$base_f" ] || base_f="$CONTRACT_DRAFT_BASE"   # 기준 파일까지 옮긴 뒤 중단됐다
    else conflicts="$conflicts ; 보관한 초안($dest/contract-draft.toon)이 없다"; fi
  else
    [ ! -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 초안($CONTRACT_DRAFT)이 있다 — 보관 뒤 만든 초안 위에 보관한 결정을 붙이지 않는다"
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
    [ ! -e "$dest/contract-draft.toon" ] || conflicts="$conflicts ; 보관 기록에 없는 초안($dest/contract-draft.toon)이 있다"
  fi
  if [ "$bsha" = MISSING ]; then [ ! -e "$dest/contract-draft.base" ] || conflicts="$conflicts ; 보관 기록에 없는 기준 sha($dest/contract-draft.base)가 있다"
  elif [ "$(contract_file_sha "$base_f")" != "$bsha" ]; then conflicts="$conflicts ; 보관한 기준 sha($base_f)가 없거나 보관 기록과 다르다"; fi
  [ -z "$conflicts" ] || { CONTRACT_CHANGE_DETAIL="보관본($dest)을 복원하지 않았다${conflicts# ;}. 보관본과 지금 작업은 그대로다 — 보관한 변경이 아직 필요하면 지금 초안·결정으로 새로 옮긴다(결정 ID·원장 줄을 손으로 고치지 않는다)"; return 1; }
  [ -n "$mdest" ] || { jq -n --arg d "$dest" --arg at "$(date '+%FT%T%z')" '{version:1, dest:$d, started_at:$at}' > "$CONTRACT_CHANGE_RESTORE_TXN.tmp.$$" \
    && mv "$CONTRACT_CHANGE_RESTORE_TXN.tmp.$$" "$CONTRACT_CHANGE_RESTORE_TXN"; } || return 2
  _contract_change_fault after-restore-record
  # 붙인 원장은 보관 전 원장 전체 지문(journal_sha256)과 같을 때만 바꾼다 — 읽기가 끊긴 사본이 원장을 덮지 않게
  if [ -s "$tail_f" ] && [ "$appended" = 0 ]; then
    { if [ -f "$DECISIONS_JOURNAL" ]; then cp "$DECISIONS_JOURNAL" "$DECISIONS_JOURNAL.tmp.$$"; else : > "$DECISIONS_JOURNAL.tmp.$$"; fi; } && cat "$tail_f" >> "$DECISIONS_JOURNAL.tmp.$$" \
      && [ "$(sha256_stdin < "$DECISIONS_JOURNAL.tmp.$$")" = "$jsha" ] && mv "$DECISIONS_JOURNAL.tmp.$$" "$DECISIONS_JOURNAL" || { rm -f "$DECISIONS_JOURNAL.tmp.$$"; return 2; }
  fi
  _contract_change_fault after-restore-journal
  if [ "$dsha" != MISSING ]; then
    [ "$draft_moved" = 1 ] || mv "$dest/contract-draft.toon" "$CONTRACT_DRAFT" || return 2
    _contract_change_fault after-restore-draft
    [ ! -f "$dest/contract-draft.base" ] || mv "$dest/contract-draft.base" "$CONTRACT_DRAFT_BASE" || return 2
    _contract_change_fault after-restore-base
  fi
  _contract_change_restore_done "$dest" || return $?
  _contract_change_restored_write "$dest" || return 2
  _contract_change_fault after-restore-marked
  mv "$CONTRACT_CHANGE_RESTORE_TXN" "$dest/restore.json" || return 2
  CONTRACT_CHANGE_DETAIL="보관본($dest)을 되돌렸다:$([ ! -s "$tail_f" ] || printf ' 원장 끝 %s줄' "$(awk 'END{print NR}' "$tail_f")")$([ "$dsha" = MISSING ] || printf ' 초안·기준 sha'). 다음 일반 실행이나 --contract-impact 가 다시 계획한다"
}
# 완료 표시(restored.json)는 이 보관본과 그 보관 기록(hold.json 지문)을 가리킨다 — 다른 보관본에서 옮겨 온 표시나 손상된 표시를 완료로 보지 않는다
_contract_change_restored_ok() { [ "$(_contract_change_json "$1/restored.json" '.dest == $d and .hold_sha256 == $h and (.restored_at | type) == "string"' --arg d "$1" --arg h "$(contract_file_sha "$1/hold.json")")" = true ]; }
_contract_change_restored_write() {
  jq -n --arg at "$(date '+%FT%T%z')" --arg d "$1" --arg h "$(contract_file_sha "$1/hold.json")" '{restored_at:$at, dest:$d, hold_sha256:$h}' > "$1/restored.json.tmp.$$" \
    && mv "$1/restored.json.tmp.$$" "$1/restored.json" || { rm -f "$1/restored.json.tmp.$$"; return 1; }
}
_contract_change_restore_done() { # 보관본 — 복원 완료를 표시하기 전 대조: ledger 그대로, 원장 = 보관 전 전체, 초안·기준 sha = 보관 때 지문(보관본에서 빠짐). 반환: 0 / 1(CONTRACT_CHANGE_DETAIL) / 2
  local d="$1" r="$1/hold.json" lines psha total jsha dsha bsha bad=""
  lines="$(jq -r '.ledger_lines' "$r")" && psha="$(jq -r '.ledger_prefix_sha256' "$r")" && total="$(jq -r '.journal_lines' "$r")" \
    && jsha="$(jq -r '.journal_sha256' "$r")" && dsha="$(jq -r '.draft_sha256' "$r")" && bsha="$(jq -r '.base_sha256 // ""' "$r")" || return 2
  [ "$(_contract_change_ledger)" = "$(jq -ncS --argjson l "$lines" --arg p "$psha" '{lines:$l, prefix_sha256:$p}')" ] || bad="$bad, ledger($CONTRACT_STATE — 보관 때 ${lines}줄)"
  if [ "$total" -gt "$lines" ]; then
    [ "$(contract_journal_lines)" = "$total" ] && [ "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" = "$jsha" ] || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 전 ${total}줄)"
  else
    [ "$(contract_journal_lines)" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha" || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 전 ${lines}줄)"
  fi
  # 기록의 MISSING 은 보관 때 그 경로에 파일이 없었다는 뜻이다 — 복원 뒤에도 없어야 한다(보관 뒤 생긴 초안·기준 sha 를 복원 결과로 받지 않는다)
  [ "$(_contract_change_file_sha "$CONTRACT_DRAFT")" = "$dsha" ] && [ ! -e "$d/contract-draft.toon" ] \
    || bad="$bad, 초안($CONTRACT_DRAFT — $( [ "$dsha" = MISSING ] && echo '보관 때 없었다' || echo "sha ${dsha:0:12}"))"
  case "$bsha" in
    "") bad="$bad, 기준 sha 지문(보관 기록에 없어 대조할 수 없다)";;
    *) [ "$(_contract_change_file_sha "$CONTRACT_DRAFT_BASE")" = "$bsha" ] && [ ! -e "$d/contract-draft.base" ] \
         || bad="$bad, 기준 sha($CONTRACT_DRAFT_BASE — $( [ "$bsha" = MISSING ] && echo '보관 때 없었다' || echo "sha ${bsha:0:12}"))";;
  esac
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="보관본($d)의 복원을 마치지 않고 멈춘다 — 복원한 상태가 보관 기록과 다르다: ${bad#, }. 복원 기록($CONTRACT_CHANGE_RESTORE_TXN)은 그대로다. 그 파일을 보관 때 상태로 되돌리면(보관 때 없던 파일은 사용자 확인 뒤 활성 경로 밖으로) 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 1; }
}
contract_change_restore_recover() { # G0: 끝나지 않은 복원을 기록대로 마저 한다. 반환은 contract_change_restore 와 같다
  local dest rc=0
  [ -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || return 0
  dest="$(_contract_change_json "$CONTRACT_CHANGE_RESTORE_TXN" '.dest | strings')" \
    || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관본 복원 기록($CONTRACT_CHANGE_RESTORE_TXN)이 보관본 경로를 가진 온전한 JSON 객체 하나가 아니다 — 어느 보관본의 복원인지 확정할 수 없어 멈춘다. 기록을 사용자와 확인한다"; return 1; }
  contract_change_restore "$dest" || rc=$?
  case "$rc" in
    0) CONTRACT_CHANGE_RESTORE_RECOVERED="$dest";;
    1) CONTRACT_CHANGE_DETAIL="끝나지 않은 보관본 복원($CONTRACT_CHANGE_RESTORE_TXN)을 마저 하지 못한다: $CONTRACT_CHANGE_DETAIL"; return 1;;
    *) return 2;;
  esac
}
