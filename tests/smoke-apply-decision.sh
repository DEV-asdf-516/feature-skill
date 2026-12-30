#!/usr/bin/env bash
# Apply approved gap replies through the real draft gate and remaining pipeline.
# smoke-shards: gap | resume | routed
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap-fixture.sh"

apply_answers() { : > "$MOCK_LOG"; bash "$RUN" --apply-decision "$1" > "$TMP/run.log" 2>&1; echo $?; }
if smoke_case gap; then
reset_tree
approved_note | jq '. + [(.[] | .basis_ref="" | .decision_needed="Who handles this?" | .options=["service","domain"])]' > "$MOCK_STATE/items-02.json"
[ "$(run_runner)" = 2 ] && [ "$(reason)" = UNDECIDED ] || fail "Q1: expected one open gap"
input="$(jq -er '.next_action.input' .agent-work/last-result.json)" &&
  jq -e --slurpfile s .agent-work/run-state.json --slurpfile i "$input" '
    .next_action == $s[0].next_action and .next_action.code=="ANSWER_ONCE" and .next_action.when=="after_user_answer"
    and [.next_action.questions[].key]==["02-drop#2"] and .next_action.questions[0].options==["service","domain"]
    and .next_action.event_fingerprint==$i[0].event.fingerprint
    and [$i[0].answers[].key]==["02-drop#2"] and $i[0].answers[0].answer=="<답>"' .agent-work/last-result.json >/dev/null &&
  [ "$(grep -c '^  \[COMMAND after_user_answer\].* --apply-decision ' "$TMP/run.log")" = 1 ] ||
  { tail -14 "$TMP/run.log"; fail "Q1: missing single actionable reply"; }
jq '.answers[0].answer="도메인에서\n\"직접\" 처리" | .answers[0].scope_extension=[{unit:"02-drop",paths:["cfg/approved.conf"]}]' "$input" > "$TMP/reply with space.json"
cp "$TMP/reply with space.json" "$input"
[ "$(run_runner)" = 2 ] && [ ! -s "$MOCK_LOG" ] && cmp -s "$input" "$TMP/reply with space.json" &&
  jq -e '.next_action.code=="WAIT_FOR_ANSWER" and .next_action.progress.unchanged==1' .agent-work/last-result.json >/dev/null &&
  grep -qF '[NO_PROGRESS]' "$TMP/run.log" && ! grep -qF '[QUESTION]' "$TMP/run.log" ||
  { tail -12 "$TMP/run.log"; fail "Q1: repeated wait asked again or overwrote pending answers"; }
unchanged() {
  [ ! -s "$MOCK_LOG" ] && [ ! -e .agent-work/doc-gap-scope-extension.json ] &&
    [ ! -s .agent-work/decisions.jsonl ] && [ ! -e .agent-work/contract-draft.base ] &&
    [ "$(gap .next_step)" = WAITING_USER ] && cmp -s .agent-work/feature-contract.json "$TMP/aw-base/feature-contract.json"
}
for expr in '.answers[0].scope_extension[0].paths=[".git/config"]' '.answers[0].record_ref="IMP-001"' \
    '.answers[0].answer="<답>"' '.event.fingerprint="stale"' '.answers[0].key="02-drop#1"' \
    '.answers[0].scope_extension[0].paths += ["cfg/approved.conf"]' '.answers += [.answers[0]]'; do
  jq "$expr" "$TMP/reply with space.json" > "$TMP/invalid.json" || fail "$expr"
  [ "$(apply_answers "$TMP/invalid.json")" = 3 ] && unchanged ||
    { tail -12 "$TMP/run.log"; fail "Q1: invalid input wrote files: $expr"; }
done
[ "$(apply_answers "$TMP/invalid.json")" = 3 ] && unchanged &&
  jq -e '.next_action.code=="NO_PROGRESS" and .next_action.command==null' .agent-work/last-result.json >/dev/null ||
  { tail -12 "$TMP/run.log"; fail "Q1: repeated invalid reply was attempted again"; }
printf '%s\n' 'independent draft' > .agent-work/contract-draft.toon
[ "$(apply_answers "$TMP/reply with space.json")" = 3 ] && unchanged && grep -qx 'independent draft' .agent-work/contract-draft.toon ||
  { tail -12 "$TMP/run.log"; fail "Q1: clobbered an unrelated draft"; }
mv .agent-work/contract-draft.toon "$TMP/independent"
pass "Q1: invalid or stale answer, protected path, wrong target and existing draft are non-mutating"
jq '.answers[0].answer="Wait at least 10 seconds before answering."' "$TMP/reply with space.json" > "$TMP/conflict.json"
[ "$(apply_answers "$TMP/conflict.json")" = 3 ] && [ "$(reason)" = DECISION_CONTRACT_CONFLICT ] &&
  unchanged && [ ! -e .agent-work/contract-draft.toon ] &&
  jq -e '.next_action.code=="RECONCILE_CONTRACT" and (.detail|contains("IMP-002"))' .agent-work/last-result.json >/dev/null ||
  { tail -12 "$TMP/run.log"; fail "Q1: incompatible worker answer or scope request was published"; }
pass "Q1: mixed citation and incompatible answer cannot publish an extension or a draft"
rc="$(apply_answers "$TMP/reply with space.json")"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] &&
  [ "$(paste -sd'|' "$MOCK_LOG")" = "worker 02-drop|test-02|reviewer APPROVE|full-test|full-lint" ] &&
  jq -se 'length==1 and .[0].link.key=="02-drop#2" and .[0].answer=="도메인에서\n\"직접\" 처리"' .agent-work/decisions.jsonl >/dev/null &&
  jq -e '.approach.decisions[-1] | .implementation_refs==["IMP-002"] and .resolved_gap_refs==["02-drop#2"] and .user_decision_refs==["UD-001"] and (.contract|contains("도메인에서\n\"직접\" 처리"))' .agent-work/feature-contract.json >/dev/null &&
  jq -e '.scope_extension.state=="APPLIED" and .scope_extension.unit_files=={"02-drop":["cfg/approved.conf"]}' .agent-work/doc-gap-resume.json >/dev/null &&
  [ ! -e .agent-work/doc-gap-scope-extension.json ] && cmp -s .agent-work/feature-scope.json .agent-work/feature-scope.lock.json &&
  grep -qF 'APPROVED_CONTRACT IMP-002.behavior' "$MOCK_STATE/worker-02.txt" &&
  grep -qF 'user decision UD-001' "$MOCK_STATE/worker-02.txt" ||
  { tail -25 "$TMP/run.log"; cat "$MOCK_LOG"; fail "Q2: mixed user answer and approved fact did not resume with scope"; }
[ "$(apply_answers "$TMP/reply with space.json")" = 3 ] && [ ! -s "$MOCK_LOG" ] && [ "$(status)" = DONE ] &&
  [ "$(jq -s length .agent-work/decisions.jsonl)" = 1 ] || fail "Q2: replay reopened DONE"
pass "Q2: one command binds exact text, one scope list and one DEC, then runs the remaining gates exactly once"

reset_tree; printf 'MIXED' > "$MOCK_STATE/review-next"
[ "$(run_runner)" = 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "Q3: review gap missing"
( source "$LOADER"; decision_record_template DOC_GAP ) | jq '.answers[0].answer="Map 사전 인덱스"' > "$TMP/review.json"
cp .agent-work/doc-gap-resume.json "$TMP/original-gap"
jq '.gaps[0].paths=["src/u02.txt"]' "$TMP/original-gap" > .agent-work/doc-gap-resume.json
[ "$(apply_answers "$TMP/review.json")" = 3 ] && [ "$(reason)" = DECISION_INPUT_INVALID ] &&
  unchanged && [ ! -e .agent-work/contract-draft.toon ] &&
  jq -e '.detail | contains("원본 리뷰")' .agent-work/last-result.json >/dev/null ||
  { tail -12 "$TMP/run.log"; fail "Q3: altered review paths redirected a decision"; }
cp "$TMP/original-gap" .agent-work/doc-gap-resume.json
jq '.answers[0].answer="Wait at least ten seconds before answering."' "$TMP/review.json" > "$TMP/conflict.json"
[ "$(apply_answers "$TMP/conflict.json")" = 3 ] && [ "$(reason)" = DECISION_CONTRACT_CONFLICT ] &&
  unchanged && [ ! -e .agent-work/contract-draft.toon ] ||
  { tail -12 "$TMP/run.log"; fail "Q3: review gap published a conflicting answer"; }
rc="$(apply_answers "$TMP/review.json")"
[ "$rc" = 0 ] && [ "$(status)" = DONE ] && [ "$(calls review-gap-worker)" = 1 ] && [ "$(calls editor)" = 0 ] &&
  [ "$(calls validator)" = 0 ] && [ "$(calls reviewer)" = 1 ] && [ "$(gap .next_step)" = RESOLVED ] &&
  jq -e '.approach.decisions[-1] | .implementation_refs==["IMP-001"] and .resolved_gap_refs==["R-01"]' .agent-work/feature-contract.json >/dev/null ||
  { tail -25 "$TMP/run.log"; cat "$MOCK_LOG"; fail "Q3: reviewer mixed decision did not resume"; }
pass "Q3: review decision and FIX_CODE resume via the review-gap worker with existing approval checks"
smoke_case_done gap; fi

if smoke_case resume; then
reset_tree; touch "$MOCK_STATE/undecided-02"
[ "$(run_runner)" = 2 ] && [ "$(reason)" = UNDECIDED ] || fail "Q4: expected a worker gap"
input="$(jq -er .next_action.input .agent-work/last-result.json)"
jq '.answers[0].answer="도메인 객체"' "$input" > "$TMP/answer.json"
recorded=0; bash "$RUN" --record-decision "$TMP/answer.json" > "$TMP/record.log" 2>&1 || recorded=$?
[ "$recorded" = 0 ] && [ "$(run_runner)" = 2 ] && [ ! -s "$MOCK_LOG" ] &&
  jq -e '.next_action.code=="APPLY_RECORDED" and .next_action.questions==[]' .agent-work/last-result.json >/dev/null ||
  { tail -10 "$TMP/run.log"; fail "Q4: recorded answers were requested again"; }
input="$(jq -er .next_action.input .agent-work/last-result.json)"
jq -e '.answers[0].answer=="도메인 객체" and (.answers[0]|has("replaces")|not)' "$input" >/dev/null &&
  [ "$(apply_answers "$input")" = 0 ] && [ "$(status)" = DONE ] && [ "$(jq -s length .agent-work/decisions.jsonl)" = 1 ] ||
  { tail -15 "$TMP/run.log"; fail "Q4: failed to synchronize the recorded answer"; }
pass "Q4: existing --record-decision answer is synchronized without duplicate input or a new UD"

reset_tree; touch "$MOCK_STATE/undecided-02"
[ "$(run_runner)" = 2 ] && [ "$(reason)" = UNDECIDED ] || fail "Q5: expected a worker gap"
input="$(jq -er .next_action.input .agent-work/last-result.json)"
jq '.answers[0].answer="승인" | .answers[0].scope_extension=[{unit:"02-drop",paths:["cfg/approved.conf"]}]' "$input" > "$TMP/answer.json"
: > "$MOCK_LOG"
# Simulate abrupt exit after ledger and scope publication, before linking the base and draft.
( ln() { if [ "$2" = .agent-work/contract-draft.base ]; then kill -9 "$$"; fi; command ln "$@"; }
  export -f ln
  bash "$RUN" --apply-decision "$TMP/answer.json" > "$TMP/kill.log" 2>&1 ) 2>/dev/null
rc=$?
[ "$rc" = 137 ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] &&
  [ -f .agent-work/doc-gap-scope-extension.json ] && [ ! -f .agent-work/contract-draft.toon ] &&
  [ "$(jq -s length .agent-work/decisions.jsonl)" = 1 ] || { tail -15 "$TMP/kill.log"; fail "Q5: interruption did not stop at the intended boundary ($rc)"; }
cp .agent-work/decisions.jsonl "$TMP/before-ledger"
jq . .agent-work/doc-gap-scope-extension.json > "$TMP/reformatted"
cp "$TMP/reformatted" .agent-work/doc-gap-scope-extension.json
[ "$(apply_answers "$TMP/answer.json")" = 0 ] && [ "$(status)" = DONE ] &&
  cmp -s "$TMP/before-ledger" .agent-work/decisions.jsonl &&
  [ "$(gap .scope_extension.state)" = APPLIED ] && [ "$(calls 'worker 02-drop')" = 1 ] ||
  { tail -15 "$TMP/run.log"; fail "Q5: interrupted answer was duplicated or lost"; }
pass "Q5: reapplying the same approved input completes interrupted publication exactly once"

reset_tree
approved_note | jq '.[0] as $a | [$a + {basis_ref:"",decision_needed:"Add settings file?"}, $a + {basis_ref:"",decision_needed:"Which layer?",options:["service","domain"]}]' > "$MOCK_STATE/items-02.json"
[ "$(run_runner)" = 2 ] && [ "$(reason)" = UNDECIDED ] || fail "Q7: no gap"
input="$(jq -er '.next_action.input' .agent-work/last-result.json)"
jq '.answers=[.answers[0]] | .answers[0] += {answer:"Approved",scope_extension:[{unit:"02-drop",paths:["cfg/approved.conf"]}]}' "$input" > "$TMP/partial.json"
jq '{version:2,gap_tag:.gaps[0].tag,gap_impl_fingerprint,unit_files:{"02-drop":["cfg/approved.conf"]}}' .agent-work/doc-gap-resume.json > .agent-work/doc-gap-scope-extension.json
: > "$MOCK_LOG"
bash "$RUN" --record-decision "$TMP/partial.json" > "$TMP/part.log" 2>&1 && [ ! -s "$MOCK_LOG" ] || { tail -5 "$TMP/part.log"; fail "Q7: record"; }
[ "$(run_runner)" = 2 ] && [ "$(reason)" = UNDECIDED ] && [ ! -s "$MOCK_LOG" ] || { tail -9 "$TMP/run.log"; fail "Q7: no waiting event"; }
input="$(jq -er '.next_action.input' .agent-work/last-result.json)"
jq -e '[.answers[].key]==["02-drop#2"]' "$input" >/dev/null || fail "Q7: wrong remaining keys"
jq '.answers[0].answer="domain"' "$input" > "$TMP/last.json"
# The first approval is already in the journal. A changed request cannot inherit it.
request=.agent-work/doc-gap-scope-extension.json
cp "$request" "$TMP/prior-scope"
cp .agent-work/decisions.jsonl "$TMP/prior-record"
jq '.unit_files["02-drop"]=["cfg/unapproved.conf"]' "$TMP/prior-scope" > "$request"
[ "$(apply_answers "$TMP/last.json")" = 3 ] && [ ! -s "$MOCK_LOG" ] && [ ! -e .agent-work/contract-draft.toon ] &&
  cmp -s "$TMP/prior-record" .agent-work/decisions.jsonl && [ "$(gap .next_step)" = WAITING_USER ] ||
  fail "Q7: invalid request inherited the previous approval"
cp "$TMP/prior-scope" "$request"
[ "$(apply_answers "$TMP/last.json")" = 0 ] && [ "$(status)" = DONE ] && [ "$(calls 'worker 02-drop')" = 1 ] &&
  jq -se 'length==2 and [.[].id]==["UD-001","UD-002"]' .agent-work/decisions.jsonl >/dev/null &&
  jq -e '.scope_extension.state=="APPLIED" and .scope_extension.unit_files=={"02-drop":["cfg/approved.conf"]}' .agent-work/doc-gap-resume.json >/dev/null ||
  { tail -8 "$TMP/run.log"; fail "Q7: did not resume from existing approval"; }
pass "Q7: submit only the outstanding key, retain the original approval"
smoke_case_done resume; fi

if smoke_case routed; then
# Real command round trip from the origin, including nondefault routing and quote-sensitive paths.
reset_tree
route_id=reply-routing
wt="$(cd "$TMP" && pwd -P)/한글 & answer's work tree"
route=(--feature "$route_id" --branch "feature/$route_id" --worktree "$wt")
route_run() {
  local want="$1" rc=0
  bash "$RUN" "${route[@]}" > "$TMP/route.log" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || { tail -12 "$TMP/route.log"; fail "Q6: expected exit $want, received $rc"; }
}
specs=("01-intake:src/u01.txt:$TMP/bin/test-unit" "02-drop:src/u02.txt:$TMP/bin/test-unit")
route_run 3
contract_fixture_design "$wt" "$route_id" "${specs[@]}" || fail "Q6 design"
route_run 3
contract_fixture_impl "$wt" "$route_id" "${specs[@]}" || fail "Q6 implementation"
touch "$MOCK_STATE/undecided-02"
route_run 2
last="$wt/.agent-work/last-result.json"
input="$(jq -er '.next_action.input' "$last")"
cmd="$(jq -er '.next_action.command' "$last")"
[ "$(jq -er '.next_action.cwd' "$last")" = "$(pwd -P)" ] &&
  grep -Fxq "  cwd: $(jq -c '.next_action.cwd' "$last")" "$TMP/route.log" || fail "Q6: missing launch directory for routed command"
[ "$input" = "$wt/.agent-work/${input##*/}" ] || fail "Q6: wrong input location: $input"
python3 - "$cmd" "$(cd "$(dirname "$RUN")/.." && pwd)/scripts/feature-run.sh" "${route[@]}" --apply-decision "$input" <<'PY' || fail "Q6: command did not round-trip: $cmd"
import shlex, sys
assert shlex.split(sys.argv[1]) == ["bash", *sys.argv[2:]]
PY
jq '.answers[0].answer="도메인 객체"' "$input" > "$input.new" && mv "$input.new" "$input" || fail "Q6 answer"
: > "$MOCK_LOG"; route_run 2
jq -e '.next_action.code=="WAIT_FOR_ANSWER"' "$last" >/dev/null && [ ! -s "$MOCK_LOG" ] || fail "Q6: repeated routed wait"
bash -c "$cmd" > "$TMP/route.log" 2>&1 &&
  jq -e '.status=="DONE"' "$last" >/dev/null && [ "$(calls 'worker 02-drop')" = 1 ] &&
  jq -se 'length==1 and .[0].link.key=="02-drop#1"' "$wt/.agent-work/decisions.jsonl" >/dev/null &&
  [ ! -f .agent-work/decisions.jsonl ] || { tail -15 "$TMP/route.log"; fail "Q6: routed decision"; }
pass "Q6: generated command resumes the selected worktree only, preserving branch and quoted path"
smoke_case_done routed; fi

rm -rf "$TMP"
echo "smoke-apply-decision: 전부 통과"
