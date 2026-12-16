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
