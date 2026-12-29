#!/usr/bin/env bash
# Apply a full set of approved consensus answers, keeping the original BLOCK.
source "$(dirname "${BASH_SOURCE[0]}")/user-escalation-fixture.sh"

mkdir -p tests && printf '%s\n' '#!/usr/bin/env bash' 'echo test-01 >> "$MOCK_LOG"' > tests/u01.sh
for target in design impl; do
  fresh
  verdicts "$target" ASK2
  rc="$(run_runner)"
  [ "$rc" = 2 ] && [ "$(esc "$target" .next_step)" = WAITING_USER ] || { tail -10 "$TMP/run.log"; fail "12 $target: no escalation"; }
  cfg decision_record_template ESCALATION "$target" | jq '.answers[0].answer="b" | .answers[1].answer="기각"' > "$TMP/both.json"
  jq 'del(.answers[1])' "$TMP/both.json" > "$TMP/partial.json"
  : > "$MOCK_LOG"
  bash "$RUN" --apply-decision "$TMP/partial.json" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" = 3 ] && [ ! -s .agent-work/decisions.jsonl ] && [ ! -s "$MOCK_LOG" ] &&
    [ ! -e .agent-work/contract-draft.toon ] && [ "$(esc "$target" .next_step)" = WAITING_USER ] ||
    { tail -10 "$TMP/rec.log"; fail "12 $target: partial answer changed state"; }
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
