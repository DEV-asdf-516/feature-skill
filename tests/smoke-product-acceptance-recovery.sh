#!/usr/bin/env bash
# Product receipt authority across real finalize interruption seams, no model calls.
set -eu
unset CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR NTFY_TOPIC NTFY_TOKEN
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/config-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-product-recovery.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"; SRC="$TMP/proj"
trap 'rc=$?; if [ "$rc" != 0 ]; then echo "fixture retained: $TMP"; else rm -rf "$TMP"; fi' EXIT
mkdir -p "$SRC/.claude/skills" "$SRC/.claude/hooks" "$SRC/.codex/hooks"
cp -R "$ROOT/.claude/skills/feature" "$SRC/.claude/skills/feature"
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
cd "$SRC"
git init -q -b main
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
printf 'base\n' > product.txt; printf 'base\n' > other.txt
git add -A; git -c user.email=test@test -c user.name=test commit -qm base
fail() { echo "[FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -30 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[PASS] $*"; }
run() { local rc=0; bash "$RUN" "$@" > "$TMP/run.log" 2>&1 || rc=$?; echo "$rc"; }
interrupted() { local rc=0; FEATURE_FINALIZE_DEBUG_AT="$2" FEATURE_FINALIZE_DEBUG_HOOK='kill -KILL $$' bash "$RUN" --feature "$1" --finalize "${@:3}" > "$TMP/run.log" 2>&1 || rc=$?; echo "$rc"; }
mark_done() {
  (cd "$WT"; source "$LOADER"; compute_approval_fingerprint > .agent-work/approved.fingerprint)
  jq -n '{version:1,stage:"done",status:"DONE",reason:null,detail:"fixture",test_retries:0,stale_count:0,updated_at:"",history:[]}' > "$WT/.agent-work/run-state.json"
}
tree() { (cd "$1"; source "$LOADER"; snapshot_worktree_tree); }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
record() { find "$SRC/.agent-work/archive/worktree/$1" -name finalize.json | sort | tail -1; }
count() { find "$SRC/.agent-work/archive/worktree/$1" -name finalize.json | wc -l | tr -d ' '; }
new() {
  [ "$(run --feature "$1")" = 3 ] || fail bootstrap
  WT="$TMP/proj-feature-$1"; printf '%s\n' "$1" > "$WT/product.txt"
  if [ "${2:-manual}" = manual ]; then
    jq -n --arg id "$1" '{schema_version:2,feature_id:$id,design:{acceptance:[{id:"AC-001",mode:"MANUAL"}]}}' > "$WT/.agent-work/feature-contract.json"
    HASH="$(sha "$WT/.agent-work/feature-contract.json")"
    jq -n --arg h "$HASH" '{canonical_sha256:$h}' > "$WT/.agent-work/contract-state.json"
    mkdir -p "$WT/.agent-work/product-evidence"
    printf 'Observed actual target behavior\n' > "$WT/.agent-work/product-evidence/observation.txt"
    TREE="$(tree "$WT")"
    jq -n --arg id "$1" --arg t "$TREE" --arg h "$HASH" --arg e "$(sha "$WT/.agent-work/product-evidence/observation.txt")" '
      {version:1,feature_id:$id,tree:$t,contract_sha256:$h,decisions:[],
        results:[{id:"AC-001",status:"PASS",observed_by:"OPERATOR",summary:"Observed actual target behavior",evidence:{path:".agent-work/product-evidence/observation.txt",sha256:$e}}]}' > "$TMP/receipt.json"
    jq '. as $r | .results=[{id:"AC-001",status:"DEFERRED",decision_ref:"UD-001"}]
      | .decisions=[{type:"USER_DECISION",id:"UD-001",scope:"impl",question:"Defer AC-001 observation?",answer:"Yes, defer AC-001.",recorded_at:"2027-01-01T00:00:00Z",
        source:{kind:"USER_MESSAGE",reference:"fixture-user-confirmation"},product_acceptance:{status:"DEFERRED",tree:$r.tree,contract_sha256:$r.contract_sha256,acceptance_refs:["AC-001"]}}]' "$TMP/receipt.json" > "$TMP/deferred.json"
  fi
  mark_done
}
assert_blocked() {
  [ "$(run --feature "$1" --finalize "${@:2}")" = 1 ] && grep -q PRODUCT_ACCEPTANCE_INVALID "$TMP/run.log" || fail "invalid recovery accepted: $1"
}
assert_archive() { jq -e --arg s "$2" '.status=="FINALIZED" and .product_acceptance.status==$s' "$1" >/dev/null || fail "archive result $2"; }

new applied
old_source="$(tree "$SRC")"
cp "$WT/.agent-work/feature-contract.json" "$TMP/contract"
jq '.design.acceptance[0].mode="AUTOMATED"' "$TMP/contract" > "$WT/.agent-work/feature-contract.json"
assert_blocked applied
[ "$(tree "$SRC")" = "$old_source" ] && [ ! -d "$SRC/.agent-work/archive/worktree/applied" ] || fail tampered-canonical-mutated
cp "$TMP/contract" "$WT/.agent-work/feature-contract.json"
pass 'MANUAL to AUTOMATED canonical edit cannot bypass accepted state witness'
[ "$(interrupted applied applied --product-acceptance "$TMP/receipt.json")" != 0 ] || fail crash-applied
rec="$(record applied)"
[ "$(jq -r .status "$rec")" = APPLYING ] && [ "$(cat product.txt)" = applied ] || fail wrong-applied-state
# A new valid but different receipt may not change the already-applied transaction.
cp "$rec" "$TMP/record.keep"
assert_blocked applied --product-acceptance "$TMP/deferred.json"
cmp -s "$rec" "$TMP/record.keep" || fail contradictory-input-mutated-record
# And recovery must recheck the actual archive evidence, not merely the live receipt.
evidence="$(dirname "$rec")/agent-work/product-evidence/observation.txt"
cp "$evidence" "$TMP/evidence.keep"
printf 'tampered\n' >> "$evidence"
assert_blocked applied --product-acceptance "$TMP/receipt.json"
cmp -s "$rec" "$TMP/record.keep" || fail tampered-evidence-mutated-record
cp "$TMP/evidence.keep" "$evidence"
# Even when original evidence is no longer present in the live worktree, the
# validated exact archive is sufficient. Do not ask the user again.
rm "$WT/.agent-work/product-evidence/observation.txt"
[ "$(run --feature applied --finalize)" = 0 ] || fail resume-with-archive
assert_archive "$rec" PASS
[ "$(count applied)" = 1 ] && [ ! -d "$WT" ] || fail duplicate-applied-recovery
pass 'already-applied recovery rejects changed receipt/corrupt archive and uses exact archived evidence with no resubmission'

new restart
old_source="$(tree "$SRC")"
[ "$(interrupted restart applying --product-acceptance "$TMP/deferred.json")" != 0 ] || fail crash-applying
rec="$(record restart)"
[ "$(tree "$SRC")" = "$old_source" ] && [ "$(jq -r .status "$rec")" = APPLYING ] || fail applying-before-write
# O is untouched: the old transaction can be abandoned and a new receipt used.
[ "$(run --feature restart --finalize --product-acceptance "$TMP/receipt.json")" = 0 ] || fail restart-new-receipt
[ "$(jq -r .status "$rec")" = ABANDONED ] && [ "$(count restart)" = 2 ] || fail restart-records
assert_archive "$(record restart)" PASS
pass 'unchanged original permits abandoning old deferral and starting a new PASS transaction'

new reuse
[ "$(interrupted reuse applying --product-acceptance "$TMP/receipt.json")" != 0 ] || fail crash-reuse
rec="$(record reuse)"
[ "$(run --feature reuse --finalize)" = 0 ] || fail restart-without-resubmission
[ "$(jq -r .status "$rec")" = ABANDONED ] && [ "$(count reuse)" = 2 ] || fail reuse-records
assert_archive "$(record reuse)" PASS
pass 'unchanged original may restart using unchanged archived receipt and live evidence'

new partial
printf 'second component\n' > "$WT/other.txt"
mark_done
TREE="$(tree "$WT")"
jq --arg t "$TREE" '.tree=$t' "$TMP/receipt.json" > "$TMP/partial.json"
[ "$(interrupted partial applying --product-acceptance "$TMP/partial.json")" != 0 ] || fail crash-partial
rec="$(record partial)"
# Model a crash after one path materialized, with no other edits.
cp "$WT/product.txt" "$SRC/product.txt"
rm "$WT/.agent-work/product-evidence/observation.txt"
[ "$(run --feature partial --finalize)" = 0 ] || fail partial-recovery
[ "$(cat other.txt)" = 'second component' ] && [ "$(count partial)" = 1 ] || fail partial-source
assert_archive "$rec" PASS
pass 'partially applied recovery uses archived receipt and only remaining paths'

new pre-receipt
[ "$(interrupted pre-receipt applied --product-acceptance "$TMP/receipt.json")" != 0 ] || fail crash-pre-receipt
rec="$(record pre-receipt)"; cp "$rec" "$TMP/original-record"
jq 'del(.product_acceptance)' "$TMP/original-record" > "$rec"
assert_blocked pre-receipt
assert_blocked pre-receipt --product-acceptance "$TMP/receipt.json"
[ -d "$WT" ] && [ "$(jq -r .status "$rec")" = APPLYING ] || fail historical-manual-cleaned
cp "$TMP/original-record" "$rec"
[ "$(run --feature pre-receipt --finalize)" = 0 ] || fail historical-restored
pass 'manual historical interrupted application cannot silently acquire a new receipt'

new legacy legacy
[ "$(interrupted legacy applied)" != 0 ] || fail crash-legacy
rec="$(record legacy)"
jq 'del(.product_acceptance)' "$rec" > "$TMP/legacy-record"; cp "$TMP/legacy-record" "$rec"
[ "$(run --feature legacy --finalize)" = 0 ] || fail legacy-recovery
assert_archive "$rec" LEGACY_UNVERIFIED
[ ! -s "$TMP/model.log" ] || fail provider-called
pass 'legacy interrupted application with no manual contract remains unverified and recoverable'
