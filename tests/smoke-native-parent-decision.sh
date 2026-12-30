#!/usr/bin/env bash
# Real native request/dispatch/capture fixture: late parent answer must not
# invalidate the earlier unrelated worker; next dispatch waits for exact plan.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1
reset_tree
run; expect_req 01-intake worker NEW parent-before
id1="$(req_get .request_id)"
reg="$TMP/parent-register.json"; ans="$TMP/parent-answer.json"; plan="$TMP/parent-plan.json"
event=.agent-work/parent-decision/event.json
record_parent() { bash "$RUN" --record-decision "$1" > "$TMP/parent.log" 2>&1; }
register_parent() {
  jq -n --arg fid "$FID" '{version:1,feature_id:$fid,event:{kind:"PARENT_QUESTION"},operation:"register",scope:"impl",question:"Which policy for unit 02?",options:["a","b"]}' > "$reg"
  record_parent "$reg" || { cat "$TMP/parent.log"; fail "register parent"; }
  jq --arg fp "$(jq -r .fingerprint "$event")" '.event.fingerprint=$fp | .operation="answer" | del(.scope,.question,.options) | .answer="Policy b."' "$reg" > "$ans"
}
register_parent
# Already told about a PREPARED request. Hook must refuse a late dispatch.
if sim_agent "$DONE_JSON" > "$TMP/denied.log" 2>&1; then fail "PREPARED dispatch allowed during question"; fi
[ "$(req_get .state)" = PREPARED ] && [ "$(req_get .request_id)" = "$id1" ] || fail "blocked dispatch changed request state"
run; [ "$RC" = 2 ] && [ "$(reason)" = PARENT_DECISION_PENDING ] || fail "runner offered blocked dispatch"
jq '.operation="cancel" | del(.answer)' "$ans" > "$TMP/cancel.json"
record_parent "$TMP/cancel.json" || fail "cancel"
run; expect_req 01-intake worker NEW "same request after cancellation"
[ "$(req_get .request_id)" = "$id1" ] || fail "request replaced"
late_answer() {
  # At the actual DISPATCHED transition, before capture/consumption.
  [ "$(req_get .state)" = DISPATCHED ] || fail "not dispatched"
  local before
  before="$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json "$(req_file)" "$ND/pending.json")"
  register_parent
  record_parent "$ans" || fail "late answer"
  [ ! -s .agent-work/decisions.jsonl ] &&
    [ "$before" = "$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json "$(req_file)" "$ND/pending.json")" ] ||
    fail "late answer changed native binding"
}
SIM_SIDE='echo "worker 01" >> src/u01.txt; late_answer' sim_agent "$DONE_JSON" || fail "native result capture"
[ "$(req_get .state)" = RESULT_READY ] || fail "result not captured"
run
[ "$RC" = 2 ] && [ "$(reason)" = PARENT_DECISION_PENDING ] &&
  [ -f .agent-work/units/01-intake/done.json ] && [ ! -e "$ND/pending.json" ] &&
  [ "$(req_count)" = 1 ] && [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] ||
  fail "original unit should complete exactly once before next dispatch"
done_sha="$(sha256sum .agent-work/units/01-intake/done.json)"
jq '.operation="plan" | del(.answer)' "$ans" > "$plan"
rc=0; record_parent "$plan" || rc=$?
[ "$rc" = 3 ] || fail "staged draft expected"
d=.agent-work/parent-decision
FC="$PROJECT_SRC/.claude/skills/feature/bin/feature-contract"
"$FC" decode "$d/draft.toon" | jq '.implementation.points[1].behavior += " Policy b." | .implementation.points[1].user_decision_refs=["UD-001"]' > "$TMP/proposal.json"
"$FC" encode "$TMP/proposal.json" > "$d/draft.toon"
record_parent "$plan" || { cat "$TMP/parent.log"; fail "impact plan"; }
pid="$(jq -r .plan_id "$event")"
jq -e '.verdict=="APPROVAL_REQUIRED" and (.effects.units_rerun | index("01-intake")|not)' ".agent-work/contract-change/plans/$pid.json" >/dev/null ||
  fail "unrelated completed unit was invalidated in plan"
printf '%s\n' "$pid" > .claude/ALLOW_CONTRACT_CHANGE
rc=0; FEATURE_CONTRACT_CHANGE_FAULT=after-parent-approval bash "$RUN" --contract-change-apply "$pid" > "$TMP/approve.log" 2>&1 || rc=$?
[ "$rc" = 97 ] && [ ! -f .claude/ALLOW_CONTRACT_CHANGE ] || fail "fault after approval receipt did not fire"
# Same approved plan, no newly written approval flag. Recovery uses receipt.
run
[ "$RC" = 0 ] && [ "$(jq -r .state "$event")" = APPLIED ] && [ "$done_sha" = "$(sha256sum .agent-work/units/01-intake/done.json)" ] ||
  fail "same-plan recovery failed or modified complete unit"
run; expect_req 02-drop worker RESUME "next unaffected work"
[ "$(req_count)" = 2 ] && [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 1 ] && [ "$done_sha" = "$(sha256sum .agent-work/units/01-intake/done.json)" ] ||
  fail "unit 01 repeated or altered"
pass "PREPARED denied, DISPATCHED answer staged, RESULT_READY accepted, unit 01 preserved through exact approved plan and receipt recovery"
