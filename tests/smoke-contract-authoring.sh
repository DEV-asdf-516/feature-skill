#!/usr/bin/env bash
# =============================================================
# 스모크: 계약 작성·수용과 단계 진입(G0·G1·G2) — 실제 LLM 호출 없음(CLI 는 true), 임시 저장소
# 파일 경로: tests/smoke-contract-authoring.sh
# 사용법: bash tests/smoke-contract-authoring.sh
#
# 단언 범위는 G0·G1·G2 와 단계 선택까지다. 수용 뒤 design 단계로 이어지는 사례에서 합의 루프의 결과와 러너 최종 종료 코드는 보지 않는다(U03).
#   A1. 빈 worktree → DESIGN_MISSING(exit 3), 안내가 worktree 절대 경로의 contract-draft.toon
#   A2. 정상 초안 수용 — 정본 바이트 = canon 결과, state sha 일치, 초안 → contract-drafts/accepted-*, design 단계 진입(live.log 의 consensus-loop design 시작)
#   A3. 결함 초안(dangling ref) → CONTRACT_DRAFT_INVALID(exit 3), 정본·state·원장 바이트 불변, 초안 남음, 진단 파일
#   A4. 기준 sha 가 다른 .base → CONTRACT_DRAFT_INVALID + OWNERSHIP_BASE_STALE
#   A5. marker 복구 — new_sha 상태면 완료 처리, base_sha 상태면 marker 만 삭제, 둘 다 아니면 CONTRACT_TAMPERED.
#       복구는 request.txt sha 를 새로 찍지 않는다 — 기록된 sha(없으면 marker 의 sha)를 지키고 바뀐 원문은 REQUEST_SOURCE_CHANGED
#   A6. 정본 1바이트 수정 → CONTRACT_TAMPERED, request.txt 수정 → REQUEST_SOURCE_CHANGED
#   A7. journal — 정상 USER_DECISION 은 ledger 를 늘리고, 기존 줄 수정은 DECISION_JOURNAL_TAMPERED, scope 없는 새 줄은 DECISION_JOURNAL_INVALID.
#       disposition 이 남은 marker 복구 중 기존 줄 수정 → DECISION_JOURNAL_TAMPERED(원장·marker 불변), 되돌리면 disposition 을 붙이고 끝낸다
#   A8. stage IMPL 초안 — design 미수용이면 OWNERSHIP_STAGE / request_frozen 뒤 기존 REQ 수정은 OWNERSHIP_REQUEST_FROZEN / AMD + scope=design 결정의 REQ 추가는 수용
#   A9. legacy — .agent-work/design.md 만 있는 worktree → LEGACY_FEATURE_CONTRACT(exit 2)
#   A10. --contract-show 는 TOON 을 내고 정본·state 불변, --contract-draft 는 초안·base 를 쓰고 이미 있으면 덮지 않음, 다른 모드 플래그와 함께 쓰면 exit 1
#   A11. 정상 초안 수용 뒤 가짜 검증자 PASS 로 design 합의가 exit 0 으로 끝나고(impl 진입 → IMPL_DOCS_MISSING), request_frozen 이 그때 기록되며,
#        이후 기존 REQ 를 고친 초안은 OWNERSHIP_REQUEST_FROZEN 으로 거부된다
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-contract-authoring-$$"
mkdir -p "$TMP/work/proj/.claude/hooks" "$TMP/work/proj/.claude/skills"
TMP="$(cd "$TMP" && pwd -P)"; WORK="$TMP/work"; SRC="$WORK/proj"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/contract-fixture.sh"
MJS="$SKILL_SRC/scripts/feature-contract.mjs"
fc() { "${CODEX_APP_SERVER_NODE_BIN:-node}" "$MJS" "$@"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }

cp -R "$SKILL_SRC" "$SRC/.claude/skills/feature" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$SRC/.claude/hooks/" 2>/dev/null || echo "core rules" > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
mkdir -p "$SRC/.codex/hooks" && printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
CFG="$SRC/.claude/skills/feature/config.sh"
sed -i.bak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN="true"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND="legacy_exec"|; s|^CODEX_BIN=.*|CODEX_BIN="true"|; s/^TEST_CMD="CHANGE_ME"/TEST_CMD="true"/; s/^LINT_CMD="CHANGE_ME"/LINT_CMD="true"/' "$CFG" && rm -f "$CFG.bak"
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
expect_stop() { # 이름 기대-exit 기대-reason
  local rc; rc="$(run)"
  [ "$rc" = "$2" ] && [ "$(reason)" = "$3" ] || { tail -20 "$TMP/run.log" >&2; fail "$1: exit $2·$3 기대, 실제 exit $rc·$(reason)"; }
}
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
unchanged() { # 이름
  local f
  for f in feature-contract.json contract-state.json decisions.jsonl; do
    if [ -f "$TMP/snap-$f" ]; then cmp -s "$AW/$f" "$TMP/snap-$f" || fail "$1: $f 바이트가 바뀜"; else [ ! -f "$AW/$f" ] || fail "$1: $f 가 생김"; fi
  done
}

# ===== A1 =====
expect_stop A1 3 DESIGN_MISSING
grep -q "$AW/contract-draft.toon" "$TMP/run.log" || fail "A1: DESIGN_MISSING 안내가 worktree 절대 경로의 contract-draft.toon 을 가리키지 않음"
[ ! -f "$AW/decisions.md" ] || fail "A1: 러너가 decisions.md 를 만듦"
pass "A1: 빈 worktree → DESIGN_MISSING(exit 3), 안내 = $AW/contract-draft.toon, decisions.md 안 만듦"

# ===== A2 =====
contract_fixture_design "$WT" f1 || fail "A2: fixture 작성 실패"
rc="$(run)"
[ -f "$AW/feature-contract.json" ] || { tail -20 "$TMP/run.log" >&2; fail "A2: 정본이 만들어지지 않음(rc $rc)"; }
[ "$(fc canon "$AW/feature-contract.json")" = "$(cat "$AW/feature-contract.json")" ] || fail "A2: 정본 바이트가 canonical 이 아님"
[ "$(jq -r .canonical_sha256 "$AW/contract-state.json")" = "$(sha < "$AW/feature-contract.json")" ] || fail "A2: state 의 정본 sha 불일치"
[ "$(jq -r .request_txt_sha256 "$AW/contract-state.json")" = "$(sha < "$AW/request.txt")" ] || fail "A2: state 의 request.txt sha 불일치"
[ "$(jq -r .pending "$AW/contract-state.json")" = null ] || fail "A2: 수용 marker 가 남음"
[ ! -f "$AW/contract-draft.toon" ] && ls "$AW"/contract-drafts/accepted-*.toon >/dev/null 2>&1 || fail "A2: 초안이 contract-drafts/accepted-* 로 옮겨지지 않음"
case "$(reason)" in DESIGN_MISSING|CONTRACT_*) fail "A2: 수용 뒤 $(reason) 로 멈춤";; esac
grep -q 'consensus-loop design 시작' "$AW/live.log" || fail "A2: design 단계에 진입하지 않음(live.log 에 consensus-loop design 시작 없음)"
pass "A2: 정상 초안 수용 — 정본 = canonical 바이트, state sha 일치, 초안 보관, design 단계 진입"

# ===== A3 =====
snapshot
jq '.design.contracts[0].requirement_refs += ["REQ-099"]' "$AW/feature-contract.json" > "$TMP/bad.json"
put_draft "$TMP/bad.json"
cp "$AW/contract-draft.toon" "$TMP/bad.toon"
expect_stop A3 3 CONTRACT_DRAFT_INVALID
unchanged A3
cmp -s "$AW/contract-draft.toon" "$TMP/bad.toon" || fail "A3: 거부된 초안이 남지 않음"
jq -e 'any(.diagnostics[]; .rule == "ID_DANGLING_REF")' "$AW/contract-draft.rejection.json" >/dev/null || fail "A3: 진단 파일에 ID_DANGLING_REF 가 없음"
grep -q 'ID_DANGLING_REF' "$TMP/run.log" || fail "A3: 중단 사유에 진단이 실리지 않음"
park_draft
pass "A3: 결함 초안 → CONTRACT_DRAFT_INVALID(exit 3), 정본·state·원장 불변, 초안·진단 파일 남음"

# ===== A4 =====
jq '.design.contracts[0].statement = "A changed statement."' "$AW/feature-contract.json" > "$TMP/stale.json"
put_draft "$TMP/stale.json"; echo 0000 > "$AW/contract-draft.base"
expect_stop A4 3 CONTRACT_DRAFT_INVALID
unchanged A4
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_BASE_STALE")' "$AW/contract-draft.rejection.json" >/dev/null || fail "A4: OWNERSHIP_BASE_STALE 가 아님"
park_draft
pass "A4: 기준 sha 가 다른 .base → CONTRACT_DRAFT_INVALID(OWNERSHIP_BASE_STALE)"

# ===== A5 =====
old_sha="$(sha < "$AW/feature-contract.json")"
fc canon "$TMP/stale.json" > "$AW/feature-contract.json"; new_sha="$(sha < "$AW/feature-contract.json")"
fc encode "$TMP/stale.json" > "$AW/contract-draft.toon"
jq --arg b "$old_sha" --arg n "$new_sha" '.pending = {role:"ORCHESTRATOR", base_sha:$b, new_sha:$n, input_path:".agent-work/contract-draft.toon", journal_lines_before:0}' \
  "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
rc="$(run)"
[ "$(jq -r '.pending' "$AW/contract-state.json")" = null ] && [ "$(jq -r .canonical_sha256 "$AW/contract-state.json")" = "$new_sha" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "A5: new_sha 상태의 marker 가 완료 처리되지 않음(rc $rc)"; }
[ ! -f "$AW/contract-draft.toon" ] || fail "A5: 완료 처리가 초안을 보관하지 않음"
jq --arg b "$new_sha" '.pending = {role:"ORCHESTRATOR", base_sha:$b, new_sha:"ffff", input_path:".agent-work/contract-draft.toon", journal_lines_before:0}' \
  "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
rc="$(run)"
[ "$(jq -r '.pending' "$AW/contract-state.json")" = null ] && [ "$(jq -r .canonical_sha256 "$AW/contract-state.json")" = "$new_sha" ] \
  || fail "A5: base_sha 상태의 marker 가 지워지지 않음(rc $rc)"
jq '.pending = {role:"ORCHESTRATOR", base_sha:"aaaa", new_sha:"bbbb", input_path:".agent-work/contract-draft.toon", journal_lines_before:0}' \
  "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
expect_stop A5 2 CONTRACT_TAMPERED
jq '.pending = null' "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
req_sha="$(sha < "$AW/request.txt")"; cp "$AW/request.txt" "$TMP/request.keep"
for variant in recorded first; do   # recorded: 이미 기록된 sha / first: 첫 수용이 끊겨 state 는 null, marker 에만 sha
  if [ "$variant" = recorded ]; then filter='.pending = {role:"ORCHESTRATOR", base_sha:"aaaa", new_sha:$n, input_path:null, journal_lines_before:.journal.lines}'
  else filter='.request_txt_sha256 = null | .pending = {role:"ORCHESTRATOR", base_sha:null, new_sha:$n, input_path:null, journal_lines_before:.journal.lines, request_txt_sha:$r}'; fi
  jq --arg n "$new_sha" --arg r "$req_sha" "$filter" "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
  echo "tampered during recovery" >> "$AW/request.txt"
  expect_stop "A5 복구 중 request.txt 수정($variant)" 2 REQUEST_SOURCE_CHANGED
  [ "$(jq -r .request_txt_sha256 "$AW/contract-state.json")" = "$req_sha" ] && [ "$(jq -r .pending "$AW/contract-state.json")" = null ] \
    || fail "A5: 복구($variant)가 request.txt sha 를 바뀐 원문으로 다시 찍었거나 marker 를 남김: $(jq -c '{request_txt_sha256, pending}' "$AW/contract-state.json")"
  cp "$TMP/request.keep" "$AW/request.txt"
done
pass "A5: marker 복구 — new_sha 면 완료 처리, base_sha 면 marker 삭제, 둘 다 아니면 CONTRACT_TAMPERED, request.txt sha 는 기록값(없으면 marker 값) 유지 → REQUEST_SOURCE_CHANGED"

# ===== A6 =====
cp "$AW/feature-contract.json" "$TMP/canon.keep"
sed 's/A changed statement/B changed statement/' "$TMP/canon.keep" > "$AW/feature-contract.json"
expect_stop "A6 정본 수정" 2 CONTRACT_TAMPERED
cp "$TMP/canon.keep" "$AW/feature-contract.json"
cp "$AW/request.txt" "$TMP/request.keep"; echo "extra" >> "$AW/request.txt"
expect_stop "A6 request.txt 수정" 2 REQUEST_SOURCE_CHANGED
cp "$TMP/request.keep" "$AW/request.txt"
pass "A6: 정본 직접 수정 → CONTRACT_TAMPERED, request.txt 수정 → REQUEST_SOURCE_CHANGED"

# ===== A7 =====
contract_fixture_decision "$WT" UD-001 design
rc="$(run)"
[ "$(jq -r .journal.lines "$AW/contract-state.json")" = 1 ] && [ "$(jq -r .journal.prefix_sha256 "$AW/contract-state.json")" = "$(sha < "$AW/decisions.jsonl")" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "A7: 정상 USER_DECISION 뒤 ledger 가 늘지 않음(rc $rc)"; }
cp "$AW/decisions.jsonl" "$TMP/journal.keep"
sed 's/Fixture answer UD-001/Changed answer/' "$TMP/journal.keep" > "$AW/decisions.jsonl"
expect_stop "A7 기존 줄 수정" 2 DECISION_JOURNAL_TAMPERED
cp "$TMP/journal.keep" "$AW/decisions.jsonl"
printf '%s\n' '{"type":"USER_DECISION","id":"UD-002","question":"q","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' >> "$AW/decisions.jsonl"
expect_stop "A7 scope 없는 새 줄" 3 DECISION_JOURNAL_INVALID
cp "$TMP/journal.keep" "$AW/decisions.jsonl"
printf '%s\n' '{"type":"DISPOSITION","role":"DESIGNER","stage":"design","round":1,"issue_id":"R1-001","disposition":"ACCEPT","reason":"fixed","recorded_at":"t"}' > "$AW/a7-dispositions.accepted.jsonl"
jq --arg n "$(sha < "$AW/feature-contract.json")" --arg d "$AW/a7-dispositions.accepted.jsonl" \
  '.pending = {role:"DESIGNER", base_sha:"aaaa", new_sha:$n, input_path:null, dispositions_path:$d, journal_lines_before:1}' "$AW/contract-state.json" > "$TMP/st.json" \
  && cp "$TMP/st.json" "$AW/contract-state.json"
sed 's/Fixture answer UD-001/Changed answer/' "$TMP/journal.keep" > "$AW/decisions.jsonl"; cp "$AW/decisions.jsonl" "$TMP/journal.tampered"
expect_stop "A7 복구 중 기존 줄 수정" 2 DECISION_JOURNAL_TAMPERED
cmp -s "$AW/decisions.jsonl" "$TMP/journal.tampered" && [ "$(jq -r '.pending.role' "$AW/contract-state.json")" = DESIGNER ] && [ "$(jq -r .journal.lines "$AW/contract-state.json")" = 1 ] \
  || fail "A7: 원장 앞부분이 바뀐 채 marker 복구가 disposition 을 붙였거나 ledger·marker 를 바꿈"
cp "$TMP/journal.keep" "$AW/decisions.jsonl"
rc="$(run)"
[ "$(jq -r .pending "$AW/contract-state.json")" = null ] && [ "$(sed -n 2p "$AW/decisions.jsonl")" = "$(cat "$AW/a7-dispositions.accepted.jsonl")" ] \
  && [ "$(jq -r .journal.lines "$AW/contract-state.json")" = 2 ] && [ "$(jq -r .journal.prefix_sha256 "$AW/contract-state.json")" = "$(sha < "$AW/decisions.jsonl")" ] \
  || { tail -20 "$TMP/run.log" >&2; fail "A7: 원장을 되돌린 뒤 복구가 disposition 을 붙이고 끝내지 않음(rc $rc)"; }
pass "A7: journal — 정상 줄은 ledger 증가, 기존 줄 수정 → DECISION_JOURNAL_TAMPERED, scope 없는 새 줄 → DECISION_JOURNAL_INVALID, 복구 중 기존 줄 수정 → DECISION_JOURNAL_TAMPERED(원장·marker 불변) 뒤 원복하면 완료"

# ===== A8 =====
contract_fixture_impl "$WT" f1 "01-core:src/widget.sh:tests/widget-test.sh" || fail "A8: IMPL fixture 작성 실패"
expect_stop "A8 design 미수용 IMPL" 3 CONTRACT_DRAFT_INVALID
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_STAGE")' "$AW/contract-draft.rejection.json" >/dev/null || fail "A8: OWNERSHIP_STAGE 가 아님"
park_draft
jq --slurpfile c "$AW/feature-contract.json" '.request_frozen = $c[0].request' "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
jq '.request.requirements[0].statement = "The widget answers within two seconds."' "$AW/feature-contract.json" > "$TMP/frozen-edit.json"
put_draft "$TMP/frozen-edit.json"
expect_stop "A8 동결 뒤 REQ 수정" 3 CONTRACT_DRAFT_INVALID
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_REQUEST_FROZEN")' "$AW/contract-draft.rejection.json" >/dev/null || fail "A8: OWNERSHIP_REQUEST_FROZEN 이 아님"
park_draft
jq '.request.requirements += [{"id":"REQ-002","kind":"BEHAVIOR","statement":"The widget logs slow answers.","source_refs":[],"user_decision_refs":["UD-001"]}]
  | .request.amendments += [{"id":"AMD-001","date":"2026-01-02","user_decision_ref":"UD-001","supersedes":[],"adds":["REQ-002"],"affected_subjects":["widget logging"],"excluded_subjects":[]}]
  | .design.contracts[0].requirement_refs += ["REQ-002"]' "$AW/feature-contract.json" > "$TMP/amend.json"
put_draft "$TMP/amend.json"
before_sha="$(sha < "$AW/feature-contract.json")"
rc="$(run)"
[ "$(sha < "$AW/feature-contract.json")" != "$before_sha" ] && [ ! -f "$AW/contract-draft.toon" ] \
  && jq -e 'any(.request.amendments[]; .id == "AMD-001")' "$AW/feature-contract.json" >/dev/null \
  || { tail -20 "$TMP/run.log" >&2; fail "A8: AMD + scope=design 결정을 통한 REQ 추가가 수용되지 않음(rc $rc, $(reason))"; }
pass "A8: design 미수용 IMPL → OWNERSHIP_STAGE, 동결 뒤 REQ 수정 → OWNERSHIP_REQUEST_FROZEN, AMD+scope=design 결정의 REQ 추가 수용"

# ===== A9 =====
WT2="$WORK/proj-feature-f2"
rc="$(run f2)"; [ "$rc" = 3 ] || fail "A9: 새 피처 준비 실패(rc $rc)"
echo "# old design" > "$WT2/.agent-work/design.md"
rc="$(run f2)"
[ "$rc" = 2 ] && [ "$(reason "$WT2/.agent-work")" = LEGACY_FEATURE_CONTRACT ] || { tail -20 "$TMP/run.log" >&2; fail "A9: legacy 피처가 LEGACY_FEATURE_CONTRACT(exit 2)가 아님(rc $rc)"; }
pass "A9: .agent-work/design.md 만 있는 worktree → LEGACY_FEATURE_CONTRACT(exit 2)"

# ===== A10 =====
snapshot
state_before="$(cat "$AW/run-state.json")"
rc="$(run f1 --contract-show)"
[ "$rc" = 0 ] && [ "$(cat "$TMP/run.log")" = "$(fc encode "$AW/feature-contract.json")" ] || { cat "$TMP/run.log" >&2; fail "A10: --contract-show 출력이 정본 TOON 이 아님(rc $rc)"; }
unchanged "A10 --contract-show"
[ "$(cat "$AW/run-state.json")" = "$state_before" ] || fail "A10: --contract-show 가 run-state 를 바꿈"
rc="$(run f1 --contract-draft)"
[ "$rc" = 0 ] && [ "$(fc decode "$AW/contract-draft.toon")" = "$(cat "$AW/feature-contract.json")" ] \
  && [ "$(cat "$AW/contract-draft.base")" = "$(sha < "$AW/feature-contract.json")" ] || { cat "$TMP/run.log" >&2; fail "A10: --contract-draft 가 초안·base 를 쓰지 않음(rc $rc)"; }
echo "# edited" >> "$AW/contract-draft.toon"; cp "$AW/contract-draft.toon" "$TMP/draft.keep"
rc="$(run f1 --contract-draft)"
[ "$rc" = 1 ] && cmp -s "$AW/contract-draft.toon" "$TMP/draft.keep" || fail "A10: 이미 있는 초안을 덮었거나 exit 1 이 아님(rc $rc)"
unchanged "A10 --contract-draft"
[ "$(cat "$AW/run-state.json")" = "$state_before" ] || fail "A10: --contract-draft 가 run-state 를 바꿈"
for extra in --new --finalize --contract-impact --reapprove --new-review-attempt --contract-draft; do
  rc="$(run f1 --contract-show "$extra")"; [ "$rc" = 1 ] || fail "A10: --contract-show $extra 가 거부되지 않음(rc $rc)"
done
park_draft
pass "A10: --contract-show 는 TOON 출력·정본·state·run-state 불변, --contract-draft 는 초안·base 를 쓰고 있으면 덮지 않음, 다른 모드와 함께 쓰면 exit 1"

# ===== A11 =====
# 검증자만 PASS 를 내는 가짜 codex 로 바꾼다(그 밖의 역할은 호출되면 실패)
cat > "$TMP/codex-pass" <<'EOF'
#!/usr/bin/env bash
out=""; ro=0
while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; --sandbox) [ "$2" = read-only ] && ro=1; shift 2;; *) shift;; esac; done
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
[ "$ro" = 1 ] && [ -n "$out" ] || exit 1
printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"
EOF
chmod +x "$TMP/codex-pass"
export MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SRC/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
sed -i.bak "s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/codex-pass\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|" "$CFG" && mv "$CFG.bak" "$TMP/config.before-a11"
WT3="$WORK/proj-feature-f3"; AW3="$WT3/.agent-work"
rc="$(run f3)"; [ "$rc" = 3 ] || fail "A11: 새 피처 준비 실패(rc $rc)"
contract_fixture_design "$WT3" f3 || fail "A11: fixture 작성 실패"
rc="$(run f3)"
[ "$rc" = 3 ] && [ "$(reason "$AW3")" = IMPL_DOCS_MISSING ] && [ "$(jq -r .next_step "$AW3/consensus-design.json")" = PASS ] \
  && grep -q 'consensus-loop design 시작' "$AW3/live.log" || { tail -20 "$TMP/run.log" >&2; fail "A11: 가짜 검증자 PASS 로 design 합의가 끝나 impl 로 가지 않음(rc $rc, $(reason "$AW3"))"; }
[ "$(jq -c .request_frozen "$AW3/contract-state.json")" = "$(jq -c .request "$AW3/feature-contract.json")" ] || fail "A11: design 합의 PASS 뒤 request_frozen 이 기록되지 않음"
jq '.request.requirements[0].statement = "The widget answers within two seconds."' "$AW3/feature-contract.json" > "$TMP/f3-edit.json"
fc encode "$TMP/f3-edit.json" > "$AW3/contract-draft.toon" && sha < "$AW3/feature-contract.json" > "$AW3/contract-draft.base"
rc="$(run f3)"
[ "$rc" = 3 ] && [ "$(reason "$AW3")" = CONTRACT_DRAFT_INVALID ] && jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_REQUEST_FROZEN")' "$AW3/contract-draft.rejection.json" >/dev/null \
  || { tail -20 "$TMP/run.log" >&2; fail "A11: 동결 뒤 REQ 수정 초안이 OWNERSHIP_REQUEST_FROZEN 으로 거부되지 않음(rc $rc)"; }
pass "A11: 가짜 검증자 PASS 로 design 합의 exit 0(impl 진입), request_frozen 기록, 이후 REQ 수정 초안 거부"

echo "[SMOKE OK] contract authoring"
