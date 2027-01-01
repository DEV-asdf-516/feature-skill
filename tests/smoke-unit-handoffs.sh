#!/usr/bin/env bash
# Structured cross-unit obligations through actual runner, no model calls.
# A worker may finish its own IMP but cannot silently discard a later component.
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-handoffs-XXXXXX")" || exit 1
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/side"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex-must-not-run\"|; s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
# 역할별 CLI 고정: 이 스모크는 CLI 규약이 아니라 상태 전이를 보므로 모든 역할을 mock claude 로 고정한다(쓰지 않는 codex 는 호출되면 실패하는 스텁)
sed -i.bak 's/^REVIEWER_CLI=.*/REVIEWER_CLI="claude"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="claude"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="claude"/' "$CFG" && rm -f "$CFG.bak"
printf '#!/usr/bin/env bash\necho "CODEX-CALLED $*" >> "%s/calls.log"; exit 9\n' "$TMP" > "$TMP/bin/codex-must-not-run"; chmod +x "$TMP/bin/codex-must-not-run"
cp "$CFG" "$TMP/side/config.good.sh"
cp "$RUNTIME_LIB" "$TMP/side/runtime.good.sh"   # 이 스모크가 바꾸는 런타임 모듈(버전 상수) — config.good.sh 원복 지점마다 같이 되돌린다
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && for u in 01 02 03 04; do echo "base $u" > "src/u$u.txt"; done
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VC="$VC" MOCK_RC="$RC"
mkdir -p "$MOCK_STATE"

# --- 계약 픽스처: unit NN 은 IMP-00N·TST-00N·DEC-00N·DES-00N·AC-00N 을 갖고, 01·02 는 공용 DES-005 를 함께 쓴다 ---
source "$PROJECT_SRC/tests/contract-fixture.sh"
FID=smoke-handoffs
export CONTRACT_FEATURE_ID="$FID"
FC_BIN="$TMP/repo/.claude/skills/feature/bin/feature-contract"
contract_json() {
  contract_fixture_json "$FID" IMPL "01-unit:src/u01.txt:$TMP/bin/test-unit" "02-unit:src/u02.txt:$TMP/bin/test-unit" \
    | jq '.implementation.points[1].design_refs += ["DES-001"]
          | .implementation.tests[1].acceptance_refs += ["AC-001"]
          | .units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]'
}
contract_accept() { # contract-json-file — 초안(base 포함)을 쓰고 러너 없이 수용한다(오케스트레이터의 초안 수용과 같은 함수)
  contract_fixture_write "$TMP/repo" "$1" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"
}
contract_edit() { jq "$1" .agent-work/feature-contract.json > "$TMP/edit.json" && contract_accept "$TMP/edit.json"; }   # jq-식
write_contract() {
  mkdir -p .agent-work/reviews && printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
  contract_json > "$TMP/contract.json" && contract_accept "$TMP/contract.json"
}
printf '%s\n' '#!/usr/bin/env bash' 'echo "test-$1" >> "$MOCK_LOG"' '[ ! -f "$MOCK_STATE/fail-test-$1" ] || { echo "unit $1 test failed"; exit 1; }' \
  '[ ! -f "$MOCK_STATE/fail-once-test-$1" ] || { rm -f "$MOCK_STATE/fail-once-test-$1"; echo "unit $1 test failed once"; exit 1; }' > "$TMP/bin/test-unit"; chmod +x "$TMP/bin/test-unit"

# --- mock claude: 역할은 스키마 내용으로 판별(검증자 = blocking_issues, 리뷰어 = issues, 워커 = context_updates, 스키마 없는 편집 = 수정자) ---
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
schema=""; prompt=""; editing=0; sysprompt=""
while [ "$#" -gt 0 ]; do case "$1" in
  -p|--verbose) shift;;
  --json-schema) schema="$2"; shift 2;;
  --permission-mode) editing=1; shift 2;;
  --append-system-prompt) sysprompt="$2"; shift 2;;
  --session-id|--resume|--output-format|--model|--effort|--tools|--allowedTools|--disallowedTools) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
emit() { printf '{"structured_output":%s,%s}\n' "$1" "$usage"; }
case "$schema" in
  *'"blocking_issues"'*)
    target=impl; printf '%s' "$prompt" | grep -q 'You are the design validator' && target=design
    echo "validator $target" >> "$MOCK_LOG"
    emit "{\"schema_version\":$MOCK_VC,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  *'"issues"'*)
    echo "reviewer" >> "$MOCK_LOG"
    if [ -f "$MOCK_STATE/review-invalid" ]; then emit "{\"schema_version\":1,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0; fi
    emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  *'"context_updates"'*) ;;
  *) echo "fixer" >> "$MOCK_LOG"; printf '{"result":"ok",%s}\n' "$usage"; exit 0;;
esac
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
n="${unit%%-*}"
kind=worker; printf '%s' "$prompt" | grep -qE 'targeted-test-[0-9]+(\.diag)?\.log' && kind=test-fix
echo "$kind $unit" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/prompt-$n.txt"
echo "$kind $unit" >> "src/u$n.txt"
mode="$(cat "$MOCK_STATE/mode" 2>/dev/null || echo legacy)"
json='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
if [ "$mode" != legacy ]; then
  if [ "$n" = 01 ]; then
    json="$(jq -c '.handoffs=[{design_ref:"DES-001",implementation_ref:"IMP-002",reason:"Receiver implements the UI half of the shared behavior."}]' <<< "$json")"
    [ "$kind" != test-fix ] || json="$(jq -c 'del(.handoffs)' <<< "$json")"
    if [ "$mode" = chain ]; then
      json="$(jq -c '.handoffs += [{design_ref:"DES-001",implementation_ref:"IMP-003",reason:"Final component of the shared behavior."}]' <<< "$json")"
    fi
    [ "$mode" != orphan ] || json="$(jq -c '.handoffs[0].implementation_ref="IMP-999"' <<< "$json")"
  elif [ "$mode" != missing ]; then
    incoming="$(printf '%s' "$prompt" | sed -n '/^\[INCOMING HANDOFFS\]$/,/^\[\/INCOMING HANDOFFS\]$/p' | sed '1d;$d')"
    json="$(jq -c --argjson incoming "$incoming" '.completed_handoffs=($incoming | map(.key))' <<< "$json")"
  fi
fi
if [ "$mode" = chain ] && [ "$n" = 02 ]; then
  json="$(jq -c '.handoffs=[{design_ref:"DES-002",implementation_ref:"IMP-003",reason:"Nested component."}]' <<< "$json")"
fi
emit "$json"
EOF
chmod +x "$TMP/bin/claude"

run_runner() { : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" || true; }
workers() { grep -E '^worker ' "$MOCK_LOG" | paste -sd' ' -; }
block() { sed -n "/^\[$2\]\$/,/^\[\/$2\]\$/p" "$MOCK_STATE/prompt-$1.txt"; }   # unit-번호 블록-이름
done_fp() { jq -r '.unit_contract_fingerprint' ".agent-work/units/$1-unit/done.json"; }
ustatus() { ( source "$LOADER"; unit_contract_status "$1-unit" ); }
statuses() { local u out=""; for u in 01 02 03 04; do out="$out$u=$(ustatus "$u") "; done; printf '%s' "${out% }"; }
fresh() { # 테스트 환경 초기화(파이프라인 동작 아님)
  git checkout -q -- src; rm -rf .agent-work "$MOCK_STATE"/prompt-*.txt "$MOCK_STATE"/undecided-* "$MOCK_STATE"/fail-test-* "$MOCK_STATE"/fail-once-test-* "$MOCK_STATE"/review-invalid
  cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; write_contract
}
tree_now() { ( source "$LOADER"; snapshot_worktree_tree ); }

# A baseline old worker result has no optional fields and still completes.
fresh; echo legacy > "$MOCK_STATE/mode"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] || { tail -25 "$TMP/run.log"; fail "legacy baseline $rc/$(reason)"; }
pass 'legacy worker output remains compatible'

# Explicit handoff is an unfinished obligation until the receiving tested checkpoint.
fresh; echo valid > "$MOCK_STATE/mode"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] || { tail -35 "$TMP/run.log"; fail "valid handoff $rc/$(reason)"; }
jq -e '.handoffs[0].implementation_ref=="IMP-002"' .agent-work/units/01-unit/done.json >/dev/null || fail 'source obligation missing'
jq -e '(.completed_handoffs|length)==1 and (.completed_handoffs[0]|test("^01-unit:DES-001:IMP-002:[a-f0-9]{64}$"))' .agent-work/units/02-unit/done.json >/dev/null || fail 'receiver receipt missing'
block 02 'INCOMING HANDOFFS' | grep -q '01-unit:DES-001:IMP-002' || fail 'receiver prompt did not receive obligation'
cp .agent-work/units/02-unit/done.json "$TMP/receiver.done"
rm .agent-work/units/02-unit/done.json
( source "$LOADER"; ! unit_handoffs_settled && ! all_units_done ) || fail 'unfinished receiving unit counted complete'
cp "$TMP/receiver.done" .agent-work/units/02-unit/done.json
jq 'del(.completed_handoffs)' "$TMP/receiver.done" > .agent-work/units/02-unit/done.json
( source "$LOADER"; ! all_units_done ) || fail 'legacy receiver silently closed new obligation'
cp "$TMP/receiver.done" .agent-work/units/02-unit/done.json
( source "$LOADER"; all_units_done ) || fail 'completed handoff not reusable'
# New obligation content with the same DES/IMP cannot reuse an older ACK.
cp .agent-work/units/01-unit/done.json "$TMP/source.original"
jq '.handoffs[0].reason="A revised UI component obligation"' "$TMP/source.original" > .agent-work/units/01-unit/done.json
( source "$LOADER"; ! all_units_done ) || fail 'changed obligation reused old receiver ACK'
cp "$TMP/source.original" .agent-work/units/01-unit/done.json
pass 'outstanding handoff survives resume and requires receiver tested checkpoint+ack'
# Fast prefix and finalization must not skip a receiver with missing/new ACKs.
jq 'del(.completed_handoffs)' "$TMP/receiver.done" > .agent-work/units/02-unit/done.json
( source "$LOADER"; unit_done_contract_valid 02-unit && ! unit_done_valid 02-unit && ! unit_checkpoint_batch prefix >/dev/null && ! unit_handoff_finalize_valid ) || fail 'reused incomplete receiver through batch/finalize'
cp "$TMP/receiver.done" .agent-work/units/02-unit/done.json
# The key follows source implementation, not completion time or unrelated paths.
cp .agent-work/units/01-unit/done-tree.json "$TMP/source.tree"
jq '.completed_at="2030-01-01T00:00:00+0000"' "$TMP/source.original" > .agent-work/units/01-unit/done.json
jq '.completed_at="2030-01-01T00:00:00+0000"' "$TMP/source.tree" > .agent-work/units/01-unit/done-tree.json
( source "$LOADER"; all_units_done ) || fail 'identical implementation rerun invalidated ACK'
cp "$TMP/source.original" .agent-work/units/01-unit/done.json; cp "$TMP/source.tree" .agent-work/units/01-unit/done-tree.json
cp src/u04.txt "$TMP/u04.original"; echo unrelated >> src/u04.txt
tree="$(tree_now)"; jq --arg tree "$tree" '.tree=$tree' "$TMP/source.tree" > .agent-work/units/01-unit/done-tree.json
( source "$LOADER"; all_units_done ) || fail 'unrelated source tree path invalidated ACK'
cp "$TMP/u04.original" src/u04.txt
cp src/u01.txt "$TMP/u01.original"; echo changed-behavior >> src/u01.txt
tree="$(tree_now)"; jq --arg tree "$tree" '.tree=$tree' "$TMP/source.tree" > .agent-work/units/01-unit/done-tree.json
( source "$LOADER"; ! all_units_done && ! unit_checkpoint_batch prefix >/dev/null ) || fail 'changed source bytes reused same-declaration ACK'
cp "$TMP/u01.original" src/u01.txt; cp "$TMP/source.tree" .agent-work/units/01-unit/done-tree.json
( source "$LOADER"; all_units_done ) || fail 'restored exact source could not reuse ACK'
rm -rf .agent-work/.unit-contract
( source "$LOADER"; unit_handoff_finalize_valid ) || fail 'current finalize graph rejected'
[ ! -e .agent-work/.unit-contract ] || fail 'read-only finalize wrote contract cache in feature worktree'
pass 'source-byte binding, fast prefix and finalize reject stale receipts without time-based invalidation'


# Structural routes and malformed reports fail independently of narrative wording.
cp .agent-work/feature-contract.json "$TMP/canonical.json"
base='{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
route='{"design_ref":"DES-001","implementation_ref":"IMP-002","reason":"UI component"}'
probe() { jq -n --argjson b "$base" --argjson h "$route" '$b + {handoffs:[$h]}' | jq "$1" > "$TMP/probe.json"; }
expect_route() { probe "$1"; ( source "$LOADER"; worker_handoff_violations "$TMP/probe.json" 01-unit ) | grep -q "$2" || fail "missing $2"; }
expect_route '.handoffs[0].implementation_ref="IMP-999"' HANDOFF_OWNER_MISSING
expect_route '.handoffs[0].implementation_ref="IMP-001"' HANDOFF_NOT_LATER
expect_route '.handoffs[0].design_ref="DES-002"' HANDOFF_SOURCE_UNBOUND
jq '.implementation.points[1].design_refs=["DES-002"]' "$TMP/canonical.json" > .agent-work/feature-contract.json
expect_route '.' HANDOFF_TARGET_UNBOUND
jq '.implementation.tests[1].acceptance_refs=["AC-002"]' "$TMP/canonical.json" > .agent-work/feature-contract.json
expect_route '.' HANDOFF_TEST_UNBOUND
# Manual acceptance may replace automated behavior evidence, never the receiving IMP.
jq '.design.acceptance[0].mode="MANUAL" | .implementation.tests[1].acceptance_refs=["AC-002"]' "$TMP/canonical.json" > .agent-work/feature-contract.json
probe '.'
[ -z "$( source "$LOADER"; worker_handoff_violations "$TMP/probe.json" 01-unit )" ] || fail 'manual coverage overconstrained'
cp "$TMP/canonical.json" .agent-work/feature-contract.json
for bad in '.handoffs=null' '.handoffs += .handoffs' '.handoffs[0].reason=" "' '.completed_handoffs=["x","x"]'; do
  probe "$bad"; ( source "$LOADER"; ! worker_result_valid "$TMP/probe.json" ) || fail "accepted malformed handoff $bad"
done
probe '.handoffs=[] | .completed_handoffs=["wrong"]'
( source "$LOADER"; worker_handoff_violations "$TMP/probe.json" 02-unit ) | grep -q HANDOFF_ACK_UNKNOWN || fail 'unknown ACK accepted'
probe '.handoffs=[]'
( source "$LOADER"; worker_handoff_violations "$TMP/probe.json" 02-unit ) | grep -q HANDOFF_NOT_IMPLEMENTED || fail 'missing ACK accepted'
# A stale source checkpoint cannot manufacture a current incoming obligation.
jq '.unit_contract_fingerprint="stale"' .agent-work/units/01-unit/done.json > "$TMP/stale.json"
cp .agent-work/units/01-unit/done.json "$TMP/source.done"; cp "$TMP/stale.json" .agent-work/units/01-unit/done.json
( source "$LOADER"; ! unit_incoming_handoffs 02-unit >/dev/null ) || fail 'stale source was trusted'
cp "$TMP/source.done" .agent-work/units/01-unit/done.json
pass 'orphan, self/earlier, unbound, untested, malformed, stale and unknown ACK routes rejected'

# Integration rejects receiver omission before review/full verification without deleting edits.
fresh; echo missing > "$MOCK_STATE/mode"
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] || { tail -35 "$TMP/run.log"; fail "missing completion $rc/$(reason)"; }
[ ! -e .agent-work/units/02-unit/done.json ] && [ "$(calls reviewer)" = 0 ] || fail 'incomplete receiver reached reviewer'
grep -q HANDOFF_NOT_IMPLEMENTED .agent-work/worker-outcome.guard.json || fail 'missing obligation diagnostic'
grep -q 'worker 02-unit' src/u02.txt || fail 'receiver edit was discarded'
pass 'real runner stops missing ACK before DONE/review and preserves code'

fresh; echo orphan > "$MOCK_STATE/mode"
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] || fail "orphan handoff $rc/$(reason)"
[ "$(workers)" = 'worker 01-unit' ] && [ ! -e .agent-work/units/01-unit/done.json ] || fail 'orphan handoff accepted source DONE'
pass 'real runner refuses undeclared receiving owner'

# Later test fix cannot erase the earlier outgoing obligation.
fresh; echo valid > "$MOCK_STATE/mode"; touch "$MOCK_STATE/fail-once-test-01"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] || { tail -35 "$TMP/run.log"; fail "testfix handoff $rc/$(reason)"; }
jq -e '.handoffs | length==1' .agent-work/units/01-unit/done.json >/dev/null || fail 'test fix erased outgoing handoff'
[ "$(calls test-fix)" = 1 ] || fail 'test fix not exercised'
pass 'test-fix result folding preserves outstanding cross-unit obligations'
# Completion validation also runs on replay/test-only recovery, not only fresh worker output.
( source "$LOADER"; unit_handoff_summary 02-unit .agent-work/units/02-unit/worker-result.json >/dev/null ) || fail 'valid replay lost completion'
jq 'del(.completed_handoffs)' .agent-work/units/02-unit/worker-result.json > "$TMP/unacked.json"
( source "$LOADER"; ! unit_handoff_summary 02-unit "$TMP/unacked.json" >/dev/null 2>&1 ) || fail 'test-only replay bypassed completion gate'
( source "$LOADER"; ! unit_handoff_summary 02-unit .agent-work/units/02-unit/worker-result.json "$TMP/unacked.json" >/dev/null 2>&1 ) || fail 'old ACK hid latest testfix omission'
jq '.handoffs=[{design_ref:"DES-001",implementation_ref:"IMP-002",reason:" "}]' .agent-work/units/01-unit/worker-result.json > "$TMP/malformed-source.json"
( source "$LOADER"; ! unit_handoff_summary 01-unit "$TMP/malformed-source.json" .agent-work/units/01-unit/worker-result.json >/dev/null 2>&1 ) || fail 'valid later result erased malformed prior report'
pass 'crash/test-only completion validates current receipts again'
# ACK alone never substitutes for successful receiver tests.
fresh; echo valid > "$MOCK_STATE/mode"; touch "$MOCK_STATE/fail-test-02"
sed -i.bak 's/^MAX_TEST_RETRIES=.*/MAX_TEST_RETRIES=0/' "$CFG"; rm "$CFG.bak"
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = UNIT_TEST_RETRIES_EXHAUSTED ] || { tail -25 "$TMP/run.log"; fail "failed receiver $rc/$(reason)"; }
jq -e '(.completed_handoffs|length)==1' .agent-work/units/02-unit/worker-result.json >/dev/null || fail 'receiver ACK was not exercised'
[ ! -e .agent-work/units/02-unit/done.json ] && ( source "$LOADER"; ! unit_handoffs_settled ) || fail 'ACK with failed tests counted complete'
pass 'receiver ACK with failing targeted test is still unfinished'

# Several source/receiver edges and a nested later handoff are tracked independently.
fresh; echo chain > "$MOCK_STATE/mode"
contract_fixture_json "$FID" IMPL "01-unit:src/u01.txt:$TMP/bin/test-unit" "02-unit:src/u02.txt:$TMP/bin/test-unit" "03-unit:src/u03.txt:$TMP/bin/test-unit" \
  | jq '.implementation.points[1].design_refs += ["DES-001"] | .implementation.tests[1].acceptance_refs += ["AC-001"]
        | .implementation.points[2].design_refs += ["DES-001","DES-002"] | .implementation.tests[2].acceptance_refs += ["AC-001","AC-002"]
        | .units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/chain.json"
contract_accept "$TMP/chain.json"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] || { tail -35 "$TMP/run.log"; fail "nested/multiple $rc/$(reason)"; }
jq -e '(.completed_handoffs|length)==2' .agent-work/units/03-unit/done.json >/dev/null || fail 'multiple incoming obligations not retained'
( source "$LOADER"; all_units_done ) || fail 'nested handoffs not settled'
pass 'multiple and nested handoffs reach independent tested receivers'
echo "handoff artifacts: $TMP"
