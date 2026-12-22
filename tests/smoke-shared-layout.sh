#!/usr/bin/env bash
# =============================================================
# 스모크: 공용 배치(버전 디렉터리에서 실행) — 경로 확정·설정 계층·버전 manifest·바이너리 재검증. 실제 LLM·CLI 호출 없음(부르면 실패하는 가짜 CLI), 임시 디렉터리
# 파일 경로: tests/smoke-shared-layout.sh
# 사용법: bash tests/run-smokes.sh smoke-shared-layout
#
# 사례:
#   P1. 로더의 경로 값: 원본·하위 디렉터리·설정 없는 linked worktree(main 의 설정)·자기 설정이 있는 worktree·피처 worktree(feature.json / runtime.json)·명시 루트(상대 포함)
#   P2. 러너·하위 루프·단독 명령이 같은 값을 쓴다(설정 파일이 남긴 관측). 실행 전 구간에서 버전 디렉터리의 목록·해시·시각 불변, .runtime-gen-* 없음
#   P3. 잘못된 경로는 모두 exit 1 PROJECT_PATH_INVALID, 저장소·공용 디렉터리 바이트 불변
#   V1. 조립: 같은 입력이면 같은 manifest, 권한 555/444, 설정·specs 제외, 참조 문서 누락은 거부, 검증은 아무것도 쓰지 않는다
#   V2. 결함마다 RUNTIME_VERSION_INVALID 와 첫 검사 이름 — 러너의 여러 모드·직접 시작한 루프·feature-patch·브리지·App Server 도구, 쓰기 없음. 빠지거나 바뀐 검증 모듈도 같고 그 코드는 실행되지 않는다
#   V3. 시작 검증 뒤 바뀐 바이너리는 RUNTIME_ARTIFACT_INVALID 로 멈추고 실행되지 않는다(러너 G0, App Server 사전 검사와 실행 사이)
#   C1. 우선순위: 환경 > 프로젝트 > 버전 기본값, 빈 값은 값이다, 기본값이 없는 선택 설정은 정의되지 않은 채다
#   C2. 필수 설정 누락·빈 값·CHANGE_ME: 이름·프로젝트 설정 파일·버전 템플릿을 알리고 멈춘다. 조회 명령의 예외는 그대로다
#   C3. 새 선택·필수 설정은 그것을 선언한 버전에만 적용된다
#   H1. 범위 확장이 넣을 수 없는 프로젝트 쪽 하네스 경로, 버전 디렉터리의 SKILL.md·references 읽기 분류, 원본 설정의 압축 후보
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_CONFIG_QUERY_ONLY_PID FEATURE_SKILL_HOME FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_PROJECT_DIR WORK_DIR NTFY_TOPIC NTFY_TOKEN \
  CLAUDE_BIN CODEX_BIN MAX_SPEC_ROUNDS MAX_IMPL_ROUNDS MAX_TEST_RETRIES NTFY_URL NTFY_TIMEOUT NTFY_CURL_BIN CORE_RULES_FILE ORCHESTRATOR_AUTO_COMPACT_WINDOW \
  DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT VALIDATOR_PROFILE WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT \
  DESIGNER_SERVICE_TIER VALIDATOR_SERVICE_TIER WORKER_SERVICE_TIER REVIEWER_SERVICE_TIER FIXER_SERVICE_TIER \
  TARGETED_TEST_TIMEOUT_SEC WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-shared-layout-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
export XDG_DATA_HOME="$TMP/xdg"   # FEATURE_SKILL_HOME 을 비운 실행의 감시 등록이 실제 홈의 기본 위치에 남지 않게 한다
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -20 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# 저장소·공용 디렉터리는 전부 $W 아래에 둔다 — 거부 사례마다 $W 전체의 목록·해시·시각이 그대로인지 본다
W="$TMP/world"; STORE="$W/store"; PROJ="$W/proj"; OTHER="$W/other"; BARE="$W/uninitialized"; OUTSIDE="$W/outside"
mkdir -p "$STORE" "$OUTSIDE/nested" "$TMP/bin"
export CALLS="$TMP/calls" PROBE="$TMP/probe"
: > "$CALLS"; : > "$PROBE"
for cli in claude codex; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH"

if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
digest() { # dir → 목록·권한·시각·내용의 해시
  (cd "$1" && { find . -exec stat "${STAT[@]}" {} + ; find . -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort | shasum -a 256)
}

V="$(shared_layout_version "$STORE")" || fail "버전 조립 실패"
SOURCE="$STORE/source-$SHARED_LAYOUT_COMMIT"
RUN="$V/scripts/feature-run.sh"; BRIDGE="$V/scripts/native-agent-bridge.sh"; APP="$V/scripts/codex-app-server.sh"; LOADER="$V/scripts/lib/bootstrap.sh"
ln -s "versions/$(basename "$V")" "$STORE/current"
shared_layout_project "$PROJ" "$V" && shared_layout_project "$OTHER" "$V" || fail "프로젝트 준비 실패"
CFG="$PROJ/.claude/feature/config.sh"
# 설정 파일이 자기를 읽은 프로세스와 그때의 경로를 남긴다 — 운영 코드에 관측 지점을 더하지 않는다. SWAP 은 시작 검증 뒤(설정을 읽는 시점)의 교체를 흉내 낸다
cat >> "$CFG" <<'CONFIG'
if [ -n "${PROBE:-}" ]; then printf '%s|%s|%s|%s|%s\n' "${0##*/}" "$FEATURE_ORIGIN_ROOT" "$PROJECT_ROOT" "$FEATURE_CONFIG_FILE" "$FEATURE_SKILL_DIR" >> "$PROBE"; fi
if [ -n "${SWAP:-}" ]; then eval "$SWAP"; fi
CONFIG
mkdir -p "$PROJ/sub/dir" && echo x > "$PROJ/sub/dir/x.txt"
(cd "$PROJ" && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm probe) || fail "설정 커밋 실패"
git init -q "$BARE"
cp "$CFG" "$TMP/config.good"
reset_config() { cp "$TMP/config.good" "$CFG"; }

# ===== P1 =====
paths_in() { # cwd [env…] → "원본|실행 루트|설정|런타임|배치"
  local cwd="$1"; shift
  (cd "$cwd" && env PROBE= "$@" bash -c 'source "$1" && printf "%s|%s|%s|%s|%s\n" "$FEATURE_ORIGIN_ROOT" "$PROJECT_ROOT" "$FEATURE_CONFIG_FILE" "$FEATURE_SKILL_DIR" "$FEATURE_LAYOUT"' _ "${LOADER_PATH:-$LOADER}") 2>&1
}
expect_paths() { # label got origin execution config
  [ "$2" = "$3|$4|$5|$V|shared" ] || fail "P1($1): 기대 [$3|$4|$5|$V|shared], 결과 [$2]"
}
# 커밋된 설정은 worktree 에도 체크아웃된다 — 설정이 없는 worktree 는 설정을 커밋하지 않는 프로젝트의 모양이다
git -C "$PROJ" worktree add -q -b linked "$W/linked" && rm "$W/linked/.claude/feature/config.sh" && git -C "$PROJ" worktree add -q -b own "$W/own" \
  && git -C "$PROJ" worktree add -q -b fw "$W/fw" || fail "P1: worktree 준비 실패"
mkdir -p "$W/fw/.agent-work" && jq -n --arg s "$PROJ" '{feature:"fw", source_root:$s}' > "$W/fw/.agent-work/feature.json"
expect_paths "원본" "$(paths_in "$PROJ")" "$PROJ" "$PROJ" "$CFG"
expect_paths "하위 디렉터리" "$(paths_in "$PROJ/sub/dir")" "$PROJ" "$PROJ" "$CFG"
expect_paths "설정 없는 worktree" "$(paths_in "$W/linked")" "$W/linked" "$W/linked" "$CFG"
expect_paths "설정 있는 worktree" "$(paths_in "$W/own")" "$W/own" "$W/own" "$W/own/.claude/feature/config.sh"
expect_paths "피처 worktree(feature.json)" "$(paths_in "$W/fw")" "$PROJ" "$W/fw" "$CFG"
expect_paths "명시 루트" "$(paths_in "$OUTSIDE" FEATURE_PROJECT_ROOT="$W/linked" FEATURE_ORIGIN_ROOT="$PROJ")" "$PROJ" "$W/linked" "$CFG"
expect_paths "상대 명시 루트" "$(paths_in "$W" FEATURE_PROJECT_ROOT=fw)" "$PROJ" "$W/fw" "$CFG"
jq -n --arg s "$W/own" '{origin_root:$s}' > "$W/fw/.agent-work/runtime.json"; mv "$W/fw/.agent-work/feature.json" "$TMP/feature.json"
expect_paths "피처 worktree(runtime.json)" "$(paths_in "$W/fw")" "$W/own" "$W/fw" "$W/own/.claude/feature/config.sh"
rm "$W/fw/.agent-work/runtime.json"; mv "$TMP/feature.json" "$W/fw/.agent-work/"
ln -s "$STORE" "$TMP/store-link"
expect_paths "링크를 지난 버전 경로" "$(LOADER_PATH="$TMP/store-link/versions/$(basename "$V")/scripts/lib/bootstrap.sh" paths_in "$PROJ")" "$PROJ" "$PROJ" "$CFG"
pass "P1: 원본·하위 디렉터리·linked worktree(자기 설정 / main 의 설정)·피처 worktree(feature.json / runtime.json)·명시 루트(상대 포함)의 물리 경로 값"

# ===== P2 =====
store_before="$(digest "$V")"
run_in() { # cwd cmd… → RC, 출력 $TMP/out
  local cwd="$1"; shift
  RC=0; (cd "$cwd" && "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
probed() { # label script origin execution — 직전 실행이 그 스크립트에서 남긴 관측이 모두 같은 값인가
  grep -q "^$2|" "$PROBE" || fail "$1: $2 가 프로젝트 설정을 읽지 않음: $(cat "$PROBE")"
  ! grep "^$2|" "$PROBE" | grep -qvxF "$2|$3|$4|$CFG|$V" || fail "$1: $2 의 경로가 [$3|$4|$CFG|$V] 가 아님: $(grep "^$2|" "$PROBE")"
  : > "$PROBE"
}
WT="$W/proj-feature-f1"
run_in "$PROJ/sub/dir" bash "$RUN" --feature f1
[ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" && [ -d "$WT/.agent-work" ] || fail "P2: 새 피처가 DESIGN_MISSING(3)으로 끝나지 않음(rc $RC)"
grep -q "\[SKILL REFERENCE\].*$V/references/phase0-design.md" "$TMP/out" || fail "P2: 참조 문서 안내가 버전의 물리 경로가 아님"
[ "$(jq -r .source_root "$WT/.agent-work/feature.json")" = "$PROJ" ] || fail "P2: feature.json 의 source_root 가 원본이 아님"
probed "P2(원본에서 러너)" feature-run.sh "$PROJ" "$PROJ"
run_in "$WT" bash "$RUN"
[ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" || fail "P2: 피처 worktree 안의 러너가 DESIGN_MISSING 으로 끝나지 않음(rc $RC)"
probed "P2(worktree 안의 러너)" feature-run.sh "$PROJ" "$WT"
run_in "$OUTSIDE" env FEATURE_PROJECT_ROOT="$PROJ" bash "$RUN" --feature f1
[ "$RC" = 3 ] && [ "$(jq -r .worktree "$WT/.agent-work/last-result.json")" = "$WT" ] || fail "P2: 저장소 밖에서 명시 루트로 띄운 러너가 같은 피처를 열지 못함(rc $RC)"
: > "$PROBE"
# 하위 루프: 예산 0 이면 루프가 검증자를 부르기 직전에 멈춘다(모델 0회) — 러너가 넘긴 두 루트를 루프의 관측으로 본다
config_fixture_set "$CFG" FEATURE_MAX_COST_USD 0
contract_fixture_design "$WT" f1 || fail "P2: 설계 초안 준비 실패"
run_in "$PROJ" bash "$RUN" --feature f1
[ "$RC" = 2 ] && grep -q COST_BUDGET "$WT/.agent-work/run-state.json" || fail "P2: 합의 루프가 비용 예산 멈춤(2)으로 끝나지 않음(rc $RC)"
probed "P2(러너가 띄운 루프)" consensus-loop.sh "$PROJ" "$WT"
run_in "$WT" bash "$V/scripts/consensus-loop.sh" design
probed "P2(단독 루프)" consensus-loop.sh "$PROJ" "$WT"
reset_config
for where in "$PROJ" "$WT"; do
  run_in "$where" bash "$BRIDGE" discard nope
  [ "$RC" = 1 ] && grep -q "pending native 요청이 없다: .*프로젝트 루트 $where " "$TMP/out" || fail "P2: 브리지 단독 명령의 프로젝트 루트가 $where 가 아님(rc $RC)"
  probed "P2(브리지)" native-agent-bridge.sh "$PROJ" "$where"
  run_in "$where" bash "$APP" status
  [ "$RC" = 0 ] || fail "P2: App Server status 실패(rc $RC)"
  probed "P2(App Server 도구)" codex-app-server.sh "$PROJ" "$where"
done
config_fixture_set "$CFG" CLAUDE_BACKEND native
run_in "$WT" bash "$BRIDGE" prepare-agents
[ "$RC" = 0 ] && grep -qF "agent 정의 디렉터리: $PROJ/.claude/agents " "$TMP/out" && ls "$PROJ/.claude/agents" | grep -qE "^feature-worker-[0-9a-f]{12}\.md\$" && [ ! -e "$WT/.claude/agents" ] \
  || fail "P2: agent 정의가 원본에 쓰이지 않음(rc $RC)"
reset_config; rm -r "$PROJ/.claude/agents"
run_in "$PROJ" bash "$V/scripts/feature-patch.sh" --list
[ "$RC" = 0 ] && grep -qx '  f1' "$TMP/out" || fail "P2: feature-patch --list 가 피처를 찾지 못함(rc $RC)"
[ "$(digest "$V")" = "$store_before" ] && [ -z "$(find "$STORE" -name '.runtime-gen-*')" ] || fail "P2: 실행이 버전 디렉터리를 바꿨다"
[ ! -s "$CALLS" ] || fail "P2: 모델 CLI 가 불렸다: $(cat "$CALLS")"
pass "P2: 러너·하위 루프·브리지·App Server 도구·feature-patch 가 같은 원본·실행 루트·설정·런타임을 쓰고 버전 디렉터리는 목록·해시·시각 그대로"

# ===== P3 =====
refused() { # label cwd code-regex cmd… — exit 1 + 코드, 아무것도 바뀌지 않음, 모델 호출 없음
  local label="$1" cwd="$2" code="$3" before; shift 3
  before="$(digest "$W")"
  run_in "$cwd" "$@"
  [ "$RC" = 1 ] && grep -qE "^\[FAIL\] $code" "$TMP/out" || fail "$label: exit 1 [$code] 가 아님(rc $RC)"
  [ "$(digest "$W")" = "$before" ] || fail "$label: 거부했는데 저장소나 공용 디렉터리가 바뀌었다"
  [ ! -s "$CALLS" ] || fail "$label: 모델 CLI 가 불렸다: $(cat "$CALLS")"
}
export PROBE=
for tool in "$RUN --feature p3" "$BRIDGE discard x" "$BRIDGE prepare-agents" "$APP status" "$V/scripts/consensus-loop.sh design" "$V/scripts/compact-policy.sh plan"; do
  # shellcheck disable=SC2086 # 도구 문자열을 인자로 나눈다
  refused "P3(저장소 밖: $tool)" "$OUTSIDE/nested" "PROJECT_PATH_INVALID: 현재 디렉터리\($OUTSIDE/nested\)" bash $tool
  # shellcheck disable=SC2086
  refused "P3(설정 없는 저장소: $tool)" "$BARE" "PROJECT_PATH_INVALID: 프로젝트 설정이 없다: $BARE/.claude/feature/config.sh .*feature-skill init" bash $tool
done
refused "P3(working tree 루트가 아닌 명시 루트)" "$PROJ" "PROJECT_PATH_INVALID: FEATURE_PROJECT_ROOT\($PROJ/sub\)" env FEATURE_PROJECT_ROOT="$PROJ/sub" bash "$RUN" --feature p3
refused "P3(없는 명시 루트)" "$PROJ" "PROJECT_PATH_INVALID: FEATURE_ORIGIN_ROOT\($W/none\)" env FEATURE_ORIGIN_ROOT="$W/none" bash "$RUN" --feature p3
refused "P3(다른 저장소의 명시 원본)" "$PROJ" "PROJECT_PATH_INVALID: 작업 트리\($PROJ\)와 원본\($OTHER\)" env FEATURE_ORIGIN_ROOT="$OTHER" bash "$RUN" --feature p3
refused "P3(다른 저장소의 명시 실행 루트)" "$PROJ" "PROJECT_PATH_INVALID: 작업 트리\($OTHER\)와 원본\($PROJ\)" env FEATURE_PROJECT_ROOT="$OTHER" FEATURE_ORIGIN_ROOT="$PROJ" bash "$BRIDGE" discard x
refused "P3(기록과 다른 명시 원본)" "$WT" "PROJECT_PATH_INVALID: $WT/.agent-work/runtime.json 에 기록된 원본\($PROJ\)" env FEATURE_ORIGIN_ROOT="$W/own" bash "$APP" status
refused "P3(다른 원본에서 연 피처)" "$W/own" "PROJECT_PATH_INVALID: $WT/.agent-work/feature.json 에 기록된 원본\($PROJ\)" bash "$RUN" --feature f1
refused "P3(다른 원본의 읽기 전용 모드)" "$W/own" "PROJECT_PATH_INVALID: $WT/.agent-work/feature.json" bash "$RUN" --feature f1 --cost-report
refused "P3(다른 저장소를 가리키는 --worktree)" "$PROJ" "PROJECT_PATH_INVALID: 작업 트리\($OTHER\)와 원본\($PROJ\)" bash "$RUN" --worktree "$OTHER"
refused "P3(피처 worktree 안에서 새 피처)" "$WT" "PROJECT_PATH_INVALID: 새 피처\(--feature p3\)" bash "$RUN" --feature p3
for tool in "feature-run.sh --feature p3" "native-agent-bridge.sh prepare-agents" "codex-app-server.sh status" "consensus-loop.sh design"; do
  # shellcheck disable=SC2086
  refused "P3(current 링크: $tool)" "$PROJ" "PROJECT_PATH_INVALID: 런타임을 current 링크로 시작했다\($STORE/current\).*$V" bash "$STORE/current/scripts/"$tool
done
ln -s "$STORE/current" "$TMP/via-current"
refused "P3(current 를 가리키는 다른 링크)" "$PROJ" "PROJECT_PATH_INVALID: 런타임을 current 링크로" bash "$TMP/via-current/scripts/feature-run.sh" --feature p3
printf 'not json' > "$W/fw/.agent-work/runtime.json"
refused "P3(읽을 수 없는 원본 기록)" "$W/fw" "PROJECT_PATH_INVALID: 원본 기록을 읽을 수 없다: $W/fw/.agent-work/runtime.json" bash "$RUN"
rm "$W/fw/.agent-work/runtime.json"
config_fixture_set "$CFG" WORK_DIR .work && mkdir -p "$W/fw/.work" && jq -n --arg s "$W/own" '{source_root:$s}' > "$W/fw/.work/feature.json"
refused "P3(설정된 WORK_DIR 의 기록)" "$W/fw" "PROJECT_PATH_INVALID: $W/fw/.work/feature.json 에 기록된 원본\($W/own\)" bash "$BRIDGE" discard x
reset_config; rm -r "$W/fw/.work"
pass "P3: 저장소 밖·설정 없음·루트 아님·다른 저장소·기록과 다른 원본·current 링크 → exit 1 PROJECT_PATH_INVALID, 쓰기·모델 호출 없음"

# ===== V1 =====
verify_in_shell() { # version-dir → OK | RELEASE_DETAIL
  bash -c 'for m in paths runtime-artifact release; do source "$1/scripts/lib/$m.sh"; done; if release_verify "$2"; then echo OK; else echo "$RELEASE_DETAIL"; fi' _ "$V" "$1"
}
[ "$(verify_in_shell "$V")" = OK ] && [ "$(verify_in_shell "$V")" = OK ] && [ "$(digest "$V")" = "$store_before" ] || fail "V1: 유효한 버전의 검증이 통과하지 않거나 무언가를 썼다: $(verify_in_shell "$V")"
again="$(shared_layout_version "$TMP/store2" "$SHARED_LAYOUT_COMMIT" "$SOURCE")" && cmp -s "$V/release-manifest.json" "$again/release-manifest.json" || fail "V1: 같은 입력의 manifest 가 바이트 단위로 같지 않음"
modes() { (cd "$V" && find "$@" -exec stat "${STAT[@]}" {} + | awk '{print $2}' | sort -u | paste -sd' ' -); }
[ "$(modes . -type d)" = 555 ] && [ "$(modes scripts/feature-run.sh scripts/codex-app-server.sh scripts/feature-live scripts/hooks hooks bin/feature-contract templates/project/worker_guard.sh)" = 555 ] \
  && [ "$(modes SKILL.md scripts/lib prompts schemas references agents templates/project/config.sh bin/runtime-manifest.json release-manifest.json -type f)" = 444 ] || fail "V1: 권한이 555/444 가 아님"
[ ! -e "$V/config.sh" ] && [ ! -e "$V/specs" ] && [ ! -e "$V/tests" ] && [ -f "$V/templates/shipped-files.tsv" ] && [ -f "$V/templates/feature-patch/SKILL.md" ] \
  && [ "$(ls "$V/hooks" | paste -sd' ' -)" = "compact_recovery.sh feature_continuation_notice.sh feature_native_agent.sh feature_native_wake.sh" ] \
  && [ "$(ls "$V/templates/project" | paste -sd' ' -)" = "config.sh core_rules.md delegator.sh feature_watch_question.sh hooks.json inject_conventions.sh pre_bash_guard.sh script-entry.sh settings.json worker_guard.sh" ] || fail "V1: 버전의 구성이 다름: $(find "$V" -maxdepth 2)"
homes="$(FEATURE_SKILL_HOME= XDG_DATA_HOME= HOME=/h release_home)|$(FEATURE_SKILL_HOME= XDG_DATA_HOME=/x release_home)|$(FEATURE_SKILL_HOME=/s release_home)"
[ "$homes" = "/h/.local/share/feature-skill|/x/feature-skill|/s" ] || fail "V1: 저장소 루트 유도가 다름: $homes"
shared_layout_source "$TMP/no-ref" && rm "$TMP/no-ref/.claude/skills/feature/references/pitfalls.md"
shared_layout_version "$TMP/store3" "$SHARED_LAYOUT_COMMIT" "$TMP/no-ref" > "$TMP/out" 2>&1 && fail "V1: SKILL.md 가 가리키는 문서가 없는데 조립됨"
grep -q 'references: .*references/pitfalls.md' "$TMP/out" || fail "V1: 누락 문서 이름이 없음"
pass "V1: 조립은 재현 가능(같은 manifest), 권한·구성·참조 문서 완전성, 검증은 쓰지 않는다"

# ===== V2 =====
broken() { # label → $B: 새 저장소의 버전 사본(디렉터리만 쓰기 가능 — 파일 권한은 그대로)
  B="$W/broken-$1/versions/$(basename "$V")"
  mkdir -p "$W/broken-$1/versions" && cp -Rp "$V" "$B" && find "$B" -type d -exec chmod 755 {} +
}
rewrite() { # 상대 경로 내용-파일 — 권한을 지키며 내용만 바꾼다
  chmod u+w "$B/$1" && cat "$2" > "$B/$1" && chmod u-w "$B/$1"
}
invalid() { # label check — 러너가 그 검사 이름으로 멈춘다. 디렉터리 권한은 설치된 대로(555) 되돌린 뒤 시험한다
  find "$B" -type d -exec chmod 555 {} +
  refused "V2($1)" "$PROJ" "RUNTIME_VERSION_INVALID: $2" bash "$B/scripts/feature-run.sh" --feature v2
}
broken changed; { cat "$V/prompts/fixer.md"; echo; } > "$TMP/fixer.md"; rewrite prompts/fixer.md "$TMP/fixer.md"; invalid "바뀐 파일" "sha256: prompts/fixer.md"
for mode in "--feature f1 --contract-show" "--feature f1 --cost-report" "--feature f1 --finalize" "--feature f1 --finalize-diagnose" "--feature f1 --contract-impact" "--feature f1 --reapprove"; do
  # shellcheck disable=SC2086
  refused "V2(모드 $mode)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" bash "$B/scripts/feature-run.sh" $mode
done
refused "V2(브리지)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" bash "$B/scripts/native-agent-bridge.sh" discard x
refused "V2(prepare-agents)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" bash "$B/scripts/native-agent-bridge.sh" prepare-agents
refused "V2(App Server 도구)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" bash "$B/scripts/codex-app-server.sh" status
for tool in "consensus-loop.sh design" "consensus-loop.sh impl" "impl-review-loop.sh" "feature-patch.sh --list"; do
  # shellcheck disable=SC2086
  refused "V2($tool)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" bash "$B/scripts/"$tool
done
refused "V2(남의 검증 표식)" "$PROJ" "RUNTIME_VERSION_INVALID: sha256: prompts/fixer.md" env FEATURE_RELEASE_VERIFIED_BY=1 bash "$B/scripts/consensus-loop.sh" design
# 부모가 검증한 루프는 다시 대조하지 않는다 — 저장소 밖이라 그다음 단계인 경로 확정에서 멈춘다
for tool in "consensus-loop.sh design" impl-review-loop.sh; do
  refused "V2(러너가 띄운 $tool)" "$OUTSIDE" "PROJECT_PATH_INVALID: " bash -c 'FEATURE_RELEASE_VERIFIED_BY="$$" bash $1; exit $?' _ "$B/scripts/$tool"
done
for module in paths runtime-artifact release; do
  for defect in changed missing; do
    broken "verifier-$module-$defect"
    if [ "$defect" = missing ]; then mv "$B/scripts/lib/$module.sh" "$TMP/moved-$module.sh"
    else { cat "$V/scripts/lib/$module.sh"; printf 'touch %q\n' "$TMP/verifier-ran"; } > "$TMP/module"; rewrite "scripts/lib/$module.sh" "$TMP/module"; fi
    find "$B" -type d -exec chmod 555 {} +
    for tool in "feature-run.sh --feature v2" "feature-patch.sh --list" "native-agent-bridge.sh discard x" "codex-app-server.sh status" "consensus-loop.sh design" impl-review-loop.sh; do
      # shellcheck disable=SC2086
      refused "V2($module.sh $defect: $tool)" "$PROJ" "RUNTIME_VERSION_INVALID: manifest: .*/scripts/lib/$module.sh" bash "$B/scripts/"$tool
    done
    [ ! -e "$TMP/verifier-ran" ] || fail "V2($module.sh $defect): 바뀐 검증 모듈이 실행됨"
  done
done
broken loader; mv "$B/scripts/lib/bootstrap.sh" "$TMP/moved-bootstrap.sh"; find "$B" -type d -exec chmod 555 {} +
refused "V2(빠진 로더: App Server 도구)" "$PROJ" "RUNTIME_VERSION_INVALID: missing: scripts/lib/bootstrap.sh" bash "$B/scripts/codex-app-server.sh" status
broken missing; rm -f "$B/scripts/lib/telemetry.sh"; invalid "빠진 모듈" "missing: scripts/lib/telemetry.sh"
broken added; echo x > "$B/scripts/extra.sh"; invalid "더해진 파일" "additional: scripts/extra.sh"
broken link; mv "$B/schemas/spec-review.schema.json" "$TMP/linked.json" && ln -s "$TMP/linked.json" "$B/schemas/spec-review.schema.json"; invalid "링크로 바뀐 파일" "regular: schemas/spec-review.schema.json"
broken mode; chmod 644 "$B/SKILL.md"; invalid "다른 권한" "mode: SKILL.md is 644, manifest 444"
broken first; echo x > "$B/zz.md"; rm -f "$B/agents/feature-fixer.md"; chmod 600 "$B/SKILL.md"; invalid "차이가 여럿이면 경로 순 첫 번째" "mode: SKILL.md"
broken binary; { cat "$V/bin/feature-contract"; printf X; } > "$TMP/binary"; rewrite bin/feature-contract "$TMP/binary"; invalid "바뀐 바이너리" "sha256: bin/feature-contract"
broken renamed; mv "$B" "$(dirname "$B")/renamed"; B="$(dirname "$B")/renamed"; invalid "이름이 바뀐 디렉터리" "name: directory renamed"
broken host; jq '.os = "plan9" | .version_id = "\(.commit)-\(.os)-\(.arch)"' "$V/release-manifest.json" > "$TMP/manifest"; rewrite release-manifest.json "$TMP/manifest"; invalid "다른 호스트" "host: built for plan9"
broken garbage; echo '{' > "$TMP/manifest"; rewrite release-manifest.json "$TMP/manifest"; invalid "깨진 manifest" "manifest: "
broken artifact; jq '.generation = 1' "$V/bin/runtime-manifest.json" > "$TMP/runtime-manifest"; rewrite bin/runtime-manifest.json "$TMP/runtime-manifest"
jq --arg sha "$(shasum -a 256 < "$TMP/runtime-manifest" | awk '{print $1}')" '(.files[] | select(.path == "bin/runtime-manifest.json") | .sha256) = $sha' "$V/release-manifest.json" > "$TMP/manifest"
rewrite release-manifest.json "$TMP/manifest"; invalid "맞지 않는 Rust 런타임" "artifact: generation"
broken rootmode; [ "$(verify_in_shell "$B")" = "mode: . is 755, manifest 555" ] || fail "V2(쓸 수 있는 버전 루트): 거부되지 않음: $(verify_in_shell "$B")"
broken submode; chmod 555 "$B"; [ "$(verify_in_shell "$B")" != OK ] || fail "V2(쓸 수 있는 하위 디렉터리): 통과함"
broken extradir; mkdir "$B/emptydir"; find "$B" -type d -exec chmod 555 {} +; [ "$(verify_in_shell "$B")" = "additional: emptydir is not in release-manifest.json" ] || fail "V2(더해진 빈 디렉터리): $(verify_in_shell "$B")"
broken nodirs
for edit in 'del(.directories)' '.directories = []' '.directories[0].mode = null'; do
  jq "$edit" "$V/release-manifest.json" > "$TMP/manifest"; rewrite release-manifest.json "$TMP/manifest"; invalid "디렉터리 목록이 온전하지 않은 manifest: $edit" "manifest: "
done
jq '.directories |= map(select(.path != "schemas"))' "$V/release-manifest.json" > "$TMP/manifest"; rewrite release-manifest.json "$TMP/manifest"; invalid "목록에 없는 디렉터리" "additional: schemas"
jq '.directories += [{path: "zz-empty", mode: "555"}]' "$V/release-manifest.json" > "$TMP/manifest"; rewrite release-manifest.json "$TMP/manifest"; invalid "빠진 디렉터리" "missing: zz-empty"
pass "V2: 변경·누락·추가·링크·권한·이름·호스트·manifest·Rust 런타임 결함 → RUNTIME_VERSION_INVALID 와 첫 검사, 러너의 여러 모드와 단독 명령에서 쓰기 전"

# ===== V3 =====
RAN="$TMP/swapped-ran"
printf '#!/bin/sh\ntouch "%s"\nexit 0\n' "$RAN" > "$TMP/evil"; chmod 555 "$TMP/evil"
broken live; LIVE="$B"; find "$LIVE" -type d -exec chmod 555 {} +
swapped() { # label swap-command check cmd…
  local label="$1" swap="$2" check="$3"; shift 3
  run_in "$PROJ" env SWAP="chmod 755 '$LIVE/bin'; ${swap:-:}; chmod 555 '$LIVE/bin'" "$@"
  [ "$RC" = 1 ] && grep -q "RUNTIME_ARTIFACT_INVALID.*$check" "$TMP/out" || fail "V3($label): RUNTIME_ARTIFACT_INVALID($check)가 아님(rc $RC)"
  [ ! -e "$RAN" ] && [ ! -s "$CALLS" ] || fail "V3($label): 바뀐 바이너리나 모델 CLI 가 실행됨"
  chmod 755 "$LIVE/bin"; cp -fp "$V/bin"/* "$LIVE/bin/"; chmod 555 "$LIVE/bin"
}
for tool in feature-contract feature-codex-app-server; do
  swapped "러너: $tool 교체" "cp -f '$TMP/evil' '$LIVE/bin/$tool'" "sha256: $LIVE/bin/$tool" bash "$LIVE/scripts/feature-run.sh" --feature v3
done
swapped "러너: 실행 권한 제거" "chmod 444 '$LIVE/bin/feature-contract'" "executable: " bash "$LIVE/scripts/feature-run.sh" --feature v3
swapped "App Server 사전 검사" "cp -f '$TMP/evil' '$LIVE/bin/feature-codex-app-server'" "sha256: " bash "$LIVE/scripts/codex-app-server.sh" preflight
# 사전 검사가 부르는 codex 가 도는 동안 바꾼다 — 사전 검사를 통과한 뒤의 실행 직전 대조만 잡을 수 있다
cat > "$TMP/bin/codex-swapping" <<SWAPPING
#!/usr/bin/env bash
case "\$*" in *generate-json-schema*) chmod 755 "$LIVE/bin"; cp -f "$TMP/evil" "$LIVE/bin/feature-codex-app-server"; chmod 555 "$LIVE/bin";; esac
exec node "$PROJECT_SRC/tests/fake-codex-app-server.mjs" "\$@"
SWAPPING
chmod +x "$TMP/bin/codex-swapping"; mkdir -p "$TMP/fake-state"
config_fixture_set "$CFG" CODEX_BIN "$TMP/bin/codex-swapping"
export FAKE_LOG="$TMP/fake.log" FAKE_STATE="$TMP/fake-state"
swapped "App Server 사전 검사 뒤 교체" "" "sha256: .*실행하지 않는다" bash "$LIVE/scripts/codex-app-server.sh" hooks
reset_config
pass "V3: 시작 검증 뒤 교체·실행 권한 제거 → RUNTIME_ARTIFACT_INVALID, 바뀐 바이너리는 실행되지 않음(러너·App Server 도구)"

# ===== C1 =====
OPTIONAL="CLAUDE_BIN CODEX_BIN MAX_SPEC_ROUNDS MAX_IMPL_ROUNDS MAX_TEST_RETRIES NTFY_URL NTFY_TIMEOUT NTFY_CURL_BIN WORK_DIR CORE_RULES_FILE DESIGN_REVISION_MODEL DESIGNER_EFFORT VALIDATOR_MODEL VALIDATOR_EFFORT VALIDATOR_PROFILE WORKER_MODEL WORKER_EFFORT REVIEWER_MODEL REVIEWER_EFFORT FIXER_MODEL FIXER_EFFORT"
drop() { local name; for name in "$@"; do grep -v "^$name=" "$CFG" > "$CFG.tmp"; mv "$CFG.tmp" "$CFG"; done; }
settings() { # names [env…] → NAME=값 줄(정의되지 않았으면 NAME!)
  local names="$1"; shift
  (cd "$PROJ" && env "$@" bash -c 'source "$1" || exit 1; for n in $2; do if [ -n "${!n+x}" ]; then printf "%s=%s\n" "$n" "${!n}"; else printf "%s!\n" "$n"; fi; done' _ "${LOADER_PATH:-$LOADER}" "$names") 2>&1
}
template_values="$(settings "$OPTIONAL")"
# shellcheck disable=SC2086
drop $OPTIONAL
[ "$(settings "$OPTIONAL")" = "$template_values" ] || fail "C1: 줄이 없는 선택 설정이 템플릿 값과 다름: $(settings "$OPTIONAL")"
[ "$(settings "MAX_IMPL_ROUNDS NTFY_TIMEOUT" MAX_IMPL_ROUNDS=4 NTFY_TIMEOUT=)" = "$(printf 'MAX_IMPL_ROUNDS=4\nNTFY_TIMEOUT=')" ] || fail "C1: 환경 값(빈 값 포함)이 기본값보다 우선하지 않음"
printf 'MAX_IMPL_ROUNDS=3\nNTFY_URL=""\nNTFY_TIMEOUT="${NTFY_TIMEOUT:-9}"\n' >> "$CFG"
[ "$(settings "MAX_IMPL_ROUNDS NTFY_URL NTFY_TIMEOUT" NTFY_TIMEOUT=7)" = "$(printf 'MAX_IMPL_ROUNDS=3\nNTFY_URL=\nNTFY_TIMEOUT=7')" ] && [ "$(settings NTFY_TIMEOUT)" = NTFY_TIMEOUT=9 ] \
  || fail "C1: 프로젝트 값·빈 값·\${NAME:-값} 줄의 우선순위가 다름"
reset_config
# 역할별 서비스 등급: 줄이 없으면 빈 기본값, 환경·프로젝트 값은 그대로 — 줄이 없는 로더와 조회가 set -u 로 돈다
TIERS="DESIGNER_SERVICE_TIER VALIDATOR_SERVICE_TIER WORKER_SERVICE_TIER REVIEWER_SERVICE_TIER FIXER_SERVICE_TIER"
# shellcheck disable=SC2086
drop $TIERS
[ "$(settings "$TIERS")" = "$(printf '%s=\n' $TIERS)" ] || fail "C1: 줄이 없는 서비스 등급의 기본값이 빈 값이 아님: $(settings "$TIERS")"
[ "$(settings WORKER_SERVICE_TIER WORKER_SERVICE_TIER=flex)" = WORKER_SERVICE_TIER=flex ] || fail "C1: 환경의 서비스 등급이 기본값에 덮임"
out="$(cd "$PROJ" && bash -uc 'source "$1"; set -u; for r in DESIGNER VALIDATOR WORKER REVIEWER FIXER; do role_service_tier "$r"; done' _ "$LOADER" 2>&1)" && [ -z "$out" ] || fail "C1: 줄이 없는 설정의 등급 조회가 실패하거나 값을 냄: $out"
config_fixture_set "$CFG" WORKER_SERVICE_TIER fast
[ "$(settings "WORKER_SERVICE_TIER FIXER_SERVICE_TIER" WORKER_SERVICE_TIER=flex)" = "$(printf 'WORKER_SERVICE_TIER=fast\nFIXER_SERVICE_TIER=')" ] || fail "C1: 프로젝트의 서비스 등급이 유지되지 않음"
reset_config; drop TARGETED_TEST_TIMEOUT_SEC WORKER_SESSION_ROTATE_INPUT_TOKENS
[ "$(settings "TARGETED_TEST_TIMEOUT_SEC WORKER_SESSION_ROTATE_INPUT_TOKENS")" = "$(printf 'TARGETED_TEST_TIMEOUT_SEC!\nWORKER_SESSION_ROTATE_INPUT_TOKENS!')" ] || fail "C1: 런타임이 부재를 해석하는 설정에 값이 생김"
source_json="$(cd "$PROJ" && bash -c 'source "$1"; rotate_settings_source_json' _ "$LOADER")"
jq -e --arg f "$CFG" '.config_file == $f and .settings.WORKER_SESSION_ROTATE_INPUT_TOKENS == {value:null, source:"default"} and .settings.WORKER_SESSION_ROTATE_CONTEXT_RATIO.source == "config"' <<< "$source_json" >/dev/null \
  || fail "C1: 세션 교체 설정의 출처가 다름: $source_json"
reset_config
pass "C1: 환경 > 프로젝트 > 버전 기본값, 빈 값 유지, 부재에 뜻이 있는 설정은 정의하지 않음, 출처 기록 그대로"

# ===== C2 =====
missing_setting() { # label names…
  local label="$1"; shift
  refused "C2($label)" "$PROJ" "필수 설정이 없거나 비었거나 CHANGE_ME 다: $* — 프로젝트 설정 $CFG .*$V/templates/project/config.sh" bash "$RUN" --feature c2
}
drop TEST_CMD; missing_setting "빠진 줄" TEST_CMD; reset_config
config_fixture_set "$CFG" REVIEWER_EFFORT ""; config_fixture_set "$CFG" LINT_CMD CHANGE_ME; missing_setting "빈 값과 CHANGE_ME" REVIEWER_EFFORT LINT_CMD
config_fixture_set "$CFG" REVIEWER_EFFORT high; run_in "$PROJ" bash "$APP" status; [ "$RC" = 0 ] || fail "C2: 조회 명령이 LINT_CMD 의 CHANGE_ME 에 막힘(rc $RC)"
refused "C2(상태를 바꾸는 단독 명령)" "$PROJ" "필수 설정이 .*: LINT_CMD " bash "$BRIDGE" discard x
config_fixture_set "$CFG" LINT_CMD "run lint:"; run_in "$PROJ" bash "$APP" status; [ "$RC" = 0 ] || fail "C2: 콜론으로 끝나는 값이 빈 값으로 판정됨"
reset_config
pass "C2: 필수 설정 누락·빈 값·CHANGE_ME → 이름·프로젝트 설정 파일·버전 템플릿을 알리고 쓰기 전에 멈춤, 조회 명령 예외 유지"

# ===== C3 =====
shared_layout_source "$TMP/source-b" || fail "C3: 소스 준비 실패"
defaults_b="$TMP/source-b/.claude/skills/feature/scripts/lib/config-defaults.sh"
awk '/^FEATURE_CONFIG_REQUIRED="/ { sub(/="/, "=\"NEW_REQUIRED ") } { print } /^feature_config_defaults_apply\(\)/ { print "  [ -n \"${NEW_OPTIONAL+x}\" ] || NEW_OPTIONAL=from-b" }' "$defaults_b" > "$TMP/defaults-b" \
  && cat "$TMP/defaults-b" > "$defaults_b"
VB="$(shared_layout_version "$STORE" 2222222222222222222222222222222222222222 "$TMP/source-b")" || fail "C3: 두 번째 버전 조립 실패"
refused "C3(새 필수 설정)" "$PROJ" "필수 설정이 .*: NEW_REQUIRED — 프로젝트 설정 $CFG .*$VB/templates/project/config.sh" bash "$VB/scripts/feature-run.sh" --feature c3
run_in "$PROJ" bash "$RUN" --feature f1 --contract-show
[ "$RC" = 0 ] && [ "$(settings NEW_OPTIONAL)" = "NEW_OPTIONAL!" ] || fail "C3: 새 설정이 이전 버전의 실행을 바꿨다(rc $RC)"
echo 'NEW_REQUIRED="set"' >> "$CFG"
[ "$(LOADER_PATH="$VB/scripts/lib/bootstrap.sh" settings "NEW_OPTIONAL NEW_REQUIRED")" = "$(printf 'NEW_OPTIONAL=from-b\nNEW_REQUIRED=set')" ] || fail "C3: 새 버전의 선택 설정 기본값이 적용되지 않음"
reset_config
pass "C3: 새 필수 설정은 그것을 선언한 버전만 멈추고, 새 선택 설정은 그 버전의 기본값을 쓴다 — 이전 버전은 그대로"

# ===== H1 =====
harness="$(cd "$PROJ" && bash -c 'source "$1"
  for p in .claude/feature/config.sh .claude/feature .claude/skills/feature/scripts/x.sh .claude/skills/feature-patch/SKILL.md .claude/hooks/x.sh .claude/settings.json .codex/hooks.json .agent-work/x; do
    _doc_gap_ext_harness_path "$p" || echo "allowed $p"; done
  for p in .claude/skills/other/SKILL.md .claude/features/x .claude/skills/feature-x/a src/a.sh; do ! _doc_gap_ext_harness_path "$p" || echo "refused $p"; done' _ "$LOADER")"
[ -z "$harness" ] || fail "H1: 하네스 경로 판정이 다름: $harness"
read_row() { # path → 그 파일을 Read 한 요청의 reference_reads
  jq -nc --arg p "$1" '{type:"assistant", isSidechain:false, sessionId:"s", timestamp:"2026-01-01T00:00:00Z", requestId:"r1",
    message:{id:"m1", model:"claude-opus-5-5", role:"assistant", content:[{type:"tool_use", id:"t1", name:"Read", input:{file_path:$p}}], usage:{input_tokens:1, output_tokens:1}}}' > "$TMP/transcript.jsonl"
  (cd "$PROJ" && bash -c 'source "$1"; parent_usage_rows "$2" s <(echo "{\"features\":[],\"dispatch\":{}}")' _ "$LOADER" "$TMP/transcript.jsonl") | jq -c '.reference_reads'
}
reads="$(read_row "$V/SKILL.md")|$(read_row "$V/references/impl-docs.md")|$(read_row "$V/prompts/fixer.md")|$(read_row "$PROJ/versions/notes/SKILL.md")|$(read_row "$PROJ/.claude/skills/feature/SKILL.md")"
[ "$reads" = '["SKILL.md"]|["references/impl-docs.md"]|[]|[]|["SKILL.md"]' ] || fail "H1: 참조 문서 읽기 분류가 다름: $reads"
config_fixture_set "$CFG" ORCHESTRATOR_AUTO_COMPACT_WINDOW 150000
run_in "$WT" env CLAUDE_BIN=false bash "$V/scripts/compact-policy.sh" status
[ "$RC" = 0 ] && grep -q '후보 — 적용하지 않는다): 150000' "$TMP/out" || fail "H1: 압축 후보를 원본의 설정에서 읽지 않음(rc $RC)"
reset_config
[ "$(digest "$V")" = "$store_before" ] || fail "H1: 사례 전체를 지나며 버전 디렉터리가 바뀌었다"
[ ! -s "$CALLS" ] || fail "모델 CLI 가 불렸다: $(cat "$CALLS")"
pass "H1: 프로젝트 쪽 하네스 경로 거부, 버전 디렉터리의 문서 읽기 분류, 압축 후보는 확정한 설정 파일에서"

echo "[SMOKE OK] shared layout"
