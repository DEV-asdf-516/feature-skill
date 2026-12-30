#!/usr/bin/env bash
# =============================================================
# 스모크: 합의 루프의 판정 격리 — 실제 LLM 호출 없음 (mock claude, codex 는 호출되면 실패하는 스텁), 임시 저장소
# 파일 경로: tests/smoke-consensus-isolation.sh
# 사용법: bash tests/smoke-consensus-isolation.sh   (어디서든 실행 가능)
#
# 불변식: 사실·계약(계약 정본, 사용자 결정, 직전 blocker 의 주장·증거 위치, 실제 계약 diff)은 공유하고 판단 과정은 격리한다.
# 계약은 tests/contract-fixture.sh 로 초안을 쓰고 러너의 수용 함수로 정본을 만든다(루프 단독 실행).
# 사례:
#   A. BLOCK → 디자이너 → BLOCK → 디자이너 → PASS (MAX_SPEC_ROUNDS=2)
#      - 검증자는 호출마다 fresh 세션(--session-id, 서로 다른 id, --resume 없음)
#      - 디자이너는 stage 세션을 이어간다(1회차 --session-id, 2회차 같은 id 로 --resume)
#      - 디자이너는 candidate TOON·disposition 파일만 고치고 러너가 수용한다 — 정본이 바뀌고 원장에 DISPOSITION 이 append 된다
#      - 종결 검증자 입력에 disposition 사유·직전 검증자 서술(why_blocks_now)이 없다(프롬프트·prev-blockers·contract-diff)
#      - 종결 검증자는 직전 blocker 의 구조화된 주장·증거와 계약 diff(contract-diff-<t>-round-NN.json)를 받는다
#      - scope=design 사용자 결정은 매 라운드 검증자 프롬프트의 [USER DECISIONS] 에 실린다(scope=impl·DISPOSITION 은 없다)
#      - 디자이너는 blocker 의 구조화된 주장·증거를 받고 검증자 자유 서술(why_blocks_now)은 받지 않는다
#   B. 같은 내용의 blocker 2라운드 연속 → DEADLOCK (exit 2)
#   C. ASK_USER → exit 2, 디자이너 0회. 원장의 USER_DECISION(link ESCALATION) 답 뒤 재실행은 검증자를 다시 부르지 않는다(USER_RESOLVED)
#      — 전체 사례는 tests/smoke-user-escalation-resume.sh
#   D. MAX_SPEC_ROUNDS=1 에서 수렴 실패 → MAX_ROUNDS_EXCEEDED (exit 2)
#   E. Round 2 의 revision_ref 가 라운드 diff 밖 ID 를 가리키면 exit 1
#   G. 디자이너 candidate 수용 직전의 프로젝트 계약 preflight: 실행 오류면 CONTRACT_PREFLIGHT_ERROR(정본·원장 불변), 고친 뒤 재실행은 저장한 candidate 를 디자이너 0회로 수용
#      candidate 가 바뀌었거나 새 리뷰가 나온 뒤에는 저장한 candidate 를 쓰지 않고 디자이너부터, 위반이면 DESIGNER_CANDIDATE_REJECTED
#   F. 존재하지 않는 source: 줄 범위를 근거로 들면 exit 1
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-isolation-XXXXXX")"
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
# 특수 규칙이 공통 DIRECT_MISMATCH 검사를 빠뜨리면 정상 지적이 응답 오류가 된다.
for target in design impl; do
  validator_prompt="$SKILL_SRC/prompts/validator-review-$target.md"
  grep -qE '^\*\*Runtime-behavior claims .*DIRECT_MISMATCH .*conflict_refs[ ]*=' "$validator_prompt" \
    || fail "$target: 런타임 주장 DIRECT_MISMATCH 규칙에 conflict_refs 지시 없음"
done
grep -qE 'Guarantees outside the code.s control.*DIRECT_MISMATCH .*conflict_refs[ ]*=' "$SKILL_SRC/prompts/validator-review-impl.md" \
  || fail "impl: 통제 불가능한 보장 DIRECT_MISMATCH 규칙에 conflict_refs 지시 없음"
pass "설계·구현 검증 프롬프트의 특수 DIRECT_MISMATCH 규칙이 conflict_refs 를 요구"

unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID
source "$PROJECT_SRC/tests/contract-fixture.sh"
FC() { "$SKILL_SRC/bin/feature-contract" "$@"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
# 역할 CLI 를 claude 로 고정한다(세션 플래그는 claude 경로에만 있다). codex 는 쓰이지 않으므로 호출되면 실패하는 스텁.
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"claude\"|; s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
set_max_rounds() { sed -i.bak "s/^MAX_SPEC_ROUNDS=.*/MAX_SPEC_ROUNDS=$1/" "$CFG" && rm -f "$CFG.bak"; }
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base" > src/u01.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/state" FEATURE_LIVE_TEE=1 CONTRACT_FEATURE_ID=smoke-iso

cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "codex-called" >> "$MOCK_LOG"; exit 1
EOF
# --- mock claude: --json-schema 가 있으면 검증자(읽기 전용), --permission-mode 가 있으면 디자이너.
#     검증자 n 번째 호출은 $MOCK_STATE/verdict-n.json 을 structured_output 으로 낸다. 디자이너는 최신 candidate 의 DES-001 문장을 고치고 disposition 1줄을 쓴다. ---
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
kind=""; session=""; prompt=""
while [ "$#" -gt 0 ]; do case "$1" in
  --session-id|--resume) session="$1 $2"; shift 2;;
  --json-schema) kind=validator; shift 2;;
  --permission-mode) kind=designer; shift 2;;
  --model|--effort|--output-format|--tools|--allowedTools|--disallowedTools|--append-system-prompt) shift 2;;
  -p) shift;;
  *) prompt="$1"; shift;;
esac; done
count_file="$MOCK_STATE/$kind.n"; n=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 )); printf '%s' "$n" > "$count_file"
echo "$kind $n $session" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/$kind-$n.prompt"
usage='"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
if [ "$kind" = validator ]; then
  jq -c --slurpfile r "$MOCK_STATE/verdict-$n.json" '{structured_output: $r[0]} + .' <<< "{$usage}"
else
  cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
  disp="$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
  if [ "${MOCK_NO_CHANGE_ROUND:-}" != "$n" ]; then sed -i.bak "s/\(statement: Unit 01-core.*\)\$/\1 revised by designer call $n/" "$cand" && rm -f "$cand.bak"; fi
  if [ "${MOCK_EMPTY_DISPOSITION_ROUND:-}" = "$n" ]; then : > "$disp"
  else printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"DESIGNER-PRIVATE-REASON-%s"}\n' "$n" > "$disp"; fi
  printf '{%s}\n' "$usage"
fi
EOF
chmod +x "$TMP/bin/codex" "$TMP/bin/claude"

issue() { # origin previous_issue_id minimum_contract [action] [revision_ref] [basis_ref]
  local action="${4:-REVISE_DOC}"
  jq -nc --arg o "$1" --arg p "$2" --arg m "$3" --arg a "$action" --arg rv "${5:-}" --arg b "${6:-contract:REQ-001}" '
    {id:"B-01", action:$a, category:(if $a=="ASK_USER" then "POLICY_UNDECIDED" else "REQUIREMENT_MISSING" end), change_relation:"INTRODUCED_BY_FEATURE",
     evidence_type:(if $a=="ASK_USER" then "UNDECIDED_CHOICE" else "DIRECT_MISMATCH" end), basis_refs:[$b],
     conflict_refs:(if $a=="ASK_USER" then [] else ["contract:DES-001/statement"] end), code_refs:[], reachable_scenario:"",
     impact:"IMPACT-CLAIM", why_blocks_now:"VALIDATOR-PRIVATE-WHY",
     minimum_contract_needed:(if $a=="ASK_USER" then "" else $m end), user_question:(if $a=="ASK_USER" then "어느 정책?" else "" end),
     options:(if $a=="ASK_USER" then ["a","b"] else [] end), origin:$o, previous_issue_id:$p, revision_ref:$rv}'
}
verdict() { # n PASS | n BLOCK <issue-json>
  if [ "$2" = PASS ]; then printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$CONTRACT" > "$MOCK_STATE/verdict-$1.json"
  else printf '{"schema_version":%s,"verdict":"BLOCK","blocking_issues":[%s]}\n' "$CONTRACT" "$3" > "$MOCK_STATE/verdict-$1.json"; fi
}
reset_case() { # max_rounds
  mkdir -p "$TMP/old-$1-$RANDOM" && mv .agent-work "$_" 2>/dev/null
  mkdir -p .agent-work/reviews
  contract_fixture_design "$TMP/repo" smoke-iso || fail "fixture 초안 작성 실패"
  CONTRACT_FIXTURE_QUESTION='보존 기간 USER-DECISION-MARK' contract_fixture_decision "$TMP/repo" UD-001 design
  CONTRACT_FIXTURE_QUESTION='재시도 IMPL-DECISION-MARK' contract_fixture_decision "$TMP/repo" UD-002 impl
  contract_fixture_accept "$TMP/repo" smoke-iso || fail "fixture 정본 수용 실패"
  mkdir -p "$TMP/state-old-$RANDOM" && mv "$MOCK_STATE"/* "$_" 2>/dev/null
  : > "$MOCK_LOG"; set_max_rounds "$1"
}
run_loop() { bash "$LOOP" design > "$TMP/loop.log" 2>&1; echo $?; }
status() { jq -r '.status' .agent-work/state.json; }
session_ids() { grep "^$1 " "$MOCK_LOG" | awk '{print $4}'; }
session_flags() { grep "^$1 " "$MOCK_LOG" | awk '{print $3}' | paste -sd' ' -; }

# ===== 사례 A =====
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"
verdict 2 BLOCK "$(issue UNRESOLVED_PREVIOUS B-01 "불변식 v2")"
verdict 3 PASS
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(status)" = PASS ] || { tail -30 "$TMP/loop.log"; fail "A: BLOCK→수정→BLOCK→수정→PASS 흐름 실패 (exit $rc / $(status))"; }
grep -q 'codex-called' "$MOCK_LOG" && fail "A: 역할 CLI 를 claude 로 고정했는데 codex 가 호출됨"
[ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 3 ] && [ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 2 ] || fail "A: 호출 횟수 불일치: $(paste -sd'|' "$MOCK_LOG")"
grep -q 'revised by designer call 1 revised by designer call 2' .agent-work/feature-contract.json || fail "A: 디자이너 candidate 가 정본에 수용되지 않음"
[ "$(jq -sr '[.[] | select(.type=="DISPOSITION")] | map("\(.round):\(.issue_id):\(.disposition)") | join(",")' .agent-work/decisions.jsonl)" = "1:B-01:ACCEPT,2:B-01:ACCEPT" ] \
  || fail "A: 러너가 disposition 을 원장에 append 하지 않음: $(cat .agent-work/decisions.jsonl)"
[ "$(jq -r .journal.lines .agent-work/contract-state.json)" = 4 ] || fail "A: disposition append 뒤 ledger 가 갱신되지 않음"
pass "A: BLOCK → 디자이너 candidate 수용(정본 교체·DISPOSITION append·ledger) → 재검증 → PASS 흐름 정상"

[ "$(session_flags validator)" = "--session-id --session-id --session-id" ] || fail "A: 검증자가 fresh 세션이 아님: $(session_flags validator)"
[ "$(session_ids validator | sort -u | grep -c .)" -eq 3 ] || fail "A: 검증자 라운드별 세션 id 가 서로 다르지 않음: $(session_ids validator | paste -sd, -)"
pass "A: 검증자 Round 1/2/3 이 서로 다른 fresh 세션"
[ "$(session_flags designer)" = "--session-id --resume" ] || fail "A: 디자이너 세션 재사용 정책이 깨짐: $(session_flags designer)"
[ "$(session_ids designer | sort -u | grep -c .)" -eq 1 ] || fail "A: 디자이너 2회차가 같은 세션을 잇지 않음"
session_ids validator | grep -qx "$(session_ids designer | head -1)" && fail "A: 검증자와 디자이너가 같은 세션을 씀"
pass "A: 디자이너는 stage 세션 유지(--session-id → --resume), 검증자와 분리"

r2="$MOCK_STATE/validator-2.prompt"; prev=".agent-work/reviews/prev-blockers-design-round-02.json"; diff=".agent-work/reviews/contract-diff-design-round-02.json"
grep -q 'DESIGNER-PRIVATE-REASON\|VALIDATOR-PRIVATE-WHY' "$r2" && fail "A: 종결 검증자 프롬프트에 disposition 사유 또는 직전 검증자 서술이 들어감"
grep -q 'validator-design-round-01.json' "$r2" && fail "A: 종결 검증자에게 직전 리뷰 원문(JSON) 경로가 전달됨"
jq -e 'any(.[]; .id=="DES-001" and .path=="/statement" and .op=="MODIFY")' "$diff" >/dev/null || fail "A: 계약 diff 에 실제 DES-001 문장 변경이 없음: $(cat "$diff" 2>/dev/null)"
jq -e 'length==1 and .[0].id=="B-01" and .[0].minimum_contract_needed=="불변식 v1" and .[0].basis_refs==["contract:REQ-001"] and .[0].conflict_refs==["contract:DES-001/statement"]
       and .[0].impact=="IMPACT-CLAIM" and (.[0] | has("reachable_scenario") and (has("why_blocks_now") | not))' "$prev" >/dev/null || fail "A: prev-blockers 가 구조화된 주장·증거(why_blocks_now 제외)가 아님: $(cat "$prev")"
grep -qF "$prev" "$r2" && grep -qF "$diff" "$r2" || fail "A: 종결 검증자 프롬프트에 직전 blocker 요약·계약 diff 경로가 없음"
grep -q 'UNRESOLVED_PREVIOUS' "$r2" && grep -q 'NEWLY_EXPOSED_BY_REVISION' "$r2" || fail "A: 종결 검토의 origin 제한 계약이 프롬프트에서 사라짐"
pass "A: 종결 검증자는 직전 blocker identity·증거 위치와 계약 diff 를 받고, disposition 사유·직전 검증자 서술은 받지 않음"
for n in 1 2 3; do
  p="$MOCK_STATE/validator-$n.prompt"
  grep -q 'USER-DECISION-MARK' "$p" || fail "A: 검증자 $n 회차 프롬프트의 [USER DECISIONS] 에 scope=design 결정이 없음"
  grep -q 'IMPL-DECISION-MARK' "$p" && fail "A: design 검증자 프롬프트에 scope=impl 결정이 들어감"
  grep -q '"DISPOSITION"\|DESIGNER-PRIVATE-REASON' "$p" && fail "A: 검증자 $n 회차 프롬프트에 disposition 이 들어감"
  [ "$(grep -c 'feature_id: smoke-iso' "$p")" -eq 1 ] || fail "A: 검증자 $n 회차 프롬프트에 계약 TOON 이 정확히 한 번 실리지 않음"
done
for n in 2 3; do
  for f in $(grep -oE '\.agent-work/[A-Za-z0-9._/-]+' "$MOCK_STATE/validator-$n.prompt" | sed 's/[.]$//' | sort -u); do
    [ -f "$f" ] || continue
    grep -q 'DESIGNER-PRIVATE-REASON\|VALIDATOR-PRIVATE-WHY' "$f" && fail "A: 검증자 $n 회차 프롬프트가 지정한 입력 파일($f)에서 disposition 사유 또는 직전 검증자 서술을 읽을 수 있음"
  done
done
pass "A: 검증자 입력(프롬프트 + 지정된 모든 파일)에 계약 TOON 한 번·scope=design 결정만 있고 disposition·직전 서술은 없음"
din=".agent-work/reviews/designer-input-design-round-01.json"
grep -qF "$din" "$MOCK_STATE/designer-1.prompt" || fail "A: 디자이너 프롬프트가 구조화 입력 파일을 가리키지 않음"
grep -qF ".agent-work/reviews/designer-candidate-design-round-01.toon" "$MOCK_STATE/designer-1.prompt" \
  && grep -qF ".agent-work/reviews/designer-dispositions-design-round-01.jsonl" "$MOCK_STATE/designer-1.prompt" || fail "A: 디자이너 프롬프트에 candidate·disposition 파일이 없음"
grep -q 'validator-design-round-01.json' "$MOCK_STATE/designer-1.prompt" && fail "A: 디자이너에게 리뷰 원문 경로가 전달됨"
jq -e '.blocking_issues | length==1 and (.[0] | .id=="B-01" and .category=="REQUIREMENT_MISSING" and .evidence_type=="DIRECT_MISMATCH" and .basis_refs==["contract:REQ-001"]
       and .conflict_refs==["contract:DES-001/statement"] and .code_refs==[] and .impact=="IMPACT-CLAIM" and .minimum_contract_needed=="불변식 v1" and has("reachable_scenario") and (has("why_blocks_now")|not))' "$din" >/dev/null \
  || fail "A: 디자이너 입력이 구조화된 주장·증거가 아님: $(cat "$din")"
pass "A: 디자이너는 blocker 의 구조화된 주장·증거와 candidate·disposition 파일을 받고 검증자 자유 서술은 받지 않음"

# ===== 사례 B: DEADLOCK =====
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "같은 불변식")"
verdict 2 BLOCK "$(issue UNRESOLVED_PREVIOUS B-01 "같은 불변식")"
rc="$(run_loop)"
[ "$rc" -eq 2 ] && [ "$(status)" = TECHNICAL_REPAIR_REQUIRED ] && [ "$(jq -r .technical_reason .agent-work/state.json)" = DEADLOCK ] || { tail -30 "$TMP/loop.log"; fail "B: exit 2/DEADLOCK 기대, 실제 $rc/$(status)"; }
[ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 1 ] || fail "B: DEADLOCK 인데 디자이너가 다시 호출됨"
pass "B: 같은 내용 blocker 2라운드 연속 → DEADLOCK"

# ===== 사례 C: ASK_USER + 사용자 결정 수리(검증자 재호출 없음) =====
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "" ASK_USER)"
rc="$(run_loop)"
[ "$rc" -eq 2 ] && [ "$(status)" = ASK_USER ] || { tail -30 "$TMP/loop.log"; fail "C: exit 2/ASK_USER 기대, 실제 $rc/$(status)"; }
grep -q '^designer ' "$MOCK_LOG" && fail "C: ASK_USER 인데 디자이너가 호출됨"
jq -e '.next_step=="WAITING_USER" and .reason=="ASK_USER" and .issues[0].id=="B-01"' .agent-work/user-escalation-resume-design.json >/dev/null || fail "C: 사용자 에스컬레이션 체크포인트(WAITING_USER)가 없음"
verdict 2 PASS   # 호출되면 안 된다 — 호출되면 아래 횟수 검사가 잡는다
# link 없는 답은 어느 blocker 의 답인지 확인할 수 없다 → 수리되지 않고 모델 호출 0회로 다시 멈춘다
CONTRACT_FIXTURE_QUESTION='어느 정책?' CONTRACT_FIXTURE_ANSWER='a' contract_fixture_decision "$TMP/repo" UD-003 design
rc="$(run_loop)"
[ "$rc" -eq 2 ] && [ "$(status)" = ASK_USER ] && [ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 1 ] || { tail -30 "$TMP/loop.log"; fail "C: link 없는 답으로 수리됐거나 검증자가 다시 호출됨 ($rc/$(status)): $(paste -sd'|' "$MOCK_LOG")"; }
CONTRACT_FIXTURE_QUESTION='어느 정책?' CONTRACT_FIXTURE_ANSWER='a' contract_fixture_decision "$TMP/repo" UD-004 design ESCALATION B-01
# ASK_USER 의 선택은 design 절에도 반영돼야 한다 — 그대로면 수리되지 않는다(모델 0회)
rc="$(run_loop)"
[ "$rc" -eq 2 ] && [ "$(status)" = ASK_USER ] && [ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 1 ] || fail "C: 계약 반영 없이 수리됐거나 검증자가 호출됨 ($rc/$(status))"
jq '.design.contracts[0].statement += " Policy a (user decision B-01)."' .agent-work/feature-contract.json > "$TMP/c.json" && FC canon "$TMP/c.json" > .agent-work/feature-contract.json
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(status)" = USER_RESOLVED ] || { tail -30 "$TMP/loop.log"; fail "C: 사용자 답 뒤 재실행이 USER_RESOLVED exit 0 이 아님 ($rc/$(status))"; }
[ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 1 ] || fail "C: 사용자 결정 뒤 검증자가 다시 호출됨: $(grep '^validator ' "$MOCK_LOG" | paste -sd'|' -)"
grep -q '^designer ' "$MOCK_LOG" && fail "C: 사용자 결정 뒤 디자이너가 호출됨"
jq -e '.answers == [{"id":"B-01","decision":"UD-004"}]' .agent-work/user-escalation-resume-design.json >/dev/null || fail "C: 수리 기록의 답이 원장 결정 id 가 아님"
[ "$(jq -r .next_step .agent-work/consensus-design.json)" != PASS ] || fail "C: consensus-design.json 이 PASS 로 위조됨"
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(status)" = USER_RESOLVED ] && [ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 1 ] || fail "C: 수리 뒤 동일 입력 재실행에서 검증자가 호출됨 ($rc/$(status))"
pass "C: ASK_USER → exit 2·디자이너 0회, link 없는 답은 대기, 원장 결정 수리 뒤 검증자 재호출 0회(USER_RESOLVED)"

# ===== 사례 D: MAX_ROUNDS =====
reset_case 1
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"
verdict 2 BLOCK "$(issue UNRESOLVED_PREVIOUS B-01 "불변식 v2")"
rc="$(MAX_SPEC_TECHNICAL_REPAIR_ROUNDS=0 run_loop)"
[ "$rc" -eq 2 ] && [ "$(status)" = TECHNICAL_REPAIR_REQUIRED ] && [ "$(jq -r .technical_reason .agent-work/state.json)" = MAX_ROUNDS_EXCEEDED ] || { tail -30 "$TMP/loop.log"; fail "D: exit 2/MAX_ROUNDS_EXCEEDED 기대, 실제 $rc/$(status)"; }
[ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 2 ] && [ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 1 ] || fail "D: 호출 횟수 불일치: $(paste -sd'|' "$MOCK_LOG")"
pass "D: MAX_SPEC_ROUNDS=1 수렴 실패 → MAX_ROUNDS_EXCEEDED"

# One bounded extra revision for changed technical claims and real candidate progress.
reset_case 1
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"
verdict 2 BLOCK "$(issue UNRESOLVED_PREVIOUS B-01 "불변식 v2")"
verdict 3 PASS
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(status)" = PASS ] &&
  [ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 3 ] &&
  [ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 2 ] ||
  { tail -30 "$TMP/loop.log"; fail "D+: progressive technical recovery did not converge"; }
pass "D+: independent bounded technical repair after real progress"

# ===== 사례 E: revision_ref 가 라운드 diff 밖 =====
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"
verdict 2 BLOCK "$(issue REVISION_REGRESSION "" "불변식 v2" REVISE_DOC contract:REQ-001)"
rc="$(run_loop)"
[ "$rc" -eq 1 ] && grep -q 'REFS_REVISION_NOT_IN_DIFF' "$TMP/loop.log" || { tail -20 "$TMP/loop.log"; fail "E: diff 밖 revision_ref 가 exit 1 이 아님 ($rc)"; }
grep -q '검증자 응답 오류로 중단.*같은 명령으로 한 번 재실행하면 새 검증자가 형식 요건을 다시 받고' "$TMP/loop.log" && grep -q 'REFS_REVISION_NOT_IN_DIFF' .agent-work/consensus-failure.txt || fail "E: 다음 행동 안내나 러너에 줄 사유 파일이 없음"
verdict 3 PASS
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(grep -c '^validator ' "$MOCK_LOG")" -eq 3 ] && [ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 1 ] || { tail -20 "$TMP/loop.log"; fail "E: 재실행이 같은 라운드의 검증자부터 이어지지 않음 ($rc)"; }
r3="$MOCK_STATE/validator-3.prompt"
grep -q '^\[RESPONSE FORMAT\] .*Its content is withheld' "$r3" && ! grep -q '^\[RESPONSE FORMAT\]' "$MOCK_STATE/validator-2.prompt" || fail "E: 다시 부른 검증자가 형식 요건을 받지 못했거나 처음부터 받음"
# 두 프롬프트의 차이는 고정된 형식 요건 한 단락뿐이다 — 버린 응답의 판정·id·분류·ref 는 어디에도 없다
without_format() { grep -v '^\[RESPONSE FORMAT\]' "$1" | sed 's/-round-02-[0-9a-f-]*//g'; }   # 두 쪽 모두 grep 을 거쳐 파일 끝 줄바꿈이 같다
diff <(without_format "$MOCK_STATE/validator-2.prompt") <(without_format "$r3") | grep '^[<>]' | grep -v '^[<>] *$' > "$TMP/prompt.diff"
[ ! -s "$TMP/prompt.diff" ] && ! grep '^\[RESPONSE FORMAT\]' "$r3" | grep -q 'REFS_\|REVISION_REGRESSION\|B-01\|REQ-001\|DIRECT_MISMATCH' || fail "E: 다시 부른 검증자가 버린 응답의 내용을 받음: $(head -5 "$TMP/prompt.diff")"
ls .agent-work/reviews/validator-design-round-02.rejected.used.*.json >/dev/null 2>&1 || fail "E: 유효한 응답 뒤에 거부 기록이 남음"
# 같은 입력에서 두 번째 응답 오류 → 재실행 안내 대신 사용자 보고, 두 위반이 모두 남는다
reset_case 2
for n in 1 2; do verdict "$n" BLOCK "$(issue ROUND_1 "" "불변식 v1" REVISE_DOC "" "source:src/u0$n.txt:L1-L9")"; rc="$(run_loop)"; [ "$rc" -eq 1 ] || fail "E2: 응답 오류 $n 회차가 exit 1 이 아님 ($rc)"; done
grep -q '2 번째 응답 오류다 — 재실행하지 말고' "$TMP/loop.log" && [ "$(jq '.rejections | length' .agent-work/reviews/validator-design-round-01.rejected.json)" = 2 ] \
  && [ "$(jq -r '.rejections[].review' .agent-work/reviews/validator-design-round-01.rejected.json | while read -r f; do [ -s "$f" ] && echo ok; done | grep -c ok)" = 2 ] || { tail -5 "$TMP/loop.log"; fail "E2: 두 번째 응답 오류가 보고로 바뀌지 않았거나 앞 위반이 사라짐"; }
pass "E: revision_ref 가 라운드 diff 밖 ID(REQ-001) → 검증자 응답 오류 exit 1, 재실행한 검증자는 형식 요건만 받고 이어서 통과, 두 번째 오류부터는 사용자 보고"

# ===== 사례 F: 존재하지 않는 source 줄 범위 =====
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1" REVISE_DOC "" "source:src/u01.txt:L1-L9")"
rc="$(run_loop)"
[ "$rc" -eq 1 ] && grep -q 'REFS_UNRESOLVED' "$TMP/loop.log" && ! grep -q '^designer ' "$MOCK_LOG" || { tail -20 "$TMP/loop.log"; fail "F: 없는 source 줄 범위가 exit 1 이 아님 ($rc)"; }
pass "F: 존재하지 않는 source: 줄 범위 → 검증자 응답 오류 exit 1(디자이너 0회)"

# ===== 사례 H: 동일한 실제 계약 위치를 근거·충돌 양쪽에 쓰는 런타임 주장 =====
runtime_issue="$(issue ROUND_1 "" "Record the observed target, inputs and result" | jq -c '
  .category = "IMPLEMENTATION_IMPOSSIBLE"
  | .basis_refs = ["contract:DES-001/statement"]')"
reset_case 2
verdict 1 BLOCK "$(jq -c '.conflict_refs = []' <<< "$runtime_issue")"
rc="$(run_loop)"
[ "$rc" -eq 1 ] && grep -q '근거·연계 필드' "$TMP/loop.log" && ! grep -q '^designer ' "$MOCK_LOG" \
  || { tail -20 "$TMP/loop.log"; fail "H: conflict_refs 없는 런타임 BLOCK 이 형식 오류 exit 1 이 아님 ($rc)"; }

reset_case 2
verdict 1 BLOCK "$runtime_issue"
verdict 2 PASS
rc="$(run_loop)"
[ "$rc" -eq 0 ] && [ "$(status)" = PASS ] && [ "$(grep -c '^designer ' "$MOCK_LOG")" -eq 1 ] \
  || { tail -20 "$TMP/loop.log"; fail "H: 같은 실제 계약 위치가 든 BLOCK 이 수정자에게 전달되지 않음 ($rc)"; }
jq -e '.blocking_issues[0] | .basis_refs == ["contract:DES-001/statement"] and .conflict_refs == .basis_refs' \
  .agent-work/reviews/designer-input-design-round-01.json >/dev/null || fail "H: 러너가 conflict_refs 를 보존하지 않음"
pass "H: conflict_refs 없는 런타임 BLOCK 은 거부, 같은 실제 위치를 인용한 BLOCK 은 정상 수정 흐름으로 전달"

# ===== 사례 G: 디자이너 candidate 와 프로젝트 계약 preflight =====
cat > "$TMP/bin/preflight" <<'EOF'
#!/usr/bin/env bash
echo run >> "$PF/calls"
case "$(cat "$PF/mode")" in
  exit2) echo "probe crashed"; exit 2;;
  touch) echo polluted >> src/u01.txt;;
  fail) printf '{"version":1,"items":[{"status":"FAIL","code":"API","message":"no such API","record_id":"IMP-001"}]}' > "$CONTRACT_PREFLIGHT_RESULT"; exit 1;;
esac
printf '{"version":1,"items":[]}' > "$CONTRACT_PREFLIGHT_RESULT"
EOF
chmod +x "$TMP/bin/preflight"; export PF="$TMP/pf"; mkdir -p "$PF"
set_preflight() { sed -i.bak "s|^CONTRACT_PREFLIGHT_CMD=.*|CONTRACT_PREFLIGHT_CMD=\"$1\"|" "$CFG" && mv "$CFG.bak" "$PF/config.bak"; }
mode() { echo "$1" > "$PF/mode"; }
ran() { wc -l < "$PF/calls" | tr -d ' '; }
roles() { awk '{print $1}' "$MOCK_LOG" | paste -sd' ' -; }
REC=.agent-work/reviews/designer-candidate-design-round-01.preflight.json
preflight_case() { # 첫 모드 — stage IMPL 정본 위에서 BLOCK → 디자이너 → preflight 오류로 멈춘 상태까지
  set_preflight ""; reset_case 2
  contract_fixture_impl "$TMP/repo" smoke-iso "01-core:src/u01.txt:tests/a.sh" && contract_fixture_accept "$TMP/repo" smoke-iso 1 || fail "G: IMPL 정본 준비 실패"
  verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"; verdict 2 PASS
  : > "$PF/calls"; mode "$1"; set_preflight "$TMP/bin/preflight"
  cp .agent-work/feature-contract.json "$TMP/canon.before"; cp .agent-work/contract-state.json "$TMP/state.before"; cp .agent-work/decisions.jsonl "$TMP/journal.before"
  stopped "첫 실행" 1 "validator designer"
}
stopped() { # 이름 preflight-누적-실행-수 역할-호출
  local rc; rc="$(run_loop)"
  [ "$rc" = 2 ] && [ "$(status)" = CONTRACT_PREFLIGHT_ERROR ] && [ "$(ran)" = "$2" ] && [ "$(roles)" = "$3" ] || { tail -20 "$TMP/loop.log"; fail "G $1: exit 2·CONTRACT_PREFLIGHT_ERROR·preflight $2회·호출 '$3' 기대, 실제 $rc/$(status)/$(ran)/$(roles)"; }
  cmp -s .agent-work/feature-contract.json "$TMP/canon.before" && cmp -s .agent-work/contract-state.json "$TMP/state.before" && cmp -s .agent-work/decisions.jsonl "$TMP/journal.before" \
    && [ "$(jq -r .next_step .agent-work/consensus-design.json)" = DESIGNER_PENDING ] && [ -f "$REC" ] || fail "G $1: 정본·state·원장이 바뀌었거나 체크포인트·재시도 기록이 다름"
}
accepted() { # 이름 preflight-누적-실행-수 역할-호출
  local rc; rc="$(run_loop)"
  [ "$rc" = 0 ] && [ "$(status)" = PASS ] && [ "$(ran)" = "$2" ] && [ "$(roles)" = "$3" ] || { tail -20 "$TMP/loop.log"; fail "G $1: PASS·preflight $2회·호출 '$3' 기대, 실제 $rc/$(status)/$(ran)/$(roles)"; }
  [ ! -f "$REC" ] && grep -q 'revised by designer' .agent-work/feature-contract.json || fail "G $1: candidate 가 수용되지 않았거나 재시도 기록이 남음"
}
dispositions() { jq -sr '[.[] | select(.type=="DISPOSITION")] | length' .agent-work/decisions.jsonl; }
preflight_case exit2
jq -e '.detail | test("UNEXPECTED_EXIT")' .agent-work/state.json >/dev/null || fail "G: state.json 에 오류 사유가 없음: $(cat .agent-work/state.json)"
stopped "고치지 않은 재실행" 2 "validator designer"
mode ok; accepted "고친 뒤" 3 "validator designer validator"; [ "$(dispositions)" = 1 ] || fail "G: disposition 이 한 번만 붙지 않음"
preflight_case touch
[ "$(tail -1 src/u01.txt)" = polluted ] || fail "G: preflight 가 바꾼 파일을 원복함"
mode ok; stopped "변경이 남은 재실행" 1 "validator designer"
echo base > src/u01.txt; accepted "되돌린 뒤" 2 "validator designer validator"
pass "G: preflight 실행 오류·소스 변경 → CONTRACT_PREFLIGHT_ERROR(정본·원장 불변, 원복 없음, 변경이 남으면 명령 0회), 고친 뒤 저장한 candidate 를 디자이너 0회로 수용"
preflight_case exit2
cand=.agent-work/reviews/designer-candidate-design-round-01.toon; sed -i.bak 's/revised by designer call 1/edited by hand/' "$cand" && mv "$cand.bak" "$PF/cand.bak"
mode ok; accepted "candidate 가 바뀜" 2 "validator designer designer validator"
ls "${REC%.json}".used.*.json >/dev/null 2>&1 || fail "G: 맞지 않는 재시도 기록이 이름을 바꿔 남지 않음"
preflight_case exit2
CONTRACT_FIXTURE_QUESTION='새 질문' contract_fixture_decision "$TMP/repo" UD-003 design
verdict 2 BLOCK "$(issue ROUND_1 "" "새 리뷰의 불변식")"; verdict 3 PASS
mode ok; accepted "새 리뷰" 2 "validator designer validator designer validator"
preflight_case exit2; mode fail
rc="$(run_loop)"
[ "$rc" = 2 ] && [ "$(status)" = DESIGNER_CANDIDATE_REJECTED ] && [ "$(roles)" = "validator designer" ] && [ ! -f "$REC" ] \
  && jq -e '[.diagnostics[] | select(.stale != true) | [.rule, .id]] == [["CONTRACT_PREFLIGHT_VIOLATION", "IMP-001"]]' .agent-work/state.json >/dev/null && cmp -s .agent-work/feature-contract.json "$TMP/canon.before" \
  || { tail -20 "$TMP/loop.log"; fail "G: preflight 위반이 DESIGNER_CANDIDATE_REJECTED 가 아님($rc/$(status)): $(cat .agent-work/state.json)"; }
set_preflight ""
pass "G: candidate 변경·새 리뷰 뒤에는 저장한 candidate 를 쓰지 않고 디자이너부터, 위반은 레코드 id 진단과 함께 DESIGNER_CANDIDATE_REJECTED"

# ===== 사례 I: disposition 없는 Round 2 candidate 수용 직후 중단 → Round 3 재개 =====
for candidate_change in changed unchanged; do
reset_case 2
verdict 1 BLOCK "$(issue ROUND_1 "" "불변식 v1")"
verdict 2 BLOCK "$(issue UNRESOLVED_PREVIOUS B-01 "불변식 v2")"
verdict 3 PASS
export MOCK_EMPTY_DISPOSITION_ROUND=2
if [ "$candidate_change" = unchanged ]; then export MOCK_NO_CHANGE_ROUND=2; else unset MOCK_NO_CHANGE_ROUND; fi
CLIB=.claude/skills/feature/scripts/lib/contract/feature-contract.sh
cp "$CLIB" "$TMP/contract-lib.before"
cat >> "$CLIB" <<'HOOK'
# Test-only crash injection: after the authoritative candidate transaction, before consensus checkpoint advance.
eval "$(declare -f contract_pending_finish | sed '1s/contract_pending_finish/real_contract_pending_finish/')"
contract_pending_finish() {
  real_contract_pending_finish; local rc=$?
  if [ "$rc" = 0 ] && [ "$(contract_state_get '.last_accept.role')" = DESIGNER ] && [ "$(contract_state_get '.last_accept.round')" = 2 ]; then exit 73; fi
  return "$rc"
}
HOOK
rc="$(run_loop)"
cp "$TMP/contract-lib.before" "$CLIB"
unset MOCK_EMPTY_DISPOSITION_ROUND MOCK_NO_CHANGE_ROUND
[ "$rc" = 73 ] && [ "$(jq -r '.next_step' .agent-work/consensus-design.json)" = DESIGNER_PENDING ]   && [ "$(jq -r '.round' .agent-work/consensus-design.json)" = 2 ] || { tail -25 "$TMP/loop.log"; fail "I: 수용 뒤 crash 재현 실패($rc)"; }
[ "$(dispositions)" = 1 ] || fail "I: 빈 disposition 을 원장 기록으로 착각"
cp .agent-work/contract-state.json "$TMP/i-state"
cp .agent-work/consensus-design.json "$TMP/i-cp"
# 수용 주체·단계·라운드·base/new·체크포인트가 하나라도 다르면 동일 디자이너 수용으로 재사용하지 않는다.
acceptance_matches() { ( source .claude/skills/feature/scripts/lib/bootstrap.sh; contract_designer_acceptance_matches .agent-work/consensus-design.json ); }
acceptance_matches || fail "I: 빈 disposition 의 정상 수용 marker 가 거부됨"
for expr in '.last_accept.role="ORCHESTRATOR"' '.last_accept.stage="impl"' '.last_accept.round=1' '.last_accept.base_sha="wrong"' '.last_accept.new_sha="wrong"' '.last_accept.checkpoint_sha256="wrong"'; do
  jq "$expr" "$TMP/i-state" > .agent-work/contract-state.json
  acceptance_matches && fail "I: 다른 수용 marker 를 허용: $expr"
done
cp "$TMP/i-state" .agent-work/contract-state.json
jq '.updated_at="other"' "$TMP/i-cp" > .agent-work/consensus-design.json
acceptance_matches && fail "I: 다른 체크포인트에 오래된 수용을 재사용"
cp "$TMP/i-cp" .agent-work/consensus-design.json
rc="$(run_loop)"
[ "$rc" = 0 ] && [ "$(status)" = PASS ] && [ "$(jq -r '.round' .agent-work/consensus-design.json)" = 3 ]   && [ "$(roles)" = "validator designer validator designer validator" ] && [ "$(dispositions)" = 1 ]   || { tail -25 "$TMP/loop.log"; fail "I: 동일 수용을 Round 3 검증으로 재개하지 못함($rc / $(roles))"; }
pass "I($candidate_change): 빈 disposition 의 수용 직후 중단도 원장 추측 없이 동일 marker로 Round 3 재개; 다른 수용·체크포인트는 재사용하지 않음"
done

rm -rf "$TMP"
echo "[SMOKE OK] 합의 루프 판정 격리 스모크 전체 통과"
