#!/usr/bin/env bash
# Parent-initiated product decisions: keep the question, reply and proposed
# inputs outside the live journal until a safe boundary and a validated plan.
# Called under the existing runner lock, never from an agent dispatch callback.
parent_decision_dir() { printf '%s/parent-decision' "$WORK_DIR"; }
parent_decision_file() { printf '%s/event.json' "$(parent_decision_dir)"; }
parent_decision_exists() { [ -e "$(parent_decision_file)" ] || [ -L "$(parent_decision_file)" ]; }
parent_decision_field() { jq -er "$1" "$(parent_decision_file)"; }
parent_decision_valid() {
  local f; f="$(parent_decision_file)"
  [ -f "$f" ] && [ ! -L "$f" ] &&
    jq -se 'length==1 and (.[0] | .version==1 and
       (.fingerprint|type=="string" and test("^[0-9a-f]{64}$")) and
       (.feature_id|type=="string" and length>0) and
       (.scope|IN("design","impl")) and (.question|type=="string" and test("\\S")) and
       (.state|IN("WAITING_USER","ANSWERED","PLANNED","PUBLISHING","APPLIED","CANCELLED")))' "$f" >/dev/null
}
parent_decision_open() {
  parent_decision_exists || return 1
  # Malformed records are stops, never permission to issue new work.
  parent_decision_valid || return 0
  case "$(parent_decision_field .state)" in APPLIED|CANCELLED) return 1;; *) return 0;; esac
}
parent_decision_guard() {
  parent_decision_finish_if_current || stop_need_user PARENT_DECISION_PENDING "부모 결정 완료 근거를 확인하지 못했다"
  parent_decision_open || return 0
  # An existing request can be consumed by its original role using all native
  # binding checks. Never mutate that request or the active journal here.
  if native_pending_present && [ "$(native_request_field .state)" != PREPARED ]; then return 0; fi
  local info
  info="$(parent_decision_field '{fingerprint,question,state,answer,plan_id}' 2>/dev/null)" || info="invalid parent decision record"
  if declare -F stop_need_user >/dev/null; then
    stop_need_user PARENT_DECISION_PENDING "등록된 제품 결정의 답과 영향 계획을 처리한 후 새 작업을 발행한다. $info"
  else
    jq -n --arg detail "$info" '{status:"PARENT_DECISION_PENDING",detail:$detail}' > "$WORK_DIR/state.json"
    echo "[STOP] PARENT_DECISION_PENDING — $info" >&2
    exit 2
  fi
}
parent_decision_base_current() {
  [ "$(parent_decision_field .base_contract)" = "$(_contract_change_file_sha "$CONTRACT_FILE")" ] &&
  [ "$(parent_decision_field .base_journal)" = "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" ] &&
  [ "$(parent_decision_field .base_state)" = "$(_contract_change_file_sha "$CONTRACT_STATE")" ]
}
parent_decision_set() { # jq filter [args]
  local f; f="$(parent_decision_file)"
  jq -e "$@" "$f" > "$f.tmp.$$" && mv "$f.tmp.$$" "$f"
}
# register: exact question and options, before presenting them to the user.
# answer: store exact response and create a prospective journal + editable draft.
# plan: only after no native request remains; use the existing impact planner.
# cancel: keep event evidence, no journal or contract changes.
parent_decision_submit() {
  local req="" rc=0
  # Serialize registration with a native request's PREPARED -> DISPATCHING
  # transition. The hook checks the event while holding the same request lock.
  if [ "$(jq -r '.operation // ""' "$1" 2>/dev/null)" = register ] && native_pending_present; then
    req="$(native_request_file)"
    [ -n "$req" ] && native_req_lock "$req" || { DECISION_RECORD_DETAIL="native 요청 락을 얻지 못했다"; return 2; }
  fi
  parent_decision_submit_locked "$1" || rc=$?
  [ -z "$req" ] || native_req_unlock "$req"
  return "$rc"
}
parent_decision_submit_locked() {
  local input="$1" d f op fid fp existing id now proposal rc=0
  d="$(parent_decision_dir)"; f="$(parent_decision_file)"
  DECISION_RECORD_DETAIL=""
  proposal="$(feature_contract canon "$input")" || return 2
  fid="$(jq -r .feature_id "$CONTRACT_FILE")"
  op="$(jq -r '.operation // ""' <<< "$proposal")"
  jq -e --arg fid "$fid" '.version==1 and .feature_id==$fid and .event.kind=="PARENT_QUESTION"
    and (.operation|IN("register","answer","plan","cancel","rebase"))' <<< "$proposal" >/dev/null ||
    { DECISION_RECORD_DETAIL="잘못된 부모 질문 이벤트 또는 피처"; return 2; }
  if [ "$op" = register ]; then
    jq -e 'keys==["event","feature_id","operation","options","question","scope","version"]
      and .event=={kind:"PARENT_QUESTION"} and (.scope|IN("design","impl"))
      and (.question|type=="string" and test("\\S") and (test("^<[^<>]*>$")|not))
      and (.options|type=="array" and all(.[];type=="string" and test("\\S")))' <<< "$proposal" >/dev/null ||
      { DECISION_RECORD_DETAIL="질문·scope·선택지 형식 오류"; return 2; }
    if parent_decision_open; then
      [ "$(parent_decision_field '.registration|tojson')" = "$(jq -c . <<< "$proposal")" ] ||
        { DECISION_RECORD_DETAIL="다른 열린 부모 질문이 있다. 같은 질문을 다시 등록하거나 기존 질문을 먼저 처리한다"; return 2; }
      DECISION_RECORD_DETAIL="이미 등록됨: $(parent_decision_field .fingerprint)"; return 0
    fi
    # The active contract and ledger must already be valid, with no direct
    # candidate tail or draft. A native result may be pending without mutating.
    [ ! -e "$CONTRACT_DRAFT" ] && [ ! -e "$CONTRACT_DRAFT_BASE" ] &&
      [ "$(contract_journal_lines)" = "$(contract_state_get '.journal.lines')" ] ||
      { DECISION_RECORD_DETAIL="기존 초안 또는 미처리 원장 후보를 먼저 해결한다"; return 2; }
    if [ -e "$d" ]; then
      parent_decision_valid || return 2
      mkdir -p "$WORK_DIR/parent-decision-history" &&
        mv "$d" "$WORK_DIR/parent-decision-history/$(parent_decision_field .fingerprint)" || return 1
    fi
    mkdir "$d" || return 1
    now="$(new_invocation_id)" || return 1
    fp="$(printf '%s\n%s\n%s\n' "$proposal" "$now" "$(_contract_change_file_sha "$CONTRACT_FILE")" | sha256_stdin)" || return 1
    jq -cn --argjson q "$proposal" --arg fp "$fp" --arg c "$(_contract_change_file_sha "$CONTRACT_FILE")" \
      --arg j "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" --arg s "$(_contract_change_file_sha "$CONTRACT_STATE")" \
      '$q | {version:1,feature_id,scope,question,options,registration:$q,fingerprint:$fp,state:"WAITING_USER",base_contract:$c,base_journal:$j,base_state:$s}' > "$f.tmp.$$" &&
      mv "$f.tmp.$$" "$f" || return 1
    DECISION_RECORD_DETAIL="등록됨: $fp — 이 fingerprint의 질문만 전달"
    return 0
  fi
  parent_decision_valid && parent_decision_open &&
    [ "$(jq -r '.event.fingerprint // ""' <<< "$proposal")" = "$(parent_decision_field .fingerprint)" ] ||
    { DECISION_RECORD_DETAIL="부모 질문 fingerprint가 열린 이벤트와 다르다"; return 2; }
  case "$op" in
    cancel)
      jq -e 'keys==["event","feature_id","operation","version"] and (.event|keys)==["fingerprint","kind"]' <<< "$proposal" >/dev/null || return 2
      if [ "$(parent_decision_field .state)" = PUBLISHING ]; then
        parent_decision_base_current && [ ! -e "$CONTRACT_DRAFT" ] && [ ! -e "$CONTRACT_DRAFT_BASE" ] && [ ! -e "$CONTRACT_CHANGE_TXN" ] ||
          { DECISION_RECORD_DETAIL="이미 적용을 시작한 후보는 기존 계약 변경 복구·보관 절차를 먼저 따른다"; return 2; }
      fi
      parent_decision_set '.state="CANCELLED"' || return 1
      DECISION_RECORD_DETAIL="질문 취소, 정본·원장·native 요청 불변";;
    answer)
      jq -e 'keys==["answer","event","feature_id","operation","version"] and (.event|keys)==["fingerprint","kind"]
        and (.answer|type=="string" and test("\\S") and (gsub("^\\s+|\\s+$";"")|test("^<[^<>]*>$")|not))' <<< "$proposal" >/dev/null ||
        { DECISION_RECORD_DETAIL="실제 답 원문이 필요하다"; return 2; }
      if [ "$(parent_decision_field .state)" != WAITING_USER ]; then
        jq -e --argjson a "$proposal" '.answer==$a.answer' "$f" >/dev/null ||
          { DECISION_RECORD_DETAIL="기존 응답이 있다. 변경된 답은 기존 질문을 취소하고 새 질문으로 명시한다"; return 2; }
        DECISION_RECORD_DETAIL="이미 기록된 후보 답: $d"; return 0
      fi
      # Always preserve the received answer, even when an old contract
      # changed while the question was open; planning will require a rebase.
      parent_decision_set --argjson a "$proposal" '.answer=$a.answer | .state="ANSWERED"' || return 1
      DECISION_RECORD_DETAIL="답 원문 후보 저장: $d — 아직 원장에 기록하지 않았다";;
    rebase)
      jq -e 'keys==["event","feature_id","operation","version"] and (.event|keys)==["fingerprint","kind"]' <<< "$proposal" >/dev/null || return 2
      case "$(parent_decision_field .state)" in ANSWERED|PLANNED|PUBLISHING) ;; *) return 2;; esac
      ! native_pending_present && [ ! -e "$CONTRACT_DRAFT" ] && [ ! -e "$CONTRACT_DRAFT_BASE" ] &&
        [ ! -e "$CONTRACT_CHANGE_TXN" ] && [ "$(contract_journal_lines)" = "$(contract_state_get '.journal.lines')" ] ||
        { DECISION_RECORD_DETAIL="현재 계약·요청이 안정된 뒤 같은 답의 근거를 재계획한다"; return 2; }
      # Preserve abandoned candidate artifacts; don't transfer an old approval.
      local history
      history="$(mktemp -d "$d/rebase.XXXXXXXX")" || return 1
      cp "$f" "$history/event.json" || return 1
      local candidate
      for candidate in journal.jsonl draft.toon draft.base; do
        [ ! -e "$d/$candidate" ] || mv "$d/$candidate" "$history/$candidate" || return 1
      done
      parent_decision_set --arg c "$(_contract_change_file_sha "$CONTRACT_FILE")"         --arg j "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" --arg st "$(_contract_change_file_sha "$CONTRACT_STATE")"         '.base_contract=$c | .base_journal=$j | .base_state=$st | .state="ANSWERED"
        | del(.decision_id,.candidate_recorded_at,.candidate_journal_sha,.plan_id,.draft_sha,.publish_mode)' || return 1
      DECISION_RECORD_DETAIL="질문·답 원문 보존, 새로운 계약에 대해 영향 계획을 다시 만든다";;
    plan)
      parent_decision_prepare_plan "$proposal" || return $?;;
  esac
}

parent_decision_stage_inputs() {
  local d f n id stamp jqsha
  d="$(parent_decision_dir)"; f="$(parent_decision_file)"
  parent_decision_base_current ||
    { DECISION_RECORD_DETAIL="질문 등록 뒤 정본 또는 원장이 변경됨. 답은 보존하고 현재 계약에 대해 질문의 근거를 다시 대조한다"; return 2; }
  if [ -n "$(parent_decision_field '.candidate_journal_sha // empty' 2>/dev/null || true)" ]; then
    [ "$(parent_decision_field .candidate_journal_sha)" = "$(_contract_change_file_sha "$d/journal.jsonl")" ] &&
      [ -f "$d/draft.toon" ] && [ -f "$d/draft.base" ] ||
      { DECISION_RECORD_DETAIL="후보 원장 또는 초안 입력이 변경·유실됐다"; return 2; }
    return 0
  fi
  # Fix the new ledger id and timestamp before writing candidate artifacts.
  # An interrupted preparation reconstructs the same bytes, never another UD.
  if [ -f "$DECISIONS_JOURNAL" ]; then cp "$DECISIONS_JOURNAL" "$d/journal.tmp.$$"; else : > "$d/journal.tmp.$$"; fi || return 1
  n="$(jq -rs '[.[] | select(.type=="USER_DECISION") | .id | ltrimstr("UD-") | tonumber] | max // 0' "$d/journal.tmp.$$")" || return 1
  id="$(printf 'UD-%03d' "$((n+1))")"
  if [ -n "$(parent_decision_field '.decision_id // empty' 2>/dev/null || true)" ]; then
    [ "$(parent_decision_field .decision_id)" = "$id" ] || return 2
    stamp="$(parent_decision_field .candidate_recorded_at)" || return 2
  else
    stamp="$(date '+%FT%T%z')"
    parent_decision_set --arg id "$id" --arg at "$stamp" '.decision_id=$id | .candidate_recorded_at=$at' || return 1
  fi
  jq -c --arg id "$id" --arg now "$stamp" '{type:"USER_DECISION",id:$id,scope,question,answer,source:{kind:"ASK_USER_QUESTION"},recorded_at:$now}
      + (if (.options|length)>0 then {options} else {} end)' "$f" >> "$d/journal.tmp.$$" || return 1
  feature_contract journal --view all --ledger-lines "$(contract_state_get '.journal.lines')"     --ledger-sha "$(contract_state_get '.journal.prefix_sha256')" "$d/journal.tmp.$$" >/dev/null ||
    { DECISION_RECORD_DETAIL="후보 원장이 기존 검사에서 거부됐다"; return 2; }
  jqsha="$(_contract_change_file_sha "$d/journal.tmp.$$")"
  if [ -e "$d/journal.jsonl" ]; then
    cmp -s "$d/journal.tmp.$$" "$d/journal.jsonl" || return 2
    rm "$d/journal.tmp.$$" || return 1
  else mv "$d/journal.tmp.$$" "$d/journal.jsonl" || return 1; fi
  [ -f "$d/draft.toon" ] || { feature_contract encode "$CONTRACT_FILE" > "$d/draft.tmp.$$" && mv "$d/draft.tmp.$$" "$d/draft.toon"; } || return 1
  [ -f "$d/draft.base" ] || { contract_file_sha "$CONTRACT_FILE" > "$d/base.tmp.$$" && mv "$d/base.tmp.$$" "$d/draft.base"; } || return 1
  [ "$(cat "$d/draft.base")" = "$(contract_file_sha "$CONTRACT_FILE")" ] || return 2
  parent_decision_set --arg sha "$jqsha" '.candidate_journal_sha=$sha'
}
parent_decision_plan_calc() {
  local d; d="$(parent_decision_dir)"
  local DECISIONS_JOURNAL="$d/journal.jsonl" CONTRACT_DRAFT="$d/draft.toon" CONTRACT_DRAFT_BASE="$d/draft.base"
  contract_change_plan include
}
parent_decision_prepare_plan() {
  local proposal="$1" d id verdict rc=0
  d="$(parent_decision_dir)"
  jq -e 'keys==["event","feature_id","operation","version"] and (.event|keys)==["fingerprint","kind"]' <<< "$proposal" >/dev/null || return 2
  case "$(parent_decision_field .state)" in ANSWERED|PLANNED) ;; *) DECISION_RECORD_DETAIL="답이 없거나 이미 적용 중"; return 2;; esac
  # No pending request can be discarded by staging this question. Consume its
  # exact result under the old contract, or use the existing approved recovery.
  if native_pending_present && [ "$(native_request_field .state)" != PREPARED ]; then
    DECISION_RECORD_DETAIL="native 요청이 남았다. 답 후보는 보존했고 아직 계획을 적용하지 않았다. 기존 요청의 유효 결과를 먼저 수용한다"; return 2
  fi
  parent_decision_stage_inputs || return $?
  id="$(parent_decision_field .decision_id)"
  if ! feature_contract decode "$d/draft.toon" | jq -e --arg id "$id" 'any(.. | objects; (.user_decision_refs // []) | index($id)!=null)' >/dev/null; then
    DECISION_RECORD_DETAIL="후보 초안 $d/draft.toon 에 실제 답 $id 및 직접 영향 레코드를 정합화한다. 정본·원장 불변"; return 2
  fi
  local contradictions
  contradictions="$(feature_contract decode "$d/draft.toon" |
    jq -ce -L "$FEATURE_SKILL_DIR/scripts/lib/state/decision" --slurpfile event "$(parent_decision_file)" --slurpfile ledger "$d/journal.jsonl"       -f "$FEATURE_SKILL_DIR/scripts/lib/state/decision/parent-check.jq")" ||
    { DECISION_RECORD_DETAIL="후보 정책 정합 검사 실패"; return 2; }
  [ "$contradictions" = '[]' ] ||
    { DECISION_RECORD_DETAIL="후보에 모순된 계약·검사 근거가 남았다: $contradictions — 원문 답을 바꾸지 않고 영향을 정합화한다"; return 2; }
  parent_decision_plan_calc || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  verdict="$(jq -r .verdict "$CONTRACT_CHANGE_PLAN")"
  case "$verdict" in SAFE|APPROVAL_REQUIRED|UNKNOWN) ;; *)
    DECISION_RECORD_DETAIL="후보 계획 거부: $verdict. 원장·정본 불변"; contract_change_plan_drop; return 2;; esac
  id="$(jq -r .plan_id "$CONTRACT_CHANGE_PLAN")"
  contract_change_plan_keep &&
    parent_decision_set --arg id "$id" --arg sha "$(_contract_change_file_sha "$d/draft.toon")" '.state="PLANNED" | .plan_id=$id | .draft_sha=$sha' || return 1
  DECISION_RECORD_DETAIL="$(contract_change_plan_text "$CONTRACT_CHANGE_PLAN")"
  if [ "$verdict" = SAFE ]; then
    parent_decision_publish "$id" safe || return 2
    DECISION_RECORD_DETAIL="$DECISION_RECORD_DETAIL — 기존 승인 정책의 안전한 후보를 준비했다. 일반 실행이 정본·원장 검사를 거쳐 수용한다."
  fi
}

# Exact candidate publication. An already approved plan may be retried only
# with the same bytes and current impact; promotion is idempotent. The
# existing contract-change transaction still takes the one-shot approval and
# owns canonical acceptance, ledger advancement and all recovery checks.
parent_decision_publish() { # plan-id, safe|approved
  local want="$1" mode="$2" d id verdict rc=0 flag
  d="$(parent_decision_dir)"
  [ "$(parent_decision_field .plan_id)" = "$want" ] &&
    [ "$(parent_decision_field .draft_sha)" = "$(_contract_change_file_sha "$d/draft.toon")" ] &&
    [ "$(parent_decision_field .candidate_journal_sha)" = "$(_contract_change_file_sha "$d/journal.jsonl")" ] &&
    [ "$(parent_decision_field .base_contract)" = "$(_contract_change_file_sha "$CONTRACT_FILE")" ] &&
    [ "$(parent_decision_field .base_state)" = "$(_contract_change_file_sha "$CONTRACT_STATE")" ] &&
    { ! native_pending_present || [ "$(native_request_field .state)" = PREPARED ]; } ||
    { CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="부모 결정의 후보·기준 계약·native 상태가 달라졌다"; return 1; }
  parent_decision_plan_calc || rc=$?
  [ "$rc" = 0 ] || return 2
  id="$(jq -r .plan_id "$CONTRACT_CHANGE_PLAN")"
  verdict="$(jq -r .verdict "$CONTRACT_CHANGE_PLAN")"
  [ "$id" = "$want" ] && [ "$(_contract_change_plan_sha "$CONTRACT_CHANGE_DIR/plans/$want.json")" = "$want" ] ||
    { CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="부모 결정 영향 계획이 달라졌다. 새 계획을 확인한다"; contract_change_plan_drop; return 1; }
  contract_change_plan_drop
  if [ "$mode" = safe ]; then
    [ "$verdict" = SAFE ] || return 1
  else
    flag="$LAUNCH_ROOT/.claude/ALLOW_CONTRACT_CHANGE"
    [ "$verdict" = APPROVAL_REQUIRED ] || [ "$verdict" = UNKNOWN ] || return 1
    if ! { [ -f "$flag" ] && [ ! -L "$flag" ] && cmp -s "$flag" <(printf '%s\n' "$want"); } && ! parent_decision_approval_receipt "$want"; then
      CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_APPROVAL_REQUIRED
      CONTRACT_CHANGE_DETAIL="정확한 부모 결정 계획 $want 의 사용자 승인 표식이 없다. 후보만 보존했다"
      return 1
    fi
  fi
  [ ! -L "$DECISIONS_JOURNAL" ] && [ ! -L "$CONTRACT_DRAFT" ] && [ ! -L "$CONTRACT_DRAFT_BASE" ] &&
    { [ "$(parent_decision_field .base_journal)" = "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" ] || cmp -s "$d/journal.jsonl" "$DECISIONS_JOURNAL"; } &&
    { [ ! -e "$CONTRACT_DRAFT" ] || cmp -s "$d/draft.toon" "$CONTRACT_DRAFT"; } &&
    { [ ! -e "$CONTRACT_DRAFT_BASE" ] || cmp -s "$d/draft.base" "$CONTRACT_DRAFT_BASE"; } ||
    { CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="기존 원장이나 초안 후보가 다르다. 덮어쓰지 않았다"; return 1; }
  parent_decision_set --arg mode "$mode" '.state="PUBLISHING" | .publish_mode=$mode' || return 2
  if ! cmp -s "$d/journal.jsonl" "$DECISIONS_JOURNAL"; then
    cp "$d/journal.jsonl" "$DECISIONS_JOURNAL.parent.tmp.$$" && mv "$DECISIONS_JOURNAL.parent.tmp.$$" "$DECISIONS_JOURNAL" || return 2
  fi
  [ -e "$CONTRACT_DRAFT_BASE" ] || { cp "$d/draft.base" "$CONTRACT_DRAFT_BASE.parent.tmp.$$" && mv "$CONTRACT_DRAFT_BASE.parent.tmp.$$" "$CONTRACT_DRAFT_BASE"; } || return 2
  [ -e "$CONTRACT_DRAFT" ] || { cp "$d/draft.toon" "$CONTRACT_DRAFT.parent.tmp.$$" && mv "$CONTRACT_DRAFT.parent.tmp.$$" "$CONTRACT_DRAFT"; } || return 2
}
parent_decision_finish_if_current() {
  parent_decision_valid && [ "$(parent_decision_field .state)" = PUBLISHING ] || return 0
  local id plan cand
  id="$(parent_decision_field .plan_id)"; plan="$CONTRACT_CHANGE_DIR/plans/$id.json"
  [ -f "$plan" ] || plan="$CONTRACT_CHANGE_DIR/applied/$id/plan.json"
  [ -f "$plan" ] && [ "$(_contract_change_plan_sha "$plan")" = "$id" ] || return 1
  cand="$(jq -r .binding.candidate_canonical_sha256 "$plan")"
  if [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$cand" ] &&
    [ "$(contract_state_get '.canonical_sha256')" = "$cand" ] &&
    [ "$(contract_state_get '.journal.prefix_sha256')" = "$(parent_decision_field .candidate_journal_sha)" ]; then
    parent_decision_set '.state="APPLIED"'
  fi
}


# Recover the existing one-shot approval only for the same published candidate
# whose exact impact has just been rechecked. No fabricated flag or new vote.
parent_decision_approval_receipt() {
  local want="$1" receipt
  parent_decision_valid &&
    [ "$(parent_decision_field .state)" = PUBLISHING ] &&
    [ "$(parent_decision_field .publish_mode)" = approved ] &&
    [ "$(parent_decision_field .plan_id)" = "$want" ] || return 1
  for receipt in "$CONTRACT_CHANGE_DIR"/approval-receipts/consumed.*/approval; do
    [ -f "$receipt" ] && [ ! -L "$receipt" ] && [ ! -L "$(dirname "$receipt")" ] &&
      cmp -s "$receipt" <(printf '%s\n' "$want") && return 0
  done
  return 1
}
