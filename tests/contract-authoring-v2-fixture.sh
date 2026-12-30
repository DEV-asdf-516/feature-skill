#!/usr/bin/env bash
# 구조 규칙과 버전 경계 검사를 위한 두 번째 프로젝트를 준비한다. source 전용.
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
MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$P2/.claude/skills/feature/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
[[ "$MOCK_REVIEW_CONTRACT" =~ ^[0-9]+$ ]] || fail "픽스처 계약 버전이 없다: MOCK_REVIEW_CONTRACT"
export MOCK_REVIEW_CONTRACT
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
tree_sum() { (cd "$WT" && git status --porcelain && find src -type f -exec shasum -a 256 {} + | LC_ALL=C sort); }
UNITS2=("01-core:src/a.txt:tests/a.sh" "02-more:src/b.txt:tests/b.sh")
TRUE_TESTS='.units[].targeted_test.argv = ["true"]'
