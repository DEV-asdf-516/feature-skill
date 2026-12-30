#!/usr/bin/env bash
# 계약 작성 검사용 피처 프로젝트를 준비한다. source 전용.
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-contract-authoring-$$"
mkdir -p "$TMP/work/proj/.claude/hooks" "$TMP/work/proj/.claude/skills"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"; SRC="$WORK/proj"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
FC_BIN="$SKILL_SRC/bin/feature-contract"
fc() { "$FC_BIN" "$@"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }

cp -R "$SKILL_SRC" "$SRC/.claude/skills/feature" && config_fixture_reset "$SRC/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$SRC/.claude/hooks/" 2>/dev/null || echo "core rules" > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
mkdir -p "$SRC/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
CFG="$SRC/.claude/skills/feature/config.sh"
sed -i.bak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN="true"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND="legacy_exec"|; s|^CODEX_BIN=.*|CODEX_BIN="true"|; s/^TEST_CMD=.*/TEST_CMD="true"/; s/^LINT_CMD=.*/LINT_CMD="true"/' "$CFG" && rm -f "$CFG.bak"
RUN="$SRC/.claude/skills/feature/scripts/feature-run.sh"
cd "$SRC" || exit 1
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
mkdir -p src && echo base > src/a.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline

WT="$WORK/proj-feature-f1"; AW="$WT/.agent-work"
run() { # [feature-id] [인자…] → exit, 로그 $TMP/run.log
  local id="${1:-f1}"; [ "$#" -eq 0 ] || shift
  (cd "$SRC" && bash "$RUN" --feature "$id" "$@") > "$TMP/run.log" 2>&1; echo $?
}
reason() { jq -r .reason "${1:-$AW}/run-state.json"; }
put_draft() { # contract-json — 현재 정본 sha 를 base 로 하는 초안
  fc encode "$1" > "$AW/contract-draft.toon" || fail "초안 encode 실패: $1"
  sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
}
park_draft() { # 남은 초안을 다음 사례에 넘기지 않게 치운다(삭제 없이 이동)
  mkdir -p "$TMP/parked"; local n; n="$(date +%s%N 2>/dev/null || date +%s)-$RANDOM"
  [ ! -f "$AW/contract-draft.toon" ] || mv "$AW/contract-draft.toon" "$TMP/parked/$n.toon"
  [ ! -f "$AW/contract-draft.base" ] || mv "$AW/contract-draft.base" "$TMP/parked/$n.base"
}
snapshot() { for f in feature-contract.json contract-state.json decisions.jsonl; do [ ! -f "$AW/$f" ] || cp "$AW/$f" "$TMP/snap-$f"; done; }
