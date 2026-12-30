#!/usr/bin/env bash
# Apply a full set of approved consensus answers, keeping the original BLOCK.
source "$(dirname "${BASH_SOURCE[0]}")/user-escalation-fixture.sh"

mkdir -p tests && printf '%s\n' '#!/usr/bin/env bash' 'echo test-01 >> "$MOCK_LOG"' > tests/u01.sh

# A validator can offer a choice which would reverse the current policy.
fresh
printf '%s\n' 'base 02' > src/u02.txt
contract_fixture_impl "$TMP/repo" smoke-esc "01-intake:src/u01.txt:tests/u01.sh" "02-other:src/u02.txt:tests/u01.sh" &&
  contract_fixture_accept "$TMP/repo" smoke-esc 1 || fail "C1: two possible owners"
redraft '.design.contracts[0].statement="Guests may edit charts."'
verdicts design CHARTS
[ "$(run_runner)" = 2 ] && [ "$(esc design .next_step)" = WAITING_USER ] || fail "C1: expected design escalation"
input="$(jq -er .next_action.input .agent-work/last-result.json)"
ck=.agent-work/user-escalation-resume-design.json
jq '.answers[0].answer="No, guests must never edit charts."' "$input" > "$TMP/conflict.json"
cp .agent-work/feature-contract.json "$TMP/base"
cp .agent-work/contract-state.json "$TMP/receipt"
cp "$ck" "$TMP/ck"
# The original event fingerprint does not include basis_refs. Even an
# otherwise valid destination cannot replace the one in the original review.
jq '.issues[0].basis_refs=["contract:DES-002"]' "$TMP/ck" > "$ck"
: > "$MOCK_LOG"
bash "$RUN" --apply-decision "$TMP/conflict.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" = 3 ] && [ ! -s "$MOCK_LOG" ] && [ ! -s .agent-work/decisions.jsonl ] &&
  [ ! -e .agent-work/contract-draft.toon ] && [ ! -e .agent-work/contract-draft.base ] &&
  cmp -s "$TMP/base" .agent-work/feature-contract.json &&
  jq -e '.reason=="DECISION_INPUT_INVALID" and (.detail | contains("원본 리뷰"))' .agent-work/last-result.json >/dev/null ||
  { tail -14 "$TMP/rec.log"; fail "C1: changed checkpoint redirected a decision"; }
cp "$TMP/ck" "$ck"
for action in RECONCILE_CONTRACT NO_PROGRESS; do
  : > "$MOCK_LOG"
  bash "$RUN" --apply-decision "$TMP/conflict.json" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" = 3 ] && [ ! -s "$MOCK_LOG" ] && [ ! -s .agent-work/decisions.jsonl ] &&
    [ ! -e .agent-work/contract-draft.toon ] && [ ! -e .agent-work/contract-draft.base ] &&
    cmp -s "$TMP/base" .agent-work/feature-contract.json && cmp -s "$TMP/receipt" .agent-work/contract-state.json &&
    cmp -s "$TMP/ck" "$ck" &&
    jq -e --arg action "$action" --slurpfile state .agent-work/run-state.json '
      .status=="NEED_DOCS" and .reason=="DECISION_CONTRACT_CONFLICT" and .next_action==$state[0].next_action
      and .next_action.code==$action and .next_action.command==null
      and (.detail|contains("R-001") and contains("DES-001"))' .agent-work/last-result.json >/dev/null ||
    { tail -16 "$TMP/rec.log"; fail "C1: contrary choice advanced the runner or lost the stop ($action)"; }
done
# Recording the real answer is still allowed. Remove the obsolete statement in a manual draft.
bash "$RUN" --record-decision "$TMP/conflict.json" > "$TMP/rec.log" 2>&1 &&
  [ ! -s "$MOCK_LOG" ] && cmp -s "$TMP/base" .agent-work/feature-contract.json ||
  fail "C1: recording a pending answer unexpectedly changed the contract"
cp .agent-work/decisions.jsonl "$TMP/prior"
bash "$RUN" --apply-decision "$TMP/conflict.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" = 3 ] && [ ! -s "$MOCK_LOG" ] && cmp -s "$TMP/base" .agent-work/feature-contract.json &&
  cmp -s "$TMP/prior" .agent-work/decisions.jsonl && cmp -s "$TMP/ck" "$ck" &&
  [ ! -e .agent-work/contract-draft.toon ] && [ ! -e .agent-work/contract-draft.base ] &&
  jq -e '.reason=="DECISION_CONTRACT_CONFLICT"' .agent-work/last-result.json >/dev/null ||
  fail "C1: replay of an already recorded conflict bypassed the guard"
contract_fixture_edit "$TMP/repo" '.design.contracts[0] |= (.statement="Guests must never edit charts." | .user_decision_refs=["UD-001"])' &&
  [ "$(run_runner)" = 0 ] && [ "$(esc design .next_step)" = USER_RESOLVED ] &&
  jq -e '.design.contracts[0].statement=="Guests must never edit charts."' .agent-work/feature-contract.json >/dev/null &&
  jq -se 'length==1 and .[0].answer=="No, guests must never edit charts."' .agent-work/decisions.jsonl >/dev/null ||
  { tail -16 "$TMP/run.log"; fail "C1: manual replacement did not preserve the original answer"; }
pass "C1: conflicting guest permissions stop before publication, manual replacement resumes"

for target in design impl; do
  fresh
  verdicts "$target" ASK_POLICIES2
  rc="$(run_runner)"
  [ "$rc" = 2 ] && [ "$(esc "$target" .next_step)" = WAITING_USER ] || { tail -10 "$TMP/run.log"; fail "12 $target: no escalation"; }
  cfg decision_record_template ESCALATION "$target" | jq '.answers[0].answer="b" | .answers[1].answer="기각"' > "$TMP/both.json"
  jq 'del(.answers[1])' "$TMP/both.json" > "$TMP/partial.json"
  : > "$MOCK_LOG"
  bash "$RUN" --apply-decision "$TMP/partial.json" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" = 3 ] && [ ! -s .agent-work/decisions.jsonl ] && [ ! -s "$MOCK_LOG" ] &&
    [ ! -e .agent-work/contract-draft.toon ] && [ "$(esc "$target" .next_step)" = WAITING_USER ] ||
    { tail -10 "$TMP/rec.log"; fail "12 $target: partial answer changed state"; }
  jq '.answers[1].answer="The widget must wait at least ten seconds before answering."' "$TMP/both.json" > "$TMP/conflict.json"
  bash "$RUN" --apply-decision "$TMP/conflict.json" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" = 3 ] && [ ! -s .agent-work/decisions.jsonl ] && [ ! -s "$MOCK_LOG" ] &&
    [ ! -e .agent-work/contract-draft.toon ] && [ ! -e .agent-work/contract-draft.base ] &&
    [ "$(esc "$target" .next_step)" = WAITING_USER ] &&
    jq -e '.reason=="DECISION_CONTRACT_CONFLICT" and (.detail|contains("B-02"))' .agent-work/last-result.json >/dev/null ||
    { tail -10 "$TMP/rec.log"; fail "12 $target: conflicting second answer was partially published"; }
  bash "$RUN" --apply-decision "$TMP/both.json" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" = 0 ] && [ "$(esc "$target" .next_step)" = USER_RESOLVED ] && [ "$(count "validator $target")" = 0 ] &&
    [ "$(jq -r .verdict "$(esc "$target" .review)")" = BLOCK ] &&
    jq -e --arg t "$target" '(if $t=="design" then .design.contracts[0] else .implementation.points[0] end)
      | .user_decision_refs == ["UD-001","UD-002"] and ((.statement // .behavior) | contains("기각"))' .agent-work/feature-contract.json >/dev/null &&
    jq -se --arg t "$target" 'length==2 and all(.[]; .scope==$t and .link.kind=="ESCALATION")' .agent-work/decisions.jsonl >/dev/null ||
    { tail -22 "$TMP/rec.log"; cat "$MOCK_LOG"; fail "12 $target: failed to apply exactly two blocker answers"; }
  pass "12 $target: two answers → bound draft → USER_RESOLVED, original BLOCK intact"
done

rm -rf "$TMP"
echo "smoke-apply-escalation: 전부 통과"
