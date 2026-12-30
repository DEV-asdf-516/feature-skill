#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/contract-change-txn.sh
# 승인된 계약 변경의 적용 트랜잭션 — 승인 결속·적용·마무리·재확정 기록·롤백·중단 복구
# contract-change.sh 가 source 한다(함수 정의와 경로·결과 전역의 초기값만). 직접 실행하지 않는다.
# =============================================================

# ---------- 적용 트랜잭션 ----------
# 결정론적 중단 주입(회귀 테스트 전용): FEATURE_CONTRACT_CHANGE_FAULT=<지점> 이면 그 지점에서 exit 97 — 신호·강제 종료와 같은 '기록만 남은' 상태를 만든다
_contract_change_fault() { [ "${FEATURE_CONTRACT_CHANGE_FAULT:-}" != "$1" ] || exit 97; }
_contract_change_txn_set() { # jq-filter [args…]
  local f="$1" t="$CONTRACT_CHANGE_TXN.tmp.$$"; shift
  jq "$@" --arg now "$(date '+%FT%T%z')" "$f | .updated_at = \$now" "$CONTRACT_CHANGE_TXN" > "$t" && _contract_change_txn_ok "$t" && _contract_change_txn_plan_ok "$t" && mv "$t" "$CONTRACT_CHANGE_TXN" || { rm -f "$t"; return 1; }
}
# 요청을 바꾸는 쪽은 활성 pending 을 따라가지 않는다 — 기록에 고정한 요청 경로를 쓰고, pending 이 바로 그 요청·그 경로를 가리킬 때만 바꾼다(락 밖과 안에서 모두 본다).
#   같은 ID 의 다른 파일이나 뒤에 쓰레기가 붙은 포인터를 따라 요청을 바꾼 뒤에야 완료 대조에서 멈추지 않게
_contract_change_pending_is() { [ "$(_contract_change_json "$(native_pending_file)" '.request_id + "|" + .request_path')" = "$1|$2" ]; }   # request-id request-path
_contract_change_request_path_ok() { # request-id path — 이 피처의 native 요청 디렉터리 안의 <request-id>.json 인가(발행 경로 규약. 디렉터리는 물리 경로로 비교)
  local d
  [ -n "$1" ] && [ "${2##*/}" = "$1.json" ] || return 1
  d="$(cd "${2%/*}" 2>/dev/null && pwd -P)" && [ "$d" = "$(cd "$(native_dir)/requests" 2>/dev/null && pwd -P)" ]
}
_contract_change_pending_detail() { # request-id request-path
  CONTRACT_CHANGE_DETAIL="pending native 요청 포인터($(native_pending_file))가 요청 $1 의 고정 경로($2)를 가리키는 온전한 JSON 객체 하나가 아니다(지금 $(_contract_change_json "$(native_pending_file)" '(.request_id // "없음") + " → " + (.request_path // "없음")' || echo '없거나 온전한 객체 아님')) — 요청과 pending 을 바꾸지 않았다"
}
# native 요청 state 를 기대값에서만 바꾼다(dispatch 훅과 같은 요청 락) — 0 바뀜 / 1 대상·기대 state 아님(CONTRACT_CHANGE_DETAIL) / 2 오류
_contract_change_request_cas() { # request-id request-path from-state to-state plan-id
  local req="$2" cur rc=0
  _contract_change_pending_is "$1" "$req" || { _contract_change_pending_detail "$1" "$req"; return 1; }
  native_req_lock "$req" || { CONTRACT_CHANGE_DETAIL="native 요청 락($req.lock)을 얻지 못했다 — dispatch 와 겹친다"; return 1; }
  cur="$(_contract_change_json "$req" '.request_id + "|" + .state')"; case "$cur" in "$1|"*) cur="${cur#"$1|"}";; *) cur="읽을 수 없음(이 요청의 온전한 객체가 아니다)";; esac
  if ! _contract_change_pending_is "$1" "$req"; then
    _contract_change_pending_detail "$1" "$req"; rc=1
  elif [ "$cur" != "$3" ]; then
    CONTRACT_CHANGE_DETAIL="native 요청 $1($req)의 state 가 $cur 다(기대 $3) — 계획 이후 dispatch·결과 수용이 일어났다"; rc=1
  else
    jq --arg to "$4" --arg plan "$5" --arg now "$(date '+%FT%T%z')" --arg from "$3" \
      '.state = $to | .contract_change = ((.contract_change // []) + [{plan_id:$plan, from:$from, to:$to, at:$now}])' "$req" > "$req.tmp.$$" \
      && mv "$req.tmp.$$" "$req" || { rm -f "$req.tmp.$$"; rc=2; }
  fi
  native_req_unlock "$req"
  return "$rc"
}
_contract_change_request_abandon() { # request-id request-path plan-id — HELD 요청을 ABANDONED 로 보존하고 pending 포인터를 보관한다(기존 discard 와 같은 보관 위치). 멱등: 이미 ABANDONED 면 남은 단계만
  local req="$2" rc=0
  if [ "$(_contract_change_json "$req" '.request_id + "|" + .state')" != "$1|ABANDONED" ]; then
    _contract_change_request_cas "$1" "$req" HELD_FOR_CONTRACT_CHANGE ABANDONED "$3" || return $?
  fi
  _contract_change_fault after-abandon-state
  _contract_change_pending_is "$1" "$req" || { _contract_change_pending_detail "$1" "$req"; return 1; }
  native_req_lock "$req" || { CONTRACT_CHANGE_DETAIL="native 요청 락($req.lock)을 얻지 못했다 — dispatch 와 겹친다"; return 1; }
  if ! _contract_change_pending_is "$1" "$req"; then
    _contract_change_pending_detail "$1" "$req"; rc=1
  elif [ "$(_contract_change_json "$req" '.request_id + "|" + .state')" != "$1|ABANDONED" ]; then
    CONTRACT_CHANGE_DETAIL="native 요청 $1($req)이 그 요청의 온전한 ABANDONED 기록이 아니다 — pending 을 보관하지 않았다"; rc=1
  else
    jq --arg now "$(date '+%FT%T%z')" --arg plan "$3" '.abandoned_at = $now | .abandoned_from_state = "PREPARED" | .superseded_by_plan = $plan' "$req" > "$req.tmp.$$" \
      && mv "$req.tmp.$$" "$req" && mkdir -p "$(native_dir)/abandoned" && mv "$(native_pending_file)" "$(native_dir)/abandoned/$1.pending.json" || { rm -f "$req.tmp.$$"; rc=2; }
  fi
  native_req_unlock "$req"
  return "$rc"
}

# 승인된 계획 적용. 반환: 0 적용 / 1 거부(CONTRACT_CHANGE_REASON·DETAIL, 아무것도 바꾸지 않음) / 3 preflight 실행 오류(아무것도 바꾸지 않음) / 2 환경 오류(트랜잭션 기록이 남으면 다음 실행이 복구)
#   승인 대상 고정: ID 가 맞으면 원장·초안·기준 sha 를 contract-change/txn-input/ 에 떠서(초안은 옮겨서) 계획의 지문(binding.inputs)과 대조한 뒤 **그 사본만** 수용한다.
#   ID 를 확인한 뒤 라이브 파일이 바뀌어도 수용되는 것은 승인한 후보뿐이다 — 사본의 지문이 계획과 다르면 아무것도 바꾸지 않고 거부한다.
#   커밋 판정은 (정본 sha, ledger) 쌍이다: 트랜잭션 기록에 적용 전 ledger(ledger_before)와 적용 뒤 ledger(ledger_after = 사본 원장 전체)를 남긴다.
CONTRACT_CHANGE_SNAP="$WORK_DIR/contract-change/txn-input"
_contract_change_ledger() { contract_state_get '.journal | tojson' | jq -cS '{lines, prefix_sha256}'; }
_contract_change_stale() { # 사유 — 적용 전 거부(사본·보류를 되돌린다). 되돌림이 완료 대조에서 멈추면 CONTRACT_CHANGE_INTERRUPTED(기록 유지)
  local rr=0
  contract_change_rollback || rr=$?
  case "$rr" in 0) ;; 3) CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_INTERRUPTED; CONTRACT_CHANGE_DETAIL="$1 — 승인한 계획과 달라 되돌리려 했지만 $CONTRACT_CHANGE_DETAIL"; return 1;; *) return 2;; esac
  CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="$1 — 승인한 계획과 다르다. 아무것도 바꾸지 않았다. 일반 실행이나 --contract-impact 로 계획을 다시 받아 사용자에게 보인다"
  return 1
}
# Match and consume exact user authorization in the runner's locked mutation
# path. The tool hook validates the intent but must not consume it twice.
# No write to authoritative state happens on a mismatched or missing flag.
contract_change_take_approval() { # exact target
  local want="$1" flag="$LAUNCH_ROOT/.claude/ALLOW_CONTRACT_CHANGE" sink
  # The exact staged parent candidate can resume a previously consumed
  # approval receipt after interruption. The plan is recalculated below.
  if [ ! -e "$flag" ] && declare -F parent_decision_approval_receipt >/dev/null &&
      parent_decision_approval_receipt "$want"; then return 0; fi
  if [ ! -f "$flag" ] || [ -L "$flag" ] || ! cmp -s "$flag" <(printf '%s\n' "$want"); then
    CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_APPROVAL_REQUIRED
    CONTRACT_CHANGE_DETAIL="이 변경의 정확한 사용자 승인 표식이 없습니다: $flag. 사용자에게 계획을 보여 승인받은 후 ID 한 줄을 쓰고 --runner-approval 를 붙여 다시 실행하세요. 설치된 이전 훅이 이미 표식을 소모했다면 그 훅을 확인하세요."
    return 1
  fi
  (
    umask 077
    mkdir -p "$CONTRACT_CHANGE_DIR/approval-receipts" || exit 1
    sink="$(mktemp -d "$CONTRACT_CHANGE_DIR/approval-receipts/consumed.XXXXXX")" || exit 1
    mv "$flag" "$sink/approval" || exit 1
    [ ! -L "$sink/approval" ] && cmp -s "$sink/approval" <(printf '%s\n' "$want")
  ) || {
    CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_APPROVAL_REQUIRED
    CONTRACT_CHANGE_DETAIL="승인 표식을 옮기는 도중 표식이 달라지거나 권한이 끊겼습니다. 권위 상태는 건드리지 않았습니다."
    return 1
  }
}

contract_change_apply() { # plan-id
  local want="$1" rc=0 rr=0 verdict id path req_id="" req_path="" relock=false gap_target="" draft base cand pre l0 l1 n ab jsha dsha bsha mode da sd sb
  CONTRACT_CHANGE_REASON=""; CONTRACT_CHANGE_DETAIL=""
  [ ! -f "$CONTRACT_CHANGE_TXN" ] || { CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_INTERRUPTED; CONTRACT_CHANGE_DETAIL="다른 적용 트랜잭션 기록($CONTRACT_CHANGE_TXN)이 남아 있다"; return 1; }
  [ -f "$CONTRACT_CHANGE_DIR/plans/$want.json" ] || { CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_UNKNOWN; CONTRACT_CHANGE_DETAIL="계획 $want 이 없다 — 일반 실행이나 --contract-impact 가 보여 준 계획 ID 전체를 쓴다"; return 1; }
  contract_change_take_approval "$want" || return 1
  if declare -F parent_decision_approval_receipt >/dev/null && parent_decision_approval_receipt "$want"; then
    _contract_change_fault after-parent-approval
  fi
  # 계획이 초안을 포함했는지(결정만의 계획 — 초안이 거부돼 결정만 판정한 경우)를 따라 같은 범위로 다시 계산한다
  mode="$(jq -r 'if .binding.draft == false then "exclude" else "include" end' "$CONTRACT_CHANGE_DIR/plans/$want.json" 2>/dev/null || echo include)"
  contract_change_plan "$mode" || rc=$?
  case "$rc" in
    0) ;;
    10) CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="적용할 변경 후보(초안·새 결정)가 없다 — 이미 적용됐거나 치워졌다"; return 1;;
    *) return 2;;
  esac
  id="$(jq -r '.plan_id // ""' "$CONTRACT_CHANGE_PLAN")"; verdict="$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")"
  if [ "$id" != "$want" ]; then
    path=""; if [ "$verdict" != DEFER ] && contract_change_plan_keep; then path="$CONTRACT_CHANGE_PLAN"; fi
    contract_change_plan_drop
    CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE
    CONTRACT_CHANGE_DETAIL="승인한 계획($want)과 지금 다시 계산한 계획(${id:-$verdict})이 다르다 — 계획 이후 후보·원장·체크포인트·요청·작업 트리·index·검사 설정 중 하나가 바뀌었다. 승인을 옮기지 않는다(아무것도 바꾸지 않았다)${path:+. 새 계획: $path — 사용자에게 다시 보이고 승인받는다}"
    return 1
  fi
  case "$verdict" in
    APPROVAL_REQUIRED|UNKNOWN) ;;
    *) contract_change_plan_drop; CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_NOT_APPLICABLE
       CONTRACT_CHANGE_DETAIL="계획 판정이 $verdict 다 — $( [ "$verdict" = BLOCKED ] && echo "차단된 변경은 적용하지 않는다" || echo "승인이 필요 없다. 일반 실행이 기존 경로로 수용한다")"; return 1;;
  esac
  # 보관된 계획(사용자에게 보인 것)이 그 ID 의 내용 그대로인가 — 파일명만 같고 조치가 바뀐 계획을 승인으로 쓰지 않는다
  path="$CONTRACT_CHANGE_DIR/plans/$id.json"
  if [ "$(_contract_change_plan_sha "$path")" != "$id" ]; then
    contract_change_plan_drop
    CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE
    CONTRACT_CHANGE_DETAIL="보관된 계획 파일($path)의 내용이 계획 ID 와 맞지 않는다 — 계획 파일이 바뀌었다. 적용하지 않는다(아무것도 바꾸지 않았다). 일반 실행이나 --contract-impact 로 계획을 다시 받아 사용자에게 보인다"
    return 1
  fi
  # 실제 조치와 결속 지문은 지금 다시 계산한 계획(= 보관 계획과 ID 가 같다)에서 읽는다
  req_id="$(jq -r '.actions[] | select(.action == "DISCARD_PREPARED_REQUEST") | .request_id' "$CONTRACT_CHANGE_PLAN")"
  relock="$(jq -r 'any(.actions[]; .action == "RELOCK_PROJECTION")' "$CONTRACT_CHANGE_PLAN")"
  gap_target="$(jq -r '[.actions[] | select(.action == "SUPERSEDE_DOC_GAP") | .target][0] // ""' "$CONTRACT_CHANGE_PLAN")"
  draft="$(jq -r '.binding.draft' "$CONTRACT_CHANGE_PLAN")"
  base="$(jq -r '.binding.base_canonical_sha256' "$CONTRACT_CHANGE_PLAN")"; cand="$(jq -r '.binding.candidate_canonical_sha256' "$CONTRACT_CHANGE_PLAN")"
  pre="$(jq -r '.actions[] | select(.action == "DISCARD_PREPARED_REQUEST") | .pre_tree' "$CONTRACT_CHANGE_PLAN")"
  jsha="$(jq -r '.binding.inputs.journal_sha256' "$CONTRACT_CHANGE_PLAN")"; dsha="$(jq -r '.binding.inputs.draft_sha256' "$CONTRACT_CHANGE_PLAN")"
  bsha="$(jq -r '.binding.inputs.draft_base_sha256' "$CONTRACT_CHANGE_PLAN")"
  contract_change_plan_drop; CONTRACT_CHANGE_PLAN="$path"
  # 아무것도 바꾸기 전에: 폐기할 요청은 pending 이 가리키는 그 요청의 고정 경로(requests/<ID>.json)로 정한다 — 같은 ID 의 다른 파일을 보류·폐기하지 않는다
  if [ -n "$req_id" ]; then
    req_path="$(_contract_change_json "$(native_pending_file)" 'select(.request_id == $id) | .request_path | strings' --arg id "$req_id")" || req_path=""
    _contract_change_request_path_ok "$req_id" "$req_path" || {
      _contract_change_pending_detail "$req_id" "$(native_dir)/requests/$req_id.json"
      CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="계획 이후 폐기할 요청의 조건이 깨졌다: $CONTRACT_CHANGE_DETAIL. 아무것도 바꾸지 않았다. 일반 실행이나 --contract-impact 로 계획을 다시 받아 사용자에게 보인다"; return 1; }
  fi
  # 적용 완료는 '적용 전 이력 + 이 계획의 줄 하나'다 — 적용 전 이력이 온전하고 이 계획의 줄이 없을 때만 시작한다(ledger 를 먼저 옮긴 뒤 완료 대조에서 멈추지 않게)
  rc=0; _contract_change_applied_before "$id" "$cand" || rc=$?; ab="$CONTRACT_CHANGE_APPLIED_BEFORE"
  case "$rc" in
    0) ;;
    1) CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_INTERRUPTED; CONTRACT_CHANGE_DETAIL="$CONTRACT_CHANGE_DETAIL. 계획 $id 의 적용을 시작하지 않았다(아무것도 바꾸지 않았다)"; return 1;;
    *) return 2;;
  esac
  # 원장 사본(읽기만 — 라이브 원장은 그대로)과 적용 뒤 ledger. 사본이 계획의 원장 지문과 다르면 거부
  [ ! -e "$CONTRACT_CHANGE_SNAP" ] || mv "$CONTRACT_CHANGE_SNAP" "$CONTRACT_CHANGE_SNAP.orphan-$(date '+%Y%m%d-%H%M%S')-$$" || return 2
  mkdir -p "$CONTRACT_CHANGE_SNAP" || return 2
  [ ! -f "$DECISIONS_JOURNAL" ] || cp "$DECISIONS_JOURNAL" "$CONTRACT_CHANGE_SNAP/decisions.jsonl" || return 2
  l0="$(_contract_change_ledger)" || return 2
  if [ "$(_contract_change_file_sha "$CONTRACT_CHANGE_SNAP/decisions.jsonl")" != "$jsha" ]; then
    mv "$CONTRACT_CHANGE_SNAP" "$CONTRACT_CHANGE_DIR/aborted-$id-input-$(date '+%Y%m%d-%H%M%S')" 2>/dev/null
    CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_PLAN_STALE; CONTRACT_CHANGE_DETAIL="계획을 다시 계산한 뒤 원장이 바뀌었다 — 승인한 계획과 다르다. 아무것도 바꾸지 않았다"; return 1
  fi
  # 원장 사본을 읽지 못하면 적용을 시작하지 않는다. 승인한 지문은 바로 앞에서 사본과 대조했다.
  n=0
  if [ -f "$CONTRACT_CHANGE_SNAP/decisions.jsonl" ]; then
    if ! n="$(awk 'END { print NR }' "$CONTRACT_CHANGE_SNAP/decisions.jsonl")" || ! [[ "$n" =~ ^[0-9]+$ ]]; then
      mv "$CONTRACT_CHANGE_SNAP" "$CONTRACT_CHANGE_DIR/aborted-$id-input-$(date '+%Y%m%d-%H%M%S')-$$" 2>/dev/null
      CONTRACT_CHANGE_DETAIL="고정 원장 사본의 줄 수를 확인하지 못해 적용을 시작하지 않았다"; return 2
    fi
  fi
  l1="$(jq -ceS --argjson n "$n" --arg s "$jsha" '
    if $n < .lines then error("journal shorter than ledger")
    elif $n == .lines then .
    else {lines:$n, prefix_sha256:$s} end' <<< "$l0")" || return 2
  # Prepare: 지속 기록 → 초안 고정(옮김) → 요청 보류(dispatch 차단). 기록은 복구가 받는 형식일 때만 설치한다 — 지문 계산 실패가 빈 값으로 기록되지 않게
  jq -n --argjson ab "$ab" --arg id "$id" --arg base "$base" --arg cand "$cand" --argjson l0 "$l0" --argjson l1 "$l1" --arg snap "$CONTRACT_CHANGE_SNAP" \
    --arg req "$req_id" --arg rp "$req_path" --argjson relock "$relock" --arg gt "$gap_target" --argjson draft "$draft" --arg now "$(date '+%FT%T%z')" \
    --arg j "$jsha" --arg ds "$dsha" --arg bs "$bsha" \
    '{version:2, plan_id:$id, phase:"PREPARED", base_canonical_sha256:$base, candidate_canonical_sha256:$cand, draft:$draft, ledger_before:$l0, ledger_after:$l1,
      input_dir:$snap, request_id:(if $req == "" then null else $req end), request_path:(if $req == "" then null else $rp end), relock:$relock,
      doc_gap_target:(if $gt == "" then null else $gt end), inputs:{journal_sha256:$j, draft_sha256:$ds, draft_base_sha256:$bs}, applied_before:$ab, steps:[], started_at:$now}' > "$CONTRACT_CHANGE_TXN.tmp.$$" \
    && _contract_change_txn_ok "$CONTRACT_CHANGE_TXN.tmp.$$" && _contract_change_txn_plan_ok "$CONTRACT_CHANGE_TXN.tmp.$$" && mv "$CONTRACT_CHANGE_TXN.tmp.$$" "$CONTRACT_CHANGE_TXN" \
    || { rm -f "$CONTRACT_CHANGE_TXN.tmp.$$"; mv "$CONTRACT_CHANGE_SNAP" "$CONTRACT_CHANGE_DIR/aborted-$id-input-$(date '+%Y%m%d-%H%M%S')" 2>/dev/null; return 2; }
  if [ "$draft" = true ]; then
    # 되돌림이 고정한 그대로를 제자리에 돌려놓고 대조하게, 옮기기 전에 그 지문을 남긴다(계획의 지문과 다를 수 있다 — 아래에서 거부한다)
    _contract_change_txn_set '.fixed = {draft_sha256:$d, base_sha256:$b}' --arg d "$(_contract_change_file_sha "$CONTRACT_DRAFT")" --arg b "$(_contract_change_file_sha "$CONTRACT_DRAFT_BASE")" || return 2
    mv "$CONTRACT_DRAFT" "$CONTRACT_CHANGE_SNAP/contract-draft.toon" 2>/dev/null \
      || { _contract_change_txn_set '.fixed = {draft_sha256:"MISSING", base_sha256:"MISSING"}' || return 2; _contract_change_stale "계획을 다시 계산한 뒤 초안이 치워졌다"; return $?; }
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || mv "$CONTRACT_DRAFT_BASE" "$CONTRACT_CHANGE_SNAP/contract-draft.base" || return 2
    _contract_change_txn_set '.steps += ["INPUT_FIXED"]' || return 2
    [ "$(_contract_change_file_sha "$CONTRACT_CHANGE_SNAP/contract-draft.toon")" = "$dsha" ] && [ "$(_contract_change_file_sha "$CONTRACT_CHANGE_SNAP/contract-draft.base")" = "$bsha" ] \
      || { _contract_change_stale "계획을 다시 계산한 뒤 초안·기준 sha 가 바뀌었다"; return $?; }
    [ "$(feature_contract decode "$CONTRACT_CHANGE_SNAP/contract-draft.toon" 2>/dev/null | sha256_stdin)" = "$cand" ] \
      || { _contract_change_stale "고정한 초안이 승인한 후보 정본($(printf '%s' "$cand" | cut -c1-12))으로 풀리지 않는다"; return $?; }
  fi
  _contract_change_fault after-input
  if [ -n "$req_id" ]; then
    # 기존 discard 의 안전 조건: 작업 트리가 요청의 호출 전 tree 와 같아야 한다(계획 계산 때도 봤고 여기서 다시 본다)
    [ "$(snapshot_worktree_tree)" = "$pre" ] || { _contract_change_stale "작업 트리가 미전송 요청 $req_id 의 호출 전 tree($(printf '%s' "$pre" | cut -c1-12))와 다르다 — 폐기하지 않는다"; return $?; }
    rc=0; _contract_change_request_cas "$req_id" "$req_path" PREPARED HELD_FOR_CONTRACT_CHANGE "$id" || rc=$?
    if [ "$rc" != 0 ]; then
      [ "$rc" = 1 ] || return 2
      _contract_change_stale "$CONTRACT_CHANGE_DETAIL"; return $?
    fi
    _contract_change_txn_set '.steps += ["REQUEST_HELD"]' || return 2
  fi
  _contract_change_fault after-hold
  # 재확정 기록의 before: projection 원본은 워커 진입 때만 다시 만들어지므로 지금 지문이 적용 전 값이다 — 기록 쓰기가 중단돼도 복구가 같은 값을 쓰게 트랜잭션에 고정한다
  [ "$relock" != true ] || _contract_change_txn_set '.manifests_before = $m | .relock_locks = $l' --arg m "$(_doc_gap_manifests_hash)" --argjson l "$(_contract_change_lock_shas)" || return 2
  # Commit: 고정한 초안 수용(기존 검사·소유권·실제 preflight·수용 marker) → ledger 를 사본 원장으로. 수용 거부·preflight 오류면 되돌리고 아무것도 바꾸지 않는다
  if [ "$draft" = true ]; then
    rc=0; da="$(consensus_stage_accepted design && echo 1 || echo 0)"
    sd="$CONTRACT_DRAFT"; sb="$CONTRACT_DRAFT_BASE"   # 수용 함수(와 그 marker)는 고정한 사본을 입력으로 본다
    CONTRACT_DRAFT="$CONTRACT_CHANGE_SNAP/contract-draft.toon"; CONTRACT_DRAFT_BASE="$CONTRACT_CHANGE_SNAP/contract-draft.base"
    contract_draft_accept "${CONTRACT_FEATURE_ID:-}" "$da" || rc=$?
    CONTRACT_DRAFT="$sd"; CONTRACT_DRAFT_BASE="$sb"
    if [ "$rc" != 0 ]; then
      # 수용 함수는 정본 교체 뒤의 기록 단계에서도 실패할 수 있다 — (정본, ledger) 쌍으로 커밋 여부부터 정한다. 적용 전 그대로일 때만 되돌린다
      [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$base" ] && [ "$(_contract_change_ledger)" = "$l0" ] && [ "$(contract_state_get '.pending == null')" = true ] || return 2
      rr=0; contract_change_rollback || rr=$?
      case "$rr" in 0) ;; 3) CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_INTERRUPTED; return 1;; *) return 2;; esac
      case "$rc" in
        1) CONTRACT_CHANGE_REASON=CONTRACT_DRAFT_INVALID; CONTRACT_CHANGE_DETAIL="적용 직전 수용 검사(프로젝트 preflight 포함)가 승인한 초안을 거부했다: $CONTRACT_GATE_DETAIL — 진단: $CONTRACT_DRAFT_REJECTION"; return 1;;
        3) CONTRACT_CHANGE_DETAIL="$CONTRACT_GATE_DETAIL"; return 3;;
        *) return 2;;
      esac
    fi
    [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$cand" ] || return 2   # 수용된 정본이 승인한 후보가 아니면 성공으로 끝내지 않는다(기록은 남아 다음 실행이 멈춘다)
    _contract_change_txn_set '.steps += ["CONTRACT_ACCEPTED"]' || return 2
    _contract_change_fault after-contract-accepted
  fi
  _contract_change_ledger_commit || return 2
  _contract_change_fault after-accept
  _contract_change_txn_set '.phase = "COMMITTED" | .steps += ["LEDGER_COMMITTED"]' || return 2
  _contract_change_fault after-commit
  rc=0; contract_change_finish || rc=$?
  case "$rc" in 0) ;; 3) CONTRACT_CHANGE_REASON=CONTRACT_CHANGE_INTERRUPTED; return 1;; *) return 2;; esac
}

# ledger 를 트랜잭션의 ledger_after(사본 원장 전체)로. 사본 원장을 기존 원장 검사기로 다시 보고, 라이브 원장의 앞부분이 사본과 같을 때만 쓴다 —
#   그 뒤에 붙은 줄(적용 중 붙인 새 결정)은 ledger 밖의 새 후보로 남는다. 이미 ledger_after 면 아무것도 하지 않는다(멱등)
_contract_change_ledger_commit() {
  local l0 l1 n snap
  l0="$(jq -cS '.ledger_before' "$CONTRACT_CHANGE_TXN")" && l1="$(jq -cS '.ledger_after' "$CONTRACT_CHANGE_TXN")" && snap="$(jq -r '.input_dir' "$CONTRACT_CHANGE_TXN")" || return 1
  local approved actual
  approved="$(jq -er '.inputs.journal_sha256' "$CONTRACT_CHANGE_TXN")" && actual="$(_contract_change_file_sha "$snap/decisions.jsonl")" && [ "$actual" = "$approved" ] \
    || { CONTRACT_CHANGE_DETAIL="고정 원장 사본($snap/decisions.jsonl)이 승인한 지문과 다르다"; return 1; }
  [ "$(_contract_change_ledger)" != "$l1" ] || return 0
  [ "$(_contract_change_ledger)" = "$l0" ] || { CONTRACT_CHANGE_DETAIL="ledger 가 적용 전·후 어느 쪽도 아니다"; return 1; }
  n="$(jq -r '.lines' <<< "$l1")"
  feature_contract journal --view all --ledger-lines "$(jq -r '.lines' <<< "$l0")" --ledger-sha "$(jq -r '.prefix_sha256' <<< "$l0")" "$snap/decisions.jsonl" > /dev/null 2>&1 \
    || { CONTRACT_CHANGE_DETAIL="고정한 원장 사본이 원장 검사를 통과하지 못한다"; return 1; }
  _contract_change_prefix_is "$n" "$(jq -r '.prefix_sha256' <<< "$l1")" \
    || { CONTRACT_CHANGE_DETAIL="라이브 원장의 앞 $n 줄이 승인한 원장 사본과 다르다"; return 1; }
  contract_state_update '.journal = $l' --argjson l "$l1"
}

# 재확정 기록(manifests-rebase.json)이 온전한가: 유효한 JSON 객체가 정확히 하나, 계획 ID 일치, before 는 빈 값이 아닌 문자열, after 는 null 또는 빈 값이 아닌 문자열.
#   빈 파일은 jq 가 출력 없이 성공하므로 개수까지 본다
_contract_change_rebase_valid() { # file plan-id
  [ -s "$1" ] && [ "$(jq -s 'length' "$1" 2>/dev/null)" = 1 ] \
    && jq -se --arg id "$2" '.[0] | type == "object" and .plan_id == $id and ((.before | type) == "string" and (.before | length) > 0)
      and (.after == null or ((.after | type) == "string" and (.after | length) > 0))' "$1" >/dev/null 2>&1
}
_contract_change_rebase_write() { # file jq-filter [args…] — 임시 파일에 쓰고 검증한 뒤 원자적으로 교체
  local f="$1" filter="$2" id; shift 2
  id="$(basename "$(dirname "$f")")"
  jq -n "$@" "$filter" > "$f.tmp.$$" && _contract_change_rebase_valid "$f.tmp.$$" "$id" && mv "$f.tmp.$$" "$f" || { rm -f "$f.tmp.$$"; return 1; }
}
# 커밋 지점 뒤의 남은 단계(멱등): 재확정 기록·lock 보관 → 요청 ABANDONED → DOC_GAP 닫기 → 계획·입력 사본 보관 → 완료 대조 → 완료 기록 → 기록 보관.
#   단계마다 '이미 했다'와 '할 수 없었다'가 같아 보이므로 기록을 치우기 전에 완료 증거 전체를 트랜잭션 기록과 대조한다. 어긋나면 기록을 남긴 채 멈춘다.
#   반환: 0 / 1 오류 / 3 완료 증거가 맞지 않는다(CONTRACT_CHANGE_DETAIL — 기록 유지, 멈춘다)
_contract_change_rebase_is() { # 파일 계획-id 적용-전-지문 — 기록이 온전한 객체 하나이고 {plan_id, before, after:null} 그대로인가(뒤에 붙은 쓰레기도 거부)
  _contract_change_rebase_valid "$1" "$2" && [ "$(jq -cS . "$1")" = "$(jq -ncS --arg id "$2" --arg b "$3" '{plan_id:$id, before:$b, after:null}')" ]
}
_contract_change_lock_shas() { # → {lock 파일 이름: sha} (있는 것만)
  local f out='{}'
  for f in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
    [ ! -f "$f" ] || out="$(jq -c --arg n "$(basename "$f")" --arg s "$(sha256_stdin < "$f")" '. + {($n): $s}' <<< "$out")" || return 1
  done
  printf '%s' "$out"
}
_contract_change_applied_line() { # 계획-id 정본-sha [파일] → 0 그 계획의 온전한 완료 줄이 하나 / 1 그 계획의 줄이 없다 / 2 applied.jsonl 이 줄바꿈으로 끝나는 JSON 객체 줄의 모음이 아니거나 그 계획의 줄이 여럿·다른 정본
  local f="${3:-$CONTRACT_CHANGE_DIR/applied.jsonl}" v
  [ -e "$f" ] || return 1
  [ -f "$f" ] && { [ ! -s "$f" ] || [ -z "$(tail -c 1 "$f")" ]; } || return 2
  v="$(jq -Rnr --arg id "$1" --arg c "$2" '[inputs | fromjson? // "BAD"] as $r
    | if any($r[]; type != "object") then "BAD" else [$r[] | select(.plan_id == $id)] | if length == 0 then "NONE" elif length == 1 and .[0].canonical_sha256 == $c then "OK" else "BAD" end end' "$f" 2>/dev/null)" || return 2
  case "$v" in OK) return 0;; NONE) return 1;; *) return 2;; esac
}
# 적용 전 이력을 한 번 떠서 그 사본으로 형식·이 계획 줄 부재를 보고 줄 수·지문을 정한다(사본 지문 = 라이브 지문이어야 같은 내용이다).
#   반환: 0 CONTRACT_CHANGE_APPLIED_BEFORE={lines, sha256} / 1 이력이 온전하지 않거나 이 계획의 줄이 이미 있다(CONTRACT_CHANGE_DETAIL) / 2 읽기 오류(CONTRACT_CHANGE_DETAIL). 명령 치환 안에서 부르지 않는다
CONTRACT_CHANGE_APPLIED_BEFORE=""
_contract_change_applied_before() { # 계획-id 정본-sha
  local f="$CONTRACT_CHANGE_DIR/applied.jsonl" s t n rc=0
  CONTRACT_CHANGE_APPLIED_BEFORE=""
  s="$(_contract_change_file_sha "$f")" && { [ "$s" = MISSING ] || [ "$s" = NOT_FILE ] || printf '%s' "$s" | grep -Eqx '[0-9a-f]{64}'; } \
    || { CONTRACT_CHANGE_DETAIL="적용 이력($f)의 지문을 계산하지 못했다 — 적용을 시작하지 않았다"; return 2; }
  case "$s" in
    MISSING) CONTRACT_CHANGE_APPLIED_BEFORE='{"lines":0,"sha256":"MISSING"}'; return 0;;
    NOT_FILE) CONTRACT_CHANGE_DETAIL="적용 이력($f)이 일반 파일이 아니다"; return 1;;
  esac
  t="$(mktemp "${TMPDIR:-/tmp}/feature-applied-XXXXXX")" || return 2
  cp "$f" "$t" && [ "$(_contract_change_file_sha "$t")" = "$s" ] \
    || { rm -f "$t"; CONTRACT_CHANGE_DETAIL="적용 이력($f)을 떠 지문과 대조하지 못했다(읽기 실패이거나 읽는 사이 바뀌었다) — 적용을 시작하지 않았다"; return 2; }
  _contract_change_applied_line "$1" "$2" "$t" || rc=$?
  case "$rc" in
    1) n="$(awk 'END { print NR }' "$t")" || { rm -f "$t"; CONTRACT_CHANGE_DETAIL="적용 이력($f)의 줄 수를 세지 못했다"; return 2; };;
    0) CONTRACT_CHANGE_DETAIL="적용 이력($f)에 이 계획($1)의 완료 줄이 이미 있다 — 다시 적용하지 않는다";;
    *) CONTRACT_CHANGE_DETAIL="적용 이력($f)이 줄바꿈으로 끝나는 온전한 JSON 객체 줄의 모음이 아니거나 이 계획의 줄이 여럿·다른 정본이다(앞선 적용의 끊긴 쓰기일 수 있다) — 이력을 사용자와 확인한다(자동 원복·모델 호출 없음)";;
  esac
  rm -f "$t"
  [ "$rc" = 1 ] || return 1
  CONTRACT_CHANGE_APPLIED_BEFORE="$(jq -nc --argjson n "$n" --arg s "$s" '{lines:$n, sha256:$s}')" || return 2
}
# 남은 단계·되돌림·완료 대조는 기록의 조치 값으로 움직인다 — 기록이 승인 계획(계획 ID 의 내용 그대로인 보관 계획 또는 적용 사본)이 정하는 값과 다르면
#   승인과 다른 상태를 완료로 남기므로 아무 단계도 하지 않는다. 반환: 0 / 1 오류 / 3 다르다·승인 계획이 없다(CONTRACT_CHANGE_DETAIL)
_contract_change_txn_plan_ok() {
  local rec="${1:-$CONTRACT_CHANGE_TXN}" id p="" c why req rp
  id="$(jq -r '.plan_id' "$rec")" && req="$(jq -r '.request_id // ""' "$rec")" && rp="$(jq -r '.request_path // ""' "$rec")" || return 1
  for c in "$CONTRACT_CHANGE_DIR/plans/$id.json" "$CONTRACT_CHANGE_DIR/applied/$id/plan.json"; do
    if [ "$(_contract_change_plan_sha "$c")" = "$id" ]; then p="$c"; break; fi
  done
  [ -n "$p" ] || { CONTRACT_CHANGE_DETAIL="적용 기록($rec)의 승인 계획($CONTRACT_CHANGE_DIR/plans/$id.json · $CONTRACT_CHANGE_DIR/applied/$id/plan.json)이 없거나 계획 ID 의 내용이 아니다 — 기록의 조치를 승인과 대조할 수 없어 아무 단계도 하지 않고 멈춘다. 승인 계획 파일을 그 내용으로 되돌리면 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 3; }
  why="$(jq -rn --slurpfile t "$rec" --slurpfile p "$p" --arg snap "$CONTRACT_CHANGE_SNAP" "$_CC_JQ_DEFS"'
    $t[0] as $t | $p[0] as $p
    | ([$p.actions[] | select(.action == "DISCARD_PREPARED_REQUEST") | .request_id][0]) as $req
    | ([$p.actions[] | select(.action == "SUPERSEDE_DOC_GAP") | .target][0]) as $gt
    | any($p.actions[]; .action == "RELOCK_PROJECTION") as $relock
    | $p.binding.inputs.ledger as $l0
    | ($p.binding.candidate_decisions | if type == "array" then length else error("candidate_decisions") end) as $added
    | (if $added == 0 then $l0 else {lines:($l0.lines + $added), prefix_sha256:$p.binding.inputs.journal_sha256} end) as $l1
    | ($p.binding.inputs.checkpoints | with_entries(select(.key == "implementation-units.lock.json" or .key == "feature-scope.lock.json"))) as $locks
    | def d($k; $have; $want): if $have == $want then empty else "\($k)(승인 \($want | tojson), 기록 \($have | tojson))" end;
    [ d("base_canonical_sha256"; $t.base_canonical_sha256; $p.binding.base_canonical_sha256),
      d("candidate_canonical_sha256"; $t.candidate_canonical_sha256; $p.binding.candidate_canonical_sha256),
      d("draft"; $t.draft; $p.binding.draft),
      d("ledger_before"; $t.ledger_before; $l0), d("ledger_after"; $t.ledger_after; $l1),
      (if $relock and ($t.phase != "PREPARED" or ($t | has("relock_locks"))) then d("relock_locks"; $t.relock_locks; $locks) else empty end),
      d("inputs"; $t.inputs | {journal_sha256, draft_sha256, draft_base_sha256}; $p.binding.inputs | {journal_sha256, draft_sha256, draft_base_sha256}),
      d("request_id(DISCARD_PREPARED_REQUEST)"; $t.request_id; $req), d("relock(RELOCK_PROJECTION)"; $t.relock; $relock),
      d("doc_gap_target(SUPERSEDE_DOC_GAP)"; $t.doc_gap_target; $gt), d("input_dir(고정 입력 경로)"; $t.input_dir; $snap),
      (if $relock and $t.phase != "PREPARED" and (($t.manifests_before | sha | not) or ($t.relock_locks | type) != "object")
       then "lock 재확정 기록의 적용 전 지문(manifests_before·relock_locks — 커밋 전에 고정한다)" else empty end) ] | join(", ")')" || return 1
  [ -z "$req" ] || _contract_change_request_path_ok "$req" "$rp" || why="${why:+$why, }request_path($rp — 이 피처의 native 요청 디렉터리 $(native_dir)/requests 의 $req.json 이 아니다)"
  [ -z "$why" ] || { CONTRACT_CHANGE_DETAIL="적용 기록($rec)이 승인 계획($p)과 다르다: $why — 기록대로 진행하면 승인과 다른 상태를 완료로 남기므로 아무 단계도 하지 않고 멈춘다. 기록을 승인 계획의 값으로 되돌리면 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 3; }
}
# ledger 지문은 마지막 LF까지 포함한 원본 바이트다. awk로 다시 출력하면 끊긴 마지막 줄에 LF가 붙는다.
_contract_change_journal_prefix() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  [ "$1" != 0 ] || return 0   # BSD head는 -n 0을 거부한다
  [ -f "$DECISIONS_JOURNAL" ] && head -n "$1" "$DECISIONS_JOURNAL"
}
_contract_change_prefix_is() { # 줄 수, 기대 지문
  local actual
  actual="$(set -o pipefail; _contract_change_journal_prefix "$1" | sha256_stdin)" && [ "$actual" = "$2" ]
}
_contract_change_live_prefix_ok() { # 적용 전후 ledger
  local lines expected
  lines="$(jq -er '.lines' <<< "$1")" && expected="$(jq -er '.prefix_sha256' <<< "$1")" \
    && _contract_change_prefix_is "$lines" "$expected"
}
contract_change_finish() {
  local id req relock dest f t snap gt before reqp ev n s rr cand l1 why gb ap ab_n ab_s pid phase bad=""
  _contract_change_txn_plan_ok || return $?
  id="$(jq -r '.plan_id' "$CONTRACT_CHANGE_TXN")" && req="$(jq -r '.request_id // ""' "$CONTRACT_CHANGE_TXN")" && relock="$(jq -r '.relock' "$CONTRACT_CHANGE_TXN")" \
    && snap="$(jq -r '.input_dir' "$CONTRACT_CHANGE_TXN")" && before="$(jq -r '.manifests_before // ""' "$CONTRACT_CHANGE_TXN")" \
    && gt="$(jq -r '.doc_gap_target // ""' "$CONTRACT_CHANGE_TXN")" && reqp="$(jq -r '.request_path // ""' "$CONTRACT_CHANGE_TXN")" \
    && cand="$(jq -r '.candidate_canonical_sha256' "$CONTRACT_CHANGE_TXN")" && l1="$(jq -cS '.ledger_after' "$CONTRACT_CHANGE_TXN")" \
    && ab_n="$(jq -r '.applied_before.lines' "$CONTRACT_CHANGE_TXN")" && ab_s="$(jq -r '.applied_before.sha256' "$CONTRACT_CHANGE_TXN")" \
    && phase="$(jq -r '.phase' "$CONTRACT_CHANGE_TXN")" || return 1
  dest="$CONTRACT_CHANGE_DIR/applied/$id"; why="approved contract change plan $id (--contract-change-apply, target $gt)"; gb="$dest/doc-gap-before.json"
  # 단계 이름은 커밋 증거가 아니다. 원장·정본이 적용 뒤 상태일 때만 요청과 보관본을 바꾼다.
  [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$cand" ] && [ "$(_contract_change_ledger)" = "$l1" ] \
    && [ "$(contract_state_get '.pending == null')" = true ] \
    && _contract_change_live_prefix_ok "$l1" \
    || { CONTRACT_CHANGE_DETAIL="적용 기록($CONTRACT_CHANGE_TXN, $phase)과 정본·ledger·수용 marker·활성 원장이 맞지 않는다. 요청과 입력 사본을 옮기지 않고 멈춘다"; return 3; }
  if [ "$relock" = true ]; then
    # 승인한 lock은 활성 위치나 보관 위치 한 곳에만 있어야 한다. 이동을 시작하기 전에 두 파일을 모두 검사한다.
    for f in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
      n="${f##*/}"
      s="$(jq -r --arg n "$n" '.relock_locks[$n] // "MISSING"' "$CONTRACT_CHANGE_TXN")" || return 1
      if [ -e "$f" ] || [ -L "$f" ]; then
        [ "$phase" != DONE ] && [ ! -e "$dest/$n" ] && [ ! -L "$dest/$n" ] && [ "$(_contract_change_file_sha "$f")" = "$s" ] \
          || { CONTRACT_CHANGE_DETAIL="활성 lock($f)이 기록과 다르거나 이미 보관됐다($dest/$n). 두 경로를 유지하고 멈춘다"; return 3; }
      elif [ "$(_contract_change_file_sha "$dest/$n")" != "$s" ]; then
        CONTRACT_CHANGE_DETAIL="보관한 lock($dest/$n)이 승인 기록과 다르다. 파일을 확인한 뒤 재실행한다"; return 3
      fi
    done
  fi
  mkdir -p "$dest" || return 1
  if [ "$relock" = true ]; then
    # 승인된 재확정의 manifest 지문 연결(doc-gap.sh _doc_gap_ext_chain_ok): 적용 전 지문을 남기고, 다음 워커 진입이 새 lock 을 확정할 때 after 를 채운다.
    #   끝나기 전 기록의 근거는 트랜잭션뿐이다 — 형식만 맞는 기록(바뀐 지문·채워진 after·뒤에 붙은 쓰레기)을 믿지 않고 고정한 값으로 다시 쓴다
    _contract_change_rebase_is "$dest/manifests-rebase.json" "$id" "$before" \
      || _contract_change_rebase_write "$dest/manifests-rebase.json" '{plan_id:$id, before:$b, after:null}' --arg id "$id" --arg b "$before" || return 1
    for f in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
      [ ! -f "$f" ] || { mv -n "$f" "$dest/${f##*/}" && [ ! -e "$f" ]; } || return 1
    done
    _contract_change_fault after-relock
  fi
  if [ -n "$req" ] && _contract_change_pending_is "$req" "$reqp"; then
    rr=0; _contract_change_request_abandon "$req" "$reqp" "$id" || rr=$?
    [ "$rr" != 2 ] || return 1   # 1(기대한 보류 상태가 아님)은 아래 완료 대조가 사유와 함께 멈춘다
  fi
  # 승인된 계획의 DOC_GAP 닫기: 대상(피처:event_id:체크포인트 sha)이 지금 체크포인트일 때만. 이미 닫혔으면 넘어간다(멱등). 다른 체크포인트면 완료 대조가 멈춘다
  if [ -n "$gt" ] && doc_gap_pending && [ "$(contract_doc_gap_supersede_target)" = "$gt" ]; then
    # 닫으면 지문이 바뀌어 승인 대상과 직접 대조할 수 없다 — 닫기 전 체크포인트(= 승인 대상)를 남겨 완료 대조가 '그 내용 + 이 계획의 닫기 전이'만 받게 한다
    cp "$DOC_GAP_RESUME" "$gb.tmp.$$" && [ "$(contract_file_sha "$gb.tmp.$$")" = "${gt##*:}" ] && mv "$gb.tmp.$$" "$gb" || { rm -f "$gb.tmp.$$"; return 1; }
    doc_gap_supersede "$why" || return 1
  fi
  _contract_change_fault after-gap-supersede
  # 계획 사본은 그 ID 의 온전한 계획일 때만 바꾼다 — 복사가 끊기거나 보관 계획이 바뀌었으면 있던 사본을 덮지 않고 아래 대조가 멈춘다
  if [ -f "$CONTRACT_CHANGE_DIR/plans/$id.json" ]; then
    cp "$CONTRACT_CHANGE_DIR/plans/$id.json" "$dest/plan.json.tmp.$$" || { rm -f "$dest/plan.json.tmp.$$"; return 1; }
    if [ "$(_contract_change_plan_sha "$dest/plan.json.tmp.$$")" = "$id" ]; then mv "$dest/plan.json.tmp.$$" "$dest/plan.json" || return 1; else rm -f "$dest/plan.json.tmp.$$"; fi
  fi
  [ -z "$snap" ] || [ ! -d "$snap" ] || mv "$snap" "$dest/input" || return 1
  # 완료 대조: 승인 계획 사본·정본·ledger·수용 marker·활성 원장·요청 종결·재확정 기록·lock 보관·입력 사본·DOC_GAP 전이·완료 기록
  [ "$(_contract_change_plan_sha "$dest/plan.json")" = "$id" ] || bad="$bad, 승인 계획 사본($dest/plan.json — 없거나 계획 ID 의 JSON 객체 하나가 아니다)"
  [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$cand" ] || bad="$bad, 정본($CONTRACT_FILE — 승인한 후보가 아니다)"
  [ "$(_contract_change_ledger)" = "$l1" ] && [ "$(contract_state_get '.pending == null')" = true ] || bad="$bad, ledger·수용 marker($CONTRACT_STATE — 적용 뒤가 아니다)"
  _contract_change_live_prefix_ok "$l1" \
    || bad="$bad, 원장($DECISIONS_JOURNAL — 앞 $(jq -r '.lines' <<< "$l1")줄이 적용한 ledger 지문이 아니다)"
  if [ -n "$req" ]; then
    # 요청 종결 = 기록에 고정한 요청 파일이 그 요청의 온전한 객체로 이 계획의 ABANDONED 이고, 보관한 pending 이 그 요청 파일을 가리키며, 활성 pending 이 없거나 다른 요청의 온전한 포인터다
    pid=""; ! native_pending_present || pid="$(_contract_change_json "$(native_pending_file)" '.request_id | strings')" || pid="$req"
    [ "$(_contract_change_json "$(native_dir)/abandoned/$req.pending.json" '.request_id + "|" + .request_path')" = "$req|$reqp" ] \
      && [ "$(_contract_change_json "$reqp" '.request_id + "|" + .state + "|" + (.superseded_by_plan // "")')" = "$req|ABANDONED|$id" ] && [ "$pid" != "$req" ] \
      || bad="$bad, 요청 $req 종결(이 계획의 ABANDONED, 그 요청 파일(${reqp:-경로 없음})을 가리키는 pending 보관 — 지금 요청 $(_contract_change_json "$reqp" '(.state // "없음") + ", 종결 계획 " + (.superseded_by_plan // "없음")' || echo '온전한 객체 아님'), 보관 pending $(_contract_change_json "$(native_dir)/abandoned/$req.pending.json" '(.request_id // "없음") + " → " + (.request_path // "없음")' || echo '없거나 온전한 객체 아님'), 활성 pending ${pid:-없음})"
  fi
  if [ "$relock" = true ]; then
    _contract_change_rebase_is "$dest/manifests-rebase.json" "$id" "$before" || bad="$bad, 재확정 기록($dest/manifests-rebase.json)"
    for n in $(jq -r '.relock_locks | keys[]' "$CONTRACT_CHANGE_TXN"); do
      s="$(jq -r --arg n "$n" '.relock_locks[$n]' "$CONTRACT_CHANGE_TXN")"
      [ "$(contract_file_sha "$dest/$n")" = "$s" ] || bad="$bad, 보관한 lock($dest/$n — sha ${s:0:12})"
    done
    for f in "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do [ ! -e "$f" ] || bad="$bad, 활성 lock($f — 보관되지 않았다)"; done
  fi
  if [ -n "$snap" ]; then
    s="$(jq -r '.inputs.journal_sha256 // ""' "$CONTRACT_CHANGE_TXN")"
    [ ! -e "$snap" ] && [ -d "$dest/input" ] || bad="$bad, 입력 사본($dest/input)"
    case "$s" in
      "") ;;
      MISSING) [ ! -e "$dest/input/decisions.jsonl" ] || bad="$bad, 기록에 없는 입력 원장 사본($dest/input/decisions.jsonl)";;
      *) [ "$(contract_file_sha "$dest/input/decisions.jsonl")" = "$s" ] || bad="$bad, 입력 원장 사본($dest/input/decisions.jsonl — sha ${s:0:12})";;
    esac
  fi
  if [ -n "$gt" ]; then
    ev="$(printf '%s' "$gt" | cut -d: -f2)"
    [ "$(contract_file_sha "$gb")" = "${gt##*:}" ] \
      && jq -se --slurpfile b "$gb" --arg why "$why" 'def body: del(.next_step, .updated_at, .superseded_from, .superseded_reason);
           length == 1 and ($b | length) == 1 and (.[0] | type) == "object" and (.[0] | body) == ($b[0] | body)
           and .[0].next_step == "SUPERSEDED" and .[0].superseded_from == $b[0].next_step and .[0].superseded_reason == $why' "$DOC_GAP_RESUME" >/dev/null 2>&1 \
      || bad="$bad, DOC_GAP 체크포인트($DOC_GAP_RESUME — 승인한 대상 $gt 를 그 내용 그대로 이 계획의 사유로 닫은 것이 아니다(닫기 전 사본 $gb). 지금 $(doc_gap_next_step), event $(jq -r '.event_id // "없음"' "$DOC_GAP_RESUME" 2>/dev/null || echo 없음), 승인 event $ev)"
  fi
  f="$CONTRACT_CHANGE_DIR/applied.jsonl"
  ap=0; _contract_change_applied_line "$id" "$cand" || ap=$?
  if [ "$ap" = 2 ]; then bad="$bad, 완료 기록($f — 줄바꿈으로 끝나는 JSON 객체 줄의 모음이 아니거나 이 계획의 줄이 여럿·다른 정본이다)"
  elif [ "$ap" = 1 ] && [ "$phase" = DONE ]; then bad="$bad, 완료 기록($f — 완료(DONE)로 기록한 이 계획의 줄이 없다. 다시 쓰지 않는다)"   # DONE 은 그 줄을 쓰고 대조한 뒤다
  else   # 적용 전 이력(앞 ab_n 줄)이 바이트 그대로이고, 그 뒤에는 이 계획의 줄만 있을 수 있다
    [ "$( if [ -f "$f" ]; then awk 'END { print NR }' "$f"; else echo 0; fi)" = "$(( ab_n + (ap == 0) ))" ] && { [ "$ab_n" = 0 ] || [ "$(head -n "$ab_n" "$f" | sha256_stdin)" = "$ab_s" ]; } \
      || bad="$bad, 적용 이력($f — 적용 전 ${ab_n}줄$( [ "$ap" != 0 ] || printf ' + 이 계획의 줄 하나') 그대로가 아니다)"
  fi
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="커밋된 계약 변경 적용($id)을 마치지 않고 멈춘다 — 완료 증거가 맞지 않는다: ${bad#, }. 적용 기록($CONTRACT_CHANGE_TXN)은 그대로다. 어긋난 파일을 적용 때 내용·상태로 그 경로에 되돌리면 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 3; }
  # 완료 기록(applied.jsonl)을 먼저 남기고 트랜잭션 기록을 옮긴다 — 그 사이 중단돼도 다음 실행이 같은 ID 줄을 다시 쓰지 않고 마저 옮긴다.
  #   덧붙이지 않고 임시 파일에 통째로 써서 바꾼다: 쓰다 끊긴 반쪽 줄이 남으면 다음 실행이 그것을 완료로 오인하거나 그 뒤에 이어 붙인다
  #   읽기·쓰기 실패가 앞선 이력을 지우지 않게, 임시 파일이 '적용 전 이력 그대로 + 이 계획의 온전한 줄 하나'일 때만 바꾼다
  if [ "$ap" = 1 ]; then
    t="$f.tmp.$$"
    { if [ -f "$f" ]; then cp "$f" "$t"; else : > "$t"; fi; } \
      && jq -nc --arg id "$id" --arg c "$cand" --arg now "$(date '+%FT%T%z')" '{plan_id:$id, canonical_sha256:$c, applied_at:$now}' >> "$t" \
      && [ "$(awk 'END { print NR }' "$t")" = "$(( ab_n + 1 ))" ] && { [ "$ab_n" = 0 ] || [ "$(head -n "$ab_n" "$t" | sha256_stdin)" = "$ab_s" ]; } \
      && _contract_change_applied_line "$id" "$cand" "$t" && mv "$t" "$f" \
      || { rm -f "$t"; CONTRACT_CHANGE_DETAIL="완료 기록($f)을 적용 전 이력 그대로 이어 쓰지 못했다 — 바꾸지 않았다"; return 1; }
  fi
  _contract_change_fault after-applied-record
  # DONE 은 '보관만 남았다'는 표시다 — 보관 이동이 실패해 남으면 다음 복구가 같은 대조를 다시 거쳐 마저 옮긴다
  _contract_change_txn_set '.phase = "DONE" | .finished_at = (.finished_at // $now)' || return 1
  _contract_change_fault after-done
  mv "$CONTRACT_CHANGE_TXN" "$dest/txn.json" || return 1
}

# 워커 진입이 새 lock 을 확정한 직후(feature-run.sh): after 가 빈 재확정 기록에 지금 manifest 지문을 채운다(한 번만)
#   반환: 0 / 1 오류 / 3 형식이 깨진 기록이 있다(CONTRACT_CHANGE_DETAIL — 워커 진입 전에 멈춘다)
contract_change_rebase_check() {
  local f bad=""
  for f in "$CONTRACT_CHANGE_DIR"/applied/*/manifests-rebase.json; do
    [ -e "$f" ] || continue
    _contract_change_rebase_valid "$f" "$(basename "$(dirname "$f")")" || bad="${bad:+$bad, }$f"
  done
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="승인된 lock 재확정 기록이 비었거나 형식이 다르다: $bad — 범위 확장 사슬의 근거라 워커 진입 전에 멈춘다(추정값으로 채우지 않는다). 그 계획의 적용 기록(contract-change/applied/<계획 ID>/txn.json 의 manifests_before)과 함께 사용자와 확인한다"; return 3; }
}
contract_change_rebase_complete() {
  local f now
  contract_change_rebase_check || return $?
  now="$(_doc_gap_manifests_hash)" || return 1
  for f in "$CONTRACT_CHANGE_DIR"/applied/*/manifests-rebase.json; do
    [ -f "$f" ] && [ "$(jq -r '.after // ""' "$f")" = "" ] || continue
    _contract_change_rebase_write "$f" '$r | .after = $a' --argjson r "$(cat "$f")" --arg a "$now" || return 1
  done
}

# 커밋 전 중단의 되돌림: 보류한 요청을 PREPARED 로, 고정한 초안·기준 sha 를 제자리로(그 자리에 새 초안이 있으면 사본을 보관만), 기록은 aborted 로 보관.
#   초안과 기준 sha 는 한 단위다 — 초안만 돌아온 뒤 다시 중단돼도 다음 실행이 기준 sha 를 마저 옮긴다. 대조 기준은 고정 직전에 남긴 지문(.fixed)이다. 기록 이름의 시각은 처음 정한 것을 써 입력 사본 위치가 바뀌지 않는다.
#   기록을 치우기 전에 적용 전 정본·ledger·수용 marker·요청 보류 해제·초안과 기준 sha 의 일관성을 대조한다.
#   반환: 0 / 1 오류 / 3 완료 증거가 맞지 않는다(CONTRACT_CHANGE_DETAIL — 기록 유지, 멈춘다)
contract_change_rollback() {
  local id req snap stamp reqp base l0 dsha bsha inp src f rs ps held rr bad=""
  _contract_change_txn_plan_ok || return $?
  id="$(jq -r '.plan_id' "$CONTRACT_CHANGE_TXN")" && req="$(jq -r '.request_id // ""' "$CONTRACT_CHANGE_TXN")" && snap="$(jq -r '.input_dir' "$CONTRACT_CHANGE_TXN")" \
    && reqp="$(jq -r '.request_path // ""' "$CONTRACT_CHANGE_TXN")" && base="$(jq -r '.base_canonical_sha256' "$CONTRACT_CHANGE_TXN")" && l0="$(jq -cS '.ledger_before' "$CONTRACT_CHANGE_TXN")" \
    && dsha="$(jq -r '.fixed.draft_sha256 // ""' "$CONTRACT_CHANGE_TXN")" && bsha="$(jq -r '.fixed.base_sha256 // ""' "$CONTRACT_CHANGE_TXN")" \
    && stamp="$(jq -r '.rollback_stamp // ""' "$CONTRACT_CHANGE_TXN")" || return 1
  _contract_change_live_prefix_ok "$l0" \
    || { CONTRACT_CHANGE_DETAIL="되돌릴 원장($DECISIONS_JOURNAL)의 앞부분이 적용 전 ledger와 다르다. 원장을 확인한 뒤 다시 실행한다"; return 3; }
  if [ -n "$req" ] && _contract_change_pending_is "$req" "$reqp" && [ "$(_contract_change_json "$reqp" '.request_id + "|" + .state')" = "$req|HELD_FOR_CONTRACT_CHANGE" ]; then
    rr=0; _contract_change_request_cas "$req" "$reqp" HELD_FOR_CONTRACT_CHANGE PREPARED "$id" || rr=$?
    [ "$rr" != 2 ] || return 1   # 1(대상·기대 상태가 아님)은 아래 완료 대조가 사유와 함께 멈춘다
  fi
  _contract_change_fault after-rollback-request
  [ -n "$stamp" ] || { stamp="$(date '+%Y%m%d-%H%M%S')"; _contract_change_txn_set '.rollback_stamp = $s' --arg s "$stamp" || return 1; }
  inp="$CONTRACT_CHANGE_DIR/aborted-$id-input-$stamp"
  src="$snap"; { [ -n "$snap" ] && [ -d "$snap" ]; } || src="$inp"   # 입력 사본을 이미 보관했으면(다시 중단된 되돌림) 거기서 마저 옮긴다
  # 활성 경로에는 고정한 그대로만 돌려놓는다: 지문이 고정 기록(.fixed)과 같은 초안, 그 초안이 제자리에 있을 때 지문이 같은 기준 sha.
  #   고정하지 않았거나 지문이 다른 파일은 옮기지 않는다 — 입력 사본에 남아 아래 대조가 멈춘다
  case "$dsha" in
    ""|MISSING) ;;
    *)
      if [ ! -e "$CONTRACT_DRAFT" ] && [ "$(_contract_change_file_sha "$src/contract-draft.toon")" = "$dsha" ]; then
        mv "$src/contract-draft.toon" "$CONTRACT_DRAFT" || return 1
        _contract_change_fault after-rollback-draft
      fi
      if [ -n "$bsha" ] && [ "$bsha" != MISSING ] && [ ! -e "$CONTRACT_DRAFT_BASE" ] && [ ! -e "$src/contract-draft.toon" ] \
          && [ "$(_contract_change_file_sha "$CONTRACT_DRAFT")" = "$dsha" ] && [ "$(_contract_change_file_sha "$src/contract-draft.base")" = "$bsha" ]; then
        mv "$src/contract-draft.base" "$CONTRACT_DRAFT_BASE" || return 1
      fi;;
  esac
  [ -z "$snap" ] || [ ! -d "$snap" ] || mv "$snap" "$inp" || return 1
  _contract_change_fault after-rollback-input
  [ "$(_contract_change_file_sha "$CONTRACT_FILE")" = "$base" ] || bad="$bad, 정본($CONTRACT_FILE — 적용 전 ${base:0:12} 이 아니다)"
  [ "$(_contract_change_ledger)" = "$l0" ] && [ "$(contract_state_get '.pending == null')" = true ] || bad="$bad, ledger·수용 marker($CONTRACT_STATE — 적용 전이 아니다)"
  _contract_change_live_prefix_ok "$l0" \
    || bad="$bad, 원장($DECISIONS_JOURNAL — 앞 $(jq -r '.lines' <<< "$l0")줄이 적용 전 ledger 지문이 아니다)"
  if [ -n "$req" ]; then
    # 보류를 푼 요청은 적용 전처럼 dispatch 할 수 있어야 한다: 요청 기록이 그 요청의 온전한 객체이고, 활성 pending 이 그 요청 파일을 가리키는 온전한 포인터이며,
    #   상태가 PREPARED 다. 훅이 dispatch 를 시작한 상태(DISPATCHING·DISPATCHED·RESULT_READY — 포인터가 남는다)는 이 계획이 보류하지 않았거나 보류를 푼 기록이 있을 때만 받는다.
    #   보류 그대로·종결·알 수 없는 상태, 포인터 없는 진행 상태는 되돌림 뒤에 있을 수 없다
    rs="$(_contract_change_json "$reqp" '.request_id + "|" + .state')" || rs=""
    ps="$(_contract_change_json "$(native_pending_file)" '.request_id + "|" + .request_path')" || ps=""
    held="$(jq -r 'any(.steps[]?; . == "REQUEST_HELD")' "$CONTRACT_CHANGE_TXN")"
    [ "$(_contract_change_json "$reqp" 'any(.contract_change[]?; .plan_id == $id and .to == "HELD_FOR_CONTRACT_CHANGE")' --arg id "$id")" != true ] || held=true
    case "$rs" in
      "$req|PREPARED") [ "$ps" = "$req|$reqp" ] || bad="$bad, 요청 $req 이 PREPARED 인데 pending 포인터($(native_pending_file))가 그 요청 파일을 가리키는 온전한 포인터가 아니다(지금 ${ps:-없음})";;
      "$req|DISPATCHING"|"$req|DISPATCHED"|"$req|RESULT_READY")
        { [ "$held" != true ] || [ "$(_contract_change_json "$reqp" '[.contract_change[]? | select(.plan_id == $id)] | last | (.from + ">" + .to)' --arg id "$id")" = "HELD_FOR_CONTRACT_CHANGE>PREPARED" ]; } \
          && [ "$ps" = "$req|$reqp" ] || bad="$bad, 요청 $req 이 ${rs#"$req|"} 인데 이 계획이 보류를 푼 기록이 없거나 pending 포인터가 그 요청을 가리키지 않는다(지금 ${ps:-없음})";;
      "$req|HELD_FOR_CONTRACT_CHANGE") bad="$bad, 요청 $req 이 아직 HELD_FOR_CONTRACT_CHANGE 다(pending ${ps:-없음} — 보류를 풀려면 그 요청의 pending 포인터가 필요하다)";;
      *) bad="$bad, 요청 $req 의 기록(${reqp:-경로 없음})이 없거나 그 요청의 온전한 객체가 아니거나, 되돌림 뒤에 있을 수 없는 상태다(${rs:-읽을 수 없음})";;
    esac
  fi
  case "$dsha" in
    ""|MISSING)   # 고정한 초안이 없다(결정만의 적용·고정 전 중단·이미 치워진 초안) — 입력 사본에 초안·기준 sha 가 있으면 기록에 없는 것이다
      for f in "$inp/contract-draft.toon" "$inp/contract-draft.base"; do [ ! -e "$f" ] || bad="$bad, 고정 기록에 없는 파일($f)"; done;;
    *)
      if [ "$(contract_file_sha "$CONTRACT_DRAFT")" = "$dsha" ]; then f="$CONTRACT_DRAFT_BASE"
      elif [ "$(contract_file_sha "$inp/contract-draft.toon")" = "$dsha" ]; then f="$inp/contract-draft.base"
      else f=""; bad="$bad, 고정한 초안(sha ${dsha:0:12})이 제자리($CONTRACT_DRAFT)에도 입력 사본($inp)에도 없다"; fi
      if [ -n "$f" ]; then
        case "$bsha" in
          "") bad="$bad, 고정한 기준 sha 지문(기록에 없어 대조할 수 없다)";;
          *) [ "$(_contract_change_file_sha "$f")" = "$bsha" ] || bad="$bad, 기준 sha($f — 초안과 함께 $( [ "$bsha" = MISSING ] && echo '없어야 한다' || echo "있어야 한다, sha ${bsha:0:12}"))";;
        esac
      fi;;
  esac
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="중단된 계약 변경 적용($id)의 되돌림을 마치지 않고 멈춘다 — ${bad#, }. 적용 기록($CONTRACT_CHANGE_TXN)과 입력 사본($inp)은 그대로다. 어긋난 것을 적용 전 내용·상태로 되돌리면 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 3; }
  mv "$CONTRACT_CHANGE_TXN" "$CONTRACT_CHANGE_DIR/aborted-$id-$stamp.json" || return 1
}

# 다음 실행의 복구(G0, 수용 marker 복구 뒤). 반환: 0 기록 없음·복구됨 / 1 판단 불가(CONTRACT_CHANGE_DETAIL — 멈춘다) / 2 환경 오류
#   (정본, ledger) 쌍으로 판정한다 — 정본이 그대로인 적용(no-op 초안 + 새 결정)도 ledger 로 커밋을 가린다:
#     (후보, 적용 뒤) → 커밋됨, 남은 단계 / (후보≠기준, 적용 전) → 정본만 바뀜, ledger 를 마저 / (기준, 적용 전) → 되돌림 / 그 밖 → 멈춤
_contract_change_finish_rc() { local r=0; contract_change_finish || r=$?; case "$r" in 0) return 0;; 3) return 1;; *) return 2;; esac; }
contract_change_recover() {
  local cur base cand phase led l0 l1 rr=0
  contract_change_hold_recover || return $?
  contract_change_restore_recover || return $?
  [ -f "$CONTRACT_CHANGE_TXN" ] || return 0
  _contract_change_txn_ok || return 1
  _contract_change_txn_plan_ok || rr=$?   # ledger 를 마저 쓰는 단계도 기록 값(입력 경로)으로 움직인다 — 어느 단계보다 먼저 승인과 대조한다
  case "$rr" in 0) ;; 3) return 1;; *) return 2;; esac
  phase="$(jq -r '.phase' "$CONTRACT_CHANGE_TXN" 2>/dev/null)" || { CONTRACT_CHANGE_DETAIL="트랜잭션 기록($CONTRACT_CHANGE_TXN)을 읽지 못함"; return 1; }
  case "$phase" in COMMITTED|DONE) _contract_change_finish_rc; return $?;; esac   # DONE: 완료 기록 뒤 보관 이동만 남았다 — 같은 완료 대조를 거친다
  cur="$(_contract_change_file_sha "$CONTRACT_FILE")"; base="$(jq -r '.base_canonical_sha256' "$CONTRACT_CHANGE_TXN")"; cand="$(jq -r '.candidate_canonical_sha256' "$CONTRACT_CHANGE_TXN")"
  led="$(_contract_change_ledger)" && l0="$(jq -cS '.ledger_before' "$CONTRACT_CHANGE_TXN")" && l1="$(jq -cS '.ledger_after' "$CONTRACT_CHANGE_TXN")" || return 2
  if [ "$cur" = "$cand" ] && { [ "$cur" != "$base" ] || [ "$led" != "$l0" ]; }; then
    jq -e '(.relock == false) or (has("manifests_before") and has("relock_locks"))' "$CONTRACT_CHANGE_TXN" >/dev/null \
      || { CONTRACT_CHANGE_DETAIL="정본 또는 ledger가 바뀌었으나 커밋 전 lock 재확정 증거가 없다. 기록을 확인한 뒤 재실행한다"; return 1; }
  fi
  if [ "$cur" = "$cand" ] && [ "$led" = "$l1" ] && { [ "$cur" != "$base" ] || [ "$l1" != "$l0" ]; }; then
    _contract_change_txn_set '.phase = "COMMITTED" | .steps += ["COMMITTED(recovered)"]' || return 2
    _contract_change_finish_rc; return $?
  fi
  if [ "$cur" = "$cand" ] && [ "$cur" != "$base" ] && [ "$led" = "$l0" ]; then
    _contract_change_ledger_commit || { CONTRACT_CHANGE_DETAIL="중단된 계약 변경 적용($(jq -r '.plan_id' "$CONTRACT_CHANGE_TXN"))을 마저 하지 못한다: $CONTRACT_CHANGE_DETAIL"; return 1; }
    _contract_change_txn_set '.phase = "COMMITTED" | .steps += ["LEDGER_COMMITTED(recovered)"]' || return 2
    _contract_change_finish_rc; return $?
  fi
  if [ "$cur" = "$base" ] && [ "$led" = "$l0" ]; then
    contract_change_rollback || rr=$?
    case "$rr" in 0) return 0;; 3) return 1;; *) return 2;; esac
  fi
  CONTRACT_CHANGE_DETAIL="중단된 계약 변경 적용($(jq -r '.plan_id' "$CONTRACT_CHANGE_TXN"))의 기록이 있는데 (정본 ${cur:0:12}, ledger $led)가 적용 전(${base:0:12}, $l0)·후(${cand:0:12}, $l1) 어느 쪽도 아니다 — 정본과 ledger 를 기록의 적용 전 또는 적용 후 쌍으로 되돌린 뒤 재실행한다(기록: ${ROOT:+$ROOT/}$CONTRACT_CHANGE_TXN). 자동 원복·모델 호출 없음"
  return 1
}
