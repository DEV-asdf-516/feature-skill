#!/usr/bin/env bash
# 리뷰 체크포인트에서 재사용할 수 있는 진행 지점을 판정한다.

# ---------- round/substep 단위 체크포인트 ----------
# 러너의 run-state.json 은 stage(review) 까지만 기억한다. 리뷰어가 REQUEST_CHANGES 를 정상 출력한 뒤
# 수정자 호출이 실패(모델 ID 오류 등)하면, 재실행이 리뷰어를 다시 부르지 않고 같은 리뷰 JSON 으로
# 수정자만 재시도하도록 attempt/round/다음 단계를 별도 파일에 남긴다.
#   next_step: REVIEWER_PENDING | FIXER_PENDING | APPROVE | REVIEW_OUTPUT_INVALID(무효 출력 대기 — 판정은 reviews/invalid-review.json) | NONE(초기화됨 — 새 attempt 로 시작)
# worktree_fingerprint: FIXER_PENDING/REVIEWER_PENDING 에서는 작업 트리+계약 정본+원장 지문(compute_fixer_resume_fingerprint) —
# 재개 시 달라졌으면 수정자가 일부 고친 뒤 죽은 것이므로 같은 수정을 반복하지 않고 다음 리뷰 라운드로 간다.
# APPROVE 에서는 범위 지문(compute_approval_fingerprint = feature-scope 범위, 없으면 작업 트리 전체) — 같고 리뷰가 실제 APPROVE 일 때만 승인을 재사용한다.
# checker_version: 이 체크포인트를 쓴 루프 검사기 버전(scripts/lib/runtime.sh REVIEW_CHECKER_VERSION). APPROVE 재사용 때 현재와 다르면(필드 없는 옛 체크포인트 포함)
# 저장된 승인 출력을 현재 검사기로 로컬 재검증(모델 0회)한 뒤에만 재사용한다 — 통과하면 버전을 갱신하고, 무효면 새 attempt 로 리뷰한다.
# contract_docs_sha256(APPROVE 만): 그 리뷰가 기준으로 읽은 계약 문서의 내용 지문(scripts/lib/contract/review.sh review_contract_docs_json approval). 승인 재사용은 작업 트리 지문뿐 아니라
# 이 값도 현재와 같아야 한다 — 코드가 그대로여도 계약 문서·사용자 결정·conventions.md 가 바뀌었으면 과거 APPROVE 를 재사용하지 않고 새 attempt 로 리뷰한다(필드 없는 옛 체크포인트 포함).
RESUME_STATE="$WORK_DIR/review-impl.json"
save_review_checkpoint() { # attempt round next_step review tree worktree_fingerprint [contract_docs_json — APPROVE 만]
  jq -n --argjson version "$REVIEW_CHECKPOINT_VERSION" --argjson contract_version "$REVIEWER_CONTRACT_VERSION" --argjson checker_version "$REVIEW_CHECKER_VERSION" \
    --argjson attempt "$1" --argjson round "$2" \
    --arg next_step "$3" --arg review "${4:-}" --arg tree "${5:-}" --arg worktree_fingerprint "${6:-}" --argjson docs "${7:-null}" \
    --arg now "$(date '+%FT%T%z')" \
    '{version:$version, contract_version:$contract_version, checker_version:$checker_version, attempt:$attempt, round:$round, next_step:$next_step,
      review:$review, tree:$tree, worktree_fingerprint:$worktree_fingerprint, contract_docs_sha256:$docs, updated_at:$now}' \
    > "$RESUME_STATE.tmp" && mv "$RESUME_STATE.tmp" "$RESUME_STATE"
}
# 사용자 판단으로 넘어가는 종료(DEADLOCK/MAX_ROUNDS/DOC_GAP)는 코드나 문서가 바뀐 뒤 재진입하므로
# 라운드 중간이 아니라 새 attempt 의 Round 1 부터 시작해야 한다 — 체크포인트를 초기 상태로 되돌린다(파일 삭제 대신 덮어쓰기).
reset_review_checkpoint() { save_review_checkpoint "${attempt:-0}" 0 NONE "" "" ""; }

review_resume_checkpoint() {
  local ck_attempt ck_round ck_step ck_review ck_tree ck_wt_fp cur_wt_fp cur_fix_fp ck_dir refs_ok approve_ok ck_errors
  if ! jq -e --argjson cv "$REVIEW_CHECKPOINT_VERSION" '.version==$cv' "$RESUME_STATE" >/dev/null 2>&1; then
    # 포맷 버전이 다르면 지문의 의미가 다르다 — 비교하지 않고 새 attempt 부터 (건너뛰기 오판 방지)
    echo "[WARN] 리뷰 체크포인트 포맷 버전 불일치(현재 $REVIEW_CHECKPOINT_VERSION) — 새 attempt 로 Round 1 부터 리뷰"
  elif jq -e --argjson v "$REVIEWER_CONTRACT_VERSION" '.contract_version==$v' "$RESUME_STATE" >/dev/null 2>&1; then
    ck_attempt="$(jq -r '.attempt' "$RESUME_STATE")"
    ck_round="$(jq -r '.round' "$RESUME_STATE")"
    ck_step="$(jq -r '.next_step' "$RESUME_STATE")"
    ck_review="$(jq -r '.review // ""' "$RESUME_STATE")"
    ck_tree="$(jq -r '.tree // ""' "$RESUME_STATE")"
    ck_wt_fp="$(jq -r '.worktree_fingerprint // ""' "$RESUME_STATE")"
    cur_wt_fp="$(compute_approval_fingerprint)"
    cur_fix_fp="$(compute_fixer_resume_fingerprint)"
    ck_dir="$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "${ck_attempt:-0}")"
    refs_ok=1
    if [ "$ck_round" -gt 1 ] 2>/dev/null || [ "$ck_step" = FIXER_PENDING ]; then
      { [ -f "$ck_review" ] && [ -n "$ck_tree" ] && git cat-file -e "$ck_tree" 2>/dev/null; } || refs_ok=0
    fi
    case "$ck_step" in
      APPROVE)
        # 트리 지문 일치 + 리뷰 파일이 해당 attempt/round 의 실제 APPROVE 리뷰(현재 계약)일 때만 재사용
        approve_ok=0
        if [ "$ck_wt_fp" = "$cur_wt_fp" ] && [ "$ck_review" = "$ck_dir/reviewer-round-$(printf '%02d' "${ck_round:-0}").json" ] \
           && valid_impl_approve_review "$ck_review" && ! review_approval_docs_current "$RESUME_STATE"; then
          echo "[$(date '+%F %T')] 작업 트리는 승인 당시와 같지만 계약 문서(request/design/implementation/approach·사용자 결정·conventions.md)가 승인 당시와 다르다 — 그 APPROVE 는 다른 계약에 대한 승인이므로 재사용하지 않는다"
        elif [ "$ck_wt_fp" = "$cur_wt_fp" ] && [ "$ck_review" = "$ck_dir/reviewer-round-$(printf '%02d' "${ck_round:-0}").json" ] \
           && valid_impl_approve_review "$ck_review"; then
          approve_ok=1
          if ! jq -e --argjson kv "$REVIEW_CHECKER_VERSION" '.checker_version==$kv' "$RESUME_STATE" >/dev/null 2>&1; then
            # 이 승인은 다른(또는 기록되지 않은) 검사기 버전이 통과시켰다 — 그대로 믿지 않고 저장된 출력을 현재 검사기로 재검증한다(모델 0회).
            # APPROVE 는 issues 가 0개여야 하므로 직전 리뷰·tree 없이도 판정이 같다(issue 가 하나라도 있으면 VERDICT_INCONSISTENT).
            ck_errors="$(validate_review_output "$ck_review" "$ck_round" "" "" "$ck_tree")" || { echo "[FAIL] 승인 출력 재검증 실행 실패(검사기 오류): $ck_review" >&2; exit 1; }
            if [ "$(jq 'length' <<< "$ck_errors")" -gt 0 ]; then
              echo "[WARN] 기존 승인 출력이 현재 검사기(v$REVIEW_CHECKER_VERSION, 체크포인트 v$(jq -r '.checker_version // "없음"' "$RESUME_STATE"))로는 무효 — 승인을 재사용하지 않는다"
              print_review_errors "$ck_errors"
              approve_ok=0
            else
              echo "[$(date '+%F %T')] 기존 승인 출력을 현재 검사기(v$REVIEW_CHECKER_VERSION)로 로컬 재검증 — 유효(리뷰어 호출 없음), 체크포인트의 검사기 버전 갱신"
              save_review_checkpoint "$ck_attempt" "$ck_round" APPROVE "$ck_review" "$ck_tree" "$ck_wt_fp" "$(jq -c '.contract_docs_sha256' "$RESUME_STATE")"
            fi
          fi
        fi
        if [ "$approve_ok" = 1 ]; then
          # 승인 재사용도 "통과한 코드만 넘긴다"의 예외가 아니다 — 승인 뒤 검사 명령이 새로 설정됐거나 규칙 입력이 바뀌었을 수 있다(과거 PASS 를 캐시하지 않는다).
          # 위반·오류면 여기서 끝난다(exit 5/6). 승인 체크포인트는 그대로 두지만 이 실행은 승인으로 끝나지 않고, 다음 실행도 이 검사를 다시 지난다.
          fast_check_gate "approve-reuse attempt $ck_attempt round $ck_round"
          echo "=== 기존 승인 체크포인트 재사용 (attempt $ck_attempt round $ck_round, 작업 트리 변경 없음) ==="
          printf '%s\n' "$ck_wt_fp" | tee "$ck_dir/approved.fingerprint" > "$WORK_DIR/approved.fingerprint"
          jq -n --arg r "$ck_round" --arg a "$ck_attempt" '{phase:"impl", status:"APPROVE", rounds:($r|tonumber), attempt:($a|tonumber)}' > "$WORK_DIR/state.json"
          exit 0
        fi
        echo "[$(date '+%F %T')] 기존 승인이 현재 작업 트리·계약·검사기에 대해 유효하지 않음 — 새 attempt 로 Round 1 부터 리뷰";;
      REVIEWER_PENDING|FIXER_PENDING)
        if [ "$refs_ok" = 0 ] || [ ! -d "$ck_dir" ]; then
          echo "[WARN] 체크포인트가 가리키는 attempt/리뷰/tree 없음 — 새 attempt 로 Round 1 부터 리뷰"
        else
          attempt="$ck_attempt"; round="$ck_round"; next_step="$ck_step"; prev_review="$ck_review"; prev_tree="$ck_tree"
          if [ "$next_step" = REVIEWER_PENDING ] && [ "$round" -gt 1 ] && [ "$ck_wt_fp" != "$cur_fix_fp" ]; then
            # 수정자가 '완료'된 뒤 별도 변경이 들어왔다(사람·다른 도구). Round 2 는 수정자 변경의 종결 검토라
            # 이 변경이 fix-diff 에 섞이면 귀속이 틀어진다 — 같은 attempt 를 잇지 않고 새 attempt Round 1 로.
            echo "[WARN] 수정자 완료 이후 추가 변경 감지 — 새 attempt 로 Round 1 부터 리뷰"
            attempt=""; round=1; next_step="REVIEWER_PENDING"; prev_review=""; prev_tree=""
          elif [ "$next_step" = FIXER_PENDING ] && native_resume_active FIXER "impl-fix-a$(printf '%02d' "$attempt")-round-$(printf '%02d' "$round")"; then
            # native Agent 수정자의 인계 요청이 진행 중이다(재실행 pass) — 작업 트리 변경은 그 Agent 의 결과일 수 있다. 건너뛰지 않고 호출 지점에서
            # 캡처된 결과를 검증·수용한다(호출 전 index·manifest·기준선·지문은 요청에 저장된 값으로 기존 게이트를 그대로 적용).
            echo "[$(date '+%F %T')] 수정자 native 요청 진행 중 — 호출 지점에서 결과를 확인한다"
          elif [ "$next_step" = FIXER_PENDING ] && [ "$ck_wt_fp" != "$cur_fix_fp" ]; then
            # 수정자가 코드를 일부 고친 뒤 죽었거나 사람이 손댔다(FIXER_PENDING 지문 = 작업 트리 + 계약 정본 + 원장).
            # 같은 수정을 다시 시키면 이중 수정·REJECT 중복 기록 위험.
            echo "[WARN] 수정자 호출 중 작업 트리 변경 흔적 감지 — 같은 수정을 재실행하지 않고 다음 리뷰 라운드로 진행"
            # 그 라운드의 disposition 은 다음 리뷰 입력이 되기 전에 검증해 원장에 붙인다(체크포인트를 넘기기 전 — 실패하면 FIXER_PENDING 그대로 멈춘다)
            ATTEMPT_DIR="$ck_dir"; fixer_review="$prev_review"
            [ "$round" != 1 ] || [ ! -f "$ATTEMPT_DIR/$REVIEW_RESOLUTION_LINK" ] || fixer_review="$(jq -r '.fixer_review' "$ATTEMPT_DIR/$REVIEW_RESOLUTION_LINK")"
            # 파일이 아직 없으면 수정자가 판정을 쓰기 전에 멈춘 것이다 — 붙일 것이 없고, 리뷰어 입력도 그 파일 없음("수정자 미호출")으로 만든다
            [ ! -f "$ATTEMPT_DIR/fixer-dispositions-round-$(printf '%02d' "$round").jsonl" ] || fixer_dispositions_commit "$round" "$fixer_review" || exit 1
            round=$((round + 1)); next_step="REVIEWER_PENDING"
            cur_fix_fp="$(compute_fixer_resume_fingerprint)" || { echo "[FAIL] 수정자 판정 반영 뒤 지문 계산 실패" >&2; exit 1; }
            save_review_checkpoint "$attempt" "$round" "$next_step" "$prev_review" "$prev_tree" "$cur_fix_fp"
          fi
          [ -z "$prev_review" ] || prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
          [ -z "$attempt" ] || echo "[$(date '+%F %T')] impl-review-loop 재개: attempt $attempt round $round / $next_step"
        fi;;
      NONE) ;;
      REVIEW_OUTPUT_INVALID) echo "[$(date '+%F %T')] 무효 출력 체크포인트지만 active 한 invalid-review.json 이 없음(닫힘) — 새 attempt 로 Round 1 부터 리뷰";;
      *) echo "[WARN] 알 수 없는 next_step '$ck_step' — 새 attempt 로 Round 1 부터 리뷰";;
    esac
  else
    echo "[WARN] 리뷰 체크포인트 계약 버전 불일치 — 현재 계약으로 새 attempt 부터 리뷰"
  fi
}

review_resume_invalid() {
  if invalid_review_active; then
    if [ "$NEW_ATTEMPT" = 1 ]; then
      # 명시적 새 리뷰 시도: 무효 기록을 닫고(보존) 새 attempt Round 1 로. 이전 attempt 의 미수용 세션 key 는 다시 쓰이지 않는다(marker·스테이징은 건드리지 않는다).
      echo "[$(date '+%F %T')] 명시적 새 리뷰 시도(--new-attempt) — 무효 출력 기록(attempt $(invalid_review_field '.attempt') round $(invalid_review_field '.round'))을 닫고 새 attempt Round 1 부터 리뷰"
      invalid_review_close SUPERSEDED "explicit new review attempt" || { echo "[FAIL] invalid-review.json 갱신 실패" >&2; exit 1; }
      save_review_checkpoint "$(invalid_review_field '.attempt')" 0 NONE "" "" ""
    else
      invalid_resume=1
      attempt="$(invalid_review_field '.attempt')"; round="$(invalid_review_field '.round')"
      prev_review="$(invalid_review_field '.input.prev_review')"; prev_tree="$(invalid_review_field '.input.prev_tree')"
    fi
  elif [ "$NEW_ATTEMPT" = 1 ] && [ "$rr_new_attempt_used" = 0 ]; then
    echo "[WARN] --new-attempt 지정됐지만 대기 중인 REVIEW_OUTPUT_INVALID 기록이 없음 — 무시하고 일반 재개 규칙을 따른다"
  fi
}

review_revalidate_stored() {
  local inv_review inv_cur_tree inv_errors
  if [ "$invalid_resume" = 1 ]; then
    inv_review="$(invalid_review_field '.review')"
    { [ "$inv_review" = "$ATTEMPT_DIR/reviewer-round-$(printf '%02d' "$round").json" ] && [ -f "$inv_review" ] \
      && [ "$(sha256_stdin < "$inv_review")" = "$(invalid_review_field '.result_sha256')" ]; } \
      || stop_review_output_invalid "저장된 원본 결과 JSON 이 없거나 기록 당시와 내용이 다르다 — 로컬 재검증 불가, 명시적 새 리뷰 시도가 필요하다"
    { { [ -z "$prev_review" ] || [ -f "$prev_review" ]; } && { [ -z "$prev_tree" ] || git cat-file -e "$prev_tree^{tree}" 2>/dev/null; }; } \
      || stop_review_output_invalid "직전 리뷰 JSON 또는 tree 가 없어 리뷰 입력을 재구성할 수 없다 — 명시적 새 리뷰 시도가 필요하다"
    inv_cur_tree="$(snapshot_worktree_tree)" || { echo "[FAIL] 작업 트리 스냅샷(tree 객체) 생성 실패" >&2; exit 1; }
    inv_fp="$(compute_approval_fingerprint)" || exit 1
    inv_input="$(review_input_json "$prev_review" "$prev_tree" "$inv_cur_tree" "$inv_fp" "$round")" || { echo "[FAIL] 리뷰 입력 지문 계산 실패" >&2; exit 1; }
    if [ "$(printf '%s' "$inv_input" | jq -Sc . | sha256_stdin)" != "$(invalid_review_field '.input_fingerprint')" ]; then
      # 어느 입력이 달라졌는지 기록 당시 input 과 필드별로 대조해 알려 준다(계약 문서는 파일 단위). 기록에 없던 필드(옛 기록)도 '달라짐'이다 — 같다고 증명할 수 없다.
      inv_changed="$(jq -r --argjson cur "$inv_input" '
        (.input // {}) as $old
        | [ (($old + $cur) | keys[]) as $k
            | if $k == "contract_docs_sha256" then ((($old[$k] // {}) + ($cur[$k] // {})) | keys[]) as $d | select(($old[$k] // {})[$d] != ($cur[$k] // {})[$d]) | "계약 문서 " + $d
              else select($old[$k] != $cur[$k]) | $k end ] | join(", ")' "$INVALID_REVIEW" 2>/dev/null)" || inv_changed=""
      stop_review_output_invalid "리뷰 입력(작업 트리·범위·직전 리뷰·기준선·conventions·계약 문서 내용) 또는 리뷰어 계약 버전이 무효 출력 당시와 다르다(달라진 항목: ${inv_changed:-알 수 없음}) — 저장된 출력은 지금의 입력에 대한 리뷰가 아니므로 재사용할 수 없다, 명시적 새 리뷰 시도가 필요하다"
    fi
    inv_errors="$(validate_review_output "$inv_review" "$round" "$prev_review" "$prev_tree" "$inv_cur_tree")" || { echo "[FAIL] 리뷰 출력 검사 실행 실패(검사기 오류): $inv_review" >&2; exit 1; }
    if [ "$(jq 'length' <<< "$inv_errors")" -gt 0 ]; then
      # 현재 검사기로도 무효 — 진단을 현재 검사기 기준으로 갱신만 하고(원본·지문은 그대로) 모델 호출 없이 멈춘다
      jq --argjson errors "$inv_errors" --argjson kv "$REVIEW_CHECKER_VERSION" --arg now "$(date '+%FT%T%z')" '.errors=$errors | .checker_version=$kv | .last_checked_at=$now' "$INVALID_REVIEW" > "$INVALID_REVIEW.tmp" && mv "$INVALID_REVIEW.tmp" "$INVALID_REVIEW" \
        || { echo "[FAIL] invalid-review.json 갱신 실패" >&2; exit 1; }
      stop_review_output_invalid "같은 입력·같은 계약의 재실행 — 리뷰어를 다시 부르지 않고 저장된 출력을 현재 검사기로 재검증했으나 여전히 무효"
    fi
    echo "=== 저장된 리뷰 출력이 현재 검사기로 유효 (attempt $attempt round $round, 입력 동일) — 리뷰어를 다시 부르지 않고 그 출력을 그대로 처리한다 ==="
    reuse_review=1; next_step="REVIEWER_PENDING"
    [ -z "$prev_review" ] || prev_fingerprint_issues=$(jq -Sc '[.issues[] | {id, category, code_refs, required_outcome}] | sort_by(.id)' "$prev_review")
  fi
}
