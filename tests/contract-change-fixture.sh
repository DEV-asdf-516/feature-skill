#!/usr/bin/env bash
# =============================================================
# tests/contract-change-fixture.sh — 계약 변경 게이트 스모크의 공용 준비: 임시 저장소·mock·피처 준비와 실행·계획 조회 도우미
# tests/smoke-contract-change.sh · smoke-contract-change-review-regressions.sh 가 source 한다. 직접 실행하지 않는다.
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-contract-change-$$"
mkdir -p "$TMP/work" "$TMP/bin" "$TMP/mock"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"
[ -n "${SMOKE_KEEP:-}" ] || trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/config-fixture.sh"
FC_BIN="$SKILL_SRC/bin/feature-contract"
fc() { "$FC_BIN" "$@"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }

P="$WORK/p"; mkdir -p "$P/.claude/hooks" "$P/.claude/skills" "$P/src"
cp -R "$SKILL_SRC" "$P/.claude/skills/feature" && config_fixture_reset "$P/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$P/.claude/hooks/" 2>/dev/null || echo "core rules" > "$P/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$P/.claude/settings.json"
mkdir -p "$P/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$P/.codex/hooks/worker_guard.sh" && chmod +x "$P/.codex/hooks/worker_guard.sh"
CFG="$P/.claude/skills/feature/config.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; \
  s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^REVIEWER_CLI=.*|REVIEWER_CLI=\"codex\"|; s|^FIXER_CLI=.*|FIXER_CLI=\"claude\"|" "$CFG" && rm -f "$CFG.bak"
sed -i.bak 's|^BASELINE_CHECK=.*|BASELINE_CHECK="0"|' "$CFG" && rm -f "$CFG.bak"
printf '.agent-work/\n.claude/\n.codex/\n' > "$P/.gitignore"
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  printf '%s\n' '/검사 자료.txt' '/검사 보고.txt' >> "$P/.gitignore"
fi
for f in a b c d e; do echo "base $f" > "$P/src/$f.txt"; done
if [ "${RECOVERY_LATE_FIXTURE:-0}" = 1 ]; then
  mkdir -p "$P/tests"
  cat > "$P/tests/recovery-late.sh" <<'RECOVERY_LATE'
#!/usr/bin/env bash
set -eu
grep -qx ready "검사 자료.txt"
printf 'check ran\n' > "검사 보고.txt"
need=1
if grep -Fxq 'worker 05-next' src/e.txt; then need=3; fi
test "$(grep -Fxc 'worker 01-core' src/a.txt)" -ge "$need"
RECOVERY_LATE
  chmod +x "$P/tests/recovery-late.sh"
fi
( cd "$P" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline ) || fail "저장소 준비 실패"
export MOCK_LOG="$TMP/mock/calls.log" MOCK_STATE="$TMP/mock" MOCK_FC="$FC_BIN"; : > "$MOCK_LOG"
export MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$P/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$P/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
# codex: 검증자 PASS · 워커(범위 첫 파일에 한 줄 — $MOCK_STATE/fail-NN 이 있으면 아무것도 쓰지 않고 실패) · 리뷰어 APPROVE
cat > "$TMP/bin/codex" <<'EOM'
#!/usr/bin/env bash
out=""; schema=""; prompt=""; thread="mock-thread-$$"
case " $* " in *" --help "*) echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0;; esac
while [ "$#" -gt 0 ]; do case "$1" in
  -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; -m|-c|--sandbox) shift 2;; mock-thread-*) thread="$1"; shift;; *) prompt="$1"; shift;;
esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
case "$schema" in
  *'"blocking_issues"'*) echo validator >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/block" ]; then mv "$MOCK_STATE/block" "$MOCK_STATE/block.used"
      printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$MOCK_CONTRACT" > "$out"
    else printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"; fi;;
  *'"context_updates"'*)
    unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"; n="${unit%%-*}"
    file="$(printf '%s\n' "$prompt" | sed -n 's/^\[UNIT SCOPE\] \({.*}\).*$/\1/p' | head -1 | jq -r '.files[0]')"
    echo "worker $unit" >> "$MOCK_LOG"
    [ ! -f "$MOCK_STATE/fail-$n" ] || exit 9
    if [ "$unit" = 04-wip ] && [ -f "$MOCK_STATE/partial-04" ]; then
      grep -Fxq 'partial work' "$file" || echo 'partial work' >> "$file"
    elif [ "$unit" != 04-wip ] || [ ! -f "$MOCK_STATE/recovery-gap-04" ] || ! grep -Fxq "worker $unit" "$file"; then
      echo "worker $unit" >> "$file"
    fi
    if [ -f "$MOCK_STATE/undecided-$n" ]; then
      mv "$MOCK_STATE/undecided-$n" "$MOCK_STATE/undecided-$n.used"
      printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"%s","paths":["%s"],"decision_needed":"Which state?","options":["A","B"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' "$file" "$file" > "$out"; exit 0
    fi
    printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out";;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; [ ! -f "$MOCK_STATE/review-fail" ] || exit 9; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo unknown >> "$MOCK_LOG"; exit 1;;
esac
EOM
# claude: 디자이너 — $MOCK_STATE/designer.jq 가 있으면 최신 candidate 에 적용하고 B-01 disposition 을 쓴다. 없으면 실패(exit 9)
cat > "$TMP/bin/claude" <<'EOM'
#!/usr/bin/env bash
echo designer >> "$MOCK_LOG"
[ -f "$MOCK_STATE/designer.jq" ] || exit 9
cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
"$MOCK_FC" decode "$cand" | jq -f "$MOCK_STATE/designer.jq" > "$MOCK_STATE/cand.json" && "$MOCK_FC" encode "$MOCK_STATE/cand.json" > "$cand"
printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"fixed"}\n' > "$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
printf '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"smoke","usage":{}}\n'
EOM
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

ID=""; WT=""; AW=""
use() { ID="$1"; WT="$WORK/p-feature-$1"; AW="$WT/.agent-work"; : > "$MOCK_LOG"; }
run() { (cd "$P" && contract_fixture_approved_run "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" "$@") > "$TMP/run.log" 2>&1; echo $?; }
calls() { paste -sd'|' "$MOCK_LOG"; }
reason() { grep -o '^\[FEATURE-RESULT v1\] exit=[0-9]* status=[A-Z_]* reason=[A-Z_]*' "$TMP/run.log" | tail -1 | sed 's/.*reason=//'; } # 마지막 결과 블록(적용·답 기록 모드는 run-state 를 쓰지 않는다)
put() { fc encode "$1" > "$AW/contract-draft.toon" || fail "초안 encode 실패"; sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"; }
expect() { # 이름 기대-exit 기대-reason [옵션…]
  local name="$1" want="$2" why="$3" rc; shift 3
  rc="$(run "$@")"
  [ "$rc" = "$want" ] && { [ "$why" = - ] || [ "$(reason)" = "$why" ]; } || { tail -25 "$TMP/run.log" >&2; fail "$name: exit ${want}·${why} 기대, 실제 ${rc}·$(reason)"; }
}
# 권위 상태 지문: 정본·state·원장·체크포인트·unit 기록·lock·요청·작업 트리
auth_sum() {
  ( cd "$AW" && for f in feature-contract.json contract-state.json decisions.jsonl consensus-design.json consensus-impl.json implementation-units.lock.json feature-scope.lock.json \
       units/*/done.json units/*/contract/contract.json native-agent/pending.json native-agent/requests/*.json; do [ -f "$f" ] && printf '%s %s\n' "$f" "$(sha < "$f")"; done
    cd "$WT" && git status --porcelain && find src -type f -exec shasum -a 256 {} + | LC_ALL=C sort ) 2>/dev/null
}
plan_json() { (cd "$P" && bash "$P/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" --contract-impact --json) 2> "$TMP/impact.err"; }
UNITS=("01-core:src/a.txt:tests/a.sh" "02-more:src/b.txt:tests/b.sh" "03-last:src/c.txt:tests/c.sh")
TRUE_TESTS='.units[].targeted_test.argv = ["true"]'

fake_request() { # state
  local tree; tree="$(cd "$WT" && source "$P/.claude/skills/feature/scripts/lib/bootstrap.sh" >/dev/null 2>&1 && snapshot_worktree_tree)"
  jq -n --arg r "$ND/requests/native-smoke.json" --arg st "$1" --arg pre "$tree" \
    '{version:1, request_id:"native-smoke", state:$st, role:"WORKER", backend:"claude_native", slot:"WORKER|unit|02-more", request_path:$r, pre_tree:$pre}' > "$ND/requests/native-smoke.json"
  jq -n --arg r "$ND/requests/native-smoke.json" '{version:1, request_id:"native-smoke", request_path:$r, slot:"WORKER|unit|02-more", role:"WORKER"}' > "$ND/pending.json"
}
GAP_DEC='.approach.decisions += [{id:"DEC-902", implementation_refs:["IMP-002"], mode:"DELEGATED", category:"LOCAL_EXPRESSION", contract:"Use state A.", basis_refs:[], evidence:[], resolved_gap_refs:["02-more#1"]}]'
prep_stopped() { # id — 설계·구현 합의, unit 01 완료, unit 02 워커 실패로 멈춤(피처는 DONE 이 아니다)
  use "$1"
  expect "$1 준비" 3 DESIGN_MISSING
  printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"
  contract_fixture_design "$WT" "$1" "${UNITS[@]}" && expect "$1 설계" 3 IMPL_DOCS_MISSING
  contract_fixture_json "$1" IMPL "${UNITS[@]}" | jq "$TRUE_TESTS" > "$TMP/impl.json"; contract_fixture_write "$WT" "$TMP/impl.json"
  : > "$MOCK_STATE/fail-02"; rc="$(run)"; rm -f "$MOCK_STATE/fail-02"
  [ -f "$AW/units/01-core/done.json" ] || fail "$1 준비: unit 01 미완료"
  ND="$AW/native-agent"; mkdir -p "$ND/requests"
}
stop_for_change() { # 이름 — 일반 실행이 승인 계획(APPROVAL_REQUIRED·UNKNOWN)으로 멈춘다
  local rc; rc="$(run)"
  case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log" >&2; fail "$1: 승인 계획으로 멈추지 않음 ($rc/$(reason))";; esac
}
latest_plan() { ls -t "$AW"/contract-change/plans/*.json | head -1; }
