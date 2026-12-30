#!/usr/bin/env bash
# =============================================================
# 스모크: DESIGN_REVISION_MODEL 이 child DESIGNER(계약 candidate 수정) 호출에만 쓰이고, 디자이너 결과는 러너의 candidate 수용으로만 정본에 들어간다
# — 실제 LLM 호출 없음 (mock claude / fake codex), 임시 저장소
# 파일 경로: tests/smoke-design-revision-model.sh
# 사용법: bash tests/smoke-design-revision-model.sh
#
# 사례:
#   A. role_model DESIGNER 는 DESIGN_REVISION_MODEL 을, role_effort/role_cli DESIGNER 는 DESIGNER_EFFORT/DESIGNER_CLI 를 그대로 읽는다
#   B. 검증자 PASS → design revision 모델(디자이너) 호출 0회
#   C. 검증자 BLOCK → 디자이너가 --model "$DESIGN_REVISION_MODEL" --effort "$DESIGNER_EFFORT" 로 1회 호출되고,
#      정상 candidate + ACCEPT 1줄이면 정본이 바뀌고 DISPOSITION 이 원장에 append 된다
#   D. design 디자이너가 candidate 의 request 절을 고치면 DESIGNER_CANDIDATE_REJECTED(exit 2) — 정본·원장 불변, 체크포인트 DESIGNER_PENDING,
#      재실행한 디자이너 프롬프트에 거부 진단이 실린다
#   E. impl 디자이너가 파생 feature scope 를 바꾸면 같은 사유
#   F. 디자이너가 정본을 직접 고치면 CONTRACT_TAMPERED(exit 2, 자동 원복 없음)
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-drm-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID
source "$PROJECT_SRC/tests/contract-fixture.sh"

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
# 역할 CLI 고정: 디자이너=claude(mock), 검증자=codex(fake). 모델 ID 는 라우팅과 무관한 값으로 두어 DESIGNER_CLI 명시가 실제로 쓰이는지 확인한다.
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
  s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"smoke-revision-model\"|; s|^DESIGNER_EFFORT=.*|DESIGNER_EFFORT=\"smoke-effort\"|; s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; \
  s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"gpt-smoke\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^REVIEWER_CLI=.*|REVIEWER_CLI=\"claude\"|; s|^FIXER_CLI=.*|FIXER_CLI=\"claude\"|" "$CFG" && rm -f "$CFG.bak"
grep -q '^DESIGNER_MODEL=' "$CFG" && fail "config.sh 에 DESIGNER_MODEL 이 남아 있음(호환 alias 금지)"

# --- A. lookup ---
lookup="$(bash -c 'source "$1"; printf "%s|%s|%s" "$(role_model DESIGNER)" "$(role_effort DESIGNER)" "$(role_cli DESIGNER)"' _ "$LOADER")" || fail "config.sh source 실패"
[ "$lookup" = "smoke-revision-model|smoke-effort|claude" ] || fail "DESIGNER lookup 불일치: $lookup"
others="$(bash -c 'source "$1"; printf "%s|%s" "$(role_model VALIDATOR)" "$(role_cli VALIDATOR)"' _ "$LOADER")"
[ "$others" = "gpt-smoke|codex" ] || fail "다른 역할 lookup 이 깨짐: $others"
pass "A. role_model DESIGNER → DESIGN_REVISION_MODEL, DESIGNER_EFFORT/DESIGNER_CLI 유지"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base" > src/u01.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_VERDICT_FILE="$TMP/verdict" MOCK_PROMPTS="$TMP/designer-prompts.log" CONTRACT_FEATURE_ID=smoke-drm
: > "$MOCK_LOG"

# --- fake codex(검증자): MOCK_VERDICT_FILE 의 판정(PASS|BLOCK)을 -o 에 쓴다. BLOCK 은 1회만 내고 이후 PASS 로 수렴한다 ---
cat > "$TMP/bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; while [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; *) shift;; esac; done
echo "validator" >> "$MOCK_LOG"
v="$(cat "$MOCK_VERDICT_FILE" 2>/dev/null || echo PASS)"
if [ "$v" = BLOCK ]; then
  echo PASS > "$MOCK_VERDICT_FILE"
  printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[{"id":"B-01","action":"REVISE_DOC","category":"REQUIREMENT_MISSING","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:REQ-001"],"conflict_refs":["contract:DES-001"],"code_refs":[],"reachable_scenario":"","impact":"x","why_blocks_now":"y","minimum_contract_needed":"z","user_question":"","options":[],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}]}\n' "$MOCK_VALIDATOR_CONTRACT" > "$out"
else
  printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_VALIDATOR_CONTRACT" > "$out"
fi
exit 0
EOS
# --- mock claude(디자이너): --model/--effort 값·프롬프트를 기록하고 MOCK_DESIGNER_MODE 대로 candidate(또는 정본)를 고친다 ---
cat > "$TMP/bin/claude" <<'EOS'
#!/usr/bin/env bash
model=""; effort=""; while [ "$#" -gt 0 ]; do case "$1" in --model) model="$2"; shift 2;; --effort) effort="$2"; shift 2;; -*) shift;; *) printf '%s\n' "$1" >> "$MOCK_PROMPTS"; shift;; esac; done
echo "designer model=$model effort=$effort" >> "$MOCK_LOG"
cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
disp="$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
case "${MOCK_DESIGNER_MODE:-normal}" in
  normal)  sed -i.bak 's/\(statement: Unit 01-core.*\)$/\1 Revised./' "$cand";;
  request) sed -i.bak 's/\(statement: The widget answers within one second\.\)$/\1 Changed by designer./' "$cand";;
  scope)   sed -i.bak 's#src/widget.sh#src/other.sh#' "$cand";;
  shape-once|shape-always)
    if [ "$MOCK_DESIGNER_MODE" = shape-always ] || [ "$(grep -c '^designer ' "$MOCK_LOG")" = 1 ]; then
      sed -i.bak '/^request:$/d' "$cand"
    else sed -i.bak 's/\(statement: Unit 01-core.*\)$/\1 Revised./' "$cand"; fi;;
  evidence-once)
    if [ "$(grep -c '^designer ' "$MOCK_LOG")" = 1 ]; then
      awk '!done && /evidence: \[\]/ {sub(/evidence: \[\]/,"evidence[1]:"); print; print "        - kind: FACT\n          path: ignored-spec.md\n          start_line: 1\n          end_line: 1\n          fact: User spec."; done=1; next} {print}' "$cand" > "$cand.bad" && mv "$cand.bad" "$cand"
    else sed -i.bak 's/\(statement: Unit 01-core.*\)$/\1 Revised./' "$cand"; fi;;
  tamper)  sed -i.bak 's/Unit 01-core makes/Unit 01-core directly makes/' .agent-work/feature-contract.json; rm -f .agent-work/feature-contract.json.bak;;
esac
rm -f "$cand.bak"
printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"fixed"}\n' > "$disp"
printf '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"smoke","usage":{}}\n'
exit 0
EOS
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

reset_case() { # design | impl
  mkdir -p "$TMP/old-$RANDOM" && mv .agent-work "$_" 2>/dev/null
  mkdir -p .agent-work/reviews
  if [ "$1" = impl ]; then contract_fixture_impl "$TMP/repo" smoke-drm "01-core:src/widget.sh:tests/widget-test.sh" && contract_fixture_accept "$TMP/repo" smoke-drm 1
  else contract_fixture_design "$TMP/repo" smoke-drm && contract_fixture_accept "$TMP/repo" smoke-drm; fi || fail "fixture 정본 준비 실패($1)"
  : > "$MOCK_LOG"; : > "$MOCK_PROMPTS"
}
snap() { cp .agent-work/feature-contract.json "$TMP/canon.before"; cp .agent-work/contract-state.json "$TMP/state.before"; }
same() { cmp -s .agent-work/feature-contract.json "$TMP/canon.before" && cmp -s .agent-work/contract-state.json "$TMP/state.before" && [ ! -s .agent-work/decisions.jsonl ]; }

# --- B. PASS → 디자이너 호출 0회 ---
reset_case design
echo PASS > "$MOCK_VERDICT_FILE"
bash "$LOOP" design > "$TMP/pass.log" 2>&1 || { cat "$TMP/pass.log"; fail "B. PASS 합의 루프 실패"; }
grep -q '^designer' "$MOCK_LOG" && fail "B. 검증자 PASS 인데 디자이너가 호출됨: $(cat "$MOCK_LOG")"
pass "B. 검증자 PASS → design revision 모델 호출 0회"

# --- C. BLOCK → 디자이너 1회, --model 이 DESIGN_REVISION_MODEL, candidate 수용 ---
reset_case design; echo BLOCK > "$MOCK_VERDICT_FILE"
bash "$LOOP" design > "$TMP/block.log" 2>&1 || { cat "$TMP/block.log"; fail "C. BLOCK→수정→PASS 합의 루프 실패"; }
[ "$(grep -c '^designer' "$MOCK_LOG")" = 1 ] || fail "C. 디자이너 호출 횟수 불일치: $(cat "$MOCK_LOG")"
grep -qx 'designer model=smoke-revision-model effort=smoke-effort' "$MOCK_LOG" || fail "C. 디자이너 --model/--effort 불일치: $(cat "$MOCK_LOG")"
grep -q 'Revised\.' .agent-work/feature-contract.json || fail "C. 정상 candidate 가 정본에 수용되지 않음"
jq -se 'length == 1 and .[0].type == "DISPOSITION" and .[0].role == "DESIGNER" and .[0].issue_id == "B-01" and .[0].disposition == "ACCEPT" and .[0].round == 1' .agent-work/decisions.jsonl >/dev/null \
  || fail "C. DISPOSITION 이 원장에 append 되지 않음: $(cat .agent-work/decisions.jsonl 2>/dev/null)"
pass "C. 검증자 BLOCK → 디자이너가 DESIGN_REVISION_MODEL/DESIGNER_EFFORT 로 호출되고, candidate·ACCEPT 가 정본·원장에 수용됨"

# --- D. design 디자이너가 request 절을 고침 → DESIGNER_CANDIDATE_REJECTED ---
reset_case design; echo BLOCK > "$MOCK_VERDICT_FILE"; snap
rc=0; MOCK_DESIGNER_MODE=request bash "$LOOP" design > "$TMP/d.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .status .agent-work/state.json)" = DESIGNER_CANDIDATE_REJECTED ] || { tail -20 "$TMP/d.log"; fail "D. request 수정이 DESIGNER_CANDIDATE_REJECTED(exit 2)가 아님 ($rc)"; }
same || fail "D. 거부 뒤 정본·state·원장이 바뀜"
[ "$(jq -r .next_step .agent-work/consensus-design.json)" = DESIGNER_PENDING ] || fail "D. 체크포인트가 DESIGNER_PENDING 이 아님"
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_ROLE")' .agent-work/reviews/designer-candidate-design-round-01.rejection.json >/dev/null || fail "D. 진단 파일에 OWNERSHIP_ROLE 이 없음"
[ "$(grep -c '^designer' "$MOCK_LOG")" = 1 ] || fail "D. 같은 실행 안에서 디자이너가 다시 불림"
rc=0; bash "$LOOP" design > "$TMP/d2.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ "$(grep -c '^designer' "$MOCK_LOG")" = 2 ] || { tail -20 "$TMP/d2.log"; fail "D. 재실행이 디자이너부터 이어 수렴하지 않음 ($rc)"; }
grep -q 'OWNERSHIP_ROLE' "$MOCK_PROMPTS" || fail "D. 다음 디자이너 프롬프트에 거부 진단이 실리지 않음"
pass "D. design 디자이너의 request 수정 → DESIGNER_CANDIDATE_REJECTED, 정본 불변·DESIGNER_PENDING, 재실행 디자이너가 진단을 받음"

# --- E. impl 디자이너가 파생 scope 를 바꿈 → 같은 사유 ---
reset_case impl; echo BLOCK > "$MOCK_VERDICT_FILE"; snap
rc=0; MOCK_DESIGNER_MODE=scope bash "$LOOP" impl > "$TMP/e.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .status .agent-work/state.json)" = DESIGNER_CANDIDATE_REJECTED ] || { tail -20 "$TMP/e.log"; fail "E. 파생 scope 변경이 DESIGNER_CANDIDATE_REJECTED 가 아님 ($rc)"; }
same || fail "E. 거부 뒤 정본·state·원장이 바뀜"
jq -e 'any(.diagnostics[]; .rule == "OWNERSHIP_SCOPE_CHANGED")' .agent-work/reviews/designer-candidate-impl-round-01.rejection.json >/dev/null || fail "E. 진단 파일에 OWNERSHIP_SCOPE_CHANGED 가 없음"
grep -q '^\[STOP\] DESIGNER_CANDIDATE_REJECTED: .*그대로 재실행해도 풀리지 않는다.*src/other.sh.*--contract-draft --from-candidate .*designer-candidate-impl-round-01.toon' "$TMP/e.log" || { tail -5 "$TMP/e.log"; fail "E. 범위 변경 거부가 재실행으로 풀리지 않는다는 안내·바뀐 경로·쓸 명령이 없음"; }
grep -q '기존 진단을 보존했다' "$TMP/d.log" && ! grep -q -- '--from-candidate' "$TMP/d.log" || fail "E. 디자이너가 고칠 수 있는 거부(D)의 안내가 바뀜"
pass "E. impl 디자이너의 파생 feature scope 변경 → DESIGNER_CANDIDATE_REJECTED, 재실행 대신 candidate 를 초안으로 쓰는 명령 안내"

# --- E2: candidates recover once using the same review, not a new policy event ---
echo ignored-spec.md >> .gitignore
git add .gitignore && git -c user.email=smoke@test -c user.name=smoke commit -qm ignore-spec
printf 'untracked specification\n' > ignored-spec.md
for mode in shape-once evidence-once; do
  reset_case design; echo BLOCK > "$MOCK_VERDICT_FILE"; snap
  rc=0; MOCK_DESIGNER_MODE="$mode" bash "$LOOP" design > "$TMP/recover.log" 2>&1 || rc=$?
  [ "$rc" = 0 ] && [ "$(grep -c '^designer' "$MOCK_LOG")" = 2 ] &&
    [ "$(grep -c '^validator' "$MOCK_LOG")" = 2 ] &&
    [ "$(jq -r .status .agent-work/state.json)" = PASS ] ||
    { tail -25 "$TMP/recover.log"; fail "$mode did not recover once and independently revalidate ($rc)"; }
  [ "$(find .agent-work/reviews -name rejection.json | wc -l | tr -d ' ')" = 1 ] ||
    fail "$mode original rejection not archived"
  grep -q 'Revised' .agent-work/feature-contract.json || fail "$mode: fixed candidate not accepted"
  [ ! -f .agent-work/user-escalation-resume-design.json ] || fail "$mode was turned into user question"
done
reset_case design; echo BLOCK > "$MOCK_VERDICT_FILE"; snap
rc=0; MOCK_DESIGNER_MODE=shape-always bash "$LOOP" design > "$TMP/exhaust.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .status .agent-work/state.json)" = TECHNICAL_REPAIR_REQUIRED ] &&
  [ "$(grep -c '^designer' "$MOCK_LOG")" = 2 ] && same ||
  { tail -25 "$TMP/exhaust.log"; fail "shape budget exhaustion did not preserve authority"; }
: > "$MOCK_LOG"; rc=0; MOCK_DESIGNER_MODE=shape-always bash "$LOOP" design > "$TMP/exhaust2.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ ! -s "$MOCK_LOG" ] && same || fail "same exhausted candidate invoked a model again"
pass "E2: faulty shape and ignored evidence each recover once; repeated same rejection stops with canonical/journal intact"

# --- F. 디자이너가 정본을 직접 고침 → CONTRACT_TAMPERED ---
reset_case design; echo BLOCK > "$MOCK_VERDICT_FILE"
rc=0; MOCK_DESIGNER_MODE=tamper bash "$LOOP" design > "$TMP/f.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ "$(jq -r .status .agent-work/state.json)" = CONTRACT_TAMPERED ] || { tail -20 "$TMP/f.log"; fail "F. 정본 직접 수정이 CONTRACT_TAMPERED(exit 2)가 아님 ($rc)"; }
grep -q 'directly makes' .agent-work/feature-contract.json || fail "F. 변경이 자동 원복됨"
pass "F. 디자이너의 정본 직접 수정 → CONTRACT_TAMPERED(자동 원복 없음)"
echo "[SMOKE OK] design revision model"
