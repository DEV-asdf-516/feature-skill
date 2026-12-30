#!/usr/bin/env bash
# Validate a citation followed by a real answer through the native request lifecycle.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

reset_tree
run; expect_req 01-intake worker NEW "initial worker"
SIM_SIDE='echo "private title limit 100" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "initial dispatch"
agent="$SIM_LAST_AGENT"
run; expect_req 02-drop worker RESUME "second unit"
original="$(req_get .request_id)"
note="$(jq -nc --argjson result "$DONE_JSON" '$result | .status="UNDECIDED"
  | .undecided=[{kind:"DOC_GAP",location:"src/u02.txt:L1",paths:["src/u02.txt"],basis_ref:"IMP-002.behavior",decision_needed:"Answers within one second.",options:[]}]')"
sim_agent "$note" || fail "citation handback"
run; expect_req 02-drop worker RESUME "citation"
next="$(req_get .request_id)"
[ "$next" != "$original" ] && [ "$(req_get .resume_agent_id)" = "$agent" ] &&
  grep -qF 'APPROVED_CONTRACT IMP-002.behavior' "$(req_get .prompt_path)" &&
  [ ! -s .agent-work/decisions.jsonl ] && [ ! -f .agent-work/units/02-drop/done.json ] ||
  fail "did not deliver the citation to the same worker"
run; expect_req 02-drop worker RESUME "citation pending"
[ "$(req_get .request_id)" = "$next" ] && [ "$(req_count)" = 3 ] || fail "repeated pending request"
pass "native citation reuses the agent, with a distinct request and no synthetic UD"

# A prior unit owns the private rule. The consumer can inspect it without write access.
question="$(jq -c '.undecided[0] |= (.basis_ref="" | .location="src/u01.txt:L2-L2 private title limit, src/u02.txt:L1-L1 consumer"
  | .paths=["src/u01.txt","src/u02.txt"]
  | .decision_needed="The title limit is private. Allow 02-drop to expose it from src/u01.txt through src/settings.txt for IMP-002?"
  | .options=["Share the existing title limit."])' <<< "$note")"
sim_agent "$question" || fail "new question"
run
[ "$RC" = 2 ] && [ "$(reason)" = UNDECIDED ] && [ ! -e "$ND/pending.json" ] &&
  jq -e '.next_action.code=="ANSWER_ONCE" and [.next_action.questions[].key]==["02-drop#1@2"]' .agent-work/run-state.json >/dev/null &&
  jq -e '.prior_gaps[0].resolution.ref=="IMP-002.behavior" and (.gaps[0].paths | sort)==["src/u01.txt","src/u02.txt"]' .agent-work/doc-gap-resume.json >/dev/null &&
  jq -e '.units[1].scope.files==["src/u02.txt"]' .agent-work/implementation-units.lock.json >/dev/null &&
  grep -qx 'private title limit 100' src/u01.txt && [ ! -e src/settings.txt ] ||
  fail "new event failed to carry the prior note"
input="$(jq -er '.next_action.input' .agent-work/last-result.json)"
jq '.answers[0] += {answer:"Share the existing title limit.",scope_extension:[{unit:"02-drop",paths:["src/u01.txt","src/settings.txt"]}]}' "$input" > "$input.tmp" && mv "$input.tmp" "$input" || fail "fill input"
RC=0; bash "$RUN" --apply-decision "$input" > "$TMP/run.log" 2>&1 || RC=$?
expect_req 02-drop worker RESUME "answer"
[ "$(req_get .resume_agent_id)" = "$agent" ] && [ "$(req_count)" = 4 ] &&
  grep -qF 'user decision UD-001' "$(req_get .prompt_path)" &&
  sed -n 's/^\[UNIT SCOPE\] \({.*}\)$/\1/p' "$(req_get .prompt_path)" | jq -e '(.files | sort)==["src/settings.txt","src/u01.txt","src/u02.txt"]' >/dev/null &&
  jq -e '.units[0].scope.files==["src/u01.txt"] and .units[2].scope.files==["src/u03.txt"]' .agent-work/implementation-units.lock.json >/dev/null &&
  jq -se 'length==1 and .[0].link.key=="02-drop#1@2" and .[0].answer=="Share the existing title limit."' .agent-work/decisions.jsonl >/dev/null ||
  fail "answer, new scope or owner missing from native payload"
SIM_SIDE='echo "base 01" > src/u01.txt; echo "use title limit" >> src/u01.txt; echo "use title limit" >> src/u02.txt; echo "title limit 100" > src/settings.txt' sim_agent "$DONE_JSON" || fail "second unit acceptance"
run; expect_req 03-reassign worker RESUME "remaining unit"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "last unit"
run
[ "$RC" = 0 ] && [ "$(status)" = DONE ] && [ "$(req_count)" = 5 ] &&
  [ "$(grep -h 'limit 100' src/*.txt)" = "title limit 100" ] &&
  grep -qx 'use title limit' src/u01.txt && grep -qx 'use title limit' src/u02.txt &&
  [ "$(grep -c '^test-' "$MOCK_LOG")" = 3 ] && [ "$(grep -c '^full-test$' "$MOCK_LOG")" = 1 ] &&
  ! grep -q '^claude\|codex WORKER\|^codex validator' "$CLI_LOG" ||
  fail "native reply skipped validation or repeated prior work"
pass "one approved answer resumes native work through the original scope, review and final checks"
