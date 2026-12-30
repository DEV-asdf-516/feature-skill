#!/usr/bin/env bash
# 수용된 사용자 리뷰 결정을 해당 리뷰 시도에 연결한다.

# ---------- 사용자 리뷰 결정 대기·수용 상태 (모델 호출 전) ----------
# 체크포인트가 NONE 이어도 대기 중인 결정이 있으면 새 유료 attempt 를 열지 않는다 — 러너 밖에서 이 루프만 실행해도 같은 게이트다.
review_stop() { # status
  jq -n --arg s "$1" --arg id "$(review_escalation_field '.escalation_id' 2>/dev/null)" '{phase:"impl", status:$s, escalation_id:$id}' > "$WORK_DIR/state.json"
  exit 2
}

review_resolution_gate() {
  local rr_drift
  require_review_resolution_guard_resolved || review_stop REVIEW_RESOLUTION_TAMPERED
  rr_step="$(review_escalation_step)"; rr_new_attempt_used=0
  if [ "$rr_step" = CORRUPT ]; then
    echo "[STOP] REVIEW_ESCALATION_CORRUPT: $(review_escalation_corrupt_detail)" >&2
    review_stop REVIEW_ESCALATION_CORRUPT
  fi
  if [ "$NEW_ATTEMPT" = 1 ] && review_escalation_open; then
    echo "[$(date '+%F %T')] 명시적 새 리뷰 시도(--new-attempt) — 리뷰 결정 대기($(review_escalation_field '.escalation_id'), $rr_step)를 SUPERSEDED 로 닫고 새 attempt Round 1 부터 리뷰"
    review_escalation_supersede "explicit new review attempt" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
    rr_step=SUPERSEDED; rr_new_attempt_used=1
  fi
  case "$rr_step" in
    WAITING_USER)
      echo "[STOP] REVIEW_ESCALATION: 리뷰 결정 대기 중 — 리뷰어·수정자를 부르지 않는다. $(review_escalation_detail)" >&2
      review_stop REVIEW_ESCALATION;;
    CONTRACT_CHANGE_PENDING)
      if [ -z "$(review_escalation_drift contract)" ]; then
        echo "[STOP] REVIEW_CONTRACT_CHANGE_PENDING: 사용자가 CONTRACT_CHANGE 로 답했지만 계약 입력이 아직 그대로다 — 계약을 바꾼 뒤 재실행(기존 재합의 경로)" >&2
        review_stop REVIEW_CONTRACT_CHANGE_PENDING
      fi
      review_escalation_supersede "contract changed after CONTRACT_CHANGE" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
      rr_step=SUPERSEDED;;
    RESOLVED)
      rr_drift="$(review_escalation_drift)"
      if [ -n "$rr_drift" ]; then
        echo "[STOP] REVIEW_RESOLUTION_STALE: 수용한 리뷰 결정($(review_escalation_field '.escalation_id'))을 새 attempt 에 잇기 전에 전제가 바뀌었다: $(printf '%s' "$rr_drift" | paste -sd, -) — 다른 소스·계약에 적용하지 않는다. 되돌리거나 --new-attempt" >&2
        review_stop REVIEW_RESOLUTION_STALE
      fi;;
  esac
}

# 수용된 리뷰 결정 → 새 attempt 연결. 원본 리뷰를 직전 리뷰로(이름이 reviewer-round-NN 이 아니다 — 리뷰어가 이 attempt 에서 낸 출력이 아니므로 승인 근거가 되지 않는다),
# FIX 이슈만 담은 수정자 입력을 따로 둔다. 연결 기록 → 체크포인트 → CONSUMED 순서라 중간에 멈춘 재실행은 같은 attempt 를 다시 잇는다(결정 재소비 없음).
review_link_resolution() {
  local rr_id rr_d rr_dir rr_fix_ids rr_fixer
  rr_id="$(review_escalation_field '.escalation_id')"
  for rr_d in "$WORK_DIR"/reviews/impl-attempt-*; do
    if [ "$(jq -r '.escalation_id // ""' "$rr_d/$REVIEW_RESOLUTION_LINK" 2>/dev/null)" = "$rr_id" ]; then attempt="$((10#${rr_d##*impl-attempt-}))"; fi
  done
  if [ -z "$attempt" ]; then
    attempt=1
    while [ -d "$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$attempt")" ]; do attempt=$((attempt + 1)); done
  fi
  rr_dir="$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$attempt")"
  prev_review="$(review_escalation_field '.review')"; prev_tree="$(review_escalation_field '.tree')"
  rr_fix_ids="$(jq -c '.resolution.fix_ids' "$REVIEW_ESCALATION")"
  if [ ! -f "$rr_dir/$REVIEW_RESOLUTION_LINK" ]; then
    mkdir -p "$rr_dir" || exit 1
    rr_fixer=""
    if [ "$(jq 'length' <<< "$rr_fix_ids")" -gt 0 ]; then
      rr_fixer="$rr_dir/$REVIEW_RESOLUTION_FIXER_INPUT"
      jq --argjson ids "$rr_fix_ids" --argjson e "$(review_resolution_ledger_entry "$rr_id")" '
        .issues |= [.[] | .id as $i | select($ids | index([$i]) != null) | ($e.resolutions[] | select(.issue_id == $i)) as $r
          | . + {user_resolution:{action:"FIX", note:$r.note, note_status:"비규범 참고 — required_outcome·REQUIRED·material 계약을 바꾸지 않는다"}}]' \
        "$prev_review" > "$rr_fixer.tmp" && mv "$rr_fixer.tmp" "$rr_fixer" || { echo "[FAIL] 리뷰 결정의 수정자 입력 기록 실패" >&2; exit 1; }
    fi
    jq -n --slurpfile p "$REVIEW_ESCALATION" --arg fixer "$rr_fixer" --arg fixer_sha "$([ -z "$rr_fixer" ] || sha256_stdin < "$rr_fixer")" --arg now "$(date '+%FT%T%z')" \
      '$p[0] as $p | {version:1, escalation_id:$p.escalation_id, resolution_sha256:$p.resolution.resolution_sha256, source_review:$p.review, source_review_sha256:$p.review_sha256,
        source_tree:$p.tree, source_attempt:$p.attempt, source_round:$p.round, fix_ids:$p.resolution.fix_ids, dispute_ids:$p.resolution.dispute_ids,
        fixer_review:$fixer, fixer_review_sha256:$fixer_sha, linked_at:$now}' > "$rr_dir/$REVIEW_RESOLUTION_LINK.tmp" \
      && mv "$rr_dir/$REVIEW_RESOLUTION_LINK.tmp" "$rr_dir/$REVIEW_RESOLUTION_LINK" || { echo "[FAIL] 리뷰 결정 연결 기록 실패" >&2; exit 1; }
  fi
  if [ "$(jq 'length' <<< "$rr_fix_ids")" -gt 0 ]; then round=1; next_step=FIXER_PENDING; else round=2; next_step=REVIEWER_PENDING; fi
  save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$(compute_fixer_resume_fingerprint)"
  review_escalation_set '.next_step="CONSUMED" | .consumed={attempt:$a, at:$now_}' --argjson a "$attempt" || { echo "[FAIL] review-escalation-resume.json 갱신 실패" >&2; exit 1; }
  prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
  echo "[$(date '+%F %T')] 사용자 리뷰 결정($rr_id: FIX $(jq -r 'join(",")' <<< "$rr_fix_ids"), DISPUTE $(review_escalation_field '.resolution.dispute_ids | join(",")')) → attempt $attempt round $round / $next_step (검증자·디자이너·워커 호출 없음)"
}

review_load_resolution_history() {
  local rr_why rr_carry_rc
  rr_linked=0; rr_carried=0
  if rr_why="$(review_resolution_link_identity "$ATTEMPT_DIR")"; then
    rr_linked=1
  elif [ $? -eq 2 ]; then
    echo "[STOP] REVIEW_RESOLUTION_TAMPERED: $rr_why — 리뷰어·수정자를 부르지 않는다(자동 복구 없음)" >&2
    review_stop REVIEW_RESOLUTION_TAMPERED
  fi
  # 결정으로 이어진 attempt 가 코드 변경으로 끝나 새 attempt 가 열렸으면 그 결정을 참고 이력으로 잇는다(명시적 새 리뷰 시도는 잇지 않는다)
  if [ "$rr_linked" = 0 ]; then
    if [ "$rr_new_attempt_dir" = 1 ] && [ "$NEW_ATTEMPT" != 1 ] && [ "$attempt" -gt 1 ]; then
      rr_carry_rc=0; review_resolution_carry_into "$ATTEMPT_DIR" || rr_carry_rc=$?
      case "$rr_carry_rc" in
        0)
          echo "[$(date '+%F %T')] 사용자 리뷰 결정 이력($(review_escalation_field '.escalation_id'))을 attempt $attempt 에 참고 이력으로 승계 — 리뷰어는 지금의 코드·계약으로 독립 판정한다"
          [ -z "$REVIEW_RESOLUTION_CARRY_DRIFT" ] \
            || echo "[WARN] 결정 이후 계약 입력이 바뀐 채 이력을 승계함($REVIEW_RESOLUTION_CARRY_DRIFT) — 리뷰어 입력에 근거를 현재 계약으로 다시 확인하라는 경고를 붙인다(자동 적용 없음)";;
        1) ;;
        *) echo "[FAIL] 결정 이력 승계 기록 저장 실패($ATTEMPT_DIR/$REVIEW_RESOLUTION_CARRY) — 이력 없이 리뷰어를 부르지 않는다. 재실행하면 이 빈 attempt 를 건너뛰고 다시 승계한다" >&2; exit 1;;
      esac
    fi
    if rr_why="$(review_resolution_carry_identity "$ATTEMPT_DIR")"; then
      rr_carried=1
    elif [ $? -eq 2 ]; then
      echo "[STOP] REVIEW_RESOLUTION_TAMPERED: $rr_why — 리뷰어·수정자를 부르지 않는다(자동 복구 없음)" >&2
      review_stop REVIEW_RESOLUTION_TAMPERED
    fi
  fi
}
