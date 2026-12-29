#!/usr/bin/env bash
# A worker gap during an approved recovery uses the same evidence and answer flow.
source "$(dirname "$0")/chain-recovery-lineage-fixture.sh"
chain_feature
keep activated

note='{"kind":"DOC_GAP","location":"src/a.txt:L1","paths":["src/a.txt"],"decision_needed":"Answers within one second.","options":[],"basis_ref":"IMP-001.behavior"}'
printf '[%s]\n' "$note" > "$MOCK_STATE/gap-01-core.json"
run
[ "$RC" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] &&
  [ "$(calls 'worker 01-core')" = 2 ] && [ "$(calls validator)" = 0 ] &&
  [ ! -s "$AW/decisions.jsonl" ] && grep -qF 'APPROVED_CONTRACT IMP-001.behavior' "$MOCK_STATE/prompt-01-core.txt" &&
  jq -e --arg k "$KID" '.recovery_id==$k' "$AW/units/01-core/done.json" >/dev/null ||
  fail "approved note lost the recovery binding"
pass "recovery uses an approved unit fact without a fabricated answer"

restore activated
jq -nc --argjson note "$note" '[$note, {kind:"DOC_GAP",location:"src/a.txt",paths:["src/a.txt"],
  decision_needed:"Apply the approved registration?",options:["yes","no"],basis_ref:""}]' > "$MOCK_STATE/gap-01-core.json"
run; stopped "mixed recovery gap" UNDECIDED
[ "$(calls 'worker 01-core')" = 1 ] || fail "unexpected worker before user reply"
input="$(jq -er '.next_action.input' "$AW/last-result.json")" || fail "missing decision input"
jq -e '[.answers[].key]==["01-core#2"]' "$input" >/dev/null &&
  jq -e '.next_action.approved_notes==[{key:"01-core#1",ref:"IMP-001.behavior"}]' "$AW/last-result.json" >/dev/null ||
  fail "the citation was treated as another question"
jq '.answers[0].answer="yes" | .answers[0].scope_extension=[{unit:"01-core",paths:["src/registration.txt"]}]' "$input" > "$TMP/reply.json"
run --apply-decision "$TMP/reply.json"
[ "$RC" = 0 ] && [ "$(jq -r .status "$AW/run-state.json")" = DONE ] &&
  [ "$(calls 'worker 01-core')" = 1 ] && [ "$(calls validator)" = 0 ] &&
  jq -se 'length==1 and .[0].link.key=="01-core#2"' "$AW/decisions.jsonl" >/dev/null &&
  jq -e '.scope_extension.state=="APPLIED"' "$AW/doc-gap-resume.json" >/dev/null &&
  jq -e --arg k "$KID" '.recovery_id==$k' "$AW/units/01-core/done.json" >/dev/null &&
  [ ! -e "$AW/recovery/active.json" ] || fail "linked answer or exact scope failed in active recovery"
pass "one user reply and its scope stay bound to the approved recovery"

# A normal G1 receipt is the only allowed difference in the frozen metadata.
(
  SKILL_DIR="$PWD/.claude/skills/feature"
  source "$SKILL_DIR/scripts/lib/bootstrap.sh"
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  witness="$DIR/gap-$(doc_gap_field .event_id).json"
  frozen="$(jq -ceS 'del(.journal,.canonical_sha256,.updated_at,.pending)' "$TMP/states/activated/$AW/contract-state.json")"
  [ "$(chain_recovery_gap_frozen_state "$witness")" = "$frozen" ] || exit 1
  for edit in '.last_accept.role="DESIGNER"' '.last_accept.new_sha="other"' '.last_accept.base_sha="other"' \
      '.last_accept.checkpoint_sha256="unexpected"' '.extra=true'; do
    jq "$edit" "$CONTRACT_STATE" > "$TMP/wrong-state"
    changed="$(CONTRACT_STATE="$TMP/wrong-state" chain_recovery_gap_frozen_state "$witness")" || continue
    [ "$changed" != "$frozen" ] || exit 1
  done
) || fail "unrelated receipt or metadata changed without invalidating the frozen proof"
pass "the accepted draft must link the exact gap base to the current contract"
