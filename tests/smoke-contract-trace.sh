#!/usr/bin/env bash
# Version-2 behavior ownership and AC → TST → IMP → DES connectivity, through the real checker.
# Structural trace is not proof of semantic completeness. No model/API calls or live project writes.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/runtime-fixture.sh"
source "$ROOT/tests/contract-fixture.sh"
FC="$ROOT/.claude/skills/feature/bin/feature-contract"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-trace-XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
WT="$TMP/wt"
JOURNAL="$TMP/decisions.jsonl"; : > "$JOURNAL"
mkdir -p "$WT/src" "$WT/tests"
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$TMP/request.txt"
printf '# existing implementation\n' > "$WT/src/existing.sh"
printf '# test fixture\n' > "$WT/tests/one.sh"
printf '# test fixture\n' > "$WT/tests/two.sh"
fail() { cat "$TMP/out" "$TMP/err" >&2; echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
check() { "$FC" check --stage IMPL --feature-id trace --worktree "$WT" --request-txt "$TMP/request.txt" --journal "$JOURNAL" "$1" > "$TMP/out" 2> "$TMP/err"; }
ok() { check "$2" || fail "$1"; pass "$1"; }
reject() {
  local label="$1" rule="$2" input="$3" rc=0
  check "$input" || rc=$?
  [ "$rc" = 2 ] && jq -se --arg r "$rule" 'any(.[]; .rule == $r)' "$TMP/out" >/dev/null || fail "$label: expected exit 2 with $rule, got $rc"
  pass "$label"
}
contract_fixture_json trace IMPL '01-one:src/one.sh:tests/one.sh' '02-two:src/two.sh:tests/two.sh' > "$TMP/raw.json"
contract_fixture_operations "$WT" "$TMP/raw.json" > "$TMP/base.json"
ok 'T1 connected two-unit contract' "$TMP/base.json"

# A downstream dependency and a MANUAL procedure are not implementation of a required behavior.
jq '.design.contracts += [{id:"DES-003",kind:"BEHAVIOR",requirement_refs:["REQ-001"],statement:"Remember prior topic in the reply.",basis_refs:["REQ-001"],evidence:[]}]
  | .design.acceptance += [{id:"AC-003",design_refs:["DES-003"],mode:"MANUAL",scenario:"Mention the previous topic.",observable:"The reply uses the previous topic."}]
  | .units[1].dependency_refs = ["DES-003"]' "$TMP/base.json" > "$TMP/missing.json"
reject 'T2 dependency-only behavior with manual AC is not implemented' TRACE_DES_NO_IMPLEMENTATION "$TMP/missing.json"
for kind in API DATA ERROR CONCURRENCY SECURITY; do
  jq --arg k "$kind" '.design.contracts[2].kind=$k' "$TMP/missing.json" > "$TMP/kind.json"
  reject "T2 $kind behavior also needs implementation or existing evidence" TRACE_DES_NO_IMPLEMENTATION "$TMP/kind.json"
done
jq '.design.contracts[2].kind="INVARIANT"' "$TMP/missing.json" > "$TMP/invariant.json"
ok 'T3 contextual invariant does not require a fake implementation point' "$TMP/invariant.json"
jq '.implementation.points[1].design_refs += ["DES-003"]' "$TMP/missing.json" > "$TMP/owned-manual.json"
ok 'T4 manual verification does not require an automated test when implementation is owned' "$TMP/owned-manual.json"

jq '.design.contracts[2].evidence=[{kind:"FACT",path:"src/existing.sh",start_line:1,end_line:1,fact:"Existing code implements topic continuity."}]' "$TMP/missing.json" > "$TMP/existing.json"
ok 'T5 existing behavior with checked FACT citation does not need a fictional edit' "$TMP/existing.json"
jq '.design.contracts[2].evidence[0].kind="PRECEDENT"' "$TMP/existing.json" > "$TMP/precedent.json"
reject 'T6 precedent is not evidence that behavior already exists' TRACE_DES_NO_IMPLEMENTATION "$TMP/precedent.json"
jq '.design.contracts[2].evidence[0].path="src/missing.sh"' "$TMP/existing.json" > "$TMP/bad-path.json"
reject 'T7 existing behavior evidence must resolve to a real file' EVIDENCE_MISSING_FILE "$TMP/bad-path.json"
jq '.design.contracts[2].evidence[0].end_line=999' "$TMP/existing.json" > "$TMP/bad-lines.json"
reject 'T8 existing behavior evidence must use real lines' EVIDENCE_LINE_RANGE "$TMP/bad-lines.json"

# All ACs and DESs are referenced, but AC001's test only tests an unrelated IMP.
jq '.design.acceptance[0].design_refs=["DES-002"]' "$TMP/base.json" > "$TMP/disconnected.json"
reject 'T9 unrelated tested IMP cannot satisfy an automated AC' TRACE_AC_DISCONNECTED "$TMP/disconnected.json"
jq '.design.acceptance[0].design_refs += ["DES-002"]' "$TMP/base.json" > "$TMP/multipart.json"
reject 'T10 every behavior in a multipart AC must connect to its tests' TRACE_AC_DISCONNECTED "$TMP/multipart.json"
jq '.implementation.tests[1].acceptance_refs += ["AC-001"]' "$TMP/multipart.json" > "$TMP/union.json"
ok 'T11 multiple tests across units can jointly cover an AC' "$TMP/union.json"
jq '.design.acceptance[0].mode="MANUAL"' "$TMP/disconnected.json" > "$TMP/manual.json"
ok 'T12 manual acceptance has no automatic assertion connectivity requirement' "$TMP/manual.json"
jq '.design.acceptance[0].design_refs += ["DES-003"]' "$TMP/invariant.json" > "$TMP/with-invariant.json"
ok 'T13 AC invariant refs do not impose redundant implementation tests' "$TMP/with-invariant.json"
jq '.design.acceptance[1].mode="MANUAL" | .implementation.tests[1].acceptance_refs=["AC-001"]' "$TMP/base.json" > "$TMP/no-test.json"
# AC001 still has its own test; AC002 is intentionally manual and implemented.
ok 'T14 manual and automatic ACs may share implementation context' "$TMP/no-test.json"

jq "$CONTRACT_FIXTURE_TO_V1" "$TMP/missing.json" > "$TMP/legacy-missing.json"
ok 'T15 legacy version1 dependency semantics stay unchanged' "$TMP/legacy-missing.json"
jq "$CONTRACT_FIXTURE_TO_V1" "$TMP/disconnected.json" > "$TMP/legacy-links.json"
ok 'T16 legacy version1 AC connectivity semantics stay unchanged' "$TMP/legacy-links.json"

# A real user-owned action is not an omitted product implementation. Its decision stays in the
# requirement closure and manual acceptance remains outstanding for the separate product gate.
printf '\nAfter finalize I will delete src/legacy.txt myself.\n' >> "$TMP/request.txt"
printf 'legacy fixture\n' > "$WT/src/legacy.txt"
cat > "$JOURNAL" <<'JSONL'
{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"Who deletes the legacy file and when?","answer":"I will delete src/legacy.txt myself after finalize and verify it is absent.","source":{"kind":"USER_MESSAGE"},"recorded_at":"2027-01-01T21:00:00Z"}
{"type":"USER_DECISION","id":"UD-002","scope":"design","question":"Approve the UI plan?","answer":"The plan looks good.","source":{"kind":"USER_MESSAGE"},"recorded_at":"2027-01-01T21:01:00Z"}
{"type":"USER_DECISION","id":"UD-003","scope":"impl","question":"Use the existing helper?","answer":"Yes.","source":{"kind":"USER_MESSAGE"},"recorded_at":"2027-01-01T21:02:00Z"}
JSONL
jq '.request.sources += [{id:"SRC-002",kind:"USER_REQUEST",verbatim:"After finalize I will delete src/legacy.txt myself."}]
  | .request.requirements += [{id:"REQ-002",kind:"BEHAVIOR",statement:"User removes the legacy file after finalization.",source_refs:["SRC-002"]}]
  | .design.contracts[2] |= (.requirement_refs=["REQ-002"] | .basis_refs=["REQ-002"] | .user_action_ref="UD-001" | .statement="The user deletes src/legacy.txt after finalize; no editing role deletes it.")
  | .design.acceptance[2] |= (.scenario="After finalize the user removes src/legacy.txt and confirms the result." | .observable="The user confirms it is absent; until then report it as not performed.")' "$TMP/missing.json" > "$TMP/user-action.json"
ok 'T17 explicitly authorized user-owned deletion remains allowed without fake edits' "$TMP/user-action.json"
jq 'del(.design.contracts[2].user_action_ref) | .design.contracts[2].user_decision_refs=["UD-001"]' "$TMP/user-action.json" > "$TMP/generic-ud.json"
reject 'T18 ordinary decision link and manual AC do not waive implementation' TRACE_DES_NO_IMPLEMENTATION "$TMP/generic-ud.json"
jq '.design.contracts[2] |= (.statement="Emotion changes animate gaze and head pose." | .user_decision_refs=["UD-002"])' "$TMP/generic-ud.json" > "$TMP/gaze.json"
reject 'T19 Akane-like manual gaze behavior still requires implementation' TRACE_DES_NO_IMPLEMENTATION "$TMP/gaze.json"
jq '.design.contracts[2].user_action_ref="UD-099"' "$TMP/user-action.json" > "$TMP/missing-ud.json"
reject 'T20 user action needs an existing decision' ID_DANGLING_REF "$TMP/missing-ud.json"
jq '.design.contracts[2].user_action_ref="UD-003"' "$TMP/user-action.json" > "$TMP/wrong-scope.json"
reject 'T21 implementation-only decision cannot assign user-owned behavior' DECISION_UD_SCOPE "$TMP/wrong-scope.json"
jq '.design.acceptance += [{id:"AC-004",design_refs:["DES-003"],mode:"AUTOMATED",scenario:"Check file.",observable:"Absent."}]' "$TMP/user-action.json" > "$TMP/mixed-action.json"
reject 'T22 mixed automated/manual criteria cannot disguise completed user action' TRACE_DES_USER_ACTION_ACCEPTANCE "$TMP/mixed-action.json"
jq 'del(.design.acceptance[2])' "$TMP/user-action.json" > "$TMP/no-action-ac.json"
reject 'T23 user action needs a manual confirmation procedure' TRACE_DES_USER_ACTION_ACCEPTANCE "$TMP/no-action-ac.json"
cp "$JOURNAL" "$TMP/journal.keep"
jq -c 'if .id == "UD-001" then .answer="<pending>" else . end' "$TMP/journal.keep" > "$JOURNAL"
reject 'T24 unanswered placeholder cannot authorize user-owned execution' JOURNAL_PLACEHOLDER "$TMP/user-action.json"
cp "$TMP/journal.keep" "$JOURNAL"
"$FC" closure --unit 02-two --conventions /dev/null --journal "$JOURNAL" "$TMP/user-action.json" > "$TMP/closure-before.json" || fail 'T25 closure failed'
jq -e 'any(.local.decisions[]; .id == "UD-001")' "$TMP/closure-before.json" >/dev/null || fail 'T25 exact user action decision absent from unit closure'
"$FC" closure --unit 01-one --conventions /dev/null --journal "$JOURNAL" "$TMP/user-action.json" > "$TMP/unrelated-before.json" || fail 'T25 unrelated closure failed'
jq -c 'if .id == "UD-001" then .answer="I will do it before finalize instead." else . end' "$TMP/journal.keep" > "$JOURNAL"
"$FC" closure --unit 02-two --conventions /dev/null --journal "$JOURNAL" "$TMP/user-action.json" > "$TMP/closure-after.json" || fail 'T25 updated closure failed'
cmp -s "$TMP/closure-before.json" "$TMP/closure-after.json" && fail 'T25 user action decision change was invisible to closure'
"$FC" closure --unit 01-one --conventions /dev/null --journal "$JOURNAL" "$TMP/user-action.json" > "$TMP/unrelated-after.json" || fail 'T25 unrelated updated closure failed'
cmp -s "$TMP/unrelated-before.json" "$TMP/unrelated-after.json" || fail 'T25 user action decision leaked into unrelated unit input'
pass 'T25 exact user action decision follows reference closure and answer changes affect its input'
cp "$TMP/journal.keep" "$JOURNAL"
jq "$CONTRACT_FIXTURE_TO_V1" "$TMP/user-action.json" > "$TMP/legacy-action-invalid.json"
reject 'T26 new user-action field is not silently added to frozen version1' SHAPE_SCHEMA "$TMP/legacy-action-invalid.json"
jq 'del(.design.contracts[2].user_action_ref)' "$TMP/legacy-action-invalid.json" > "$TMP/legacy-action.json"
ok 'T27 historical version1 manual user action stays compatible' "$TMP/legacy-action.json"
