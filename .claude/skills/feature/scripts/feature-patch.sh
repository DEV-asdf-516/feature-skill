#!/usr/bin/env bash
# =============================================================
# 피처 patch 페이지 빌드 — /feature-patch 스킬이 부른다. 저장소의 어느 working tree 에서든 실행한다.
# 사용법:
#   feature-patch.sh --feature <id> [--summary <한 줄>]
#   feature-patch.sh --list
# patch 출처:
#   피처 worktree 가 있으면 feature.json.bootstrap_tree(B) → 지금 worktree snapshot(F) 의 diff (finalize 전 · FINALIZE_CONFLICT 뒤)
#   worktree 가 없으면 원본(main 이나 연결된 worktree)의 최신 유효 finalize archive 의 feature.patch (finalize 가 남긴 B→F 원문 그대로)
#   원본과 기록은 feature-worktree.sh 의 feature_finalize_select_record 가 고른다
#   finalize 와 같은 명령(diff-tree -r -p --binary --no-renames)으로 만든다.
# 결과: <그 피처의 원본>/.agent-work/feature-patch/<id>/ 에 index.html, patch.txt, meta.json. 원본·worktree·index·브랜치는 읽기만 한다.
# 게시(Artifact)는 하지 않는다 — 스킬이 이 폴더의 두 파일을 올린다.
# =============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 공용 버전이면 로더가 모듈을 실행하기 전에 버전 전체를 manifest 와 대조한다. 그 검증을 하는 모듈 셋은 읽기 전에 해시부터 본다.
ENTRY_DIR="$(dirname "$SCRIPT_DIR")"
if [ -e "$ENTRY_DIR/release-manifest.json" ] || [ -L "$ENTRY_DIR/release-manifest.json" ]; then
  for _entry_module in paths runtime-artifact release; do
    _entry_module="$ENTRY_DIR/scripts/lib/$_entry_module.sh"
    jq -e --arg p "${_entry_module#"$ENTRY_DIR"/}" --arg sha "$({ sha256sum "$_entry_module" || shasum -a 256 "$_entry_module"; } 2>/dev/null | cut -c1-64)" \
      'any(.files[]; .path == $p and .sha256 == $sha)' "$ENTRY_DIR/release-manifest.json" >/dev/null 2>&1 \
      || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $_entry_module 이 없거나 release-manifest.json 의 해시와 다르다 (런타임 $ENTRY_DIR) — 설치된 버전이 손상됐다. 아무것도 쓰지 않았고 다른 버전으로 대신하지 않는다" >&2; exit 1; }
    source "$_entry_module"
  done
  unset _entry_module
  release_entry_verify "$ENTRY_DIR"
fi
source "$SCRIPT_DIR/lib/bootstrap.sh"
source "$SCRIPT_DIR/feature-worktree.sh"
[ -z "${FEATURE_PROJECT_ROOT:-}" ] || cd "$FEATURE_PROJECT_ROOT"

USAGE="feature-patch.sh --feature <id> [--summary <한 줄>] | --list"
id=""; summary=""; list=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --feature) [ "$#" -ge 2 ] || { echo "[FAIL] --feature 뒤에 id 가 필요하다 ($USAGE)" >&2; exit 1; }; id="$2"; shift ;;
    --summary) [ "$#" -ge 2 ] || { echo "[FAIL] --summary 뒤에 문장이 필요하다 ($USAGE)" >&2; exit 1; }; summary="$2"; shift ;;
    --list) list=1 ;;
    *) echo "[FAIL] 알 수 없는 인자: $1 ($USAGE)" >&2; exit 1 ;;
  esac
  shift
done

main_root="$(feature_main_root)"

if [ "$list" = 1 ]; then
  echo "[worktree] (finalize 전)"
  git -C "$main_root" worktree list --porcelain | awk -v p="refs/heads/$FEATURE_BRANCH_PREFIX" 'index($0, "branch " p) == 1 { print "  " substr($0, length("branch " p) + 1) }'
  echo "[archive] (finalize 기록)"
  roots="$(feature_origin_roots)" || { echo "[FAIL] 저장소의 working tree 목록을 읽을 수 없다" >&2; exit 1; }
  while IFS= read -r root; do
    for archive in "$(feature_finalize_archive_dir "$root" "")"*/*/; do
      [ -d "$archive" ] || continue
      archive="${archive%/}"; id="$(basename "$(dirname "$archive")")"
      if cause="$(feature_finalize_record_check "$root" "$id" "$archive")"; then status="$(jq -r .status "$archive/finalize.json")"
      else status=INVALID; echo "[WARN] 쓸 수 없는 finalize 기록: $archive: $cause" >&2; fi
      printf '  %s\t%s\t%s' "$id" "$(basename "$archive")" "$status"
      [ "$root" = "$main_root" ] || printf '\t%s' "$root"
      printf '\n'
    done
  done <<< "$roots"
  exit 0
fi

[ -n "$id" ] || { echo "[FAIL] --feature <id> 가 필요하다 ($USAGE)" >&2; exit 1; }

agent_work=""

locate_rc=0; feature_worktree_locate_existing "$id" || locate_rc=$?
case "$locate_rc" in
  0)
    binding_require "$FEATURE_ROOT" || exit 1
    base="$(jq -r '.bootstrap_tree // empty' "$FEATURE_META")"
    [ -n "$base" ] || { echo "[FAIL] $FEATURE_META 에 bootstrap_tree 가 없다 — 기준선(B)을 추측하지 않는다" >&2; exit 1; }
    feat="$(cd "$FEATURE_ROOT" && snapshot_worktree_tree)" || { echo "[FAIL] worktree snapshot 실패: $FEATURE_ROOT" >&2; exit 1; }
    roots="$(feature_origin_roots)" && origin_root="$(cd "$FEATURE_SOURCE_ROOT" 2>/dev/null && pwd -P)" && grep -qxF -- "$origin_root" <<< "$roots" \
      || { echo "[FAIL] $FEATURE_META 의 원본($FEATURE_SOURCE_ROOT)이 이 저장소의 working tree 가 아니다" >&2; exit 1; }
    out="$origin_root/$WORK_DIR/feature-patch/$id"; patch_tmp="$out/patch.txt.tmp"
    mkdir -p "$out"
    git -C "$FEATURE_ROOT" diff-tree -r -p --binary --no-renames "$base" "$feat" > "$patch_tmp"
    origin="피처 worktree $FEATURE_ROOT (finalize 전, 지금 상태)"
    agent_work="$FEATURE_ROOT/$WORK_DIR"
    ;;
  2)
    select_rc=0; rec="$(feature_finalize_select_record "$id")" || select_rc=$?
    [ "$select_rc" != 2 ] || echo "[FAIL] feature $id 의 worktree($FEATURE_WORKTREE_PATH)도 finalize 기록도 없다" >&2
    [ "$select_rc" = 0 ] || exit 1
    archive="$(dirname "$rec")"
    binding_require "$archive" || exit 1
    origin_root="${rec%"$(feature_finalize_archive_dir "" "$id")"/*}"
    out="$origin_root/$WORK_DIR/feature-patch/$id"; patch_tmp="$out/patch.txt.tmp"
    mkdir -p "$out"
    cp "$archive/feature.patch" "$patch_tmp"
    base="$(jq -r '.base_tree // empty' "$rec")"; feat="$(jq -r '.feature_tree // empty' "$rec")"
    origin="finalize archive $(basename "$archive") ($(jq -r .status "$rec"))"
    agent_work="$archive/agent-work"
    ;;
  *) exit 1 ;;
esac

[ -s "$patch_tmp" ] || { rm -f "$patch_tmp"; echo "[FAIL] feature $id 의 변경이 없다 (B=$base F=$feat)" >&2; exit 1; }
mv "$patch_tmp" "$out/patch.txt"

[ -n "$summary" ] || summary="feature $id 변경분"

counts="$(awk '
  /^diff --git / { files++; next }
  /^\+\+\+ / || /^--- / { next }
  /^\+/ { add++; next }
  /^-/ { del++ }
  END { printf "%d %d %d", files, add, del }' "$out/patch.txt")"
read -r n_files n_add n_del <<< "$counts"
bytes="$(wc -c < "$out/patch.txt" | tr -d ' ')"
sha="$(sha256_stdin < "$out/patch.txt")"
title="feature $id patch"

jq -Rrs --arg title "$title" --arg sub "$summary" --arg files "$n_files" --arg add "$n_add" --arg del "$n_del" \
   --arg base "${base:0:7}" --arg origin "$origin" --arg sha "$sha" --arg bytes "$bytes" --arg download "feature-$id.patch.txt" '
  gsub("__TITLE__"; $title | @html) | gsub("__SUB__"; $sub | @html) | gsub("__FILES__"; $files) | gsub("__ADD__"; $add)
  | gsub("__DEL__"; $del) | gsub("__BASE__"; $base | @html) | gsub("__ORIGIN__"; $origin | @html) | gsub("__SHA__"; $sha) | gsub("__BYTES__"; $bytes)
  | gsub("__DOWNLOAD__"; $download | @html)' \
  "$FEATURE_SKILL_DIR/templates/feature-patch.html" > "$out/index.html"

jq -n --arg feature "$id" --arg title "$title" --arg origin "$origin" --arg origin_root "$origin_root" --arg base "$base" --arg feat "$feat" --arg sha "$sha" \
   --argjson bytes "$bytes" --argjson files "$n_files" --argjson add "$n_add" --argjson del "$n_del" --arg summary "$summary" \
   --arg agent_work "$( [ -d "$agent_work" ] && printf '%s' "$agent_work" )" --arg out "$out" \
  '{feature:$feature, title:$title, origin:$origin, origin_root:$origin_root, base_tree:$base, feature_tree:$feat, sha256:$sha, bytes:$bytes,
    files:$files, add:$add, del:$del, summary:$summary, agent_work:(if $agent_work == "" then null else $agent_work end), out_dir:$out}' > "$out/meta.json"

cat "$out/meta.json"
# 게시 전 확인용: 추가된 줄 가운데 비밀값처럼 보이는 줄(오탐 포함)
secrets="$(grep -nE '^\+' "$out/patch.txt" | grep -iE '(api[_-]?key|secret|passw(or)?d|private[_-]?key|access[_-]?token|BEGIN [A-Z ]*PRIVATE KEY|AKIA[0-9A-Z]{16}|sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,})' | head -40 || true)"
if [ -n "$secrets" ]; then
  echo "[secret candidates] patch.txt 줄 번호:"
  printf '%s\n' "$secrets" | cut -c1-200
else
  echo "[secret candidates] 없음"
fi
