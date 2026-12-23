#!/usr/bin/env bash
# =============================================================
# 스모크: 프로젝트 초기화(feature-skill init)와 status 의 프로젝트 부분. 모델 호출·빌드 없음, 임시 홈·저장소·소스 저장소
# 파일 경로: tests/smoke-project-init.sh
# 사용법: bash tests/run-smokes.sh smoke-project-init
#
# 사례:
#   I1. --plan 은 만들 경로를 전부 출력하고 아무것도 바꾸지 않는다. 실제 init 이 만드는 것은 그 경로뿐이고 내용·권한은 버전의 템플릿이다(런타임 사본 없음, index 불변)
#   I2. 다시 실행한 init 은 파일·시각을 하나도 바꾸지 않는다
#   I3. 설정이 다른 두 저장소가 같은 버전으로 피처를 시작한다 — 각자의 설정·컨벤션·검사 명령만 쓰고, 서로의 파일과 저장소(store)에는 쓰지 않는다
#   I4. 이미 있는 settings.json·hooks.json·사용자 훅·가드·.gitignore 는 바이트 그대로이고, 빠진 등록 항목을 그대로 추가할 수 있는 모양으로 출력한다
#   I5. linked worktree(자기 설정 / main 의 설정이 적용됨), 피처 worktree 안의 init 은 원본을 본다
#   I6. 종전 설치의 --plan 은 이관 계획이다(이관 자체는 tests/smoke-install-migration.sh). 거부(소스 저장소·git 밖·배포본이 아닌 관리 훅·프로젝트 밖을 가리키는 링크·기본 버전 없음·잘못된 인자·준비 실패) — 아무것도 바꾸지 않는다
#   S1. status: 공용(불일치 없음 0)·초기화되지 않음·프로젝트 사본·이관 중단·git 밖. --json 이 같은 사실. 쓰지 않고 모델·빌드 명령을 부르지 않는다
#   S2. status: 설정·위임·등록·정의·결속의 불일치를 하나씩 exit 2 로 알린다
#   S3. status: 손상된 기본 버전·결속 버전을 알리되 그 버전의 바뀐 파일은 실행하지 않는다
#   E1. 호환 진입점(templates/project/script-entry.sh)은 자기 이름의 스크립트를 공용 런타임에서 실행하고, 공용 런타임이 없으면 그 사실을 알린다. 버전 디렉터리의 복구 안내(runtime_repair_hint)
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT WORK_DIR CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-project-init-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
STORE="$FEATURE_SKILL_HOME"; SOURCE="$TMP/source"; W="$TMP/work"; mkdir -p "$W" "$TMP/bin"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -30 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

export CALLS="$TMP/calls"; : > "$CALLS"
for cli in claude codex cargo; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH"

shared_layout_repository "$SOURCE" TEST_CMD CHANGE_ME LINT_CMD CHANGE_ME \
  DESIGNER_SERVICE_TIER "" VALIDATOR_SERVICE_TIER "" WORKER_SERVICE_TIER "" REVIEWER_SERVICE_TIER "" FIXER_SERVICE_TIER "" || fail "소스 저장소 준비 실패"
shared_layout_manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" B > "$TMP/out" 2>&1 || fail "버전 B 설치 실패"
VB="$(readlink "$STORE/current")"; VB="${VB##*/}"; VERSION="$STORE/versions/$VB"; TEMPLATE="$VERSION/templates/project"

run_at() { # dir args… → RC, 출력 $TMP/out
  local dir="$1"; shift
  RC=0; (cd "$dir" && shared_layout_manage "$STORE/bin/feature-skill" "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
digest() { # dir… → 목록·권한·시각·내용의 해시(.git 포함)
  local dir
  for dir in "$@"; do (cd "$dir" && { find . -exec stat "${STAT[@]}" {} + ; find . -type f -exec shasum -a 256 {} + ; find . -type l -exec readlink {} \; ; } | LC_ALL=C sort); done | shasum -a 256
}
files() { (cd "$1" && find . \( -name .git -o -name .agent-work \) -prune -o ! -type d -print | sed 's|^\./||' | LC_ALL=C sort); } # dir → 파일 목록
unchanged() { # label dir args… — init 이 exit 1 이고 그 디렉터리가 그대로인가
  local label="$1" dir="$2" before; shift 2
  before="$(digest "$dir")"; run_at "$dir" "$@"
  [ "$RC" = 1 ] && [ "$(digest "$dir")" = "$before" ] || fail "$label: exit 1·변경 없음이 아님(rc $RC)"
}

# ===== I1 =====
P="$W/first"; git init -q -b main "$P" && printf 'docs/' > "$P/.gitignore" && echo x > "$P/x.txt" && git -C "$P" add -A || fail "I1: 준비 실패"
before="$(digest "$P")"
run_at "$P" init --plan
[ "$RC" = 0 ] && [ "$(digest "$P")" = "$before" ] || fail "I1: --plan 이 프로젝트를 바꿨거나 실패함(rc $RC)"
sed -n "s|^  만든다: $P/||p" "$TMP/out" | LC_ALL=C sort > "$TMP/planned"
grep -qF "한 줄 더한다(.agent-work/): $P/.gitignore" "$TMP/out" || fail "I1: --plan 이 .gitignore 변경을 알리지 않음"
index="$(git -C "$P" ls-files -s | shasum)"
run_at "$W" init first
[ "$RC" = 0 ] || fail "I1: init 실패(rc $RC)"
files "$P" | grep -vx -e .gitignore -e x.txt | cmp -s - "$TMP/planned" || fail "I1: 만든 파일이 --plan 의 목록과 다름: $(files "$P" | diff - "$TMP/planned")"
for path in $SHARED_LAYOUT_DELEGATED; do cmp -s "$P/$path" "$TEMPLATE/delegator.sh" && [ -x "$P/$path" ] && [ -w "$P/$path" ] || fail "I1: 위임 파일이 다름: $path"; done
default_lines='^(DESIGN_REVISION_MODEL|DESIGNER_EFFORT|VALIDATOR_MODEL|VALIDATOR_EFFORT|VALIDATOR_PROFILE|WORKER_MODEL|WORKER_EFFORT|REVIEWER_MODEL|REVIEWER_EFFORT|FIXER_MODEL|FIXER_EFFORT|TEST_ENV_FAILURE_PATTERN)='
sed -E "s/$default_lines/# \1=/" "$TEMPLATE/config.sh" | cmp -s - "$P/.claude/feature/config.sh" && [ -w "$P/.claude/feature/config.sh" ] && [ "$(grep -cE "$default_lines" "$TEMPLATE/config.sh")" = 12 ] \
  && ! grep -qE "$default_lines" "$P/.claude/feature/config.sh" || fail "I1: 프로젝트 설정이 역할 설정과 환경 실패 패턴 줄만 주석으로 둔 템플릿과 다르거나 쓸 수 없음"
for pair in settings.json:.claude/settings.json core_rules.md:.claude/hooks/core_rules.md inject_conventions.sh:.claude/hooks/inject_conventions.sh \
    pre_bash_guard.sh:.claude/hooks/pre_bash_guard.sh worker_guard.sh:.codex/hooks/worker_guard.sh hooks.json:.codex/hooks.json; do
  cmp -s "$P/${pair#*:}" "$TEMPLATE/${pair%%:*}" && [ -w "$P/${pair#*:}" ] || fail "I1: ${pair#*:} 가 템플릿과 다르거나 쓸 수 없음"
done
[ -x "$P/.claude/hooks/inject_conventions.sh" ] && [ -x "$P/.claude/hooks/pre_bash_guard.sh" ] || fail "I1: 프로젝트 소유 훅에 실행 권한이 없음"
[ "$(cat "$P/.gitignore")" = "$(printf 'docs/\n.agent-work/')" ] || fail "I1: .gitignore 의 기존 줄이 바뀌었거나 줄이 이어 붙음"
[ "$(git -C "$P" ls-files -s | shasum)" = "$index" ] && ! git -C "$P" rev-parse -q --verify HEAD >/dev/null || fail "I1: index 나 커밋이 바뀜"
[ ! -e "$P/.claude/skills/feature/SKILL.md" ] && [ ! -e "$P/.claude/skills/feature/bin" ] && [ ! -e "$P/feature-live" ] || fail "I1: 프로젝트에 런타임 사본이 생김"
grep -qF "$P/.claude/feature/config.sh 의 필수 설정을 채운다(CHANGE_ME 이거나 비어 있음): TEST_CMD LINT_CMD" "$TMP/out" && grep -qF "$TEMPLATE/config.sh" "$TMP/out" \
  && grep -q 'Claude Code 세션을 다시 시작한다' "$TMP/out" && grep -q 'codex 에서 이 프로젝트를 신뢰' "$TMP/out" && ! grep -q 'WARN' "$TMP/out" || fail "I1: 사용자가 할 일 안내가 다름"
pass "I1: --plan 의 경로 = init 이 만든 파일, 템플릿과 같은 내용·권한, 런타임 사본·index 변경 없음, 사용자 단계 안내"

# ===== I2 =====
before="$(digest "$P")"; store_before="$(digest "$STORE/versions")"
run_at "$P" init
[ "$RC" = 0 ] && grep -q '이미 준비된 프로젝트다' "$TMP/out" && ! grep -q '만든다:' "$TMP/out" && [ "$(digest "$P")" = "$before" ] || fail "I2: 두 번째 init 이 무언가를 바꿈(rc $RC)"
grep -q '필수 설정을 채운다' "$TMP/out" || fail "I2: 남은 사용자 단계를 알리지 않음"
mkdir -p "$P/sub/dir"; before="$(digest "$P")"; run_at "$P/sub/dir" init
[ "$RC" = 0 ] && [ "$(digest "$P")" = "$before" ] || fail "I2: 하위 디렉터리에서 실행한 init 이 저장소 루트를 쓰지 않음(rc $RC)"
# 역할별 서비스 등급: 새 프로젝트에는 빈 값 다섯 줄이 있고, 사용자가 정한 값과 지운 줄은 init 을 두 번 실행해도 그대로다. 줄이 없어도 로더와 조회가 set -u 로 돈다
tiers_of() { # dir — 역할마다 유효 등급 한 칸
  (cd "$1" && bash -uc 'source "$1/scripts/lib/bootstrap.sh"; set -u; for r in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do printf "%s|" "$(role_service_tier "$r")"; done' _ "$VERSION") 2>&1
}
TIERED="$W/tiered"; shared_layout_initialized "$TIERED" TEST_CMD=true LINT_CMD=true > "$TMP/out" 2>&1 || fail "I2: 등급 프로젝트 준비 실패"
[ "$(grep -cE '^(DESIGNER|VALIDATOR|WORKER|REVIEWER|FIXER)_SERVICE_TIER=""$' "$TIERED/.claude/feature/config.sh")" = 5 ] && [ "$(tiers_of "$TIERED")" = "|||||" ] || fail "I2: 새 프로젝트의 서비스 등급이 빈 값 다섯 줄이 아님: $(tiers_of "$TIERED")"
grep -vE '^[A-Z]+_SERVICE_TIER=' "$TIERED/.claude/feature/config.sh" > "$TMP/untiered" && cat "$TMP/untiered" > "$TIERED/.claude/feature/config.sh"
[ "$(tiers_of "$TIERED")" = "|||||" ] || fail "I2: 등급 줄이 없는 프로젝트의 조회가 실패하거나 값을 냄: $(tiers_of "$TIERED")"
config_fixture_set "$TIERED/.claude/feature/config.sh" WORKER_MODEL gpt-6-luna WORKER_SERVICE_TIER fast
cp "$TIERED/.claude/feature/config.sh" "$TMP/tiered.keep"
for _ in 1 2; do
  run_at "$TIERED" init; [ "$RC" = 0 ] && cmp -s "$TIERED/.claude/feature/config.sh" "$TMP/tiered.keep" || fail "I2: init 이 사용자의 등급 설정을 바꿈(rc $RC)"
done
[ "$(tiers_of "$TIERED")" = "||priority|||" ] || fail "I2: 워커만 켠 프로젝트의 유효 등급이 다름: $(tiers_of "$TIERED")"
pass "I2: 다시 실행한 init 은 내용·시각을 바꾸지 않고 남은 단계를 알린다. 서비스 등급은 새 프로젝트에 빈 값으로 들어가고 사용자가 정한 값·지운 줄은 그대로다"

# ===== I3 =====
ONE="$W/one"
for name in one two; do
  # 검사 명령은 자기 저장소 이름을 적는다 — 러너가 어느 저장소의 명령을 썼는지 본다
  shared_layout_initialized "$W/$name" "WORKER_MODEL=claude-$name-1" "TEST_CMD=echo test-$name >> '$TMP/checks'" "LINT_CMD=echo lint-$name >> '$TMP/checks'" CLAUDE_BACKEND=legacy_cli CODEX_BACKEND=legacy_exec BASELINE_CHECK=1 \
    > "$TMP/out" 2>&1 || fail "I3: $name 준비 실패"
  echo "# 컨벤션 $name" > "$W/$name/conventions.md"
done
for pair in one:two two:one; do
  name="${pair%%:*}"; other="$(digest "$W/${pair#*:}")"
  run_at "$W/$name" run --feature f1
  [ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" || fail "I3: $name 의 피처가 DESIGN_MISSING 으로 시작하지 않음(rc $RC)"
  [ "$(digest "$W/${pair#*:}")" = "$other" ] || fail "I3: $name 의 실행이 다른 저장소를 바꿈"
  [ "$(jq -r .runtime_id "$W/$name-feature-f1/.agent-work/runtime.json")" = "$VB" ] && [ "$(jq -r .origin_root "$W/$name-feature-f1/.agent-work/runtime.json")" = "$W/$name" ] || fail "I3: $name 의 피처가 설치된 버전·자기 원본에 결속되지 않음"
  seen="$(cd "$W/$name" && bash -c 'source "$1/scripts/lib/bootstrap.sh" && printf "%s|%s|%s" "$WORKER_MODEL" "$FEATURE_SKILL_DIR" "$(load_project_conventions)"; eval "$TEST_CMD"; eval "$LINT_CMD"' _ "$VERSION")" || fail "I3: $name 의 설정 로드 실패"
  case "$seen" in "claude-$name-1|$VERSION|"*"컨벤션 $name"*) ;; *) fail "I3: $name 이 자기 설정·컨벤션·공용 버전을 쓰지 않음: $seen" ;; esac
done
[ "$(cat "$TMP/checks")" = "$(printf 'test-one\nlint-one\ntest-two\nlint-two')" ] || fail "I3: 검사 명령이 저장소마다 자기 것이 아님: $(cat "$TMP/checks")"
[ "$(digest "$STORE/versions")" = "$store_before" ] && ! grep -rqF "$W" "$STORE" --exclude-dir=watch || fail "I3: 저장소(store)에 프로젝트의 경로·상태가 쓰임"
pass "I3: 설정이 다른 두 저장소가 버전 하나를 쓰고 설정·컨벤션·검사 명령은 각자의 것이다"

# ===== I4 =====
P="$W/existing"; git init -q -b main "$P"; mkdir -p "$P/.claude/hooks" "$P/.codex/hooks"
jq 'del(.hooks.PreCompact) | .hooks.SessionStart[0].matcher = "startup" | .permissions = {allow: ["Bash(ls:*)"]} | .hooks.Stop = [{hooks: [{type: "command", command: "./mine.sh"}]}]' "$TEMPLATE/settings.json" > "$P/.claude/settings.json"
echo '{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "./other.sh"}]}]}}' > "$P/.codex/hooks.json"
# 배포본의 다른 능력은 두고 검사할 표식 하나만 뺀 프로젝트 소유 훅.
guard_marker='# feature-skill-capability: contract-change-approval-v1'
grep -qxF "$guard_marker" "$TEMPLATE/pre_bash_guard.sh" || fail "I4: 배포본에 검사할 승인 가드 표식이 없음"
grep -vxF "$guard_marker" "$TEMPLATE/pre_bash_guard.sh" > "$TMP/custom-pre-bash-guard.sh" || fail "I4: 고친 훅 준비 실패"
cp "$TMP/custom-pre-bash-guard.sh" "$P/.claude/hooks/pre_bash_guard.sh"; chmod 755 "$P/.claude/hooks/pre_bash_guard.sh"
echo '# 프로젝트 규칙' > "$P/.claude/hooks/core_rules.md"; echo '# 내 훅' > "$P/.claude/hooks/mine.sh"; echo '# 고친 가드' > "$P/.codex/hooks/worker_guard.sh"
printf '/build\n.agent-work\n' > "$P/.gitignore"
kept=".claude/settings.json .codex/hooks.json .claude/hooks/core_rules.md .claude/hooks/pre_bash_guard.sh .claude/hooks/mine.sh .codex/hooks/worker_guard.sh .gitignore"
kept_state() { (cd "$P" && stat "${STAT[@]}" $kept && shasum -a 256 $kept); }
before="$(kept_state)"; run_at "$P" init
[ "$RC" = 0 ] && [ "$(kept_state)" = "$before" ] || fail "I4: 이미 있는 파일이 바뀌었거나 init 이 실패함(rc $RC)"
grep -q 'settings.json 의 PreCompact 에 precompact.sh 미등록' "$TMP/out" && grep -q 'settings.json 의 SessionStart 에 compact_recovery.sh 가 있지만 matcher "compact" 로 실행되는 항목이 없습니다' "$TMP/out" \
  && grep -q 'settings.json 의 Stop 에 feature_watch_question.sh 미등록' "$TMP/out" \
  && grep -q 'hooks.json 의 PreToolUse 에 worker_guard.sh 미등록' "$TMP/out" && [ "$(grep -c '이 파일은 고치지 않았다' "$TMP/out")" = 4 ] || fail "I4: 빠진 등록이 정확히 넷으로 안내되지 않음"
# 출력한 항목을 그대로 더하면 등록이 완성된다
awk '/^\{$/ { on = 1 } on { print } /^\}$/ { on = 0 }' "$TMP/out" > "$TMP/entries"
[ "$(jq -s length "$TMP/entries")" = 4 ] || fail "I4: 출력한 항목이 JSON 넷이 아님"
merge='reduce $add[].hooks as $h (.; reduce ($h | to_entries[]) as $e (.; .hooks[$e.key] += $e.value))'
jq -s 'map(select(.hooks | has("PreToolUse") | not))' "$TMP/entries" > "$TMP/claude-entries"
jq -s 'map(select(.hooks | has("PreToolUse")))' "$TMP/entries" > "$TMP/codex-entries"
jq --slurpfile a "$TMP/claude-entries" '$a[0] as $add | '"$merge" "$P/.claude/settings.json" > "$TMP/merged" && cat "$TMP/merged" > "$P/.claude/settings.json"
jq --slurpfile a "$TMP/codex-entries" '$a[0] as $add | '"$merge" "$P/.codex/hooks.json" > "$TMP/merged" && cat "$TMP/merged" > "$P/.codex/hooks.json"
grep -q 'Codex 가드가 이 버전의 배포본과 다르고' "$TMP/out" || fail "I4: 고친 가드를 알리지 않음"
config_fixture_set "$P/.claude/feature/config.sh" CODEX_APP_GUARD_REVIEWED_SHA256 "$(shasum -a 256 < "$P/.codex/hooks/worker_guard.sh" | cut -d' ' -f1)"
run_at "$P" init
# 사용자가 고친 pre_bash_guard.sh 에는 이 버전의 승인 가드 표식이 없다 — 등록을 다 채워도 그 사실 하나는 남는다(고친 파일이라 init 은 바꾸지 않는다)
[ "$RC" = 0 ] && [ "$(grep -c 'WARN' "$TMP/out")" = 1 ] && grep -q 'pre_bash_guard.sh 의 훅 파일에 이 버전의 기능(contract-change-approval-v1)이 없다 .*고친 파일이다' "$TMP/out" \
  && cmp -s "$P/.claude/hooks/pre_bash_guard.sh" "$TMP/custom-pre-bash-guard.sh" || fail "I4: 출력한 항목을 더하고 가드 지문을 등록한 뒤 남는 경고가 고친 승인 가드 하나가 아님(rc $RC)"
pass "I4: 있는 파일은 바이트·시각 그대로, 빠진 등록 넷(Watch Stop 포함)은 그대로 더하면 완성되는 항목으로 출력, 고친 Codex 가드는 지문을 등록할 때까지 알린다, 승인 가드가 없는 고친 훅은 알리기만 한다"

# ===== I5 =====
git -C "$ONE" worktree add -q -b linked "$W/linked" || fail "I5: worktree 준비 실패"
mv "$W/linked/.claude/feature/config.sh" "$TMP/linked-config.sh"; mv "$W/linked/.claude/hooks/compact_recovery.sh" "$TMP/linked-hook.sh"
one_before="$(files "$ONE" | shasum)"
run_at "$W/linked" init
[ "$RC" = 0 ] && [ ! -e "$W/linked/.claude/feature/config.sh" ] && [ -x "$W/linked/.claude/hooks/compact_recovery.sh" ] && grep -qF "그대로 둔다: $ONE/.claude/feature/config.sh" "$TMP/out" \
  || fail "I5: main 의 설정이 적용되는 worktree 에 빈 설정을 만들었거나 빠진 훅을 만들지 않음(rc $RC)"
P="$W/bare-main"; git init -q -b main "$P" && git -C "$P" -c user.email=smoke@test -c user.name=smoke commit -q --allow-empty -m base && git -C "$P" worktree add -q -b own "$W/own" || fail "I5: worktree 준비 실패"
run_at "$W/own" init
[ "$RC" = 0 ] && [ -f "$W/own/.claude/feature/config.sh" ] && [ -z "$(files "$P")" ] || fail "I5: main 이 초기화되지 않은 linked worktree 를 따로 초기화하지 못함(rc $RC)"
feature_before="$(digest "$W/one-feature-f1")"
run_at "$W/one-feature-f1" init
[ "$RC" = 0 ] && grep -qF "[init] 프로젝트: $ONE " "$TMP/out" && [ "$(digest "$W/one-feature-f1")" = "$feature_before" ] && [ "$(files "$ONE" | shasum)" = "$one_before" ] || fail "I5: 피처 worktree 안의 init 이 원본을 보지 않음(rc $RC)"
pass "I5: linked worktree 는 따로 초기화되고 main 의 설정을 가리지 않는다 / 피처 worktree 안의 init 은 원본을 본다"

# ===== I6 =====
unchanged "I6(소스 저장소)" "$SOURCE" init; grep -q '소스 저장소다' "$TMP/out" || fail "I6: 소스 저장소의 거부 사유가 없음"
mkdir -p "$W/plain"; unchanged "I6(git 밖)" "$W/plain" init; grep -q 'git working tree 가 아니다' "$TMP/out" || fail "I6: git 밖의 거부 사유가 없음"
COPY="$W/copy"; git init -q -b main "$COPY" && bash "$PROJECT_SRC/tests/embedded-install.sh" "$COPY" > "$TMP/out" 2>&1 || fail "I6: 프로젝트 사본 준비 실패"
before="$(digest "$COPY")"; run_at "$COPY" init --plan
[ "$RC" = 0 ] && [ "$(digest "$COPY")" = "$before" ] && grep -q '종전 설치를 공용 런타임으로 옮긴다' "$TMP/out" && grep -qF "옮긴다: $COPY/.claude/hooks/feature_native_agent.sh" "$TMP/out" || fail "I6: 종전 설치의 --plan 이 이관 계획을 내지 않았거나 무언가를 바꿈(rc $RC)"
P="$W/foreign"; git init -q "$P"; mkdir -p "$P/.claude/hooks"; echo 'echo mine' > "$P/.claude/hooks/compact_recovery.sh"
unchanged "I6(배포본이 아닌 관리 훅)" "$P" init; grep -q '^ .*/.claude/hooks/compact_recovery.sh$' "$TMP/out" && grep -q -- '--replace-modified' "$TMP/out" || fail "I6: 배포본이 아닌 훅을 알리지 않음"
P="$W/linked-out"; git init -q "$P"; mkdir "$W/elsewhere"; ln -s "$W/elsewhere" "$P/.codex"
unchanged "I6(밖을 가리키는 링크)" "$P" init; grep -q PROJECT_PATH_INVALID "$TMP/out" && [ -z "$(ls -A "$W/elsewhere")" ] || fail "I6: 링크 너머에 썼거나 사유가 없음"
P="$W/args"; git init -q "$P"
for args in "init --bogus" "init . ." "init no-such-dir"; do
  # shellcheck disable=SC2086 # 인자 문자열을 나눈다
  unchanged "I6($args)" "$P" $args
done
before="$(digest "$P")"
(cd "$P" && export FEATURE_SKILL_HOME="$TMP/empty-store" && shared_layout_manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" init) > "$TMP/out" 2>&1; RC=$?
[ "$RC" = 1 ] && grep -q '기본 버전이 없다' "$TMP/out" && [ "$(digest "$P")" = "$before" ] && [ ! -e "$TMP/empty-store" ] || fail "I6: 기본 버전이 없는데 멈추지 않음(rc $RC)"
# 정의를 준비하지 못하면 원인을 알리고 실패한다. 고친 뒤 다시 실행하면 완성된다
P="$W/broken"; git init -q "$P"; mkdir -p "$P/.claude/feature"; { cat "$TEMPLATE/config.sh"; echo 'VALIDATOR_CLI="nope"'; } > "$P/.claude/feature/config.sh"
run_at "$P" init; [ "$RC" = 1 ] && grep -q 'agent 정의를 준비하지 못했다' "$TMP/out" && grep -q 'VALIDATOR_CLI' "$TMP/out" || fail "I6: 잘못된 설정의 원인을 알리며 실패하지 않음(rc $RC)"
cat "$TEMPLATE/config.sh" > "$P/.claude/feature/config.sh"; run_at "$P" init
[ "$RC" = 0 ] && [ -n "$(find "$P/.claude/agents" -name 'feature-worker-*.md')" ] || fail "I6: 고친 뒤의 init 이 완성하지 못함(rc $RC)"
pass "I6: 종전 설치의 계획·소스 저장소·git 밖·남의 훅·밖을 가리키는 링크·기본 버전 없음·잘못된 인자는 아무것도 바꾸지 않고, 정의 준비 실패는 고친 뒤 이어진다"

# ===== S1 =====
: > "$CALLS"
P="$W/healthy"; shared_layout_initialized "$P" TEST_CMD=true LINT_CMD=true > "$TMP/out" 2>&1 || fail "S1: 준비 실패"
store_before="$(digest "$STORE" "$HOME")"
status_is() { # label dir rc layout — 글·JSON 이 같은 배치와 종료 코드를 내고 아무것도 쓰지 않는다. JSON 은 $TMP/json
  local before; before="$(digest "$2")"
  run_at "$2" status --json; cp "$TMP/out" "$TMP/json"
  [ "$RC" = "$3" ] && [ "$(jq -r '.project.layout // "none"' "$TMP/json")" = "$4" ] || fail "S1($1): --json 의 배치·종료 코드가 $4·$3 이 아님(rc $RC)"
  run_at "$2" status
  [ "$RC" = "$3" ] && [ "$(digest "$2")" = "$before" ] && [ "$(digest "$STORE" "$HOME")" = "$store_before" ] || fail "S1($1): 글 출력의 종료 코드가 다르거나 무언가를 썼다(rc $RC)"
  if [ "$3" = 0 ]; then grep -q '^불일치 없음$' "$TMP/out"; else jq -r '.mismatches[]' "$TMP/json" | while IFS= read -r line; do grep -qF -- "  $line" "$TMP/out" || exit 1; done; fi || fail "S1($1): 글과 JSON 의 불일치가 다름"
}
status_is 공용 "$P" 0 shared
jq -e --arg c "$P/.claude/feature/config.sh" '.project.config_file == $c and .project.missing_settings == [] and (.project.delegators | length == 6 and all(.state == "ok")) and .project.registrations == [] and .project.missing_definitions == []' "$TMP/json" >/dev/null || fail "S1: 공용 프로젝트의 사실이 다름"
status_is "초기화되지 않음" "$W/args" 0 uninitialized
status_is "프로젝트 사본" "$COPY" 0 embedded
status_is "git 밖" "$W/plain" 0 none
mkdir -p "$W/args/.agent-work" && echo '{}' > "$W/args/.agent-work/migration.json"
status_is "이관 중단" "$W/args" 2 interrupted; grep -q 'feature-skill init 을 다시 실행한다' "$TMP/out" || fail "S1: 중단된 이관의 다음 행동이 없음"
run_at "$W/one-feature-f1" status --json
jq -e --arg p "$ONE" --arg v "$VB" '.project.path == $p and (.versions[0].bound_by == ["f1"]) and any(.project.features[]; .kind == "worktree" and .feature == "f1" and .version == $v and .installed)' "$TMP/out" >/dev/null \
  || fail "S1: 피처 worktree 안의 status 가 원본과 결속 버전을 알리지 않음"
[ ! -s "$CALLS" ] || fail "S1: status 가 모델·빌드 명령을 부름: $(cat "$CALLS")"
pass "S1: 네 가지 배치와 git 밖을 알리고, 글과 JSON 이 같고, 쓰지 않고, 모델·빌드 명령을 부르지 않는다"

# ===== S2 =====
expect_mismatch() { # label 문구 — $P 의 status 가 exit 2 이고 그 문구의 불일치 하나만 알린다
  run_at "$P" status --json
  [ "$RC" = 2 ] && [ "$(jq '.mismatches | length' "$TMP/out")" = 1 ] && jq -r '.mismatches[]' "$TMP/out" | grep -qF -- "$2" || fail "S2($1): '$2' 하나만 알리며 exit 2 가 아님(rc $RC)"
}
healthy() { run_at "$P" status; [ "$RC" = 0 ] || fail "S2: $1 을 되돌렸는데 불일치가 남음(rc $RC)"; }
CFG="$P/.claude/feature/config.sh"; HOOK="$P/.claude/hooks/feature_native_wake.sh"; SETTINGS="$P/.claude/settings.json"
cp "$CFG" "$TMP/cfg"; cp "$HOOK" "$TMP/hook"; cp "$SETTINGS" "$TMP/settings"
config_fixture_set "$CFG" LINT_CMD CHANGE_ME; expect_mismatch "필수 설정" "CHANGE_ME 다: LINT_CMD ($CFG)"; cat "$TMP/cfg" > "$CFG"
echo 'return 3' >> "$CFG"; expect_mismatch "읽히지 않는 설정" "설정 파일을 평가하지 못했다: $CFG"; cat "$TMP/cfg" > "$CFG"; healthy 설정
mv "$HOOK" "$TMP/held"; expect_mismatch "위임 없음" "위임 파일이 없다: $HOOK"; mv "$TMP/held" "$HOOK"
echo '# 고침' >> "$HOOK"; expect_mismatch "다른 위임" "기본 버전의 것과 다르다: $HOOK"; before="$(digest "$P")"; run_at "$P" init
[ "$RC" = 0 ] && grep -qF "위임 파일의 내용이 이 버전의 것과 다르다: $HOOK" "$TMP/out" && [ "$(digest "$P")" = "$before" ] || fail "S2: 고친 위임 파일을 init 이 덮어썼거나 알리지 않음(rc $RC)"
cat "$TMP/hook" > "$HOOK"
chmod -x "$HOOK"; expect_mismatch "실행 권한" "실행 권한이 없다: $HOOK"; chmod +x "$HOOK"
echo 'echo mine' > "$HOOK"; expect_mismatch "위임이 아닌 훅" "프로젝트 사본의 파일이 있다: $HOOK"; cat "$TMP/hook" > "$HOOK"
mkdir -p "$P/.claude/skills/feature-patch"; echo x > "$P/.claude/skills/feature-patch/SKILL.md"; expect_mismatch "공용 스킬을 가림" "$P/.claude/skills/feature-patch/SKILL.md"
mv "$P/.claude/skills/feature-patch" "$TMP/held-patch"; healthy "위임·스킬 문서"
jq 'del(.hooks.PreCompact)' "$TMP/settings" > "$SETTINGS"; expect_mismatch "등록" "PreCompact 에 precompact.sh 미등록"
jq '.hooks = []' "$TMP/settings" > "$SETTINGS"; expect_mismatch "읽히지 않는 등록" "훅 등록을 읽을 수 없습니다"; cat "$TMP/settings" > "$SETTINGS"
mv "$P/.codex/hooks.json" "$TMP/held-json"; expect_mismatch "등록 파일 없음" "$P/.codex/hooks.json: 파일이 없습니다"; mv "$TMP/held-json" "$P/.codex/hooks.json"; healthy 등록
DEFINITION="$(ls "$P"/.claude/agents/feature-worker-*.md)"
mv "$DEFINITION" "$TMP/definition"; expect_mismatch "정의 없음" "정의가 없거나 내용이 다르다: $DEFINITION"
echo x > "$DEFINITION"; expect_mismatch "다른 정의" "정의가 없거나 내용이 다르다: $DEFINITION"; mv "$TMP/definition" "$DEFINITION"
config_fixture_set "$CFG" WORKER_EFFORT low; run_at "$P" init; run_at "$P" status --json
[ "$RC" = 0 ] && jq -e --arg n "${DEFINITION##*/}" '.project.unused_definitions == [$n]' "$TMP/out" >/dev/null && [ -f "$DEFINITION" ] || fail "S2: 쓰지 않게 된 정의를 알리지 않거나 불일치로 봄(rc $RC)"
cat "$TMP/cfg" > "$CFG"; healthy 정의

shared_layout_feature "$P" f1 "$VERSION" > "$TMP/tree" || fail "S2: 피처 준비 실패"
BINDING="$(cat "$TMP/tree")/.agent-work/runtime.json"; cp "$BINDING" "$TMP/binding"; healthy "결속한 피처"
OTHER="$(printf '%040d' 7)-${VB#*-}"
jq --arg v "$OTHER" '.runtime_id = $v | .commit = ($v | split("-")[0])' "$TMP/binding" > "$BINDING"; expect_mismatch "설치되지 않은 버전" "RUNTIME_VERSION_MISSING"
jq -e --arg v "$OTHER" '.project.features[0] | .version == $v and .installed == false' "$TMP/out" >/dev/null || fail "S2: 설치되지 않은 결속 버전의 사실이 다름"
jq '.manifest_sha256 = "0"' "$TMP/binding" > "$BINDING"; expect_mismatch "다른 manifest" "RUNTIME_VERSION_INVALID"
echo '{' > "$BINDING"; expect_mismatch "깨진 결속" "RUNTIME_BINDING_INVALID"
mv "$BINDING" "$TMP/held-binding"; echo '{}' > "${BINDING%/*}/run-state.json"; expect_mismatch "결속 없음" "RUNTIME_BINDING_MISSING"; cp "$TMP/binding" "$BINDING"; healthy 결속
ARCHIVE="$P/.agent-work/archive/worktree/done/20260101-000000"; mkdir -p "$ARCHIVE"
jq -n --slurpfile b "$TMP/binding" '{status: "FINALIZED", runtime: $b[0]}' > "$ARCHIVE/finalize.json"; run_at "$P" status --json
[ "$RC" = 0 ] && jq -e --arg p "$ARCHIVE" --arg v "$VB" 'any(.project.features[]; .kind == "archive" and .feature == "done" and .path == $p and .version == $v) and (.versions[] | select(.id == $v) | .bound_by == ["done", "f1"])' "$TMP/out" >/dev/null || fail "S2: archive 의 결속 버전을 알리지 않음(rc $RC)"
jq --arg v "$OTHER" '.runtime.runtime_id = $v | .runtime.commit = ($v | split("-")[0])' "$ARCHIVE/finalize.json" > "$TMP/finalize" && cat "$TMP/finalize" > "$ARCHIVE/finalize.json"; expect_mismatch "archive 의 버전 없음" "RUNTIME_VERSION_MISSING: $ARCHIVE"
pass "S2: 설정·위임·등록·정의·결속의 불일치를 각각 exit 2 로 알리고, 쓰지 않는 정의는 알리기만 한다"

# ===== S3 =====
RAN="$TMP/altered-ran"
altered_status() { # version-dir 상대 경로 — 그 파일에 실행 흔적을 남기는 줄을 더하고 status 를 부른 뒤 되돌린다
  cat "$1/$2" > "$TMP/altered"; chmod u+w "$1/$2"
  { head -1 "$TMP/altered"; printf 'touch %q\n' "$RAN"; tail -n +2 "$TMP/altered"; } > "$1/$2"
  before="$(digest "$P" "$STORE")"; run_at "$P" status --json
  [ "$(digest "$P" "$STORE")" = "$before" ] && [ ! -e "$RAN" ] || fail "S3($2): 바뀐 파일이 실행됐거나 무언가를 썼다(rc $RC)"
  cat "$TMP/altered" > "$1/$2"; chmod u-w "$1/$2"
}
for file in scripts/lib/config-defaults.sh scripts/native-agent-bridge.sh scripts/feature-worktree.sh scripts/feature-run.sh; do
  altered_status "$VERSION" "$file"
  # 셋은 손상된 버전, 대조하지 않은 사실, S2 가 남긴 archive 의 설치되지 않은 버전이다
  [ "$RC" = 2 ] && jq -e --arg v "$VB" --arg f "$file" --arg d "$VERSION" --arg a "$ARCHIVE" '.default == $v and (.versions[] | select(.id == $v) | .valid == false) and .project.layout == "shared"
      and (.mismatches | length == 3 and any(startswith("RUNTIME_VERSION_INVALID: \($v): ") and contains(": \($f) ")) and any(startswith("기본 버전이 손상돼") and endswith($d)))
      and any(.project.features[]; .feature == "f1" and .version == $v) and any(.project.features[]; .path == $a)' "$TMP/out" >/dev/null || fail "S3($file): 손상된 기본 버전의 사실이 다름(rc $RC)"
done
for file in scripts/lib/manage/project.sh scripts/lib/release.sh; do   # status 자신이 읽는 모듈
  altered_status "$VERSION" "$file"
  [ "$RC" = 1 ] && grep -q "^\[FAIL\] RUNTIME_VERSION_INVALID: manifest: $VERSION/$file" "$TMP/out" || fail "S3($file): 바뀐 관리 모듈을 알리지 않음(rc $RC)"
done
run_at "$P" update --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" A; [ "$RC" = 0 ] || fail "S3: 버전 A 설치 실패(rc $RC)"
altered_status "$VERSION" scripts/native-agent-bridge.sh   # f1 이 결속된, 기본이 아닌 버전
[ "$RC" = 2 ] && jq -e --arg v "$VB" '.default != $v and any(.mismatches[]; startswith("agent 정의를 대조하지 못했다(런타임 \($v[0:12]))")) and .project.missing_settings == []' "$TMP/out" >/dev/null || fail "S3: 손상된 결속 버전의 사실이 다름(rc $RC)"
run_at "$P" rollback; [ "$RC" = 0 ] && [ "$(readlink "$STORE/current")" = "versions/$VB" ] || fail "S3: B 로 되돌리지 못함(rc $RC)"
run_at "$P" status; [ "$RC" = 2 ] && ! grep -q RUNTIME_VERSION_INVALID "$TMP/out" || fail "S3: 되돌린 버전이 유효하지 않음(rc $RC)"
pass "S3: 손상된 기본 버전·결속 버전을 알리고, 바뀐 파일은 실행하지 않으며 쓰지 않는다"

# ===== E1 =====
P="$W/first"; mkdir -p "$P/.claude/skills/feature/scripts"
cat "$TEMPLATE/script-entry.sh" > "$P/.claude/skills/feature/scripts/parent-usage.sh"; cat "$TEMPLATE/script-entry.sh" > "$P/.claude/skills/feature/scripts/compact-policy.sh"
cat "$TMP/cfg" > "$P/.claude/feature/config.sh"
for name in parent-usage.sh compact-policy.sh; do
  (cd "$P" && bash "$VERSION/scripts/$name" --no-such-option) > "$TMP/want" 2>&1 < /dev/null; want=$?
  (cd "$P" && bash ".claude/skills/feature/scripts/$name" --no-such-option) > "$TMP/out" 2>&1 < /dev/null; RC=$?
  [ "$RC" = "$want" ] && cmp -s "$TMP/out" "$TMP/want" || fail "E1: $name 이 버전의 같은 이름 스크립트와 다르게 끝남(rc $RC / $want)"
done
(cd "$P" && FEATURE_SKILL_HOME="$TMP/empty-store" bash .claude/skills/feature/scripts/parent-usage.sh) > "$TMP/out" 2>&1; RC=$?
[ "$RC" = 1 ] && grep -q '이 기기에 공용 런타임이 없다' "$TMP/out" || fail "E1: 공용 런타임이 없는데 알리지 않음(rc $RC)"
hint="$(bash -c 'source "$1/scripts/lib/paths.sh" && feature_paths_runtime "$1" && runtime_repair_hint' _ "$VERSION")"
case "$hint" in *"feature-skill update ${VB%%-*}") ;; *) fail "E1: 버전 디렉터리의 복구 안내가 그 커밋의 update 가 아님: $hint" ;; esac
pass "E1: 호환 진입점은 같은 이름의 공용 스크립트를 실행하고, 공용 런타임이 없으면 알린다 / 버전의 복구 안내는 그 커밋의 feature-skill update"

# ===== I7 ===== 이전 배포본의 pre_bash_guard.sh(승인 가드 없음) — 등록(matcher)만 맞춘 경우와 훅까지 갱신한 경우
# 소스 저장소에 이전 배포본(main 7814bdb 의 훅)을 한 번 커밋한 뒤 지금 훅으로 되돌린 버전 C 를 설치한다 — C 의 shipped-files.tsv 가 그 이전 배포본을 안다
OLD="$TMP/old-guard.sh"; git -C "$PROJECT_SRC" show 7814bdb:.claude/hooks/pre_bash_guard.sh > "$OLD" || fail "I7: 이전 배포본을 읽지 못함"
NEW_GUARD="$SOURCE/.claude/hooks/pre_bash_guard.sh"; cp "$NEW_GUARD" "$TMP/new-guard.sh"
cp "$OLD" "$NEW_GUARD" && _shared_layout_commit "$SOURCE" C0 "2026-01-04T00:00:00+00:00" && cp "$TMP/new-guard.sh" "$NEW_GUARD" && _shared_layout_commit "$SOURCE" C "2026-01-05T00:00:00+00:00" || fail "I7: 소스 저장소 준비 실패"
shared_layout_manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" C > "$TMP/out" 2>&1 || fail "I7: 버전 C 설치 실패"
VC="$(readlink "$STORE/current")"; VC="${VC##*/}"; TC="$STORE/versions/$VC/templates/project"
grep -q '^# feature-skill-capability: contract-change-approval-v1$' "$TC/pre_bash_guard.sh" || fail "I7: 버전 C 의 배포본에 표식이 없음"
P="$W/old-guard"; git init -q -b main "$P"; run_at "$P" init; [ "$RC" = 0 ] || fail "I7: 첫 init 실패(rc $RC)"
config_fixture_set "$P/.claude/feature/config.sh" TEST_CMD true && config_fixture_set "$P/.claude/feature/config.sh" LINT_CMD true || fail "I7: 설정 fixture 준비 실패"
cp "$OLD" "$P/.claude/hooks/pre_bash_guard.sh"   # 이전 버전 설치의 훅(그 뒤 settings.json 만 새 matcher 로 맞췄다)
guard_cmd() { # 훅 입력 JSON → rc. 설정(settings.json)과 같은 방식 — 등록된 경로를 그대로 실행한다(bash 로 감싸지 않는다: 실행 권한이 없으면 126)
  local rc=0; printf '%s' "$1" | CLAUDE_PROJECT_DIR="$P" "$P/.claude/hooks/pre_bash_guard.sh" > /dev/null 2>&1 || rc=$?; echo "$rc"
}
jq -e '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command] == ["$CLAUDE_PROJECT_DIR/.claude/hooks/pre_bash_guard.sh"]' "$P/.claude/settings.json" >/dev/null || fail "I7 전제: 설정의 훅 명령이 경로 직접 실행이 아님"
apply_in="$(jq -cn --arg d "$P" '{cwd:$d, tool_input:{command:("bash run.sh --feature f --contract-change-apply " + ("a" * 64))}}')"
edit_in="$(jq -cn --arg p "$P/.agent-work/feature-contract.json" '{tool_name:"Edit", tool_input:{file_path:$p}}')"
[ "$(guard_cmd "$apply_in")/$(guard_cmd "$edit_in")" = 0/0 ] || fail "I7 전제: 이전 배포본 훅이 승인 없는 적용·정본 Edit 를 막는다"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q 'pre_bash_guard.sh: 훅 파일에 이 버전의 기능(contract-change-approval-v1)이 없다 .*배포본 그대로였던 이전 버전' \
  || fail "I7: 등록(matcher)만 맞고 훅이 이전 배포본인데 status 가 불일치로 알리지 않음(rc $RC)"
run_at "$P" init --plan
[ "$RC" = 0 ] && grep -qF "갱신한다(배포본 그대로였던 이전 버전): $P/.claude/hooks/pre_bash_guard.sh" "$TMP/out" && cmp -s "$P/.claude/hooks/pre_bash_guard.sh" "$OLD" || fail "I7: --plan 이 갱신을 알리지 않았거나 파일을 바꿈"
run_at "$P" init
[ "$RC" = 0 ] && cmp -s "$P/.claude/hooks/pre_bash_guard.sh" "$TC/pre_bash_guard.sh" && [ -x "$P/.claude/hooks/pre_bash_guard.sh" ] || fail "I7: init 이 이전 배포본 훅을 이 버전으로 갱신하지 않음(rc $RC)"
[ "$(guard_cmd "$apply_in")/$(guard_cmd "$edit_in")" = 2/2 ] || fail "I7: 갱신한 훅이 승인 없는 적용·정본 Edit 를 막지 않음"
run_at "$P" status; [ "$RC" = 0 ] || fail "I7: 훅을 갱신했는데 불일치가 남음(rc $RC)"
# 고친 이전 버전(배포본에 없는 내용)은 바꾸지 않고 병합을 안내한다
{ cat "$OLD"; echo '# 내 규칙'; } > "$P/.claude/hooks/pre_bash_guard.sh"; cp "$P/.claude/hooks/pre_bash_guard.sh" "$TMP/mine.sh"
run_at "$P" init
[ "$RC" = 0 ] && cmp -s "$P/.claude/hooks/pre_bash_guard.sh" "$TMP/mine.sh" && grep -q 'pre_bash_guard.sh 의 훅 파일에 이 버전의 기능(contract-change-approval-v1)이 없다 .*고친 파일이다' "$TMP/out" \
  || fail "I7: 고친 훅을 바꿨거나 병합 안내가 없음(rc $RC)"
run_at "$P" status; [ "$RC" = 2 ] || fail "I7: 고친 이전 훅인데 status 가 불일치를 알리지 않음(rc $RC)"
# 4차 P2-3: 등록이 맞아도 훅 파일이 없거나 실행 권한이 없으면 설정이 실행하지 못한다 — status 가 각각 불일치로 알리고, 복구 뒤 가드가 작동한다
cp "$TC/pre_bash_guard.sh" "$P/.claude/hooks/pre_bash_guard.sh" && chmod 755 "$P/.claude/hooks/pre_bash_guard.sh"
run_at "$P" status; [ "$RC" = 0 ] || fail "I7(P2-3 전제): 배포본 훅인데 불일치(rc $RC)"
chmod 644 "$P/.claude/hooks/pre_bash_guard.sh"
[ "$(guard_cmd "$apply_in")" = 126 ] || fail "I7(P2-3): 실행 권한 없는 훅을 설정 방식으로 실행했는데 126 이 아님"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q 'pre_bash_guard.sh: 훅 파일에 실행 권한이 없다' || fail "I7(P2-3): 실행 권한 없는 훅을 status 가 알리지 않음(rc $RC)"
chmod 755 "$P/.claude/hooks/pre_bash_guard.sh"; mv "$P/.claude/hooks/pre_bash_guard.sh" "$TMP/guard.moved"
[ "$(guard_cmd "$apply_in")" = 127 ] || fail "I7(P2-3): 없는 훅을 설정 방식으로 실행했는데 127 이 아님"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q 'pre_bash_guard.sh: 등록된 훅 파일이 없다' || fail "I7(P2-3): 없는 훅을 status 가 알리지 않음(rc $RC)"
run_at "$P" init
[ "$RC" = 0 ] && cmp -s "$P/.claude/hooks/pre_bash_guard.sh" "$TC/pre_bash_guard.sh" && [ "$(guard_cmd "$apply_in")/$(guard_cmd "$edit_in")" = 2/2 ] \
  || fail "I7(P2-3): init 이 없는 훅을 만들지 않았거나 복구 뒤 가드가 작동하지 않음(rc $RC)"
# 4차 P1-2: .claude/hooks 가 프로젝트 밖(다른 프로젝트와 함께 쓰는 폴더)을 가리키면 이전 배포본이라도 init 이 바꾸지 않고 알린다
SHARED="$TMP/shared-hooks"; mkdir -p "$SHARED" && cp -p "$P"/.claude/hooks/* "$SHARED/" && cp "$OLD" "$SHARED/pre_bash_guard.sh" && chmod 755 "$SHARED/pre_bash_guard.sh"
mv "$P/.claude/hooks" "$TMP/hooks.inside" && ln -s "$SHARED" "$P/.claude/hooks"
shared_before="$(cd "$SHARED" && shasum -a 256 *)"
run_at "$P" init --plan
[ "$RC" = 0 ] && ! grep -q '갱신한다(배포본 그대로였던 이전 버전)' "$TMP/out" && grep -q '프로젝트 밖' "$TMP/out" || fail "I7(P1-2): --plan 이 프로젝트 밖 훅의 갱신을 예고했거나 알리지 않음(rc $RC)"
run_at "$P" init
[ "$RC" = 0 ] && [ "$(cd "$SHARED" && shasum -a 256 *)" = "$shared_before" ] && grep -q '프로젝트 밖' "$TMP/out" || fail "I7(P1-2): init 이 프로젝트 밖 공유 훅을 바꿨거나 알리지 않음(rc $RC)"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q '프로젝트 밖' || fail "I7(P1-2): status 가 프로젝트 밖 이전 훅을 알리지 않음(rc $RC)"
rm "$P/.claude/hooks" && mv "$TMP/hooks.inside" "$P/.claude/hooks"
# 훅 파일 자체가 링크(프로젝트 안)이고 내용이 이전 배포본 — init 은 링크를 바꾸지 않으므로 status 도 "init 이 갱신한다"가 아니라 직접 병합을 안내한다
cp "$OLD" "$TMP/linked-guard.sh" && chmod 755 "$TMP/linked-guard.sh" && mkdir -p "$P/hooks-store" && cp -p "$TMP/linked-guard.sh" "$P/hooks-store/pre_bash_guard.sh"
mv "$P/.claude/hooks/pre_bash_guard.sh" "$TMP/guard.inside" && ln -s ../../hooks-store/pre_bash_guard.sh "$P/.claude/hooks/pre_bash_guard.sh"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q 'pre_bash_guard.sh: .*이 파일은 링크다 — init 은 링크와 그 대상을 바꾸지 않는다' && ! jq -r '.mismatches[]' "$TMP/out" | grep -q 'init 이 이 버전으로 갱신한다' \
  || fail "I7(링크 훅): status 가 init 이 하지 않을 갱신을 안내하거나 링크임을 알리지 않음(rc $RC): $(jq -c .mismatches "$TMP/out")"
run_at "$P" init; [ "$RC" = 0 ] && [ -L "$P/.claude/hooks/pre_bash_guard.sh" ] && cmp -s "$P/hooks-store/pre_bash_guard.sh" "$TMP/linked-guard.sh" || fail "I7(링크 훅): init 이 링크나 그 대상을 바꿈(rc $RC)"
rm "$P/.claude/hooks/pre_bash_guard.sh" && mv "$TMP/guard.inside" "$P/.claude/hooks/pre_bash_guard.sh"
# .claude/hooks 가 프로젝트 밖이고 승인 훅 파일이 없다 — init 은 밖에 만들지 않으므로 status 도 "init 이 만든다"가 아니라 그 사실을 안내한다
SHARED2="$TMP/shared-hooks2"; mkdir -p "$SHARED2" && cp -p "$P"/.claude/hooks/* "$SHARED2/" && rm -f "$SHARED2/pre_bash_guard.sh"
mv "$P/.claude/hooks" "$TMP/hooks.inside" && ln -s "$SHARED2" "$P/.claude/hooks"
run_at "$P" status --json
[ "$RC" = 2 ] && jq -r '.mismatches[]' "$TMP/out" | grep -q 'pre_bash_guard.sh: 등록된 훅 파일이 없다.*프로젝트 밖' && ! jq -r '.mismatches[]' "$TMP/out" | grep -q 'init 이 이 버전의 배포본으로 만든다' \
  || fail "I7(밖 + 없음): status 가 init 이 하지 않을 생성을 안내함(rc $RC): $(jq -c .mismatches "$TMP/out")"
rm "$P/.claude/hooks" && mv "$TMP/hooks.inside" "$P/.claude/hooks"
pass "I7: 이전 배포본 훅 — 등록만 맞춘 상태는 status 가 불일치로 알리고(승인 가드 미작동), init 이 배포본 그대로인 훅만 갱신해 가드가 작동한다. 고친 훅은 그대로 두고 병합을 안내한다. 없는·실행 불가 훅은 status 가 알리고 init 이 만든다. 프로젝트 밖 공유 훅·링크 훅은 바꾸지 않고, status 도 init 이 하지 않을 일을 안내하지 않는다"
