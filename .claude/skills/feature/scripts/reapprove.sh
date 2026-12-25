#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/reapprove.sh
# DONE 이후 승인 지문 확인과 재승인
# feature-run.sh 가 source 한다(함수 정의와 전역의 초기값만). 직접 실행하지 않는다.
# =============================================================

# ---------- DONE 이후 승인 지문 확인과 재승인 (--reapprove) — 모델·검사 명령 0회 ----------
# 옵션 없는 DONE 재실행의 경고. verify_approved_fingerprint 는 성공 시 stdout 에 한 줄을 써서 지문이 유효한 재실행의 출력을 바꾸므로 직접 비교한다.
done_approval_fingerprint_warn() {
  local current
  if [ ! -f "$WORK_DIR/approved.fingerprint" ] || ! current="$(compute_approval_fingerprint 2>/dev/null)"; then
    log "[WARN] 승인 지문을 확인할 수 없다(approved.fingerprint 없음 또는 현재 지문 계산 실패) — --finalize 전에 범위 manifest·승인 기록을 확인"
    return 0
  fi
  [ "$(cat "$WORK_DIR/approved.fingerprint")" != "$current" ] || return 0
  if [ -n "$FEATURE_ID" ]; then
    log "[WARN] 승인 지문이 현재 worktree 와 달라 --finalize 가 거부된다 — 재리뷰·verify(유료 리뷰어 호출)는 사용자 승인 뒤 feature-run.sh --feature $FEATURE_ID --reapprove 로 한다"
  else
    log "[WARN] 승인 지문이 현재 worktree 와 달라 --finalize 가 거부된다 — 재승인은 --feature 모드에서만 할 수 있다"
  fi
}
# 거부는 run-state·usage-summary 를 바꾸지 않는다 — review RUNNING 전이 전까지는 STATE_WRITES_FROZEN 이 켜져 있어 EXIT trap 의 on_unexpected_exit 도 쓰지 못한다.
reapprove_reject() { # 사유 다음-행동
  echo "[FAIL] 재승인 거부 — $1. $2" >&2
  skill_reference_hint DONE REAPPROVE_REJECTED
  feature_result_block 1 DONE REAPPROVE_REJECTED "$1. $2"
  exit 1
}
reapprove_not_done_warn() { # status
  log "[WARN] --reapprove: run-state 가 DONE 이 아니다(status $1) — 효과 없음, 일반 재개 규칙대로 진행"
}
# 사전 판정(finalize 기록 → 승인 지문 → 범위 밖 경고 → 지문 유효 종료 → 합의·구현 입력) → 재승인 기록 → review RUNNING 전이.
# 거부·지문 유효면 여기서 끝난다. 돌아오면 호출자가 stage 힌트를 review 로 바꾼다.
reapprove_start() {
  local src_root created rec rec_status prev_fp cur_fp cur_tree approved_tree="" approved_review="" baseline="" out_of_scope="" path failed="" scratch
  local changed="" patch_rel="" patch stamp dup ps pathspecs=()
  src_root="$(jq -r '.source_root // empty' "$WORK_DIR/feature.json")"
  created="$(jq -r '.created_at // empty' "$WORK_DIR/feature.json")"
  for rec in "$(feature_finalize_archive_dir "$src_root" "$FEATURE_ID")"/*/finalize.json; do
    [ -f "$rec" ] || continue
    [ -n "$created" ] && [ "$(jq -r '.bootstrap_created_at // empty' "$rec")" = "$created" ] || continue
    rec_status="$(jq -r '.status // empty' "$rec")"
    case "$rec_status" in
      APPLIED|APPLIED_CLEANUP_INCOMPLETE|FINALIZED)
        reapprove_reject "이 worktree 의 결과가 이미 원본에 반영됐다(finalize 기록 $rec, status $rec_status)" "반영된 피처는 재승인하지 않는다 — 원본에서 변경을 확인한다";;
    esac
  done
  [ -f "$WORK_DIR/approved.fingerprint" ] \
    || reapprove_reject "이전 승인 지문이 없다($WORK_DIR/approved.fingerprint)" "재승인은 승인된 DONE 피처에만 쓴다 — 승인 기록을 확인한다"
  prev_fp="$(cat "$WORK_DIR/approved.fingerprint")"
  cur_fp="$(compute_approval_fingerprint)" \
    || reapprove_reject "현재 승인 지문 계산 실패" "범위 manifest(feature-scope.json·feature-scope.lock.json)를 확인한다"
  cur_tree="$(snapshot_worktree_tree)" || reapprove_reject "작업 트리 스냅샷 실패" "git 상태를 확인한 뒤 다시 실행한다"
  if jq -e '.next_step=="APPROVE"' "$WORK_DIR/review-impl.json" >/dev/null 2>&1; then
    approved_tree="$(jq -r '.tree // empty' "$WORK_DIR/review-impl.json")"
    approved_review="$(jq -r '.review // empty' "$WORK_DIR/review-impl.json")"
    git cat-file -e "$approved_tree^{tree}" 2>/dev/null || approved_tree=""
  fi
  if [ -n "$approved_tree" ]; then
    [ ! -f "$WORK_DIR/worker-baseline.tree" ] || baseline="$(cat "$WORK_DIR/worker-baseline.tree")"
    out_of_scope="$(feature_scope_violations "$approved_tree" "$cur_tree" "$baseline")"
    while IFS= read -r path; do
      [ -z "$path" ] || log "[WARN] 범위 밖 변경 — $path (리뷰·승인 지문 대상이 아니며 finalize 때 원본에 함께 반영된다)"
    done <<< "$out_of_scope"
  else
    log "[WARN] 승인 당시 tree 를 알 수 없어 범위 밖 변경 목록을 만들지 못했다(review-impl.json 의 APPROVE tree 없음)"
  fi
  if [ "$prev_fp" = "$cur_fp" ]; then
    echo "[reapprove] 승인 지문 유효 — 재승인할 범위 안 변경이 없다(모델 호출 0회)"
    skill_reference_hint DONE ""
    feature_result_block 0 DONE "" "승인 지문 유효 — 재승인할 범위 안 변경이 없다"
    exit 0
  fi
  # 판정 함수 가운데 all_units_done(.unit-contract 재렌더링)·두 가드(통과 시 비활성화)는 파일을 쓴다 — 거부 전에는 아무것도 쓰이지 않게 사본 위에서만 판정한다.
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/feature-reapprove-XXXXXX")" || env_error "재승인 판정용 임시 디렉터리 생성 실패"
  failed="$(
    [ ! -f "$BASELINE_GUARD" ] || cp "$BASELINE_GUARD" "$scratch/baseline.guard.json"
    [ ! -f "$WORKER_OUTCOME_GUARD" ] || cp "$WORKER_OUTCOME_GUARD" "$scratch/worker-outcome.guard.json"
    BASELINE_GUARD="$scratch/baseline.guard.json"; WORKER_OUTCOME_GUARD="$scratch/worker-outcome.guard.json"
    unit_contract_current() { # unit.sh 의 같은 이름 함수와 같은 계산 — closure 위치만 임시 디렉터리
      UC_DIR="$scratch/unit-contract/$1"; UC_LOCAL=""; UC_GLOBAL=""
      unit_contract_render "$1" "$UC_DIR" || return 1
      UC_LOCAL="$(sha256_stdin < "$UC_DIR/local.json")"; UC_GLOBAL="$(sha256_stdin < "$UC_DIR/global.json")"
    }
    consensus_stage_accepted design || printf ' %s' "consensus_stage_accepted(design)"
    ! doc_gap_pending || printf ' %s' doc_gap_pending
    impl_docs_accepted || printf ' %s' impl_docs_accepted
    jq -e '.status=="DONE"' "$WORKER_RESULT" >/dev/null 2>&1 || printf ' %s' "worker-result.status==DONE"
    [ ! -f "$UNITS_MANIFEST_LOCK" ] || all_units_done || printf ' %s' all_units_done
    require_baseline_guard_resolved || printf ' %s' require_baseline_guard_resolved
    require_worker_outcome_guard_resolved || printf ' %s' require_worker_outcome_guard_resolved
  )"
  rm -rf "$scratch"
  [ -z "$failed" ] || reapprove_reject "합의·구현 입력이 DONE 당시와 다르다(거짓인 판정:$failed)" \
    "재승인은 범위 안 코드 변경만 다룬다 — 합의 문서·unit 계약을 DONE 당시로 되돌리거나 사용자가 처리 방법을 정한다"
  # 기록 → run-state 전이 순서: 전이 뒤 기록 없이 중단되면 재개된 실행이 재승인의 증거를 남기지 못한다.
  # 기록·전이가 끝날 때까지 동결을 유지한다 — 그 사이 실패가 DONE 을 ENV_ERROR 로 덮으면 다음 옵션 없는 재실행이 design 부터 다시 돈다.
  if [ -n "$approved_tree" ]; then
    while IFS= read -r ps; do pathspecs+=(":(literal)$ps"); done < <(feature_scope_pathspecs)
    changed="$(git diff --no-renames --name-only "$approved_tree" "$cur_tree" -- "${pathspecs[@]}")" || env_error "재승인 기록: 범위 안 변경 목록 계산 실패"
    stamp="$(date '+%Y%m%d-%H%M%S')"; dup=1
    patch="$WORK_DIR/reviews/reapprove-$stamp.patch"
    while [ -e "$patch" ]; do dup=$((dup + 1)); patch="$WORK_DIR/reviews/reapprove-$stamp-$dup.patch"; done
    git diff --binary "$approved_tree" "$cur_tree" -- "${pathspecs[@]}" > "$patch" || env_error "재승인 기록: patch 저장 실패 ($patch)"
    patch_rel="${patch#"$WORK_DIR"/}"
  fi
  jq -nc --arg started "$(date '+%FT%T%z')" --arg prev "$prev_fp" --arg cur "$cur_fp" --arg review "$approved_review" \
    --arg approved_tree "$approved_tree" --arg cur_tree "$cur_tree" --arg changed "$changed" --arg oos "$out_of_scope" --arg patch "$patch_rel" \
    'def lines: split("\n") | map(select(length > 0));
     {version:1, started_at:$started, previous_fingerprint:$prev, current_fingerprint:$cur,
      approved_review:(if $review=="" then null else $review end), approved_tree:(if $approved_tree=="" then null else $approved_tree end),
      current_tree:$cur_tree, changed_in_scope:($changed | lines), out_of_scope_changes:($oos | lines),
      since_approval_patch:(if $patch=="" then null else $patch end)}' >> "$WORK_DIR/reapprovals.jsonl" \
    || env_error "재승인 기록 저장 실패: $WORK_DIR/reapprovals.jsonl"
  STATE_WRITES_FROZEN=0
  write_state review RUNNING "" "reapprove: DONE 이후 범위 안 변경 재승인(사용자 명령 --reapprove) — 이전 승인 지문 ${prev_fp:0:12}" \
    || { STATE_WRITES_FROZEN=1; env_error "재승인 상태 전이(review RUNNING) 실패: $STATE"; }
  log "재승인 시작 — 기록 $WORK_DIR/reapprovals.jsonl${patch_rel:+, 승인 이후 범위 안 patch $WORK_DIR/$patch_rel} → review(새 attempt Round 1)부터"
}
