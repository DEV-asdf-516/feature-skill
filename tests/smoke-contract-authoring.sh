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
# 계약 버전 2 의 구조 규칙과 버전 경계(가짜 CLI 호출 기록으로 모델 호출 수를 본다 — 기준 JS 와 비교하는 smoke-feature-contract.sh 에는 두지 않는다):
#   B0. 템플릿은 유효한 버전 2 계약 / B1. 잘못된 파일 연산 초안은 모델 0회로 거부·저장물 불변 / B2. 올바른 초안의 호출 수는 평범한 계약·버전 1 피처와 같다
#   E1. ignore 된 근거(design·approach 절)와 요구 출처를 고치는 계약은 초안·미리 보기·디자이너 candidate 에서 같은 진단으로 거부(모델 0회, 저장물 불변).
#       추적된 근거·ignore 되지 않은 새 근거·ignore 된 요구 원문 출처·바꾸지 않는 출처는 수용
#   B3. change_refs·DELEGATED 소유 규칙과 decision-spread·closure / B4. 초안·미리 보기·디자이너 candidate·저장된 계약 게이트의 같은 진단
#   B5. 구현 계약을 쓰는 반환의 [SKILL REFERENCE] 줄에 계약 작성 계획(contract-plan.json) 경로·요약(design_pass·B4 의 plan_line), 만들 수 없으면 unavailable
#   B6. impl 합의 에스컬레이션(ASK_USER·DEADLOCK·MAX_ROUNDS)의 참조 줄에 계획이 있고 design 합의 에스컬레이션에는 없다
#   F1~F4. 프로젝트 계약 preflight(CONTRACT_PREFLIGHT_CMD): 생성 파일 커버리지·API 시그니처·주석 규칙 위반 거부, 실행 오류·읽기 전용 위반, PASS·UNKNOWN 수용과 기록, 직전 기록 재사용 없음·게이트 누락
#   F5. 디자이너 candidate 의 preflight 실행 오류를 러너가 NEED_USER 로 전하고, 고친 뒤 디자이너 0회로 수용
#   F6. 수용 때 UNKNOWN 이던 unit 은 그 unit 진입에서 다시 확인 — 틀리면 그 unit 의 워커 0회 / F7. 이 저장소의 어댑터(tests/contract-preflight.sh)를 초안·candidate 수용에 연결
#   D1. 디자이너의 범위 변경 거부 → --contract-draft --from-candidate 초안으로 이어서 완료, 지금 정본의 것이 아닌 candidate 는 거부
#   V1. 첫 버전 1 초안·버전 내려가기 거부 / V2. 버전 1 design PASS 재사용 / V3. 버전 1 IMPL 의 초안·완료 unit·열린 gap 이어가기
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: chain | draft | late | preflight | preflight-late
# =============================================================
set -u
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

if smoke_case chain; then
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
jq -e --arg w "$(cd "$WT" && pwd -P)" --arg s "$(sha < "$AW/feature-contract.json")" '.binding.worktree == $w and .binding.contract_sha256 == $s' "$AW/contract-plan.json" >/dev/null \
  && [ "$(grep -c "^\[CONTRACT PLAN\] $AW/contract-plan.json — 계약 단계 " "$TMP/run.log")" = 1 ] || { cat "$TMP/run.log" >&2; fail "A10: --contract-draft 가 계약 작성 계획의 경로·요약을 한 줄로 내지 않음"; }
echo "# edited" >> "$AW/contract-draft.toon"; cp "$AW/contract-draft.toon" "$TMP/draft.keep"
rc="$(run f1 --contract-draft)"
[ "$rc" = 1 ] && cmp -s "$AW/contract-draft.toon" "$TMP/draft.keep" || fail "A10: 이미 있는 초안을 덮었거나 exit 1 이 아님(rc $rc)"
unchanged "A10 --contract-draft"
[ "$(cat "$AW/run-state.json")" = "$state_before" ] || fail "A10: --contract-draft 가 run-state 를 바꿈"
grep -q -- '--replace-draft' "$TMP/run.log" || fail "A10: 남은 초안의 거부 안내에 --replace-draft 가 없음"
rc="$(run f1 --contract-draft --replace-draft)"
[ "$rc" = 0 ] && [ "$(fc decode "$AW/contract-draft.toon")" = "$(cat "$AW/feature-contract.json")" ] && cmp -s "$AW"/contract-drafts/replaced-*.toon "$TMP/draft.keep" \
  || { cat "$TMP/run.log" >&2; fail "A10: --replace-draft 가 이전 초안을 보관하고 새로 쓰지 않음(rc $rc)"; }
unchanged "A10 --replace-draft"
for extra in "--replace-draft" "--from-candidate x.toon"; do rc="$(run f1 $extra)"; [ "$rc" = 1 ] || fail "A10: --contract-draft 없는 $extra 가 거부되지 않음(rc $rc)"; done
# 거부 기록까지 맞춘 파일이라도 reviews/ 밖이면 받지 않는다
cp "$AW/contract-draft.toon" "$TMP/outside.toon"
jq -n --arg b "$(sha < "$AW/feature-contract.json")" --arg c "$(sha < "$TMP/outside.toon")" '{version:1, base_sha256:$b, candidate_sha256:$c, diagnostics:[{rule:"OWNERSHIP_SCOPE_CHANGED"}]}' > "$TMP/outside.rejection.json"
rc="$(run f1 --contract-draft --replace-draft --from-candidate "$TMP/outside.toon")"
[ "$rc" = 1 ] && [ "$(fc decode "$AW/contract-draft.toon")" = "$(cat "$AW/feature-contract.json")" ] || fail "A10: candidate 가 아닌 파일을 초안으로 받거나 있던 초안을 옮김(rc $rc)"
for extra in --new --finalize --contract-impact --reapprove --new-review-attempt --contract-draft; do
  rc="$(run f1 --contract-show "$extra")"; [ "$rc" = 1 ] || fail "A10: --contract-show $extra 가 거부되지 않음(rc $rc)"
done
park_draft
pass "A10: --contract-show 는 TOON 출력·정본·state·run-state 불변, --contract-draft 는 초안·base 를 쓰고 있으면 덮지 않음, 다른 모드와 함께 쓰면 exit 1"
smoke_case_done chain; fi

# A11 은 뒤 묶음들이 쓰는 두 번째 프로젝트와 도우미를 만든다 — draft·late·preflight·preflight-late 묶음에서 함께 돈다
if smoke_case draft || smoke_case late || smoke_case preflight || smoke_case preflight-late; then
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

# =============================================================
# 계약 버전 2 — 구조 규칙(B)과 버전 경계(V). 거부 사례의 초안은 contract_fixture_write 의 정규화를 거치지 않고 직접 쓴다(put2)
# =============================================================
P2="$WORK/p2"; mkdir -p "$P2/.claude/hooks" "$P2/.claude/skills" "$P2/src/gen" "$TMP/bin" "$TMP/mock"
cp -R "$SKILL_SRC" "$P2/.claude/skills/feature" && config_fixture_reset "$P2/.claude/skills/feature/config.sh" && cp "$SRC/.claude/hooks/core_rules.md" "$P2/.claude/hooks/" || fail "B: 스킬 복사 실패"
printf '{"hooks":{}}\n' > "$P2/.claude/settings.json"
mkdir -p "$P2/.codex/hooks" && cp "$SRC/.codex/hooks/worker_guard.sh" "$P2/.codex/hooks/"
CFG2="$P2/.claude/skills/feature/config.sh"; LOADER2="$P2/.claude/skills/feature/scripts/lib/bootstrap.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; \
  s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^REVIEWER_CLI=.*|REVIEWER_CLI=\"codex\"|; s|^FIXER_CLI=.*|FIXER_CLI=\"claude\"|" "$CFG2" && rm -f "$CFG2.bak"
printf '.agent-work/\n.claude/\n.codex/\nlocal/\n' > "$P2/.gitignore"
echo "base a" > "$P2/src/a.txt"; echo "base b" > "$P2/src/b.txt"; echo "old" > "$P2/src/gen/old.txt"
( cd "$P2" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline ) || fail "B: 저장소 준비 실패"
export MOCK_LOG="$TMP/mock/calls.log" MOCK_STATE="$TMP/mock" MOCK_FC="$FC_BIN"; : > "$MOCK_LOG"
export MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$P2/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
# codex: 검증자($MOCK_STATE/block 의 줄마다 1회 BLOCK — 빈 줄·빈 파일 = 새 blocker, ASK = 사용자 질문, AGAIN <불변식> = 같은 blocker 반복)·워커(범위의 첫 파일에 한 줄, undecided-NN 이 있으면 1회 DOC_GAP)·리뷰어(APPROVE)
cat > "$TMP/bin/codex" <<'EOM'
#!/usr/bin/env bash
out=""; schema=""; prompt=""; thread="mock-thread-$$"
case " $* " in *" --help "*) echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0;; esac
while [ "$#" -gt 0 ]; do case "$1" in
  -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; -m|-c|--sandbox) shift 2;; mock-thread-*) thread="$1"; shift;; *) prompt="$1"; shift;;
esac; done
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
case "$schema" in
  *'"blocking_issues"'*)
    echo validator >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/block" ]; then
      how="$(head -1 "$MOCK_STATE/block")"; tail -n +2 "$MOCK_STATE/block" > "$MOCK_STATE/block.rest"; mv "$MOCK_STATE/block" "$MOCK_STATE/block.used"
      [ ! -s "$MOCK_STATE/block.rest" ] || mv "$MOCK_STATE/block.rest" "$MOCK_STATE/block"
      printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$MOCK_CONTRACT" | jq -c --arg how "$how" '
        if $how == "ASK" then .blocking_issues[0] += {action:"ASK_USER", category:"POLICY_UNDECIDED", evidence_type:"UNDECIDED_CHOICE", conflict_refs:[], minimum_contract_needed:"", user_question:"Which policy?", options:["a","b"]}
        elif $how | startswith("AGAIN ") then .blocking_issues[0] += {origin:"UNRESOLVED_PREVIOUS", previous_issue_id:"B-01", minimum_contract_needed:($how | ltrimstr("AGAIN "))} else . end' > "$out"
    else printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out"; fi;;
  *'"context_updates"'*)
    unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"; n="${unit%%-*}"
    file="$(printf '%s\n' "$prompt" | sed -n 's/^\[UNIT SCOPE\] \({.*}\).*$/\1/p' | head -1 | jq -r '.files[0]')"
    echo "worker $unit" >> "$MOCK_LOG"; echo "worker $unit" >> "$file"; printf '%s' "$prompt" > "$MOCK_STATE/worker-$n.prompt"
    if [ -f "$MOCK_STATE/undecided-$n" ]; then
      mv "$MOCK_STATE/undecided-$n" "$MOCK_STATE/undecided-$n.used"
      printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"%s","paths":["%s"],"decision_needed":"Which state?","options":["A","B"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' "$file" "$file" > "$out"
    else printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' > "$out"; fi;;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo unknown >> "$MOCK_LOG"; exit 1;;
esac
EOM
# claude: 디자이너 — 최신 candidate 에 $MOCK_STATE/designer.jq 를 적용한다
cat > "$TMP/bin/claude" <<'EOM'
#!/usr/bin/env bash
echo designer >> "$MOCK_LOG"; printf '%s\n' "$@" > "$MOCK_STATE/designer.prompt"
cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
"$MOCK_FC" decode "$cand" | jq -f "$MOCK_STATE/designer.jq" > "$MOCK_STATE/cand.json" && "$MOCK_FC" encode "$MOCK_STATE/cand.json" > "$cand"
printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"fixed"}\n' > "$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
printf '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"smoke","usage":{}}\n'
EOM
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

use() { ID="$1"; WT="$WORK/p2-feature-$1"; AW="$WT/.agent-work"; : > "$MOCK_LOG"; } # feature-id — 이후 run2·put2 의 대상
run2() { (cd "$P2" && bash "$P2/.claude/skills/feature/scripts/feature-run.sh" --feature "$ID" "$@") > "$TMP/run.log" 2>&1; echo $?; }
calls() { paste -sd'|' "$MOCK_LOG"; }
put2() { # contract-json — 쓴 그대로의 초안(정규화 없음)
  fc encode "$1" > "$AW/contract-draft.toon" || fail "초안 encode 실패: $1"
  [ ! -f "$AW/feature-contract.json" ] || sha < "$AW/feature-contract.json" > "$AW/contract-draft.base"
}
expect2() { # 이름 기대-exit 기대-reason
  local rc; rc="$(run2)"
  [ "$rc" = "$2" ] && [ "$(reason)" = "$3" ] || { tail -20 "$TMP/run.log" >&2; fail "$1: exit $2·$3 기대, 실제 ${rc}·$(reason)"; }
}
new_feature() { use "$1"; expect2 "$1 준비" 3 DESIGN_MISSING; printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$AW/request.txt"; }
design_pass() { # feature-id — 버전 2 설계 초안을 수용하고 design PASS 까지(검증자 1회)
  new_feature "$1"
  contract_fixture_design "$WT" "$1" "${UNITS2[@]}" || fail "$1: 설계 fixture 실패"
  expect2 "$1 design" 3 IMPL_DOCS_MISSING
  [ "$(calls)" = validator ] || fail "$1: design 합의의 호출이 검증자 1회가 아님: $(calls)"
  plan_line "$1 IMPL_DOCS_MISSING" DESIGN
}
seed_v1() { # 버전 1 초안을 이전 런타임이 수용한 계약으로 심는다(피처 worktree 에는 스킬이 없어 프로젝트의 로더를 쓴다)
  ( cd "$WT" && source "$LOADER2" && contract_fixture_seed "$ID" ) > "$TMP/seed.log" 2>&1 || { cat "$TMP/seed.log" >&2; fail "$ID: 버전 1 계약 심기 실패"; }
}
plan_line() { # 이름 계약-단계 — 마지막 반환의 [SKILL REFERENCE] 줄(출력·last-result.json)에 계획 경로·요약이 있고 본문은 출력되지 않는다
  local ref; ref="$(jq -r '.skill_reference[0]' "$AW/last-result.json")"
  grep -qF " || [CONTRACT PLAN] $AW/contract-plan.json — 계약 단계 $2 · 설정된 검사 TEST_CMD, LINT_CMD · 규칙 출처 unknown TEST_CMD, LINT_CMD · 파일 삭제는 모든 역할에 금지" <<< "$ref" && grep -qxF -- "$ref" "$TMP/run.log" \
    && [ "$(jq -r .binding.contract_stage "$AW/contract-plan.json")" = "$2" ] && ! grep -q 'contract-scope' "$TMP/run.log" || { tail -20 "$TMP/run.log" >&2; fail "$1: 계약 작성 계획 안내가 다름: $ref"; }
}
tree_sum() { (cd "$WT" && git status --porcelain && find src -type f -exec shasum -a 256 {} + | LC_ALL=C sort); }
UNITS2=("01-core:src/a.txt:tests/a.sh" "02-more:src/b.txt:tests/b.sh")
TRUE_TESTS='.units[].targeted_test.argv = ["true"]'
fi

if smoke_case draft; then
# ===== B0. 템플릿 자체 =====
TW="$TMP/template-wt"; mkdir -p "$TW/docs" "$TW/src/orders"
printf 'spec\n' > "$TW/docs/order-spec.md"; seq 10 > "$TW/src/orders/service.js"; seq 6 > "$TW/src/orders/repository.js"
echo 'Orders over the credit limit must be rejected.' > "$TMP/template-request.txt"
printf '%s\n' '{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"q","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' \
  '{"type":"USER_DECISION","id":"UD-002","scope":"impl","question":"q","answer":"a","link":{"kind":"WORKER_GAP","key":"01-credit-check#1"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}' > "$TMP/template-journal.jsonl"
fc decode "$SKILL_SRC/templates/feature-contract.toon" > "$TMP/template.json" || fail "B0: 템플릿 decode 실패"
tcheck() { fc check --stage IMPL --feature-id template-example --worktree "$TW" --journal "$TMP/template-journal.jsonl" --request-txt "$TMP/template-request.txt" --before - "$1"; }
[ "$(jq .schema_version "$TMP/template.json")" = 2 ] && tcheck "$TMP/template.json" > "$TMP/out" || { cat "$TMP/out" >&2; fail "B0: 템플릿이 유효한 버전 2 계약이 아님"; }
for bad in '.schema_version = 1|/implementation/points/0/changes/0/operation' '.schema_version = 1|/approach/decisions/0/change_refs' '.schema_version = 3|/schema_version' 'del(.schema_version)|/schema_version'; do
  jq "${bad%%|*}" "$TMP/template.json" > "$TMP/case.json"; tcheck "$TMP/case.json" > "$TMP/out"
  [ "$?" = 2 ] && jq -se --arg p "${bad#*|}" 'all(.[]; .rule == "SHAPE_SCHEMA") and any(.[]; .pointer == $p)' "$TMP/out" >/dev/null || { cat "$TMP/out" >&2; fail "B0: $bad 가 SHAPE_SCHEMA 로 거부되지 않음"; }
done
pass "B0: 템플릿은 유효한 버전 2 계약, 버전 1 문서의 operation·change_refs 와 그 밖의 schema_version 은 SHAPE_SCHEMA"

# ===== B1. 잘못된 초안 — 유료 호출 전에 거부 =====
design_pass bad
mkdir -p "$WT/local" && echo ignored > "$WT/local/cache.txt"
contract_fixture_json bad IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS"' | .implementation.points[].changes[].operation = "MODIFY"
  | .implementation.points[1].changes += [{kind:"NEW_FILE_ROOT", path:"src/gen/", operation:"CREATE", purpose:"Generated files."}]' > "$TMP/base2.json"
mkdir -p "$TMP/s2"; for f in feature-contract.json contract-state.json consensus-design.json; do cp "$AW/$f" "$TMP/s2/$f"; done; tree_sum > "$TMP/s2/tree"
unchanged2() { # 이름
  local f; for f in feature-contract.json contract-state.json consensus-design.json; do cmp -s "$AW/$f" "$TMP/s2/$f" || fail "$1: $f 바이트가 바뀜"; done
  [ ! -f "$AW/decisions.jsonl" ] && [ "$(tree_sum)" = "$(cat "$TMP/s2/tree")" ] || fail "$1: 원장 또는 소스가 바뀜"
}
bad2() { # 이름 jq-필터 기대-진단({rule,pointer,id,path,units} — 없는 값은 null)
  jq "$2" "$TMP/base2.json" > "$TMP/case.json" || fail "B1 $1: jq 실패"
  put2 "$TMP/case.json"; : > "$MOCK_LOG"
  expect2 "B1 $1" 3 CONTRACT_DRAFT_INVALID
  jq -e --argjson want "$3" '[.diagnostics[] | {rule, pointer, id, path, units}] == [$want]' "$AW/contract-draft.rejection.json" >/dev/null \
    || fail "B1 $1: 진단이 다름: $(jq -c .diagnostics "$AW/contract-draft.rejection.json")"
  [ ! -s "$MOCK_LOG" ] || fail "B1 $1: 모델이 불림: $(calls)"
  unchanged2 "B1 $1"
}
diag2() { jq -nc --arg r "$1" --arg p "$2" --arg i "$3" --arg f "${4:-}" --arg u "${5:-}" '{rule:$r, pointer:$p, id:$i, path:(if $f == "" then null else $f end), units:(if $u == "" then null else [$u] end)}'; }
C0=/implementation/points/0/changes/0; C1=/implementation/points/1/changes/1
bad2 '기존 파일 DELETE' '.implementation.points[0].changes[0].operation = "DELETE"' "$(diag2 CHANGE_DELETE_DENIED $C0/operation IMP-001 src/a.txt 01-core)"
jq -e '.diagnostics[0].message | test("user must decide") and test("not yet performed")' "$AW/contract-draft.rejection.json" >/dev/null || fail "B1: DELETE 진단이 사용자 결정 안내를 담지 않음"
bad2 'operation 누락' 'del(.implementation.points[0].changes[0].operation)' "$(diag2 SHAPE_SCHEMA $C0/operation IMP-001)"
bad2 '비 canonical 경로' '.implementation.points[0].changes[0] |= (.path = "./src/a.txt" | .operation = "DELETE")' "$(diag2 SCOPE_PATH_NONCANONICAL $C0/path IMP-001)"
bad2 'NEW_FILE_ROOT MODIFY' '.implementation.points[1].changes[1].operation = "MODIFY"' "$(diag2 CHANGE_OPERATION_KIND $C1/operation IMP-002 src/gen/ 02-more)"
bad2 'NEW_FILE_ROOT DELETE' '.implementation.points[1].changes[1].operation = "DELETE"' "$(diag2 CHANGE_DELETE_DENIED $C1/operation IMP-002 src/gen/ 02-more)"
bad2 'root 아래 기준선 파일 DELETE' '.implementation.points[1].changes[0] |= (.path = "src/gen/old.txt" | .operation = "DELETE")' "$(diag2 CHANGE_DELETE_DENIED /implementation/points/1/changes/0/operation IMP-002 src/gen/old.txt 02-more)"
bad2 '있는 경로 CREATE' '.implementation.points[0].changes[0].operation = "CREATE"' "$(diag2 CHANGE_OPERATION_MISMATCH $C0/operation IMP-001 src/a.txt 01-core)"
bad2 '디렉터리 MODIFY' '.implementation.points[0].changes[0].path = "src"' "$(diag2 CHANGE_OPERATION_MISMATCH $C0/operation IMP-001 src 01-core)"
bad2 '없는 경로 MODIFY' '.implementation.points[0].changes[0].path = "src/none.txt"' "$(diag2 CHANGE_OPERATION_MISMATCH $C0/operation IMP-001 src/none.txt 01-core)"
bad2 'ignore 된 파일 MODIFY' '.implementation.points[0].changes[0].path = "local/cache.txt"' "$(diag2 CHANGE_OPERATION_MISMATCH $C0/operation IMP-001 local/cache.txt 01-core)"
bad2 '뒤 unit 이 만드는 파일 MODIFY' '.implementation.points[0].changes[0].path = "src/gen/later.txt"' "$(diag2 CHANGE_OPERATION_MISMATCH $C0/operation IMP-001 src/gen/later.txt 01-core)"
pass "B1: DELETE·operation 누락·비 canonical·root 의 MODIFY/DELETE·CREATE/MODIFY 불일치(ignore 된 파일·뒤 unit 생성 포함) → 규칙·레코드·경로·unit 진단, 모델 0회, 정본·state·합의·소스 불변"

# ===== B2. 올바른 초안 — 같은 호출 수 =====
want_calls='validator|validator|worker 01-core|worker 02-more|reviewer'
: > "$MOCK_LOG"; put2 "$TMP/base2.json"
expect2 "B2 거부 뒤 고친 초안" 0 null
[ "validator|$(calls)" = "$want_calls" ] || fail "B2: 거부 뒤 고친 초안의 호출이 다름: $(calls)"
design_pass plain; contract_fixture_json plain IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS" > "$TMP/case.json"; contract_fixture_write "$WT" "$TMP/case.json"
expect2 "B2 plain" 0 null; [ "$(calls)" = "$want_calls" ] || fail "B2: 평범한 버전 2 계약의 호출이 다름: $(calls)"
design_pass good
contract_fixture_json good IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS"' | .implementation.points[0].changes = [
      {kind:"EXACT_FILE", path:"src/a.txt", operation:"MODIFY", purpose:"Delete the old branch and remove legacyWidget()."},
      {kind:"EXACT_FILE", path:"src/new.txt", operation:"CREATE", purpose:"New widget file."}]
  | .implementation.points[0].symbols = [{path:"src/a.txt", name:"legacyWidget", action:"REMOVE"}]
  | .implementation.points[1].changes = [
      {kind:"EXACT_FILE", path:"src/new.txt", operation:"MODIFY", purpose:"Extend the file unit 01 creates."},
      {kind:"NEW_FILE_ROOT", path:"src/gen/", operation:"CREATE", purpose:"Generated files."},
      {kind:"EXACT_FILE", path:"src/gen/fixed.txt", operation:"MODIFY", purpose:"A file this unit creates below its root."}]
  | .approach.decisions[0] |= (.mode = "REQUIRED" | .category = "USER_OR_CONVENTION" | .contract = "Write a marker comment where the code was deleted." | .change_refs = [{implementation_ref:"IMP-001", path:"src/a.txt"}])' > "$TMP/case.json"
put2 "$TMP/case.json"
expect2 "B2 good" 0 null; [ "$(calls)" = "$want_calls" ] || fail "B2: 정상 초안의 호출이 평범한 계약과 다름: $(calls)"
new_feature oldv1
CONTRACT_FIXTURE_SCHEMA_VERSION=1 contract_fixture_json oldv1 IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS" > "$TMP/case.json"; put2 "$TMP/case.json"; seed_v1
expect2 "B2 버전 1" 0 null; [ "$(calls)" = "$want_calls" ] || fail "B2: 버전 1 피처의 호출이 다름: $(calls)"
pass "B2: 생성·수정·symbol REMOVE·delete 산문·앞 unit 생성 파일 수정·root 생성 초안 수용 — 호출이 평범한 버전 2 계약·버전 1 피처와 같다($want_calls)"

# ===== E1. 워커 진입에서 깨질 근거와 합의를 깨는 출처 변경 =====
new_feature early
mkdir -p "$WT/local" "$WT/docs" && echo ignored > "$WT/local/cache.txt" && echo spec > "$WT/docs/spec.md" && echo new > "$WT/docs/new.md" || fail "E1: 파일 준비 실패"
ev() { printf '{path:"%s", start_line:1, end_line:1, kind:"FACT", fact:"The first line."}' "$1"; }
early_sum() { local f; for f in feature-contract.json contract-state.json decisions.jsonl; do [ ! -f "$AW/$f" ] || shasum "$AW/$f"; done; tree_sum; }
says_early() { # 이름 진단-파일 기대-진단({rule,pointer,id}) 문구… — impl 디자이너가 범위를 바꿀 때 함께 나오는 소유권 진단은 빼고 본다
  local label="$1" file="$2" want="$3" text; shift 3
  jq -e --argjson want "$want" '[.diagnostics[] | select(.rule != "OWNERSHIP_SCOPE_CHANGED") | {rule, pointer, id}] == [$want]' "$file" >/dev/null || fail "E1 $label: 진단이 다름: $(jq -c .diagnostics "$file")"
  for text in "$@"; do jq -e --arg t "$text" '.diagnostics[0].message | contains($t)' "$file" >/dev/null || fail "E1 $label: 진단 문구에 '$text' 가 없음: $(jq -r '.diagnostics[0].message' "$file")"; done
}
early_bad() { # 이름 계약-json 기대-진단 문구… — 미리 보기와 실제 수용이 같은 진단, 모델 0회, 저장물 불변
  local label="$1" before; put2 "$2"; shift 2
  : > "$MOCK_LOG"; before="$(early_sum)"
  run2 --contract-impact > /dev/null; cp "$TMP/run.log" "$TMP/preview.log"
  expect2 "E1 $label" 3 CONTRACT_DRAFT_INVALID
  says_early "$label" "$AW/contract-draft.rejection.json" "$@"
  grep -qxF -- "    $(jq -c '.diagnostics[0]' "$AW/contract-draft.rejection.json")" "$TMP/preview.log" || { tail -20 "$TMP/preview.log" >&2; fail "E1 $label: 미리 보기의 진단이 다름"; }
  [ ! -s "$MOCK_LOG" ] && [ "$(early_sum)" = "$before" ] || fail "E1 $label: 모델이 불렸거나 저장물이 바뀜: $(calls)"
}
candidate_bad() { # 이름 target 계약-json 기대-진단 문구…
  local label="$1" target="$2" before rc=0; fc encode "$3" > "$TMP/early-cand.toon"; shift 3
  before="$(early_sum)"
  ( cd "$WT" && source "$LOADER2" && contract_candidate_accept "$target" "$ID" "$TMP/early-cand.toon" "$(contract_file_sha "$CONTRACT_FILE")" "$TMP/no-dispositions.jsonl" 1 '[]' "$TMP/early-rejection.json" ) > "$TMP/out" 2>&1 || rc=$?
  [ "$rc" = 1 ] || { cat "$TMP/out" >&2; fail "E1 $label: candidate 가 거부되지 않음(rc $rc)"; }
  says_early "$label" "$TMP/early-rejection.json" "$@"
  [ "$(early_sum)" = "$before" ] || fail "E1 $label: 거부했는데 저장물이 바뀜"
}
early_want() { jq -nc --arg r "$1" --arg p "$2" --arg i "$3" '{rule:$r, pointer:$p, id:$i}'; }
IGNORED_SAYS=("local/cache.txt" "ignored by git" "worker entry would refuse" "reason or statement text")
SOURCE_SAYS=("docs/spec.md" "SRC-002" "invalidate the design and implementation agreements" "separate document" "after finalize")
GOOD_SOURCES='.request.sources += [{id:"SRC-002", kind:"SPEC_DOCUMENT", path:"docs/spec.md"}, {id:"SRC-003", kind:"SPEC_DOCUMENT", path:".agent-work/request.txt"}]
  | .request.requirements[0].source_refs += ["SRC-002", "SRC-003"] | .design.contracts[0].evidence = ['"$(ev src/b.txt), $(ev docs/new.md)"']'
WANT_DES="$(early_want EVIDENCE_MISSING_FILE /design/contracts/0/evidence/2/path DES-001)"
contract_fixture_json early DESIGN "${UNITS2[@]}" | jq "$GOOD_SOURCES" > "$TMP/early-design.json"
jq ".design.contracts[0].evidence += [$(ev local/cache.txt)]" "$TMP/early-design.json" > "$TMP/case.json"
early_bad 'design 절의 ignore 된 근거' "$TMP/case.json" "$WANT_DES" "${IGNORED_SAYS[@]}"
jq ".design.contracts[0].evidence += [$(ev local/none.txt)]" "$TMP/early-design.json" > "$TMP/case.json"
early_bad '없는 근거는 종전 문구' "$TMP/case.json" "$WANT_DES" "is not an existing regular file"
: > "$MOCK_LOG"; put2 "$TMP/early-design.json"
expect2 "E1 정상 설계(추적·새 근거, ignore 된 요구 원문 출처)" 3 IMPL_DOCS_MISSING; [ "$(calls)" = validator ] || fail "E1: 정상 설계의 호출이 다름: $(calls)"
jq ".design.contracts[0].evidence += [$(ev local/cache.txt)]" "$AW/feature-contract.json" > "$TMP/case.json"
candidate_bad 'candidate 의 ignore 된 근거' design "$TMP/case.json" "$WANT_DES" "${IGNORED_SAYS[@]}"
contract_fixture_json early IMPL "${UNITS2[@]}" | jq "$GOOD_SOURCES | $TRUE_TESTS"' | .implementation.points[].changes[].operation = "MODIFY"' > "$TMP/early-impl.json"
ADD_SOURCE='.implementation.points[1].changes += [{kind:"EXACT_FILE", path:"docs/spec.md", operation:"MODIFY", purpose:"Update the document."}]'
WANT_SRC="$(early_want CHANGE_REQUEST_SOURCE /implementation/points/1/changes/1/path IMP-002)"
jq ".approach.decisions[0].evidence = [$(ev local/cache.txt)]" "$TMP/early-impl.json" > "$TMP/case.json"
early_bad 'approach 절의 ignore 된 근거' "$TMP/case.json" "$(early_want EVIDENCE_MISSING_FILE /approach/decisions/0/evidence/0/path DEC-001)" "${IGNORED_SAYS[@]}"
jq "$ADD_SOURCE" "$TMP/early-impl.json" > "$TMP/case.json"
early_bad '출처 변경' "$TMP/case.json" "$WANT_SRC" "${SOURCE_SAYS[@]}"
: > "$MOCK_LOG"; put2 "$TMP/early-impl.json"
expect2 "E1 바꾸지 않는 출처" 0 null; [ "validator|$(calls)" = "$want_calls" ] || fail "E1: 바꾸지 않는 출처의 호출이 다름: $(calls)"
jq "$ADD_SOURCE" "$AW/feature-contract.json" > "$TMP/case.json"
candidate_bad 'candidate 의 출처 변경' impl "$TMP/case.json" "$WANT_SRC" "${SOURCE_SAYS[@]}"
pass "E1: ignore 된 근거·요구 출처 변경은 초안·미리 보기·candidate 에서 원인·결과·대안과 함께 거부(모델 0회, 저장물 불변), 정상 근거와 바꾸지 않는 출처는 수용"

# ===== B3. 결정의 구조 규칙과 확산 보고 — 문서에 대한 계약 명령 =====
contract_fixture_json dec IMPL "01-core:src/a.txt,src/shared.txt:tests/a.sh" "02-more:src/b.txt,src/shared.txt:tests/b.sh" "03-tail:src/gen/old.txt:tests/c.sh" | jq "$TRUE_TESTS"'
  | .implementation.points[].changes[].operation = "MODIFY" | .implementation.points[0].changes[1].operation = "CREATE"
  | .approach.decisions += [{id:"DEC-004", implementation_refs:["IMP-001","IMP-002"], mode:"REQUIRED", category:"CONCURRENCY", contract:"Both units keep one lock order.", basis_refs:["DES-001"], evidence:[],
      change_refs:[{implementation_ref:"IMP-001", path:"src/shared.txt"},{implementation_ref:"IMP-002", path:"src/shared.txt"}]}]
  | .units[2].dependency_refs = ["DEC-004"]' > "$TMP/dec.json"
gap_ud() { printf '{"type":"USER_DECISION","id":"%s","scope":"impl","question":"q","answer":"a","link":{"kind":"WORKER_GAP","key":"01-core#1"},%s"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}\n' "$1" "${2:-}"; }
EXT='"scope_extension":[{"unit":"01-core","paths":["src/extra.txt"]}],'
gap_ud UD-001 "$EXT" > "$TMP/gap-ok.jsonl"
{ gap_ud UD-001 "$EXT"; gap_ud UD-002; } > "$TMP/gap-later.jsonl"
gap_ud UD-001 '"scope_extension":[{"unit":"02-more","paths":["src/extra.txt"]}],' > "$TMP/gap-unit.jsonl"
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$TMP/req2.txt"
dec_is() { # 이름 journal(없으면 빈 값) jq-필터 기대 {rule,pointer,id,path,units} 배열
  local got
  jq "$3" "$TMP/dec.json" > "$TMP/case.json" || fail "B3 $1: jq 실패"
  fc check --stage IMPL --feature-id dec --worktree "$P2" --request-txt "$TMP/req2.txt" ${2:+--journal "$2"} --before - "$TMP/case.json" > "$TMP/out" 2> "$TMP/err"
  [ ! -s "$TMP/err" ] || fail "B3 $1: check 오류: $(cat "$TMP/err")"
  got="$(jq -sc 'map({rule, pointer, id, path, units})' "$TMP/out")"; [ "$got" = "$4" ] || fail "B3 $1: $got"
}
R=/approach/decisions/3/change_refs
dec_is '공용 REQUIRED·읽기 의존성·같은 파일 순차 수정' '' . '[]'
dec_is 'IMP 범위 밖 경로(다른 unit 의 파일)' '' '.approach.decisions[3].change_refs[0].path = "src/b.txt"' "[{\"rule\":\"DECISION_CHANGE_REF_OUT_OF_SCOPE\",\"pointer\":\"$R/0/path\",\"id\":\"DEC-004\",\"path\":\"src/b.txt\",\"units\":[\"01-core\"]}]"
dec_is '비 canonical 경로' '' '.implementation.points[0].changes[1] |= (.kind = "NEW_FILE_ROOT" | .path = "src/x/") | .implementation.points[1].changes |= .[0:1] | .approach.decisions[3].change_refs = [{implementation_ref:"IMP-001", path:"src/x/../a.txt"}]' "[{\"rule\":\"DECISION_CHANGE_REF_OUT_OF_SCOPE\",\"pointer\":\"$R/0/path\",\"id\":\"DEC-004\",\"path\":\"src/x/../a.txt\",\"units\":[\"01-core\"]}]"
dec_is '연결되지 않은 IMP' '' '.approach.decisions[3].change_refs[0] = {implementation_ref:"IMP-003", path:"src/gen/old.txt"}' "[{\"rule\":\"DECISION_CHANGE_REF_UNLINKED\",\"pointer\":\"$R/0/implementation_ref\",\"id\":\"DEC-004\",\"path\":\"src/gen/old.txt\",\"units\":[\"03-tail\"]}]"
dec_is 'change_refs 누락' '' 'del(.approach.decisions[3].change_refs)' "[{\"rule\":\"SHAPE_SCHEMA\",\"pointer\":\"$R\",\"id\":\"DEC-004\",\"path\":null,\"units\":null}]"
dec_is 'DELEGATED 의 change_refs' '' '.approach.decisions[0].change_refs = []' '[{"rule":"DECISION_CHANGE_REF_MODE","pointer":"/approach/decisions/0/change_refs","id":"DEC-001","path":null,"units":["01-core"]}]'
dec_is '두 unit 의 DELEGATED' '' '.approach.decisions[0].implementation_refs = ["IMP-002","IMP-001"]' '[{"rule":"DECISION_DELEGATED_MULTI_UNIT","pointer":"/approach/decisions/0/implementation_refs","id":"DEC-001","path":null,"units":["01-core","02-more"]}]'
GAP_REF='.approach.decisions[3] |= (.resolved_gap_refs = ["01-core#1"] | .change_refs += [{implementation_ref:"IMP-001", path:"src/extra.txt"}])'
OUT_EXTRA="[{\"rule\":\"DECISION_CHANGE_REF_OUT_OF_SCOPE\",\"pointer\":\"$R/2/path\",\"id\":\"DEC-004\",\"path\":\"src/extra.txt\",\"units\":[\"01-core\"]}]"
dec_is 'gap 이 승인한 경로' "$TMP/gap-ok.jsonl" "$GAP_REF" '[]'
dec_is '뒤의 답이 승인하지 않은 경로' "$TMP/gap-later.jsonl" "$GAP_REF" "$OUT_EXTRA"
dec_is '다른 unit 에 승인된 경로' "$TMP/gap-unit.jsonl" "$GAP_REF" "$OUT_EXTRA"
dec_is 'gap 을 해결하지 않는 결정' "$TMP/gap-ok.jsonl" "$GAP_REF | del(.approach.decisions[3].resolved_gap_refs)" "$OUT_EXTRA"
spread='{"decisions":[{"id":"DEC-001","mode":"DELEGATED","direct_units":["01-core"],"transitive_units":[],"linked_points":[]},{"id":"DEC-002","mode":"DELEGATED","direct_units":["02-more"],"transitive_units":[],"linked_points":[]},{"id":"DEC-003","mode":"DELEGATED","direct_units":["03-tail"],"transitive_units":[],"linked_points":[]},{"id":"DEC-004","mode":"REQUIRED","direct_units":["01-core","02-more"],"transitive_units":[{"unit":"03-tail","path":["03-tail","DEC-004"]}],"linked_points":[{"unit":"01-core","ids":["IMP-002"]},{"unit":"02-more","ids":["IMP-001"]}]}]}'
jq "$CONTRACT_FIXTURE_TO_V1" "$TMP/dec.json" > "$TMP/dec1.json"
closure_list() { fc closure --unit "$2" --conventions /dev/null "$1" | jq -c '[.local.records[].id]'; }
for c in dec dec1; do   # 기대 closure 는 탐색 변경 전 런타임의 목록이다(버전 1 closure 의 바이트 비교는 smoke-contract-parity P7)
  got="$(fc decision-spread "$TMP/$c.json")" && [ "$got" = "$spread" ] || fail "B3: $c decision-spread 가 다름: $got"
  [ "$(closure_list "$TMP/$c.json" 01-core)" = '["SRC-001","REQ-001","DES-001","DES-002","AC-001","IMP-001","IMP-002","TST-001","DEC-001","DEC-004"]' ] \
    && [ "$(closure_list "$TMP/$c.json" 03-tail)" = '["SRC-001","REQ-001","DES-001","DES-002","DES-003","AC-003","IMP-001","IMP-002","IMP-003","TST-003","DEC-003","DEC-004"]' ] \
    || fail "B3: $c closure 가 다름: $(closure_list "$TMP/$c.json" 01-core) $(closure_list "$TMP/$c.json" 03-tail)"
done
jq '.stage = "DESIGN" | del(.implementation, .approach, .units)' "$TMP/dec.json" > "$TMP/case.json"; fc decision-spread "$TMP/case.json" > "$TMP/out"; [ "$?" = 2 ] && grep -q SHAPE_STAGE_KEYS "$TMP/out" || fail "B3: DESIGN 계약의 decision-spread 가 형식 진단 exit 2 가 아님"
pass "B3: change_refs 범위 밖·미연결·누락·DELEGATED, 여러 unit 의 DELEGATED 거부(관련 unit 표시), gap 승인은 그 key 의 마지막 답·그 unit 만, 공용 REQUIRED·읽기 의존성·순차 수정 통과, decision-spread·closure"

# ===== B4. 네 경로의 같은 진단 =====
design_pass four
contract_fixture_json four IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS"' | .implementation.points[].changes[].operation = "MODIFY"' > "$TMP/four.json"
echo '.implementation.points[0].changes[0].operation = "DELETE" | .approach.decisions[0].implementation_refs += ["IMP-002"]' > "$MOCK_STATE/designer.jq"
jq -f "$MOCK_STATE/designer.jq" "$TMP/four.json" > "$TMP/four-bad.json"
norm() { jq -sc 'map({rule, pointer, id, path, units}) | unique'; }
from_text() { grep -oE '\{"rule":"(CHANGE|DECISION)_[A-Z_]+"[^}]*\}' "$1" | norm; }
put2 "$TMP/four-bad.json"; : > "$MOCK_LOG"
expect2 "B4 초안" 3 CONTRACT_DRAFT_INVALID
plan_line "B4 CONTRACT_DRAFT_INVALID" DESIGN
draft_diags="$(jq -c '.diagnostics[]' "$AW/contract-draft.rejection.json" | norm)"
[ "$(jq 'length' <<< "$draft_diags")" = 2 ] || fail "B4: 초안 진단이 2건이 아님: $draft_diags"
rc="$(run2 --contract-impact)"; [ "$rc" = 0 ] && [ "$(from_text "$TMP/run.log")" = "$draft_diags" ] || { tail -20 "$TMP/run.log" >&2; fail "B4: --contract-impact 의 진단이 초안과 다름(rc $rc)"; }
grep -q '^  DEC-001 (DELEGATED): 직접 01-core, 02-more' "$TMP/run.log" && grep -q '^■ 잠정' "$TMP/run.log" || { tail -20 "$TMP/run.log" >&2; fail "B4: 거부된 초안의 미리 보기가 확산을 잠정으로 보이지 않음"; }
[ ! -s "$MOCK_LOG" ] || fail "B4: 초안 거부·미리 보기에서 모델이 불림: $(calls)"
put2 "$TMP/four.json"; : > "$MOCK_STATE/block"
rc="$(run2)"
[ "$rc" = 2 ] && grep -q DESIGNER_CANDIDATE_REJECTED "$TMP/run.log" && [ "$(calls)" = 'validator|designer' ] || { tail -20 "$TMP/run.log" >&2; fail "B4: 디자이너 candidate 거부가 exit 2·검증자 1+디자이너 1 이 아님(rc $rc, $(calls))"; }
plan_line "B4 DESIGNER_CANDIDATE_REJECTED" IMPL
[ "$(jq -c '.diagnostics[]' "$AW/reviews/designer-candidate-impl-round-01.rejection.json" | norm)" = "$draft_diags" ] || fail "B4: candidate 진단이 초안과 다름"
[ "$(sha < "$AW/feature-contract.json")" = "$(fc canon --sha "$TMP/four.json")" ] && [ ! -s "$AW/decisions.jsonl" ] || fail "B4: candidate 거부 뒤 정본·원장이 바뀜"
fc canon "$TMP/four-bad.json" > "$AW/feature-contract.json"
jq --arg s "$(sha < "$AW/feature-contract.json")" '.canonical_sha256 = $s' "$AW/contract-state.json" > "$TMP/st.json" && cp "$TMP/st.json" "$AW/contract-state.json"
: > "$MOCK_LOG"; expect2 "B4 저장된 계약" 3 CONTRACT_INVALID
plan_line "B4 CONTRACT_INVALID" IMPL
[ "$(from_text "$TMP/run.log")" = "$draft_diags" ] && [ ! -s "$MOCK_LOG" ] || fail "B4: 저장된 계약 게이트의 진단이 초안과 다르거나 모델이 불림: $(from_text "$TMP/run.log") / $(calls)"
pass "B4: 오케스트레이터 초안·--contract-impact·디자이너 candidate·저장된 계약 게이트가 같은 rule·pointer·id·path·units, 거부 뒤 모델 0회"

# ===== B5. 계획을 만들 수 없는 반환 =====
cp "$CFG2" "$TMP/config2.keep"; sed -i.bak 's|^CHECK_GUIDE_FILE=.*|CHECK_GUIDE_FILE="docs/nope.md"|' "$CFG2" && mv "$CFG2.bak" "$TMP/config2.bak"
expect2 "B5 저장된 계약" 3 CONTRACT_INVALID
jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -q 'impl-docs.md.* || \[CONTRACT PLAN\] unavailable: CHECK_GUIDE_FILE' || fail "B5: 계획을 만들 수 없는 사유가 참조 줄에 없음: $(jq -c .skill_reference "$AW/last-result.json")"
cp "$TMP/config2.keep" "$CFG2"
pass "B5: 계약 작성 계획 — IMPL_DOCS_MISSING·CONTRACT_DRAFT_INVALID·CONTRACT_INVALID 의 참조 줄에 경로·요약, 만들 수 없으면 종료 코드·사유 그대로 unavailable"

# ===== B6. 합의 에스컬레이션의 계획 안내 =====
esc_guide() { # 이름 target — detail 의 기록 명령·입력이 한 번이고 이 대기를 가리킨다
  local d; d="$(jq -r .detail "$AW/run-state.json")"
  [ "$(grep -oF -- '--record-decision <입력 파일>' <<< "$d" | grep -c .)" = 1 ] && sed -n 's/^.*입력: \({"version":1.*}\)$/\1/p' <<< "$d" | jq -e --arg t "$2" '.event.kind == "ESCALATION" and .event.target == $t and [.answers[].key] == ["B-01"]' >/dev/null \
    || fail "$1: 답 기록 안내가 다름: $d"
}
echo '.approach.decisions[0].contract += " Revised."' > "$MOCK_STATE/designer.jq"
for c in 'ASK_USER|ASK|validator' 'DEADLOCK|\nAGAIN z|validator|designer|validator' 'MAX_ROUNDS|\nAGAIN other|validator|designer|validator'; do
  why="${c%%|*}"; c="${c#*|}"; id="esc-$(tr 'A-Z_' 'a-z-' <<< "$why")"
  design_pass "$id"
  contract_fixture_json "$id" IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS"' | .implementation.points[].changes[].operation = "MODIFY"' > "$TMP/case.json"; put2 "$TMP/case.json"
  printf "${c%%|*}\n" > "$MOCK_STATE/block"; : > "$MOCK_LOG"
  expect2 "B6 impl $why" 2 "$why"
  [ "$(calls)" = "${c#*|}" ] || fail "B6 impl $why: 호출이 다름: $(calls)"
  plan_line "B6 impl $why" IMPL; esc_guide "B6 impl $why" impl
  : > "$MOCK_LOG"; expect2 "B6 impl $why 대기" 2 "$why"; [ ! -s "$MOCK_LOG" ] || fail "B6 impl $why: 대기 재실행이 모델을 부름: $(calls)"
  plan_line "B6 impl $why 대기" IMPL
done
new_feature esc-design; contract_fixture_design "$WT" esc-design "${UNITS2[@]}" || fail "B6: 설계 fixture 실패"
echo ASK > "$MOCK_STATE/block"; expect2 "B6 design ASK_USER" 2 ASK_USER; esc_guide "B6 design" design
! grep -qF '[CONTRACT PLAN]' "$TMP/run.log" "$AW/last-result.json" && [ ! -e "$AW/contract-plan.json" ] || fail "B6: 설계 에스컬레이션에 계약 작성 계획이 붙음: $(jq -c .skill_reference "$AW/last-result.json")"
pass "B6: impl 합의 ASK_USER·DEADLOCK·MAX_ROUNDS(첫 중단·대기 재실행)의 참조 줄·last-result.json 에 계획 경로·요약, design 합의 ASK_USER 에는 없음, 답 기록 안내는 한 번"
smoke_case_done draft; fi

if smoke_case late; then
# ===== V1. 첫 계약과 내려가기 =====
new_feature ver
[ "$(jq -r '.skill_reference[0] | test("CONTRACT PLAN")' "$AW/last-result.json")" = false ] && [ ! -e "$AW/contract-plan.json" ] || fail "V1: 설계 문서를 쓰는 DESIGN_MISSING 반환에 계약 작성 계획이 붙음"
CONTRACT_FIXTURE_SCHEMA_VERSION=1 contract_fixture_json ver DESIGN "${UNITS2[@]}" > "$TMP/ver1.json"
version_rejected() { # 이름 — 남은 초안이 CONTRACT_VERSION_REQUIRED 하나로 거부되고 모델 0회
  : > "$MOCK_LOG"; expect2 "$1" 3 CONTRACT_DRAFT_INVALID
  jq -e '[.diagnostics[] | [.rule, .pointer]] == [["CONTRACT_VERSION_REQUIRED", "/schema_version"]]' "$AW/contract-draft.rejection.json" >/dev/null && [ ! -s "$MOCK_LOG" ] \
    || fail "$1: CONTRACT_VERSION_REQUIRED 하나가 아니거나 모델이 불림: $(jq -c .diagnostics "$AW/contract-draft.rejection.json") / $(calls)"
}
put2 "$TMP/ver1.json"; version_rejected "V1 첫 버전 1 초안"; [ ! -f "$AW/feature-contract.json" ] || fail "V1: 거부된 첫 초안이 정본이 됨"
jq '.schema_version = 2' "$TMP/ver1.json" > "$TMP/case.json"; put2 "$TMP/case.json"; expect2 "V1 버전 2 설계" 3 IMPL_DOCS_MISSING
put2 "$TMP/ver1.json"; version_rejected "V1 버전 2 계약 위의 버전 1 초안"
pass "V1: 정본 없는 버전 1 초안과 버전 2 계약 위의 버전 1 초안 → CONTRACT_VERSION_REQUIRED(모델 0회)"

# ===== V2. 버전 1 로 design PASS 된 피처 =====
new_feature vdes
CONTRACT_FIXTURE_SCHEMA_VERSION=1 contract_fixture_design "$WT" vdes "${UNITS2[@]}" && seed_v1
expect2 "V2 버전 1 설계 합의" 3 IMPL_DOCS_MISSING; [ "$(calls)" = validator ] || fail "V2: 버전 1 설계 합의 호출이 다름: $(calls)"
CONTRACT_FIXTURE_SCHEMA_VERSION=1 contract_fixture_json vdes IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS" > "$TMP/case.json"; put2 "$TMP/case.json"
version_rejected "V2 버전 1 설계 위의 첫 버전 1 IMPL"
contract_fixture_json vdes IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS" > "$TMP/case.json"; contract_fixture_write "$WT" "$TMP/case.json"
: > "$MOCK_LOG"; expect2 "V2 버전 2 IMPL" 0 null
[ "$(calls)" = 'validator|worker 01-core|worker 02-more|reviewer' ] && [ "$(jq .schema_version "$AW/feature-contract.json")" = 2 ] || fail "V2: design PASS 가 재사용되지 않음: $(calls)"
pass "V2: 버전 1 design PASS — IMPL 은 버전 2 만 받고 design 검증자를 다시 부르지 않는다"

# ===== V3. 버전 1 IMPL — 워커 전 초안, 완료 unit, 열린 gap =====
new_feature vimp
CONTRACT_FIXTURE_SCHEMA_VERSION=1 contract_fixture_json vimp IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS" > "$TMP/case.json"; put2 "$TMP/case.json"; seed_v1
EDITED="Local naming inside the files of unit 01."
jq --arg c "$EDITED" '.approach.decisions[0].contract = $c' "$AW/feature-contract.json" > "$TMP/case.json"; put2 "$TMP/case.json"; : > "$MOCK_STATE/undecided-02"
expect2 "V3 버전 1 초안 수용 뒤 gap" 2 UNDECIDED
[ "$(calls)" = 'validator|validator|worker 01-core|worker 02-more' ] && [ "$(jq -r '.approach.decisions[0].contract' "$AW/feature-contract.json")" = "$EDITED" ] || fail "V3: 버전 1 초안 수용·호출이 다름: $(calls)"
done_sha="$(sha < "$AW/units/01-core/done.json")"; consensus_sha="$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)"
: > "$MOCK_LOG"
CONTRACT_FIXTURE_QUESTION="Which state?" CONTRACT_FIXTURE_ANSWER=A contract_fixture_decision "$WT" UD-001 impl WORKER_GAP '02-more#1'
GAP_DEC='.approach.decisions += [{id:"DEC-902", implementation_refs:["IMP-002"], mode:"DELEGATED", category:"LOCAL_EXPRESSION", contract:"Use state A.", basis_refs:[], evidence:[], resolved_gap_refs:["02-more#1"]}]'
jq "$GAP_DEC"' | .schema_version = 2 | .implementation.points[].changes[].operation = "MODIFY"' "$AW/feature-contract.json" > "$TMP/case.json"; put2 "$TMP/case.json"
expect2 "V3 gap 중 버전 2 이행" 3 CONTRACT_DRAFT_INVALID
jq -e 'all(.diagnostics[]; .rule == "OWNERSHIP_DOC_GAP") and any(.diagnostics[]; .pointer == "/schema_version")' "$AW/contract-draft.rejection.json" >/dev/null && [ ! -s "$MOCK_LOG" ] \
  || fail "V3: gap 중 이행이 OWNERSHIP_DOC_GAP 로 거부되지 않음: $(jq -c .diagnostics "$AW/contract-draft.rejection.json") / $(calls)"
jq "$GAP_DEC" "$AW/feature-contract.json" > "$TMP/case.json"; put2 "$TMP/case.json"
expect2 "V3 gap 해결" 0 null
[ "$(calls)" = 'worker 02-more|reviewer' ] && [ "$(sha < "$AW/units/01-core/done.json")" = "$done_sha" ] && [ "$(cat "$AW/consensus-design.json" "$AW/consensus-impl.json" | sha)" = "$consensus_sha" ] \
  && [ "$(jq .schema_version "$AW/feature-contract.json")" = 1 ] || fail "V3: 완료 unit·PASS 가 유지되지 않거나 추가 호출이 있음: $(calls)"
pass "V3: 버전 1 IMPL — 워커 전·gap 중 버전 1 초안 수용, gap 중 버전 2 이행은 OWNERSHIP_DOC_GAP, 완료 unit·합의 PASS 유지(해결 뒤 호출 = 워커 02 + 리뷰어)"
smoke_case_done late; fi

if smoke_case preflight || smoke_case preflight-late; then
# ===== F. 프로젝트 계약 preflight — 가상의 프로젝트: 검사 설정 두 개(config/lint-ignore·config/fast-ignore), 실제 시그니처(src/api.txt), 주석 규칙 =====
mkdir -p "$P2/config"; echo src/gen/ > "$P2/config/lint-ignore"; : > "$P2/config/fast-ignore"; echo 'render(id: number): string' > "$P2/src/api.txt"
cat > "$TMP/bin/preflight" <<'EOM'
#!/usr/bin/env bash
echo run >> "$PF/calls"; env | grep '^CONTRACT_PREFLIGHT_' | LC_ALL=C sort > "$PF/env"; pwd -P > "$PF/cwd"
C="$CONTRACT_PREFLIGHT_CONTRACT"; R="$CONTRACT_PREFLIGHT_RESULT"
item() { jq -nc --arg s "$1" --arg c "$2" --arg m "$3" --arg r "$4" --arg p "${5:-}" --arg k "${6:-}" '{version:1, items:[{status:$s, code:$c, message:$m, record_id:$r} + (if $p == "" then {} else {path:$p} end) + (if $k == "" then {} else {check:$k} end)]}' > "$R"; }
pass_result() { printf '{"version":1,"items":[]}' > "$R"; }
case "$(cat "$PF/mode")" in
  coverage) # 최종 lint 가 빼는 생성 파일은 활성 fast checker 도 빼야 한다
    gen="$(jq -r '.implementation.points[] | .id as $i | .changes[] | select(.path | startswith("src/gen/")) | "\($i) \(.path)"' "$C" | head -1)"
    if [ -n "$gen" ] && grep -q src/gen/ config/lint-ignore && ! grep -q src/gen/ config/fast-ignore; then item FAIL GENERATED_COVERAGE "excluded from lint but not from the fast checker" "${gen%% *}" "${gen#* }" FAST_CHECK_CMD; exit 1; fi
    pass_result;;
  signature) sig="$(jq -r '.implementation.points[0].symbols[0].signature' "$C")"; grep -qxF "$sig" src/api.txt || { item FAIL SIGNATURE_MISMATCH "declared $sig" IMP-001 src/api.txt; exit 1; }; pass_result;;
  comment) if jq -e 'any(.approach.decisions[]; .contract | test("marker comment"))' "$C" >/dev/null; then item FAIL COMMENT_RULE "marker comments are not allowed" DEC-001; echo "comment rule"; exit 1; fi; pass_result;;
  unknown) item UNKNOWN NEEDS_CODE "only the generated code can tell" IMP-001 src/gen/api.txt;;
  timeout) sleep 30;; exit2) exit 2;; broken) echo '{"version":1,"items":[{"status":"PASS"' > "$R";; noresult) ;;
  nowhere) printf '{"version":1,"items":[{"status":"UNKNOWN","code":"X","message":"names neither a record nor a path"}]}' > "$R";;
  fail0) item FAIL X "m" IMP-001;; pass1) pass_result; echo "exit 1 without a FAIL item"; exit 1;;
  write) echo polluted >> src/b.txt; pass_result;; stage) git add config; pass_result;;
  revised) ! grep -q 'Revised\.' "$C" || { echo "probe crashed"; exit 2; }; pass_result;;   # 디자이너가 고친 candidate 에서만 실행 오류
  *) pass_result;;
esac
EOM
chmod +x "$TMP/bin/preflight"; export PF="$TMP/pf"; mkdir -p "$PF"; : > "$PF/calls"
set_preflight() { sed -i.bak "s|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=\"$1\"|; s|^CONTRACT_PREFLIGHT_TIMEOUT_SEC=.*|CONTRACT_PREFLIGHT_TIMEOUT_SEC=${2:-60}|" "$CFG2" && mv "$CFG2.bak" "$PF/config.bak"; }
mode() { echo "$1" > "$PF/mode"; : > "$PF/calls"; : > "$MOCK_LOG"; }
ran() { wc -l < "$PF/calls" | tr -d ' '; }
GEN='.implementation.points[].changes[].operation = "MODIFY" | .implementation.points[0].changes += [{kind:"EXACT_FILE", path:"src/gen/api.txt", operation:"CREATE", purpose:"Generated client."}]
  | .implementation.points[0].symbols = [{path:"src/a.txt", name:"render", action:"ADD", signature:"render(id: string): string"}]'
pf_snap() { mkdir -p "$TMP/s4"; for f in feature-contract.json contract-state.json consensus-design.json contract-draft.toon; do cp "$AW/$f" "$TMP/s4/$f"; done; tree_sum > "$TMP/s4/tree"; }
pf_ready() { # feature-id — design PASS 뒤 구현 초안까지 쓰고 저장물을 기억한다
  set_preflight ""; design_pass "$1"
  contract_fixture_json "$1" IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS | $GEN" > "$TMP/pf.json"; put2 "$TMP/pf.json"; pf_snap; set_preflight "$TMP/bin/preflight"
}
pf_same() { # 이름 — 정본·state·합의·초안·소스(검사 설정 포함) 불변, 모델 0회
  local f; for f in feature-contract.json contract-state.json consensus-design.json contract-draft.toon; do cmp -s "$AW/$f" "$TMP/s4/$f" || fail "$1: $f 바이트가 바뀜"; done
  [ "$(tree_sum)" = "$(cat "$TMP/s4/tree")" ] && [ ! -s "$MOCK_LOG" ] || fail "$1: 소스가 바뀌었거나 모델이 불림: $(calls)"
}

# F1. 위반
fi
if smoke_case preflight; then
pf_ready pf
violation() { # 이름 모드 기대-진단
  mode "$2"; expect2 "F1 $1" 3 CONTRACT_DRAFT_INVALID
  jq -e --argjson want "$3" '[.diagnostics[] | del(.message)] == [$want]' "$AW/contract-draft.rejection.json" >/dev/null || fail "F1 $1: 진단이 다름: $(jq -c .diagnostics "$AW/contract-draft.rejection.json")"
  [ "$(ran)" = 1 ] && jq -e '.status == "VIOLATION"' "$AW/contract-preflight/last.json" >/dev/null || fail "F1 $1: 1회 실행·VIOLATION 기록이 아님"
  pf_same "F1 $1"
}
violation '생성 파일 커버리지(출력 없는 exit 1)' coverage '{"rule":"CONTRACT_PREFLIGHT_VIOLATION","pointer":"","id":"IMP-001","path":"src/gen/api.txt","check":"FAST_CHECK_CMD"}'
grep -q 'GENERATED_COVERAGE: excluded from lint' "$TMP/run.log" && grep -q '"check":"FAST_CHECK_CMD"' "$TMP/run.log" || fail "F1: 중단 사유에 빠진 검사·message 가 없음"
[ "$(cat "$PF/cwd")" = "$(cd "$WT" && pwd -P)" ] && grep -qx "CONTRACT_PREFLIGHT_PLAN=$AW/contract-plan.json" "$PF/env" && grep -qx "CONTRACT_PREFLIGHT_ROOT=$(cd "$WT" && pwd)" "$PF/env" \
  && ( cd "$WT" && git cat-file -e "$(sed -n 's/^CONTRACT_PREFLIGHT_BASE_TREE=//p' "$PF/env"):src/a.txt" ) && [ "$(sha < "$(sed -n 's/^CONTRACT_PREFLIGHT_CONTRACT=//p' "$PF/env")")" = "$(fc canon --sha "$TMP/pf.json")" ] || fail "F1: 명령이 받은 입력이 다름: $(cat "$PF/env")"
violation 'API 시그니처' signature '{"rule":"CONTRACT_PREFLIGHT_VIOLATION","pointer":"","id":"IMP-001","path":"src/api.txt"}'
jq '.approach.decisions[0].contract = "Empty the file and leave a marker comment."' "$TMP/pf.json" > "$TMP/case.json"; put2 "$TMP/case.json"; pf_snap
violation '표시 주석' comment '{"rule":"CONTRACT_PREFLIGHT_VIOLATION","pointer":"","id":"DEC-001"}'
put2 "$TMP/pf.json"; pf_snap
pass "F1: 생성 파일 커버리지·API 시그니처·표시 주석 규칙 위반 → 레코드·경로·빠진 검사를 담은 CONTRACT_PREFLIGHT_VIOLATION, 모델 0회, 정본·초안·검사 설정 불변(하네스는 제외도 대체도 하지 않는다)"

# F2. 실행 오류
pf_error() { # 이름 kind 기대-실행-수
  expect2 "F2 $1" 2 CONTRACT_PREFLIGHT_ERROR
  jq -r .detail "$AW/run-state.json" | grep -q ": $2: " && [ "$(ran)" = "$3" ] && [ ! -s "$MOCK_LOG" ] || fail "F2 $1: kind $2·실행 $3회·모델 0회가 아님: $(jq -r .detail "$AW/run-state.json") / $(ran) / $(calls)"
}
for c in 'exit2 UNEXPECTED_EXIT' 'broken RESULT_INVALID' 'noresult RESULT_INVALID' 'nowhere RESULT_INVALID' 'fail0 RESULT_INCONSISTENT' 'pass1 RESULT_INCONSISTENT'; do
  mode "${c% *}"; pf_error "${c% *}" "${c#* }" 1; pf_same "F2 ${c% *}"
done
jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -q 'exit-states-resume.md:L[0-9]*-L[0-9]* (### `CONTRACT_PREFLIGHT_ERROR`.* || \[CONTRACT PLAN\] ' || fail "F2: 참조 줄에 CONTRACT_PREFLIGHT_ERROR 절과 계약 작성 계획이 없음"
set_preflight "$TMP/bin/preflight" 1; mode timeout; pf_error timeout TIMEOUT 1; pf_same "F2 timeout"
set_preflight "$TMP/bin/no-such-preflight"; mode ok; pf_error '없는 명령' COMMAND_NOT_RUNNABLE 0; pf_same "F2 없는 명령"
set_preflight "$TMP/bin/preflight"
index_sum() { (cd "$WT" && git ls-files --stage -v | sha); }
mode write; pf_error '소스 변경' WORKTREE_MODIFIED 1; [ "$(tail -1 "$WT/src/b.txt")" = polluted ] || fail "F2: 명령이 바꾼 파일을 원복함"
mode ok; pf_error '소스 변경이 남은 재실행' WORKTREE_MODIFIED 0
echo "base b" > "$WT/src/b.txt"; pf_same "F2 소스 복구"
idx="$(index_sum)"; mode stage; pf_error 'index 변경' INDEX_MODIFIED 1; [ "$(index_sum)" != "$idx" ] || fail "F2: 명령이 바꾼 index 를 원복함"
mode ok; pf_error 'index 변경이 남은 재실행' INDEX_MODIFIED 0
(cd "$WT" && git reset -q); [ "$(index_sum)" = "$idx" ] || fail "F2: 픽스처 — index 복구 실패"; pf_same "F2 index 복구"
pass "F2: 종료 코드·깨진 결과·모순·타임아웃·없는 명령·소스·index 변경 → CONTRACT_PREFLIGHT_ERROR(모델 0회, 수용·원복 없음), 변경이 남으면 명령을 다시 실행하지 않는다"

# F3. 수용 — 생성 파일이 정상 검사 대상인 프로젝트(PASS), 판정 불가(UNKNOWN), 설계 초안(SKIPPED)
: > "$WT/config/lint-ignore"; mode coverage; cfg_before="$(cd "$WT" && cat config/*)"
TARGETED_TEST_TIMEOUT_SEC=77 expect2 "F3 PASS" 0 null
grep -q "\[CONFIG\] 환경 변수가 config.sh 의 값 대신 쓰인다: .*TARGETED_TEST_TIMEOUT_SEC='77'(config.sh '1800')" "$TMP/run.log" || fail "F3: 셸 export 가 설정을 덮은 사실이 로그에 없음"
[ "$(ran)" = 1 ] && [ "$(calls)" = 'validator|worker 01-core|worker 02-more|reviewer' ] && jq -e '.status == "PASS" and .items == []' "$AW/contract-preflight/last.json" >/dev/null && [ "$(cd "$WT" && cat config/*)" = "$cfg_before" ] \
  || fail "F3 PASS: 실행 1회·종전 호출·PASS 기록이 아니거나 검사 설정이 바뀜: $(ran) / $(calls)"
# 선택 검사가 없는 프로젝트의 워커도 검사 소유권을 받는다: 이 unit 의 argv, 러너가 바로 돌린다는 것, 먼저 돌리지 않고 돌려주는 것이 기본이라는 것
f3_prompt="$MOCK_STATE/worker-01.prompt"
grep -q 'The runner decides whether this unit passes' "$f3_prompt" && grep -q 'Default: when the code is written, return DONE without running the targeted set' "$f3_prompt" && ! grep -q 'Run only the tests you wrote or changed in this unit' "$f3_prompt" && grep -q 'Never describe a check you did not run as passed' "$f3_prompt" \
  && ! grep -q '^\[CHECK PLAN — ' "$f3_prompt" && sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' "$f3_prompt" | grep -q 'targeted_test' || fail "F3: 워커 프롬프트에 검사 소유권이나 이 unit 의 targeted_test 가 없음"
pf_ready pfu; mode unknown
expect2 "F3 UNKNOWN" 0 null
[ "$(ran)" = 1 ] && [ "$(calls)" = 'validator|worker 01-core|worker 02-more|reviewer' ] && jq -e '.status == "UNKNOWN" and ([.items[].status] == ["UNKNOWN"])' "$AW/contract-preflight/last.json" >/dev/null \
  && grep -q '판정 불가(UNKNOWN)' "$TMP/run.log" && grep -q '| UNKNOWN NEEDS_CODE \[IMP-001 · src/gen/api.txt\]: only the generated' "$TMP/run.log" && ! grep -q '\[contract-preflight\].*통과 —' "$TMP/run.log" || fail "F3 UNKNOWN: 수용·UNKNOWN 기록·로그가 아님: $(ran) / $(calls)"
new_feature pfd; mode fail0; contract_fixture_design "$WT" pfd "${UNITS2[@]}"
expect2 "F3 설계 초안" 3 IMPL_DOCS_MISSING
[ "$(ran)" = 0 ] && grep -q '\[contract-preflight\] 생략(SKIPPED): stage DESIGN' "$TMP/run.log" && [ ! -e "$AW/contract-preflight" ] || fail "F3: 설계 초안에서 preflight 가 실행됨"
pass "F3: 생성 파일이 정상 검사 대상이면 그대로 수용(제외 없음), UNKNOWN 은 수용하되 기록·로그에 UNKNOWN, 설계 초안은 SKIPPED — 수용마다 1회, 모델 호출 수 종전 그대로"

# F4. 재사용 없음과 게이트 누락 — 게이트 직접 호출
gate() { ( cd "$WT" && source "$LOADER2" && source "$P2/.claude/skills/feature/scripts/fast-check.sh" && eval "${2:-:}" && contract_preflight_gate IMPL "$1" "$TMP/gate.diags" ) > "$TMP/gate.log" 2>&1; echo $?; }
reruns() { # 이름 기대-반환 기대-실행-수 candidate [설정 대입]
  local rc; : > "$PF/calls"; : > "$TMP/gate.diags"; rc="$(gate "$4" "${5:-}")"; [ "$rc" = "$2" ] && [ "$(ran)" = "$3" ] || { cat "$TMP/gate.log" >&2; fail "F4 $1: 반환 $2·실행 $3회 기대, 실제 $rc·$(ran)"; }
}
fc canon "$TMP/pf.json" > "$TMP/c1.json"; jq '.units[0].goal = "Another goal."' "$TMP/pf.json" > "$TMP/case.json"; fc canon "$TMP/case.json" > "$TMP/c2.json"
mode unknown; reruns '첫 실행' 0 1 "$TMP/c1.json"; reruns '같은 입력' 0 1 "$TMP/c1.json"
# 하네스가 볼 수 없는 입력(작업 트리 밖의 도구)이 바뀌어도 직전 통과로 넘어가지 않는다
mode ok; reruns '외부 입력 변경 전' 0 1 "$TMP/c1.json"; mode signature; reruns '외부 입력 변경' 1 1 "$TMP/c1.json"; mode unknown
reruns '후보 변경' 0 1 "$TMP/c2.json"; reruns '제한 시간 변경' 0 1 "$TMP/c2.json" 'CONTRACT_PREFLIGHT_TIMEOUT_SEC=61'
reruns '계획 변경' 0 1 "$TMP/c2.json" 'CONTRACT_PREFLIGHT_TIMEOUT_SEC=61; LINT_POLICY_PATHS=config'
echo more >> "$WT/src/a.txt"; reruns '작업 트리 변경' 0 1 "$TMP/c2.json" 'CONTRACT_PREFLIGHT_TIMEOUT_SEC=61; LINT_POLICY_PATHS=config'
echo signature > "$PF/mode"; reruns '명령 변경' 1 1 "$TMP/c2.json" 'CONTRACT_PREFLIGHT_CMD="$CONTRACT_PREFLIGHT_CMD # v2"'; reruns '위반은 다시 실행' 1 1 "$TMP/c2.json" 'CONTRACT_PREFLIGHT_CMD="$CONTRACT_PREFLIGHT_CMD # v2"'
step() { ( cd "$WT" && source "$LOADER2" && CONTRACT_PREFLIGHT_CMD="$1" && contract_preflight_step IMPL "$TMP/c1.json" "$TMP/gate.diags" ) > "$TMP/gate.log" 2>&1; echo $?; }
[ "$(step ' ')" = 0 ] && [ "$(step true)" = 2 ] && grep -q '검사 없이 수용하지 않는다' "$TMP/gate.log" || fail "F4: 게이트 없는 실행이 미설정=생략·설정=환경 오류가 아님"
pass "F4: 직전 기록이 PASS·UNKNOWN 이고 추적되는 입력이 모두 같아도 다시 실행(외부 도구만 바뀐 위반을 잡는다), 설정됐는데 게이트가 없으면 환경 오류"
smoke_case_done preflight; fi

if smoke_case preflight-late; then

# F5. 디자이너 candidate 의 실행 오류 — 러너 경유
pf_ready pfc; mode revised; : > "$MOCK_STATE/block"
echo '.approach.decisions[0].contract += " Revised."' > "$MOCK_STATE/designer.jq"
candidate_error() { # 이름 역할-호출 preflight-실행-수
  expect2 "F5 $1" 2 CONTRACT_PREFLIGHT_ERROR
  [ "$(jq -r .status "$AW/run-state.json")" = NEED_USER ] && jq -r .detail "$AW/run-state.json" | grep -q 'UNEXPECTED_EXIT' && [ "$(calls)" = "$2" ] && [ "$(ran)" = "$3" ] \
    || fail "F5 $1: 사유·호출 '$2'·실행 $3회가 아님: $(jq -r .detail "$AW/run-state.json") / $(calls) / $(ran)"
  jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -q '### `CONTRACT_PREFLIGHT_ERROR`.* || \[CONTRACT PLAN\] ' || fail "F5 $1: 참조 줄에 그 절과 계획이 없음"
  [ "$(sha < "$AW/feature-contract.json")" = "$(fc canon --sha "$TMP/pf.json")" ] && [ ! -s "$AW/decisions.jsonl" ] && [ "$(tree_sum)" = "$(cat "$TMP/s4/tree")" ] || fail "F5 $1: 정본·원장·소스가 바뀜"
}
candidate_error '첫 실행' 'validator|designer' 2
: > "$MOCK_LOG"; candidate_error '고치지 않은 재실행' '' 3
mode ok; expect2 "F5 고친 뒤" 0 null
[ "$(calls)" = 'validator|worker 01-core|worker 02-more|reviewer' ] && [ "$(ran)" = 1 ] && jq -e '.approach.decisions[0].contract | endswith(" Revised.")' "$AW/feature-contract.json" >/dev/null \
  && [ "$(jq -s '[.[] | select(.type == "DISPOSITION")] | length' "$AW/decisions.jsonl")" = 1 ] || fail "F5: 저장한 candidate 가 디자이너 없이 수용되지 않음: $(calls) / $(ran)"
pass "F5: 디자이너 candidate 의 preflight 실행 오류 → 러너 NEED_USER CONTRACT_PREFLIGHT_ERROR(정본·원장 불변), 고친 뒤 디자이너 0회로 저장한 candidate 수용 → DONE"

# F6. 수용 때 판정하지 못한 unit 의 진입 재확인
cat > "$TMP/bin/late" <<'EOM'
#!/usr/bin/env bash
echo "run ${CONTRACT_PREFLIGHT_UNIT:-accept}" >> "$PF/calls"
s=UNKNOWN; rc=0; if [ -n "${CONTRACT_PREFLIGHT_UNIT:-}" ]; then s="$(cat "$PF/late")"; fi; [ "$s" != FAIL ] || rc=1
jq -nc --arg s "$s" '{version:1, items:[{status:"PASS", code:"OK", message:"m", record_id:"01-core"}, {status:$s, code:"LATE_FILE", message:"needs the file of 01-core", record_id:"02-more"}]}' > "$CONTRACT_PREFLIGHT_RESULT"
exit $rc
EOM
chmod +x "$TMP/bin/late"
pf_ready pfl; set_preflight "$TMP/bin/late"; mode late; echo FAIL > "$PF/late"
# 수용 뒤에 거부된 후보가 마지막 기록을 덮어도 정본의 수용 기록으로 판단한다: 01 의 워커가 끝나기 전에 last.json 을 다른 후보의 것으로 바꾼다
sed -i.bak 's|^    echo "worker $unit" >> "$MOCK_LOG";|    if [ -f "$MOCK_STATE/clobber" ]; then printf "%s" "{\\"candidate_sha256\\":\\"0\\",\\"items\\":[]}" > .agent-work/contract-preflight/last.json; fi; &|' "$TMP/bin/codex" && mv "$TMP/bin/codex.bak" "$TMP/codex.before-clobber" && chmod +x "$TMP/bin/codex" || fail "F6: 픽스처 준비 실패"
: > "$MOCK_STATE/clobber"
expect2 "F6 늦은 오류" 2 UNIT_TEST_COMMAND_INVALID
mv "$MOCK_STATE/clobber" "$MOCK_STATE/clobber.used"; grep -q '"candidate_sha256":"0"' "$AW/contract-preflight/last.json" || fail "F6: 픽스처 — 마지막 기록이 바뀌지 않음"
[ "$(calls)" = 'validator|worker 01-core' ] && [ "$(paste -sd'|' "$PF/calls")" = 'run accept|run 02-more' ] || fail "F6: 02 의 워커가 불렸거나 재확인이 한 번이 아님: $(calls) / $(cat "$PF/calls")"
jq -r .detail "$AW/run-state.json" | grep -q 'LATE_FILE: needs the file of 01-core' && [ "$(jq -r .test_retries "$AW/run-state.json")" = 0 ] && [ ! -e "$AW/units/02-more/done.json" ] \
  && jq -e '.status == "UNKNOWN"' "$AW/contract-preflight/accepted/$(sha < "$AW/feature-contract.json").json" >/dev/null || fail "F6: 사유·수정 한도·수용 기록이 다름: $(jq -c '{detail,test_retries}' "$AW/run-state.json")"
echo PASS > "$PF/late"; mode late; expect2 "F6 앞 unit 결과를 고친 뒤" 0 null
[ "$(calls)" = 'worker 02-more|reviewer' ] && [ "$(cat "$PF/calls")" = 'run 02-more' ] || fail "F6: 고친 뒤 02 부터 이어지지 않음: $(calls) / $(cat "$PF/calls")"
pass "F6: 수용 때 UNKNOWN 이던 unit 은 진입에서 한 번 다시 확인 — 틀리면 그 unit 의 워커·수정 턴 0회로 UNIT_TEST_COMMAND_INVALID, 풀리면 그대로 진행(UNKNOWN 없는 unit 은 재확인 없음)"

# F8. 검증자 응답 오류 — 러너의 종료 사유에 위반이 실리고, 그대로 재실행하면 이어서 끝난다
pf_ready pfv; mode ok; echo 'AGAIN invariant' > "$MOCK_STATE/block"
expect2 "F8 응답 오류" 1 ENV_ERROR
[ "$(calls)" = validator ] && jq -r .detail "$AW/run-state.json" | grep -q '근거·연계 필드가 빠지거나 어긋난 blocker(B-01).*검증자 응답 오류로 중단.*한 번 재실행하면 새 검증자가' || fail "F8: 종료 사유에 위반과 다음 행동이 없음: $(jq -r .detail "$AW/run-state.json") / $(calls)"
: > "$MOCK_LOG"; expect2 "F8 재실행" 0 null
[ "$(calls)" = 'validator|worker 01-core|worker 02-more|reviewer' ] || fail "F8: 재실행이 검증자부터 이어지지 않음: $(calls)"
pass "F8: 검증자 응답 오류 → ENV_ERROR 의 detail 에 위반과 다음 행동, 같은 명령의 재실행으로 완료"

# F7. 이 저장소의 어댑터 — 실제 실행기의 계획으로 스모크 선택을 확인한다
( cd "$P2" && mkdir -p tests && cp "$PROJECT_SRC/tests/run-smokes.sh" "$PROJECT_SRC/tests/contract-preflight.sh" tests/ \
  && for n in smoke-change smoke-change-txn; do printf '#!/usr/bin/env bash\nexit 0\n' > "tests/$n.sh"; done \
  && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm smokes ) || fail "F7: 픽스처 준비 실패"
smoke_argv() { jq -c --argjson a "$1" "${2:-.} | .units[0].targeted_test.argv = \$a" "$TMP/pf.json"; }
creates() { printf '.implementation.points[%s].changes += [{kind:"EXACT_FILE", path:"tests/smoke-new.sh", operation:"CREATE", purpose:"New smoke."}]' "$1"; }   # 어느 IMP(= unit)가 새 스모크를 만드는가
pf_ready pfs; set_preflight "bash tests/contract-preflight.sh"; f7_sha="$(sha < "$AW/feature-contract.json")"
f7_reject() { # 이름 argv 코드 [계약 변경 jq]
  smoke_argv "$2" "${4:-.}" > "$TMP/case.json"; put2 "$TMP/case.json"; : > "$MOCK_LOG"; expect2 "F7 $1" 3 CONTRACT_DRAFT_INVALID
  jq -e --arg c "$3" '(.diagnostics | length) == 1 and .diagnostics[0].rule == "CONTRACT_PREFLIGHT_VIOLATION" and .diagnostics[0].id == "01-core" and (.diagnostics[0].message | startswith($c + ": ") and contains("/units/0/targeted_test/argv"))' "$AW/contract-draft.rejection.json" >/dev/null \
    || fail "F7 $1: 진단이 다름: $(jq -c .diagnostics "$AW/contract-draft.rejection.json")"
  [ ! -s "$MOCK_LOG" ] && [ "$(sha < "$AW/feature-contract.json")" = "$f7_sha" ] || fail "F7 $1: 모델이 불렸거나 정본이 바뀜: $(calls)"
}
f7_reject '없는 이름' '["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-nope.sh"]' SMOKE_NO_MATCH
f7_reject '부분 이름' '["bash","tests/run-smokes.sh","--strict-selectors","smoke-chan"]' SMOKE_NOT_EXACT
f7_reject '엄격하지 않은 선택' '["bash","tests/run-smokes.sh","tests/smoke-change.sh"]' SMOKE_STRICT_REQUIRED
f7_reject '계획만' '["bash","tests/run-smokes.sh","--strict-selectors","--plan","tests/smoke-change.sh"]' SMOKE_PLAN_ONLY
f7_reject '뒤 unit 이 만들 파일' '["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-new.sh"]' SMOKE_NO_MATCH "$(creates 1)"
f7_good='["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-change.sh"]'
smoke_argv "$f7_good" > "$TMP/pf-good.json"; put2 "$TMP/pf-good.json"; : > "$MOCK_LOG"; : > "$MOCK_STATE/block"
echo '.units[0].targeted_test.argv[3] = "smoke-chan"' > "$MOCK_STATE/designer.jq"
expect2 "F7 candidate" 2 DESIGNER_CANDIDATE_REJECTED
[ "$(calls)" = 'validator|designer' ] && [ "$(sha < "$AW/feature-contract.json")" = "$(fc canon --sha "$TMP/pf-good.json")" ] && [ ! -s "$AW/decisions.jsonl" ] \
  && jq -e 'any(.diagnostics[]; .rule == "CONTRACT_PREFLIGHT_VIOLATION" and (.message | startswith("SMOKE_NOT_EXACT: ")))' "$AW/reviews/designer-candidate-impl-round-01.rejection.json" >/dev/null \
  || fail "F7: 잘못된 candidate 가 정본·원장 불변으로 거부되지 않음: $(calls)"
rc="$(run2 --contract-draft --from-candidate .agent-work/reviews/designer-candidate-impl-round-01.toon)"
[ "$rc" = 1 ] && [ ! -e "$AW/contract-draft.toon" ] && grep -q '범위 변경만으로 거부된 것이 아니다' "$TMP/run.log" || fail "F7: 범위가 아닌 이유로 거부된 candidate 를 초안으로 받음(rc $rc)"
# 앞 unit 이 만들기로 한 파일은 UNKNOWN 으로 수용하고, 01 이 만들지 않았으면 02 진입에서 틀린 선택으로 멈춘다
pf_ready pfn; set_preflight "bash tests/contract-preflight.sh"
smoke_argv '["true"]' "$(creates 0) | .units[1].targeted_test.argv = [\"bash\",\"tests/run-smokes.sh\",\"--strict-selectors\",\"tests/smoke-new.sh\"]" > "$TMP/case.json"; put2 "$TMP/case.json"; : > "$MOCK_LOG"
expect2 "F7 앞 unit 이 만들 파일" 2 UNIT_TEST_COMMAND_INVALID
[ "$(calls)" = 'validator|worker 01-core' ] && jq -e '[.items[] | [.record_id, .status, .code]] == [["02-more","UNKNOWN","SMOKE_NO_MATCH"]]' "$AW/contract-preflight/accepted/$(sha < "$AW/feature-contract.json").json" >/dev/null \
  && jq -e '[.items[] | [.record_id, .status]] == [["02-more","FAIL"]]' "$AW/contract-preflight/units/02-more/last.json" >/dev/null || fail "F7: 앞 unit 이 만들 파일의 선택이 UNKNOWN → 진입 재확인 FAIL 이 아님: $(calls) / $(jq -c .items "$AW/contract-preflight/last.json")"
pass "F7: 이 저장소의 어댑터 — 없는 이름·부분 이름·엄격하지 않은 선택·계획만 내는 argv 는 초안에서 모델 0회로, 디자이너 candidate 에서도 정본·원장 불변으로 거부, 앞 unit 이 만들 파일은 UNKNOWN 뒤 진입에서 재확인"

# D1. 디자이너의 범위 변경 → 승인 뒤 그 candidate 를 초안으로
set_preflight ""; design_pass scope
contract_fixture_json scope IMPL "${UNITS2[@]}" | jq "$TRUE_TESTS"' | .implementation.points[].changes[].operation = "MODIFY"' > "$TMP/scope.json"; put2 "$TMP/scope.json"
echo '.implementation.points[0].changes += [{kind:"EXACT_FILE", path:"src/gen/old.txt", operation:"MODIFY", purpose:"Registration the change needs."}]' > "$MOCK_STATE/designer.jq"
: > "$MOCK_STATE/block"; : > "$MOCK_LOG"
expect2 "D1 범위 변경" 2 DESIGNER_CANDIDATE_REJECTED
d1_cand=".agent-work/reviews/designer-candidate-impl-round-01.toon"; d1_canon="$(sha < "$AW/feature-contract.json")"
grep -q 'src/gen/old.txt' "$TMP/run.log" && grep -qF -- "--contract-draft --from-candidate $d1_cand" "$TMP/run.log" || { tail -5 "$TMP/run.log" >&2; fail "D1: 바뀐 경로·쓸 명령 안내가 없음"; }
rc="$(run2 --contract-draft --from-candidate "$d1_cand")"
[ "$rc" = 0 ] && cmp -s "$AW/contract-draft.toon" "$WT/$d1_cand" && [ "$(cat "$AW/contract-draft.base")" = "$d1_canon" ] && [ "$(sha < "$AW/feature-contract.json")" = "$d1_canon" ] || { cat "$TMP/run.log" >&2; fail "D1: candidate 가 초안이 되지 않았거나 정본이 바뀜(rc $rc)"; }
# 디자이너가 아니라 초안이 계약을 바꿨다 — 새 계약의 첫 검증에서 나온 문제에도 디자이너 차례가 있어야 한다(종결 라운드로 넘기면 MAX_ROUNDS 로 멈춘다)
echo '.approach.decisions[0].contract += " Revised."' > "$MOCK_STATE/designer.jq"; : > "$MOCK_STATE/block"
: > "$MOCK_LOG"; expect2 "D1 승인한 범위" 0 null
! grep -q 'OWNERSHIP_SCOPE_CHANGED' "$MOCK_STATE/designer.prompt" || fail "D1: 새 계약의 디자이너가 옛 계약의 거부 진단을 받음"
grep -q '디자이너 차례에 계약이 초안 수용으로 바뀌었다' "$TMP/run.log" || fail "D1: 새 계약을 Round 1 부터 본다는 로그가 없음"
[ "$(calls)" = 'validator|designer|validator|worker 01-core|worker 02-more|reviewer' ] && jq -e 'any(.implementation.points[0].changes[]; .path == "src/gen/old.txt")' "$AW/feature-contract.json" >/dev/null || fail "D1: 새 범위로 검증자부터 이어지지 않음: $(calls)"
rc="$(run2 --contract-draft --from-candidate "$d1_cand")"
[ "$rc" = 1 ] && [ ! -e "$AW/contract-draft.toon" ] || fail "D1: 정본이 바뀐 뒤의 옛 candidate 를 초안으로 받음(rc $rc)"
pass "D1: 디자이너의 범위 변경 → 바뀐 경로와 --from-candidate 안내, 그 초안은 새 계약으로 Round 1 부터(지적에 디자이너 차례가 있음) 완료, 옛 candidate 는 거부"
smoke_case_done preflight-late; fi

echo "[SMOKE OK] contract authoring"
