#!/usr/bin/env bash
# 기준 tree와 양쪽 변경으로 원본에 반영할 tree를 계산한다.

# B/O/F 3-way 결과를 object 로만 계산한다(원본 index·working tree 미접촉). 0: FINALIZE_MERGE_TREE / 2: 충돌(FINALIZE_CONFLICT_FILES, 줄 단위) / 1: 오류
feature_finalize_compute_merge() {
  local out rc=0
  FINALIZE_MERGE_TREE=""; FINALIZE_CONFLICT_FILES=""
  out="$(git -C "$FEATURE_SOURCE_ROOT" merge-tree --write-tree --name-only -z --merge-base="$FINALIZE_BASE_TREE" "$FINALIZE_SOURCE_TREE" "$FINALIZE_FEATURE_TREE" | tr '\0' '\n'; exit "${PIPESTATUS[0]}")" || rc=$?
  case "$rc" in
    0) FINALIZE_MERGE_TREE="$out"; return 0;;
    1) FINALIZE_MERGE_TREE="$(printf '%s\n' "$out" | head -1)"
       FINALIZE_CONFLICT_FILES="$(printf '%s\n' "$out" | awk 'NR==1{next} /^$/{exit} {print}')"
       return 2;;
    *) echo "[FAIL] git merge-tree 실패 (exit $rc) — git 2.38 이상이 필요하다" >&2; return 1;;
  esac
}

# 충돌 경로마다 사용자가 고른 쪽(feature = F, source = O)의 내용으로 결과 tree 를 object 로만 만든다(임시 index — 원본·실제 index 미접촉).
# 충돌 경로 전부를 정확히 한 번씩 지정해야 한다. 결과: FINALIZE_MERGE_TREE(해결 결과) FINALIZE_CONFLICT_RESOLUTIONS(JSON) / 실패 1
feature_finalize_resolve_conflicts() {
  local spec path side idx gitdir entry tree listed="" missing="" bad="" res='[]'
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    path="${spec%=*}"; side="${spec##*=}"
    case "$side" in feature|source) ;; *) bad="$bad $spec(쪽은 feature|source)";; esac
    printf '%s\n' "$FINALIZE_CONFLICT_FILES" | grep -qxF -- "$path" || bad="$bad $path(충돌 경로가 아님)"
    printf '%s' "$listed" | grep -qxF -- "$path" && bad="$bad $path(두 번 지정)"
    listed="$listed$path"$'\n'
  done <<< "$FINALIZE_RESOLVE_CONFLICTS"
  while IFS= read -r path; do
    [ -z "$path" ] || printf '%s' "$listed" | grep -qxF -- "$path" || missing="$missing $path"
  done <<< "$FINALIZE_CONFLICT_FILES"
  [ -z "$bad$missing" ] || { echo "[FAIL] --resolve-conflict 지정이 충돌 집합과 맞지 않음:${bad:+ 잘못된 지정$bad}${missing:+ / 지정 안 한 충돌$missing} — 아무것도 쓰지 않았다" >&2; return 1; }
  gitdir="$(git -C "$FEATURE_SOURCE_ROOT" rev-parse --absolute-git-dir)" || return 1
  idx="$gitdir/feature-resolve.index.$$"
  GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" read-tree "$FINALIZE_MERGE_TREE" || { rm -f "$idx"; return 1; }
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    path="${spec%=*}"; side="${spec##*=}"
    tree="$FINALIZE_FEATURE_TREE"; [ "$side" = feature ] || tree="$FINALIZE_SOURCE_TREE"
    entry="$(git --literal-pathspecs -C "$FEATURE_SOURCE_ROOT" ls-tree "$tree" -- "$path")"
    if [ -n "$entry" ]; then
      GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" update-index --add --cacheinfo "$(printf '%s' "$entry" | awk '{print $1}')" "$(printf '%s' "$entry" | awk '{print $3}')" "$path" || { rm -f "$idx"; return 1; }
    else
      GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" update-index --force-remove -- "$path" || { rm -f "$idx"; return 1; }
    fi
    res="$(jq -c --arg p "$path" --arg s "$side" --arg b "$(printf '%s' "$entry" | awk '{print $3}')" '. + [{path:$p, side:$s, blob:(if $b == "" then null else $b end)}]' <<< "$res")"
  done <<< "$FINALIZE_RESOLVE_CONFLICTS"
  FINALIZE_MERGE_TREE="$(GIT_INDEX_FILE="$idx" git -C "$FEATURE_SOURCE_ROOT" write-tree)" || { rm -f "$idx"; return 1; }
  rm -f "$idx"
  FINALIZE_CONFLICT_RESOLUTIONS="$res"; FINALIZE_RESOLVED_CONFLICTS="$FINALIZE_CONFLICT_FILES"; FINALIZE_CONFLICT_FILES=""
  echo "[apply-unapproved] 충돌 해결(사용자 지정): $(jq -r '[.[] | "\(.path)=\(.side)"] | join(", ")' <<< "$res") → 결과 tree $FINALIZE_MERGE_TREE"
}

# 미승인 반영 계획(읽기 전용 — 원본·index·worktree·archive 를 쓰지 않는다)
feature_finalize_unapproved_plan() { # merge-rc
  local id; id="$(jq -r .feature "$FEATURE_META")"
  echo "[apply-unapproved PLAN] feature $id — 리뷰 미승인 / 사용자 수용(ACCEPT_CURRENT) / 아직 반영 안 함"
  (cd "$FEATURE_ROOT" && user_acceptance_summary | sed 's/^/  수용: /')
  echo "  원본 $FEATURE_SOURCE_ROOT — HEAD $(git -C "$FEATURE_SOURCE_ROOT" rev-parse --short HEAD), index 는 쓰지 않는다(staged 변경 보존), 커밋·push 없음"
  echo "  B(bootstrap) $FINALIZE_BASE_TREE / O(원본 지금) $FINALIZE_SOURCE_TREE / F(검사한 피처 tree) $FINALIZE_FEATURE_TREE"
  if [ "$1" = 2 ]; then
    echo "  병합: 충돌 — 경로:"; printf '%s\n' "$FINALIZE_CONFLICT_FILES" | sed 's/^/    /'
    return 0
  fi
  echo "  병합 결과 R $FINALIZE_MERGE_TREE — $( [ "$FINALIZE_MERGE_TREE" = "$FINALIZE_FEATURE_TREE" ] && echo "F 와 같다(검사한 코드 그대로 반영)" || echo "F 와 다르다(원본의 다른 변경과 합쳐진다 — 합친 결과는 검사하지 않았다)")"
  echo "  원본에서 바뀔 경로(O → R):"
  git -C "$FEATURE_SOURCE_ROOT" diff-tree -r --name-status --no-renames "$FINALIZE_SOURCE_TREE" "$FINALIZE_MERGE_TREE" | sed 's/^/    /'
  echo "  반영 뒤: finalize 기록 APPLIED_UNAPPROVED, worktree·브랜치·archive 보존(정리 안 함)"
}
