#!/usr/bin/env bash
# 기존 피처 작업 트리의 승인된 반영 절차를 제어한다.

# finalize (DONE 이후, 사용자 승인 뒤에만):
#   B = feature.json.bootstrap_tree (worktree 생성 시점의 tree)   F = 지금 worktree 의 snapshot   O = 지금 원본의 snapshot
#   locate(기존 worktree 만, 없으면 만들지 않음) → validate(같은 저장소·브랜치 일치·러너 없음·DONE·승인 지문·B/F/O 읽기 가능·dirty submodule 없음)
#   → merge-tree --write-tree --merge-base=B O F 로 3-way 결과 R 을 object 로만 계산(원본 index·working tree 미접촉)
#   → archive(<원본>/.agent-work/archive/worktree/<id>/<timestamp>/ : manifest.json, feature.patch(B→F, --binary), finalize.json, agent-work/)
#   → 충돌이면 FINALIZE_CONFLICT 로 중단(원본·worktree·브랜치·archive 전부 보존, 자동 해결 없음)
#   → 원본이 validate 이후 그대로인지 재확인 → 임시 index 로 read-tree O 후 read-tree -m -u O R (실제 index 미접촉, commit/stash/checkout/reset 없음)
#   → R 이 F 와 다르면(원본의 다른 변경과 합쳐짐) R 을 임시 detached worktree 에 풀어 정상 verify 명령으로 모델 없이 검사(실패 = 반영 안 함, 검사 불가 = --accept-merge 결정 뒤에만)
#   → 원본을 다시 snapshot 해 R 과 같은지 검증(다르면 APPLY_INCOMPLETE, 자동 원복 없음 — archive 의 patch/tree 로 사람이 복구)
#   반영 원장: PENDING(archive) → APPLYING(원본 쓰기 직전) → APPLIED / APPLIED_UNAPPROVED → FINALIZED. APPLYING·APPLY_INCOMPLETE 기록의 재실행은
#   지금 원본을 기록의 O·R 과 경로 단위로 대조해 반영 완료(기록만 잇기)·미반영(새로)·일부 반영(남은 경로만)·외부 변경(멈춤)으로 나눈다.
#   → 그 뒤에만 git worktree remove + git branch -D(브랜치 = 피처 브랜치, 다른 worktree 미사용 확인). 정리 실패는 APPLIED_CLEANUP_INCOMPLETE 로 기록하고 반영은 되돌리지 않는다.
#   재실행: 같은 lifecycle(feature.json.created_at)의 FINALIZED 기록이 있으면 delta 를 다시 적용하지 않는다(already finalized / 정리만 재시도).
#   B 를 모르는 오래된 metadata 는 추측하지 않고 거부한다.

# =============================================================
# finalize — DONE 이후 사용자 승인 뒤 feature-run.sh --feature <id> --finalize 가 호출한다.
# 여기의 어떤 함수도 feature_worktree_bootstrap 을 부르지 않는다(정리된 worktree 를 다시 만드는 파괴적 재실행 방지).
# 원본에 대해 commit / stash / checkout / reset / 실제 index 변경은 하지 않는다 — 결과는 working tree 변경으로만 들어간다.
# =============================================================

# finalize 전 검증. 원본·worktree 를 바꾸지 않는다. 결과: FINALIZE_BASE_TREE(B) FINALIZE_FEATURE_TREE(F) FINALIZE_SOURCE_TREE(O)
feature_worktree_validate_finalize() {
  local src="$FEATURE_SOURCE_ROOT" wt="$FEATURE_ROOT" src_common wt_common dirty status ua_why resume_record="${1:-}" reused=""
  [ -d "$src" ] || { echo "[FAIL] 원본 working tree 없음: $src" >&2; return 1; }
  src_common="$(cd "$src" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" && pwd -P)" || { echo "[FAIL] 원본 $src 가 git working tree 가 아님" >&2; return 1; }
  wt_common="$(cd "$wt" && cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  [ "$src_common" = "$wt_common" ] || { echo "[FAIL] 원본($src)과 피처 worktree($wt)가 같은 저장소가 아님" >&2; return 1; }
  [ "$(cd "$(git -C "$src" rev-parse --show-toplevel)" && pwd -P)" = "$(cd "$src" && pwd -P)" ] || { echo "[FAIL] $src 가 working tree 루트가 아님" >&2; return 1; }
  [ "$(cd "$(git rev-parse --show-toplevel)" && pwd -P)" = "$(cd "$src" && pwd -P)" ] \
    || { echo "[FAIL] --finalize 는 피처를 시작한 원본 working tree($src)에서 실행해야 한다 (지금: $(git rev-parse --show-toplevel))" >&2; return 1; }
  git -C "$src" worktree list --porcelain | grep -qx "worktree $wt" || { echo "[FAIL] $wt 가 git worktree list 에 등록되지 않음" >&2; return 1; }
  ! runner_active_in "$wt" || { echo "[FAIL] 피처 worktree 에서 러너가 실행 중(pid $(cat "$wt/$WORK_DIR/.runner.lock/pid")) — 끝난 뒤 finalize" >&2; return 1; }
  ! runner_active_in "$src" || { echo "[FAIL] 원본 working tree 에서 러너가 실행 중(pid $(cat "$src/$WORK_DIR/.runner.lock/pid")) — 그 실행이 바꾸는 트리에 반영하지 않는다" >&2; return 1; }
  [ -f "$wt/$WORK_DIR/run-state.json" ] || { echo "[FAIL] $wt/$WORK_DIR/run-state.json 없음 — DONE 이 아니면 finalize 하지 않는다" >&2; return 1; }
  status="$(jq -r '.status // empty' "$wt/$WORK_DIR/run-state.json")"
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    # 리뷰 승인 대신 사용자 수용 기록을 본다 — approved.fingerprint 는 보지도 쓰지도 않는다(이전 APPROVE 의 낡은 지문이 남아 있을 수 있다)
    [ "$status" = USER_ACCEPTED_UNAPPROVED ] \
      || { echo "[FAIL] run-state 가 USER_ACCEPTED_UNAPPROVED 가 아님(status ${status:-없음}) — 미승인 반영은 리뷰 에스컬레이션에 ACCEPT_CURRENT 로 답하고 최종 검사를 통과한 피처에만. 정상 DONE 이면 --finalize" >&2; return 1; }
    ua_why="$(cd "$wt" && user_acceptance_current)" \
      || { echo "[FAIL] 사용자 수용 기록이 지금 worktree 와 맞지 않음: $ua_why — 수용·검사한 코드가 아니면 반영하지 않는다(새 수용이 필요)" >&2; return 1; }
    # 처리 중인 native 요청(발행·전송·결과 대기)이 남아 있으면 그 결과가 worktree 를 바꿀 수 있다 — 반영하지 않는다
    if [ -f "$wt/$WORK_DIR/native-agent/pending.json" ]; then
      ua_why="$(jq -r '.request_path // empty' "$wt/$WORK_DIR/native-agent/pending.json" 2>/dev/null)"
      case "$( [ -n "$ua_why" ] && [ -f "$ua_why" ] && jq -r '.state // empty' "$ua_why" 2>/dev/null)" in
        PREPARED|DISPATCHING|DISPATCHED|RESULT_READY)
          echo "[FAIL] 피처 worktree 에 처리 중인 native 요청이 있다($ua_why, state $(jq -r .state "$ua_why")) — 그 Agent 결과가 worktree 를 바꿀 수 있으므로 반영하지 않는다. 요청을 끝내거나 사용자 확인 뒤 정리한 다음 다시 --plan" >&2; return 1;;
      esac
    fi
  else
    if [ "$status" = USER_ACCEPTED_UNAPPROVED ]; then
      echo "[FAIL] 이 피처는 리뷰 승인 없이 사용자 수용으로 끝났다(USER_ACCEPTED_UNAPPROVED) — 정상 finalize(DONE)가 아니다. 반영하려면 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --apply-unapproved --plan" >&2; return 1
    fi
    [ "$status" = DONE ] || { echo "[FAIL] run-state 가 DONE 이 아님(status ${status:-없음}, stage $(jq -r '.stage' "$wt/$WORK_DIR/run-state.json")) — finalize 는 DONE 이후에만" >&2; return 1; }
    (cd "$wt" && verify_approved_fingerprint >/dev/null) \
      || { echo "[FAIL] 승인 지문이 유효하지 않음 — DONE 이후 worktree 가 바뀌었다. 사용자 승인 뒤 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --reapprove 로 재리뷰·verify(유료 리뷰어 호출)를 거친 뒤 finalize" >&2; return 1; }
  fi
  (cd "$wt" && unit_handoff_finalize_valid) || {
    echo "[FAIL] 후속 구현 인계가 현재 코드 증거와 맞지 않음 — unit 재검증 또는 수신 구현 뒤에 finalize" >&2; return 1;
  }
  FINALIZE_BASE_TREE="$(jq -r 'if (.bootstrap_tree // "") != "" then .bootstrap_tree elif .mode == "new" and (.snapshot_tree // "") != "" then .snapshot_tree else "" end' "$FEATURE_META")"
  [ -n "$FINALIZE_BASE_TREE" ] \
    || { echo "[FAIL] feature.json(version $(jq -r .version "$FEATURE_META"), mode $(jq -r .mode "$FEATURE_META"))에 finalize 기준선(bootstrap_tree)이 없다 — 이 worktree 가 처음 가진 tree 를 추측하지 않는다. 결과는 사람이 직접 옮긴다(worktree·브랜치 유지)" >&2; return 1; }
  git -C "$src" cat-file -e "$FINALIZE_BASE_TREE^{tree}" 2>/dev/null || { echo "[FAIL] 기준선 tree 를 읽을 수 없음: $FINALIZE_BASE_TREE (gc 등으로 유실)" >&2; return 1; }
  dirty="$(cd "$src" && dirty_submodules)"
  [ -z "$dirty" ] || { echo "[FAIL] 원본에 dirty submodule 이 있어 finalize 거부 (snapshot 정책이 submodule 상태를 표현하지 않는다):" >&2; printf '  %s\n' "$dirty" >&2; return 1; }
  dirty="$(cd "$wt" && dirty_submodules)"
  [ -z "$dirty" ] || { echo "[FAIL] 피처 worktree 에 dirty submodule 이 있어 finalize 거부:" >&2; printf '  %s\n' "$dirty" >&2; return 1; }
  FINALIZE_FEATURE_TREE="$(cd "$wt" && snapshot_worktree_tree)" || { echo "[FAIL] 피처 worktree snapshot 실패" >&2; return 1; }
  if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ "$FINALIZE_FEATURE_TREE" != "$(jq -r '.tree' "$wt/$USER_ACCEPTANCE")" ]; then
    echo "[FAIL] 반영할 피처 tree(${FINALIZE_FEATURE_TREE:0:12})가 수용·검사한 tree($(jq -r '.tree' "$wt/$USER_ACCEPTANCE" | cut -c1-12))와 다르다 — 검사 뒤 worktree 가 바뀌었다. 반영하지 않는다" >&2; return 1
  fi
  FINALIZE_SOURCE_TREE="$(cd "$src" && snapshot_worktree_tree)" || { echo "[FAIL] 원본 snapshot 실패" >&2; return 1; }
  if [ -n "$resume_record" ] && { [ "$FINALIZE_SOURCE_TREE" != "$(jq -r .source_before_tree "$resume_record")" ] ||
      [ "$FINALIZE_SOURCE_TREE" = "$(jq -r .merge_tree "$resume_record")" ]; }; then
    FINALIZE_PRODUCT_ACCEPTANCE="$(product_acceptance_resume_validate "$wt" "$FINALIZE_FEATURE_TREE" "$resume_record" "${PRODUCT_ACCEPTANCE_INPUT:-}")" || return 1
  elif [ "${FINALIZE_PLAN_ONLY:-0}" = 1 ] && [ -z "${PRODUCT_ACCEPTANCE_INPUT:-}" ]; then
    FINALIZE_PRODUCT_ACCEPTANCE="$(product_acceptance_context "$wt")" || return 1
  elif [ -z "${PRODUCT_ACCEPTANCE_INPUT:-}" ] && [ -n "${FINALIZE_REUSE_PRODUCT_RECEIPT:-}" ]; then
    FINALIZE_PRODUCT_ACCEPTANCE="$(product_acceptance_validate "$wt" "$FINALIZE_FEATURE_TREE" /dev/stdin <<< "$FINALIZE_REUSE_PRODUCT_RECEIPT")" || return 1
  elif [ -n "$resume_record" ] && [ -z "${PRODUCT_ACCEPTANCE_INPUT:-}" ] && jq -e '.product_acceptance.version==1' "$resume_record" >/dev/null 2>&1; then
    # O is unchanged: a new transaction may reuse the old receipt, but its evidence
    # must still be present in the live worktree for the new archive.
    reused="$(product_acceptance_resume_validate "$wt" "$FINALIZE_FEATURE_TREE" "$resume_record" "")" || return 1
    reused="$(product_acceptance_receipt_input <<< "$reused")" || return 1
    FINALIZE_PRODUCT_ACCEPTANCE="$(product_acceptance_validate "$wt" "$FINALIZE_FEATURE_TREE" /dev/stdin <<< "$reused")" || return 1
    FINALIZE_REUSE_PRODUCT_RECEIPT="$reused"
  else
    FINALIZE_PRODUCT_ACCEPTANCE="$(product_acceptance_validate "$wt" "$FINALIZE_FEATURE_TREE" "${PRODUCT_ACCEPTANCE_INPUT:-}")" || return 1
  fi
  echo "[PRODUCT_ACCEPTANCE] $(jq -r .status <<< "$FINALIZE_PRODUCT_ACCEPTANCE") — 코드 승인과 별도, 적용 대상 feature tree의 기록"
  mkdir -p "$src/$WORK_DIR" || return 1
  return 0
}

# 전체 흐름. 반환 0 FINALIZED / already finalized, 2 FINALIZE_CONFLICT 또는 APPLIED_CLEANUP_INCOMPLETE(사용자 확인 필요), 1 거부·오류(원본·worktree 불변)
feature_worktree_finalize() { # id [branch-override] [path-override]
  local id="$1" rc=0 vrc=0 rec="" rec_status="" rec_created="" src now_tree after_tree FINALIZE_REUSE_PRODUCT_RECEIPT=""
  if feature_worktree_locate_existing "$id" "${2:-}" "${3:-}"; then :; else rc=$?; fi
  src="$(git rev-parse --show-toplevel)" || return 1
  # ---------- worktree 없음: 성공 기록이 있으면 already finalized, 없으면 거부(새 worktree 를 만들지 않는다) ----------
  if [ "$rc" = 2 ]; then
    rec="$(feature_finalize_latest_record "$src" "$id")" \
      || { echo "[FAIL] 피처 worktree 가 없고($FEATURE_WORKTREE_PATH) finalize 기록도 없다($(feature_finalize_archive_dir "$src" "$id")) — finalize 할 것이 없다. 새 worktree 를 만들지 않는다" >&2; return 1; }
    rec_status="$(jq -r .status "$rec")"
    case "$rec_status" in
      FINALIZED)
        echo "[finalize] already finalized — feature $id ($(jq -r .finalized_at "$rec"), 기록 $rec). delta 를 다시 적용하지 않는다"
        if feature_finalized_source_current "$id" "$src"; then :; else echo "[finalize] 위 사유로 finalize 결과와 지금 원본이 다르다 — 커밋 전 확인" >&2; fi
        return 0;;
      APPLIED_UNAPPROVED)
        if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
          echo "[apply-unapproved] already applied — feature $id 의 수용 결과는 이미 원본에 반영됐고(기록 $rec) 그 뒤 worktree 는 사용자가 정리했다. delta 를 다시 적용하지 않는다"; return 0
        fi
        echo "[FAIL] feature $id 의 마지막 반영은 리뷰 승인 없는 사용자 수용(APPLIED_UNAPPROVED, 기록 $rec)이다 — 정상 finalize 할 것이 없다. 새 worktree 를 만들지 않는다" >&2; return 1;;
      APPLIED|APPLIED_CLEANUP_INCOMPLETE)
        [ "${FINALIZE_MODE:-approved}" != unapproved ] \
          || { echo "[FAIL] feature $id 의 마지막 기록은 정상 finalize($rec_status, 기록 $rec)다 — 미승인 반영은 그 정리를 하지 않는다. 정리 재시도는 --finalize" >&2; return 1; }
        # 반영은 끝났고 worktree 도 없다 — 남은 브랜치 정리만 재시도
        FINALIZE_RECORD="$rec"; FEATURE_SOURCE_ROOT="$(jq -r .source_root "$rec")"; FEATURE_ROOT="$(jq -r .worktree "$rec")"; FEATURE_META="$rec"
        echo "[finalize] 이전 finalize 가 반영 후 정리 단계에서 멈춤($rec_status) — 정리만 재시도 (delta 재적용 없음)"
        if feature_finalize_cleanup; then
          feature_finalize_record FINALIZED ".finalized_at=\$now | .cleanup.error=null" || return 1
          echo "[finalize] FINALIZED — 정리 완료 (feature $id)"; return 0
        fi
        feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
        echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — $FINALIZE_CLEANUP_ERROR. 원본 반영은 유지된다. 원인 해소 후 같은 명령으로 정리만 재시도" >&2; return 2;;
      *)
        echo "[FAIL] 피처 worktree 가 없고($FEATURE_WORKTREE_PATH) 마지막 finalize 기록은 $rec_status 다($rec) — 반영된 적이 없는데 worktree 가 사라졌다. 새 worktree 를 만들지 않는다. archive 의 feature.patch 로 사람이 복구" >&2; return 1;;
    esac
  fi
  [ "$rc" = 0 ] || return 1
  # ---------- 같은 lifecycle 의 이전 기록 ----------
  if rec="$(feature_finalize_latest_record "$src" "$id")"; then
    rec_status="$(jq -r .status "$rec")"; rec_created="$(jq -r '.bootstrap_created_at // empty' "$rec")"
    if [ -n "$rec_created" ] && [ "$rec_created" = "$(jq -r '.created_at // empty' "$FEATURE_META")" ]; then
      case "$rec_status" in
        APPLIED_UNAPPROVED)
          now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
          if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ "$now_tree" = "$(jq -r .feature_tree "$rec")" ]; then
            echo "[apply-unapproved] already applied — feature $id 의 수용 결과는 이미 원본에 반영됐다($(jq -r .updated_at "$rec"), 기록 $rec, 원본 tree $(jq -r .source_after_tree "$rec")). delta 를 다시 적용하지 않는다. 리뷰 승인은 여전히 없다"
            return 0
          fi
          echo "[FAIL] feature $id 의 수용 결과는 이미 미승인 반영됐다(기록 $rec) — $( [ "${FINALIZE_MODE:-approved}" = unapproved ] && echo "그 뒤 worktree 가 바뀌었다(반영 $(jq -r .feature_tree "$rec" | cut -c1-12) / 지금 ${now_tree:0:12}). 다시 반영하지 않는다 — 사람이 확인" || echo "정상 finalize 로 다시 반영·정리하지 않는다(리뷰 승인 없음). 정상 승인은 사용자가 따로 정한 절차로") " >&2; return 1;;
        APPLYING|APPLY_INCOMPLETE)
          if feature_finalize_resume "$id" "$rec"; then return 0; else rc=$?; fi
          [ "$rc" = 3 ] || return "$rc"
          rc=0;;
        FINALIZED)
          echo "[FAIL] feature $id 는 이미 finalize 됐는데($(jq -r .finalized_at "$rec")) 같은 worktree 가 다시 존재한다($FEATURE_ROOT) — 중복 적용 방지를 위해 아무것도 하지 않는다. 기록: $rec" >&2; return 1;;
        APPLIED|APPLIED_CLEANUP_INCOMPLETE)
          [ "${FINALIZE_MODE:-approved}" != unapproved ] \
            || { echo "[FAIL] feature $id 의 마지막 기록은 정상 finalize($rec_status, 기록 $rec)다 — 미승인 반영은 그 정리를 하지 않는다. 정리 재시도는 --finalize" >&2; return 1; }
          FINALIZE_RECORD="$rec"
          now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
          [ "$now_tree" = "$(jq -r .feature_tree "$rec")" ] \
            || { echo "[FAIL] 이전 finalize($rec_status)가 반영한 worktree tree($(jq -r .feature_tree "$rec"))와 지금 worktree($now_tree)가 다르다 — 반영 뒤 worktree 가 바뀌었으므로 정리하지 않는다. 사람이 확인" >&2; return 1; }
          echo "[finalize] 이전 finalize 가 반영 후 정리 단계에서 멈춤($rec_status) — 정리만 재시도 (delta 재적용 없음)"
          if feature_finalize_cleanup; then
            feature_finalize_record FINALIZED ".finalized_at=\$now | .cleanup.error=null" || return 1
            echo "[finalize] FINALIZED — 정리 완료 (feature $id)"; return 0
          fi
          feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
          echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — $FINALIZE_CLEANUP_ERROR. 원본 반영은 유지된다" >&2; return 2;;
      esac
    fi
  fi
  # ---------- validate → merge 계산 → archive → 충돌 판정 → 반영 → 검증 → 정리 ----------
  feature_worktree_validate_finalize || return 1
  echo "[finalize] B(bootstrap) $FINALIZE_BASE_TREE / O(원본 지금) $FINALIZE_SOURCE_TREE / F(worktree 지금) $FINALIZE_FEATURE_TREE"
  if feature_finalize_compute_merge; then rc=0; else rc=$?; fi
  [ "$rc" != 1 ] || return 1
  if [ "${FINALIZE_MODE:-approved}" = unapproved ] && [ -n "${FINALIZE_RESOLVE_CONFLICTS:-}" ]; then
    if [ "$rc" != 2 ]; then echo "[FAIL] --resolve-conflict 를 받았지만 3-way 충돌이 없다 — 지정할 충돌이 없으면 빼고 다시 --plan" >&2; return 1; fi
    feature_finalize_resolve_conflicts || return 1
    rc=0
  fi
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    feature_finalize_unapproved_plan "$rc"
    [ "${FINALIZE_PLAN_ONLY:-0}" != 1 ] || return 0
    [ "$rc" != 2 ] || { echo "[APPLY_CONFLICT] B/O/F 3-way 충돌 — 미승인 반영은 충돌을 자동 해결하지 않는다. 아무것도 쓰지 않았다(archive 없음). 원본 쪽 충돌 경로를 사용자가 정리한 뒤 다시 --plan" >&2; return 2; }
    if [ "$FINALIZE_MERGE_TREE" != "$FINALIZE_FEATURE_TREE" ] && [ "${FINALIZE_ACCEPT_MERGE:-}" != "$FINALIZE_MERGE_TREE" ]; then
      echo "[APPLY_MERGE_UNVERIFIED] 병합 결과($FINALIZE_MERGE_TREE)가 검사한 피처 tree($FINALIZE_FEATURE_TREE)와 다르다 — 원본의 다른 변경과 합친 코드는 검사하지 않았다. 아무것도 쓰지 않았다." >&2
      [ -z "${FINALIZE_ACCEPT_MERGE:-}" ] || echo "  --accept-merge 로 받은 tree($FINALIZE_ACCEPT_MERGE)는 지금 병합 결과가 아니다(원본이 바뀌었다) — 다시 --plan" >&2
      echo "  위 계획을 사용자에게 보이고, 검사 없이 그 병합 결과를 반영하기로 사용자가 정하면: feature-run.sh --feature $id --apply-unapproved --accept-merge $FINALIZE_MERGE_TREE" >&2
      return 2
    fi
  fi
  FINALIZE_MERGE_VERIFY=null
  if [ "${FINALIZE_MODE:-approved}" != unapproved ] && [ "$rc" = 0 ]; then
    if [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_SOURCE_TREE" ]; then FINALIZE_MERGE_VERIFY='{"status":"NO_SOURCE_CHANGE"}'
    elif [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_FEATURE_TREE" ]; then FINALIZE_MERGE_VERIFY='{"status":"SAME_AS_VERIFIED_TREE"}'
    else
      echo "[finalize] 병합 결과 M($FINALIZE_MERGE_TREE)이 검사한 피처 tree 와 다르다(원본의 다른 변경과 합쳐짐) — M 을 격리 사본에서 모델 없이 검사한다"
      if feature_finalize_verify_merge; then vrc=0; else vrc=$?; fi
      case "$vrc" in
        0) ;;
        20) echo "[FINALIZE_MERGE_FAILED] 병합 결과 M($FINALIZE_MERGE_TREE)이 검사를 통과하지 않았다 — 피처 tree 는 통과했으므로 원본의 다른 변경과 합쳐서 생긴 실패일 수 있다. 아무것도 쓰지 않았다(원본·index·worktree·브랜치 그대로, archive 없음). 로그: $(jq -r .log <<< "$FINALIZE_MERGE_VERIFY"). 원본 쪽 변경과 피처의 상호작용을 사용자가 확인해 정리한 뒤(worktree 를 고치면 --reapprove) 같은 명령으로 재시도" >&2
            return 2;;
        30) if [ "${FINALIZE_ACCEPT_MERGE:-}" = "$FINALIZE_MERGE_TREE" ]; then
              FINALIZE_MERGE_VERIFY="$(jq -c '.user_accepted_unverified=true' <<< "$FINALIZE_MERGE_VERIFY")"
              echo "[WARN] 병합 결과 M 을 검사하지 못했지만($(jq -r '"위험도 검증 \(.risk_verify), TEST+LINT \(.test_lint.status)"' <<< "$FINALIZE_MERGE_VERIFY")) 사용자가 --accept-merge 로 그 M 의 반영을 정했다 — 기록에 남기고 진행" >&2
            else
              echo "[FINALIZE_MERGE_UNVERIFIED] 병합 결과 M($FINALIZE_MERGE_TREE)을 검사하지 못했다($(jq -r '"위험도 검증 \(.risk_verify), TEST+LINT \(.test_lint.status) \(.test_lint.cause // "")"' <<< "$FINALIZE_MERGE_VERIFY")) — 검사 안 된 M 은 반영하지 않는다. 아무것도 쓰지 않았다. 로그: $(jq -r .log <<< "$FINALIZE_MERGE_VERIFY")" >&2
              [ -z "${FINALIZE_ACCEPT_MERGE:-}" ] || echo "  --accept-merge 로 받은 tree($FINALIZE_ACCEPT_MERGE)는 지금 병합 결과가 아니다(원본이 바뀌었다)" >&2
              echo "  환경 원인을 해소하고 재시도하거나, 사용자가 검사 없이 그 M 을 반영하기로 정하면: feature-run.sh --feature $id --finalize --accept-merge $FINALIZE_MERGE_TREE" >&2
              return 2
            fi;;
        *) echo "[FAIL] 병합 결과 검사 준비 실패 — 아무것도 쓰지 않았다" >&2; return 1;;
      esac
    fi
  fi
  feature_finalize_archive || { echo "[FAIL] archive 실패 — 원본·worktree 를 바꾸지 않고 중단" >&2; return 1; }
  if [ "$rc" = 2 ]; then
    feature_finalize_record CONFLICT || return 1
    echo "[FINALIZE_CONFLICT] B/O/F 3-way merge 충돌 — 자동 해결하지 않는다. 원본·index·worktree·브랜치·archive 모두 그대로. 충돌 경로:" >&2
    printf '%s\n' "$FINALIZE_CONFLICT_FILES" | sed 's/^/  /' >&2
    echo "  기록: $FINALIZE_RECORD (conflict_files). 사용자가 원본 또는 worktree 에서 충돌을 해소한 뒤(worktree 를 바꿨으면 feature-run.sh --feature $(jq -r .feature "$FEATURE_META") --reapprove 로 재승인) 같은 명령으로 재시도" >&2
    return 2
  fi
  if [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_SOURCE_TREE" ]; then
    echo "[finalize] 원본에 반영할 변경 없음 (merge 결과 = 원본 tree)"
  fi
  feature_finalize_debug_point pre-apply
  # 반영 직전 재확인: validate 이후 원본·피처 worktree 가 바뀌었으면 O·F(와 M 검사 증거)가 기준이 아니다 — 아무것도 쓰지 않고 중단
  now_tree="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree)" || return 1
  [ "$now_tree" = "$FINALIZE_SOURCE_TREE" ] \
    || { feature_finalize_record FAILED ".cleanup.error=\"원본이 검증 이후 바뀜 ($now_tree)\"" ; echo "[FAIL] 검증 이후 원본 working tree 가 바뀜(다른 writer, $now_tree) — 반영하지 않음. 원본이 조용해진 뒤 재실행" >&2; return 1; }
  now_tree="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || return 1
  [ "$now_tree" = "$FINALIZE_FEATURE_TREE" ] \
    || { feature_finalize_record FAILED ".cleanup.error=\"피처 worktree 가 검증 이후 바뀜 ($now_tree)\"" ; echo "[FAIL] 검증 이후 피처 worktree 가 바뀜($now_tree) — 반영하지 않음" >&2; return 1; }
  feature_finalize_apply "$FINALIZE_SOURCE_TREE" "$FINALIZE_MERGE_TREE" || return $?
  feature_finalize_after_apply "$id" "$FINALIZE_AFTER_TREE"
}
