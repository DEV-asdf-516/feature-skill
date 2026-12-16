#!/usr/bin/env bash
# =============================================================
# 스모크: 피처 전용 worktree 부트스트랩 (--feature <id>) — 실제 LLM 호출 없음 (CLI 는 true), 임시 저장소
# 파일 경로: tests/smoke-feature-worktree.sh
# 사용법: bash tests/smoke-feature-worktree.sh   (어디서든 실행 가능)
#
# 사례:
#   1. clean 상태에서 전용 worktree 생성 (branch feature/<id>, 경로 <repo>-feature-<id>, 산출물은 worktree 안에만)
#   2. dirty tracked 수정/삭제·untracked 파일이 새 worktree 에 동일하게 존재 (실행 권한·symlink 포함, unstaged 로 보임)
#   3. .agent-work 와 gitignore 된 파일은 snapshot 에서 제외
#   4. bootstrap 전후 원본 HEAD / branch / index / working tree 불변 (bootstrap 커밋·stash 없음)
#   5. 피처 A 의 수정이 피처 B 와 원본 working tree 에 보이지 않음
#   6. snapshot 도중 원본 fingerprint 가 바뀌면 bootstrap 실패 — worktree·브랜치를 만들지 않음
#   7. 같은 피처 재실행은 기존 worktree 와 .agent-work 를 재사용 (중복 생성 없음, --new 도 feature.json 보존)
#   8. 기존 수동 --worktree/--branch 방식도 그대로 동작
#   9. 원본에서 러너가 실행 중이면 bootstrap 거부 / 같은 피처 worktree 에서 러너 실행 중이면 거부
#  10. dirty submodule 은 거부, clean submodule 은 gitlink 경로를 빈 디렉터리로 두고 통과
#  11. 잘못된 식별자 거부
# finalize (--feature <id> --finalize, DONE 이후 사용자 승인 뒤 — 러너 대신 run-state DONE + 승인 지문을 파일로 만들어 재현):
#  12. clean 원본: 피처 변경이 원본 working tree 에 커밋 없이 반영, worktree·브랜치 제거, archive(manifest/patch/finalize.json/agent-work) 생성
#  13. finalize 재실행: worktree 재생성 없음, delta 중복 적용 없음, "already finalized"
#  14. bootstrap 당시 원본 dirty X: B = HEAD+X, 피처 Y → 원본 = X + Y (X 중복 적용 없음), untracked 신규 파일(중첩 디렉터리 포함) 전달
#  15. finalize 전 원본의 별도 변경(다른 파일) 보존 + 원본 index(staged) byte 단위 불변
#  16. 같은 파일의 떨어진 hunk 수정 → 3-way 자동 병합
#  17. 같은 hunk 충돌 → FINALIZE_CONFLICT(exit 2), 원본 내용·index·worktree·브랜치·archive 불변/보존, 충돌 목록 기록
#  18. binary 변경·신규 전달 + feature.patch 에 binary patch 보존
#  19. 실행 권한 부여/제거·symlink 보존
#  20. archive 실패 → 원본·worktree·브랜치 불변, 복구 후 재실행 성공
#  21. 원본 반영 뒤 브랜치 삭제 실패 → 반영 유지, APPLIED_CLEANUP_INCOMPLETE 기록(exit 2), 재실행은 정리만(delta 재적용 없음)
#  22. 기준선(bootstrap_tree)을 모르는 이전 metadata → 추측 없이 거부 / version 1 의 mode new snapshot_tree 는 인정
#  23. 러너 실행 중(worktree·원본) / DONE 아님 / 승인 지문 stale / worktree 안에서 실행 / --feature 없음 / worktree·기록 없음 / 검증 뒤 원본 변경 → 거부, 아무것도 바꾸지 않음(stale 은 DONE 뒤 수정·승인 기록·실제 index 바이트 보존, 재승인 없음)
#  24. 같은 기준 세 피처를 커밋 없이 차례로 finalize — 겹치지 않는 둘은 반영, 겹치는 셋째는 CONFLICT 로 원본·실제 index 바이트·HEAD·stash 보존. 모델 CLI 는 실패 스텁(전 구간 0회)
#  25~28(goal 71 R44). APPLYING 뒤 원본 쓰기 전 중단 → 미반영 판정·ABANDONED 뒤 새로 / 반영 뒤 기록 전 중단 → 재적용 없이 기록만 잇기 / 일부 반영 → 남은 경로만,
#      반영 전·후 어느 쪽도 아닌 경로 → APPLY_INCOMPLETE(원본·실제 index 불변) / 같은 delta 가 이미 원본에 있음 → 재적용 없음
#  29~31(goal 71 R54). F 통과·M 실패(충돌 없는 결합 회귀) → FINALIZE_MERGE_FAILED, 검사는 격리 사본에서만 / 검사 불가 M → FINALIZE_MERGE_UNVERIFIED, --accept-merge <M> 뒤에만 반영 /
#      M 검사 PASS → 반영·merge_verification 증거, 피처 worktree 의 gitignore 의존성은 symlink
#  32(goal 71 R57). --finalize-diagnose — 반영 archive(정상·수동)와 지금 원본을 읽기 전용 대조(APPLIED_INTACT / FEATURE_DELTA_PRESENT / NOT_APPLIED / UNDETERMINED)
#  35. 병합 결과 검사 사본에 스킬 런타임 빌드 산출물(bin·.runtime-gen-*·스킬 저장소의 rust/target)은 링크하지 않는다
#  36. 그 빌드 경로가 아직 없어도 검사가 만든 것이 피처 worktree 에 쓰이지 않는다
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-worktree-$$"
WORK="$TMP/work"
SRC="$WORK/proj"
mkdir -p "$SRC/.claude/hooks" "$SRC/.claude/skills"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"; SRC="$WORK/proj"   # macOS /var → /private/var: 러너가 출력하는 물리 경로와 맞춘다
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# --- 임시 저장소: 스킬 복사 + CLI/명령을 true 로 ---
cp -R "$SKILL_SRC" "$SRC/.claude/skills/feature" && config_fixture_reset "$SRC/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$SRC/.claude/hooks/" 2>/dev/null || echo "core rules" > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
mkdir -p "$SRC/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
CFG="$SRC/.claude/skills/feature/config.sh"
LOADER="$SRC/.claude/skills/feature/scripts/lib/bootstrap.sh"
# 모델 CLI 는 실패하는 스텁이다 — 이 스모크는 모델을 부르지 않는다. 부르면 조용히 성공하지 않고 기록이 남는다(끝에서 0회 확인)
MODEL_LOG="$TMP/model-calls.log"; : > "$MODEL_LOG"
printf '#!/bin/sh\necho "$0 $*" >> "%s"\nexit 97\n' "$MODEL_LOG" > "$TMP/model-must-not-run" && chmod +x "$TMP/model-must-not-run"
sed -i.bak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN="'"$TMP"'/model-must-not-run"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND="legacy_exec"|; s|^CODEX_BIN=.*|CODEX_BIN="'"$TMP"'/model-must-not-run"|; s/^TEST_CMD=.*/TEST_CMD="true"/; s/^LINT_CMD=.*/LINT_CMD="true"/' "$CFG" && rm -f "$CFG.bak"
RUN="$SRC/.claude/skills/feature/scripts/feature-run.sh"
GIT="git -c user.email=smoke@test -c user.name=smoke"

cd "$SRC" || exit 1
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\nignored.log\n' > .gitignore
mkdir -p src bin && echo "a base" > src/a.txt && echo "b base" > src/b.txt && echo "del base" > src/del.txt
printf '#!/bin/sh\necho run\n' > bin/run.sh && chmod +x bin/run.sh
ln -s src/a.txt link-to-a
git add -A && $GIT commit -qm baseline
HEAD0="$(git rev-parse HEAD)"

index_hash() { git ls-files --stage -v | shasum -a 256 | awk '{print $1}'; }
src_fp() { (cd "$SRC" && source "$LOADER" && compute_worktree_fingerprint); }
wt_tree() { (cd "$1" && source "$LOADER" && snapshot_worktree_tree); }
run_feature() { # id [extra args...] → 러너 exit, 로그 $TMP/run-<id>.log
  local id="$1"; shift
  (cd "$SRC" && bash "$RUN" --feature "$id" "$@") > "$TMP/run-$id.log" 2>&1; echo $?
}

# ===== 사례 1: clean 상태에서 전용 worktree 생성 =====
rc="$(run_feature a)"
[ "$rc" = 3 ] || { cat "$TMP/run-a.log"; fail "사례1: exit 3(DESIGN_MISSING) 기대, 실제 $rc"; }
WT_A="$WORK/proj-feature-a"
[ -d "$WT_A" ] || fail "사례1: 결정론적 경로에 worktree 가 없음: $WT_A"
[ "$(git -C "$WT_A" symbolic-ref --short HEAD)" = "feature/a" ] || fail "사례1: worktree 브랜치가 feature/a 가 아님"
[ "$(git -C "$WT_A" rev-parse HEAD)" = "$HEAD0" ] || fail "사례1: worktree HEAD 가 원본 HEAD 와 다름"
git -C "$SRC" worktree list | grep -q "proj-feature-a" || fail "사례1: git worktree list 에 등록되지 않음"
[ "$(jq -r .reason "$WT_A/.agent-work/run-state.json")" = DESIGN_MISSING ] || fail "사례1: worktree 의 run-state 가 DESIGN_MISSING 이 아님"
[ "$(jq -r .mode "$WT_A/.agent-work/feature.json")" = new ] || fail "사례1: feature.json mode 가 new 가 아님"
[ "$(jq -r .branch "$WT_A/.agent-work/feature.json")" = feature/a ] || fail "사례1: feature.json branch 불일치"
[ -f "$WT_A/.agent-work/live.log" ] || fail "사례1: live.log 가 worktree 안에 없음"
[ ! -f "$SRC/.agent-work/run-state.json" ] && [ ! -f "$SRC/.agent-work/live.log" ] || fail "사례1: 원본 .agent-work 에 러너 산출물이 생김"
grep -q "$WT_A/.agent-work/contract-draft.toon" "$TMP/run-a.log" || fail "사례1: DESIGN_MISSING 안내가 worktree 절대 경로를 가리키지 않음"
[ -f "$WT_A/.codex/hooks/worker_guard.sh" ] && [ -f "$WT_A/.claude/settings.json" ] && [ -f "$WT_A/.claude/hooks/core_rules.md" ] || fail "사례1: gitignore 된 안전 게이트 설정(.codex/.claude)이 worktree 에 복사되지 않음"
[ "$(git -C "$SRC" symbolic-ref --short HEAD)" = main ] || fail "사례1: 원본 브랜치가 바뀜"
pass "사례1: clean 상태 전용 worktree 생성 (feature/a, $WT_A, 산출물은 worktree 안에만)"

# ===== 사례 2·3·4: dirty 원본 → 새 worktree 에 동일 materialize, .agent-work·ignored 제외, 원본 불변 =====
echo "a modified" > src/a.txt
echo "b modified" > src/b.txt && git add src/b.txt          # staged 변경 — index 가 HEAD 와 다른 상태에서도 index 불변이어야 한다
rm -f src/del.txt
mkdir -p new && echo "untracked content" > new/u.txt
printf '#!/bin/sh\necho new\n' > new/tool.sh && chmod +x new/tool.sh
ln -s ../src/b.txt new/link-to-b
echo "ignored" > ignored.log
mkdir -p .agent-work && echo "junk" > .agent-work/junk.txt
head_before="$(git rev-parse HEAD)"; ref_before="$(git symbolic-ref HEAD)"
index_before="$(index_hash)"; status_before="$(git status --porcelain=v1 -uall)"; fp_before="$(src_fp)"
stash_before="$(git stash list | wc -l | tr -d ' ')"; count_before="$(git rev-list --all --count)"

rc="$(run_feature b)"
[ "$rc" = 3 ] || { cat "$TMP/run-b.log"; fail "사례2: exit 3 기대, 실제 $rc"; }
WT_B="$WORK/proj-feature-b"
[ -d "$WT_B" ] || fail "사례2: worktree 없음: $WT_B"
[ "$(cat "$WT_B/src/a.txt")" = "a modified" ] || fail "사례2: tracked 수정이 worktree 에 반영되지 않음"
[ "$(cat "$WT_B/src/b.txt")" = "b modified" ] || fail "사례2: staged 수정 내용이 worktree 에 반영되지 않음"
[ ! -e "$WT_B/src/del.txt" ] || fail "사례2: tracked 삭제가 worktree 에 반영되지 않음"
[ "$(cat "$WT_B/new/u.txt")" = "untracked content" ] || fail "사례2: untracked 파일이 worktree 에 없음"
[ -x "$WT_B/new/tool.sh" ] && [ -x "$WT_B/bin/run.sh" ] || fail "사례2: 실행 권한이 보존되지 않음"
[ -L "$WT_B/new/link-to-b" ] && [ "$(readlink "$WT_B/new/link-to-b")" = "../src/b.txt" ] || fail "사례2: untracked symlink 가 보존되지 않음"
[ -L "$WT_B/link-to-a" ] || fail "사례2: tracked symlink 가 보존되지 않음"
wt_status="$(git -C "$WT_B" status --porcelain=v1 -uall)"
echo "$wt_status" | grep -q '^ M src/a.txt$' || fail "사례2: worktree 에서 src/a.txt 가 unstaged 수정으로 보이지 않음 ($wt_status)"
echo "$wt_status" | grep -q '^ D src/del.txt$' || fail "사례2: worktree 에서 src/del.txt 가 삭제로 보이지 않음"
echo "$wt_status" | grep -q '^?? new/u.txt$' || fail "사례2: worktree 에서 new/u.txt 가 untracked 로 보이지 않음"
[ "$(git -C "$WT_B" rev-parse HEAD)" = "$head_before" ] || fail "사례2: worktree HEAD 가 원본 HEAD 와 다름 (bootstrap 커밋?)"
snap="$(jq -r .snapshot_tree "$WT_B/.agent-work/feature.json")"
[ "$(wt_tree "$WT_B")" = "$snap" ] || fail "사례2: worktree 를 다시 snapshot 한 tree 가 기록된 snapshot tree 와 다름"
pass "사례2: dirty tracked 수정/삭제·untracked·권한·symlink 가 새 worktree 에 동일 (unstaged 로 표시)"

[ ! -e "$WT_B/ignored.log" ] || fail "사례3: gitignore 된 파일이 복사됨"
[ ! -e "$WT_B/.agent-work/junk.txt" ] || fail "사례3: 원본 .agent-work 내용이 복사됨"
git ls-tree -r --name-only "$snap" | grep -q '^\.agent-work/' && fail "사례3: snapshot tree 에 .agent-work 가 들어 있음"
git ls-tree -r --name-only "$snap" | grep -q '^ignored.log$' && fail "사례3: snapshot tree 에 ignored 파일이 들어 있음"
grep -q '원본에는 있지만 피처 worktree 에는 없는 gitignore 대상' "$TMP/run-b.log" && grep -qx '  ignored.log' "$TMP/run-b.log" \
  || { cat "$TMP/run-b.log"; fail "사례3: 빠진 gitignore 대상(ignored.log)을 유료 호출 전에 알리지 않음(R30)"; }
grep -q '^  \.agent-work\|^  \.claude\|^  \.codex' "$TMP/run-b.log" && fail "사례3: 하네스 영역을 빠진 입력으로 보고함"
pass "사례3: .agent-work 와 gitignore 파일은 snapshot 제외, 빠진 gitignore 대상은 복사 없이 경고(R30)"

[ "$(git rev-parse HEAD)" = "$head_before" ] || fail "사례4: 원본 HEAD 가 바뀜"
[ "$(git symbolic-ref HEAD)" = "$ref_before" ] || fail "사례4: 원본 브랜치가 바뀜"
[ "$(index_hash)" = "$index_before" ] || fail "사례4: 원본 index 가 바뀜"
[ "$(git status --porcelain=v1 -uall)" = "$status_before" ] || fail "사례4: 원본 status 가 바뀜"
[ "$(src_fp)" = "$fp_before" ] || fail "사례4: 원본 working tree 지문이 바뀜"
[ "$(git stash list | wc -l | tr -d ' ')" = "$stash_before" ] || fail "사례4: stash 가 생김"
[ "$(git rev-list --all --count)" = "$count_before" ] || fail "사례4: bootstrap 커밋이 생김"
[ -f .agent-work/junk.txt ] && [ ! -f .agent-work/run-state.json ] || fail "사례4: 원본 .agent-work 가 변경됨"
pass "사례4: bootstrap 전후 원본 HEAD/branch/index/working tree/stash 불변"

# ===== 사례 5: 피처 A 의 수정이 B 와 원본에 보이지 않음 =====
echo "changed by feature A" > "$WT_A/src/a.txt"
echo "new in A" > "$WT_A/src/only-a.txt"
[ "$(cat "$WT_B/src/a.txt")" = "a modified" ] && [ ! -e "$WT_B/src/only-a.txt" ] || fail "사례5: A 의 변경이 B 에 보임"
[ "$(cat src/a.txt)" = "a modified" ] && [ ! -e src/only-a.txt ] || fail "사례5: A 의 변경이 원본에 보임"
[ "$(git status --porcelain=v1 -uall)" = "$status_before" ] || fail "사례5: 원본 status 가 바뀜"
echo "changed by feature B" > "$WT_B/src/b.txt"
[ "$(cat "$WT_A/src/b.txt")" = "b base" ] || fail "사례5: B 의 변경이 A 에 보임 (A 는 clean HEAD 기준)"
pass "사례5: 피처 worktree 간·원본 간 격리"

# ===== 사례 6: snapshot 도중 원본이 바뀌면 bootstrap 실패 =====
rc="$( (cd "$SRC" && FEATURE_BOOTSTRAP_DEBUG_HOOK='echo "concurrent writer" >> src/a.txt' bash "$RUN" --feature c) > "$TMP/run-c.log" 2>&1; echo $?)"
[ "$rc" = 1 ] || { cat "$TMP/run-c.log"; fail "사례6: exit 1 기대, 실제 $rc"; }
grep -q 'snapshot 도중 원본 working tree 가 바뀜' "$TMP/run-c.log" || fail "사례6: 지문 불일치 사유가 보고되지 않음"
[ ! -e "$WORK/proj-feature-c" ] || fail "사례6: 실패했는데 worktree 가 만들어짐"
git rev-parse --verify -q refs/heads/feature/c >/dev/null && fail "사례6: 실패했는데 브랜치가 만들어짐"
[ "$(tail -1 src/a.txt)" = "concurrent writer" ] || fail "사례6: 테스트 전제 — hook 이 원본을 바꾸지 못함"
pass "사례6: snapshot 도중 원본 변경 → bootstrap 실패, worktree·브랜치 없음"

# ===== 사례 7: 같은 피처 재실행 → 기존 worktree 와 .agent-work 재사용 =====
echo "keep me" > "$WT_A/.agent-work/marker.txt"
feature_json_before="$(cat "$WT_A/.agent-work/feature.json")"
rc="$(run_feature a)"
[ "$rc" = 3 ] || { cat "$TMP/run-a.log"; fail "사례7: 재실행 exit 3 기대, 실제 $rc"; }
grep -q '피처 worktree 재사용' "$TMP/run-a.log" || fail "사례7: 재사용 로그 없음"
[ "$(git -C "$SRC" worktree list | grep -c 'proj-feature-a')" = 1 ] || fail "사례7: worktree 가 중복 생성됨"
[ "$(cat "$WT_A/.agent-work/marker.txt")" = "keep me" ] || fail "사례7: 기존 .agent-work 가 유지되지 않음"
[ "$(cat "$WT_A/.agent-work/feature.json")" = "$feature_json_before" ] || fail "사례7: feature.json 이 재실행에서 바뀜"
[ "$(jq '.history|length' "$WT_A/.agent-work/run-state.json")" -ge 2 ] || fail "사례7: run-state 가 이어지지 않음"
[ "$(cat "$WT_A/src/a.txt")" = "changed by feature A" ] || fail "사례7: 재실행이 worktree 의 작업 내용을 바꿈"
# --new 로 재시작해도 feature.json 은 보존, 나머지는 archive 로
rc="$(run_feature a --new --archive-as first)"
[ "$rc" = 3 ] || fail "사례7: --new 재실행 exit 3 기대, 실제 $rc"
[ -f "$WT_A/.agent-work/feature.json" ] && [ -f "$WT_A/.agent-work/archive/first/marker.txt" ] || fail "사례7: --new 가 feature.json 을 보존하고 나머지를 archive 하지 않음"
pass "사례7: 동일 피처 재실행은 기존 worktree·.agent-work 재사용, 중복 생성 없음"

# ===== 사례 8: 기존 수동 --worktree/--branch 방식 =====
rc="$( (cd "$SRC" && bash "$RUN" --worktree "$WORK/manual-x" --branch feature/x) > "$TMP/run-x.log" 2>&1; echo $?)"
[ "$rc" = 3 ] || { cat "$TMP/run-x.log"; fail "사례8: exit 3 기대, 실제 $rc"; }
[ "$(git -C "$WORK/manual-x" symbolic-ref --short HEAD)" = "feature/x" ] || fail "사례8: 수동 worktree 브랜치 불일치"
[ -f "$WORK/manual-x/.agent-work/run-state.json" ] || fail "사례8: 수동 worktree 안에 산출물이 없음"
[ ! -f "$WORK/manual-x/.agent-work/feature.json" ] || fail "사례8: 수동 모드가 feature.json 을 만듦(부트스트랩 경로를 타면 안 됨)"
# --feature 와 --worktree/--branch 를 함께 주면 그 이름을 쓴다
rc="$( (cd "$SRC" && bash "$RUN" --feature y --worktree "$WORK/custom-y" --branch topic/y) > "$TMP/run-y.log" 2>&1; echo $?)"
[ "$rc" = 3 ] && [ "$(git -C "$WORK/custom-y" symbolic-ref --short HEAD)" = "topic/y" ] && [ -f "$WORK/custom-y/.agent-work/feature.json" ] \
  || { cat "$TMP/run-y.log"; fail "사례8: --feature + --worktree/--branch 조합 실패 (exit $rc)"; }
pass "사례8: 수동 --worktree/--branch 호환, --feature 와 조합 가능"

# ===== 사례 9: 러너 실행 중이면 거부 =====
mkdir -p .agent-work/.runner.lock && printf '%s\n' "$$" > .agent-work/.runner.lock/pid     # 이 테스트 프로세스가 '실행 중인 러너' 역할
rc="$(run_feature d)"
[ "$rc" = 1 ] || { cat "$TMP/run-d.log"; fail "사례9: exit 1 기대, 실제 $rc"; }
grep -q '러너가 실행 중' "$TMP/run-d.log" || fail "사례9: 러너 실행 중 사유가 보고되지 않음"
[ ! -e "$WORK/proj-feature-d" ] || fail "사례9: 거부됐는데 worktree 가 만들어짐"
rm -rf .agent-work/.runner.lock
# 같은 피처 worktree 에 살아 있는 락 → 부트스트랩 단계에서 거부
mkdir -p "$WT_A/.agent-work/.runner.lock" && printf '%s\n' "$$" > "$WT_A/.agent-work/.runner.lock/pid"
rc="$(run_feature a)"
[ "$rc" = 1 ] && grep -q '러너가 이미 실행 중' "$TMP/run-a.log" || fail "사례9: 같은 피처 worktree 의 러너 실행 중 재실행이 거부되지 않음 (exit $rc)"
# 부트스트랩 검사 뒤에 락이 생기는 race(확인 → 기록 사이) → 러너 진입의 원자적 claim 이 막는다: 부트스트랩을 건너뛰는 수동 --worktree 경로로 재현
rc="$( (cd "$SRC" && bash "$RUN" --worktree "$WT_A" --branch feature/a) > "$TMP/run-a-lock.log" 2>&1; echo $?)"
[ "$rc" = 1 ] && grep -q '러너가 이미 실행 중' "$TMP/run-a-lock.log" || fail "사례9: 러너 진입 시 살아 있는 락이 원자적으로 거부되지 않음 (exit $rc)"
# pid 가 아직 없는 락 = 다른 러너가 mkdir 직후 pid 를 쓰는 중 → stale 로 보고 훔치지 않는다
rm -f "$WT_A/.agent-work/.runner.lock/pid"
rc="$( (cd "$SRC" && bash "$RUN" --worktree "$WT_A" --branch feature/a) > "$TMP/run-a-init.log" 2>&1; echo $?)"
[ "$rc" = 1 ] && grep -q '실행 중이거나 시작 중' "$TMP/run-a-init.log" || fail "사례9: pid 없는(초기화 중) 락을 탈취함 (exit $rc)"
[ -d "$WT_A/.agent-work/.runner.lock" ] && [ ! -f "$WT_A/.agent-work/.runner.lock/pid" ] || fail "사례9: pid 없는 락이 옮겨지거나 덮어써짐"
# 죽은 pid 의 stale 락은 회수하고 진입
printf '%s\n' 99999999 > "$WT_A/.agent-work/.runner.lock/pid"
rc="$(run_feature a)"
[ "$rc" = 3 ] || { cat "$TMP/run-a.log"; fail "사례9: stale 락(죽은 pid)이 회수되지 않음 (exit $rc)"; }
[ ! -e "$WT_A/.agent-work/.runner.lock" ] && [ ! -e "$WT_B/.agent-work/.runner.lock" ] || fail "사례9: 정상 종료한 러너의 .runner.lock 이 남아 있음"
pass "사례9: 원본 러너 실행 중 → bootstrap 거부, 같은 트리 러너 락은 진입 시 원자 claim 으로 거부, stale 락 회수, 종료 시 정리"

# ===== 사례 9b: 프로젝트 종속 경로(규칙·conventions)는 원본이 아니라 worktree 에서 읽는다 =====
echo "CONV-ORIGINAL" > conventions.md
rc="$(run_feature h)"
[ "$rc" = 3 ] || { cat "$TMP/run-h.log"; fail "사례9b: exit 3 기대, 실제 $rc"; }
WT_H="$WORK/proj-feature-h"
grep -q "프로젝트 경로 재바인딩: $WT_H" "$TMP/run-h.log" || fail "사례9b: 러너가 PROJECT_ROOT 를 worktree 로 재바인딩하지 않음"
echo "CONV-CHANGED" > conventions.md     # 부트스트랩 뒤 원본 변경 — worktree 실행에 새어 들면 안 된다
conv="$(cd "$WT_H" && FEATURE_PROJECT_ROOT="$WT_H" bash -c 'source "$1"; load_project_conventions; echo "$CORE_RULES_FILE"' _ "$LOADER")"
echo "$conv" | grep -q CONV-ORIGINAL || fail "사례9b: config.sh 가 FEATURE_PROJECT_ROOT 의 conventions.md 를 읽지 않음"
echo "$conv" | grep -q CONV-CHANGED && fail "사례9b: 원본의 이후 변경이 worktree 실행에 보임"
echo "$conv" | grep -q "^$WT_H/.claude/hooks/core_rules.md$" || fail "사례9b: CORE_RULES_FILE 이 worktree 를 가리키지 않음"
pass "사례9b: 규칙·conventions 경로가 worktree 로 재바인딩되고 하위 루프에도 상속 가능"

# ===== 사례 9d: --contract-impact 는 기존 worktree 를 찾아 검증만 한다 — 부트스트랩·안전 게이트 복사·산출물 생성 없음 =====
wt_sum() { (cd "$1" && find . -path ./.git -prune -o -type f ! -name live.log ! -path './.agent-work/.unit-contract/*' -print | sort | xargs shasum | shasum | cut -d' ' -f1); }
mkdir -p "$TMP/gates-aside" && mv "$WT_A/.codex" "$TMP/gates-aside/codex" && mv "$WT_A/.claude/hooks" "$TMP/gates-aside/hooks"   # 게이트 설정이 빠진 기존 worktree
sum_a="$(wt_sum "$WT_A")"; src_fp_before="$(src_fp)"
rc="$(run_feature a --contract-impact)"
[ "$rc" = 0 ] || { cat "$TMP/run-a.log"; fail "사례9d: 미리 보기 exit 0 기대, 실제 $rc"; }
[ ! -e "$WT_A/.codex" ] && [ ! -e "$WT_A/.claude/hooks" ] || fail "사례9d: 미리 보기가 누락된 안전 게이트 설정을 worktree 에 복사함"
[ "$(wt_sum "$WT_A")" = "$sum_a" ] && [ "$(src_fp)" = "$src_fp_before" ] && [ ! -e "$WT_A/.agent-work/.runner.lock" ] || fail "사례9d: 미리 보기가 worktree·원본의 파일을 바꿨거나 락을 남김"
grep -q '안전 게이트 설정이 없다: .codex .claude/hooks' "$TMP/run-a.log" || { cat "$TMP/run-a.log"; fail "사례9d: 누락된 게이트 설정이 보고되지 않음"; }
! grep -q '안전 게이트 설정 복사\|피처 worktree 재사용\|피처 worktree 생성' "$TMP/run-a.log" || fail "사례9d: 미리 보기가 부트스트랩 경로를 탐"
# 수동 --worktree 경로도 복사하지 않는다
rc="$( (cd "$SRC" && bash "$RUN" --worktree "$WT_A" --branch feature/a --contract-impact) > "$TMP/run-a-manual.log" 2>&1; echo $?)"
[ "$rc" = 0 ] && [ ! -e "$WT_A/.codex" ] && [ ! -e "$WT_A/.claude/hooks" ] && [ "$(wt_sum "$WT_A")" = "$sum_a" ] || { cat "$TMP/run-a-manual.log"; fail "사례9d: 수동 --worktree 미리 보기가 게이트를 복사했거나 파일을 바꿈 (exit $rc)"; }
# 없는 피처·브랜치가 다른 worktree 는 만들거나 고치지 않고 거부한다
rc="$(run_feature zz --contract-impact)"
[ "$rc" = 1 ] && [ ! -e "$WORK/proj-feature-zz" ] && ! git -C "$SRC" rev-parse --verify -q refs/heads/feature/zz >/dev/null || fail "사례9d: 없는 피처의 미리 보기가 worktree·브랜치를 만들었거나 거부하지 않음 (exit $rc)"
rc="$(run_feature zz --worktree "$WT_A" --contract-impact)"
[ "$rc" = 1 ] && grep -q '피처 브랜치(feature/zz)와 다름' "$TMP/run-zz.log" && [ "$(wt_sum "$WT_A")" = "$sum_a" ] || fail "사례9d: 다른 피처의 worktree 를 미리 보기가 거부하지 않음 (exit $rc)"
# 산출물 디렉터리가 없는 worktree 에도 아무것도 만들지 않는다
mv "$WT_A/.agent-work" "$TMP/gates-aside/agent-work"
rc="$(run_feature a --contract-impact)"
[ "$rc" = 0 ] && [ ! -e "$WT_A/.agent-work" ] && grep -q '진행 중인 피처 산출물이 없다' "$TMP/run-a.log" || { cat "$TMP/run-a.log"; fail "사례9d: 산출물 없는 worktree 에 미리 보기가 .agent-work 를 만듦 (exit $rc)"; }
mv "$TMP/gates-aside/agent-work" "$WT_A/.agent-work"
# 일반 재실행은 종전대로 누락된 게이트를 복사한다
rc="$(run_feature a)"
[ "$rc" = 3 ] && [ -f "$WT_A/.codex/hooks/worker_guard.sh" ] && [ -f "$WT_A/.claude/hooks/core_rules.md" ] || { cat "$TMP/run-a.log"; fail "사례9d: 일반 재실행이 누락된 게이트를 복사하지 않음 (exit $rc)"; }
pass "사례9d: --contract-impact 는 기존 worktree 조회·검증만 — 게이트 복사·부트스트랩·산출물 생성 없음(누락은 보고), 일반 재실행은 종전대로 복사"

# ===== 사례 9c: 안전 게이트 복사 실패는 fail-closed =====
chmod 000 .codex
rc="$(run_feature g)"
chmod 755 .codex
[ "$rc" = 1 ] || { cat "$TMP/run-g.log"; fail "사례9c: 게이트 복사 실패인데 exit 1 이 아님 ($rc)"; }
grep -q '안전 게이트 설정 복사 실패' "$TMP/run-g.log" || fail "사례9c: 복사 실패 사유가 보고되지 않음"
[ ! -e "$WORK/proj-feature-g" ] || fail "사례9c: 실패했는데 worktree 가 남음"
git rev-parse --verify -q refs/heads/feature/g >/dev/null && fail "사례9c: 실패했는데 브랜치가 남음"
pass "사례9c: 안전 게이트 복사 실패 → 부트스트랩 실패, worktree·브랜치 없음"
# 기존 브랜치 + worktree 디렉터리 없음(new-from-branch) → 게이트 복사 실패 시 worktree 만 제거, 기존 브랜치는 보존
git worktree remove --force "$WT_A" || fail "사례9c: 테스트 전제 — worktree A 제거 실패"
[ ! -e "$WT_A" ] && git rev-parse --verify -q refs/heads/feature/a >/dev/null || fail "사례9c: 테스트 전제 — 브랜치 feature/a 가 없거나 디렉터리가 남음"
branch_a_head="$(git rev-parse refs/heads/feature/a)"
chmod 000 .codex
rc="$(run_feature a)"
chmod 755 .codex
[ "$rc" = 1 ] || { cat "$TMP/run-a.log"; fail "사례9c(new-from-branch): exit 1 기대, 실제 $rc"; }
[ ! -e "$WT_A" ] || fail "사례9c(new-from-branch): 실패했는데 worktree 가 남음"
git worktree list | grep -q 'proj-feature-a' && fail "사례9c(new-from-branch): worktree 등록이 남음"
[ "$(git rev-parse refs/heads/feature/a 2>/dev/null)" = "$branch_a_head" ] || fail "사례9c(new-from-branch): 기존 브랜치 feature/a 가 삭제되거나 바뀜"
rc="$(run_feature a)"
[ "$rc" = 3 ] && [ "$(jq -r .mode "$WT_A/.agent-work/feature.json")" = new-from-branch ] || fail "사례9c(new-from-branch): 복구 후 기존 브랜치로 재생성 실패 (exit $rc)"
pass "사례9c(new-from-branch): 게이트 복사 실패 시 worktree 만 제거, 기존 브랜치 보존, 재실행으로 재생성"

# ===== 사례 10: submodule — dirty 는 거부, clean 은 통과 =====
$GIT init -q "$WORK/subrepo" && (cd "$WORK/subrepo" && echo "sub file" > f.txt && git add f.txt && $GIT commit -qm sub)
git -c protocol.file.allow=always submodule add -q ../subrepo sub >/dev/null 2>&1 && $GIT commit -qm "add submodule" >/dev/null \
  || fail "사례10: 테스트 전제 — submodule 추가 실패"
echo "sub dirty" >> sub/f.txt
rc="$(run_feature e)"
[ "$rc" = 1 ] || { cat "$TMP/run-e.log"; fail "사례10: dirty submodule 인데 exit 1 이 아님 ($rc)"; }
grep -q 'dirty submodule' "$TMP/run-e.log" || fail "사례10: dirty submodule 사유가 보고되지 않음"
[ ! -e "$WORK/proj-feature-e" ] || fail "사례10: 거부됐는데 worktree 가 만들어짐"
echo "sub file" > sub/f.txt   # 원래 내용으로 (테스트가 만든 변경)
rc="$(run_feature e)"
[ "$rc" = 3 ] || { cat "$TMP/run-e.log"; fail "사례10: clean submodule 인데 exit 3 이 아님 ($rc)"; }
[ -d "$WORK/proj-feature-e/sub" ] || fail "사례10: gitlink 경로가 worktree 에 없음"
pass "사례10: dirty submodule 거부, clean submodule 통과"

# ===== 사례 11: 잘못된 식별자 =====
rc="$( (cd "$SRC" && bash "$RUN" --feature '../evil') > "$TMP/run-bad.log" 2>&1; echo $?)"
[ "$rc" = 1 ] && [ ! -e "$WORK/proj-feature-../evil" ] || fail "사례11: 잘못된 식별자가 거부되지 않음"
for bad in 'a..b' 'foo.lock' 'x.'; do   # 자체 정규식은 통과하지만 git ref 규칙에 어긋나는 이름
  rc="$( (cd "$SRC" && bash "$RUN" --feature "$bad") > "$TMP/run-bad.log" 2>&1; echo $?)"
  [ "$rc" = 1 ] && grep -q 'git ref 규칙' "$TMP/run-bad.log" && [ ! -e "$WORK/proj-feature-$bad" ] || fail "사례11: ref 부적합 식별자 '$bad' 가 거부되지 않음 (exit $rc)"
done
pass "사례11: 잘못된 식별자·ref 부적합 이름 거부"

# =============================================================
# finalize — DONE 이후 사용자 승인 뒤 원본 무커밋 3-way 반영 + worktree/브랜치 정리
# =============================================================
mark_done() { # worktree — LLM 없이 DONE 의 파일 수준 의미를 만든다: run-state DONE + 현재 트리에 유효한 approved.fingerprint
  local wt="$1"
  (cd "$wt" && source "$LOADER" && compute_approval_fingerprint > "$WORK_DIR/approved.fingerprint") || fail "mark_done: 승인 지문 계산 실패 ($wt)"
  jq -n '{version:1, stage:"done", status:"DONE", reason:null, detail:"smoke", test_retries:0, stale_count:0, updated_at:"", history:[]}' \
    > "$wt/.agent-work/run-state.json"
}
run_finalize() { # id [extra args...] → exit, 로그 $TMP/fin-<id>.log
  local id="$1"; shift
  (cd "$SRC" && bash "$RUN" --feature "$id" --finalize "$@") > "$TMP/fin-$id.log" 2>&1; echo $?
}
src_tree() { wt_tree "$SRC"; }
cached_hash() { git diff --cached --binary | shasum -a 256 | awk '{print $1}'; }
raw_index() { shasum -a 256 "$(git rev-parse --git-path index)" | awk '{print $1}'; }   # 실제 index 파일 바이트(항목 해시가 못 보는 재기록까지)
latest_record() { local d; d="$(ls -1d "$SRC/.agent-work/archive/worktree/$1"/*/finalize.json 2>/dev/null | sed 's|/finalize\.json$||' | sort | tail -1)"; [ -z "$d" ] || printf '%s/finalize.json\n' "$d"; }
set_line() { # file line-no text
  awk -v n="$2" -v t="$3" 'NR==n{$0=t}1' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
commit_all() { git add -A && $GIT commit -qm "$1" || fail "테스트 전제: 커밋 실패 ($1)"; }

# 전제: 지금까지의 dirty 상태를 전부 커밋해 clean 원본으로 시작. finalize 사례용 파일 추가.
for i in $(seq -w 1 12); do echo "L$i"; done > src/long.txt
echo "c base" > src/c.txt
mkdir -p assets && printf '\x00\x01\x02\x03' > assets/base.bin
printf '#!/bin/sh\necho plain\n' > bin/plain.sh && chmod -x bin/plain.sh
commit_all "finalize base"
[ -z "$(git status --porcelain=v1 -uall)" ] || fail "테스트 전제: 원본이 clean 이 아님"
HEAD_F="$(git rev-parse HEAD)"

# ===== 사례 12: clean 원본 → 반영·정리·archive =====
rc="$(run_feature f1)"; [ "$rc" = 3 ] || { cat "$TMP/run-f1.log"; fail "사례12: bootstrap exit 3 기대, 실제 $rc"; }
WT_F1="$WORK/proj-feature-f1"
[ "$(jq -r .version "$WT_F1/.agent-work/feature.json")" = 2 ] || fail "사례12: feature.json version 2 가 아님"
[ "$(jq -r .bootstrap_tree "$WT_F1/.agent-work/feature.json")" = "$(jq -r .snapshot_tree "$WT_F1/.agent-work/feature.json")" ] || fail "사례12: bootstrap_tree 가 snapshot_tree 와 다름"
echo "f1 change" > "$WT_F1/src/a.txt"
mark_done "$WT_F1"
count_before="$(git rev-list --all --count)"; index_before="$(index_hash)"; stash_before="$(git stash list | wc -l | tr -d ' ')"
rc="$(run_finalize f1)"
[ "$rc" = 0 ] || { cat "$TMP/fin-f1.log"; fail "사례12: finalize exit 0 기대, 실제 $rc"; }
[ "$(cat src/a.txt)" = "f1 change" ] || fail "사례12: 피처 변경이 원본에 반영되지 않음"
[ "$(git status --porcelain=v1 -uall)" = " M src/a.txt" ] || fail "사례12: 원본 status 가 ' M src/a.txt' 하나가 아님: $(git status --porcelain=v1 -uall)"
[ "$(git rev-parse HEAD)" = "$HEAD_F" ] && [ "$(git symbolic-ref --short HEAD)" = main ] || fail "사례12: 원본 HEAD/브랜치가 바뀜"
[ "$(git rev-list --all --count)" = "$count_before" ] || fail "사례12: finalize 가 커밋을 만듦"
[ "$(index_hash)" = "$index_before" ] || fail "사례12: 원본 index 가 바뀜"
[ "$(git stash list | wc -l | tr -d ' ')" = "$stash_before" ] || fail "사례12: stash 가 생김"
[ ! -e "$WT_F1" ] || fail "사례12: worktree 가 남아 있음"
git worktree list | grep -q 'proj-feature-f1' && fail "사례12: worktree 등록이 남음"
git rev-parse --verify -q refs/heads/feature/f1 >/dev/null && fail "사례12: 피처 브랜치가 남음"
REC="$(latest_record f1)"; [ -n "$REC" ] || fail "사례12: archive 의 finalize.json 없음"
ADIR="$(dirname "$REC")"
[ -f "$ADIR/manifest.json" ] && [ -f "$ADIR/feature.patch" ] && [ -f "$ADIR/agent-work/run-state.json" ] && [ -f "$ADIR/agent-work/feature.json" ] || fail "사례12: archive 구성(manifest/patch/agent-work) 누락: $ADIR"
[ "$(jq -r .status "$REC")" = FINALIZED ] || fail "사례12: finalize.json status 가 FINALIZED 가 아님"
[ "$(jq -r .source_after_tree "$REC")" = "$(src_tree)" ] || fail "사례12: source_after_tree 가 지금 원본 tree 와 다름"
[ "$(jq -r .base_tree "$REC")" = "$(jq -r .bootstrap_tree "$ADIR/agent-work/feature.json")" ] || fail "사례12: base_tree 가 bootstrap_tree 와 다름"
[ "$(jq -r '.cleanup.worktree_removed and .cleanup.branch_deleted' "$REC")" = true ] || fail "사례12: cleanup 기록이 완료가 아님"
grep -q '^+f1 change$' "$ADIR/feature.patch" || fail "사례12: feature.patch 에 피처 delta 가 없음"
pass "사례12: clean 원본 finalize — 반영·커밋 없음·index 불변·worktree/브랜치 제거·archive 생성"

# ===== 사례 13: 재실행 =====
fp_before="$(src_fp)"
rc="$(run_finalize f1)"
[ "$rc" = 0 ] || { cat "$TMP/fin-f1.log"; fail "사례13: 재실행 exit 0 기대, 실제 $rc"; }
grep -q 'already finalized' "$TMP/fin-f1.log" || fail "사례13: already finalized 안내 없음"
grep -q 'finalize 이후 변경 없음' "$TMP/fin-f1.log" || fail "사례13: finalize 결과 일치 확인이 출력되지 않음"
[ ! -e "$WT_F1" ] || fail "사례13: 재실행이 worktree 를 만듦"
git rev-parse --verify -q refs/heads/feature/f1 >/dev/null && fail "사례13: 재실행이 브랜치를 만듦"
[ "$(src_fp)" = "$fp_before" ] && [ "$(cat src/a.txt)" = "f1 change" ] || fail "사례13: 재실행이 원본을 바꿈(delta 중복 적용?)"
[ "$(ls -1d "$SRC/.agent-work/archive/worktree/f1"/* | wc -l | tr -d ' ')" = 1 ] || fail "사례13: 재실행이 archive 를 추가로 만듦"
# 원본을 고친 뒤의 재실행은 결과 불일치를 알린다(커밋 전 확인용) — 여전히 delta 재적용은 없다
echo "edited after finalize" >> src/a.txt
rc="$(run_finalize f1)"; [ "$rc" = 0 ] && grep -q 'FINALIZE_STALE' "$TMP/fin-f1.log" || fail "사례13: finalize 이후 원본 변경이 감지되지 않음 (exit $rc)"
pass "사례13: finalize 재실행 — worktree 재생성·delta 중복 적용 없음, 이후 원본 변경은 FINALIZE_STALE 로 알림"
commit_all "f1"

# ===== 사례 14: bootstrap 당시 원본 dirty X + 피처 Y → X + Y (X 중복 없음), untracked 신규 파일 =====
echo "X untracked" > src/x.txt
echo "b X" > src/b.txt
rc="$(run_feature f2)"; [ "$rc" = 3 ] || fail "사례14: bootstrap exit 3 기대, 실제 $rc"
WT_F2="$WORK/proj-feature-f2"
[ "$(cat "$WT_F2/src/x.txt")" = "X untracked" ] || fail "사례14: 전제 — dirty X 가 worktree 에 없음"
echo "Y" > "$WT_F2/src/y.txt"
mkdir -p "$WT_F2/src/newdir" && echo "nested" > "$WT_F2/src/newdir/n.txt"
mark_done "$WT_F2"
rc="$(run_finalize f2)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f2.log"; fail "사례14: finalize exit 0 기대, 실제 $rc"; }
[ "$(cat src/x.txt)" = "X untracked" ] && [ "$(cat src/b.txt)" = "b X" ] || fail "사례14: 원본의 기존 dirty X 가 훼손됨"
[ "$(cat src/y.txt)" = "Y" ] && [ "$(cat src/newdir/n.txt)" = "nested" ] || fail "사례14: 피처 신규 파일이 원본에 없음"
st="$(git status --porcelain=v1 -uall)"
[ "$(echo "$st" | wc -l | tr -d ' ')" = 4 ] || fail "사례14: 원본 status 가 4줄이 아님(X 중복/누락?): $st"
ADIR="$(dirname "$(latest_record f2)")"
grep -q 'X untracked' "$ADIR/feature.patch" && fail "사례14: 원본의 기존 dirty X 가 피처 delta 로 잡힘"
grep -q '^+Y$' "$ADIR/feature.patch" || fail "사례14: feature.patch 에 Y 가 없음"
[ ! -e "$WT_F2" ] || fail "사례14: worktree 가 남음"
pass "사례14: bootstrap 당시 dirty X 는 중복 적용되지 않고 피처 Y·untracked 신규 파일(중첩 포함)만 더해짐"
commit_all "f2"

# ===== 사례 15: finalize 전 원본의 별도 변경 보존 + index(staged) 불변 =====
rc="$(run_feature f3)"; [ "$rc" = 3 ] || fail "사례15: bootstrap exit 3 기대, 실제 $rc"
WT_F3="$WORK/proj-feature-f3"
echo "f3 a" > "$WT_F3/src/a.txt"
mark_done "$WT_F3"
echo "c source" > src/c.txt                                   # 피처와 다른 파일의 원본 변경
echo "staged content" > src/staged.txt && git add src/staged.txt
echo "b staged" > src/b.txt && git add src/b.txt && echo "b after stage" > src/b.txt   # staged ≠ working tree ≠ HEAD
cached_before="$(cached_hash)"; index_before="$(index_hash)"
rc="$(run_finalize f3)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f3.log"; fail "사례15: finalize exit 0 기대, 실제 $rc"; }
[ "$(cat src/a.txt)" = "f3 a" ] || fail "사례15: 피처 변경 미반영"
[ "$(cat src/c.txt)" = "c source" ] || fail "사례15: 원본의 별도 변경이 사라짐"
[ "$(cat src/b.txt)" = "b after stage" ] && [ -f src/staged.txt ] || fail "사례15: 원본의 staged/unstaged 상태가 훼손됨"
[ "$(cached_hash)" = "$cached_before" ] || fail "사례15: git diff --cached 가 바뀜"
[ "$(index_hash)" = "$index_before" ] || fail "사례15: 원본 index 가 바뀜"
[ "$(git diff --cached --name-only | sort | paste -sd, -)" = "src/b.txt,src/staged.txt" ] || fail "사례15: staged 목록이 바뀜"
pass "사례15: 원본의 별도 변경 보존, staged 상태·index byte 불변"
commit_all "f3"

# ===== 사례 16: 같은 파일의 떨어진 hunk → 3-way 자동 병합 =====
rc="$(run_feature f4)"; [ "$rc" = 3 ] || fail "사례16: bootstrap exit 3 기대, 실제 $rc"
WT_F4="$WORK/proj-feature-f4"
set_line "$WT_F4/src/long.txt" 1 "L01-feature"
mark_done "$WT_F4"
set_line src/long.txt 12 "L12-source"
rc="$(run_finalize f4)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f4.log"; fail "사례16: finalize exit 0 기대, 실제 $rc"; }
[ "$(head -1 src/long.txt)" = "L01-feature" ] && [ "$(tail -1 src/long.txt)" = "L12-source" ] && [ "$(wc -l < src/long.txt | tr -d ' ')" = 12 ] \
  || fail "사례16: 3-way 병합 결과가 틀림: $(cat src/long.txt | paste -sd, -)"
pass "사례16: 같은 파일 비충돌 변경 자동 병합"
commit_all "f4"

# ===== 사례 17: 같은 hunk 충돌 → 거부, 전부 보존 =====
rc="$(run_feature f5)"; [ "$rc" = 3 ] || fail "사례17: bootstrap exit 3 기대, 실제 $rc"
WT_F5="$WORK/proj-feature-f5"
set_line "$WT_F5/src/long.txt" 6 "L06-feature"
mark_done "$WT_F5"
set_line src/long.txt 6 "L06-source"
echo "s2" > src/staged2.txt && git add src/staged2.txt
fp_before="$(src_fp)"; index_before="$(index_hash)"; cached_before="$(cached_hash)"
branch_before="$(git rev-parse refs/heads/feature/f5)"; wt_before="$(wt_tree "$WT_F5")"
rc="$(run_finalize f5)"
[ "$rc" = 2 ] || { cat "$TMP/fin-f5.log"; fail "사례17: 충돌 exit 2 기대, 실제 $rc"; }
grep -q 'FINALIZE_CONFLICT' "$TMP/fin-f5.log" && grep -q 'src/long.txt' "$TMP/fin-f5.log" || fail "사례17: FINALIZE_CONFLICT 와 충돌 경로가 보고되지 않음"
[ "$(src_fp)" = "$fp_before" ] || fail "사례17: 충돌인데 원본 working tree 가 바뀜"
[ "$(index_hash)" = "$index_before" ] && [ "$(cached_hash)" = "$cached_before" ] || fail "사례17: 충돌인데 원본 index 가 바뀜"
[ "$(sed -n 6p src/long.txt)" = "L06-source" ] || fail "사례17: 충돌 파일이 부분 변경됨"
[ -d "$WT_F5" ] && [ "$(wt_tree "$WT_F5")" = "$wt_before" ] || fail "사례17: worktree 가 제거되거나 바뀜"
[ "$(git rev-parse refs/heads/feature/f5)" = "$branch_before" ] || fail "사례17: 피처 브랜치가 삭제되거나 바뀜"
REC="$(latest_record f5)"; [ -n "$REC" ] || fail "사례17: 충돌 archive 가 없음"
[ "$(jq -r .status "$REC")" = CONFLICT ] && [ "$(jq -r '.conflict_files[0]' "$REC")" = "src/long.txt" ] || fail "사례17: finalize.json 에 CONFLICT/충돌 목록이 없음"
[ -f "$(dirname "$REC")/feature.patch" ] || fail "사례17: 충돌 archive 에 feature.patch 없음"
pass "사례17: 충돌 → FINALIZE_CONFLICT, 원본 내용·index·worktree·브랜치 불변, archive 에 충돌 목록"
commit_all "f5 source side"

# ===== 사례 18: binary =====
rc="$(run_feature f6)"; [ "$rc" = 3 ] || fail "사례18: bootstrap exit 3 기대, 실제 $rc"
WT_F6="$WORK/proj-feature-f6"
printf '\x00\xff\x10\x00' > "$TMP/exp-base.bin" && cp "$TMP/exp-base.bin" "$WT_F6/assets/base.bin"
printf '\x89PNG\x00\x01' > "$TMP/exp-new.bin" && cp "$TMP/exp-new.bin" "$WT_F6/assets/new.bin"
mark_done "$WT_F6"
rc="$(run_finalize f6)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f6.log"; fail "사례18: finalize exit 0 기대, 실제 $rc"; }
cmp -s assets/base.bin "$TMP/exp-base.bin" && cmp -s assets/new.bin "$TMP/exp-new.bin" || fail "사례18: binary 내용이 원본에 정확히 전달되지 않음"
[ "$(grep -c 'GIT binary patch' "$(dirname "$(latest_record f6)")/feature.patch")" -ge 2 ] || fail "사례18: feature.patch 에 binary patch 가 없음"
pass "사례18: binary 변경·신규 전달, archive patch 에 binary 보존"
commit_all "f6"

# ===== 사례 19: 실행 권한·symlink =====
rc="$(run_feature f7)"; [ "$rc" = 3 ] || fail "사례19: bootstrap exit 3 기대, 실제 $rc"
WT_F7="$WORK/proj-feature-f7"
chmod +x "$WT_F7/bin/plain.sh"; chmod -x "$WT_F7/bin/run.sh"; ln -s ../src/a.txt "$WT_F7/bin/link-a"
mark_done "$WT_F7"
rc="$(run_finalize f7)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f7.log"; fail "사례19: finalize exit 0 기대, 실제 $rc"; }
[ -x bin/plain.sh ] && [ ! -x bin/run.sh ] || fail "사례19: 실행 권한 변경이 전달되지 않음"
[ -L bin/link-a ] && [ "$(readlink bin/link-a)" = "../src/a.txt" ] || fail "사례19: symlink 가 전달되지 않음"
pass "사례19: 실행 권한 부여/제거·symlink 보존"
commit_all "f7"

# ===== 사례 20: archive 실패 → 아무것도 바꾸지 않음 =====
rc="$(run_feature f8)"; [ "$rc" = 3 ] || fail "사례20: bootstrap exit 3 기대, 실제 $rc"
WT_F8="$WORK/proj-feature-f8"
echo "f8" > "$WT_F8/src/a.txt"
mark_done "$WT_F8"
mkdir -p .agent-work/archive && chmod 000 .agent-work/archive
fp_before="$(src_fp)"
rc="$(run_finalize f8)"
chmod 755 .agent-work/archive
[ "$rc" = 1 ] || { cat "$TMP/fin-f8.log"; fail "사례20: archive 실패 exit 1 기대, 실제 $rc"; }
grep -q 'archive' "$TMP/fin-f8.log" || fail "사례20: archive 실패 사유 없음"
[ "$(src_fp)" = "$fp_before" ] && [ "$(cat src/a.txt)" != "f8" ] || fail "사례20: archive 실패인데 원본이 바뀜"
[ -d "$WT_F8" ] && git rev-parse --verify -q refs/heads/feature/f8 >/dev/null || fail "사례20: archive 실패인데 worktree/브랜치가 제거됨"
rc="$(run_finalize f8)"; [ "$rc" = 0 ] && [ "$(cat src/a.txt)" = "f8" ] || { cat "$TMP/fin-f8.log"; fail "사례20: 복구 후 재실행 실패 (exit $rc)"; }
pass "사례20: archive 실패 → 원본·worktree·브랜치 불변, 복구 후 재실행 성공"
commit_all "f8"

# ===== 사례 21: 반영 성공 뒤 브랜치 삭제 실패 → 반영 유지, cleanup incomplete, 재실행은 정리만 =====
rc="$(run_feature f9)"; [ "$rc" = 3 ] || fail "사례21: bootstrap exit 3 기대, 실제 $rc"
WT_F9="$WORK/proj-feature-f9"
echo "f9" > "$WT_F9/src/a.txt"
mark_done "$WT_F9"
mkdir -p .git/refs/heads/feature && : > .git/refs/heads/feature/f9.lock     # ref lock → git branch -D 실패
rc="$(run_finalize f9)"
[ "$rc" = 2 ] || { rm -f .git/refs/heads/feature/f9.lock; cat "$TMP/fin-f9.log"; fail "사례21: cleanup 실패 exit 2 기대, 실제 $rc"; }
grep -q 'APPLIED_CLEANUP_INCOMPLETE' "$TMP/fin-f9.log" || fail "사례21: cleanup incomplete 가 보고되지 않음"
[ "$(cat src/a.txt)" = "f9" ] || fail "사례21: cleanup 실패로 반영이 되돌려짐"
git rev-parse --verify -q refs/heads/feature/f9 >/dev/null || fail "사례21: 브랜치 삭제가 실패해야 하는데 사라짐"
REC="$(latest_record f9)"
[ "$(jq -r .status "$REC")" = APPLIED_CLEANUP_INCOMPLETE ] && [ "$(jq -r '.cleanup.branch_deleted' "$REC")" = false ] && [ "$(jq -r '.cleanup.error' "$REC")" != null ] \
  || fail "사례21: finalize.json 에 cleanup incomplete 가 기록되지 않음"
rm -f .git/refs/heads/feature/f9.lock
fp_before="$(src_fp)"
rc="$(run_finalize f9)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f9.log"; fail "사례21: 정리 재시도 exit 0 기대, 실제 $rc"; }
grep -q '정리만 재시도' "$TMP/fin-f9.log" || fail "사례21: 재실행이 정리만 재시도하지 않음"
[ "$(src_fp)" = "$fp_before" ] || fail "사례21: 정리 재시도가 원본을 바꿈(delta 중복 적용?)"
git rev-parse --verify -q refs/heads/feature/f9 >/dev/null && fail "사례21: 재시도 후에도 브랜치가 남음"
[ ! -e "$WT_F9" ] || fail "사례21: worktree 가 남음"
[ "$(jq -r .status "$REC")" = FINALIZED ] || fail "사례21: 같은 기록이 FINALIZED 로 갱신되지 않음"
pass "사례21: 브랜치 삭제 실패 → 반영 유지·APPLIED_CLEANUP_INCOMPLETE, 재실행은 정리만 완료"
commit_all "f9"

# ===== 사례 22: 기준선을 모르는 이전 metadata → 거부 =====
rc="$(run_feature f10)"; [ "$rc" = 3 ] || fail "사례22: bootstrap exit 3 기대, 실제 $rc"
WT_F10="$WORK/proj-feature-f10"
echo "f10" > "$WT_F10/src/a.txt"
mark_done "$WT_F10"
META="$WT_F10/.agent-work/feature.json"; cp "$META" "$TMP/f10-meta.json"
jq 'del(.bootstrap_tree) | .version=1 | .mode="new-from-branch" | .snapshot_tree=null' "$TMP/f10-meta.json" > "$META"
fp_before="$(src_fp)"
rc="$(run_finalize f10)"; [ "$rc" = 1 ] || { cat "$TMP/fin-f10.log"; fail "사례22: exit 1 기대, 실제 $rc"; }
grep -q 'bootstrap_tree' "$TMP/fin-f10.log" || fail "사례22: 기준선 부재 사유가 보고되지 않음"
[ "$(src_fp)" = "$fp_before" ] && [ -d "$WT_F10" ] && git rev-parse --verify -q refs/heads/feature/f10 >/dev/null || fail "사례22: 거부됐는데 원본/worktree/브랜치가 바뀜"
# version 1 이라도 mode new 의 snapshot_tree 는 materialize 가 검증한 값이라 기준선으로 인정
jq 'del(.bootstrap_tree) | .version=1' "$TMP/f10-meta.json" > "$META"
rc="$(run_finalize f10)"; [ "$rc" = 0 ] && [ "$(cat src/a.txt)" = "f10" ] || { cat "$TMP/fin-f10.log"; fail "사례22: version 1 (mode new, snapshot_tree) finalize 실패 (exit $rc)"; }
pass "사례22: 기준선 없는 이전 metadata 는 거부, version 1 의 검증된 snapshot_tree 는 인정"
commit_all "f10"

# ===== 사례 23: 거부 조건들 — 아무것도 바꾸지 않음 =====
rc="$(run_feature f11)"; [ "$rc" = 3 ] || fail "사례23: bootstrap exit 3 기대, 실제 $rc"
WT_F11="$WORK/proj-feature-f11"
echo "f11" > "$WT_F11/src/a.txt"
mark_done "$WT_F11"
fp_before="$(src_fp)"
reject() { # label log-pattern
  [ "$rc" = 1 ] || { cat "$TMP/fin-f11.log" "$TMP/fin-f12.log" 2>/dev/null; fail "사례23($1): exit 1 기대, 실제 $rc"; }
  grep -q -e "$2" "$TMP/fin-f11.log" "$TMP/fin-f12.log" 2>/dev/null || fail "사례23($1): 사유 '$2' 가 보고되지 않음"
  [ "$(src_fp)" = "$fp_before" ] || fail "사례23($1): 거부됐는데 원본이 바뀜"
  [ -d "$WT_F11" ] && git rev-parse --verify -q refs/heads/feature/f11 >/dev/null || fail "사례23($1): 거부됐는데 worktree/브랜치가 사라짐"
}
mkdir -p "$WT_F11/.agent-work/.runner.lock" && printf '%s\n' "$$" > "$WT_F11/.agent-work/.runner.lock/pid"
rc="$(run_finalize f11)"; reject "worktree 러너" '피처 worktree 에서 러너가 실행 중'
rm -rf "$WT_F11/.agent-work/.runner.lock"
mkdir -p .agent-work/.runner.lock && printf '%s\n' "$$" > .agent-work/.runner.lock/pid
rc="$(run_finalize f11)"; reject "원본 러너" '원본 working tree 에서 러너가 실행 중'
rm -rf .agent-work/.runner.lock
rc="$( (cd "$WT_F11" && bash "$RUN" --feature f11 --finalize) > "$TMP/fin-f11.log" 2>&1; echo $?)"; reject "worktree 안에서 실행" '원본 working tree'
rc="$( (cd "$SRC" && bash "$RUN" --finalize) > "$TMP/fin-f11.log" 2>&1; echo $?)"; reject "--feature 없음" '--feature <id> 와 함께'
rc="$( (cd "$SRC" && bash "$RUN" --feature f11 --finalize --new) > "$TMP/fin-f11.log" 2>&1; echo $?)"; reject "--new 조합" '함께 쓸 수 없다'
rc="$(run_feature f12)"; [ "$rc" = 3 ] || fail "사례23: f12 bootstrap 실패"
WT_F12="$WORK/proj-feature-f12"; echo "f12" > "$WT_F12/src/a.txt"
rc="$(run_finalize f12)"; reject "DONE 아님" 'DONE 이 아님'
mark_done "$WT_F12"; echo "after approval" > "$WT_F12/src/b.txt"
f12_state="$(cd "$WT_F12/.agent-work" && shasum approved.fingerprint run-state.json)"; raw_idx_before="$(raw_index)"
rc="$(run_finalize f12)"; reject "승인 지문 stale" '승인 지문이 유효하지 않음'
# R33: DONE 뒤 수정은 승인으로 바뀌지 않는다 — 수정·승인 지문·run-state 그대로, 재승인 산출물 없음, 실제 index 파일 바이트 그대로
[ "$(cat "$WT_F12/src/b.txt")" = "after approval" ] && [ "$(cd "$WT_F12/.agent-work" && shasum approved.fingerprint run-state.json)" = "$f12_state" ] \
  && [ ! -e "$WT_F12/.agent-work/reapprovals.jsonl" ] && ! ls "$WT_F12"/.agent-work/reviews/reapprove-*.patch >/dev/null 2>&1 && [ "$(raw_index)" = "$raw_idx_before" ] \
  || fail "사례23(승인 지문 stale): 거부가 DONE 뒤 수정·승인 기록·실제 index 를 바꿨거나 재승인을 시작함"
[ ! -e "$WORK/proj-feature-nope" ] || fail "사례23: 전제"
rc="$(run_finalize nope)"; [ "$rc" = 1 ] && grep -q 'finalize 할 것이 없다' "$TMP/fin-nope.log" && [ ! -e "$WORK/proj-feature-nope" ] \
  || fail "사례23(worktree·기록 없음): 거부되지 않거나 worktree 를 만듦 (exit $rc)"
# 검증과 반영 사이 원본 변경 → 반영하지 않음, 원본의 그 변경도 건드리지 않음
rc="$( (cd "$SRC" && FEATURE_FINALIZE_DEBUG_HOOK='echo "concurrent" >> src/c.txt' bash "$RUN" --feature f11 --finalize) > "$TMP/fin-f11.log" 2>&1; echo $?)"
[ "$rc" = 1 ] && grep -q '검증 이후 원본 working tree 가 바뀜' "$TMP/fin-f11.log" || { cat "$TMP/fin-f11.log"; fail "사례23(검증 뒤 원본 변경): exit 1 과 사유 기대, 실제 $rc"; }
[ "$(tail -1 src/c.txt)" = "concurrent" ] && [ "$(cat src/a.txt)" != "f11" ] || fail "사례23(검증 뒤 원본 변경): 반영됐거나 원본 변경이 지워짐"
[ -d "$WT_F11" ] && [ "$(jq -r .status "$(latest_record f11)")" = FAILED ] || fail "사례23(검증 뒤 원본 변경): worktree 유지·FAILED 기록 기대"
# 원인 해소 뒤 정상 finalize
rc="$(run_finalize f11)"; [ "$rc" = 0 ] && [ "$(cat src/a.txt)" = "f11" ] && [ ! -e "$WT_F11" ] || { cat "$TMP/fin-f11.log"; fail "사례23: 정상 finalize 실패 (exit $rc)"; }
pass "사례23: 러너 실행 중·DONE 아님·승인 stale·잘못된 cwd/인자·기록 없음·검증 뒤 원본 변경 → 거부, 아무것도 바꾸지 않음"

# ===== 사례 24(goal 71 R33): 같은 기준의 세 피처를 커밋 없이 차례로 finalize — 겹치지 않으면 둘 다 반영, 겹치는 세 번째는 FINALIZE_CONFLICT 로 아무것도 바꾸지 않음 =====
commit_all "f11"
for f in f13 f14 f15; do rc="$(run_feature $f)"; [ "$rc" = 3 ] || fail "사례24: $f bootstrap exit 3 기대, 실제 $rc"; done
WT_F13="$WORK/proj-feature-f13"; WT_F14="$WORK/proj-feature-f14"; WT_F15="$WORK/proj-feature-f15"
set_line "$WT_F13/src/long.txt" 1 "L01 by f13"; mark_done "$WT_F13"
set_line "$WT_F14/src/long.txt" 12 "L12 by f14"; mark_done "$WT_F14"
set_line "$WT_F15/src/long.txt" 1 "L01 by f15"; mark_done "$WT_F15"
head_before="$(git rev-parse HEAD)"; stash_before="$(git stash list | wc -l | tr -d ' ')"
rc="$(run_finalize f13)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f13.log"; fail "사례24: f13 finalize 실패 (exit $rc)"; }
rc="$(run_finalize f14)"; [ "$rc" = 0 ] || { cat "$TMP/fin-f14.log"; fail "사례24: 커밋 안 된 f13 반영 위의 f14 finalize 실패 (exit $rc)"; }
[ "$(sed -n 1p src/long.txt)" = "L01 by f13" ] && [ "$(sed -n 12p src/long.txt)" = "L12 by f14" ] || fail "사례24: 겹치지 않는 두 피처가 모두 반영되지 않음"
fp24="$(src_fp)"; idx24="$(index_hash)"; f15_tree="$(wt_tree "$WT_F15")"; raw24="$(raw_index)"
rc="$(run_finalize f15)"; raw24_after="$(raw_index)"
[ "$rc" = 2 ] && grep -q 'FINALIZE_CONFLICT' "$TMP/fin-f15.log" || { cat "$TMP/fin-f15.log"; fail "사례24: 앞 피처와 겹치는 f15 가 충돌로 멈추지 않음 (exit $rc)"; }
[ "$raw24_after" = "$raw24" ] && [ "$(src_fp)" = "$fp24" ] && [ "$(index_hash)" = "$idx24" ] && [ "$(sed -n 1p src/long.txt)" = "L01 by f13" ] \
  || fail "사례24: 충돌 finalize 가 원본(앞 피처 반영분)·실제 index 를 바꿈"
[ -d "$WT_F15" ] && [ "$(wt_tree "$WT_F15")" = "$f15_tree" ] && git rev-parse --verify -q refs/heads/feature/f15 >/dev/null \
  && [ "$(jq -r .status "$(latest_record f15)")" = CONFLICT ] || fail "사례24: 충돌 뒤 f15 worktree·브랜치·기록이 보존되지 않음"
[ "$(git rev-parse HEAD)" = "$head_before" ] && [ "$(git stash list | wc -l | tr -d ' ')" = "$stash_before" ] || fail "사례24: finalize 가 커밋·stash 를 만듦"
pass "사례24: 같은 기준 세 피처 — 커밋 없이 f13·f14 차례 반영, 겹치는 f15 는 CONFLICT(원본·실제 index 바이트·HEAD·stash·f15 보존, 자동 커밋 없음)"

# ===== 사례 25(goal 71 R44): APPLYING 기록 뒤 원본 쓰기 전 중단 → 재실행은 원본을 대조해 미반영으로 판정하고 새로 진행 =====
commit_all "f13 f14"
run_finalize_killed() { # id stage hook → exit, 로그 $TMP/fin-<id>.log
  (cd "$SRC" && FEATURE_FINALIZE_DEBUG_AT="$2" FEATURE_FINALIZE_DEBUG_HOOK="$3" bash "$RUN" --feature "$1" --finalize) > "$TMP/fin-$1.log" 2>&1; echo $?
}
record_count() { ls -1d "$SRC/.agent-work/archive/worktree/$1"/*/finalize.json 2>/dev/null | wc -l | tr -d ' '; }
rc="$(run_feature f16)"; [ "$rc" = 3 ] || fail "사례25: bootstrap exit 3 기대, 실제 $rc"
WT_F16="$WORK/proj-feature-f16"; echo "f16" > "$WT_F16/src/a.txt"; mark_done "$WT_F16"
fp_before="$(src_fp)"
rc="$(run_finalize_killed f16 applying 'kill -KILL $$')"
[ "$rc" != 0 ] && [ "$(jq -r .status "$(latest_record f16)")" = APPLYING ] && [ "$(src_fp)" = "$fp_before" ] && [ -d "$WT_F16" ] \
  || { cat "$TMP/fin-f16.log"; fail "사례25: 중단 뒤 APPLYING 기록·원본 불변·worktree 유지 기대 (exit $rc)"; }
rec_killed="$(latest_record f16)"
rc="$(run_finalize f16)"
[ "$rc" = 0 ] && grep -q '처음부터 다시 진행' "$TMP/fin-f16.log" && [ "$(cat src/a.txt)" = "f16" ] && [ ! -e "$WT_F16" ] \
  || { cat "$TMP/fin-f16.log"; fail "사례25: 재실행이 미반영 판정 뒤 새로 반영하지 않음 (exit $rc)"; }
[ "$(jq -r .status "$rec_killed")" = ABANDONED ] && [ "$(jq -r .status "$(latest_record f16)")" = FINALIZED ] && [ "$(record_count f16)" = 2 ] \
  || fail "사례25: 끊긴 기록 ABANDONED·새 기록 FINALIZED 기대"
pass "사례25: APPLYING 뒤 원본 쓰기 전 중단 → 재실행이 원본 = 반영 전 tree 를 확인해 ABANDONED 로 닫고 새로 반영(한 번만)"

# ===== 사례 26(R44): 원본 반영 뒤 기록 전 중단 → 재실행은 delta 를 다시 적용하지 않고 기록·정리만 잇는다 =====
commit_all "f16"
rc="$(run_feature f17)"; [ "$rc" = 3 ] || fail "사례26: bootstrap exit 3 기대, 실제 $rc"
WT_F17="$WORK/proj-feature-f17"; echo "f17" > "$WT_F17/src/b.txt"; mark_done "$WT_F17"
rc="$(run_finalize_killed f17 applied 'kill -KILL $$')"
[ "$rc" != 0 ] && [ "$(cat src/b.txt)" = "f17" ] && [ "$(jq -r .status "$(latest_record f17)")" = APPLYING ] && [ -d "$WT_F17" ] \
  || { cat "$TMP/fin-f17.log"; fail "사례26: 반영 뒤 중단 — 원본 반영·APPLYING 기록·worktree 유지 기대 (exit $rc)"; }
fp_after="$(src_fp)"
rc="$(run_finalize f17)"
[ "$rc" = 0 ] && grep -q '끝까지 들어가 있다' "$TMP/fin-f17.log" && [ "$(src_fp)" = "$fp_after" ] && [ "$(cat src/b.txt)" = "f17" ] \
  && [ "$(record_count f17)" = 1 ] && [ "$(jq -r .status "$(latest_record f17)")" = FINALIZED ] && [ ! -e "$WT_F17" ] \
  || { cat "$TMP/fin-f17.log"; fail "사례26: 재실행이 재적용 없이 같은 기록을 FINALIZED 로 잇지 않음 (exit $rc)"; }
pass "사례26: 반영 뒤 기록 전 중단 → 재실행이 원본 = merge tree 를 확인해 재적용·새 archive 없이 FINALIZED"

# ===== 사례 27(R44): 일부만 반영된 채 중단 → 남은 경로만 반영 / 반영 전·후 어느 쪽도 아닌 내용 → APPLY_INCOMPLETE, 되돌리지 않음 =====
commit_all "f17"
rc="$(run_feature f18)"; [ "$rc" = 3 ] || fail "사례27: bootstrap exit 3 기대, 실제 $rc"
WT_F18="$WORK/proj-feature-f18"; echo "f18a" > "$WT_F18/src/a.txt"; echo "f18c" > "$WT_F18/src/c.txt"; mark_done "$WT_F18"
rc="$(run_finalize_killed f18 applying 'echo f18a > src/a.txt; kill -KILL $$')"
[ "$rc" != 0 ] && [ "$(jq -r .status "$(latest_record f18)")" = APPLYING ] || { cat "$TMP/fin-f18.log"; fail "사례27: 일부 반영 중단 준비 실패 (exit $rc)"; }
rc="$(run_finalize f18)"
[ "$rc" = 0 ] && grep -q '일부만 들어갔다' "$TMP/fin-f18.log" && [ "$(cat src/a.txt)" = "f18a" ] && [ "$(cat src/c.txt)" = "f18c" ] \
  && [ "$(record_count f18)" = 1 ] && [ "$(jq -r .status "$(latest_record f18)")" = FINALIZED ] \
  || { cat "$TMP/fin-f18.log"; fail "사례27: 일부 반영 뒤 남은 경로만 반영하지 않음 (exit $rc)"; }
commit_all "f18"
rc="$(run_feature f19)"; [ "$rc" = 3 ] || fail "사례27: f19 bootstrap exit 3 기대, 실제 $rc"
WT_F19="$WORK/proj-feature-f19"; echo "f19a" > "$WT_F19/src/a.txt"; echo "f19c" > "$WT_F19/src/c.txt"; mark_done "$WT_F19"
rc="$(run_finalize_killed f19 applying 'echo foreign > src/a.txt; kill -KILL $$')"
[ "$rc" != 0 ] || fail "사례27: f19 중단 준비 실패"
fp_before="$(src_fp)"; raw_before="$(raw_index)"
rc="$(run_finalize f19)"
[ "$rc" = 2 ] && grep -q 'APPLY_INCOMPLETE' "$TMP/fin-f19.log" && [ "$(cat src/a.txt)" = foreign ] && [ "$(cat src/c.txt)" = "f18c" ] \
  && [ "$(src_fp)" = "$fp_before" ] && [ "$(raw_index)" = "$raw_before" ] && [ -d "$WT_F19" ] \
  && [ "$(jq -r .status "$(latest_record f19)")" = APPLY_INCOMPLETE ] && jq -e '.recovery.other | index("src/a.txt")' "$(latest_record f19)" >/dev/null \
  || { cat "$TMP/fin-f19.log"; fail "사례27: 외부 내용이 섞인 원본에서 APPLY_INCOMPLETE 로 멈추지 않거나 원본을 바꿈 (exit $rc)"; }
echo "f19a" > src/a.txt     # 사용자가 그 경로를 결과(R) 내용으로 정리
rc="$(run_finalize f19)"
[ "$rc" = 0 ] && [ "$(cat src/a.txt)" = "f19a" ] && [ "$(cat src/c.txt)" = "f19c" ] && [ "$(jq -r .status "$(latest_record f19)")" = FINALIZED ] \
  || { cat "$TMP/fin-f19.log"; fail "사례27: 사용자 정리 뒤 남은 경로 반영 실패 (exit $rc)"; }
pass "사례27: 일부 반영 → 남은 경로만 반영(중복 없음), 반영 전·후 어느 쪽도 아닌 경로 → APPLY_INCOMPLETE(원본·실제 index 불변), 정리 뒤 이어서 반영"

# ===== 사례 28(R44): 원본에 같은 delta 가 이미 수동 반영됨 → 다시 적용하지 않음 =====
commit_all "f19"
rc="$(run_feature f20)"; [ "$rc" = 3 ] || fail "사례28: bootstrap exit 3 기대, 실제 $rc"
WT_F20="$WORK/proj-feature-f20"; echo "f20" > "$WT_F20/src/b.txt"; mark_done "$WT_F20"
echo "f20" > src/b.txt
rc="$(run_finalize f20)"
[ "$rc" = 0 ] && grep -q '반영할 변경 없음' "$TMP/fin-f20.log" && [ "$(cat src/b.txt)" = "f20" ] \
  && [ "$(jq -r .merge_verification.status "$(latest_record f20)")" = NO_SOURCE_CHANGE ] \
  || { cat "$TMP/fin-f20.log"; fail "사례28: 수동 반영된 같은 delta 에서 재적용 없이 끝나지 않음 (exit $rc)"; }
pass "사례28: 같은 delta 가 이미 원본에 있음 → 병합 결과 = 원본, 재적용 없음"

# ===== 사례 29(goal 71 R54): F 는 통과, 원본의 미커밋 변경과 합친 M 만 실패(텍스트 충돌 없음) → 반영하지 않음 =====
commit_all "f20"
cp "$CFG" "$TMP/cfg.saved"
set_test_cmd() { cp "$TMP/cfg.saved" "$CFG"; printf 'TEST_CMD=%q\n' "$1" >> "$CFG"; }
rc="$(run_feature f21)"; [ "$rc" = 3 ] || fail "사례29: bootstrap exit 3 기대, 실제 $rc"
WT_F21="$WORK/proj-feature-f21"; echo "feat" > "$WT_F21/src/b.txt"; mark_done "$WT_F21"
echo "opt" > src/a.txt      # 피처 진행 중 원본에 생긴 다른 세션의 미커밋 최적화
set_test_cmd "pwd >> '$TMP/mv-cwd.log'; ! { grep -qx opt src/a.txt && grep -qx feat src/b.txt; }"
(cd "$WT_F21" && ! { grep -qx opt src/a.txt && grep -qx feat src/b.txt; }) || fail "사례29: 전제 — F 자체는 검사를 통과해야 한다"
: > "$TMP/mv-cwd.log"
fp_before="$(src_fp)"; raw_before="$(raw_index)"; wt_before="$(wt_tree "$WT_F21")"
rc="$(run_finalize f21)"
[ "$rc" = 2 ] && grep -q 'FINALIZE_MERGE_FAILED' "$TMP/fin-f21.log" || { cat "$TMP/fin-f21.log"; fail "사례29: 결합 회귀에서 FINALIZE_MERGE_FAILED(exit 2) 기대, 실제 $rc"; }
[ "$(src_fp)" = "$fp_before" ] && [ "$(raw_index)" = "$raw_before" ] && [ "$(cat src/a.txt)" = opt ] && [ "$(cat src/b.txt)" != feat ] \
  || fail "사례29: 반영 거부인데 원본·실제 index 가 바뀜"
[ -d "$WT_F21" ] && [ "$(wt_tree "$WT_F21")" = "$wt_before" ] && git rev-parse --verify -q refs/heads/feature/f21 >/dev/null && [ -z "$(latest_record f21)" ] \
  || fail "사례29: worktree·브랜치가 바뀌었거나 archive 가 생김"
mv_cwd="$(head -1 "$TMP/mv-cwd.log")"
[ -n "$mv_cwd" ] && [ "$mv_cwd" != "$SRC" ] && [ "$mv_cwd" != "$WT_F21" ] || fail "사례29: 검사가 격리 사본이 아니라 원본/피처 worktree 에서 돌았음: '$mv_cwd'"
[ ! -e "$mv_cwd" ] && ! git worktree list --porcelain | grep -q 'feature-merge-verify' || fail "사례29: 검사용 임시 worktree 가 남음"
ls "$SRC"/.agent-work/merge-verify/*.log >/dev/null 2>&1 || fail "사례29: 병합 결과 검사 로그가 남지 않음"
git show HEAD:src/a.txt > src/a.txt     # 사용자가 원본 쪽 상호작용을 정리 → M = F
rc="$(run_finalize f21)"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = feat ] && [ "$(jq -r .merge_verification.status "$(latest_record f21)")" = SAME_AS_VERIFIED_TREE ] \
  || { cat "$TMP/fin-f21.log"; fail "사례29: 정리 뒤 finalize 실패 (exit $rc)"; }
pass "사례29: F 통과·M 실패(충돌 없는 결합 회귀) → FINALIZE_MERGE_FAILED, 검사는 격리 사본에서만, 원본·실제 index·worktree·브랜치 보존·archive 없음"

# ===== 사례 30(R54): M 을 검사하지 못함 → 반영하지 않고, 사용자가 그 M 을 --accept-merge 로 정했을 때만 반영 =====
commit_all "f21"
rc="$(run_feature f22)"; [ "$rc" = 3 ] || fail "사례30: bootstrap exit 3 기대, 실제 $rc"
WT_F22="$WORK/proj-feature-f22"; echo "f22" > "$WT_F22/src/b.txt"; mark_done "$WT_F22"
echo "opt2" > src/a.txt
set_test_cmd "exit 127"
fp_before="$(src_fp)"
rc="$(run_finalize f22)"
[ "$rc" = 2 ] && grep -q 'FINALIZE_MERGE_UNVERIFIED' "$TMP/fin-f22.log" && [ "$(src_fp)" = "$fp_before" ] && [ -z "$(latest_record f22)" ] \
  || { cat "$TMP/fin-f22.log"; fail "사례30: 검사 불가 M 에서 FINALIZE_MERGE_UNVERIFIED(exit 2)·원본 불변 기대 (exit $rc)"; }
m22="$(grep -o 'accept-merge [0-9a-f]\{40,64\}' "$TMP/fin-f22.log" | tail -1 | awk '{print $2}')"; [ -n "$m22" ] || fail "사례30: 안내에 merge tree 해시가 없음"
rc="$(run_finalize f22 --accept-merge 0000000000000000000000000000000000000000)"
[ "$rc" = 2 ] && [ "$(src_fp)" = "$fp_before" ] || fail "사례30: 다른 tree 의 --accept-merge 로 반영됨 (exit $rc)"
rc="$(run_finalize f22 --accept-merge "$m22")"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = f22 ] && [ "$(cat src/a.txt)" = opt2 ] \
  && [ "$(jq -r '.merge_verification | "\(.status) \(.user_accepted_unverified)"' "$(latest_record f22)")" = "INCONCLUSIVE true" ] \
  || { cat "$TMP/fin-f22.log"; fail "사례30: --accept-merge <M> 뒤 반영·기록 실패 (exit $rc)"; }
rc="$( (cd "$SRC" && bash "$RUN" --feature f22 --accept-merge "$m22") > "$TMP/fin-f22.log" 2>&1; echo $?)"
[ "$rc" = 1 ] && grep -q -- '--finalize 또는 --apply-unapproved' "$TMP/fin-f22.log" || fail "사례30: --finalize 없는 --accept-merge 가 거부되지 않음"
pass "사례30: 검사 못 한 M → FINALIZE_MERGE_UNVERIFIED(아무것도 안 씀), 다른 해시 거부, 그 M 의 --accept-merge 뒤에만 반영(INCONCLUSIVE·사용자 수용 기록)"

# ===== 사례 31(R54): M 검사 통과 — 피처 worktree 의 gitignore 의존성은 symlink 로 보인다(원본의 같은 이름 파일이 아니라) =====
commit_all "f22"
rc="$(run_feature f23)"; [ "$rc" = 3 ] || fail "사례31: bootstrap exit 3 기대, 실제 $rc"
WT_F23="$WORK/proj-feature-f23"; echo "f23" > "$WT_F23/src/b.txt"; echo "dep" > "$WT_F23/ignored.log"; mark_done "$WT_F23"
echo "srcdep" > ignored.log; echo "opt3" > src/a.txt
set_test_cmd 'test "$(cat ignored.log)" = dep'
rc="$(run_finalize f23)"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = f23 ] && [ "$(cat src/a.txt)" = opt3 ] && [ "$(cat ignored.log)" = srcdep ] \
  && [ "$(jq -r '.merge_verification.status' "$(latest_record f23)")" = PASS ] \
  && jq -e '.merge_verification.environment.ignored_inputs_symlinked_from_feature_worktree | index("ignored.log")' "$(latest_record f23)" >/dev/null \
  || { cat "$TMP/fin-f23.log"; fail "사례31: M 검사 통과 뒤 반영·PASS 증거 기록 실패 (exit $rc)"; }
cp "$TMP/cfg.saved" "$CFG"
pass "사례31: M 검사 PASS → 반영, 증거(B/O/F/M·명령·symlink 한 의존성)를 finalize.json 에 결속"

# ===== 사례 32(goal 71 R57): 기존 반영 archive(정상·수동)와 지금 원본의 읽기 전용 대조 — 아무것도 쓰지 않고 다시 적용하지 않는다 =====
diagnose() { # id [args...] → exit, 로그 $TMP/diag-<id>.log
  local id="$1"; shift
  (cd "$SRC" && bash "$RUN" --feature "$id" --finalize-diagnose "$@") > "$TMP/diag-$id.log" 2>&1; echo $?
}
diag_guard() { # label — 진단 전후 원본·실제 index·archive 불변
  [ "$(src_fp)" = "$fp_d" ] && [ "$(raw_index)" = "$raw_d" ] && [ "$(find "$SRC/.agent-work/archive" -type f | sort | shasum)" = "$arch_d" ] \
    || fail "사례32($1): 진단이 원본·실제 index·archive 를 바꿈"
}
fp_d="$(src_fp)"; raw_d="$(raw_index)"; arch_d="$(find "$SRC/.agent-work/archive" -type f | sort | shasum)"
rc="$(diagnose f23)"; [ "$rc" = 0 ] && grep -q '판정 APPLIED_INTACT' "$TMP/diag-f23.log" || { cat "$TMP/diag-f23.log"; fail "사례32: 반영 직후 APPLIED_INTACT 기대 (exit $rc)"; }
diag_guard "intact"
echo "later" >> src/c.txt     # 반영 뒤 다른 세션의 변경(피처 delta 밖)
fp_d="$(src_fp)"; raw_d="$(raw_index)"
rc="$(diagnose f23)"; [ "$rc" = 0 ] && grep -q '판정 FEATURE_DELTA_PRESENT' "$TMP/diag-f23.log" && grep -q '^    src/c.txt$' "$TMP/diag-f23.log" \
  || { cat "$TMP/diag-f23.log"; fail "사례32: 반영 뒤 다른 변경 — FEATURE_DELTA_PRESENT·바뀐 경로 기대 (exit $rc)"; }
diag_guard "later"
git show HEAD:src/b.txt > src/b.txt; fp_d="$(src_fp)"; raw_d="$(raw_index)"   # 피처 delta 를 원본에서 되돌림(B 내용)
rc="$(diagnose f23)"; [ "$rc" = 0 ] && grep -q '판정 NOT_APPLIED' "$TMP/diag-f23.log" && grep -q '없음: src/b.txt' "$TMP/diag-f23.log" \
  || { cat "$TMP/diag-f23.log"; fail "사례32: 피처 delta 되돌림 — NOT_APPLIED 기대 (exit $rc)"; }
diag_guard "reverted"
echo "manual edit" > src/b.txt; fp_d="$(src_fp)"; raw_d="$(raw_index)"
# 러너 밖 수동 반영 archive(finalize.json 없이 manifest.json 만 — rust-runtime 사례 형식)
mdir="$SRC/.agent-work/archive/worktree/f23/29991231-000000-manual"; mkdir -p "$mdir"
jq '{feature, base_tree, feature_tree, merge_tree, note:"manual"}' "$(latest_record f23)" > "$mdir/manifest.json"
arch_d="$(find "$SRC/.agent-work/archive" -type f | sort | shasum)"
rc="$(diagnose f23)"; [ "$rc" = 0 ] && grep -q '수동 archive' "$TMP/diag-f23.log" && grep -q '판정 UNDETERMINED' "$TMP/diag-f23.log" && grep -q '달라짐.*src/b.txt' "$TMP/diag-f23.log" \
  || { cat "$TMP/diag-f23.log"; fail "사례32: 수동 archive·F 도 B 도 아닌 내용 — UNDETERMINED 기대 (exit $rc)"; }
diag_guard "manual"
rc="$(diagnose nope)"
[ "$rc" = 1 ] && grep -q 'feature nope 의 archive 가 없다' "$TMP/diag-nope.log" \
  || fail "사례32: archive 없음의 종료 코드 1·진단 메시지 기대 (exit $rc)"
diag_guard "missing"
echo "f23" > src/b.txt; git show HEAD:src/c.txt > src/c.txt
pass "사례32: --finalize-diagnose — 반영 그대로·반영 뒤 다른 변경·되돌림·수동 archive 를 읽기 전용으로 구분(원본·실제 index·archive 불변, 재적용 없음)"

# ===== 사례 33(R54): 원본이 gitignore 규칙을 지운 M 에서는 피처 worktree 의 그 ignored 입력을 검사 사본에 연결하지 않는다 =====
rm -f ignored.log; commit_all "f23"
rc="$(run_feature f24)"; [ "$rc" = 3 ] || fail "사례33: bootstrap exit 3 기대, 실제 $rc"
WT_F24="$WORK/proj-feature-f24"; echo "f24" > "$WT_F24/src/b.txt"; echo "dep" > "$WT_F24/ignored.log"; mark_done "$WT_F24"
grep -vx 'ignored.log' .gitignore > "$TMP/gitignore.new" && cp "$TMP/gitignore.new" .gitignore
set_test_cmd 'test ! -e ignored.log'
rc="$(run_finalize f24)"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = f24 ] && [ "$(jq -r '.merge_verification.status' "$(latest_record f24)")" = PASS ] \
  && ! jq -e '.merge_verification.environment.ignored_inputs_symlinked_from_feature_worktree | index("ignored.log")' "$(latest_record f24)" >/dev/null \
  || { cat "$TMP/fin-f24.log"; fail "사례33: M 에서 ignored 가 아닌 입력을 연결했거나 반영 실패 (exit $rc)"; }
cp "$TMP/cfg.saved" "$CFG"; git show HEAD:.gitignore > .gitignore
pass "사례33: M 의 gitignore 로 ignored 인 입력만 symlink — 원본이 지운 규칙의 피처 쪽 파일은 검사 사본에 들어가지 않음"

# ===== 사례 34(R57): 한글 파일명 — 진단이 quote 된 경로로 대조하지 않는다 =====
commit_all "f24"
rc="$(run_feature f25)"; [ "$rc" = 3 ] || fail "사례34: bootstrap exit 3 기대, 실제 $rc"
WT_F25="$WORK/proj-feature-f25"; echo "f25" > "$WT_F25/src/b.txt"; echo "설계" > "$WT_F25/src/설계.md"; mark_done "$WT_F25"
rc="$(run_finalize f25)"; [ "$rc" = 0 ] && [ -f "src/설계.md" ] || { cat "$TMP/fin-f25.log"; fail "사례34: 한글 경로 반영 실패 (exit $rc)"; }
rm -f "src/설계.md"
rc="$(diagnose f25)"
[ "$rc" = 0 ] && grep -q '판정 UNDETERMINED' "$TMP/diag-f25.log" && grep -q '없음: src/설계.md' "$TMP/diag-f25.log" \
  || { cat "$TMP/diag-f25.log"; fail "사례34: 원본에서 빠진 한글 경로를 없음으로 진단하지 않음 (exit $rc)"; }
echo "설계" > "src/설계.md"
pass "사례34: --finalize-diagnose 가 한글 경로를 literal 로 대조(빠진 설계.md → 없음·UNDETERMINED)"

# ===== 사례 35: 스킬 소스 저장소의 빌드 산출물은 검사 사본에 링크하지 않는다 — 검사가 바꿔도 피처 worktree 의 것은 그대로다 =====
commit_all "f25"
printf 'rust/target/\n' >> .gitignore; mkdir -p rust/crates/feature-contract && echo '[package]' > rust/crates/feature-contract/Cargo.toml; commit_all "rust"
build_output() { bash -c "source '$LOADER'; runtime_artifact_build_output \"\$@\"" _ "$@"; }
for p in .claude/skills/feature/bin .claude/skills/feature/.runtime-gen-0a1b rust/target; do build_output "$SRC" "$p" || fail "사례35: $p 를 빌드 산출물로 보지 않음"; done
! build_output "$TMP" rust/target && ! build_output "$SRC" node_modules || fail "사례35: 다른 프로젝트의 의존성을 빌드 산출물로 봄"
rc="$(run_feature f26)"; [ "$rc" = 3 ] || fail "사례35: bootstrap exit 3 기대, 실제 $rc"
WT_F26="$WORK/proj-feature-f26"; echo "f26" > "$WT_F26/src/b.txt"; echo "dep" > "$WT_F26/ignored.log"; mkdir -p "$WT_F26/rust/target"; echo "real" > "$WT_F26/rust/target/tool"
mkdir -p "$WT_F26/.claude/skills/feature/bin" "$WT_F26/.claude/skills/feature/.runtime-gen-0a1b" "$WT_F26/.claude/skills/other"; echo "real" > "$WT_F26/.claude/skills/feature/bin/tool"; echo "keep" > "$WT_F26/.claude/skills/feature/local.md"; echo "keep" > "$WT_F26/.claude/skills/other/x"; mark_done "$WT_F26"
echo "opt26" > src/a.txt
set_test_cmd 'test "$(cat ignored.log)" = dep && test ! -e rust/target && mkdir -p rust/target && echo stub > rust/target/tool && f=.claude/skills/feature && test ! -e $f/bin && test ! -e $f/.runtime-gen-0a1b && test "$(cat $f/local.md .claude/skills/other/x | paste -sd, -)" = keep,keep && mkdir $f/bin && echo stub > $f/bin/tool'
rc="$(run_finalize f26)"; rec26="$(latest_record f26)"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = f26 ] && jq -e '.merge_verification | .status == "PASS" and (.environment | (.build_outputs_not_linked | sort) == [".claude/skills/feature/.runtime-gen-0a1b", ".claude/skills/feature/bin", "rust/target"] and (.ignored_inputs_symlinked_from_feature_worktree | index("ignored.log") and (index("rust/target") | not)))' "$rec26" >/dev/null \
  || { cat "$TMP/fin-f26.log"; fail "사례35: 빌드 산출물이 링크됐거나 일반 의존성이 빠짐 (exit $rc)"; }
cp "$TMP/cfg.saved" "$CFG"
pass "사례35: 병합 결과 검사 — 스킬 런타임 빌드 산출물은 .claude/ 가 통째로 ignored 여도 링크 제외·기록, 일반 gitignore 의존성은 종전대로 링크"

# ===== 사례 36: 피처 worktree 에 아직 없는 빌드 경로 — 검사가 새로 만들어도 링크를 따라 피처 worktree 에 쓰이지 않는다 =====
commit_all "f26"
rc="$(run_feature f27)"; [ "$rc" = 3 ] || fail "사례36: bootstrap exit 3 기대, 실제 $rc"
WT_F27="$WORK/proj-feature-f27"; echo "f27" > "$WT_F27/src/b.txt"; mark_done "$WT_F27"
[ -f "$WT_F27/.claude/settings.json" ] && [ ! -e "$WT_F27/.claude/skills" ] || fail "사례36: 전제 — .claude 는 있고 스킬 디렉터리는 없어야 한다"
echo "opt27" > src/a.txt
# 성공하면 worktree 가 정리되므로 검사 명령 안에서 피처 worktree 를 본다
set_test_cmd "test -f .claude/settings.json && mkdir -p .claude/skills/feature/bin && echo stub > .claude/skills/feature/bin/tool && test ! -e '$WT_F27/.claude/skills'"
rc="$(run_finalize f27)"
[ "$rc" = 0 ] && [ "$(cat src/b.txt)" = f27 ] && [ "$(jq -r '.merge_verification.status' "$(latest_record f27)")" = PASS ] \
  || { cat "$TMP/fin-f27.log"; fail "사례36: 검사가 만든 빌드 산출물이 피처 worktree 에 쓰임 (exit $rc)"; }
cp "$TMP/cfg.saved" "$CFG"
pass "사례36: 아직 없는 스킬 빌드 경로를 검사가 만들어도 사본 안에만 생김, 같은 .claude 의 다른 파일은 그대로 보임"

[ ! -s "$MODEL_LOG" ] || fail "모델 CLI 가 호출됨(이 스모크는 0회여야 한다): $(cat "$MODEL_LOG")"
echo "[SMOKE] 전부 통과 — 임시 저장소: $TMP (필요 없으면 직접 정리)"
