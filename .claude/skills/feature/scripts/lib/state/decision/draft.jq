# Reject conflicts before constructing any part of a draft. Compare the entire
# event, including answers recorded before this submission, with the same base.
include "targets";
include "constraints";
include "claims";
include "render";

def decision_conflict($targets; $ledger):
  $targets[] as $t
  | $t.answer as $a
  | ($a | .options = ($t.item.options // .options // []) | reply_claims) as $reply
  | decision_constraints($t; $ledger) as $records
  | [$targets[] | select(.answer.id != $a.id and (.ref as $id | any($records[]; .id == $id))) | .answer] as $peers
  | (($t.item | select(.category == "REQUIREMENT_CONTRADICTION" or
       (.action == "ASK_USER" and (.conflict_refs | length) > 0))
       | {id:.id, rule:"OPEN_CONTRADICTION"}),
    (($records + $peers)[] |
       if .type == "USER_DECISION" and
          (((.question|normalized) == ($a.question|normalized) and .answer != $a.answer)
            or any(reply_policies(.); policy_needs_review($reply))) then {id, rule:"ANSWER_ALREADY_BOUND"}
       elif any(.control_flow.forbidden[]?; (.alternative|assertion) == ($a.answer|assertion)) then {id, rule:"FORBIDDEN_ALTERNATIVE"}
       elif any(contract_clauses; contradicts($reply)) then {id, rule:"INCOMPATIBLE_CLAUSE"}
       else empty end))
  | . + {key:$a.link.key, target:$t.ref};

def check_decisions($targets; $ledger):
  ([limit(1; decision_conflict($targets; $ledger))][0]) as $conflict
  | if $conflict then ($conflict | tojson | halt_error(20)) else . end;

decision_targets($checkpoint[0]; $input[0]; $answers) as $targets
| check_decisions($targets; $ledger)
| render_decisions($input[0].event.kind; $targets)
