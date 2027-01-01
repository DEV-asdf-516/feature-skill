#!/usr/bin/env bash
# 원본 반영 트랜잭션을 중단 지점부터 완료한다.

# merge 결과 R 을 원본 working tree 에 materialize. 임시 index 에 O 를 읽고 O→R 두 tree merge 로 working tree 만 갱신한다 —
# 실제 index 는 읽지도 쓰지도 않는다. unpack-trees 는 쓰기 전에 모든 경로를 검사하므로 거부되면 아무것도 바뀌지 않는다.
feature_finalize_materialize_source() { # O R
  local src="$FEATURE_SOURCE_ROOT" idx gitdir rc=0
  gitdir="$(git -C "$src" rev-parse --absolute-git-dir)" || return 1
  idx="$gitdir/feature-finalize.index.$$"
  rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$src" read-tree "$1" \
    && GIT_INDEX_FILE="$idx" git -C "$src" update-index -q --refresh >/dev/null \
    && GIT_INDEX_FILE="$idx" git -C "$src" read-tree -m -u "$1" "$2" || rc=1
  rm -f "$idx"
  return "$rc"
}

# 테스트 전용 seam: FEATURE_FINALIZE_DEBUG_HOOK 을 FEATURE_FINALIZE_DEBUG_AT(기본 pre-apply) 지점에서 원본 루트에서 실행한다
feature_finalize_debug_point() { # pre-apply | applying | applied
  [ -n "${FEATURE_FINALIZE_DEBUG_HOOK:-}" ] && [ "${FEATURE_FINALIZE_DEBUG_AT:-pre-apply}" = "$1" ] || return 0
  (cd "$FEATURE_SOURCE_ROOT" && eval "$FEATURE_FINALIZE_DEBUG_HOOK")
}

# 원본 반영(APPLYING 기록 → materialize → 결과 tree 대조). 0: FINALIZE_AFTER_TREE = R / 1: 원본 불변 거부(FAILED) / 2: 원본이 바뀐 채 R 이 아님(APPLY_INCOMPLETE)
feature_finalize_apply() { # from-tree(지금 원본) R
  local from="$1" to="$2" after
  feature_finalize_record APPLYING ".apply_from_tree=\"$from\"" || return 1
  feature_finalize_debug_point applying
  if ! feature_finalize_materialize_source "$from" "$to"; then
    after="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree || echo '?')"
    if [ "$after" = "$from" ]; then
      feature_finalize_record FAILED ".source_after_tree=\"$after\" | .cleanup.error=\"materialize 거부 — 원본 불변\"" || true
      echo "[FAIL] 원본 materialize 거부됨 — 원본은 바뀌지 않았다(tree $after). worktree·브랜치 유지. 기록: $FINALIZE_RECORD" >&2
      return 1
    fi
    feature_finalize_record APPLY_INCOMPLETE ".source_after_tree=\"$after\" | .cleanup.error=\"materialize 도중 실패\"" || true
    echo "[APPLY_INCOMPLETE] 원본 materialize 가 도중에 실패 — 원본 tree 가 $from 에서 $after 로 바뀌었다. 자동 원복하지 않는다. 같은 명령으로 재실행하면 원본을 기록과 경로 단위로 대조해 남은 경로만 잇거나 멈춘다. archive: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  feature_finalize_debug_point applied
  after="$(cd "$FEATURE_SOURCE_ROOT" && snapshot_worktree_tree)" || return 1
  if [ "$after" != "$to" ]; then
    feature_finalize_record APPLY_INCOMPLETE ".source_after_tree=\"$after\" | .cleanup.error=\"적용 결과가 기대 merge tree 와 다름\"" || true
    echo "[APPLY_INCOMPLETE] 적용 결과 검증 실패 — 기대 merge tree $to / 실제 원본 tree $after. 자동 원복하지 않는다(사용자 변경을 추측해 지우지 않는다). worktree·브랜치·archive 유지: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  FINALIZE_AFTER_TREE="$after"
}

# 반영이 끝난 뒤의 기록·정리(정상: APPLIED → 정리 → FINALIZED / 미승인: APPLIED_UNAPPROVED, 정리 없음)
feature_finalize_after_apply() { # id after-tree
  local id="$1" after_tree="$2"
  if [ "${FINALIZE_MODE:-approved}" = unapproved ]; then
    feature_finalize_record APPLIED_UNAPPROVED ".source_after_tree=\"$after_tree\"" || return 1
    (cd "$FEATURE_ROOT" && jq --arg rec "$FINALIZE_RECORD" --arg after "$after_tree" '.apply_status="APPLIED_UNAPPROVED" | .apply_record=$rec | .source_after_tree=$after' "$WORK_DIR/user-acceptance.json" > "$WORK_DIR/user-acceptance.json.tmp" \
      && mv "$WORK_DIR/user-acceptance.json.tmp" "$WORK_DIR/user-acceptance.json") || echo "[WARN] 수용 기록에 반영 상태를 남기지 못했다 — 반영 사실은 $FINALIZE_RECORD 에 있다" >&2
    echo "[apply-unapproved] APPLIED_UNAPPROVED — 리뷰 미승인 / 사용자 수용 / 원본 반영 완료(커밋 없음, index 불변) — 원본 tree $after_tree. worktree·브랜치·archive 는 보존한다(정리는 사용자가 따로 정한다). 기록: $FINALIZE_RECORD"
    return 0
  fi
  feature_finalize_record APPLIED ".source_after_tree=\"$after_tree\"" || return 1
  echo "[finalize] 원본 반영 완료 (커밋 없음, index 불변) — 원본 tree $after_tree"
  if feature_finalize_cleanup; then
    feature_finalize_record FINALIZED ".finalized_at=\$now" || return 1
    echo "[finalize] FINALIZED — feature $id: worktree $FEATURE_ROOT 제거, 브랜치 $FEATURE_BRANCH 삭제. 원본에는 커밋되지 않은 working tree 변경으로 남아 있다. 기록: $FINALIZE_RECORD"
    return 0
  fi
  feature_finalize_record APPLIED_CLEANUP_INCOMPLETE ".cleanup.error=$(printf '%s' "$FINALIZE_CLEANUP_ERROR" | jq -R .)" || return 1
  echo "[FAIL] APPLIED_CLEANUP_INCOMPLETE — 원본 반영은 성공했고 되돌리지 않는다. 정리 실패: $FINALIZE_CLEANUP_ERROR. 원인 해소 후 같은 명령으로 정리만 재시도(delta 재적용 없음). 기록: $FINALIZE_RECORD" >&2
  return 2
}

# 반영 도중 끊긴 기록(APPLYING·APPLY_INCOMPLETE)의 재실행 — 지금 원본을 기록의 O(source_before_tree)·R(merge_tree)과 경로 단위로 대조한다.
#   원본 = R            → 반영은 끝났다. 재적용 없이 기록·정리만 잇는다
#   원본 = O            → 반영되지 않았다. 기록을 ABANDONED 로 닫고 새로 진행(반환 3)
#   O→R 경로마다 O 또는 R 이고 그 밖은 O 그대로 → 일부 반영. 남은 경로만 반영한다(이미 옮긴 delta 중복 없음)
#   그 밖(다른 내용·범위 밖 변경)  → APPLY_INCOMPLETE 로 멈춘다(exit 2). 원본을 되돌리지 않는다
# 피처 tree 가 기록과 다르거나 게이트(러너·DONE·승인 지문·수용 기록)를 못 지나면 거부(1).
feature_finalize_resume() { # id record
  local id="$1" rec="$2" before merge feat cur p ob mb cb targets applied="" pending="" other="" rc=0
  before="$(jq -r '.source_before_tree // empty' "$rec")"; merge="$(jq -r '.merge_tree // empty' "$rec")"; feat="$(jq -r '.feature_tree // empty' "$rec")"
  [ -n "$before" ] && [ -n "$merge" ] && [ -n "$feat" ] || { echo "[FAIL] 반영 기록($rec)에 O/R/F tree 가 없다 — 실제 상태를 대조할 수 없다. 사람이 확인" >&2; return 1; }
  feature_worktree_validate_finalize "$rec" || return 1
  [ "$FINALIZE_FEATURE_TREE" = "$feat" ] \
    || { echo "[FAIL] 반영 도중 끊긴 기록($rec)의 피처 tree(${feat:0:12})와 지금 worktree(${FINALIZE_FEATURE_TREE:0:12})가 다르다 — 이어서 반영하지 않는다. 사람이 확인" >&2; return 1; }
  cur="$FINALIZE_SOURCE_TREE"
  FINALIZE_RECORD="$rec"; FINALIZE_ARCHIVE_DIR="$(dirname "$rec")"; FINALIZE_MERGE_TREE="$merge"; FINALIZE_SOURCE_TREE="$before"
  targets="$(git -C "$FEATURE_SOURCE_ROOT" diff-tree -r -z --name-only --no-renames "$before" "$merge" | tr '\0' '\n')"
  if [ "$cur" != "$merge" ] && [ "$cur" != "$before" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      ob="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$before" -- "$p" | awk '{print $1, $3}')"
      mb="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$merge" -- "$p" | awk '{print $1, $3}')"
      cb="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$cur" -- "$p" | awk '{print $1, $3}')"
      if [ "$cb" = "$mb" ]; then applied="$applied$p"$'\n'
      elif [ "$cb" = "$ob" ]; then pending="$pending$p"$'\n'
      else other="$other$p"$'\n'; fi
    done <<< "$targets"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf '%s\n' "$targets" | grep -qxF -- "$p" || other="$other$p (반영 대상 밖)"$'\n'
    done < <(git -C "$FEATURE_SOURCE_ROOT" diff-tree -r -z --name-only --no-renames "$before" "$cur" | tr '\0' '\n')
  fi
  if [ "${FINALIZE_PLAN_ONLY:-0}" = 1 ]; then
    echo "[apply-unapproved PLAN] feature $id — 이전 반영이 도중에 끊겼다(기록 $rec, $(jq -r .status "$rec")). 읽기만 했다 — 원본·기록을 쓰지 않았다"
    if [ "$cur" = "$before" ]; then
      echo "  원본 = 반영 전 tree — 반영 명령은 이 기록을 ABANDONED 로 닫고 처음부터 진행한다. 그 계획:"
      return 3
    fi
    if [ "$cur" = "$merge" ]; then
      echo "  원본 = 기록된 반영 결과(${merge:0:12}) — 반영 명령은 delta 를 다시 적용하지 않고 기록만 잇는다"
    elif [ -n "$other" ]; then
      echo "  반영 전(O)도 결과(R)도 아닌 경로가 있다 — 반영 명령은 이어서 반영하지 않고 멈춘다(APPLY_INCOMPLETE)"
    else
      echo "  일부만 반영됐다 — 반영 명령은 남은 경로만 반영한다"
    fi
    [ -z "$other" ] || printf '%s' "$other" | sed 's/^/    다른 내용: /'
    [ -z "$applied" ] || printf '%s' "$applied" | sed 's/^/    반영됨: /'
    [ -z "$pending" ] || printf '%s' "$pending" | sed 's/^/    남은 경로: /'
    return 0
  fi
  # Only a genuinely receipt-less legacy transaction may receive the explicit
  # LEGACY_UNVERIFIED label. Never replace an existing archived receipt.
  if { [ "$cur" = "$merge" ] || { [ "$cur" != "$before" ] && [ -z "$other" ]; }; } &&
     jq -e '.product_acceptance == null' "$rec" >/dev/null; then
    feature_finalize_record "$(jq -r .status "$rec")" ".product_acceptance=$FINALIZE_PRODUCT_ACCEPTANCE" || return 1
  fi
  if [ "$cur" = "$merge" ]; then
    echo "[finalize] 이전 반영이 원본에 끝까지 들어가 있다(원본 = merge tree ${merge:0:12}, 기록 $rec) — delta 를 다시 적용하지 않고 기록·정리만 잇는다"
    feature_finalize_after_apply "$id" "$cur"; return $?
  fi
  if [ "$cur" = "$before" ]; then
    feature_finalize_record ABANDONED ".cleanup.error=\"반영 도중 중단 — 재실행 때 원본이 반영 전 tree 그대로임을 확인\"" || return 1
    echo "[finalize] 이전 반영 시도는 원본을 바꾸지 않았다(원본 = 반영 전 tree, 기록 $rec → ABANDONED) — 처음부터 다시 진행한다"
    return 3
  fi
  if [ -n "$other" ]; then
    feature_finalize_record APPLY_INCOMPLETE ".recovery={applied:$(printf '%s' "$applied" | jq -R -s 'split("\n")|map(select(length>0))'), pending:$(printf '%s' "$pending" | jq -R -s 'split("\n")|map(select(length>0))'), other:$(printf '%s' "$other" | jq -R -s 'split("\n")|map(select(length>0))'), source_tree:\"$cur\"}" || true
    echo "[APPLY_INCOMPLETE] 반영 도중 끊긴 기록($rec)과 지금 원본이 맞지 않는다 — 반영 전(O)도 결과(R)도 아닌 경로가 있다. 이어서 반영하지 않고 되돌리지도 않는다. 사람이 확인:" >&2
    printf '%s' "$other" | sed 's/^/  다른 내용: /' >&2
    [ -z "$applied" ] || printf '%s' "$applied" | sed 's/^/  반영됨: /' >&2
    [ -z "$pending" ] || printf '%s' "$pending" | sed 's/^/  미반영: /' >&2
    echo "  원본 쪽을 O 또는 R 의 내용으로 정리한 뒤 같은 명령을 다시 실행하면 이어서 반영한다. archive: $FINALIZE_ARCHIVE_DIR" >&2
    return 2
  fi
  echo "[finalize] 이전 반영이 일부만 들어갔다 — 반영됨 $(printf '%s' "$applied" | grep -c .)개 / 남은 경로 $(printf '%s' "$pending" | grep -c .)개만 반영한다(기록 $rec)"
  feature_finalize_apply "$cur" "$merge" || return $?
  feature_finalize_after_apply "$id" "$FINALIZE_AFTER_TREE"
}

# 원본 반영·검증·archive 기록이 끝난 뒤에만. 실패해도 반영은 되돌리지 않는다. 결과: FINALIZE_CLEANUP_ERROR
feature_finalize_cleanup() {
  local src="$FEATURE_SOURCE_ROOT" wt="$FEATURE_ROOT" branch="$FEATURE_BRANCH"
  FINALIZE_CLEANUP_ERROR=""
  if [ -e "$wt" ]; then
    if git -C "$src" worktree list --porcelain | grep -qx "worktree $wt"; then
      git -C "$src" worktree remove --force "$wt" || { FINALIZE_CLEANUP_ERROR="git worktree remove 실패: $wt"; return 1; }
    else
      FINALIZE_CLEANUP_ERROR="$wt 가 git worktree list 에 없어 제거하지 않음"; return 1
    fi
  fi
  feature_finalize_record "$(jq -r .status "$FINALIZE_RECORD")" '.cleanup.worktree_removed=true' || return 1
  if git -C "$src" rev-parse --verify -q "refs/heads/$branch" >/dev/null; then
    if git -C "$src" worktree list --porcelain | grep -qx "branch refs/heads/$branch"; then
      FINALIZE_CLEANUP_ERROR="브랜치 $branch 가 다른 worktree 에서 체크아웃돼 있어 삭제하지 않음"; return 1
    fi
    # worktree 는 이미 제거됐을 수 있으므로 feature.json 이 아니라 archive 의 finalize.json(같은 값이 기록됨)과 대조한다
    [ "$branch" = "$(jq -r .branch "$FINALIZE_RECORD")" ] || { FINALIZE_CLEANUP_ERROR="삭제 대상 브랜치($branch)가 finalize 기록의 브랜치와 다름"; return 1; }
    git -C "$src" branch -D "$branch" >/dev/null || { FINALIZE_CLEANUP_ERROR="git branch -D $branch 실패"; return 1; }
  fi
  feature_finalize_record "$(jq -r .status "$FINALIZE_RECORD")" '.cleanup.branch_deleted=true' || return 1
}
