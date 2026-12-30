include "constraints";
include "claims";
$event[0] as $e
| ($e | reply_claims) as $reply
| ([.. | objects | select((.user_decision_refs // []) | index($e.decision_id)!=null) | .id | strings] | unique) as $bound
| if $bound == [] then error("candidate lacks concrete user decision reference") else . end
| [$bound[] as $ref | decision_constraints({ref:$ref,refs:$bound}; $ledger)
   | .[] | select(.id != $e.decision_id)
   | select(if .type=="USER_DECISION" then
       (((.question|normalized)==($e.question|normalized)) and .answer!=$e.answer)
       or any(reply_policies(.); policy_needs_review($reply))
     else any(contract_clauses; contradicts($reply)) end)
   | .id] | unique
