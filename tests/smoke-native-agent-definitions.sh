#!/usr/bin/env bash
# =============================================================
# native Agent 정의 사전 준비 · 등록 증거 게이트 스모크 (모델 호출 0회 — mock CLI, 가짜 "메인 Claude Code" 프로세스)
# 실제 Claude Code 는 부르지 않는다. 메인 프로세스는 sleep 프로세스로 흉내 내고(CLAUDE_PID), 정의 파일의 수정 시각을 앞당겨
# "그 프로세스가 시작할 때 이미 있던 정의"를 만든다(세션 재시작의 흉내).
#   P1~P6  prepare-agents 단독 명령: native 역할만 쓴다 · 멱등 · 관리 표식 없는 파일 보존(옛 표식은 관리 파일) · legacy_cli 무기록 · 설정 가드 예외의 범위 · 러너와 같은 정의(재기록 없음)
#   G1~G6  요청 발행 직전 게이트(native_prepare): 등록 증거 있음 → 발행(42) / 프로세스보다 새 정의·이번 실행이 쓴 정의 → 요청 없이 43(NATIVE_AGENT_RESTART_REQUIRED) /
#          CLAUDE_PID 없음·죽은 pid·형식 오류 → 판정하지 않고 종전대로 발행
#   F1~F4  피처 시작 일괄 준비(native_definitions_preflight): 등록됨 → 통과 / 새로 쓴 정의 → 멈춤 / PREPARED 요청은 그 정의만 확인 / DISPATCHED 이후는 쓰지도 멈추지도 않음
#   L1     합의 루프 단독 실행(feature-run.sh 없음): 남은 PREPARED 요청의 정의가 메인 프로세스보다 새것이면 다시 안내하지 않고 43, 재시작 뒤 같은 요청을 안내
#   D1~D3  PREPARED 요청의 정의 파일이 없거나 요청 발행 때와 내용이 다르면 CLAUDE_PID 와 무관하게 dispatch 전에 43 · 발행 때 설정의 prepare-agents 로 복구 → 재시작 뒤 통과
#   R1~R2  실제 feature-run.sh: 유료 호출(Codex 검증자) 전에 NEED_USER NATIVE_AGENT_RESTART_REQUIRED, "재시작" 뒤 같은 명령은 게이트를 지나 검증자를 부른다
#   N1~N6  공용 배치의 정의 이름(feature-<역할>-<내용 해시>): 같은 내용의 다른 버전은 파일·재시작 없음 / 템플릿·모델 변경은 새 파일과 요청 전 중단, 옛 파일 불변 /
#          확인과 게시 사이에 다른 실행이 만든 파일은 같은 내용이면 그대로 쓰고 다르면 거부 · 동시 생성은 한 번 /
#          같은 이름의 사용자 파일·표식은 있지만 내용이 다른 파일은 거부하고 그대로 둔다 / 요청은 등록 이름과 해시를 싣는다. 프로젝트 사본(P~R)은 고정 이름 그대로다
#   T1~T11 고정 시각 회귀 [모의 입력]: 정의 파일에는 실제 수정 시각(나노초)을 심고, 프로세스 시작은 이 셸 안의 수집 함수 재정의 또는 사본 런타임의 대역(times 의 start 줄만 바꾼다)으로 준다 —
#          실행 속도·sleep 에 판정이 좌우되지 않는다. T10 [실환경]: macOS 에서만 실제 자식 프로세스와 임시 파일로 정밀 조회를 확인한다(다른 OS 는 [SMOKE SKIP])
# Claude Code 의 실제 등록 동작(세션 도중 만든 정의의 감지 여부)은 이 스모크가 검증하지 않는다 — 게이트는 그 동작에 기대지 않는 대리 증거다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-native-defs-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
TMP="$(cd "$TMP" && pwd)"   # TMPDIR 끝의 '/' 로 생기는 '//' 를 없앤다 — 로더는 cd·pwd 로 정한 경로를 보고한다
FAKE_PID=""; CHILD=""
cleanup() { [ -z "$FAKE_PID" ] || kill "$FAKE_PID" 2>/dev/null; [ -z "$CHILD" ] || kill "$CHILD" 2>/dev/null; chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/last.log" ] || sed -n '1,40p' "$TMP/last.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
# 이 세션의 메인 Claude Code pid(CLAUDE_PID)를 물려받지 않는다 — 사례마다 명시한다
unset CLAUDE_PID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_NATIVE_AGENTS_DIR FEATURE_CONFIG_QUERY_ONLY_PID
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$TMP/repo/.claude/hooks/" || fail "훅 복사 실패"
SK="$TMP/repo/.claude/skills/feature"
CFG="$SK/config.sh"; LOADER="$SK/scripts/lib/bootstrap.sh"; BRIDGE="$SK/scripts/native-agent-bridge.sh"
AGENTS="$TMP/repo/.claude/agents"
export CLI_LOG="$TMP/cli.log"; : > "$CLI_LOG"
cat > "$TMP/bin/claude" <<'EOS'
#!/usr/bin/env bash
echo "claude $*" >> "$CLI_LOG"; exit 9
EOS
cat > "$TMP/bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done
echo "codex" >> "$CLI_LOG"
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
[ -z "$out" ] || printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"
EOS
chmod +x "$TMP/bin/claude" "$TMP/bin/codex"
setcfg() { local e; for e in "$@"; do sed -i.bak "$e" "$CFG" && rm -f "$CFG.bak" || fail "config 수정 실패: $e"; done; }
setcfg "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|" "s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|" "s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|" \
  's|^TEST_CMD=.*|TEST_CMD="true"|' 's|^LINT_CMD=.*|LINT_CMD="true"|' 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="native"|' \
  's|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL="claude-fable-5-2"|' 's|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL="claude-opus-5-5"|' 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="medium"|' \
  's|^WORKER_MODEL=.*|WORKER_MODEL="claude-opus-5-5"|' 's|^REVIEWER_MODEL=.*|REVIEWER_MODEL="gpt-5.6-sol"|' 's|^FIXER_MODEL=.*|FIXER_MODEL="claude-sonnet-5-5"|' \
  's|^VALIDATOR_PROFILE=.*|VALIDATOR_PROFILE="none"|'
export MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SK/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base" > src/a.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
# 계약 정본: 공용 fixture 의 DESIGN 계약(합의 루프 단독 실행 L1·러너 R1~R2 의 design 단계 입력)
source "$PROJECT_SRC/tests/contract-fixture.sh"
printf '{"feature":"smoke-native-defs"}\n' > .agent-work/feature.json
export CONTRACT_FEATURE_ID=smoke-native-defs
contract_fixture_design "$TMP/repo" smoke-native-defs && contract_fixture_accept "$TMP/repo" smoke-native-defs || fail "픽스처: 계약 정본 수용 실패"
ND="$TMP/repo/.agent-work/native-agent"
SCHEMA=".claude/skills/feature/schemas/spec-review.schema.json"
NATIVE_DEFS="feature-designer.md feature-validator.md feature-worker.md feature-fixer.md"   # REVIEWER 는 gpt(codex) — 정의를 쓰지 않는다

RC=0
# 정의 파일의 수정 시각: age = 한 시간 전(그 프로세스가 시작할 때 이미 있었다), freshen = 지금
age() { python3 -c 'import os,sys,time; t=time.time()-3600; [os.utime(p,(t,t)) for p in sys.argv[1:]]' "$@" || fail "수정 시각 조정 실패: $*"; }
freshen() { python3 -c 'import os,sys,time; t=time.time(); [os.utime(p,(t,t)) for p in sys.argv[1:]]' "$@" || fail "수정 시각 조정 실패: $*"; }
age_all() { local f; for f in $NATIVE_DEFS; do age "$AGENTS/$f"; done; }
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
mtimes() { local f; for f in $NATIVE_DEFS; do printf '%s ' "$(mtime "$AGENTS/$f")"; done; }
prep() { RC=0; bash "$BRIDGE" prepare-agents > "$TMP/last.log" 2>&1 || RC=$?; }
role_ro() { # key label  [env 는 호출자가 앞에 붙인다]
  RC=0; ( set -e; source "$LOADER"; run_readonly_json_role VALIDATOR "$1" "$2" "$SCHEMA" "$TMP/out.json" "smoke prompt for $2" "" ) > "$TMP/last.log" 2>&1 || RC=$?
}
pf() { RC=0; ( set -e; source "$LOADER"; native_definitions_preflight ) > "$TMP/last.log" 2>&1 || RC=$?; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_count() { ls "$ND/requests"/*.json 2>/dev/null | wc -l | tr -d ' '; }
reset_native() { rm -rf "$ND" .agent-work/.session-* .agent-work/usage.jsonl; }
rejection_code() { cut -d: -f1 "$ND/last-rejection.txt" 2>/dev/null; }
# 고정 시각 [모의 입력]: 한 날짜(지역 시각 2026-03-14 12:48:50 = S0)를 기준으로 정의 파일의 수정 시각을 나노초로 심는다.
# 프로세스 시작은 이 셸 안의 호출이면 수집 함수(native_claude_start_collect)를 다시 정의하고, 별도 프로세스(러너·공용 배치)면 사본의 런타임을 대역으로 바꾼다.
# 두 방법 모두 CLAUDE_PID 의 숫자·ps 확인 뒤에만 닿는다 — 빈·형식 오류·죽은 pid 는 그대로 판정 없음이다.
source "$PROJECT_SRC/tests/runtime-fixture.sh"
S0="$(python3 -c 'import time; print(int(time.mktime((2026, 3, 14, 12, 48, 50, 0, 0, -1))))')" || fail "고정 날짜 계산 실패"
ts() { date -d "@$1" '+%F %T' 2>/dev/null || date -r "$1" '+%F %T'; }
set_ns() { python3 -c 'import os,sys; n=int(sys.argv[1]); [os.utime(p, ns=(n, n)) for p in sys.argv[2:]]' "$@" || fail "수정 시각 조정 실패: $*"; }
mtime_ns() { python3 -c 'import os,sys; print(" ".join(str(os.stat(p).st_mtime_ns) for p in sys.argv[1:]))' "$@"; }
role_fix() { # key label — FIX_START('precise <us>'|'coarse <s>')를 시작 시각으로 판정한다(CLAUDE_PID 는 호출자가 붙인다)
  RC=0; ( set -e; source "$LOADER"; native_claude_start_collect() { printf '%s' "$FIX_START"; }
    run_readonly_json_role VALIDATOR "$1" "$2" "$SCHEMA" "$TMP/out.json" "smoke prompt for $2" "" ) > "$TMP/last.log" 2>&1 || RC=$?
}
pf_fix() { RC=0; ( set -e; source "$LOADER"; native_claude_start_collect() { printf '%s' "$FIX_START"; }; native_definitions_preflight ) > "$TMP/last.log" 2>&1 || RC=$?; }
STANDIN_ANSWER="$TMP/standin-answer"
standin_bin() { # dest — 실제 런타임 + feature-contract 대역(times 답의 start 줄만 $STANDIN_ANSWER 로 바꾼다), manifest 는 대역의 sha256·크기로 다시 쓴다
  local real="$FEATURE_SMOKE_RUNTIME_DIR/feature-contract"
  mkdir -p "$1" && cp -p "$FEATURE_SMOKE_RUNTIME_DIR/feature-codex-app-server" "$FEATURE_SMOKE_RUNTIME_DIR/feature-watch" "$1/" || return 1
  cat > "$1/feature-contract" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = times ] && [ -f "$STANDIN_ANSWER" ]; then
  out="\$("$real" "\$@")"; rc=\$?
  printf '%s\n' "\$out" | awk -v a="\$(cat "$STANDIN_ANSWER")" '/^start\t/ { print a; next } { print }'
  exit "\$rc"
fi
exec "$real" "\$@"
EOS
  chmod 755 "$1/feature-contract" || return 1
  jq --arg sha "$(_runtime_artifact_sha256 "$1/feature-contract")" --argjson size "$(wc -c < "$1/feature-contract" | tr -d ' ')" \
    '.binaries["feature-contract"] = {sha256: $sha, size: $size}' "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json" > "$1/runtime-manifest.json"
}
standin_bin "$TMP/standin" || fail "대역 런타임 준비 실패"
standin_answer() { printf 'start\t%s\t%s\n' "$1" "$2" > "$STANDIN_ANSWER"; }   # sec usec
standin_on() { mv "$SK/bin" "$TMP/sk-bin.real" && cp -R "$TMP/standin" "$SK/bin" || fail "대역 런타임 설치 실패"; }
standin_off() { mv "$SK/bin" "$TMP/sk-bin.standin-$RANDOM" && mv "$TMP/sk-bin.real" "$SK/bin" || fail "실제 런타임 복원 실패"; }

# ---------- P1~P6: prepare-agents ----------
prep
[ "$RC" = 0 ] || fail "P1: prepare-agents rc=$RC"
for f in $NATIVE_DEFS; do
  [ -f "$AGENTS/$f" ] || fail "P1: $f 를 만들지 않음"
  grep -Fq 'managed-by: feature-skill native-agent' "$AGENTS/$f" || fail "P1: $f 에 관리 표식 없음"
done
[ ! -e "$AGENTS/feature-reviewer.md" ] || fail "P1: codex 로 라우팅되는 REVIEWER 의 정의를 썼다"
grep -q '^model: claude-fable-5-2$' "$AGENTS/feature-designer.md" && grep -q '^model: claude-sonnet-5-5$' "$AGENTS/feature-fixer.md" && grep -q '^effort: high$' "$AGENTS/feature-fixer.md" \
  || fail "P1: 정의의 model·effort 가 config.sh 값이 아님"
[ "$(grep -c ': created$' "$TMP/last.log")" = 4 ] || fail "P1: created 보고가 4줄이 아님"
grep -q 'REVIEWER gpt-5.6-sol → codex_cli: native 가 아니다' "$TMP/last.log" || fail "P1: native 아닌 역할의 보고 없음"
grep -q '^\[ACTION\] 이 프로젝트에서 이미 열려 있는 Claude Code 세션은' "$TMP/last.log" || fail "P1: CLAUDE_PID 없이 정의를 썼는데 재시작 안내가 없음"
pass "P1: native 로 라우팅되는 역할(4개)만 config.sh 의 model·effort 로 정의를 쓰고, codex 역할은 건너뛰며, 열려 있는 세션의 재시작을 안내한다"

before="$(mtimes)"
prep
[ "$RC" = 0 ] && [ "$(grep -c ': unchanged$' "$TMP/last.log")" = 4 ] && [ "$(mtimes)" = "$before" ] || fail "P2: 재실행이 멱등이 아님(rc=$RC)"
grep -q '이번에 새로 쓰거나 고친 정의 0개' "$TMP/last.log" && ! grep -q '^\[ACTION\]' "$TMP/last.log" || fail "P2: 바뀐 것 없는 재실행이 재시작을 안내함"
pass "P2: 재실행은 파일을 다시 쓰지 않는다(4개 unchanged, 수정 시각 불변, 재시작 안내 없음)"

cp "$AGENTS/feature-fixer.md" "$TMP/fixer.saved"
printf -- '---\nname: feature-fixer\ndescription: user file\n---\nmine\n' > "$AGENTS/feature-fixer.md"
cp "$AGENTS/feature-fixer.md" "$TMP/fixer.user"
prep
[ "$RC" = 1 ] || fail "P3: 관리 표식 없는 파일이 있는데 rc=$RC"
cmp -s "$AGENTS/feature-fixer.md" "$TMP/fixer.user" || fail "P3: 사용자 파일을 덮어썼다"
grep -q NATIVE_AGENT_DEFINITION_CONFLICT "$TMP/last.log" && grep -q 'FIXER claude-sonnet-5-5 / effort high: 실패' "$TMP/last.log" || fail "P3: 충돌 보고 없음"
grep -q 'WORKER claude-opus-5-5 / effort medium → .*: unchanged$' "$TMP/last.log" || fail "P3: 한 역할의 실패가 나머지 처리를 멈췄다"
cp "$TMP/fixer.saved" "$AGENTS/feature-fixer.md"; prep
[ "$RC" = 0 ] || fail "P3: 복구 뒤 rc=$RC"
pass "P3: 관리 표식 없는 같은 이름의 파일은 덮어쓰지 않고 rc 1(나머지 역할은 계속 처리)"

# 옛 설치본(표식 문구가 한국어이던 때)의 정의 — 공통 접두가 있으면 관리 파일로 보고 새 표식으로 다시 쓴다
sed '2s|^# managed-by: feature-skill native-agent.*$|# managed-by: feature-skill native-agent — 직접 고치지 않는다(config.sh 의 모델·effort 로 러너가 다시 쓴다)|' "$TMP/fixer.saved" > "$AGENTS/feature-fixer.md"
grep -q '직접 고치지 않는다' "$AGENTS/feature-fixer.md" || fail "P3b: 옛 표식 정의 준비 실패"
prep
[ "$RC" = 0 ] && cmp -s "$AGENTS/feature-fixer.md" "$TMP/fixer.saved" && grep -q 'FIXER claude-sonnet-5-5 / effort high → .*: updated$' "$TMP/last.log" \
  || fail "P3b: 옛 한국어 표식 정의를 관리 파일로 다시 쓰지 않음(rc=$RC)"
! grep -q NATIVE_AGENT_DEFINITION_CONFLICT "$TMP/last.log" || fail "P3b: 옛 표식 정의를 CONFLICT 로 거부했다"
pass "P3b: 옛 한국어 표식 정의는 공통 접두로 관리 파일로 보고 새 표식으로 다시 쓴다(접두 없는 파일은 P3 대로 CONFLICT)"

setcfg 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|'
RC=0; FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-legacy" bash "$BRIDGE" prepare-agents > "$TMP/last.log" 2>&1 || RC=$?
setcfg 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="native"|'
[ "$RC" = 0 ] && grep -q 'native 로 라우팅되는 역할이 없다 — 아무것도 쓰지 않았다' "$TMP/last.log" && [ ! -e "$TMP/agents-legacy" ] || fail "P4: legacy_cli 에서 rc=$RC 또는 정의를 썼다"
pass "P4: CLAUDE_BACKEND=legacy_cli 면 아무것도 쓰지 않는다"

setcfg 's|^TEST_CMD=.*|TEST_CMD="CHANGE_ME"|' 's|^LINT_CMD=.*|LINT_CMD="CHANGE_ME"|'
prep; [ "$RC" = 0 ] || fail "P5: TEST_CMD/LINT_CMD 가 CHANGE_ME 인 설치 직후에 prepare-agents rc=$RC"
RC=0; ( cd "$SK/scripts" && bash native-agent-bridge.sh prepare-agents ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] || fail "P5: 상대 경로 실행(절대 경로 재실행)이 설정 가드 예외를 얻지 못함 rc=$RC"
RC=0; bash -c 'FEATURE_CONFIG_QUERY_ONLY_PID=$$; source "$1"' _ "$LOADER" > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" != 0 ] && grep -q CHANGE_ME "$TMP/last.log" || fail "P5: 다른 스크립트가 표식만으로 CHANGE_ME 가드를 넘었다"
# BASH_ENV 로 표식을 '자기 pid' 로 심어도(가드의 두 조건 중 하나를 위조) discard 는 표식을 지우고 들어가므로 CHANGE_ME 에서 멈춰야 한다
printf 'FEATURE_CONFIG_QUERY_ONLY_PID=$$\n' > "$TMP/bashenv"
RC=0; ( cd "$TMP/repo" && BASH_ENV="$TMP/bashenv" bash "$BRIDGE" discard native-x ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" != 0 ] && grep -q CHANGE_ME "$TMP/last.log" || fail "P5: discard 가 설정 가드 예외를 얻었다"
setcfg 's|^WORKER_MODEL=.*|WORKER_MODEL="CHANGE_ME"|'
prep; [ "$RC" = 1 ] && grep -q CHANGE_ME "$TMP/last.log" || fail "P5: 모델이 CHANGE_ME 인데 prepare-agents rc=$RC"
setcfg 's|^WORKER_MODEL=.*|WORKER_MODEL="claude-opus-5-5"|' 's|^TEST_CMD=.*|TEST_CMD="true"|' 's|^LINT_CMD=.*|LINT_CMD="true"|'
pass "P5: prepare-agents 는 TEST_CMD/LINT_CMD 의 CHANGE_ME 만 넘어간다(상대 경로 실행 포함) — 모델 CHANGE_ME·다른 스크립트·discard 는 그대로 거부"

out="$( ( source "$LOADER"; native_definition_ensure WORKER claude-opus-5-5 medium; printf '%s|%s|%s' "$NATIVE_DEF_WRITTEN" "$NATIVE_DEF_SHA" "$NATIVE_DEF_PATH" ) 2>&1 )"
[ "${out%%|*}" = "" ] || fail "P6: prepare-agents 가 쓴 정의를 러너의 ensure 가 다시 썼다: $out"
sha="$(shasum -a 256 "$AGENTS/feature-worker.md" 2>/dev/null | awk '{print $1}')"; [ -n "$sha" ] || sha="$(sha256sum "$AGENTS/feature-worker.md" | awk '{print $1}')"
[ "$(printf '%s' "$out" | cut -d'|' -f2)" = "$sha" ] && [ "${out##*|}" -ef "$AGENTS/feature-worker.md" ] || fail "P6: 정의 해시·경로 불일치: $out"
pass "P6: prepare-agents 의 정의는 요청 발행 때의 ensure 가 그대로 받는다(재기록 없음 — 세션 원장의 정의 해시가 어긋나지 않는다)"

# ---------- G1~G6: 요청 발행 직전 게이트 ----------
fake_session() { ( cd "$1" && exec sleep 600 ) & FAKE_PID=$!; disown "$FAKE_PID" 2>/dev/null || true; }   # 폴더 — 그 폴더에서 연 메인 세션. disown: 정리 때의 kill 알림(Terminated)을 출력에 남기지 않는다
fake_session "$TMP/repo"
age_all
CLAUDE_PID="$FAKE_PID" role_ro v-g1 smoke-g1
[ "$RC" = 42 ] && [ -f "$ND/pending.json" ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] && [ "$(jq -r '.agent_definition_written' "$(req_file)")" = null ] \
  || fail "G1: 프로세스 시작 전에 있던 정의인데 요청을 발행하지 않음(rc=$RC)"
pass "G1: 정의가 메인 프로세스보다 먼저 있었으면(등록 증거) 종전대로 요청을 발행한다(exit 42, PREPARED)"
reset_native

# 상위 폴더에서 연 세션은 이 프로젝트의 .claude/agents 를 읽지 않는다 — 요청을 내면 Agent 호출이 'Agent type not found' 로 실패한다
kill "$FAKE_PID"; fake_session "$TMP"
CLAUDE_PID="$FAKE_PID" role_ro v-g1p smoke-g1p
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && [ ! -f "$ND/pending.json" ] && [ "$(req_count)" = 0 ] && grep -qF "$TMP/repo" "$ND/last-rejection.txt" \
  || fail "G1p: 상위 폴더 세션에서 요청을 발행했거나 열어야 할 폴더 안내가 없음(rc=$RC): $(cat "$ND/last-rejection.txt" 2>/dev/null)"
reset_native
mkdir -p "$TMP/repo/src/deep"; kill "$FAKE_PID"; fake_session "$TMP/repo/src/deep"
CLAUDE_PID="$FAKE_PID" role_ro v-g1s smoke-g1s
[ "$RC" = 42 ] && [ -f "$ND/pending.json" ] || fail "G1p: 프로젝트 안쪽 폴더에서 연 세션을 막음(rc=$RC): $(cat "$ND/last-rejection.txt" 2>/dev/null)"
reset_native; rmdir "$TMP/repo/src/deep"; kill "$FAKE_PID"; fake_session "$TMP/repo"; age_all
pass "G1p: 상위 폴더에서 연 세션 → 요청 없이 exit 43 과 열어야 할 폴더 안내, 프로젝트 안쪽 폴더에서 연 세션은 그대로 발행"

freshen "$AGENTS/feature-validator.md"
CLAUDE_PID="$FAKE_PID" role_ro v-g2 smoke-g2
[ "$RC" = 43 ] || fail "G2: 프로세스보다 새 정의인데 rc=$RC"
[ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -q 'feature-validator.md(수정 ' "$ND/last-rejection.txt" || fail "G2: 사유 코드·대상 정의 없음: $(cat "$ND/last-rejection.txt" 2>/dev/null)"
[ ! -f "$ND/pending.json" ] && [ "$(req_count)" = 0 ] && [ ! -s "$CLI_LOG" ] || fail "G2: 요청을 발행했거나 CLI 를 불렀다"
grep -q '^\[STOP\] NATIVE_AGENT_RESTART_REQUIRED: ' "$TMP/last.log" && grep -q '요청은 발행하지 않았다' "$TMP/last.log" || fail "G2: 중단 안내 없음"
pass "G2: 메인 프로세스보다 나중에 쓰인 정의 → 요청을 만들지 않고 exit 43 NATIVE_AGENT_RESTART_REQUIRED(pending·requests 없음, CLI 0회)"
reset_native

age_all; setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="high"|'
CLAUDE_PID="$FAKE_PID" role_ro v-g3 smoke-g3
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -q 'feature-validator.md(이번 실행이 고쳐 씀)' "$ND/last-rejection.txt" || fail "G3: 이번 실행이 고친 정의인데 rc=$RC / $(cat "$ND/last-rejection.txt" 2>/dev/null)"
grep -q '^effort: high$' "$AGENTS/feature-validator.md" && [ ! -f "$ND/pending.json" ] || fail "G3: 정의를 고쳐 쓰지 않았거나 요청을 발행했다"
pass "G3: 설정 변경으로 이번 실행이 정의를 고쳐 썼으면 요청 없이 멈춘다(정의는 새 값으로 디스크에 남는다 — 재시작 뒤 그대로 통과)"
reset_native
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="medium"|'; prep; [ "$RC" = 0 ] || fail "G3: 복구 rc=$RC"

freshen "$AGENTS/feature-validator.md"
role_ro v-g4 smoke-g4
[ "$RC" = 42 ] && [ -f "$ND/pending.json" ] || fail "G4: CLAUDE_PID 가 없으면 종전대로 발행해야 하는데 rc=$RC"
reset_native
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="high"|'
role_ro v-g4b smoke-g4b
[ "$RC" = 42 ] && grep -q 'CLAUDE_PID 가 없어(또는 그 프로세스를 볼 수 없어) 방금 쓴 agent 정의' "$TMP/last.log" \
  && grep -q '러너가 메인 Claude Code 프로세스(CLAUDE_PID)를 확인하지 못해' "$TMP/last.log" || fail "G4: 방금 쓴 정의를 판정 없이 발행할 때 안내가 없음(rc=$RC)"
# 그 요청을 재시작한 세션(정의가 프로세스보다 먼저 있음)에서 재실행하면 게이트를 지나고, '확인하지 못했다' 주의는 더 붙이지 않는다
age "$AGENTS/feature-validator.md"
CLAUDE_PID="$FAKE_PID" role_ro v-g4b smoke-g4b
[ "$RC" = 42 ] && grep -q '^\[NATIVE_AGENT_REQUIRED\]' "$TMP/last.log" && ! grep -q '\[주의\]' "$TMP/last.log" && [ "$(req_count)" = 1 ] \
  || fail "G4: 등록 증거를 확인한 재실행에도 '등록 여부를 보지 않았다' 주의를 붙였거나 요청이 바뀜(rc=$RC)"
pass "G4: CLAUDE_PID 가 없으면(터미널 단독 실행) 판정하지 않고 발행한다 — 방금 쓴 정의면 dispatch 전 재시작 확인을 안내하고, 증거를 확인한 재실행에서는 그 주의를 뺀다"
reset_native
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="medium"|'; prep

( : ) & dead_pid=$!; wait "$dead_pid" 2>/dev/null
freshen "$AGENTS/feature-validator.md"
CLAUDE_PID="$dead_pid" role_ro v-g5 smoke-g5
[ "$RC" = 42 ] || fail "G5: 죽은 CLAUDE_PID 에서 rc=$RC"
reset_native
pass "G5: CLAUDE_PID 의 프로세스를 볼 수 없으면 판정하지 않는다(발행)"
CLAUDE_PID="abc" role_ro v-g6 smoke-g6
[ "$RC" = 42 ] || fail "G6: 형식이 틀린 CLAUDE_PID 에서 rc=$RC"
reset_native
pass "G6: 형식이 틀린 CLAUDE_PID 도 판정하지 않는다(발행)"

# ---------- T3~T9: 고정 시각 회귀 [모의 입력] — 요청 발행 직전 게이트 ----------
VDEF="$AGENTS/feature-validator.md"
X=$((S0 + 100))
set_ns "$((X * 1000000000 + 100000000))" "$VDEF"
FIX_START="precise $((X * 1000000 + 900000))" CLAUDE_PID="$FAKE_PID" role_fix v-t3 smoke-t3
[ "$RC" = 42 ] && [ "$(req_count)" = 1 ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] || fail "T3: 같은 초에 파일 .100, 시작 .900 인데 요청을 발행하지 않음(rc=$RC)"
pass "T3 [모의 입력]: 같은 초에 파일 .100, 시작 .900 → 통과(exit 42, PREPARED 1건)"
reset_native

blocked_twice() { # label file-ns start want — 같은 CLAUDE_PID 로 두 번 시도해 둘 다 요청 없이 43
  local try
  set_ns "$2" "$VDEF"
  for try in 1 2; do
    FIX_START="$3" CLAUDE_PID="$FAKE_PID" role_fix v-t4 smoke-t4
    [ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && [ ! -f "$ND/pending.json" ] && [ "$(req_count)" = 0 ] || fail "$1: 시도 $try 가 요청 없이 43 이 아님(rc=$RC)"
    grep -Fq "$4" "$ND/last-rejection.txt" || fail "$1: 시도 $try 의 사유가 '$4' 가 아님: $(cat "$ND/last-rejection.txt" 2>/dev/null)"
    grep -q "이 Claude Code 세션(CLAUDE_PID $FAKE_PID, 시작 .*)이 다음 native Agent 정의를 등록했다는 근거가 부족하다: " "$ND/last-rejection.txt" || fail "$1: 중단 상세의 머리말이 근거 부족을 말하지 않음"
  done
  reset_native
}
blocked_twice T4 "$((X * 1000000000 + 900000000))" "precise $((X * 1000000 + 100000))" "feature-validator.md(수정 $(ts "$X").900000000, 시작 $(ts "$X").100000 — 시작 후 수정)"
blocked_twice T4 "$((X * 1000000000 + 500000000))" "precise $((X * 1000000 + 500000))" "feature-validator.md(수정 $(ts "$X").500000000, 시작 $(ts "$X").500000 — 정밀도 부족: 선후 불명)"
pass "T4 [모의 입력]: 같은 초에 파일 .900·시작 .100 은 '시작 후 수정', 두 시각이 같으면 '정밀도 부족: 선후 불명' — 같은 PID 로 다시 해도 요청 0건(두 시각을 소수부까지 보인다)"

T=$((S0 + 200))
set_ns "$(((T - 1) * 1000000000))" "$VDEF"
FIX_START="coarse $T" CLAUDE_PID="$FAKE_PID" role_fix v-t5 smoke-t5
[ "$RC" = 43 ] && grep -Fq "feature-validator.md(수정 $(ts "$((T - 1))")(초 단위), 시작 $(ts "$T")(ps 추정 ±1초) — 정밀도 부족: 선후 불명)" "$ND/last-rejection.txt" \
  || fail "T5: 정밀 조회 없이 1초 전 정의가 근거 부족으로 막히지 않음(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
reset_native
set_ns "$(((T - 2) * 1000000000))" "$VDEF"
FIX_START="coarse $T" CLAUDE_PID="$FAKE_PID" role_fix v-t5 smoke-t5
[ "$RC" = 42 ] && [ "$(req_count)" = 1 ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] || fail "T5: 정밀 조회 없이 2초 전 정의가 통과하지 않음(rc=$RC)"
pass "T5 [모의 입력]: 정밀 조회가 없으면(ps 추정 시작) 1초 전 정의는 정밀도 부족으로 막고, 2초 전 정의는 통과한다(종전 2초 여유)"
reset_native

out="$( ( source "$LOADER"; native_order_verdict feature-validator.md "" "" "precise 1000000"; printf 'rc=%s|%s\n' "$?" "$NATIVE_REG_DETAIL" ) 2>/dev/null | tail -1 )"
[ "$out" = "rc=1|feature-validator.md(수정 시각을 읽지 못함)" ] || fail "T8: 읽지 못한 수정 시각을 막지 않음: $out"
pass "T8 [모의 입력]: 판정이 읽지 못한 파일 시각을 받으면 '수정 시각을 읽지 못함' 으로 막는다"

freshen "$VDEF"; standin_answer "$S0" 0; standin_on
for pid in "" "$dead_pid" abc; do
  CLAUDE_PID="$pid" role_ro v-t9 smoke-t9
  [ "$RC" = 42 ] && [ "$(req_count)" = 1 ] || { standin_off; fail "T9: 대역 런타임에서 CLAUDE_PID='$pid' 가 판정 없이 발행되지 않음(rc=$RC)"; }
  reset_native
done
CLAUDE_PID="$FAKE_PID" role_ro v-t9 smoke-t9
t9_rc="$RC"; t9_detail="$(cat "$ND/last-rejection.txt" 2>/dev/null)"
standin_off; reset_native
[ "$t9_rc" = 43 ] && grep -Fq "시작 $(ts "$S0").000000 — 시작 후 수정)" <<< "$t9_detail" || fail "T9: 살아 있는 pid 에서 대역의 시작 시각으로 판정하지 않음(rc=$t9_rc, $t9_detail)"
freshen "$VDEF"
CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_START_OVERRIDE="precise $((($(date +%s) + 3600) * 1000000))" role_ro v-t9b smoke-t9b
[ "$RC" = 43 ] && grep -q 'feature-validator.md(수정 .* — 시작 후 수정)' "$ND/last-rejection.txt" || fail "T9: 실제 런타임에서 시작 후 수정한 정의가 환경 변수로 통과함(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
! grep -q FEATURE_NATIVE_START_OVERRIDE "$BRIDGE" || fail "T9: 브리지에 시작 시각 대체 변수가 있다"
reset_native
age_all; CLAUDE_PID="$FAKE_PID" prep
[ "$RC" = 0 ] && ! grep -q '^\[ACTION\]' "$TMP/last.log" && grep -q '재시작이 필요 없다' "$TMP/last.log" || fail "T9: 통과하는 정의에서 prepare-agents 가 rc=$RC 이거나 재시작을 안내함"
freshen "$VDEF"; CLAUDE_PID="$FAKE_PID" prep
[ "$RC" = 0 ] && grep -q "^\[ACTION\] 이 명령을 실행한 Claude Code 세션(CLAUDE_PID $FAKE_PID, 시작 .*)은 다음 정의를 등록했다는 근거가 부족하다: feature-validator.md(수정 .* — 시작 후 수정)" "$TMP/last.log" \
  || fail "T9: 막히는 정의에서 prepare-agents 가 rc=$RC 이거나 [ACTION] 이 없음"
age "$VDEF"
pass "T9 [모의 입력]: 빈·죽은·형식 오류 CLAUDE_PID 는 대역 런타임에서도 판정 없이 발행하고, 실제 런타임의 살아 있는 pid 는 환경 변수로 시작 시각을 바꿀 수 없다 — prepare-agents 는 두 경우 모두 exit 0, 막힐 때만 [ACTION]"

# ---------- T10: 실환경 — 실제 자식 프로세스와 임시 파일(대역·재정의 없음) ----------
RT="$SK/bin/feature-contract"
if [ "$(uname -s)" = Darwin ]; then
  RE="$TMP/realenv"; mkdir -p "$RE"; echo a > "$RE/feature-a.md"
  sleep 60 & CHILD=$!
  disown "$CHILD" 2>/dev/null || true
  IFS=$'\t' read -r tag csec cusec <<< "$("$RT" times --pid "$CHILD")"
  [ "$tag" = start ] && [[ "$csec" =~ ^[0-9]+$ ]] && [[ "$cusec" =~ ^[0-9]+$ ]] && [ "$cusec" -lt 1000000 ] || fail "T10: 자식 프로세스의 정밀 시작을 읽지 못함($tag $csec $cusec)"
  python3 -c 'import sys,time
t = int(sys.argv[1]) * 10**6 + int(sys.argv[2]) + 100000
while time.time_ns() // 1000 < t: time.sleep(0.01)' "$csec" "$cusec"
  echo b > "$RE/feature-b.md"
  coarse="$( ( source "$LOADER"; native_claude_start_collect() { printf 'coarse %s' "$2"; }; CLAUDE_PID="$CHILD" native_claude_start ) 2>/dev/null | tail -1 )"
  coarse="${coarse##* }"; [[ "$coarse" =~ ^[0-9]+$ ]] && gap=$((csec - coarse)) && [ "${gap#-}" -le 1 ] || fail "T10: 정밀 시작($csec)이 ps 추정($coarse)과 1초 넘게 다름"
  [ "$("$RT" times "$RE/feature-a.md" | cut -f3)" = "$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns % 10**9)' "$RE/feature-a.md")" ] || fail "T10: 런타임의 나노초가 파일 시스템 값과 다름"
  ( source "$LOADER"; s="$(CLAUDE_PID="$CHILD" native_claude_start)" || exit 1; printf 'S %s\n' "$s"
    if native_definition_registered "$RE/feature-a.md" "" "$s"; then echo "A pass"; else echo "A $NATIVE_REG_DETAIL"; fi
    if native_definition_registered "$RE/feature-b.md" "" "$s"; then echo "B pass"; else echo "B $NATIVE_REG_DETAIL"; fi ) > "$TMP/last.log" 2>&1
  kill "$CHILD" 2>/dev/null; CHILD=""
  grep -q '^S precise [0-9]*$' "$TMP/last.log" && grep -qx 'A pass' "$TMP/last.log" && grep -q '^B feature-b.md(수정 .* — 시작 후 수정)$' "$TMP/last.log" || fail "T10: 실제 프로세스 앞뒤 파일의 판정이 틀림"
  pass "T10 [실환경]: 커널 시작 시각(마이크로초)과 파일 나노초를 읽고, 자식 시작 전 파일은 통과·뒤 파일은 '시작 후 수정'"
else
  [ "$("$RT" times --pid "$$")" = "$(printf 'start\tunavailable')" ] || fail "T10: macOS 가 아닌데 정밀 시작을 답함"
  echo "[SMOKE SKIP] T10 [실환경]: macOS 가 아니라 정밀 시작 조회가 없다(start unavailable) — 실환경 확인을 건너뛴다"
fi

# ---------- F1~F4: 피처 시작 일괄 준비 ----------
age_all; before="$(mtimes)"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 0 ] && [ "$(mtimes)" = "$before" ] && [ ! -f "$ND/last-rejection.txt" ] || fail "F1: 모든 정의가 등록됐는데 rc=$RC 또는 파일을 다시 씀"
pass "F1: 모든 native 정의가 메인 프로세스보다 먼저 있었으면 통과한다(쓰기 없음)"

RC=0; ( export CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-f2"; set -e; source "$LOADER"; native_definitions_preflight ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] || fail "F2: 정의를 새로 쓴 일괄 준비가 멈추지 않음(rc=$RC)"
[ "$(grep -o '(이번 실행이 새로 만듦)' "$ND/last-rejection.txt" | wc -l | tr -d ' ')" = 4 ] && [ "$(ls "$TMP/agents-f2" | wc -l | tr -d ' ')" = 4 ] || fail "F2: 네 정의를 모두 쓰고 보고하지 않음"
[ ! -f "$ND/pending.json" ] || fail "F2: 요청을 발행했다"
RC=0; ( export CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-f2"; set -e; source "$LOADER"; native_definitions_preflight ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 43 ] && grep -q 'feature-designer.md(수정 ' "$ND/last-rejection.txt" || fail "F2: 재시작 없이 다시 실행했는데 통과함(rc=$RC)"
for f in $NATIVE_DEFS; do age "$TMP/agents-f2/$f"; done
RC=0; ( export CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-f2"; set -e; source "$LOADER"; native_definitions_preflight ) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] || fail "F2: 재시작(정의가 프로세스보다 먼저 있음) 뒤에도 rc=$RC"
pass "F2: 정의 디렉터리가 없던 세션 — 일괄로 네 정의를 쓰고 요청 전에 멈춘다. 재시작 없이 재실행하면 다시 멈추고, 재시작 뒤에는 통과한다"
reset_native

freshen "$AGENTS/feature-validator.md"
role_ro v-f3 smoke-f3
[ "$RC" = 42 ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] || fail "F3: 준비 — 요청 발행 실패(rc=$RC)"
f3_req="$(req_file)"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -q 'PREPARED 그대로 둔다' "$ND/last-rejection.txt" || fail "F3: PREPARED 요청의 정의가 프로세스보다 새것인데 rc=$RC"
[ "$(req_file)" = "$f3_req" ] && [ "$(jq -r '.state' "$f3_req")" = PREPARED ] && [ "$(req_count)" = 1 ] || fail "F3: 요청을 바꾸거나 새로 만들었다"
age "$AGENTS/feature-validator.md"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 0 ] || fail "F3: 재시작 뒤 PREPARED 요청이 통과하지 못함(rc=$RC)"
pass "F3: 처리되지 않은 PREPARED 요청은 쓰지 않고 그 요청의 정의만 본다 — 증거가 없으면 요청을 PREPARED 그대로 두고 멈춘다"

jq '.state="DISPATCHED"' "$f3_req" > "$f3_req.tmp" && mv "$f3_req.tmp" "$f3_req"
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="high"|'
freshen "$AGENTS/feature-designer.md"
cp "$AGENTS/feature-validator.md" "$TMP/validator.before"
rm -f "$ND/last-rejection.txt"   # F3 의 중단 기록 — 이번 판정만 본다
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 0 ] && cmp -s "$AGENTS/feature-validator.md" "$TMP/validator.before" && [ ! -f "$ND/last-rejection.txt" ] || fail "F4: DISPATCHED 요청이 있는데 정의를 쓰거나 멈췄다(rc=$RC)"
pass "F4: DISPATCHING 이후 요청이 있으면 정의를 쓰지도, 재시작을 요구하지도 않는다(돌고 있을 수 있는 Agent 를 건드리지 않는다)"
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="medium"|'
reset_native

# ---------- L1: 합의 루프 단독 실행 — 남은 PREPARED 요청도 같은 게이트를 받는다 ----------
# feature-run.sh 를 거치지 않으면 native_definitions_preflight 가 없다. 같은 호출 지점의 재실행이 PREPARED 요청의 dispatch 를 다시 안내하기 전에 막아야 한다.
cp -R .agent-work "$TMP/agent-work.before-l1"
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
loop_run() { RC=0; bash "$LOOP" design > "$TMP/last.log" 2>&1 || RC=$?; }
age_all; freshen "$AGENTS/feature-validator.md"; : > "$CLI_LOG"
loop_run   # CLAUDE_PID 없음(터미널 단독) — 판정 없이 요청 발행
[ "$RC" = 42 ] && [ "$(jq -r '.role' "$(req_file)")" = VALIDATOR ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] || fail "L1: 준비 — 합의 루프가 검증자 요청을 발행하지 않음(rc=$RC)"
l1_req="$(req_file)"; l1_id="$(jq -r '.request_id' "$l1_req")"
CLAUDE_PID="$FAKE_PID" loop_run
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -q 'PREPARED 그대로 둔다' "$ND/last-rejection.txt" && grep -q 'feature-validator.md(수정 ' "$ND/last-rejection.txt" \
  || fail "L1: 단독 합의 루프의 재실행이 등록 증거 없는 정의로 PREPARED 요청을 다시 안내함(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
! grep -q '^\[NATIVE_AGENT_REQUIRED\]' "$TMP/last.log" || fail "L1: 멈추면서 dispatch 안내를 함께 냈다"
[ "$(req_file)" = "$l1_req" ] && [ "$(jq -r '.state' "$l1_req")" = PREPARED ] && [ "$(req_count)" = 1 ] && [ ! -s "$CLI_LOG" ] || fail "L1: 요청을 바꾸거나 새로 만들었거나 CLI 를 불렀다"
age "$AGENTS/feature-validator.md"; rm -f "$ND/last-rejection.txt"
CLAUDE_PID="$FAKE_PID" loop_run
[ "$RC" = 42 ] && grep -q "^\[NATIVE_AGENT_REQUIRED\] request $l1_id " "$TMP/last.log" && [ "$(req_count)" = 1 ] && [ ! -f "$ND/last-rejection.txt" ] \
  || fail "L1: '재시작' 뒤 같은 PREPARED 요청의 dispatch 안내로 돌아오지 않음(rc=$RC)"
pass "L1: 합의 루프 단독 실행 — 남은 PREPARED 요청의 정의가 메인 프로세스보다 새것이면 다시 안내하지 않고 43(요청 PREPARED 그대로·CLI 0회), 재시작 뒤 같은 요청을 안내"
rm -rf .agent-work && cp -R "$TMP/agent-work.before-l1" .agent-work

# ---------- D1~D3: PREPARED 요청의 정의가 없거나 요청 발행 때와 다르면 dispatch 전에 멈춘다(CLAUDE_PID 무관, 요청 PREPARED 유지) ----------
sha_of() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}' || sha256sum "$1" | awk '{print $1}'; }
reset_native; age_all
role_ro v-d1 smoke-d1
[ "$RC" = 42 ] && [ "$(jq -r '.state' "$(req_file)")" = PREPARED ] || fail "D1: 준비 — 요청 발행 실패(rc=$RC)"
d_req="$(req_file)"; d_sha="$(jq -r '.agent_definition_sha256' "$d_req")"
mv "$AGENTS/feature-validator.md" "$TMP/validator.d1"
pf   # CLAUDE_PID 없음(터미널 단독)에서도 멈춰야 한다 — 없는 정의는 어느 세션에서도 dispatch 되지 않는다
[ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -q '요청이 가리키는 agent 정의 파일이 없다' "$ND/last-rejection.txt" && grep -q 'prepare-agents' "$ND/last-rejection.txt" \
  || fail "D1: 정의 파일이 없는데 피처 시작 확인이 통과함(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
CLAUDE_PID="$FAKE_PID" role_ro v-d1 smoke-d1
[ "$RC" = 43 ] && ! grep -q '^\[NATIVE_AGENT_REQUIRED\]' "$TMP/last.log" || fail "D1: 정의 파일이 없는데 같은 호출 지점의 재실행이 dispatch 를 안내함(rc=$RC)"
[ "$(req_file)" = "$d_req" ] && [ "$(jq -r '.state' "$d_req")" = PREPARED ] && [ "$(req_count)" = 1 ] && [ ! -e "$AGENTS/feature-validator.md" ] && [ ! -s "$CLI_LOG" ] \
  || fail "D1: 요청을 바꾸거나 정의를 스스로 썼거나 CLI 를 불렀다"
pass "D1: PREPARED 요청의 정의 파일이 없으면 피처 시작·재실행 모두 dispatch 전에 43(요청 PREPARED 그대로, 정의를 쓰지 않음, 복구 명령 안내)"
prep; [ "$RC" = 0 ] && [ "$(sha_of "$AGENTS/feature-validator.md")" = "$d_sha" ] || fail "D2: 요청 발행 때 설정의 prepare-agents 가 같은 정의를 복구하지 않음(rc=$RC)"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 43 ] && grep -q 'feature-validator.md(수정 ' "$ND/last-rejection.txt" || fail "D2: 복구한(세션보다 새) 정의인데 재시작 없이 통과함(rc=$RC)"
age "$AGENTS/feature-validator.md"; rm -f "$ND/last-rejection.txt"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 0 ] && [ ! -f "$ND/last-rejection.txt" ] || fail "D2: 복구·재시작 뒤에도 통과하지 못함(rc=$RC)"
pass "D2: 요청 발행 때 설정으로 prepare-agents 를 다시 돌리면 같은 정의가 복구되고, 재시작 뒤 통과한다"
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="high"|'; prep; [ "$RC" = 0 ] || fail "D3: 준비 rc=$RC"
age "$AGENTS/feature-validator.md"
pf
[ "$RC" = 43 ] && grep -q '내용이 요청 발행 때와 다르다' "$ND/last-rejection.txt" && [ "$(jq -r '.state' "$d_req")" = PREPARED ] \
  || fail "D3: 요청 발행 뒤 정의 내용이 바뀌었는데 dispatch 전에 멈추지 않음(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
setcfg 's|^VALIDATOR_EFFORT=.*|VALIDATOR_EFFORT="medium"|'; prep; age "$AGENTS/feature-validator.md"; rm -f "$ND/last-rejection.txt"
CLAUDE_PID="$FAKE_PID" pf
[ "$RC" = 0 ] || fail "D3: 설정을 되돌려 정의를 복구한 뒤에도 통과하지 못함(rc=$RC)"
pass "D3: 요청 발행 뒤 정의 내용이 바뀌면(설정 변경 + prepare-agents) 등록 증거가 있어도 dispatch 전에 43 — 수용 단계까지 가서 Agent 를 헛돌리지 않는다"
reset_native

# ---------- R1~R2: 실제 feature-run.sh ----------
# 검증자를 codex(유료 호출)로 돌린다 — 게이트가 그 호출보다 먼저 멈춰야 한다
setcfg 's|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL="gpt-6-astra"|'
: > "$CLI_LOG"
RUN=".claude/skills/feature/scripts/feature-run.sh"
cp -R .agent-work "$TMP/agent-work.before-r"
RC=0; CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-r" bash "$RUN" > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 2 ] && [ "$(jq -r '.status' .agent-work/run-state.json)" = NEED_USER ] && [ "$(jq -r '.reason' .agent-work/run-state.json)" = NATIVE_AGENT_RESTART_REQUIRED ] \
  || fail "R1: 러너가 NEED_USER NATIVE_AGENT_RESTART_REQUIRED 로 멈추지 않음(rc=$RC, $(jq -c '{status,reason}' .agent-work/run-state.json 2>/dev/null))"
[ ! -s "$CLI_LOG" ] || fail "R1: 게이트 전에 CLI 를 불렀다: $(cat "$CLI_LOG")"
grep -q '\[SKILL REFERENCE\] NEED_USER(NATIVE_AGENT_RESTART_REQUIRED) — .*references/native-agent.md' "$TMP/last.log" || fail "R1: 참조 문서 안내 없음"
[ "$(ls "$TMP/agents-r" | wc -l | tr -d ' ')" = 3 ] && [ ! -f "$ND/pending.json" ] || fail "R1: native 역할 셋(디자이너·워커·수정자)의 정의를 쓰지 않았거나 요청을 발행했다"
[ "$(jq -r '.stage' .agent-work/run-state.json)" = design ] || fail "R1: 재개 stage 를 보존하지 않음"
pass "R1: 실제 러너 — 처음 쓰는 정의 3개를 일괄로 쓰고, Codex 검증자 호출 전에 NEED_USER NATIVE_AGENT_RESTART_REQUIRED(stage 보존·참조 문서 안내)"
for f in "$TMP/agents-r"/*.md; do age "$f"; done
RC=0; CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$TMP/agents-r" bash "$RUN" > "$TMP/last.log" 2>&1 || RC=$?
[ "$(jq -r '.reason' .agent-work/run-state.json)" != NATIVE_AGENT_RESTART_REQUIRED ] && grep -q codex "$CLI_LOG" \
  || fail "R2: 재시작 뒤에도 게이트를 지나지 못함(rc=$RC, $(jq -c '{status,reason}' .agent-work/run-state.json 2>/dev/null))"
pass "R2: '재시작' 뒤(정의가 프로세스보다 먼저 있음) 같은 명령은 게이트를 지나 검증자를 부른다(rc=$RC, $(jq -r '.status' .agent-work/run-state.json))"

# ---------- T1: 실제 러너 [모의 입력] — 세 정의 모두 12:48:49.950 에 있고 프로세스는 12:48:50.010 시작 ----------
rm -rf .agent-work && cp -R "$TMP/agent-work.before-r" .agent-work
T1D="$TMP/agents-t1"
RC=0; FEATURE_NATIVE_AGENTS_DIR="$T1D" bash "$BRIDGE" prepare-agents > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ "$(ls "$T1D" | wc -l | tr -d ' ')" = 3 ] || fail "T1: 준비 — 세 정의를 쓰지 못함(rc=$RC)"
set_ns "$(((S0 - 1) * 1000000000 + 950000000))" "$T1D"/*.md
t1_before="$(mtime_ns "$T1D"/*.md) $(cat "$T1D"/*.md | shasum -a 256)"
standin_answer "$S0" 10000; standin_on; : > "$CLI_LOG"
RC=0; CLAUDE_PID="$FAKE_PID" FEATURE_NATIVE_AGENTS_DIR="$T1D" bash "$RUN" > "$TMP/last.log" 2>&1 || RC=$?
standin_off
[ "$(jq -r '.reason' .agent-work/run-state.json)" != NATIVE_AGENT_RESTART_REQUIRED ] && ! grep -q NATIVE_AGENT_RESTART_REQUIRED "$TMP/last.log" \
  && ! grep -Eq '^\[(ACTION|STOP)\].*(재시작|RESTART)' "$TMP/last.log" && grep -q codex "$CLI_LOG" \
  || fail "T1: 프로세스 시작 직전에 있던 정의인데 첫 실행이 검증자까지 가지 못함(rc=$RC, $(jq -c '{status,reason}' .agent-work/run-state.json 2>/dev/null))"
[ "$(mtime_ns "$T1D"/*.md) $(cat "$T1D"/*.md | shasum -a 256)" = "$t1_before" ] || fail "T1: 정의의 내용·수정 시각이 바뀜"
pass "T1 [모의 입력]: 실제 러너 — 세 정의가 12:48:49.950, 프로세스가 12:48:50.010 시작이면 정의를 다시 쓰지도 재시작을 안내하지도 않고 첫 실행에서 모의 검증자를 부른다"
reset_native

# ---------- T6: 세 정의 중 하나만 이번 실행이 만들거나 고침 [모의 입력] ----------
T6D="$TMP/agents-t6"
RC=0; FEATURE_NATIVE_AGENTS_DIR="$T6D" bash "$BRIDGE" prepare-agents > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] && [ "$(ls "$T6D" | wc -l | tr -d ' ')" = 3 ] || fail "T6: 준비 — 세 정의를 쓰지 못함(rc=$RC)"
set_ns "$(((S0 + 300) * 1000000000 + 100000000))" "$T6D"/*.md
mv "$T6D/feature-fixer.md" "$TMP/fixer.t6"
t6_only() { # label want — 중단 상세가 fixer 만 그 사유로 든다
  [ "$RC" = 43 ] && [ "$(rejection_code)" = NATIVE_AGENT_RESTART_REQUIRED ] && grep -Fq "$2" "$ND/last-rejection.txt" \
    && ! grep -Eq 'feature-(designer|worker)\.md\(' "$ND/last-rejection.txt" || fail "$1: fixer 만 '$2' 로 들어 멈추지 않음(rc=$RC, $(cat "$ND/last-rejection.txt" 2>/dev/null))"
  rm -f "$ND/last-rejection.txt"
}
export FEATURE_NATIVE_AGENTS_DIR="$T6D"
FIX_START="precise $(((S0 + 310) * 1000000))" CLAUDE_PID="$FAKE_PID" pf_fix; t6_only "T6(생성)" "feature-fixer.md(이번 실행이 새로 만듦)"
set_ns "$(((S0 + 320) * 1000000000 + 100000000))" "$T6D/feature-fixer.md"   # 이번 실행이 쓴 파일의 시각을 고정 — 벽시계에 기대지 않는다
FIX_START="precise $(((S0 + 310) * 1000000))" CLAUDE_PID="$FAKE_PID" pf_fix; t6_only "T6(같은 시작 재실행)" "— 시작 후 수정)"
later="precise $(((S0 + 330) * 1000000))"; t6_before="$(mtime_ns "$T6D"/*.md)"
FIX_START="$later" CLAUDE_PID="$FAKE_PID" pf_fix
[ "$RC" = 0 ] && [ "$(mtime_ns "$T6D"/*.md)" = "$t6_before" ] || fail "T6: 그 파일보다 뒤에 시작한 프로세스에서 통과하지 못했거나 정의를 다시 씀(rc=$RC)"
setcfg 's|^FIXER_EFFORT=.*|FIXER_EFFORT="low"|'
FIX_START="$later" CLAUDE_PID="$FAKE_PID" pf_fix; t6_only "T6(갱신)" "feature-fixer.md(이번 실행이 고쳐 씀)"
setcfg 's|^FIXER_EFFORT=.*|FIXER_EFFORT="high"|'
unset FEATURE_NATIVE_AGENTS_DIR
pass "T6 [모의 입력]: 세 정의 중 이번 실행이 만들거나 고친 하나만 들어 멈추고, 같은 시작으로 재실행해도 '시작 후 수정' 으로 막으며, 그 뒤에 시작한 프로세스에서는 다시 쓰지 않고 통과한다"
reset_native
# ---------- N1~N6: 공용 배치 — 내용이 이름인 정의 ----------
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
W="$(cd "$TMP" && pwd -P)/world"; mkdir -p "$W"
shared_layout_source "$TMP/source-a" && cp -R "$TMP/source-a" "$TMP/source-b" || fail "N: 소스 준비 실패"
echo "다른 본문" >> "$TMP/source-b/.claude/skills/feature/agents/feature-worker.md"
VA="$(shared_layout_version "$W/store" 1111111111111111111111111111111111111111 "$TMP/source-a")" && VSAME="$(shared_layout_version "$W/store" 2222222222222222222222222222222222222222 "$TMP/source-a")" \
  && VB="$(shared_layout_version "$W/store" 3333333333333333333333333333333333333333 "$TMP/source-b")" || fail "N: 버전 조립 실패"
PROJ="$W/proj"; shared_layout_project "$PROJ" "$VA" || fail "N: 프로젝트 준비 실패"
CFG="$PROJ/.claude/feature/config.sh"; DEFS="$PROJ/.claude/agents"
for pair in CLAUDE_BACKEND=native VALIDATOR_MODEL=claude-opus-5-5 VALIDATOR_EFFORT=medium WORKER_MODEL=claude-opus-5-5 REVIEWER_MODEL=gpt-5.6-sol FIXER_MODEL=claude-sonnet-5-5 DESIGN_REVISION_MODEL=claude-fable-5-2 \
  VALIDATOR_PROFILE=none "CLAUDE_BIN=$TMP/bin/claude" "CODEX_BIN=$TMP/bin/codex"; do config_fixture_set "$CFG" "${pair%%=*}" "${pair#*=}"; done
: > "$CLI_LOG"
shared_run() { # version id — 메인 프로세스(FAKE_PID)가 있는 세션에서 그 버전의 러너
  RC=0; (cd "$PROJ" && CLAUDE_PID="$FAKE_PID" bash "$1/scripts/feature-run.sh" --feature "$2") > "$TMP/last.log" 2>&1 < /dev/null || RC=$?
}
shared_start() { # version id — 검증자 요청을 낼 수 있는 새 피처 → TREE
  TREE="$PROJ-feature-$2"; shared_run "$1" "$2"
  [ "$RC" = 3 ] && contract_fixture_design "$TREE" "$2" || fail "N: 피처 $2 준비 실패(rc $RC)"
}
stopped() { # label — 요청 전에 재시작 요구로 멈췄다
  [ "$RC" = 2 ] && [ "$(jq -r .reason "$TREE/.agent-work/run-state.json")" = NATIVE_AGENT_RESTART_REQUIRED ] && [ ! -e "$TREE/.agent-work/native-agent/pending.json" ] \
    && [ -z "$(ls "$TREE/.agent-work/native-agent/requests" 2>/dev/null)" ] || fail "$1: 요청 전에 NATIVE_AGENT_RESTART_REQUIRED 로 멈추지 않음(rc $RC, $(jq -c '{status,reason}' "$TREE/.agent-work/run-state.json"))"
}
defs_state() { (cd "$DEFS" && for f in *.md; do printf '%s %s %s\n' "$f" "$(mtime "$f")" "$(shasum -a 256 < "$f")"; done); }
definition_of() { ls "$DEFS" | grep "^feature-$1-"; }
kill "$FAKE_PID"; fake_session "$PROJ"   # 여기부터의 메인 세션은 이 프로젝트에서 열렸다
shared_start "$VA" n1; shared_run "$VA" n1; stopped "N1(처음 쓴 정의)"
[ "$(ls "$DEFS" | sed -E 's/-[0-9a-f]{12}\.md$//' | paste -sd' ' -)" = "feature-designer feature-fixer feature-validator feature-worker" ] || fail "N1: 정의 이름이 feature-<역할>-<12자리>.md 가 아님: $(ls "$DEFS")"
for f in "$DEFS"/*.md; do
  name="$(basename "$f" .md)"
  grep -qx "name: $name" "$f" && grep -Fq 'managed-by: feature-skill native-agent' "$f" || fail "N1: 정의의 name 필드·관리 표식이 파일 이름과 맞지 않음: $f"
  [ "$(sed "s/^name: $name\$/name: ${name%-*}/" "$f" | shasum -a 256 | cut -c1-12)" = "${name##*-}" ] || fail "N1: 이름의 해시가 역할 이름으로 렌더링한 내용의 sha256 이 아님: $f"
done
age "$DEFS"/*.md; shared_run "$VA" n1
[ "$RC" = 42 ] || fail "N1: 재시작 뒤 요청을 발행하지 않음(rc $RC)"
request="$(jq -r .request_path "$TREE/.agent-work/native-agent/pending.json")"; validator="$(definition_of validator)"
jq -e --arg n "${validator%.md}" --arg p "$DEFS/$validator" --arg s "$(shasum -a 256 < "$DEFS/$validator" | awk '{print $1}')" \
  '.agent_definition == $n and .agent_definition_path == $p and .agent_definition_sha256 == $s and .role == "VALIDATOR"' "$request" >/dev/null || fail "N1: 요청의 정의 이름·경로·해시가 등록 이름과 다름: $(jq -c '{agent_definition,agent_definition_path}' "$request")"
grep -q "subagent_type: ${validator%.md}," "$TMP/last.log" || fail "N1: dispatch 안내가 등록 이름을 쓰지 않음"
pass "N1: 공용 배치의 정의는 feature-<역할>-<내용 해시> 이름·name 필드로 만들고, 처음 쓴 세션은 요청 전에 멈추며, 재시작 뒤 요청은 그 이름과 해시를 싣는다"

before="$(defs_state)"; shared_start "$VSAME" n2; shared_run "$VSAME" n2
[ "$RC" = 42 ] && [ "$(defs_state)" = "$before" ] || fail "N2: 정의 내용이 같은 다른 버전이 파일을 쓰거나 재시작을 요구함(rc $RC)"
pass "N2: 정의 내용이 같은 다른 버전은 파일을 더하지도 재시작을 요구하지도 않는다"

shared_start "$VB" n3; shared_run "$VB" n3; stopped "N3(템플릿 변경)"
[ "$(defs_state | grep -Fxf <(printf '%s\n' "$before"))" = "$before" ] && [ "$(definition_of worker | wc -l | tr -d ' ')" = 2 ] && [ "$(ls "$DEFS" | wc -l | tr -d ' ')" = 5 ] \
  || fail "N3: 템플릿이 다른 버전이 옛 정의를 바꿨거나 워커 정의 하나만 더하지 않음: $(ls "$DEFS")"
after_b="$(defs_state)"; TREE="$PROJ-feature-n1"; shared_run "$VA" n1
[ "$RC" = 42 ] && [ "$(jq -r .request_path "$TREE/.agent-work/native-agent/pending.json")" = "$request" ] && [ "$(jq -r .state "$request")" = PREPARED ] && [ "$(defs_state)" = "$after_b" ] \
  || fail "N3: 다른 버전의 새 정의가 앞 버전의 PREPARED 요청을 막거나 정의를 바꿈(rc $RC)"
age "$DEFS"/*.md; TREE="$PROJ-feature-n3"; shared_run "$VB" n3; [ "$RC" = 42 ] || fail "N3: 재시작 뒤 요청을 발행하지 않음(rc $RC)"
pass "N3: 템플릿이 다른 버전은 새 파일을 더하고 요청 전에 멈춘다 — 앞 버전의 정의와 PREPARED 요청은 그대로다"

before="$(defs_state)"; config_fixture_set "$CFG" VALIDATOR_MODEL claude-sonnet-5-5; shared_start "$VA" n4; shared_run "$VA" n4; stopped "N4(모델 변경)"
[ "$(defs_state | grep -Fxf <(printf '%s\n' "$before"))" = "$before" ] && [ "$(definition_of validator | wc -l | tr -d ' ')" = 2 ] || fail "N4: 모델 변경이 옛 정의를 고쳐 썼거나 새 정의를 더하지 않음"
config_fixture_set "$CFG" VALIDATOR_MODEL claude-opus-5-5
pass "N4: config.sh 의 모델 변경도 새 파일이다 — 옛 정의는 내용·수정 시각이 그대로다"

PREP="$VA/scripts/native-agent-bridge.sh"; target="$DEFS/$validator"; cp "$target" "$TMP/validator.good"
refuse_definition() { # label — 있는 파일을 거부하고 바꾸지 않는다
  cp "$target" "$TMP/validator.present"
  RC=0; (cd "$PROJ" && bash "$PREP" prepare-agents) > "$TMP/last.log" 2>&1 || RC=$?
  [ "$RC" = 1 ] && grep -q "NATIVE_AGENT_DEFINITION_CONFLICT: $target" "$TMP/last.log" && cmp -s "$target" "$TMP/validator.present" && grep -q 'WORKER .*: unchanged$' "$TMP/last.log" || fail "N5($1): 거부하지 않았거나 파일을 바꿈(rc $RC)"
}
printf -- '---\nname: %s\ndescription: user file\n---\nmine\n' "${validator%.md}" > "$target"; refuse_definition "사용자 파일"
{ cat "$TMP/validator.good"; echo "손으로 더한 줄"; } > "$target"; refuse_definition "표식은 있지만 내용이 다른 파일"
shared_start "$VA" n5; shared_run "$VA" n5
[ "$RC" != 42 ] && [ ! -e "$TREE/.agent-work/native-agent/pending.json" ] && cmp -s "$target" "$TMP/validator.present" || fail "N5: 어긋난 정의 위에서 요청을 발행했거나 파일을 바꿈(rc $RC)"
cat "$TMP/validator.good" > "$target"
(cd "$PROJ" && bash "$PREP" prepare-agents) > "$TMP/last.log" 2>&1 && [ "$(grep -c ': unchanged$' "$TMP/last.log")" = 4 ] || fail "N5: 원래 내용으로 되돌린 뒤에도 거부함"

# 확인과 게시 사이에 끼어드는 다른 실행: ln 이 불리는 순간 대상 파일을 먼저 만든다
mkdir -p "$TMP/race"; printf '#!/usr/bin/env bash\n[ -z "${RACE_CONTENT:-}" ] || [ -e "$2" ] || cat "$RACE_CONTENT" > "$2"\nexec %q "$@"\n' "$(command -v ln)" > "$TMP/race/ln"; chmod +x "$TMP/race/ln"
raced() { # 먼저 생길-내용 — 정의 하나가 없는 상태에서 prepare-agents
  mv "$target" "$TMP/validator.moved"
  RC=0; (cd "$PROJ" && PATH="$TMP/race:$PATH" RACE_CONTENT="$1" bash "$PREP" prepare-agents) > "$TMP/last.log" 2>&1 || RC=$?
  [ -z "$(find "$DEFS" -name '*.tmp*')" ] || fail "N6: 임시 파일이 남음: $(ls "$DEFS")"
}
raced "$TMP/validator.good"; [ "$RC" = 0 ] && cmp -s "$target" "$TMP/validator.good" && ! grep -q 'agent 정의 생성: .*feature-validator' "$TMP/last.log" || fail "N6: 같은 내용이 먼저 생겼는데 실패하거나 자기가 만들었다고 함(rc $RC)"
echo "먼저 만든 다른 내용" > "$TMP/other-definition"
raced "$TMP/other-definition"; [ "$RC" = 1 ] && grep -q "NATIVE_AGENT_DEFINITION_CONFLICT: $target" "$TMP/last.log" && cmp -s "$target" "$TMP/other-definition" || fail "N6: 먼저 생긴 다른 내용을 덮어썼거나 거부하지 않음(rc $RC)"
# 대조를 마친 직후에 끼어드는 다른 실행: 정의를 렌더링하는 동안에는 없던 파일이 다음 확인 때 있다
mv "$target" "$TMP/validator.moved"
RC=0; (cd "$PROJ" && RACE_CONTENT="$TMP/validator.good" bash -c 'set -u; source "$1/scripts/lib/bootstrap.sh"; source "$1/scripts/native-agent-bridge.sh"
  eval "$(declare -f native_definition_expected | sed "1s/native_definition_expected/compared/")"
  native_definition_expected() { compared "$@" && { [ -e "$NATIVE_DEF_PATH" ] || cat "$RACE_CONTENT" > "$NATIVE_DEF_PATH"; }; }
  native_definition_ensure VALIDATOR "$2" medium && [ -z "$NATIVE_DEF_WRITTEN" ]' _ "$VA" claude-opus-5-5) > "$TMP/last.log" 2>&1 || RC=$?
[ "$RC" = 0 ] && cmp -s "$target" "$TMP/validator.good" || fail "N6: 대조 직후 같은 내용이 생겼는데 거부함(rc $RC): $(cat "$TMP/last.log")"
mkdir "$TMP/definitions-moved" && mv "$DEFS"/*.md "$TMP/definitions-moved/"
pids=""; for i in 1 2 3 4 5 6; do (cd "$PROJ" && bash "$PREP" prepare-agents) > "$TMP/prepare-$i.log" 2>&1 & pids="$pids $!"; done
for pid in $pids; do wait "$pid" || fail "N6: 동시 생성 가운데 하나가 실패함: $(cat "$TMP"/prepare-*.log)"; done
cmp -s "$target" "$TMP/validator.good" && [ "$(cat "$TMP"/prepare-*.log | grep -c 'agent 정의 생성: ')" = 4 ] && [ "$(ls -A "$DEFS" | wc -l | tr -d ' ')" = 4 ] || fail "N6: 동시 생성이 정의를 한 번씩만 만들지 않음: $(ls -A "$DEFS")"
pass "N6: 확인과 게시 사이에 생긴 파일은 같은 내용이면 그대로 쓰고 다르면 거부하며, 동시 생성은 정의를 한 번씩만 만든다"

# ---------- T11: 공용 배치 [모의 입력] — 대역 런타임으로 조립한 버전, 같은 초에 파일 .100·시작 .900 ----------
X=$((S0 + 400)); standin_answer "$X" 900000
VS="$(FEATURE_SMOKE_RUNTIME_DIR="$TMP/standin" shared_layout_version "$W/store" 4444444444444444444444444444444444444444 "$TMP/source-a")" || fail "T11: 대역 런타임 버전 조립 실패"
shared_start "$VS" n7
set_ns "$((X * 1000000000 + 100000000))" "$DEFS"/*.md
shared_run "$VS" n7
[ "$RC" = 42 ] && [ "$(jq -r .reason "$TREE/.agent-work/run-state.json")" != NATIVE_AGENT_RESTART_REQUIRED ] && [ -e "$TREE/.agent-work/native-agent/pending.json" ] \
  || fail "T11: 공용 배치에서 시작보다 앞선 정의인데 요청을 발행하지 않음(rc $RC, $(jq -c '{status,reason}' "$TREE/.agent-work/run-state.json"))"
pass "T11 [모의 입력]: 공용 배치도 같은 판정이다 — 같은 초에 파일 .100·시작 .900 이면 재시작 없이 요청을 발행한다(exit 42)"
[ ! -s "$CLI_LOG" ] || fail "N: 모델 CLI 가 불림: $(cat "$CLI_LOG")"
[ -z "$(ls "$AGENTS" | grep -E -- '-[0-9a-f]{12}\.md$')" ] || fail "N: 프로젝트 사본의 정의에 해시 이름이 생김"
pass "N5: 같은 이름의 사용자 파일·내용이 다른 관리 파일은 거부하고 그대로 둔다(요청 없음)"

for d in "$TMP/repo/.agent-work"; do for f in request design implementation approach decisions; do [ ! -e "$d/$f.md" ] || fail "계약 Markdown 파일이 생김: $d/$f.md"; done; done   # 모든 사례에서 다섯 Markdown 계약 파일이 생기지 않는다

# ---------- T12: 문서 — 네 문서가 중단 사유 '시작 후 수정'·'정밀도 부족' 을 안내한다 ----------
for doc in .claude/skills/feature/references/native-agent.md .claude/skills/feature/references/exit-states-resume.md .claude/skills/feature/references/pitfalls.md docs/troubleshooting.md; do
  for label in '시작 후 수정' '정밀도 부족'; do grep -Fq "$label" "$PROJECT_SRC/$doc" || fail "T12: $doc 에 중단 사유 '$label' 이 없음"; done
done
pass "T12: native-agent.md·exit-states-resume.md·pitfalls.md·troubleshooting.md 가 중단 사유 '시작 후 수정'·'정밀도 부족' 을 안내한다"

echo "[SMOKE] native Agent 정의 사전 준비·등록 증거 게이트 — 전부 통과"
