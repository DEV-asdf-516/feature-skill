#!/usr/bin/env bash
# 기록된 워커 결과를 재사용할 수 있는지 판정한다.

# 구조적으로 유효한 DONE 도 현행 unit 의 handoff 문맥에 맞아야 재사용할 수 있다.
unit_resume_handoff_guard() { # unit-id result-json
  worker_handoff_context_valid "$2" "$1" && return 0
  [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_stop_verdict "$1" 1 WORKER_OUTCOME_UNCERTAIN "$2"
  stop_need_user WORKER_OUTCOME_UNCERTAIN "unit $1: 직전 DONE 결과($2)가 현재 handoff 의무와 일치하지 않는다(WORKER_HANDOFF_INVALID) — 테스트-only 재개·자동 재호출·자동 원복 없음. 결과와 현행 송신/수신 의무를 확인하라"
}

unit_find_resume_point() {
  # ---------- 재개 판정: 대화 진도가 아니라 결과 JSON + 실제 tree ----------
  # 직전 시도의 마지막 결과(worker → test-fix-NN 순)가 유효한 DONE 이고 그 after-tree 가 현재 tree 와 같으면
  # CLI 호출은 끝났고 targeted test 전(또는 중)에 죽은 것이다 — 같은 워커를 재호출하지 않고 테스트부터 재개한다.
  # 건너뛴 호출 몫의 범위 게이트(전체 scope + unit scope)는 모델 호출 0회로 여기서 다시 돈다.
  local latest="" last_attempt=""
  cur_tree="$(snapshot_worktree_tree)" || env_error "unit $id: 작업 트리 스냅샷 실패"
  [ ! -f "$unit_dir/worker-result.json" ] || latest=worker
  [ ! -f "$unit_dir/worker-before.tree" ] || last_attempt=worker
  for ((fix_i=1; fix_i<=MAX_TEST_RETRIES; fix_i++)); do
    fix_tag="test-fix-$(printf '%02d' "$fix_i")"
    [ ! -f "$unit_dir/$fix_tag-before.tree" ] || last_attempt="$fix_tag"
    [ -f "$unit_dir/$fix_tag-result.json" ] || break
    latest="$fix_tag"; fixes=$fix_i
  done
  # 활성 복구 중에 버린 요청: 버린 시도임이 증명되고 그 뒤 작업 트리가 그대로면 그 시도를 보관하고 시도가 없던 것으로 진행한다. 증명이 없거나 첫 워커 요청이 아니면 아래에서 그대로 멈춘다.
  local unproven=""
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -z "$np_tag" ] && [ -n "$last_attempt" ] && [ ! -e "$unit_dir/$last_attempt-after.tree" ]; then
    if ! unproven="$(chain_recovery_wip_evidence "$id")"; then
      unproven=" $(chain_recovery_blocked_text "$unproven")."
    elif [ "$cur_tree" != "$(cat "$unit_dir/worker-before.tree")" ]; then
      unproven=" $(chain_recovery_blocked_text "$(chain_recovery_blocked WORKTREE_CHANGED "$id" worker "$unit_dir/worker-before.tree")")."
    else
      unproven=""
      if chain_recovery_retire_discarded_worker "$id"; then
        log "unit $id: 복구 중에 버린 워커 요청임을 확인 — 그 시도를 복구 보관본으로 옮기고 새 요청을 발행한다"
        last_attempt=""
      fi
    fi
  fi
  # Reconcile durable acceptances before the retry counter can lose a
  # numbered slot whose local files disappeared, even if its tree was a no-op.
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    chain_recovery_numbered_acceptances_current "$id" "$unit_dir" "$fixes" ||
      chain_recovery_order_uncertain "$id"
    # The reusable worker slot can still contain the open question here, not
    # the forthcoming DONE answer. Verify every earlier numbered result before
    # permitting either a new answer delivery or its native continuation.
    if [[ "$np_tag" != test-fix-* ]] && chain_recovery_open_worker_gap "$id"; then
      for ((fix_i=1; fix_i<=fixes; fix_i++)); do
        fix_tag="test-fix-$(printf '%02d' "$fix_i")"
        chain_recovery_fold_fix_status "$id" "$unit_dir" "$fix_tag" >/dev/null ||
          chain_recovery_order_uncertain "$id"
      done
      if [ "$(doc_gap_field '.result')" = "$unit_dir/worker-result.json" ]; then
        # The numbered slot can be intact while the question recorded for
        # that slot no longer agrees with this answer's prior_gaps.
        chain_recovery_gap_numbered_ancestor "$id" "$unit_dir" "$(doc_gap_field '.event_id')" >/dev/null ||
          chain_recovery_order_uncertain "$id"
      fi
    fi
  fi
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -z "$np_tag" ] &&
     [[ "$latest" == test-fix-* ]] && [ "$latest" = "$last_attempt" ]; then
    if chain_recovery_gap_worker_supersedes "$id" "$latest" "$unit_dir" "$cur_tree"; then
      # Keep the earlier fix records and their budget; resume the newer DONE.
      latest=worker; last_attempt=worker
    elif ! chain_recovery_worker_accepted "$id" "$latest" "$unit_dir" &&
         chain_recovery_gap_answer_already_accepted "$id" "$latest" "$unit_dir"; then
      # No later numbered DONE superseded this answer. Missing proof must
      # not send the accepted worker through the fresh/late dispatch path.
      chain_recovery_order_uncertain "$id"
    fi
  fi
  # A captured native request has its original delivery token; only a fresh
  # dispatch must stop here when that event was already issued.
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -z "$np_tag" ] &&
     chain_recovery_open_worker_gap "$id" &&
     chain_recovery_gap_dispatch_seen "$(doc_gap_field '.event_id')"; then
    local answered_source
    answered_source="$(doc_gap_field '.result')" || chain_recovery_order_uncertain "$id"
    answered_source="${answered_source##*/}"
    chain_recovery_gap_answer_already_accepted "$id" "${answered_source%-result.json}" "$unit_dir" ||
      chain_recovery_order_uncertain "$id"
  fi
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ -z "$np_tag" ] && [ -n "$last_attempt" ]; then
    # A later fix may have started without producing a result; do not fall
    # back to an earlier successful turn, nor treat an external revert as
    # permission to call an already accepted worker again.
    local accepted_receipt
    accepted_receipt="$(chain_recovery_result_dir)/results/$id/accepted-$last_attempt" || chain_recovery_order_uncertain "$id"
    if [ "$last_attempt" != "$latest" ] ||
       { { [ -e "$accepted_receipt" ] || [ -L "$accepted_receipt" ]; } &&
         ! chain_recovery_worker_accepted "$id" "$last_attempt" "$unit_dir"; } ||
       { chain_recovery_worker_accepted "$id" "$last_attempt" "$unit_dir" &&
         [ "$(cat "$unit_dir/$last_attempt-after.tree")" != "$cur_tree" ]; }; then
      chain_recovery_stop_verdict "$id" 1 WORKER_OUTCOME_UNCERTAIN "$unit_dir/$last_attempt-before.tree" "$accepted_receipt"
      stop_need_user WORKER_OUTCOME_UNCERTAIN "unit $id: 마지막 복구 워커 시도 또는 수용 시점과 현재 소스가 다릅니다. 작업과 기록은 그대로이며 자동 재호출하지 않았습니다.$unproven"
    fi
  fi
  if [ -n "$np_tag" ]; then
    :   # native 요청 재실행 pass — 아래에서 같은 호출 지점으로 바로 간다
  elif [ -n "$latest" ] && worker_result_valid "$unit_dir/$latest-result.json" \
     && [ -f "$unit_dir/$latest-after.tree" ] && [ "$(cat "$unit_dir/$latest-after.tree")" = "$cur_tree" ] \
     && jq -e '.status=="DONE"' "$unit_dir/$latest-result.json" >/dev/null 2>&1; then
    # 유효한 UNDECIDED 결과 + tree 일치는 DOC_GAP 해결 후 재개 — resume 이 아니라 워커 턴을 다시 돈다(아래 일반 경로)
    # 계약 게이트: 그 DONE 결과는 '워커가 그때 받은 계약'에 대한 것이다. 문서 절·사용자 결정·unit JSON 이 그 뒤 바뀌었으면 테스트만 다시 돌려 완료시키지 않고
    # 워커 턴을 다시 돈다(변경 계약 diff 전달 → 기존 구현 대조). tree 가 같다는 사실은 계약이 같다는 증거가 아니다.
    if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
      chain_recovery_worker_accepted "$id" "$latest" "$unit_dir" || {
        chain_recovery_stop_verdict "$id" 1 WORKER_OUTCOME_UNCERTAIN "$unit_dir/$latest-result.json" "$(chain_recovery_result_dir)/results/$id"
        stop_need_user WORKER_OUTCOME_UNCERTAIN "unit $id: 현재 복구 세대가 수용한 결과인지 확인할 수 없습니다. 예전 결과를 완료 처리하거나 같은 워커를 자동 재호출하지 않았습니다."
      }
      if [ -f "$unit_dir/worker-rerun-owed.json" ] && unit_worker_contract_current "$id" "$unit_dir"; then
        unit_resume_handoff_guard "$id" "$unit_dir/$latest-result.json"
        mv "$unit_dir/worker-rerun-owed.json" "$unit_dir/worker-rerun-owed.used.$(date '+%Y%m%d-%H%M%S').json" ||
          env_error "unit $id: 수용된 복구 워커의 재실행 의무 기록 실패"
      fi
    fi
    if [ -f "$unit_dir/worker-rerun-owed.json" ]; then
      log "unit $id: 확정 재검증이 실패해 워커 재실행이 남아 있다($(jq -r '.reason // "-"' "$unit_dir/worker-rerun-owed.json" 2>/dev/null)) — 테스트-only 재개 금지, 워커 턴부터"
    elif unit_worker_contract_current "$id" "$unit_dir"; then
      # 최신 DONE 자체가 현행 수신 의무를 확인해야 한다. 이전 worker ACK 와 합쳐 누락한 test-fix ACK 를 채우지 않는다.
      unit_resume_handoff_guard "$id" "$unit_dir/$latest-result.json"
      resume_tag="$latest"
    else
      log "unit $id: 직전 결과($latest)의 tree 는 일치하지만 워커가 받은 계약과 현재 계약이 다르다${UC_WHY:+ ($UC_WHY)} — 테스트-only 재개 금지, 워커 턴부터"
    fi
  elif [ -n "$last_attempt" ] && [ ! -f "$unit_dir/$last_attempt-after.tree" ] \
       && { [ -n "${CHAIN_RECOVERY_ID:-}" ] || [ "$cur_tree" != "$(cat "$unit_dir/$last_attempt-before.tree")" ]; }; then
    # run_worker 는 CLI 반환 직후(게이트 전에) after-tree 를 기록한다 — before-tree 만 있고 after-tree 가 없는 시도는
    # CLI 호출 중에 죽은 것이고, 그 위에 tree 까지 바뀌었으면 세션이 얼마나 진행됐는지 알 수 없다.
    # (게이트 중단·실행 실패는 after-tree 가 남으므로 여기 걸리지 않고 기존 가드·재호출 규칙을 따른다.)
    [ -z "${CHAIN_RECOVERY_PLAN:-}" ] || chain_recovery_stop_verdict "$id" 1 WORKER_OUTCOME_UNCERTAIN "$unit_dir/$last_attempt-before.tree"
    stop_need_user WORKER_OUTCOME_UNCERTAIN "unit $id: 직전 시도($last_attempt)가 CLI 호출 중에 중단됐고(after-tree 없음) 작업 트리만으로 직전 호출의 완료 여부를 확인할 수 없다 — 대화 세션이 얼마나 진행됐는지 알 수 없으므로 새 세션을 만들거나 같은 세션을 자동 재호출하지 않고 원복도 하지 않는다. 변경을 확인한 뒤 호출 전 tree 로 명시적으로 되돌리고 재실행하거나, 변경을 유지하려면 사용자가 정리 방식을 명시하라.$unproven"
  fi
}
