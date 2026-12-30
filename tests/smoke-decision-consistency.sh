#!/usr/bin/env bash
# Exercise only the automatic draft builder. The apply smokes cover publication.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D="$ROOT/.claude/skills/feature/scripts/lib/state/decision"
source "$ROOT/tests/contract-fixture.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-decision-check.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
contract_fixture_json chart IMPL "01-edit:chart.txt:edit.sh" "02-read:report.txt:read.sh" |
  jq '.design.contracts[0].statement="Guests may edit charts."
    | .implementation.points[0].behavior="Save changes within one second."
    | .approach.decisions[0] += {mode:"REQUIRED",category:"USER_OR_CONVENTION",contract:"Guests may export charts."}' > "$tmp/base"

# Each case starts at the same accepted contract, with an optional edit to its test input.
case_data() { # kind target basis answer [jq edits to context]
  jq -n --arg kind "$1" --arg stage "$2" --arg basis "$3" --arg answer "$4" --slurpfile base "$tmp/base" '
    {base:$base[0],input:{event:{kind:$kind},answers:[{key:"R-001"}]},
     checkpoint:{target:$stage,issues:[{id:"R-001",action:"ASK_USER",basis_refs:[$basis],conflict_refs:[]}],
       unit_id:"01-edit",gaps:[{key:"R-001",paths:["chart.txt"]}]},
     answers:[{id:"UD-002",type:"USER_DECISION",question:"Which policy?",
       link:{key:"R-001"},answer:$answer,options:["Yes","No"]}],ledger:[]}' |
    jq "${5:-.}" > "$tmp/data"
  jq '.base' "$tmp/data" > "$tmp/contract"
  jq '.input' "$tmp/data" > "$tmp/input"
  jq '.checkpoint' "$tmp/data" > "$tmp/checkpoint"
  jq -c '.answers[]' "$tmp/data" > "$tmp/answers"
  jq -c '.ledger[]' "$tmp/data" > "$tmp/ledger"
  rc=0
  jq -L "$D" -ce --slurpfile input "$tmp/input" --slurpfile checkpoint "$tmp/checkpoint" \
    --slurpfile answers "$tmp/answers" --slurpfile ledger "$tmp/ledger" -f "$D/draft.jq" "$tmp/contract" \
    > "$tmp/output" 2> "$tmp/error" || rc=$?
}
reject() { # rule record-id
  [ "$rc" = 20 ] && [ ! -s "$tmp/output" ] &&
    jq -e --arg rule "$1" --arg id "$2" '.rule==$rule and .id==$id and (.key|length)>0 and (.target|length)>0' "$tmp/error" >/dev/null ||
    { cat "$tmp/error"; fail "expected $1 at $2 with no draft, exit $rc"; }
}
accept() { # jq assertion
  [ "$rc" = 0 ] && [ ! -s "$tmp/error" ] &&
    jq -e --slurpfile base "$tmp/contract" ".request==\$base[0].request and ($1)" "$tmp/output" >/dev/null ||
    { cat "$tmp/error"; fail "expected compatible draft, exit $rc: $1"; }
}
design() { case_data ESCALATION design contract:DES-001 "$@"; }
gap() { case_data DOC_GAP "" "" "$@"; }

design "No, guests must never edit charts."
reject INCOMPATIBLE_CLAUSE DES-001
policy_question='.answers[0].question="Should guests be able to edit charts?"'
for reply in "No." "아니요" "No, guests may edit charts." "Only after an invitation" "게스트에게는 편집을 허용하지 마"; do
  design "$reply" "$policy_question"
  reject INCOMPATIBLE_CLAUSE DES-001
done
design "Yes" "$policy_question"
accept '.design.contracts[0].user_decision_refs==["UD-002"]'
design "게스트 차트 편집 금지" '.base.design.contracts[0].statement="게스트 차트 편집 허용"'
reject INCOMPATIBLE_CLAUSE DES-001
design "아니요" '.base.design.contracts[0].statement="게스트가 차트를 편집할 수 있다." |
  .answers[0].question="게스트가 차트를 편집할 수 있나요?"'
reject INCOMPATIBLE_CLAUSE DES-001
design "Guests may edit charts."
accept '.design.contracts[0].user_decision_refs==["UD-002"] and .design.contracts[1]==$base[0].design.contracts[1]'
design "No, guests must never edit reports."
accept '.design.contracts[0].user_decision_refs==["UD-002"]'
design "YES, guests can edit charts." '.base.design.contracts[0].statement="Guests must not edit charts."'
reject INCOMPATIBLE_CLAUSE DES-001
design "No, guests must never edit charts." '.base |= (.stage="DESIGN" | del(.implementation,.approach,.units))'
reject INCOMPATIBLE_CLAUSE DES-001
echo "[SMOKE PASS] design-only and complete contracts, both directions, unrelated predicates"

case_data ESCALATION impl contract:IMP-001 "Guests cannot edit charts."
reject INCOMPATIBLE_CLAUSE DES-001
case_data ESCALATION impl contract:DEC-001 "Guests must not export charts."
reject INCOMPATIBLE_CLAUSE DEC-001
case_data ESCALATION impl contract:DEC-001 "Use the standard export service."
accept '.approach.decisions[0].user_decision_refs==["UD-002"]'
gap "Guests may not export charts."
reject INCOMPATIBLE_CLAUSE DEC-001
gap "Store a local copy." '.base.approach.decisions[0].control_flow.forbidden=[{alternative:"Store a local copy."}]'
reject FORBIDDEN_ALTERNATIVE DEC-001
gap "Guests must not print charts." '.base.design.contracts[1].statement="Guests may print charts."'
accept '.approach.decisions[-1].implementation_refs==["IMP-001"]'
gap "No, guests must never edit charts." '.input.answers[0].record_ref="IMP-001"'
reject INCOMPATIBLE_CLAUSE DES-001
echo "[SMOKE PASS] linked mandatory evidence, forbidden alternatives, unrelated units, explicit target"

gap "At least 1001 ms."
reject INCOMPATIBLE_CLAUSE IMP-001
gap "최소 10초 기다려"
reject INCOMPATIBLE_CLAUSE IMP-001
gap "10초 이상 기다려" '.base.implementation.points[0].behavior="1초 이내에 저장"'
reject INCOMPATIBLE_CLAUSE IMP-001
gap "At least 1000 ms."
accept '.approach.decisions[-1].resolved_gap_refs==["R-001"]'
gap "At least 2 seconds." '.base.implementation.points[0].behavior="Use the chart editor." | .base.request.requirements[0].statement="Save within 1 second."'
reject INCOMPATIBLE_CLAUSE REQ-001
echo "[SMOKE PASS] disjoint time bounds, shared boundary and requirement trace"

design "B" '.base.design.contracts[0].statement="A" | .answers[0].options=["A","B"]'
reject INCOMPATIBLE_CLAUSE DES-001
design "B" '.base.design.contracts[0].statement="A" | .checkpoint.issues[0].options=["A","B"] | del(.answers[0].options)'
reject INCOMPATIBLE_CLAUSE DES-001
design "B" '.base.design.contracts[1].statement="A" | .answers[0].options=["A","B"] |
  .checkpoint.issues[0].basis_refs += ["contract:DES-002/statement"] | .input.answers[0].record_ref="DES-001"'
reject INCOMPATIBLE_CLAUSE DES-002
design "B" '.checkpoint.issues[0].category="REQUIREMENT_CONTRADICTION"'
reject OPEN_CONTRADICTION R-001
design "B" '.base.design.contracts[0].user_decision_refs=["UD-001"] |
  .ledger=[.answers[0]+{id:"UD-001",answer:"A"}]'
reject ANSWER_ALREADY_BOUND UD-001
design "No" '.base.design.contracts[0] += {statement:"Use the guest role.",user_decision_refs:["UD-001"]} |
  .answers[0].question="Can guests edit charts?" |
  .ledger=[.answers[0]+{id:"UD-001",question:"Should guests be able to edit charts?",answer:"Yes"}]'
reject ANSWER_ALREADY_BOUND UD-001
design "mode=live" '.base.design.contracts[0].statement="mode: LIVE"'
reject INCOMPATIBLE_CLAUSE DES-001
design "role=reader" '.base.design.contracts[0].statement="mode: LIVE"'
accept '.design.contracts[0].user_decision_refs==["UD-002"]'
design "Yes" '.answers += [(.answers[0] | .id="UD-003" | .link.key="R-002" | .answer="No")]
  | .checkpoint.issues += [(.checkpoint.issues[0] | .id="R-002")]'
reject ANSWER_ALREADY_BOUND UD-003
design "Yes" '.checkpoint.issues += [(.checkpoint.issues[0] | .id="R-002")]'
[ "$rc" != 0 ] && [ ! -s "$tmp/output" ] && grep -qF 'missing or duplicate decision target' "$tmp/error" ||
  fail "a truncated set of matched journal records produced a proposal"
gap $'도메인에서\n처리' '.answers[0].options=["서비스","도메인"] | .base.schema_version=1'
accept '(.approach.decisions[-1]|has("change_refs")|not) and .approach.decisions[-1].user_decision_refs==["UD-002"]'
echo "[SMOKE PASS] incompatible choices, active user decisions, same-batch replies, v1 rendering"

# A test's explicit acceptance reference may lead to an upstream policy record
# outside the directly selected IMP's design refs. It is not just file overlap.
gap "Guests must not print charts." '.base.design.contracts[1].statement="Guests may print charts." |
  .base.implementation.tests[0].acceptance_refs += [.base.design.acceptance[1].id]'
reject INCOMPATIBLE_CLAUSE DES-002
gap "Guests must not print charts." '.base.design.acceptance[0].observable="Guests may print charts."'
reject INCOMPATIBLE_CLAUSE AC-001
gap "Guests must not print charts." '.base.implementation.tests[0].observable_assertion="Guests may print charts."'
reject INCOMPATIBLE_CLAUSE TST-001
echo "[SMOKE PASS] linked acceptance and test clauses are checked across explicit dependencies"
