#!/usr/bin/env bash
# The approved-contract path never forges user decisions.
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap-fixture.sh"

check_note() { # jq edits, expected number of matches
  jq -nc --argjson note "$(approved_note)" '{
    origin:"worker", unit_id:"02-drop", gaps:[$note[0]+{link_kind:"WORKER_GAP",question:"Already required.",basis_ref:"DEC-002.contract"}]
  }' | jq "$1" | jq -ce --slurpfile contract "$TMP/evidence.json" -f "$SKILL_SRC/scripts/lib/state/doc-gap/evidence.jq" |
    jq -e --argjson n "$2" '[.gaps[] | select(.resolution.source=="APPROVED_CONTRACT")]|length==$n' >/dev/null ||
    fail "P0: unexpected resolution for $1"
}
jq '.approach.decisions[1] += {mode:"REQUIRED",category:"USER_OR_CONVENTION",contract:"Already required.",
  change_refs:[{implementation_ref:"IMP-002",path:"src/u02.txt"}]}' .agent-work/feature-contract.json > "$TMP/evidence.json"
check_note . 1
check_note '.gaps[0].question += " "' 0
check_note '.gaps[0].kind="USER_DECISION"' 0
check_note '.gaps[0].paths+=["src/u01.txt"]' 0
check_note '.origin="review"' 0
jq '.approach.decisions[1].change_refs=[]' "$TMP/evidence.json" > "$TMP/without"; mv "$TMP/without" "$TMP/evidence.json"
check_note . 0
pass "P0: a REQUIRED citation requires full exact text, change references and a direct unit owner"

reset_tree; approved_note > "$MOCK_STATE/items-02.json"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] && [ "$(gap .next_step)" = RESOLVED ] && [ "$(calls 'worker 02-drop')" = 2 ] &&
  [ "$(calls 'worker 01-intake')" = 1 ] && [ "$(calls test-02)" = 1 ] && [ "$(calls reviewer)" = 1 ] &&
  [ ! -s .agent-work/decisions.jsonl ] && cmp -s .agent-work/feature-contract.json "$TMP/aw-base/feature-contract.json" &&
  grep -qF 'APPROVED_CONTRACT IMP-002.behavior' "$MOCK_STATE/worker-02.txt" &&
  jq -e '.[0].resolution.ref == "IMP-002.behavior" and (.[0] | has("decision") | not)' .agent-work/units/02-drop/resolved-gaps.json >/dev/null ||
  { tail -25 "$TMP/run.log"; cat "$MOCK_LOG"; fail "P1: approved fact did not reach the same unit without a user decision"; }
no_reconsensus P1
pass "P1: exact unit fact → existing checkpoint → same worker, tests and review, no synthetic decision"

reset_tree
approved_note | jq '.[0] as $a | . + [($a|.kind="USER_DECISION"), ($a|.paths=["src/u01.txt"]),
  ($a|.options=["choose"]), ($a|.decision_needed="Different"), ($a|.basis_ref="DEC-002.contract"),
  ($a|del(.basis_ref))]' > "$MOCK_STATE/items-02.json"
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(calls 'worker 02-drop')" = 1 ] &&
  jq -e '[.gaps[]|select(.resolution)|.key] == ["02-drop#1"]' .agent-work/doc-gap-resume.json >/dev/null &&
  ( source "$LOADER" && decision_record_template DOC_GAP ) | jq -e '[.answers[].key]==["02-drop#2","02-drop#3","02-drop#4","02-drop#5","02-drop#6","02-drop#7"]' >/dev/null ||
  { tail -12 "$TMP/run.log"; fail "P2: wrong unanswered set"; }
jq '.gaps[0].resolution.text = "invented"' .agent-work/doc-gap-resume.json > "$TMP/bad.json" && mv "$TMP/bad.json" .agent-work/doc-gap-resume.json
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] || fail "P2: tampered citation authorized"
pass "P2: policies, ambiguous or unverified evidence stay open, altered citation stops before worker"

reset_tree; approved_note > "$MOCK_STATE/items-02.json"; touch "$MOCK_STATE/repeat"
rc="$(run_runner)"
[ "$rc" = 2 ] && [ "$(reason)" = RESOLVED_GAP_REPEATED ] && [ "$(calls 'worker 02-drop')" = 2 ] &&
  [ ! -s .agent-work/decisions.jsonl ] && [ ! -f .agent-work/units/02-drop/done.json ] ||
  { tail -12 "$TMP/run.log"; fail "P3: repeated citation bypassed the existing repeat check"; }
pass "P3: returning the same approved fact cannot start an automatic loop"

rm -rf "$TMP"
echo "smoke-doc-gap-evidence: 전부 통과"
