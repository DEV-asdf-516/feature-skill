#!/usr/bin/env bash
# Actual runner + Git recovery lifecycle; all role calls are fixture mocks.
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery-lineage-fixture.sh"
use_runtime current
config_fixture_set "$TMP/repo/.claude/skills/feature/config.sh" UNIT_CHECK_CMD "bash tests/check-unit.sh"
# The shared mock writes real per-unit changes. Add structured declarations to
# its result after it returns; every receiver ACK comes from the real prompt.
mv "$TMP/bin/codex" "$TMP/bin/codex-base"
cat > "$TMP/bin/codex" <<'MOCK'
#!/usr/bin/env bash
set -u
base="$(dirname "$0")/codex-base"
"$base" "$@" || exit $?
out="" prompt=""
while [ "$#" -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2;; *) prompt="$1"; shift;; esac
done
[ -n "$out" ] && [ -f "$out" ] || exit 0
jq -e '.status=="DONE"' "$out" >/dev/null || exit 0
unit="$(sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' <<< "$prompt" | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
incoming="$(sed -n '/^\[INCOMING HANDOFFS\]$/,/^\[\/INCOMING HANDOFFS\]$/p' <<< "$prompt" | sed '1d;$d')"
[ -n "$incoming" ] || incoming='[]'
if [ "$unit" = 01-core ] && [ ! -f "$MOCK_STATE/no-handoff" ]; then
  reason="$(cat "$MOCK_STATE/handoff-reason" 2>/dev/null || printf 'Receiver implements downstream view.')"
  jq -c --arg reason "$reason" --argjson incoming "$incoming" '.handoffs=[{design_ref:"DES-001",implementation_ref:"IMP-002",reason:$reason}] | .completed_handoffs=($incoming|map(.key))' "$out" > "$out.handoff"
else
  jq -c --argjson incoming "$incoming" '.handoffs=[] | .completed_handoffs=($incoming|map(.key))' "$out" > "$out.handoff"
fi
mv "$out.handoff" "$out"
MOCK
chmod +x "$TMP/bin/codex"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
setup() {
  printf '%s\n' '#!/usr/bin/env bash' 'echo "check $UNIT_CHECK_UNIT_ID" >> "$MOCK_LOG"' > tests/check-unit.sh
  printf 'base source\n' > src/source.txt
  printf 'base receiver\n' > src/receiver.txt
  printf 'base open\n' > src/open.txt
  begin '.implementation.points[1].design_refs += ["DES-001"] | .implementation.tests[1].acceptance_refs += ["AC-001"]' \
    01-core:src/source.txt:- 02-ui:src/receiver.txt:- 03-open:src/open.txt:-
}
ack() { jq -r '.completed_handoffs[0]' "$AW/units/02-ui/done.json"; }
current_incoming() { ( source "$LOADER"; unit_handoff_recovery_context 02-ui ); }
receiver_valid() { ( source "$LOADER"; source "$TMP/repo/.claude/skills/feature/scripts/fast-check.sh"; CHAIN_RECOVERY_PLAN="" CHAIN_RECOVERY_ID=""; unit_done_valid 02-ui ); }
setup
old_ack="$(ack)"
[ -n "$old_ack" ] && [ "$old_ack" != null ] || fail 'initial receiver ACK missing'
keep declared
if smoke_case renewal; then
old_done_hash="$(shasum -a 256 < "$AW/units/02-ui/done.json")"
replan "$CHANGE_01"
activate
run
[ "$RC" = 0 ] || fail 'changed source binding could not revalidate receiver'
[ "$(calls 'worker 01-core')" = 1 ] && [ "$(calls 'worker 02-ui')" = 0 ] && [ "$(calls 'test 02-ui')" -ge 1 ] && [ "$(calls 'check 02-ui')" -ge 1 ] ||
  fail "same declaration did not use actual tests without receiver worker: $(cat "$MOCK_LOG")"
[ -f "$DIR/finished" ] && [ ! -e "$AW/recovery/active.json" ] || fail 'recovery did not finish'
[ "$(shasum -a 256 < "$AW/units/02-ui/done.json")" = "$old_done_hash" ] || fail 'renewal modified old DONE'
incoming="$(current_incoming)"
new_ack="$(jq -r '.[0].key' <<< "$incoming")"
[ "$new_ack" != "$old_ack" ] || fail 'changed source did not invalidate old key'
jq -e --arg key "$new_ack" '.version==2 and .lineage_version==2 and .test_executed==true and .verdict=="PASS" and .unit_check.status=="PASS" and (.incoming_handoffs|map(.key))==[$key]' \
  "$DIR/results/02-ui/revalidate.json" >/dev/null || fail 'renewal receipt lacks real PASS binding'
receiver_valid || fail 'finished generation renewal not reusable'
run
[ "$RC" = 0 ] && [ "$(calls 'worker 02-ui')" = 0 ] || fail 'archived renewal not reusable on next runner invocation'
# Replacing the tested log in every renewal receipt must invalidate it.
keep renewed
jq '.seq += 1' "$AW/units/02-ui/unit-check/last.json" > "$TMP/modified-check.json"
mv "$TMP/modified-check.json" "$AW/units/02-ui/unit-check/last.json"
! receiver_valid || fail 'damaged current unit-check record still validated renewal'
restore renewed
for r in "$DIR/results/02-ui"/revalidate.json "$DIR/results/02-ui"/*/revalidate.json; do
  [ -f "$r" ] || continue
  log="$(jq -r '.targeted_test_log' "$r")"
  echo tampered >> "$log"
done
! receiver_valid || fail 'damaged targeted test log still validated renewal'
restore renewed
pass 'source-only rerun changes bound bytes; receiving unit actually revalidates, old DONE preserved, closed receipt reused, tampered test/check records rejected'
smoke_case_done renewal; fi

# Same route but a revised declaration also needs an implementation turn.
if smoke_case changed; then
restore declared
echo 'Receiver also implements a newly declared interaction.' > "$MOCK_STATE/handoff-reason"
replan "$CHANGE_01"
activate
run
[ "$RC" = 0 ] && [ "$(calls 'worker 02-ui')" = 1 ] || fail 'changed declaration reused old ACK via tests alone'
[ "$(ack)" != "$old_ack" ] && receiver_valid || fail 'new declaration did not get its own tested DONE'
pass 'changed obligation requires the receiving worker, not a synthetic ACK'
smoke_case_done changed; fi

# A newly declared handoff after an earlier legacy/no-handoff completion
# cannot obtain an ACK just because the old receiver test still passes.
if smoke_case new; then
restore blank
touch "$MOCK_STATE/no-handoff"
setup
[ "$(ack)" = null ] || fail 'no-handoff fixture unexpectedly has an ACK'
rm "$MOCK_STATE/no-handoff"
replan "$CHANGE_01"
activate
run
[ "$RC" = 0 ] && [ "$(calls 'worker 02-ui')" = 1 ] && [ "$(ack)" != null ] && receiver_valid ||
  fail 'new declaration reused previously unrelated receiver DONE'
pass 'new declaration requires receiving implementation, not revalidation alone'
smoke_case_done new; fi
