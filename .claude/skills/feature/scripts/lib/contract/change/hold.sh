#!/usr/bin/env bash
# 활성 계약 변경 후보를 원장 기준선 밖에 보관한다.

_contract_change_hold_rec_ok() { # 보관 기록 파일 — 판정에 쓰는 필드를 그 형식대로 가진 객체 하나인가(기준 sha 지문이 없는 기록은 복원이 따로 거부한다)
  [ "$(_contract_change_json "$1" "$_CC_JQ_DEFS"'
      (.dest | type) == "string" and (.ledger_lines | type) == "number" and (.journal_lines | type) == "number" and (.ledger_prefix_sha256 | sha)
      and (.journal_sha256 | fp) and (.draft_sha256 | fp) and (.base_sha256 == null or (.base_sha256 | fp))')" = true ]
}

# 변경 후보를 활성 경로 밖으로 보관한다(--contract-change-hold): 초안·기준 sha 와, ledger 뒤에 붙은 원장 줄(아직 동기화되지 않은 후보)을 contract-change/held/<시각>/ 로 옮긴다.
#   차단(BLOCKED)된 후보를 거둬 처리 중인 요청의 결과를 지금 계약으로 처리할 수 있게 한다. ledger 앞부분은 건드리지 않는다(append-only). 되돌리려면 보관한 초안을
#   제자리로 옮기고 보관한 원장 줄을 원장 끝에 다시 붙인다.
#   복구 가능한 순서: 사본(원장 끝 줄·초안) → 기록(hold.json: 원장 전체 지문·초안 지문·기준 sha 지문) → 원장 줄 사본 재작성·대조 → 원장 절단 → 초안 이동 → 완료 대조 → 기록 보관. 중단되면 다음 실행(G0)이 기록대로 마저 한다.
# 반환: 0 / 1 보관할 후보 없음·원장 앞부분 변경·마저 할 수 없는 보관(CONTRACT_CHANGE_DETAIL — 마지막은 보관 기록이 남는다) / 2 오류
CONTRACT_CHANGE_HOLD_TXN="$WORK_DIR/contract-change/hold.json"
contract_change_hold() {
  local lines sha now dest tail_n=0 total=0 jsha=MISSING dsha=MISSING bsha=MISSING
  [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관 기록($CONTRACT_CHANGE_HOLD_TXN)이 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  lines="$(contract_state_get '.journal.lines')" && sha="$(contract_state_get '.journal.prefix_sha256')" || return 2
  if [ -f "$DECISIONS_JOURNAL" ]; then
    _contract_change_prefix_is "$lines" "$sha" \
      || { CONTRACT_CHANGE_DETAIL="원장의 기록된 앞부분이 ledger 와 다르다 — 보관하지 않았다(DECISION_JOURNAL_TAMPERED 절차가 먼저다)"; return 1; }
    total="$(contract_journal_lines)"; tail_n=$(( total - lines )); jsha="$(sha256_stdin < "$DECISIONS_JOURNAL")"
  fi
  [ -f "$CONTRACT_DRAFT" ] || [ "$tail_n" -gt 0 ] || { CONTRACT_CHANGE_DETAIL="보관할 변경 후보(초안·ledger 뒤 원장 줄)가 없다"; return 1; }
  # 끝난 보관은 활성 경로에 초안·기준 sha 가 없어야 한다(바로 복원할 수 있게) — 초안 없이 남은 기준 sha 는 옮길 단위가 아니라 보관을 끝낼 수 없다
  [ -f "$CONTRACT_DRAFT" ] || [ ! -e "$CONTRACT_DRAFT_BASE" ] || { CONTRACT_CHANGE_DETAIL="초안 없이 기준 sha($CONTRACT_DRAFT_BASE)만 있다 — 보관하지 않았다(아무것도 바꾸지 않았다). 기준 sha 만 남은 까닭을 사용자와 확인한다"; return 1; }
  now="$(date '+%Y%m%d-%H%M%S')"; dest="$CONTRACT_CHANGE_DIR/held/$now"
  [ ! -e "$dest" ] || dest="$dest-$$"
  mkdir -p "$dest" || return 2
  [ "$tail_n" -le 0 ] || tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" > "$dest/decisions.tail.jsonl" || return 2
  if [ -f "$CONTRACT_DRAFT" ]; then
    dsha="$(sha256_stdin < "$CONTRACT_DRAFT")" && cp "$CONTRACT_DRAFT" "$dest/contract-draft.toon" && [ "$(_contract_change_file_sha "$dest/contract-draft.toon")" = "$dsha" ] || return 2
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || { bsha="$(sha256_stdin < "$CONTRACT_DRAFT_BASE")" && cp "$CONTRACT_DRAFT_BASE" "$dest/contract-draft.base" \
      && [ "$(_contract_change_file_sha "$dest/contract-draft.base")" = "$bsha" ]; } || return 2
  fi
  jq -n --arg d "$dest" --argjson l "$lines" --arg p "$sha" --argjson t "$total" --arg j "$jsha" --arg ds "$dsha" --arg bs "$bsha" --arg at "$(date '+%FT%T%z')" \
    '{version:1, dest:$d, ledger_lines:$l, ledger_prefix_sha256:$p, journal_lines:$t, journal_sha256:$j, draft_sha256:$ds, base_sha256:$bs, started_at:$at}' > "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" \
    && _contract_change_hold_rec_ok "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" && mv "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" "$CONTRACT_CHANGE_HOLD_TXN" \
    || { rm -f "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$"; CONTRACT_CHANGE_DETAIL="보관 기록을 복구가 받는 형식으로 쓰지 못했다(지문 계산 실패 등) — 보관을 시작하지 않았다(활성 경로 불변, 사본: $dest)"; return 2; }
  _contract_change_fault after-hold-record
  contract_change_hold_finish
}
contract_change_hold_finish() { # 보관 기록의 남은 단계(멱등). 반환: 0 / 1 원장·보관본이 기록과 달라 마저 할 수 없음(CONTRACT_CHANGE_DETAIL, 기록 유지) / 2 오류
  local dest lines psha total jsha dsha bsha cur moved="" tail_f trunc=0 bad="" df bf
  _contract_change_hold_rec_ok "$CONTRACT_CHANGE_HOLD_TXN" || { CONTRACT_CHANGE_DETAIL="보관 기록($CONTRACT_CHANGE_HOLD_TXN)이 온전한 JSON 객체 하나가 아니거나 판정에 쓰는 필드의 형식이 다르다 — 기록만으로 마저 할 수 없어 멈춘다. 기록을 사용자와 확인한다(자동 원복·모델 호출 없음)"; return 1; }
  dest="$(jq -r '.dest' "$CONTRACT_CHANGE_HOLD_TXN")" && lines="$(jq -r '.ledger_lines' "$CONTRACT_CHANGE_HOLD_TXN")" && psha="$(jq -r '.ledger_prefix_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" \
    && total="$(jq -r '.journal_lines' "$CONTRACT_CHANGE_HOLD_TXN")" && jsha="$(jq -r '.journal_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" && dsha="$(jq -r '.draft_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" \
    && bsha="$(jq -r '.base_sha256 // ""' "$CONTRACT_CHANGE_HOLD_TXN")" || return 2
  _contract_change_prefix_is "$lines" "$psha" \
    || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장이 기록 때와 다르다. 앞 ${lines}줄의 지문과 줄바꿈을 확인한 뒤 다시 실행한다"; return 1; }
  tail_f="$dest/decisions.tail.jsonl"
  if [ "$total" -gt "$lines" ]; then
    cur="$(contract_journal_lines)"
    if [ "$cur" = "$total" ] && [ "$(sha256_stdin < "$DECISIONS_JOURNAL")" = "$jsha" ]; then
      # 자른 원장 끝은 보관본 사본에만 남는다 — 중단 사이에 사본이 없어지거나 바뀌었을 수 있으니 자르기 전에 온전한 원장에서 다시 뜬다
      mkdir -p "$dest" && tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" > "$tail_f.tmp.$$" || { rm -f "$tail_f.tmp.$$"; return 2; }
      [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f.tmp.$$"; } | sha256_stdin)" = "$jsha" ] && mv "$tail_f.tmp.$$" "$tail_f" \
        || { rm -f "$tail_f.tmp.$$"; CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장 줄 사본을 원장에서 다시 떠 대조하지 못했다 — 원장을 자르지 않고 멈춘다"; return 1; }
      trunc=1
    elif [ "$cur" != "$lines" ] || ! _contract_change_prefix_is "$lines" "$psha"; then
      CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장이 기록 때(${total}줄)와도, 절단 뒤(${lines}줄)와도 다르다 — 원장 줄을 잃지 않도록 멈춘다. 보관 사본: $dest"
      return 1
    fi
    if [ ! -f "$tail_f" ] || [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f"; } | sha256_stdin)" != "$jsha" ]; then
      if [ "$trunc" = 1 ]; then CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장 줄 사본($tail_f)을 원장과 맞추지 못했다 — 원장을 자르지 않고 멈춘다"
      else CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장은 이미 잘렸는데 원장 줄 사본($tail_f)이 없거나 보관 기록과 다르다 — 보관을 마치지 않고 멈춘다. 잘린 원장 끝 $(( total - lines ))줄을 되찾아 그 경로에 두면 다음 실행이 마저 한다"; fi
      return 1
    fi
    # 자른 원장은 ledger 의 앞 줄 그대로일 때만 바꾼다 — 읽기가 끊긴 절단이 ledger 앞부분까지 잃지 않게
    [ "$trunc" = 0 ] || { _contract_change_journal_prefix "$lines" > "$DECISIONS_JOURNAL.tmp.$$" && [ "$(sha256_stdin < "$DECISIONS_JOURNAL.tmp.$$")" = "$psha" ] \
      && mv "$DECISIONS_JOURNAL.tmp.$$" "$DECISIONS_JOURNAL"; } || { rm -f "$DECISIONS_JOURNAL.tmp.$$"; return 2; }
    moved="원장 끝 $(( total - lines ))줄 → $tail_f"
  fi
  _contract_change_fault after-hold-truncate
  if [ "$dsha" != MISSING ] && [ -f "$CONTRACT_DRAFT" ] && [ "$(sha256_stdin < "$CONTRACT_DRAFT")" = "$dsha" ]; then
    mv "$CONTRACT_DRAFT" "$dest/contract-draft.toon" || return 2
    _contract_change_fault after-hold-draft
  fi
  # 초안 이동 직후 중단돼도 기준 파일까지 보관한다. 새 초안이나 보관 때와 다른 기준 파일은 건드리지 않는다(보관본 사본이 없어져도 기록한 지문으로 가린다).
  if [ "$dsha" != MISSING ] && [ ! -e "$CONTRACT_DRAFT" ] && [ -f "$CONTRACT_DRAFT_BASE" ] \
      && [ "$(contract_file_sha "$dest/contract-draft.toon")" = "$dsha" ] && [ "$(contract_file_sha "$CONTRACT_DRAFT_BASE")" = "$bsha" ]; then
    mv "$CONTRACT_DRAFT_BASE" "$dest/contract-draft.base" || return 2
    _contract_change_fault after-hold-base
  fi
  local here
  here="$(pwd -P)"   # 안내 명령은 어느 디렉터리에서 실행해도 같은 보관본을 가리키게 절대 경로로 쓴다(러너의 작업 디렉터리 = 피처 worktree)
  case "$dest" in /*) ;; *) dest="$here/$dest";; esac
  # 완료 대조: 단계마다 '이미 했다'와 '할 수 없었다'가 같아 보인다. 기록을 옮기면 끝난 보관이므로, 그 전에 ledger·원장(보관한 후보의 모양과 무관하게 ledger 의 줄 그대로)·
  #   보관본 전체·활성 경로(보관한 모양과 무관하게 초안·기준 sha 가 없다 — 결정만 보관했어도)를 기록의 지문과 맞춘다. 끝난 보관은 바로 복원할 수 있어야 한다.
  #   기록의 MISSING 은 대조를 건너뛰라는 뜻이 아니라 그 경로에 파일이 없어야 한다는 뜻이다
  tail_f="$dest/decisions.tail.jsonl"; df="$dest/contract-draft.toon"; bf="$dest/contract-draft.base"
  [ "$(_contract_change_ledger)" = "$(jq -ncS --argjson l "$lines" --arg p "$psha" '{lines:$l, prefix_sha256:$p}')" ] || bad="$bad, ledger($CONTRACT_STATE — 보관 때 ${lines}줄 그대로여야 한다)"
  [ "$(contract_journal_lines)" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha" \
    || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 뒤에는 ledger 의 앞 ${lines}줄 그대로여야 한다)"
  if [ "$total" -gt "$lines" ]; then
    [ -f "$tail_f" ] && [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f"; } | sha256_stdin)" = "$jsha" ] || bad="$bad, 원장 줄 사본($tail_f — 끝 $(( total - lines ))줄)"
  else
    [ ! -e "$tail_f" ] || bad="$bad, 기록에 없는 원장 줄 사본($tail_f)"
  fi
  [ "$(_contract_change_file_sha "$df")" = "$dsha" ] || bad="$bad, 초안($df — $( [ "$dsha" = MISSING ] && echo '보관 기록에 없다' || echo "sha $dsha"))"
  case "$bsha" in
    "") bad="$bad, 기준 sha 지문(기록에 없어 대조할 수 없다)";;
    *) [ "$(_contract_change_file_sha "$bf")" = "$bsha" ] || bad="$bad, 기준 sha($bf — $( [ "$bsha" = MISSING ] && echo '보관 기록에 없다' || echo "sha $bsha"))";;
  esac
  [ ! -e "$CONTRACT_DRAFT" ] || bad="$bad, 활성 초안($CONTRACT_DRAFT — 보관한 초안$( [ "$dsha" = MISSING ] || printf '(sha %s)' "${dsha:0:12}")이 아니라 옮기지 않았다)"
  [ ! -e "$CONTRACT_DRAFT_BASE" ] || bad="$bad, 활성 기준 sha($CONTRACT_DRAFT_BASE — 보관한 기준 sha 가 아니라 옮기지 않았다)"
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)을 마치지 않고 멈춘다 — 보관본·활성 경로가 기록과 다르다: ${bad#, }. 이대로 끝내면 복원할 수 없는 보관본이 된다. 없어지거나 바뀐 파일은 보관 때 내용으로 되돌리고, 보관 뒤 생긴 파일(초안·기준 sha)은 사용자 확인 뒤 활성 경로 밖으로 옮기면 다음 실행이 마저 한다(보관 기록 유지, 자동 원복·모델 호출 없음)"; return 1; }
  [ "$dsha" = MISSING ] || moved="${moved:+$moved, }초안 → $dest/contract-draft.toon$([ ! -f "$dest/contract-draft.base" ] || printf ', 기준 sha → %s' "$dest/contract-draft.base")"
  mv "$CONTRACT_CHANGE_HOLD_TXN" "$dest/hold.json" || return 2
  CONTRACT_CHANGE_DETAIL="변경 후보를 보관했다: $moved. 정본·ledger·체크포인트·요청은 그대로다. 되돌리려면(사용자 확인 뒤, 파일을 손으로 옮기거나 원장에 붙이지 않는다): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-change-restore '$dest' — 보관 뒤 새 초안·원장 줄·ledger 변경이 있으면 아무것도 바꾸지 않고 거부한다(그때는 보관본의 변경을 지금 초안·결정으로 새로 옮긴다). 그 뒤 일반 실행이나 --contract-impact 로 다시 계획한다"
}
contract_change_hold_recover() { [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || contract_change_hold_finish; }
