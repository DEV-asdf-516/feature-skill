#!/usr/bin/env bash
# Regression for a FACT-backed unchanged behavior tested without inventing a product edit.
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/runtime-fixture.sh"
source "$ROOT/tests/contract-fixture.sh"
FC="$ROOT/.claude/skills/feature/bin/feature-contract"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-trace-coverage-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
WT="$TMP/wt"; mkdir -p "$WT/src" "$WT/tests"
printf '%s\n' "$CONTRACT_FIXTURE_REQUEST" > "$TMP/request.txt"
printf 'This existing data must not be removed.\n' > "$WT/src/existing.txt"
printf '#!/bin/sh\nexit 0\n' > "$WT/tests/one.sh"
printf '#!/bin/sh\ntest -s src/existing.txt\n' > "$WT/tests/two.sh"
contract_fixture_json trace-existing IMPL '01-one:src/one.sh:tests/one.sh' '02-two:src/two.sh:tests/two.sh' > "$TMP/raw.json"
contract_fixture_operations "$WT" "$TMP/raw.json" > "$TMP/base.json"
jq '.design.contracts += [{id:"DES-003",kind:"BEHAVIOR",requirement_refs:["REQ-001"],statement:"Keep the pre-existing data file available.",basis_refs:["REQ-001"],evidence:[{kind:"FACT",path:"src/existing.txt",start_line:1,end_line:1,fact:"Existing nonempty data file."}]}]
  | .design.acceptance += [{id:"AC-003",design_refs:["DES-003"],mode:"AUTOMATED",scenario:"Retained legacy data after implementation.",observable:"test -s src/existing.txt succeeds."}]
  | .implementation.tests += [{id:"TST-003",acceptance_refs:["AC-003"],implementation_refs:["IMP-002"],input_fixture:"Existing src/existing.txt and tests/two.sh.",observable_assertion:"The existing regression exits 0."}]
  | .units[1] |= (.dependency_refs=["DES-003"] | .test_refs += ["TST-003"])' "$TMP/base.json" > "$TMP/existing.json"
fail() { cat "$TMP/out" "$TMP/err" >&2; echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
check() { "$FC" check --stage IMPL --feature-id trace-existing --worktree "$WT" --request-txt "$TMP/request.txt" "$1" > "$TMP/out" 2> "$TMP/err"; }
ok() { check "$2" || fail "$1"; pass "$1"; }
reject() {
  local rc=0
  check "$3" || rc=$?
  [ "$rc" = 2 ] && jq -se --arg rule "$2" 'any(.[]; .rule==$rule)' "$TMP/out" >/dev/null || fail "$1: expected $2, got $rc"
  pass "$1"
}
(cd "$WT"; bash tests/two.sh) || fail 'existing regression itself failed'
ok 'F1 FACT-only unchanged DES may reuse real existing regression without fictional edit' "$TMP/existing.json"
jq 'del(.implementation.tests[2]) | .units[1].test_refs=["TST-002"]' "$TMP/existing.json" > "$TMP/no-test.json"
reject 'F2 FACT is not a substitute for linking an AUTOMATED AC to a test' TRACE_AC_UNTESTED "$TMP/no-test.json"
jq '.design.contracts[2].evidence[0].kind="PRECEDENT"' "$TMP/existing.json" > "$TMP/precedent.json"
reject 'F3 precedent cannot waive owner/test connectivity' TRACE_DES_NO_IMPLEMENTATION "$TMP/precedent.json"
reject 'F4 precedent cannot waive assertion connectivity' TRACE_AC_DISCONNECTED "$TMP/precedent.json"
jq '.design.contracts[2].evidence[0].path="src/missing.txt"' "$TMP/existing.json" > "$TMP/missing-fact.json"
reject 'F5 missing FACT file remains invalid' EVIDENCE_MISSING_FILE "$TMP/missing-fact.json"
jq '.design.contracts[2].evidence[0].end_line=999' "$TMP/existing.json" > "$TMP/bad-line.json"
reject 'F6 invalid FACT line range remains invalid' EVIDENCE_LINE_RANGE "$TMP/bad-line.json"
jq '.implementation.points[0].design_refs += ["DES-003"]' "$TMP/existing.json" > "$TMP/real-imp.json"
reject 'F7 FACT with a real realizing IMP still requires tests of that IMP' TRACE_AC_DISCONNECTED "$TMP/real-imp.json"
jq '.implementation.tests[2].implementation_refs += ["IMP-001"]' "$TMP/real-imp.json" > "$TMP/real-imp-linked.json"
ok 'F8 real realizing IMP linked from test is valid' "$TMP/real-imp-linked.json"
jq '.design.acceptance[2].design_refs += ["DES-001"]' "$TMP/existing.json" > "$TMP/mixed.json"
reject 'F9 FACT exception does not waive another real DES in the same AC' TRACE_AC_DISCONNECTED "$TMP/mixed.json"
jq '.implementation.points += [{id:"IMP-003",design_refs:["DES-003"],changes:[{kind:"EXACT_FILE",path:"tests/two.sh",operation:"MODIFY",purpose:"Extend regression assertion."}],symbols:[],responsibility:"Owns the retained behavior regression.",behavior:"Reject absent or empty legacy data.",evidence:[]}]
  | .implementation.tests[2].implementation_refs=["IMP-003"]
  | .approach.decisions += [{id:"DEC-003",implementation_refs:["IMP-003"],mode:"DELEGATED",category:"LOCAL_EXPRESSION",contract:"Local test implementation expression.",basis_refs:[],evidence:[]}]
  | .units[1].implementation_refs += ["IMP-003"]' "$TMP/existing.json" > "$TMP/test-only-imp.json"
ok 'F10 a legitimate changed-test-only IMP needs no fake production path' "$TMP/test-only-imp.json"
