#!/usr/bin/env bash
# =============================================================
# 스모크: Feature Watch 자동 등록(lib/watch-register.sh → bin/feature-watch register). 모델 호출·빌드 없음, 임시 홈·저장소·소스 저장소
# 파일 경로: tests/smoke-watch-register.sh
# 사용법: bash tests/run-smokes.sh smoke-watch-register
#
# 사례:
#   W1. init --plan·실패한 init 은 등록하지 않고, 성공한 init 은 원본을 INIT 으로 등록한다. status·entry 는 등록 기록을 바꾸지 않는다
#   W2. 러너의 일반 실행(DESIGN_MISSING 에서 멈춘 첫 실행)은 원본과 worktree 의 WORK_DIR 을 등록하고, --contract-impact·--record-decision 은 등록 기록을 바꾸지 않는다
#   W3. 등록 기록 디렉터리에 쓸 수 없어도 init·러너의 종료 코드·stdout·FEATURE-RESULT 블록·run-state.json 이 W1·W2 와 같고 WARN 줄이 없다
#   W4. --new 는 이전 부모와 현재 부모 결속을 분리하고 첫 문서 대기부터 AskUserQuestion 을 기록한다
#   W5. init·러너는 임시 디렉터리 아래 저장소를 임시가 아닌 감시 목록에 등록하지 않는다. 임시 홈의 등록과, 원본이 임시가 아닌 임시 worktree 의 등록은 유지한다
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT WORK_DIR CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-watch-register-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
STORE="$FEATURE_SKILL_HOME"; SOURCE="$TMP/source"; REG="$STORE/watch/projects.json"; mkdir -p "$TMP/bin"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -30 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

export CALLS="$TMP/calls"; : > "$CALLS"
for cli in claude codex cargo; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH"

shared_layout_repository "$SOURCE" || fail "소스 저장소 준비 실패"
shared_layout_manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$FEATURE_SMOKE_RUNTIME_DIR" B > "$TMP/out" 2>&1 || fail "버전 B 설치 실패"

run_at() { # dir args… → RC, 출력 $TMP/out
  local dir="$1"; shift
  RC=0; (cd "$dir" && shared_layout_manage "$STORE/bin/feature-skill" "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
reg_sum() { if [ -e "$REG" ]; then shasum -a 256 < "$REG"; else echo none; fi; }
entry_of() { jq -c --arg p "$1" '[.projects[] | select(.path == $p)]' "$REG" 2>/dev/null; } # path → 그 경로의 항목 배열
same_reg() { # label args… — 명령이 등록 기록을 바꾸지 않는가(실행 디렉터리는 $AT)
  local label="$1" before; shift
  before="$(reg_sum)"; run_at "$AT" "$@"
  [ "$(reg_sum)" = "$before" ] || fail "$label: 등록 기록이 바뀜(rc $RC): $(cat "$REG")"
}

# 같은 순서의 명령을 <parent>/proj 에서 실행하고 결과를 <parent>/result 에 남긴다(경로는 <P> 로 바꾼다)
scenario() { # parent
  local parent="$1" p="$1/proj" tree="$1/proj-feature-f1" res="$1/result"
  mkdir -p "$res" && git init -q -b main "$p" || fail "$parent: 준비 실패"
  normal() { sed -E "s|$parent|<P>|g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})?/<TIME>/g" "$1"; } # 경로·시각을 바꾼 사본
  record() { # name — 마지막 명령의 종료 코드·출력
    { echo "rc=$RC"; normal "$TMP/out"; } > "$res/$1"
    ! grep -q WARN "$TMP/out" || fail "$parent: $1 에 WARN 줄이 있다"
  }
  run_at "$p" init; record init
  [ "$RC" = 0 ] || fail "$parent: init 실패(rc $RC)"
  for pair in "TEST_CMD=true" "LINT_CMD=true" CLAUDE_BACKEND=legacy_cli CODEX_BACKEND=legacy_exec; do config_fixture_set "$p/.claude/feature/config.sh" "${pair%%=*}" "${pair#*=}" || fail "설정 실패"; done
  (cd "$p" && git add -A && GIT_AUTHOR_DATE=2026-01-01T00:00:00Z GIT_COMMITTER_DATE=2026-01-01T00:00:00Z git -c user.email=smoke@test -c user.name=smoke commit -qm init) || fail "커밋 실패"
  CHECK_INIT
  run_at "$p" run --feature f1; record run
  [ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" || fail "$parent: 첫 실행이 DESIGN_MISSING 으로 멈추지 않음(rc $RC)"
  normal "$tree/.agent-work/run-state.json" > "$res/run-state.json" || fail "run-state.json 없음"
  CHECK_RUN
  AT="$p"; same_reg "$parent: --contract-impact" run --feature f1 --contract-impact; record impact
  echo '{}' > "$parent/bad-decision.json"
  same_reg "$parent: --record-decision" run --feature f1 --record-decision "$parent/bad-decision.json"; record decision
  [ "$RC" != 0 ] || fail "$parent: 잘못된 --record-decision 이 성공함"
  [ ! -s "$CALLS" ] || fail "$parent: 모델 CLI 가 불렸다: $(cat "$CALLS")"
}

# ===== W1·W2 =====
A="$TMP/a"; mkdir -p "$A/plan" "$A/plain"
git init -q -b main "$A/plan/proj" || fail "W1: 준비 실패"
run_at "$A/plan/proj" init --plan
[ "$RC" = 0 ] && [ ! -e "$REG" ] || fail "W1: init --plan 이 등록함(rc $RC)"
run_at "$A/plain" init
[ "$RC" = 1 ] && [ ! -e "$REG" ] || fail "W1: git 밖의 실패한 init 이 등록함(rc $RC)"
CHECK_INIT() {
  [ "$(entry_of "$A/proj" | jq -r '[.[] | "\(.status) \(.added_via) \(.git_common_dir == $c)"] | join(",")' --arg c "$A/proj/.git")" = "ACTIVE INIT true" ] \
    || fail "W1: 성공한 init 이 원본을 INIT 으로 등록하지 않음: $(cat "$REG" 2>/dev/null)"
  AT="$A/proj"; same_reg "W1: status" status; same_reg "W1: entry" entry
  AT="$A/plan/proj"; same_reg "W1: 초기화하지 않은 저장소의 status" status
}
CHECK_RUN() {
  [ "$(entry_of "$A/proj" | jq -r --arg t "$A/proj-feature-f1" '[.[] | .work_dir_hints[$t]] | join(",")')" = .agent-work ] \
    && [ "$(jq '.projects | length' "$REG")" = 1 ] || fail "W2: 일반 실행이 worktree 의 WORK_DIR 을 등록하지 않음: $(cat "$REG")"
}
scenario "$A"
pass "W1: init --plan·실패한 init·status·entry 는 등록하지 않고 성공한 init 만 원본을 INIT 으로 등록한다"
pass "W2: 일반 실행은 원본과 worktree 의 WORK_DIR 을 등록하고 --contract-impact·--record-decision 은 등록 기록을 바꾸지 않는다"

# ===== W3 =====
B="$TMP/b"; kept="$(reg_sum)"
chmod 555 "$STORE/watch" || fail "W3: 쓰기 권한을 거두지 못함"
CHECK_INIT() { [ "$(reg_sum)" = "$kept" ] || fail "W3: 쓸 수 없는 등록 기록이 바뀜"; }
CHECK_RUN() { [ "$(reg_sum)" = "$kept" ] || fail "W3: 쓸 수 없는 등록 기록이 바뀜"; }
scenario "$B"
chmod 755 "$STORE/watch"
for name in init run run-state.json impact decision; do
  cmp -s "$A/result/$name" "$B/result/$name" || fail "W3: $name 이 등록할 수 있을 때와 다름: $(diff "$A/result/$name" "$B/result/$name" | head -10)"
done
pass "W3: 등록 기록에 쓸 수 없어도 init·러너의 종료 코드·출력·FEATURE-RESULT 블록·run-state.json 이 같고 WARN 줄이 없다"

# ===== W4 =====
# --new archives the old binding, then binds only the session which starts the new run.
AW="$A/proj-feature-f1/.agent-work"
printf '%s\n' '{"session_id":"previous-parent"}' > "$AW/parent-sessions.jsonl"
CLAUDE_CODE_SESSION_ID=new-parent run_at "$A/proj" run --feature f1 --new --archive-as watch-restart
[ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" || fail "W4: --new 가 DESIGN_MISSING 으로 멈추지 않음(rc $RC)"
jq -es 'map(.session_id) == ["previous-parent"]' "$AW/archive/watch-restart/parent-sessions.jsonl" >/dev/null \
  || fail "W4: archive 에 이전 부모 세션만 있어야 함"
jq -es 'map([.session_id,.kind]) == [["new-parent","new"]]' "$AW/parent-sessions.jsonl" >/dev/null \
  || fail "W4: 문서 대기 중 새 부모 세션 결속 없음"
jq -nc --arg cwd "$A/proj" '{cwd:$cwd,hook_event_name:"PreToolUse",tool_name:"AskUserQuestion",tool_use_id:"test-restart",session_id:"new-parent"}' \
  | CLAUDE_PROJECT_DIR="$A/proj" bash "$A/proj/.claude/hooks/feature_watch_question.sh"
jq -es 'map(.state) == ["pending"]' "$AW"/user-questions/*.json >/dev/null \
  || fail "W4: 재시작 직후 문서 대기에서 새 질문이 기록되지 않음"
[ ! -s "$CALLS" ] || fail "W4: 모델 CLI 가 불렸다: $(cat "$CALLS")"
pass "W4: --new 는 이전 결속만 archive 하고 문서 대기 전 현재 부모를 새 실행에 결속한다"

# ===== W5 =====
# 실제 홈에 쓰지 않게, 등록 실행 파일은 받은 인자만 적는 대역이고 임시가 아닌 위치는 없는 경로(/no-such-root)다.
REAL=/no-such-root; REGISTERED="$TMP/registered"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$REGISTERED" > "$TMP/bin/feature-watch" && chmod +x "$TMP/bin/feature-watch" || fail "W5: 대역 준비 실패"
registered() { # [NAME=value...] -- function args… → stdout: 등록 실행 파일이 받은 인자
  : > "$REGISTERED"
  (while [ "$1" != -- ]; do export "${1?}"; shift; done; shift
    runtime_bin() { printf '%s\n' "$TMP/bin/$1"; }
    ROOT="$A/proj-feature-f1"; WORK_DIR=.agent-work
    . "$PROJECT_SRC/.claude/skills/feature/scripts/lib/watch-register.sh" && "$@") || fail "W5: 등록 함수가 실패를 돌려줌: $*"
  cat "$REGISTERED"
}
refused() { # label NAME=value... — init 과 러너가 모두 등록하지 않는가
  local label="$1" calls; shift
  calls="$(registered "$@" -- watch_register_init "$A/proj")$(registered "$@" -- watch_register_run)"
  [ -z "$calls" ] || fail "W5: 임시 저장소를 $label 에 등록함: $calls"
}
refused "FEATURE_SKILL_HOME" FEATURE_SKILL_HOME="$REAL/store"
refused "XDG_DATA_HOME" FEATURE_SKILL_HOME= XDG_DATA_HOME="$REAL/data"
refused "기본 홈" FEATURE_SKILL_HOME= XDG_DATA_HOME= HOME="$REAL/home"
FIXED="$(mktemp -d /tmp/smoke-watch-register-XXXXXX)" || fail "W5: /tmp 아래 위치 준비 실패"
trap 'shared_layout_remove "$TMP" "$FIXED"' EXIT
for made_in in "$FIXED" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"; do
  [ -n "$made_in" ] || continue
  (git() { echo "$made_in/proj/.git"; }; refused "저장소를 만든 때($made_in)와 TMPDIR 이 다른 실행의 홈" FEATURE_SKILL_HOME="$REAL/store" TMPDIR="$REAL/tmp") || exit 1
done
init_call="register --via INIT --path $A/proj"; run_call="register --via RUN --worktree $A/proj-feature-f1 --work-dir .agent-work"
[ "$(registered -- watch_register_init "$A/proj")" = "$init_call" ] && [ "$(registered -- watch_register_run)" = "$run_call" ] || fail "W5: 임시 홈의 등록을 막음"
[ "$(git() { echo "$REAL/proj/.git"; }; registered FEATURE_SKILL_HOME="$REAL/store" -- watch_register_run)" = "$run_call" ] || fail "W5: 원본이 임시가 아닌 임시 worktree 의 등록을 막음"
pass "W5: 임시 저장소는 임시가 아닌 감시 목록에 자동 등록하지 않고, 임시 홈과 임시가 아닌 원본의 등록은 유지한다"
