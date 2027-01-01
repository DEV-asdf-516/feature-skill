#!/usr/bin/env bash
# Crash after worker result + after-tree persistence, before the fresh result gate.
# All calls go to bounded local mock tools; the actual runner replays the result.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/config-fixture.sh"
source "$ROOT/tests/contract-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-handoff-replay-XXXXXX")" || exit 1
fail() { echo "[SMOKE FAIL] $* (artifacts: $TMP)" >&2; tail -25 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
mkdir -p "$TMP/bin" "$TMP/repo/.claude/skills" "$TMP/state"
cp -R "$ROOT/.claude/skills/feature" "$TMP/repo/.claude/skills/feature"
config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail 'fixture config'
cd "$TMP/repo" || exit 1
SKILL=.claude/skills/feature
CFG="$SKILL/config.sh"
LOADER="$SKILL/scripts/lib/bootstrap.sh"
RUN="$SKILL/scripts/feature-run.sh"
RESULT_GATE="$SKILL/scripts/lib/worker/result.sh"
mkdir -p .claude/hooks src
printf 'core rules\n' > .claude/hooks/core_rules.md
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex-forbidden\"|; s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; s|^FAST_CHECK_CMD=.*|FAST_CHECK_CMD=\"$TMP/bin/check\"|" "$CFG"
sed -i.bak 's/^REVIEWER_CLI=.*/REVIEWER_CLI="claude"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="claude"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="claude"/' "$CFG"
rm -f "$CFG.bak"
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
printf 'baseline one\n' > src/u01.txt; printf 'baseline two\n' > src/u02.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
export MOCK_LOG="$TMP/calls" MOCK_STATE="$TMP/state" FEATURE_LIVE_TEE=1
RT="$SKILL/scripts/lib/runtime.sh"
export MOCK_VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RT" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RT" | cut -d= -f2 | cut -d' ' -f1)"
export CONTRACT_FEATURE_ID=smoke-handoff-replay
BASE='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
ROUTE='{"design_ref":"DES-001","implementation_ref":"IMP-002","reason":"Receiving UI component"}'
export BASE ROUTE
cat > "$TMP/bin/claude" <<'MOCK'
#!/usr/bin/env bash
schema=""; prompt=""
while [ "$#" -gt 0 ]; do case "$1" in
  -p|--verbose) shift;;
  --json-schema) schema="$2"; shift 2;;
  --permission-mode|--append-system-prompt|--session-id|--resume|--output-format|--model|--effort|--tools|--allowedTools|--disallowedTools) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
emit() { printf '{"structured_output":%s,%s}\n' "$1" "$usage"; }
case "$schema" in
  *'"blocking_issues"'*) echo validator >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_VC,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  *'"issues"'*) echo reviewer >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  *'"context_updates"'*) ;;
  *) echo unexpected >> "$MOCK_LOG"; exit 9;;
esac
mode="$(cat "$MOCK_STATE/mode")"; json="$BASE"
if grep -q 'fast-check/check-[0-9]*\.log' <<< "$prompt"; then
  echo check-fix >> "$MOCK_LOG"
  grep -v BAD src/u01.txt > "$MOCK_STATE/fixed"; cat "$MOCK_STATE/fixed" > src/u01.txt
  case "$mode" in
    check-invalid) json="$(jq -c --argjson route "$ROUTE" '.handoffs=[$route]' <<< "$json")";;
    check-undecided) json="$(jq -c '.status="UNDECIDED" | .undecided=[{kind:"DOC_GAP",location:"src/u01.txt",paths:["src/u01.txt"],decision_needed:"Choose the rule",options:["A","B"]}]' <<< "$json")";;
  esac
  emit "$json"; exit 0
fi
unit="$(sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' <<< "$prompt" | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
n="${unit%%-*}"; kind=worker
grep -qE 'targeted-test-[0-9]+(\.diag)?\.log' <<< "$prompt" && kind=test-fix
echo "$kind $unit" >> "$MOCK_LOG"
echo "$kind $unit" >> "src/u$n.txt"
case "$mode" in
  unit-*)
    if [ "$n" = 01 ]; then
      json="$(jq -c --argjson route "$ROUTE" '.handoffs=[$route]' <<< "$json")"
    elif [ "$kind" != test-fix ] || [ "$mode" = unit-valid ]; then
      incoming="$(sed -n '/^\[INCOMING HANDOFFS\]$/,/^\[\/INCOMING HANDOFFS\]$/p' <<< "$prompt" | sed '1d;$d')"
      json="$(jq -c --argjson incoming "$incoming" '.completed_handoffs=($incoming | map(.key))' <<< "$json")"
    fi;;
  check-*) [ "$n" != 01 ] || echo BAD >> src/u01.txt;;
esac
emit "$json"
MOCK
cat > "$TMP/bin/check" <<'MOCK'
#!/usr/bin/env bash
echo check >> "$MOCK_LOG"
if grep -q BAD src/u01.txt; then echo 'BAD token must be removed'; exit 1; fi
MOCK
cat > "$TMP/bin/targeted" <<'MOCK'
#!/usr/bin/env bash
echo "targeted-$1" >> "$MOCK_LOG"
if [ "$1" = 02 ] && grep -q '^unit-' "$MOCK_STATE/mode" && [ ! -f "$MOCK_STATE/failed-once" ]; then
  touch "$MOCK_STATE/failed-once"; echo 'fail once'; exit 1
fi
MOCK
printf '#!/usr/bin/env bash\necho CODEX-CALLED >> "%s/calls"; exit 9\n' "$TMP" > "$TMP/bin/codex-forbidden"
chmod +x "$TMP/bin/"*
# Only the copied fixture gate is instrumented; exit normally through trap cleanup,
# as if the process stopped immediately before result acceptance.
cp "$RESULT_GATE" "$TMP/worker-result.sh"
sed '/^worker_check_result() {/a\
  if [ "$tag" = "$(cat "$MOCK_STATE/crash-tag" 2>/dev/null)" ]; then exit 97; fi
' "$TMP/worker-result.sh" > "$RESULT_GATE"
fresh() {
  git checkout -q -- src; rm -rf .agent-work "$MOCK_STATE"/*
  mkdir -p .agent-work/reviews
  printf '{"feature":"%s"}\n' "$CONTRACT_FEATURE_ID" > .agent-work/feature.json
  contract_fixture_json "$CONTRACT_FEATURE_ID" IMPL "01-unit:src/u01.txt:$TMP/bin/targeted" "02-unit:src/u02.txt:$TMP/bin/targeted" \
    | jq '.implementation.points[1].design_refs += ["DES-001"] | .implementation.tests[1].acceptance_refs += ["AC-001"]
          | .units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract.json"
  contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$CONTRACT_FEATURE_ID" 1 || fail 'canonical contract fixture'
  printf '%s\n' "$1" > "$MOCK_STATE/mode"
  printf '%s\n' "$2" > "$MOCK_STATE/crash-tag"
}
run() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
assert_crash() { [ "$rc" = 97 ] || fail "expected pre-acceptance crash, got $rc/$(reason)"; rm "$MOCK_STATE/crash-tag"; }
assert_stopped() { [ "$rc" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] || fail "unexpected replay $rc/$(reason): $(cat "$MOCK_LOG")"; }

fresh unit-invalid test-fix-01; run; assert_crash
# The first worker ACK is valid, the latest DONE deliberately omits its ACK.
D=.agent-work/units/02-unit
jq -e '.completed_handoffs|length==1' "$D/worker-result.json" >/dev/null || fail 'initial ACK missing'
jq -e '(.completed_handoffs // [])==[]' "$D/test-fix-01-result.json" >/dev/null || fail 'latest result unexpectedly ACKed'
[ -s "$D/test-fix-01-after.tree" ] && [ ! -f "$D/done.json" ] || fail 'wrong crash boundary'
jq '.status="UNDECIDED" | .undecided=[{kind:"DOC_GAP",location:"src/u02.txt",paths:["src/u02.txt"],decision_needed:"Choose implementation",options:["A","B"]}]' "$D/test-fix-01-result.json" > "$TMP/undecided.json"
( source "$LOADER"; worker_result_valid "$TMP/undecided.json" && worker_handoff_context_valid "$TMP/undecided.json" 02-unit ) || fail 'receiving UNDECIDED cannot ask before ACK'
run; assert_stopped
[ ! -f "$D/done.json" ] && grep -q 'test-fix 02-unit' src/u02.txt || fail 'incomplete replay closed checkpoint or discarded source'
pass 'latest DONE with omitted ACK cannot borrow earlier ACK, rerun targeted test, or call a worker'

fresh unit-valid test-fix-01; run; assert_crash
run
[ "$rc" = 0 ] && ! grep -q '^\(worker\|test-fix\) ' "$MOCK_LOG" && grep -q '^targeted-02$' "$MOCK_LOG" || fail "valid unit replay $rc/$(reason)"
pass 'valid latest ACK resumes targeted test without worker replay'

fresh check-invalid check-fix-01; run; assert_crash
[ -s .agent-work/check-fix-01-after.tree ] && jq -e '.active==true' .agent-work/check-fix.pending.json >/dev/null || fail 'check-fix crash boundary'
cp .agent-work/worker-result.json "$TMP/merge-before.json"
run; assert_stopped
cmp -s .agent-work/worker-result.json "$TMP/merge-before.json" && jq -e '.active==true' .agent-work/check-fix.pending.json >/dev/null && ! grep -q BAD src/u01.txt || fail 'invalid crash result merged/closed/reverted'
pass 'out-of-unit handoff cannot be accepted or merged on check-fix replay'

fresh check-valid check-fix-01; run; assert_crash
run
[ "$rc" = 0 ] && ! grep -q '^check-fix$' "$MOCK_LOG" && jq -e '.active==false and .outcome=="DONE"' .agent-work/check-fix.pending.json >/dev/null || fail "valid check replay $rc/$(reason)"
pass 'ordinary check-fix recovery remains compatible'

fresh check-undecided check-fix-01; run; assert_crash
run
[ "$rc" = 2 ] && [ "$(reason)" = UNDECIDED ] && [ ! -s "$MOCK_LOG" ] && jq -e '.next_step=="WAITING_USER"' .agent-work/doc-gap-resume.json >/dev/null || fail "UNDECIDED replay $rc/$(reason)"
jq -e '.active==false and .outcome=="UNDECIDED"' .agent-work/check-fix.pending.json >/dev/null || fail 'UNDECIDED pending not closed'
pass 'ordinary UNDECIDED replay does not require handoff ACK and recovers question'

# Review-gap workers are always outside a unit. Exercise actual receipt/entry functions
# with a matching result hash: this is not mere tampering/digest-mismatch rejection.
(
  source "$LOADER"
  tree="$(snapshot_worktree_tree)" || exit 1
  result="$WORK_DIR/review-gap-result.json"
  make_receipt() {
    printf '%s\n' "$1" > "$result"
    jq -n --arg t "$tree" --arg r "$result" --arg s "$(sha256_stdin < "$result")" \
      '{source_tree:$t,worker_run:{identity:"same",state:"DONE",before_tree:$t,after_tree:$t,result:$r,result_sha256:$s}}' > "$DOC_GAP_RESUME"
  }
  make_receipt "$BASE"
  doc_gap_worker_run_verdict same "$tree" >/dev/null; [ "$?" = 10 ] || exit 1
  doc_gap_review_entry_verdict same "$tree" >/dev/null || exit 1
  for bad in "$(jq -c --argjson r "$ROUTE" '.handoffs=[$r]' <<< "$BASE")" "$(jq -c '.completed_handoffs=["unknown"]' <<< "$BASE")"; do
    make_receipt "$bad"
    doc_gap_worker_run_verdict same "$tree" >/dev/null; [ "$?" = 12 ] || exit 1
    doc_gap_review_entry_verdict same "$tree" >/dev/null; [ "$?" = 12 ] || exit 1
    ! doc_gap_worker_run_done "$tree" || exit 1
  done
) || fail 'review-gap handoff receipt validation'
pass 'review-gap matching hash cannot authorize out-of-unit handoffs or ACKs'
echo "handoff replay artifacts: $TMP"
