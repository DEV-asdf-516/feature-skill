#!/usr/bin/env bash
# 검증한 워커 턴을 현재 세션의 수용 기록에 반영한다.

worker_accept_turn() {
  # ---------- 결과 수용: 모든 게이트(index·manifest·기준선·write-set)와 결과 계약 검사·반복 미결정 판정을 지난 뒤에만 ----------
  # 세션 확정은 어댑터 공용 role_session_accept 가 한다 — claude 는 .new 세션 ID 커밋, codex 는 원장 .new 확정 + resume marker 해제.
  # 워커는 세션 재사용이 계약이므로 수용 실패(codex thread.started 미확정 등)는 조용히 fresh 로 돌지 않고 명시적으로 멈춘다.
  # UNDECIDED 결과도 유효한 턴이다(사용자 결정 뒤 같은 세션이 이어 받는다) — 수용은 status 와 무관하게 여기서 한다.
  # 수용 label 은 전달 기록의 호출 label 과 같아야 한다 — 다음 호출의 생략 판정이 기록의 call 과 원장의 마지막 수용 label 을 대조한다
  if [ "$status" = UNDECIDED ] && [ -n "$unit_id" ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    local recovery_accept compaction extras worker_backend worker_identity
    compaction="$(readonly_role_compaction_state WORKER "$raw" "$FEATURE_WORKER_SESSION" "$raw.capture.json")"
    extras="$(jq -c '.record_extras // null' <<< "$delivery" 2>/dev/null)" || extras=null
    worker_backend="$(role_backend WORKER)" &&
      worker_identity="$(chain_recovery_gap_session_id "$worker_backend" "$FEATURE_WORKER_SESSION")" ||
      env_error "복구 워커의 실제 대화 ID를 확정하지 못했다"
    recovery_accept="$(jq -nc --arg key "$FEATURE_WORKER_SESSION" --arg label "$tag-$stamp" \
      --arg backend "$worker_backend" --arg cli "$(role_cli WORKER)" --arg identity "$worker_identity" \
      --arg generation "$(worker_journal_generation)" --arg native "${NATIVE_LAST_REQUEST_ID:-}" \
      --arg compaction "$compaction" --argjson extras "${extras:-null}" \
      '{key:$key,label:$label,backend:$backend,cli:$cli,identity:$identity,generation:$generation,native:$native,compaction:$compaction,extras:$extras}')" ||
      env_error "복구 워커 세션 수용 근거 기록 실패"
    # Make the exact validated result and question recoverable before accepting
    # the session. Initial execution and restart use the same publisher.
    doc_gap_record_worker "$result" "$unit_id" "${DOC_GAP_REVIEW:-}" "$after_tree" "$answered_gap_binding" "$recovery_accept" ||
      env_error "복구 doc-gap-resume.json 발행 실패"
    recovery_gap_published=1
  else
    role_session_accept WORKER "$FEATURE_WORKER_SESSION" "$tag-$stamp" \
      || env_error "워커 세션 수용(role_session_accept) 실패 — 이번 호출의 세션을 확정하지 못했다(codex 면 thread.started.thread_id 미확정). 자동 fresh 전환 없음"
    # 이 호출의 압축 관측(true/false/unknown — backend 별 의미는 readonly_role_compaction_state)과 함께 실은 블록을 세션 항목에 합친다. false 만 다음 호출의 생략을 허용한다
    local worker_compaction record_extras
    worker_compaction="$(readonly_role_compaction_state WORKER "$raw" "$FEATURE_WORKER_SESSION" "$raw.capture.json")"
    record_extras="$(printf '%s' "$delivery" | jq -c '.record_extras // null' 2>/dev/null)" || record_extras=null
    delivery_record_accept "$WORK_DIR/worker-delivered.json" "$FEATURE_WORKER_SESSION" "$tag-$stamp" "$worker_compaction" "$(worker_journal_generation)" "${record_extras:-null}" \
      || env_error "워커 전달 기록(worker-delivered.json) 수용 기록 실패"
    # 수용 뒤 저널 갱신: claude 는 세션 ID 동기화(+결속), codex 는 결속 여부만 — thread_id 는 원장에만 둔다
    worker_session_sync_id || env_error "worker-session.json 세션 ID 동기화 실패"
    worker_session_mark_bound || env_error "worker-session.json 세션 결속(session_bound) 기록 실패"
  fi
  if [ "$status" = DONE ] && [ -n "$unit_dir" ] && [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    chain_recovery_accept_worker "$unit_id" "$tag" "$unit_dir" "$answered_gap_binding" || env_error "unit $unit_id: 복구 워커 결과 수용 기록 실패"
    [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != after-worker-accept ] || exit 97
  fi
}
