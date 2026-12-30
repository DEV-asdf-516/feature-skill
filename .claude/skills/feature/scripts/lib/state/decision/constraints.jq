# Select the normative records on the chosen target's dependency path.
# A shared file or a neighbouring unit alone does not make a policy applicable.
def references($ids): any(.[]?; . as $id | $ids | index($id) != null);

def linked_records($ref; $refs):
  ([$ref] + $refs) as $direct
  | [.approach.decisions[]? | select(.id as $id | $direct | index($id) != null) | .implementation_refs[]] as $owners
  | [.implementation.points[]?
     | select((.id as $id | $direct | index($id) != null) or (.design_refs | index($ref)) != null or
              (.id as $p | $owners | index($p) != null))] as $points
  | [$points[].id] as $imp
  | [.approach.decisions[]? | select(.mode == "REQUIRED" and (.implementation_refs | references($imp)))] as $dec
  | [$direct[], $points[].design_refs[], $dec[].basis_refs[]?] as $basis
  | [.design.contracts[] | select(.id as $id | $basis | index($id) != null)] as $design
  | [$basis[], $design[].requirement_refs[], $design[].basis_refs[]?] as $req
  | [.request.requirements[]? | select(.id as $id | $req | index($id) != null)] as $requirements
  | [$req[], $requirements[].source_refs[]?] as $sources
  | [($design[], $points[], $dec[], $requirements[]),
     (.request.sources[]? | select(.id as $id | $sources | index($id) != null)),
     (.request.amendments[]? | select((.adds + .supersedes) | references($req))),
     (.design.acceptance[]? | select(.design_refs | references([$design[].id]))),
     (.implementation.tests[]? | select(.implementation_refs | references($imp)))]
  | sort_by(.id != $ref);

def decision_constraints($target; $ledger):
  linked_records($target.ref; $target.refs) as $records
  | [$target.refs[], ($records[] | (.user_decision_ref?, .user_decision_refs[]?, .basis_refs[]?) | strings)] as $ids
  | $records + [$ledger[] | select(.type == "USER_DECISION" and (.id as $id | $ids | index($id) != null))];

# A question embedded by an earlier automatic application is not a rule.
# Read that answer through the original user_decision_refs instead.
def contract_clauses:
  if .type == "USER_DECISION" then .answer
  else (.statement, .behavior, .responsibility, .contract, .observable, .observable_assertion,
        .verbatim, .state, .inputs, .outputs, .control_flow.branches[]?.outcome)
    | strings | split("\nUser decision UD-")[0] | strings
    | select(startswith("User decision UD-") | not)
  end;
