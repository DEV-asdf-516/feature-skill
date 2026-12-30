#!/usr/bin/env bash
# Parent decisions never change the active journal while a native result is pending.
source "$(dirname "${BASH_SOURCE[0]}")/user-escalation-fixture.sh"
mkdir -p tests && printf '%s\n' '#!/usr/bin/env bash' 'echo test-01 >> "$MOCK_LOG"' > tests/u01.sh
fresh
reg="$TMP/register.json"; ans="$TMP/answer.json"; plan="$TMP/plan.json"
jq -n '{version:1,feature_id:"smoke-esc",event:{kind:"PARENT_QUESTION"},operation:"register",scope:"impl",question:"Which export policy?",options:["a","b"]}' > "$reg"
record() { : > "$MOCK_LOG"; bash "$RUN" --record-decision "$1" > "$TMP/parent.log" 2>&1; echo $?; }
d=.agent-work/parent-decision
before="$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json)"
[ "$(record "$reg")" = 0 ] || { cat "$TMP/parent.log"; fail register; }
[ "$(record "$reg")" = 0 ] || fail "idempotent register"
fp="$(jq -r .fingerprint "$d/event.json")"
[ "$(run_runner)" = 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = PARENT_DECISION_PENDING ] || { tail -15 "$TMP/run.log"; fail "no new role dispatch"; }
no_models pending-question
jq -n --arg fp "$fp" '{version:1,feature_id:"smoke-esc",event:{kind:"PARENT_QUESTION",fingerprint:$fp},operation:"answer",answer:"Policy b."}' > "$ans"
[ "$(record "$ans")" = 0 ] && [ "$(record "$ans")" = 0 ] || { cat "$TMP/parent.log"; fail answer; }
[ ! -s .agent-work/decisions.jsonl ] && [ "$before" = "$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json)" ] || fail "staged answer mutated authority"
jq '.operation="plan" | del(.answer)' "$ans" > "$plan"
[ "$(record "$plan")" = 3 ] && [ -f "$d/draft.toon" ] && [ -f "$d/journal.jsonl" ] || { cat "$TMP/parent.log"; fail "draft not staged"; }
[ ! -s .agent-work/decisions.jsonl ] || fail "candidate journal published before plan"
FC decode "$d/draft.toon" | jq '.implementation.points[0].behavior += " Policy b." | .implementation.points[0].user_decision_refs=["UD-001"]' > "$TMP/draft.json"
FC encode "$TMP/draft.json" > "$d/draft.toon"
[ "$(record "$plan")" = 0 ] || { cat "$TMP/parent.log"; fail "safe plan"; }
[ "$(jq -r .state "$d/event.json")" = PUBLISHING ] && [ "$(jq -r .answer .agent-work/decisions.jsonl)" = "Policy b." ] || fail "safe plan not prepared"
rc="$(run_runner)"
[ "$rc" = 0 ] && [ "$(jq -r .state "$d/event.json")" = APPLIED ] || { tail -25 "$TMP/run.log"; fail "safe plan not applied ($rc)"; }
pass "parent decision registered before dispatch; staged answer; linked safe candidate; normal gates apply"
# The four native states: question/answer registration cannot publish live
# journal bytes or modify the request. Only PREPARED can be planned with the
# existing explicit DISCARD_PREPARED_REQUEST action; no implicit abandon.
fake_request() {
  local n="$PWD/.agent-work/native-agent" tree
  mkdir -p "$n/requests"
  tree="$(cfg snapshot_worktree_tree)"
  jq -n --arg st "$1" --arg pre "$tree" --arg r "$n/requests/parent-smoke.json"     '{version:1,request_id:"parent-smoke",state:$st,role:"WORKER",backend:"claude_native",slot:"WORKER|unit|01-intake",request_path:$r,pre_tree:$pre}' > "$n/requests/parent-smoke.json"
  jq -n --arg r "$n/requests/parent-smoke.json" '{version:1,request_id:"parent-smoke",request_path:$r,slot:"WORKER|unit|01-intake",role:"WORKER"}' > "$n/pending.json"
}
for st in PREPARED DISPATCHING DISPATCHED RESULT_READY; do
  fresh; fake_request "$st"
  n=.agent-work/native-agent
  before="$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json "$n/pending.json" "$n/requests/parent-smoke.json")"
  [ "$(record "$reg")" = 0 ] || { cat "$TMP/parent.log"; fail "$st register"; }
  fp="$(jq -r .fingerprint "$d/event.json")"
  jq --arg fp "$fp" '.event.fingerprint=$fp' "$ans" > "$TMP/current-answer.json"
  [ "$(record "$TMP/current-answer.json")" = 0 ] || { cat "$TMP/parent.log"; fail "$st answer"; }
  jq '.operation="plan" | del(.answer)' "$TMP/current-answer.json" > "$plan"
  rc="$(record "$plan")"
  [ "$rc" = 3 ] && [ ! -s .agent-work/decisions.jsonl ] &&
    [ "$before" = "$(sha256sum .agent-work/feature-contract.json .agent-work/contract-state.json "$n/pending.json" "$n/requests/parent-smoke.json")" ] ||
    { cat "$TMP/parent.log"; fail "$st changed authoritative inputs"; }
  no_models "$st answer/planning"
  if [ "$st" = PREPARED ]; then
    [ -f "$d/draft.toon" ] || fail "PREPARED staged draft missing"
    FC decode "$d/draft.toon" | jq '.implementation.points[0].behavior += " Policy b." | .implementation.points[0].user_decision_refs=["UD-001"]' > "$TMP/draft.json"
    FC encode "$TMP/draft.json" > "$d/draft.toon"
    [ "$(record "$plan")" = 0 ] || { cat "$TMP/parent.log"; fail "PREPARED plan"; }
    pid="$(jq -r .plan_id "$d/event.json")"
    jq -e '.verdict=="APPROVAL_REQUIRED" and any(.actions[]; .action=="DISCARD_PREPARED_REQUEST")' ".agent-work/contract-change/plans/$pid.json" >/dev/null ||
      fail "PREPARED plan did not use existing explicit discard gate"
    [ ! -s .agent-work/decisions.jsonl ] || fail "PREPARED plan published before approval"
    rc=0; bash "$RUN" --contract-change-apply "$pid" > "$TMP/approval.log" 2>&1 || rc=$?
    [ "$rc" = 2 ] && [ ! -s .agent-work/decisions.jsonl ] || { tail -15 "$TMP/approval.log"; fail "unapproved plan mutated authority"; }
    printf '%s\n' "$pid" > .claude/ALLOW_CONTRACT_CHANGE
    rc=0; bash "$RUN" --contract-change-apply "$pid" > "$TMP/approval.log" 2>&1 || rc=$?
    [ "$rc" = 0 ] && [ "$(jq -r .state "$d/event.json")" = APPLIED ] &&
      [ "$(jq -r .state "$n/requests/parent-smoke.json")" = ABANDONED ] || { tail -20 "$TMP/approval.log"; fail "approved PREPARED plan failed ($rc)"; }
  else
    grep -q 'native 요청이 남았다' "$TMP/parent.log" || fail "$st: no explicit pending-result stop"
  fi
  pass "$st: raw answer isolated; native binding and current authority unchanged until existing approval"
done
rm -rf "$TMP"
