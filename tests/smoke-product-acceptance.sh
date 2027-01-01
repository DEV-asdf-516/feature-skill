#!/usr/bin/env bash
# Real --feature/--finalize boundary, local artifacts only; providers fail if called.
set -eu
unset CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR NTFY_TOPIC NTFY_TOKEN
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-product-acceptance.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"; SRC="$TMP/proj"
trap 'rc=$?; if [ "$rc" != 0 ]; then echo "fixture retained: $TMP"; else rm -rf "$TMP"; fi' EXIT
mkdir -p "$SRC/.claude/skills" "$SRC/.claude/hooks" "$SRC/.codex/hooks"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$SRC/.claude/skills/feature"
config_fixture_reset "$SRC/.claude/skills/feature/config.sh"
printf 'core rules\n' > "$SRC/.claude/hooks/core_rules.md"
printf '{"hooks":{}}\n' > "$SRC/.claude/settings.json"
printf '#!/bin/sh\nexit 0\n' > "$SRC/.codex/hooks/worker_guard.sh"
printf '#!/bin/sh\necho invoked >> "%s/model.log"\nexit 97\n' "$TMP" > "$TMP/model"
chmod +x "$TMP/model"
CFG="$SRC/.claude/skills/feature/config.sh"
sed -i.bak 's|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND="legacy_cli"|;s|^CODEX_BACKEND=.*|CODEX_BACKEND="legacy_exec"|;s|^CLAUDE_BIN=.*|CLAUDE_BIN="'"$TMP"'/model"|;s|^CODEX_BIN=.*|CODEX_BIN="'"$TMP"'/model"|;s|^TEST_CMD=.*|TEST_CMD="true"|;s|^LINT_CMD=.*|LINT_CMD="true"|' "$CFG"
rm "$CFG.bak"
RUN="$SRC/.claude/skills/feature/scripts/feature-run.sh"
LOADER="$SRC/.claude/skills/feature/scripts/lib/bootstrap.sh"
HELPER="$SRC/.claude/skills/feature/scripts/lib/worktree/product-acceptance.sh"
cd "$SRC"
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
printf 'base\n' > product.txt
git add -A; git -c user.email=test@test -c user.name=test commit -qm base
fail() { echo "[FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -30 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[PASS] $*"; }
run() { local rc=0; bash "$RUN" "$@" > "$TMP/run.log" 2>&1 || rc=$?; echo "$rc"; }
mark_done() {
  (cd "$1"; source "$LOADER"; compute_approval_fingerprint > .agent-work/approved.fingerprint)
  jq -n '{version:1,stage:"done",status:"DONE",reason:null,detail:"fixture",test_retries:0,stale_count:0,updated_at:"",history:[]}' > "$1/.agent-work/run-state.json"
}
tree() { (cd "$1"; source "$LOADER"; snapshot_worktree_tree); }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
ctx() { (cd "$1"; source "$LOADER"; source "$HELPER"; product_acceptance_context "$PWD"); }
check() { (cd "$WT"; source "$LOADER"; source "$HELPER"; product_acceptance_validate "$PWD" "$(snapshot_worktree_tree)" "${1:-}"); }
new() { [ "$(run --feature "$1")" = 3 ] || fail bootstrap; WT="$TMP/proj-feature-$1"; echo "$1" > "$WT/product.txt"; }
archive() { find "$SRC/.agent-work/archive/worktree/$1" -name finalize.json | sort | tail -1; }
new legacy; mark_done "$WT"
[ "$(run --feature legacy --finalize)" = 0 ] || fail legacy-finalize
jq -e '.product_acceptance.status=="LEGACY_UNVERIFIED" and .product_acceptance.accepted==false and .acceptance==null' "$(archive legacy)" >/dev/null || fail legacy-status
[ "$(run --feature legacy --finalize)" = 0 ] || fail finalized-retry
pass 'legacy artifact still finalizes without fabricating product acceptance; archive retry intact'
new manual
jq -n '{schema_version:2,feature_id:"manual",design:{acceptance:[{id:"AC-001",mode:"MANUAL"},{id:"AC-002",mode:"MANUAL"},{id:"AC-003",mode:"AUTOMATED"}]}}' > "$WT/.agent-work/feature-contract.json"
mark_done "$WT"; keep="$(sha "$SRC/product.txt")"; state="$(sha "$WT/.agent-work/run-state.json")"
[ "$(run --feature manual --finalize)" = 1 ] && grep -q PRODUCT_ACCEPTANCE_PENDING "$TMP/run.log" || fail pending
[ "$(sha "$SRC/product.txt")" = "$keep" ] && [ "$(sha "$WT/.agent-work/run-state.json")" = "$state" ] && [ ! -d "$SRC/.agent-work/archive/worktree/manual" ] || fail pending-mutated
[ "$(ctx "$WT" | jq -r .status)" = PENDING ] || fail pending-report
report() { (cd "$WT"; source "$LOADER"; SKILL_DIR="$SRC/.claude/skills/feature"; source "$SKILL_DIR/scripts/fast-check.sh"; source "$SKILL_DIR/scripts/post-run-report.sh"; post_run_report_write); }
report > "$TMP/report.log" || fail report-generation
jq -e '.status=="DONE" and .outcome.review_status=="APPROVED" and .outcome.user_acceptance=="NOT_APPLICABLE" and .outcome.product_acceptance.status=="PENDING" and (.outcome.product_acceptance.accepted|not)' "$WT/.agent-work/post-run-report.json" >/dev/null || fail report-separation
cp "$WT/.agent-work/post-run-report.json" "$TMP/report.keep"
report > "$TMP/report.log" || fail report-reuse
cmp -s "$WT/.agent-work/post-run-report.json" "$TMP/report.keep" || fail report-idempotence
cp "$WT/.agent-work/feature-contract.json" "$TMP/report-contract.keep"
jq '.design.acceptance[1].mode="AUTOMATED"' "$WT/.agent-work/feature-contract.json" > "$TMP/auto-contract.json"
cp "$TMP/auto-contract.json" "$WT/.agent-work/feature-contract.json"
report > "$TMP/report.log" || fail report-refresh
jq -e --slurpfile previous "$TMP/report.keep" '.outcome.product_acceptance.manual_acceptance_refs==["AC-001"] and .source_product_acceptance!=$previous[0].source_product_acceptance' "$WT/.agent-work/post-run-report.json" >/dev/null || fail report-stale-cache
cp "$TMP/report-contract.keep" "$WT/.agent-work/feature-contract.json"
report > "$TMP/report.log" || fail report-restore
mkdir -p "$WT/.agent-work/product-evidence"
printf 'Operator observed eye tracking on real target app. AC-001 and AC-002 were exercised.\n' > "$WT/.agent-work/product-evidence/observation.txt"
TREE="$(tree "$WT")"; HASH="$(sha "$WT/.agent-work/feature-contract.json")"; EVSHA="$(sha "$WT/.agent-work/product-evidence/observation.txt")"
jq -n --arg t "$TREE" --arg c "$HASH" --arg e "$EVSHA" '{version:1,feature_id:"manual",tree:$t,contract_sha256:$c,decisions:[],results:(["AC-001","AC-002"]|map({id:.,status:"PASS",observed_by:"OPERATOR",summary:"Real target behavior checked",evidence:{path:".agent-work/product-evidence/observation.txt",sha256:$e}}))}' > "$TMP/acceptance.json"
check "$TMP/acceptance.json" > "$TMP/result.json" || fail valid-pass
jq -e '.status=="PASS" and .accepted and .manual_acceptance_refs==["AC-001","AC-002"]' "$TMP/result.json" >/dev/null || fail pass-status
pass 'manual finalization blocked before original writes; exact manual observations validated independently'
reject() {
  jq "$1" "$TMP/acceptance.json" > "$TMP/bad.json"
  if check "$TMP/bad.json" > "$TMP/result.json" 2> "$TMP/error.log"; then fail "accepted $2"; fi
}
reject '.tree="0000000000000000000000000000000000000000"' wrong-tree
reject '.contract_sha256=("0"*64)' wrong-contract
reject '.results|=.[0:1]' missing-id
reject '.results += [.results[0]]' duplicate-id
reject '.results[1].id="AC-003"' automated-id
reject '.results[0].id="AC-999"' unknown-id
reject '.results[0].observed_by="AUTOMATED_TEST"' automatic-as-manual
reject '.results[0].evidence.sha256=("0"*64)' wrong-evidence-hash
reject '.results[0].evidence.path=".agent-work/product-evidence/../outside.txt"' traversal
reject '.results[0].status="PENDING"' pending-result
reject '.results[0]={id:"AC-001",status:"DEFERRED",decision_ref:"UD-001"}' missing-decision
reject '.results[0].evidence.path=".agent-work/product-evidence/missing.txt"' inaccessible
printf 'changed\n' >> "$WT/product.txt"
if check "$TMP/acceptance.json" >/dev/null 2>&1; then fail stale-tree; fi
printf 'manual\n' > "$WT/product.txt"
jq '.design.acceptance[0].observable="changed acceptance"' "$WT/.agent-work/feature-contract.json" > "$TMP/changed.json"
cp "$WT/.agent-work/feature-contract.json" "$TMP/contract.keep"
cp "$TMP/changed.json" "$WT/.agent-work/feature-contract.json"
if check "$TMP/acceptance.json" >/dev/null 2>&1; then fail stale-contract; fi
cp "$TMP/contract.keep" "$WT/.agent-work/feature-contract.json"
printf 'tampered observation\n' >> "$WT/.agent-work/product-evidence/observation.txt"
if check "$TMP/acceptance.json" >/dev/null 2>&1; then fail stale-evidence; fi
printf 'Operator observed eye tracking on real target app. AC-001 and AC-002 were exercised.\n' > "$WT/.agent-work/product-evidence/observation.txt"
# A receipt cannot make a deleted current contract look like a pre-contract legacy artifact.
jq -n --arg h "$HASH" '{canonical_sha256:$h}' > "$WT/.agent-work/contract-state.json"
mv "$WT/.agent-work/feature-contract.json" "$TMP/contract.missing"
if ctx "$WT" >/dev/null 2>&1; then fail missing-current-contract; fi
mv "$TMP/contract.missing" "$WT/.agent-work/feature-contract.json"
rm "$WT/.agent-work/contract-state.json"
ln -s "$WT/.agent-work/product-evidence" "$WT/.agent-work/product-evidence/alias"
reject '.results[0].evidence.path=".agent-work/product-evidence/alias/observation.txt"' symlink-directory
rm "$WT/.agent-work/product-evidence/alias"
sed 's/"version": 1/"version": 1, "version": 1/' "$TMP/acceptance.json" > "$TMP/duplicate-key.json"
if check "$TMP/duplicate-key.json" >/dev/null 2>&1; then fail duplicate-key; fi
pass 'wrong tree/contract/evidence, missing/extra/duplicate IDs and automated-manual substitution refused'
[ "$(run --feature manual --product-acceptance "$TMP/acceptance.json")" = 1 ] || fail invalid-args
[ "$(run --feature manual --finalize --product-acceptance "$TMP/acceptance.json")" = 0 ] || fail pass-finalize
rec="$(archive manual)"
jq -e '.status=="FINALIZED" and .approval=="APPROVED" and .acceptance==null and .product_acceptance.status=="PASS" and .product_acceptance.accepted' "$rec" >/dev/null || fail finalized-pass
[ -f "$(dirname "$rec")/agent-work/product-evidence/observation.txt" ] || fail archived-evidence
[ "$(run --feature manual --finalize)" = 0 ] || fail pass-retry
pass 'real finalize records product PASS separately and preserves observation evidence in archive'
new mixed
jq -n '{feature_id:"mixed",design:{acceptance:[{id:"AC-001",mode:"MANUAL"},{id:"AC-002",mode:"MANUAL"}]}}' > "$WT/.agent-work/feature-contract.json"
mark_done "$WT"; mkdir -p "$WT/.agent-work/product-evidence"
printf 'observed target behavior\n' > "$WT/.agent-work/product-evidence/check.txt"
TREE="$(tree "$WT")"; HASH="$(sha "$WT/.agent-work/feature-contract.json")"
jq -n --arg t "$TREE" --arg c "$HASH" --arg e "$(sha "$WT/.agent-work/product-evidence/check.txt")" '
  {version:1,feature_id:"mixed",tree:$t,contract_sha256:$c,
   results:[{id:"AC-001",status:"PASS",observed_by:"USER",summary:"User checked target behavior",evidence:{path:".agent-work/product-evidence/check.txt",sha256:$e}},
            {id:"AC-002",status:"DEFERRED",decision_ref:"UD-001"}],
   decisions:[{type:"USER_DECISION",id:"UD-001",scope:"impl",question:"Defer AC-002 target-device validation while applying this implementation?",answer:"Yes, defer AC-002; do not mark it passed.",
     source:{kind:"USER_MESSAGE",reference:"chat-message-fixture-001"},recorded_at:"2027-01-01T00:00:00Z",
     product_acceptance:{status:"DEFERRED",tree:$t,contract_sha256:$c,acceptance_refs:["AC-002"]}}]}' > "$TMP/acceptance.json"
check "$TMP/acceptance.json" > "$TMP/result.json" || fail mixed-valid
jq -e '.status=="DEFERRED" and (.accepted|not) and .results[0].status=="PASS" and .results[1].status=="DEFERRED"' "$TMP/result.json" >/dev/null || fail mixed-truth
reject 'del(.decisions[0].product_acceptance)' generic-finalize-approval
reject '.decisions[0].product_acceptance.acceptance_refs=["AC-001"]' wrong-approval-scope
reject '.decisions[0].product_acceptance.acceptance_refs=["AC-002","AC-999"]' extra-approval-id
reject '.decisions[0].source.kind="AGENT_ASSUMPTION"' agent-self-approval
reject 'del(.decisions[0].source.reference)' missing-source
reject '.decisions += [.decisions[0]]' duplicate-decision
reject '.decisions += [(.decisions[0]|.id="UD-002")]' unreferenced-decision
reject '.decisions[0].product_acceptance.tree=("0"*40)' stale-decision-tree
reject '.decisions[0].product_acceptance.contract_sha256=("0"*64)' stale-decision-contract
# One explicitly scoped user answer may defer the whole batch; do not ask per AC.
jq '.results|=map({id,status:"DEFERRED",decision_ref:"UD-001"}) | .decisions[0].product_acceptance.acceptance_refs=["AC-001","AC-002"]' "$TMP/acceptance.json" > "$TMP/batch.json"
check "$TMP/batch.json" > "$TMP/result.json" || fail batch-defer
jq -e '.status=="DEFERRED" and (.accepted|not) and (.decisions|length)==1' "$TMP/result.json" >/dev/null || fail batch-status
# Applied-unapproved reporting must not conflate reviewer override with product approval.
mkdir -p "$TMP/applied/agent-work"
cp -R "$WT/.agent-work/product-evidence" "$TMP/applied/agent-work/"
cp "$WT/.agent-work/feature-contract.json" "$TMP/applied/agent-work/"
check "$TMP/acceptance.json" | jq '{product_acceptance:.}' > "$TMP/applied/finalize.json"
jq -n --arg rec "$TMP/applied/finalize.json" '{apply_status:"APPLIED_UNAPPROVED",apply_record:$rec,review_status:"NOT_APPROVED",user_acceptance:"ACCEPT_CURRENT",verification:{status:"PASS"},unresolved_issues:[]}' > "$WT/.agent-work/user-acceptance.json"
jq '.status="USER_ACCEPTED_UNAPPROVED"' "$WT/.agent-work/run-state.json" > "$TMP/unapproved-state.json"
cp "$TMP/unapproved-state.json" "$WT/.agent-work/run-state.json"
report > "$TMP/report.log" || fail applied-report
jq -e '.status=="USER_ACCEPTED_UNAPPROVED" and .outcome.review_status=="NOT_APPROVED" and .outcome.user_acceptance=="ACCEPT_CURRENT" and .outcome.product_acceptance.status=="DEFERRED" and (.outcome.product_acceptance.accepted|not)' "$WT/.agent-work/post-run-report.json" >/dev/null || fail applied-report-separation
mv "$WT/.agent-work/product-evidence/check.txt" "$TMP/live-evidence"
report > "$TMP/report.log" || fail archive-report
jq -e '.outcome.product_acceptance.status=="DEFERRED"' "$WT/.agent-work/post-run-report.json" >/dev/null || fail archive-evidence-not-authoritative
mv "$TMP/live-evidence" "$WT/.agent-work/product-evidence/check.txt"
printf 'corrupt archive evidence\n' >> "$TMP/applied/agent-work/product-evidence/check.txt"
report > "$TMP/report.log" || fail invalid-archive-report
jq -e '.outcome.product_acceptance.status=="INVALID"' "$WT/.agent-work/post-run-report.json" >/dev/null || fail invalid-archive-report-status
cp "$WT/.agent-work/product-evidence/check.txt" "$TMP/applied/agent-work/product-evidence/check.txt"
printf 'new code\n' >> "$WT/product.txt"
report > "$TMP/report.log" || fail stale-applied-report
jq -e '.outcome.product_acceptance.status=="INVALID" and (.outcome.product_acceptance.accepted|not)' "$WT/.agent-work/post-run-report.json" >/dev/null || fail stale-applied-report-status
printf 'mixed\n' > "$WT/product.txt"
mark_done "$WT"; rm "$WT/.agent-work/user-acceptance.json"
[ "$(run --feature mixed --finalize --product-acceptance "$TMP/acceptance.json")" = 0 ] || fail mixed-finalize
jq -e '.status=="FINALIZED" and .approval=="APPROVED" and .acceptance==null and .product_acceptance.status=="DEFERRED" and (.product_acceptance.accepted|not)' "$(archive mixed)" >/dev/null || fail mixed-archive
pass 'explicit scoped deferral and batch approval supported without declaring product accepted or altering reviewer override'
new automatic
jq -n '{feature_id:"automatic",design:{acceptance:[{id:"AC-001",mode:"AUTOMATED"}]}}' > "$WT/.agent-work/feature-contract.json"
mark_done "$WT"
[ "$(run --feature automatic --finalize)" = 0 ] || fail auto-finalize
jq -e '.product_acceptance.status=="NOT_REQUIRED" and .product_acceptance.accepted==false' "$(archive automatic)" >/dev/null || fail auto-status
[ ! -s "$TMP/model.log" ] || fail model-called
pass 'no manual AC remains compatible; all cases invoke zero providers'
