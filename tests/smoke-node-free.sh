#!/usr/bin/env bash
# =============================================================
# 스모크: Node.js 없는 PATH 에서 운영 진입점 전부가 동작한다 (모델 호출 0회 — 가짜 App Server 는 Python, 임시 저장소)
# 파일 경로: tests/smoke-node-free.sh
# 사용법: bash tests/smoke-node-free.sh   (tests/run-smokes.sh 가 스테이징한 Rust 런타임을 쓴다)
#
# PATH 는 필요한 도구(bash·coreutils·jq·git·python3·uuidgen·envsubst …)의 심볼릭 링크만 둔 임시 디렉터리와 스테이징된 런타임 위치뿐이다 — node 는 없다.
# 환경의 CODEX_APP_SERVER_NODE_BIN 은 호출되면 기록을 남기는 탐침이고, 스킬 사본의 config.sh 에는 없는 경로로 남겨 둔다(어느 쪽도 읽히거나 실행되지 않아야 한다).
# 가짜 codex 는 tests/fake-codex-app-server.py 다.
# 사례:
#   NF0. 그 PATH 에서 command -v node 가 실패한다(전제)
#   NF1. 계약 명령 — version·decode·encode·canon --sha·check 와 Shell 래퍼(feature_contract), 계약 fixture 작성·수용
#   NF2. 러너 G0 — native · legacy · app_server backend 설정 각각에서 G0 를 지나 DESIGN_MISSING(모델 0회)
#   NF3. --contract-draft · --contract-impact — 세 설정 각각의 피처 worktree 에서 exit 0
#   NF4. codex-app-server.sh — run(읽기 전용 역할 호출)·hooks·reconcile(불명 호출 복구 뒤 재실행은 새 turn 없이 결과 사용)
#   NF5. 운영 스크립트(스킬 scripts/·config.sh·install.sh·.claude/hooks)에 node·.mjs 진입점·vendor 경로·CODEX_APP_SERVER_NODE_BIN 참조가 없다
#        (예외: install.sh 의 남은 CODEX_APP_SERVER_NODE_BIN 안내, Rust 런타임으로 대체돼 한 줄 안내만 남은 vendor 파일 — 대체된 .mjs 는 지워졌다)
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/config-fixture.sh"
source "$ROOT/tests/runtime-fixture.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-node-free-XXXXXX")"; WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
fails=0
ok() { echo "[OK] $*"; }
fail() { echo "[FAIL] $*" >&2; fails=$((fails + 1)); }
die() { echo "[SMOKE FAIL] $*" >&2; exit 1; }

# ---- Node 없는 도구 디렉터리
NFBIN="$WORK/nf-bin"; mkdir -p "$NFBIN"
for tool in bash sh env cat cp mv rm mkdir rmdir ln ls find grep egrep sed awk tr cut head tail wc sort uniq tee date sleep mktemp \
            dirname basename pwd readlink realpath stat touch chmod chown jq git python3 uuidgen envsubst shasum sha256sum perl od xxd \
            printf test expr kill ps pgrep comm paste diff cmp xargs true false seq tac rev uname id hostname dd nohup cksum fold \
            iconv file whoami getconf mkfifo sync install tput less more column join split csplit nl ed; do
  p="$(command -v "$tool" 2>/dev/null)" || continue
  case "$p" in /*) ln -s "$p" "$NFBIN/$tool" ;; esac
done
NODE_PROBE="$WORK/node-probe"; printf '#!/bin/sh\necho "node $*" >> %q\nexit 1\n' "$WORK/node-calls" > "$NODE_PROBE"; chmod +x "$NODE_PROBE"
nf() { env PATH="$NFBIN:$FEATURE_SMOKE_RUNTIME_DIR" CODEX_APP_SERVER_NODE_BIN="$NODE_PROBE" "$@"; }

# ---- NF0
nf bash -c 'command -v node' >/dev/null 2>&1 && die "NF0: Node 없는 PATH 에서 node 가 보인다"
nf bash -c 'command -v jq && command -v git && command -v python3' >/dev/null 2>&1 || die "NF0: Node 없는 PATH 에 기본 도구(jq·git·python3)가 없다"
head -1 "$ROOT/tests/fake-codex-app-server.py" | grep -q python3 || die "NF0: 가짜 App Server 가 Python 이 아니다"
ok "NF0: Node 없는 PATH(command -v node 실패) — 가짜 App Server 는 Python"

# ---- 스킬 사본 세 개(backend 설정별)와 프로젝트
STUB_LOG="$WORK/cli-calls"; : > "$STUB_LOG"
for cli in claude codex-exec; do printf '#!/bin/sh\necho "%s $*" >> %q\nexit 1\n' "$cli" "$STUB_LOG" > "$WORK/$cli"; chmod +x "$WORK/$cli"; done
FAKE="$ROOT/tests/fake-codex-app-server.py"
setup_project() { # name claude-backend codex-backend codex-bin → $WORK/<name>
  local proj="$WORK/$1" skill
  mkdir -p "$proj/.claude/hooks" "$proj/.claude/skills"
  cp -R "$ROOT/.claude/skills/feature" "$proj/.claude/skills/feature" && config_fixture_reset "$proj/.claude/skills/feature/config.sh" || die "스킬 복사 실패"
  skill="$proj/.claude/skills/feature"
  runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$skill/bin" || die "런타임 복사 실패: $RUNTIME_ARTIFACT_DETAIL"
  echo "core rules" > "$proj/.claude/hooks/core_rules.md"; printf '{"hooks":{}}\n' > "$proj/.claude/settings.json"
  sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"$2\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$WORK/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"$3\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$4\"|; \
    s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; \
    s/^REVIEWER_CLI=.*/REVIEWER_CLI=\"codex\"/; s/^REVIEWER_MODEL=.*/REVIEWER_MODEL=\"gpt-5.6-sol\"/" "$skill/config.sh" && rm -f "$skill/config.sh.bak"
  printf 'CODEX_APP_SERVER_NODE_BIN="%s"\n' "$WORK/no-such-node" >> "$skill/config.sh"   # 남은 옛 설정(없는 경로) — 읽히지 않아야 한다(막지도 않는다)
  mkdir -p "$proj/.codex/hooks" && cp "$ROOT/.codex/hooks/worker_guard.sh" "$proj/.codex/hooks/worker_guard.sh"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"bash .codex/hooks/worker_guard.sh"}]}]}}\n' > "$proj/.codex/hooks.json"
  ( cd "$proj" && git init -q -b main && printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore && mkdir -p src && echo base > src/widget.sh \
    && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline ) || die "프로젝트 준비 실패: $1"
}

# ---- NF1. 계약 명령
setup_project nf1 legacy_cli legacy_exec "$WORK/codex-exec"
P1="$WORK/nf1"; FC="$P1/.claude/skills/feature/bin/feature-contract"; TPL="$P1/.claude/skills/feature/templates/feature-contract.toon"
out="$(nf "$FC" version)" && jq -e '.schema_version and .toon == "4.4.0"' <<< "$out" >/dev/null && ok "NF1: version" || fail "NF1: version — $out"
nf "$FC" decode "$TPL" > "$WORK/tpl.json" 2> "$WORK/nf1.err"; rc=$?
[ "$rc" = 0 ] && ok "NF1: decode(템플릿, exit 0)" || fail "NF1: decode(템플릿) 이 exit 0 이 아니다 — exit $rc $(cat "$WORK/nf1.err")"
mkdir -p "$P1/.agent-work"
( cd "$P1" && nf bash -c 'source "$1/tests/contract-fixture.sh" && contract_fixture_impl "$2" nf1 "01-core:src/widget.sh:tests/widget-test.sh" && contract_fixture_accept "$2" nf1 1' _ "$ROOT" "$P1" ) > "$WORK/nf1.log" 2>&1 \
  && [ -f "$P1/.agent-work/feature-contract.json" ] && ok "NF1: 계약 fixture 작성·수용(contract_draft_accept)" || fail "NF1: fixture 작성·수용 — $(tail -5 "$WORK/nf1.log")"
nf "$FC" encode "$P1/.agent-work/feature-contract.json" > "$WORK/c.toon" && nf "$FC" decode "$WORK/c.toon" > "$WORK/c.json" && cmp -s "$WORK/c.json" "$P1/.agent-work/feature-contract.json" \
  && ok "NF1: encode → decode 왕복" || fail "NF1: encode/decode 왕복 불일치"
sha="$(nf "$FC" canon --sha "$P1/.agent-work/feature-contract.json")" && [ "${#sha}" -ge 64 ] && ok "NF1: canon --sha" || fail "NF1: canon --sha — $sha"
( cd "$P1" && nf bash -c 'source "$1" && contract_stage_gate IMPL nf1' _ "$P1/.claude/skills/feature/scripts/lib/bootstrap.sh" ) > "$WORK/nf1c.log" 2>&1 \
  && ok "NF1: 래퍼 경유 check(contract_stage_gate IMPL)" || fail "NF1: 래퍼 check — $(tail -5 "$WORK/nf1c.log")"

# ---- NF2·NF3. 러너 G0 과 읽기 전용 계약 모드 — backend 설정 세 가지
for setting in native:native:app_server:"$FAKE" legacy:legacy_cli:legacy_exec:"$WORK/codex-exec" app_server:legacy_cli:app_server:"$FAKE"; do
  IFS=: read -r name cb xb bin <<< "$setting"
  setup_project "proj-$name" "$cb" "$xb" "$bin"
  P="$WORK/proj-$name"; WT="$WORK/proj-$name-feature-nf$name"
  (cd "$P" && nf bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "nf$name") > "$WORK/run-$name.log" 2>&1; rc=$?
  [ "$rc" = 3 ] && grep -q DESIGN_MISSING "$WORK/run-$name.log" && ! grep -q 'RUNTIME_ARTIFACT_INVALID\|ENV_ERROR' "$WORK/run-$name.log" \
    && ok "NF2($name): 러너가 G0 를 지나 DESIGN_MISSING" || fail "NF2($name): exit $rc — $(tail -5 "$WORK/run-$name.log")"
  # 피처 worktree 에는 .claude/ 가 없다(무시 대상) — 프로젝트의 스킬 로더로 수용한다(러너의 수용 함수 contract_draft_accept)
  ( cd "$WT" && nf bash -c 'source "$1/tests/contract-fixture.sh" && contract_fixture_impl "$2" "$3" "01-core:src/widget.sh:tests/widget-test.sh" && source "$4" && contract_draft_accept "$3" 1' \
      _ "$ROOT" "$WT" "nf$name" "$P/.claude/skills/feature/scripts/lib/bootstrap.sh" ) > "$WORK/fx-$name.log" 2>&1 && [ -f "$WT/.agent-work/feature-contract.json" ] \
    || fail "NF3($name): 계약 fixture — $(tail -5 "$WORK/fx-$name.log")"
  (cd "$P" && nf bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "nf$name" --contract-draft) > "$WORK/draft-$name.log" 2>&1; rc=$?
  [ "$rc" = 0 ] && [ -f "$WT/.agent-work/contract-draft.toon" ] && ok "NF3($name): --contract-draft" || fail "NF3($name): --contract-draft exit $rc — $(tail -5 "$WORK/draft-$name.log")"
  (cd "$P" && nf bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "nf$name" --contract-impact) > "$WORK/impact-$name.log" 2>&1; rc=$?
  [ "$rc" = 0 ] && ok "NF3($name): --contract-impact" || fail "NF3($name): --contract-impact exit $rc — $(tail -5 "$WORK/impact-$name.log")"
done

# ---- NF4. codex-app-server.sh run · hooks · reconcile (Python 가짜 App Server)
P="$WORK/proj-app_server"; LOADER="$P/.claude/skills/feature/scripts/lib/bootstrap.sh"; CAS="$P/.claude/skills/feature/scripts/codex-app-server.sh"
SCHEMA="$P/.claude/skills/feature/schemas/impl-review.schema.json"
export FAKE_LOG="$WORK/fake.log" FAKE_STATE="$WORK/fake-state"; : > "$FAKE_LOG"; mkdir -p "$FAKE_STATE"
REPLY='{"verdict":"APPROVE","summary":"ok","issues":[]}'; printf '%s' "$REPLY" > "$FAKE_STATE/reply-default.txt"
ro_call() { # key out
  (cd "$P" && nf bash -c 'set -e; source "$1"; run_readonly_json_role REVIEWER "$2" "smoke-$2" "$3" "$4" prompt ""' _ "$LOADER" "$1" "$SCHEMA" "$2")
}
ro_call nf4 "$WORK/nf4.json" > "$WORK/nf4.log" 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$WORK/nf4.json" 2>/dev/null)" = "$REPLY" ] && [ "$(grep -c '^rpc turn/start ' "$FAKE_LOG")" = 1 ] \
  && ok "NF4: run — 읽기 전용 역할 호출이 Rust 런타임으로 결과를 받음" || fail "NF4: run exit $rc — $(tail -8 "$WORK/nf4.log")"
(cd "$P" && nf bash "$CAS" hooks) > "$WORK/hooks.log" 2>&1; rc=$?
[ "$rc" = 0 ] && grep -q '^판정: PASS' "$WORK/hooks.log" && ok "NF4: hooks — PASS" || fail "NF4: hooks exit $rc — $(cat "$WORK/hooks.log")"
: > "$FAKE_LOG"
FAKE_SCENARIO=crash_after_turn_started ro_call nf4u "$WORK/nf4u.json" > "$WORK/nf4u.log" 2>&1 && fail "NF4: 서버가 turn 도중 죽었는데 호출이 성공함"
(cd "$P" && nf bash "$CAS" reconcile nf4u) > "$WORK/recon.json" 2> "$WORK/recon.err"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .verdict "$WORK/recon.json" 2>/dev/null)" = RECOVERED ] && ok "NF4: reconcile — 불명 호출을 조회로 복구" || fail "NF4: reconcile exit $rc — $(cat "$WORK/recon.json" "$WORK/recon.err")"
ro_call nf4u "$WORK/nf4u.json" > "$WORK/nf4u2.log" 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$WORK/nf4u.json" 2>/dev/null)" = "$REPLY" ] && [ "$(grep -c '^rpc turn/start ' "$FAKE_LOG")" = 1 ] \
  && ok "NF4: 복구된 결과를 새 turn 없이 사용" || fail "NF4: 복구 뒤 재실행 exit $rc, turn/start $(grep -c '^rpc turn/start ' "$FAKE_LOG") — $(tail -5 "$WORK/nf4u2.log")"

# ---- NF5. 운영 스크립트 정적 검색
hits="$(cd "$ROOT" && grep -rnE '\bnode\b|\.mjs\b|vendor/toon|CODEX_APP_SERVER_NODE_BIN' .claude/skills/feature/scripts .claude/skills/feature/config.sh .claude/hooks install.sh 2>/dev/null \
  | grep -v -e '^\.claude/skills/feature/scripts/[^/]*\.mjs:' -e '^\.claude/skills/feature/scripts/vendor/' -e '^install\.sh:[0-9]*:.*CODEX_APP_SERVER_NODE_BIN' \
    -e '^\.claude/skills/feature/scripts/lib/usage-evidence\.jq:[0-9]*:.*node: {s: "r"' -e '^\.claude/skills/feature/scripts/lib/usage-evidence\.jq:[0-9]*:.*\$family == "node"')"
[ -z "$hits" ] && ok "NF5: 운영 스크립트에 node·.mjs·vendor·CODEX_APP_SERVER_NODE_BIN 참조 없음" || fail "NF5: 운영 스크립트의 Node 참조: $hits"
for f in "$ROOT"/.claude/skills/feature/scripts/*.mjs "$ROOT"/.claude/skills/feature/scripts/vendor/toon/*; do
  [ -e "$f" ] || continue
  [ "$(wc -l < "$f" | tr -d ' ')" -le 1 ] || fail "NF5: 대체된 파일에 본문이 남아 있다: $f"
done

# ---- 공통: node·모델 CLI 는 한 번도 불리지 않았다
[ ! -s "$WORK/node-calls" ] && ok "node 실행 0회(CODEX_APP_SERVER_NODE_BIN 탐침 미호출)" || fail "node 가 실행됨: $(cat "$WORK/node-calls")"
[ ! -s "$STUB_LOG" ] && ! grep -q '^EXEC ' "$FAKE_LOG" && ok "claude CLI·codex exec 0회" || fail "모델 CLI 가 호출됨: $(cat "$STUB_LOG") $(grep '^EXEC ' "$FAKE_LOG")"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails"; exit 1; }
echo "smoke-node-free: 모두 통과"
