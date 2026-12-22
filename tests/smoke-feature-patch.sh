#!/usr/bin/env bash
# =============================================================
# 스모크: /feature-patch 빌드 스크립트(scripts/feature-patch.sh) — LLM 호출 없음, 임시 저장소
# 사용법: bash tests/smoke-feature-patch.sh   (어디서든 실행 가능)
#
# 사례:
#   1. finalize 전: 피처 worktree 의 B→지금 F patch (bootstrap 당시 원본 dirty 변경은 빠지고 untracked 신규 파일은 들어감),
#      patch.txt = diff-tree 결과, index.html 자리 표시자 전부 치환·기본 부제, meta.agent_work, 원본 status/index 불변
#   2. --summary 부제와 HTML escape
#   3. finalize 뒤(worktree 없음): 마지막 archive 의 feature.patch 를 바이트 그대로 쓴다(이전 archive 무시)
#   4. worktree·archive 둘 다 없음 → exit 1, 출력 폴더를 만들지 않음
#   5. --list 가 worktree·archive 후보를 보여 준다
#   6. 스킬 문서의 실행 명령은 <skill_dir> 기준이고, 그 자리에 런타임 디렉터리를 넣으면 실제 파일이다
#   7. 연결된 원본: finalize 전에는 그 원본 아래에 만들고, finalize 뒤에는 main·그 원본·제3의 worktree 가 같은 기록을 쓴다. --list 의 네 번째 열, FEATURE_PROJECT_ROOT
#   8. 두 원본의 같은 id: 기록이 있는 원본 안에서는 그 원본, 제3의 worktree 에서는 원본을 나열하고 멈춤
#   9. 쓸 수 없는 기록(없음·읽을 수 없음·다른 피처·다른 원본·patch 없음·결속 사본 불일치·결속의 원본 불일치): 같은 원본의 이전 유효 기록을 쓰고,
#      그것도 없으면 다른 원본에 유효한 기록이 있어도 원인을 내고 멈춤. 원본이 사라진 살아 있는 피처도 멈춤
#      7~9 의 모든 실행은 모든 working tree 의 git status·index 해시를 바꾸지 않는다
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-patch-$$"
mkdir -p "$TMP/proj/.claude/hooks" "$TMP/proj/.claude/skills"
TMP="$(cd "$TMP" && pwd -P)"; SRC="$TMP/proj"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

cp -R "$SKILL_SRC" "$SRC/.claude/skills/feature" && config_fixture_reset "$SRC/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$SRC/.claude/hooks/" 2>/dev/null || echo "core rules" > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
mkdir -p "$SRC/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
CFG="$SRC/.claude/skills/feature/config.sh"
sed -i.bak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN="true"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND="legacy_exec"|; s|^CODEX_BIN=.*|CODEX_BIN="true"|; s/^TEST_CMD=.*/TEST_CMD="true"/; s/^LINT_CMD=.*/LINT_CMD="true"/' "$CFG" && rm -f "$CFG.bak"
SCRIPTS="$SRC/.claude/skills/feature/scripts"
PATCH="$SCRIPTS/feature-patch.sh"
GIT="git -c user.email=smoke@test -c user.name=smoke"

cd "$SRC" || exit 1
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
mkdir -p src && printf 'a1\na2\n' > src/a.txt && echo keep > src/keep.txt
$GIT add -A && $GIT commit -qm base || fail "초기 커밋 실패"
echo "source dirty" > src/dirty.txt   # bootstrap 당시 원본 dirty — patch 에 들어가면 안 된다

# 실제 부트스트랩으로 worktree 와 feature.json(bootstrap_tree) 을 만든다
(source "$SCRIPTS/lib/bootstrap.sh" && source "$SCRIPTS/feature-worktree.sh" && feature_worktree_bootstrap p1 >/dev/null) || fail "부트스트랩 실패"
WT="$TMP/proj-feature-p1"
[ -f "$WT/.agent-work/feature.json" ] || fail "부트스트랩이 feature.json 을 만들지 않음"
printf 'a1\nA2\na3\n' > "$WT/src/a.txt"
echo new > "$WT/src/new.txt"

# --- 1. finalize 전 ---
status_before="$(git status --porcelain)"; index_before="$(git ls-files --stage -v | shasum)"
out1="$(bash "$PATCH" --feature p1 2>&1)" || fail "1: worktree 경로 실패: $out1"
OUT="$SRC/.agent-work/feature-patch/p1"
[ -s "$OUT/patch.txt" ] && [ -s "$OUT/index.html" ] && [ -s "$OUT/meta.json" ] || fail "1: 산출물 누락"
base="$(jq -r .bootstrap_tree "$WT/.agent-work/feature.json")"; feat="$(jq -r .feature_tree "$OUT/meta.json")"
[ "$(jq -r .base_tree "$OUT/meta.json")" = "$base" ] || fail "1: base_tree 가 bootstrap_tree 가 아님"
git diff-tree -r -p --binary --no-renames "$base" "$feat" | cmp -s - "$OUT/patch.txt" || fail "1: patch.txt 가 diff-tree B F 와 다름"
grep -q '^+++ b/src/new.txt' "$OUT/patch.txt" || fail "1: untracked 신규 파일 누락"
grep -q '^+A2' "$OUT/patch.txt" || fail "1: 수정 누락"
! grep -q 'dirty.txt' "$OUT/patch.txt" || fail "1: bootstrap 당시 원본 dirty 변경이 patch 에 들어감"
[ "$(jq -r '"\(.files) \(.add) \(.del)"' "$OUT/meta.json")" = "2 3 1" ] || fail "1: 파일·증감 집계 틀림: $(jq -c . "$OUT/meta.json")"
! grep -qE '__(TITLE|SUB|FILES|ADD|DEL|BASE|ORIGIN|SHA|BYTES|DOWNLOAD)__' "$OUT/index.html" || fail "1: 자리 표시자 남음"
grep -q '<p class="sub">feature p1 변경분</p>' "$OUT/index.html" || fail "1: 기본 부제 아님"
[ "$(jq -r .agent_work "$OUT/meta.json")" = "$WT/.agent-work" ] || fail "1: meta.agent_work 가 worktree .agent-work 가 아님"
grep -q '<b id="m-files">2</b>' "$OUT/index.html" || fail "1: 파일 수 치환 실패"
grep -q 'data-filename="feature-p1.patch.txt"' "$OUT/index.html" || fail "1: 다운로드 파일명 치환 실패"
grep -q "fetch('patch.txt')" "$OUT/index.html" || fail "1: 페이지가 patch.txt 를 읽지 않음"
[ "$(git status --porcelain)" = "$status_before" ] && [ "$(git ls-files --stage -v | shasum)" = "$index_before" ] || fail "1: 원본 status/index 가 바뀜"
pass "1: finalize 전 worktree patch"

# --- 2. --summary 우선 ---
bash "$PATCH" --feature p1 --summary "<b>직접</b> 쓴 & 요약" >/dev/null 2>&1 || fail "2: 실행 실패"
grep -q '<p class="sub">&lt;b&gt;직접&lt;/b&gt; 쓴 &amp; 요약</p>' "$OUT/index.html" || fail "2: --summary 반영·escape 실패"
pass "2: --summary"

# --- 3. finalize 뒤: 마지막 archive ---
git worktree remove --force "$WT" && git branch -D -q feature/p1 || fail "3: worktree 정리 실패"
ARCH="$SRC/.agent-work/archive/worktree/p1"
mkdir -p "$ARCH/20260101-000000/agent-work" "$ARCH/20260102-000000/agent-work"
echo "old patch" > "$ARCH/20260101-000000/feature.patch"
jq -n '{feature:"p1", status:"CONFLICT", base_tree:"b0", feature_tree:"f0"}' > "$ARCH/20260101-000000/finalize.json"
cp "$OUT/patch.txt" "$ARCH/20260102-000000/feature.patch"
jq -n --arg b "$base" --arg f "$feat" '{feature:"p1", status:"FINALIZED", base_tree:$b, feature_tree:$f}' > "$ARCH/20260102-000000/finalize.json"
rm -rf "$OUT"
out3="$(bash "$PATCH" --feature p1 2>&1)" || fail "3: archive 경로 실패: $out3"
cmp -s "$ARCH/20260102-000000/feature.patch" "$OUT/patch.txt" || fail "3: 마지막 archive 의 feature.patch 와 다름"
[ "$(jq -r .origin "$OUT/meta.json")" = "finalize archive 20260102-000000 (FINALIZED)" ] || fail "3: origin 틀림: $(jq -r .origin "$OUT/meta.json")"
[ "$(jq -r .agent_work "$OUT/meta.json")" = "$ARCH/20260102-000000/agent-work" ] || fail "3: meta.agent_work 가 archive agent-work 가 아님"
pass "3: finalize 뒤 archive patch"

# --- 4. 둘 다 없음 ---
rc=0; bash "$PATCH" --feature nope >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] || fail "4: exit $rc (기대 1)"
[ ! -e "$SRC/.agent-work/feature-patch/nope" ] || fail "4: 실패했는데 출력 폴더를 만듦"
pass "4: 대상 없음 거부"

# --- 5. --list ---
(source "$SCRIPTS/lib/bootstrap.sh" && source "$SCRIPTS/feature-worktree.sh" && feature_worktree_bootstrap p2 >/dev/null) || fail "5: 부트스트랩 실패"
list="$(bash "$PATCH" --list 2>&1)" || fail "5: --list 실패"
printf '%s\n' "$list" | grep -qx '  p2' || fail "5: worktree 후보 누락: $list"
printf '%s\n' "$list" | grep -q "p1	20260102-000000	FINALIZED" || fail "5: archive 후보 누락: $list"
pass "5: --list"

# --- 6. 스킬 문서의 경로 ---
DOC="$PROJECT_SRC/.claude/skills/feature-patch/SKILL.md"
commands="$(grep -oE '`bash [^`]*`' "$DOC" | tr -d '`')"
[ "$(wc -l <<< "$commands" | tr -d ' ')" = 2 ] && ! grep -qv '^bash <skill_dir>/scripts/feature-patch\.sh --' <<< "$commands" || fail "6: 실행 명령이 <skill_dir> 기준이 아님: $commands"
list_command="$(grep -- '--list' <<< "$commands")"
[ "$(eval "${list_command/<skill_dir>/$SRC/.claude/skills/feature}" 2>&1)" = "$list" ] || fail "6: 문서의 --list 명령이 같은 결과를 내지 않음"
pass "6: 문서의 명령은 <skill_dir> 기준"

# --- 7. 연결된 원본 ---
LINK="$TMP/linked"; THIRD="$TMP/third"
git worktree add -q --detach "$LINK" && git worktree add -q --detach "$THIRD" || fail "7: 연결된 worktree 준비 실패"
trees_state() {
  local tree
  git worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r tree; do
    echo "$tree"; GIT_OPTIONAL_LOCKS=0 git -C "$tree" status --porcelain; shasum "$(git -C "$tree" rev-parse --absolute-git-dir)/index"
  done
}
patch_in() { # cwd args… → RC, 출력 $TMP/out · $TMP/err. 추적 파일과 index 는 그대로다
  local cwd="$1" before; shift
  before="$(trees_state)"; RC=0
  (cd "$cwd" && bash "$PATCH" "$@") > "$TMP/out" 2> "$TMP/err" || RC=$?
  [ "$(trees_state)" = "$before" ] || fail "$cwd 에서 $*: 어느 working tree 의 status 나 index 가 바뀜"
}
record_at() { # origin id stamp patch-text → 유효한 archive 하나. 경로는 REC_DIR
  REC_DIR="$1/.agent-work/archive/worktree/$2/$3"; mkdir -p "$REC_DIR/agent-work"
  printf '%s\n' "$4" > "$REC_DIR/feature.patch"
  jq -n --arg id "$2" --arg root "$1" --arg b "base-$3" --arg f "feat-$3" '{feature:$id, source_root:$root, status:"FINALIZED", base_tree:$b, feature_tree:$f}' > "$REC_DIR/finalize.json"
}
edit_record() { jq "$2" "$1/finalize.json" > "$TMP/edit.json" && cat "$TMP/edit.json" > "$1/finalize.json" || fail "기록 수정 실패: $1"; }
built_from() { # label origin id archive
  local out="$2/.agent-work/feature-patch/$3"
  [ "$RC" = 0 ] || fail "$1: 실패(rc $RC): $(cat "$TMP/err")"
  cmp -s "$4/feature.patch" "$out/patch.txt" || fail "$1: patch.txt 가 $4 의 feature.patch 와 다름"
  jq -e --arg root "$2" --arg out "$out" --arg sha "$(shasum -a 256 < "$4/feature.patch" | cut -c1-64)" --arg origin "finalize archive $(basename "$4") (" --slurpfile rec "$4/finalize.json" \
    '.origin_root == $root and .out_dir == $out and .sha256 == $sha and (.origin | startswith($origin)) and .base_tree == $rec[0].base_tree and .feature_tree == $rec[0].feature_tree' "$out/meta.json" >/dev/null \
    || fail "$1: meta.json 이 기록과 다름: $(jq -c . "$out/meta.json")"
  echo stale > "$out/patch.txt"
}
stopped() { # label id 기대 문구… — exit 1, 원인, 어느 원본에도 출력 없음
  local label="$1" id="$2" want tree; shift 2
  [ "$RC" = 1 ] || fail "$label: exit $RC (기대 1)"
  for want in "$@"; do grep -qF -- "$want" "$TMP/err" || fail "$label: 원인 '$want' 가 없음: $(cat "$TMP/err")"; done
  for tree in "$SRC" "$LINK" "$THIRD"; do [ ! -e "$tree/.agent-work/feature-patch/$id" ] || fail "$label: 멈췄는데 $tree 에 출력을 만듦"; done
}
(cd "$LINK" && source "$SCRIPTS/lib/bootstrap.sh" && source "$SCRIPTS/feature-worktree.sh" && feature_worktree_bootstrap l1 >/dev/null 2>&1) || fail "7: 연결된 원본의 부트스트랩 실패"
echo linked > "$TMP/proj-feature-l1/src/linked.txt"
L1_OUT="$LINK/.agent-work/feature-patch/l1"
patch_in "$SRC" --feature l1
[ "$RC" = 0 ] && grep -q '^+linked' "$L1_OUT/patch.txt" && [ ! -e "$SRC/.agent-work/feature-patch/l1" ] || fail "7: finalize 전 patch 가 연결된 원본 아래에 없음(rc $RC): $(cat "$TMP/err")"
[ "$(jq -r .origin_root "$L1_OUT/meta.json")" = "$LINK" ] || fail "7: finalize 전 origin_root 가 연결된 원본이 아님"
record_at "$LINK" l1 20260301-000000 archived; L1_DIR="$REC_DIR"
patch_in "$LINK" --feature l1
[ "$RC" = 0 ] && grep -q '^+linked' "$L1_OUT/patch.txt" || fail "7: archive 가 있어도 살아 있는 worktree 가 먼저여야 함"
cp "$L1_OUT/patch.txt" "$L1_DIR/feature.patch"
git worktree remove --force "$TMP/proj-feature-l1" && git branch -D -q feature/l1 || fail "7: worktree 정리 실패"
record_at "$LINK" l1 20260201-000000 older
for cwd in "$SRC" "$LINK" "$THIRD" "$THIRD/src"; do
  patch_in "$cwd" --feature l1; built_from "7($cwd)" "$LINK" l1 "$L1_DIR"
done
export FEATURE_PROJECT_ROOT="$SRC"; patch_in "$TMP" --feature l1; unset FEATURE_PROJECT_ROOT
built_from "7(FEATURE_PROJECT_ROOT)" "$LINK" l1 "$L1_DIR"
patch_in "$THIRD" --list
grep -qx "  l1	20260301-000000	FINALIZED	$LINK" "$TMP/out" && grep -qx "  p1	20260102-000000	FINALIZED" "$TMP/out" || fail "7: --list 가 원본을 구분하지 않음: $(cat "$TMP/out")"
patch_in "$THIRD" --feature p1; built_from "7(main 원본)" "$SRC" p1 "$ARCH/20260102-000000"
pass "7: 연결된 원본"

# --- 8. 두 원본의 같은 id ---
record_at "$SRC" twin 20260401-000000 "main twin"; TWIN_MAIN="$REC_DIR"
record_at "$LINK" twin 20260402-000000 "linked twin"; TWIN_LINK="$REC_DIR"
patch_in "$THIRD" --feature twin; stopped "8" twin "[FAIL]" "  $SRC" "  $LINK"
patch_in "$SRC" --feature twin; built_from "8(main)" "$SRC" twin "$TWIN_MAIN"
patch_in "$LINK" --feature twin; built_from "8(linked)" "$LINK" twin "$TWIN_LINK"
pass "8: 두 원본의 같은 id"

# --- 9. 쓸 수 없는 기록 ---
runtime_json() { jq -nc --arg root "$1" --arg at "$2" '{version:1, runtime_id:"abc-1", commit:"abc", manifest_sha256:"m", origin_root:$root, created_at:$at}'; }
damage() { # kind archive
  case "$1" in
    missing) mv "$2/finalize.json" "$TMP/moved.json" ;;
    empty) : > "$2/finalize.json" ;;
    unreadable) echo '{"feature":' > "$2/finalize.json" ;;
    feature) edit_record "$2" '.feature = "other"' ;;
    origin) edit_record "$2" '.source_root = "/elsewhere"' ;;
    base-tree) edit_record "$2" 'del(.base_tree)' ;;
    feature-tree) edit_record "$2" '.feature_tree = ""' ;;
    patch) mv "$2/feature.patch" "$TMP/moved.patch" ;;
    binding) edit_record "$2" ".runtime = $(runtime_json "$LINK" 2026)"; runtime_json "$LINK" 2027 > "$2/agent-work/runtime.json" ;;
    bound-origin) edit_record "$2" ".runtime = $(runtime_json "$SRC" 2026)" ;;
  esac
}
for case in "missing:finalize.json 이 없다" "empty:finalize.json 을 읽을 수 없다" "unreadable:finalize.json 을 읽을 수 없다" "feature:의 feature 가" "origin:원본(/elsewhere)" \
    "base-tree:base_tree 또는 feature_tree 가 없다" "feature-tree:base_tree 또는 feature_tree 가 없다" "patch:feature.patch 가 없거나" \
    "binding:RUNTIME_BINDING_INVALID" "bound-origin:RUNTIME_BINDING_INVALID"; do
  kind="${case%%:*}"; cause="${case#*:}"; id="bad-$kind"
  record_at "$SRC" "$id" 20260503-000000 "다른 원본의 유효한 기록"
  record_at "$LINK" "$id" 20260502-000000 newer; NEWER="$REC_DIR"; damage "$kind" "$NEWER"
  patch_in "$LINK" --feature "$id"; stopped "9($kind, 유효한 기록 없음)" "$id" "[FAIL]" "$NEWER: " "$cause"
  record_at "$LINK" "$id" 20260501-000000 older
  patch_in "$LINK" --feature "$id"; built_from "9($kind, 이전 기록)" "$LINK" "$id" "$REC_DIR"
  grep -qF "$NEWER: " "$TMP/err" || fail "9($kind): 건너뛴 기록을 알리지 않음"
  patch_in "$LINK" --list; grep -qx "  $id	20260502-000000	INVALID	$LINK" "$TMP/out" || fail "9($kind): --list 가 쓸 수 없는 기록을 구분하지 않음"
done
record_at "$LINK" plain 20260601-000000 "원본 필드 없음"; edit_record "$REC_DIR" 'del(.source_root)'
patch_in "$SRC" --feature plain; built_from "9(원본 필드 없는 기록)" "$LINK" plain "$REC_DIR"
P2="$TMP/proj-feature-p2/.agent-work/feature.json"; jq --arg gone "$TMP/gone" '.source_root = $gone' "$P2" > "$TMP/p2.json" && cat "$TMP/p2.json" > "$P2" || fail "9: p2 준비 실패"
patch_in "$SRC" --feature p2; stopped "9(사라진 원본)" p2 "원본($TMP/gone)"
[ ! -e "$TMP/gone" ] || fail "9: 사라진 원본을 만듦"
pass "9: 쓸 수 없는 기록과 정할 수 없는 원본"
