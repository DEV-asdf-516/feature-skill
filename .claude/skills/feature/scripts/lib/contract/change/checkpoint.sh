#!/usr/bin/env bash
# 계약 변경 시 기존 체크포인트의 유효성을 보호한다.

# ---------- 체크포인트 무결성(증거 유실 탐지) ----------
# 체크포인트를 옮기는 명시 재시작 자체는 기존 경로다(gap 체크포인트를 치우고 impl 재합의). 막는 것은 그 이동으로 **완료 작업이 기대는 증거**가 사라지는 경우다:
#   범위 확장: 원장의 승인된 DOC_GAP 범위 확장 경로가 이미 lock 에 들어가 완료 unit 의 범위가 됐는데, 지금 gap 체크포인트에 그 근거가 없다 —
#     이대로 진행하면 projection 에서 그 경로가 빠져 완료 unit 이 다시 실행된다(사례 1). 적용 전 확장(lock 에 없음)·현재 gap 의 답은 해당하지 않는다.
#   impl 합의: 워커 진입 lock 이 있는데 consensus-impl.json·user-escalation-resume-impl.json 이 둘 다 없다 — 워커 진입은 impl 합의 뒤에만 일어난다.
# 반환: 0 / 1 (CONTRACT_CHANGE_REASON·CONTRACT_CHANGE_DETAIL)
contract_checkpoint_integrity() {
  local orph
  CONTRACT_CHANGE_REASON=""; CONTRACT_CHANGE_DETAIL=""
  orph="$(contract_change_orphaned_extensions)"
  if [ -n "$orph" ]; then
    CONTRACT_CHANGE_REASON=CHECKPOINT_MISSING
    CONTRACT_CHANGE_DETAIL="완료 작업의 범위가 된 DOC_GAP 범위 확장($orph)의 근거가 gap 체크포인트($DOC_GAP_RESUME)에 없다 — 체크포인트가 옮겨지거나 바뀌었다. 이대로 진행하면 그 경로가 실행 projection 에서 빠져 완료 unit 이 다시 실행된다(최초 실행으로 보지 않는다). 옮긴 체크포인트를 같은 경로로 되돌린 뒤 재실행한다. pending gap 을 닫으려면 파일을 옮기지 말고 --supersede-doc-gap <대상 — --contract-impact 가 보여 준다>(기록 보존, 사용자 승인)을 쓰고, 확장한 범위 자체를 거두려면 계약 변경(초안 → 계획 → 승인 → --contract-change-apply, lock 재확정)으로 한다. 자동 복구·모델 호출 없음"
    return 1
  fi
  if [ -f "$UNITS_MANIFEST_LOCK" ] && [ ! -f "$WORK_DIR/consensus-impl.json" ] && [ ! -f "$(user_escalation_file impl)" ]; then
    CONTRACT_CHANGE_REASON=CHECKPOINT_MISSING
    CONTRACT_CHANGE_DETAIL="워커 진입 lock($UNITS_MANIFEST_LOCK)이 있는데 impl 합의 체크포인트($WORK_DIR/consensus-impl.json · $(user_escalation_file impl))가 없다 — 옮겨지거나 지워졌다. 최초 합의로 보지 않는다(검증자 재호출 없음). 옮긴 파일을 같은 경로로 되돌린 뒤 재실행한다. 자동 복구·모델 호출 없음"
    return 1
  fi
}

# 사용자 결정으로 pending DOC_GAP 체크포인트를 닫는다(파일·gap·범위 확장 기록 보존 — 체크포인트를 옮기는 대신). 처리 중인 native 요청이 있으면 하지 않는다.
#   승인 대상은 체크포인트 하나다: <피처 id>:<gap event_id>:<체크포인트 파일 sha256>(contract_doc_gap_supersede_target). 명령 인자가 지금 체크포인트와 같을 때만 닫는다 —
#   훅(pre_bash_guard.sh)은 그 인자와 1회용 승인 플래그 내용이 같은지를, 러너는 인자와 실제 체크포인트가 같은지를 본다.
# 반환: 0 / 1 대상 없음·거부(CONTRACT_CHANGE_DETAIL) / 2 오류
contract_doc_gap_supersede_target() {
  local fid
  fid="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  [ -f "$DOC_GAP_RESUME" ] || return 1
  printf '%s:%s:%s' "${fid:-none}" "$(jq -r '.event_id // "none"' "$DOC_GAP_RESUME" 2>/dev/null)" "$(sha256_stdin < "$DOC_GAP_RESUME")"
}
# 변경을 유지하며 이 체크포인트를 벗어나는 안내 한 구절(DOC_GAP_SOURCE_CHANGED 등): 파일을 옮기지 않고 대상이 붙은 공식 닫기 명령을 쓴다 —
#   체크포인트를 옮기면 적용된 범위 확장의 근거가 사라져 다음 실행이 CHECKPOINT_MISSING 으로 되돌리라고 한다. 처리 중인 native 요청이 있으면 닫기도 거부된다
contract_doc_gap_keep_hint() {
  local t; t="$(contract_doc_gap_supersede_target 2>/dev/null)" || t="<대상 — --contract-impact 로 확인>"
  printf '사용자 확인·승인 뒤 파일을 옮기지 말고 bash %s/scripts/feature-run.sh%s --runner-approval --supersede-doc-gap %s 로 이 체크포인트를 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상, 파일·답·적용된 범위 확장 기록 보존)' \
    "$SKILL_DIR" "${FEATURE_ID:+ --feature $FEATURE_ID}" "$t"
}
contract_doc_gap_supersede() { # 대상(contract_doc_gap_supersede_target 값)
  local st want="$1" now
  st="$(doc_gap_next_step)"
  case "$st" in
    WAITING_USER|WORKER_PENDING|REVIEW_PENDING) ;;
    *) CONTRACT_CHANGE_DETAIL="닫을 pending DOC_GAP 체크포인트가 없다(단계 ${st:-없음})"; return 1;;
  esac
  now="$(contract_doc_gap_supersede_target)" || { CONTRACT_CHANGE_DETAIL="체크포인트를 읽지 못함"; return 1; }
  [ "$want" = "$now" ] || { CONTRACT_CHANGE_DETAIL="승인한 대상($want)이 지금 체크포인트($now)가 아니다 — 다른 피처·다른 gap 이벤트이거나 승인 뒤 체크포인트가 바뀌었다. 지금 체크포인트를 사용자에게 다시 보이고 승인받는다"; return 1; }
  if native_pending_present; then
    CONTRACT_CHANGE_DETAIL="처리되지 않은 native 요청($(native_pending_field '.request_id'), state $(native_request_field '.state'))이 있다 — 그 요청은 지금 gap 체크포인트 위에서 만들어졌다. 요청을 기존 절차로 처리하거나 사용자 결정 뒤 discard 한 다음 다시 실행한다"
    return 1
  fi
  [ ! -f "$CONTRACT_CHANGE_TXN" ] || { CONTRACT_CHANGE_DETAIL="계약 변경 적용 기록($CONTRACT_CHANGE_TXN)이 남아 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  contract_change_take_approval "$want" || return 1
  doc_gap_supersede "explicit user decision (--supersede-doc-gap $want) at $st" || return 2
  CONTRACT_CHANGE_DETAIL="DOC_GAP 체크포인트($(doc_gap_field '[.gaps[].key] | join(",")'), $st)를 SUPERSEDED 로 닫았다 — 파일·gap·적용된 범위 확장 기록은 그대로다"
}
