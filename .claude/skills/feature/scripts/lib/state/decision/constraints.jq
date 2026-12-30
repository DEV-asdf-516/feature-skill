# Select the normative records on the chosen target's dependency path.
# A shared file or a neighbouring unit alone does not make a policy applicable.
def references($ids): any(.[]?; . as $id | $ids | index($id) != null);

# Follow explicit upstream record references transitively. Do not use a shared
# source/file/requirement as an undirected edge to every other feature behavior.
def record_refs:
  [.requirement_refs[]?, .source_refs[]?, .basis_refs[]?, .design_refs[]?,
   .implementation_refs[]?, .acceptance_refs[]?, .test_refs[]?, .dependency_refs[]?,
   .control_flow.branches[]?.design_refs[]?, .control_flow.forbidden[]?.design_refs[]?,
   .adds[]?, .supersedes[]?] | map(strings);
def upstream($records; $seeds):
  $seeds | unique | until(. as $ids | ([$records[] | select(.id as $id | $ids | index($id)!=null) | record_refs[]] - $ids) == [];
    . as $ids | ($ids + [$records[] | select(.id as $id | $ids | index($id)!=null) | record_refs[]]) | unique);
def linked_records($ref; $refs):
  [(.design.contracts[]?, .implementation.points[]?,
     (.approach.decisions[]? | select(.mode == "REQUIRED")), .request.requirements[]?,
     .request.sources[]?, .request.amendments[]?, .design.acceptance[]?, .implementation.tests[]?, .units[]?)] as $records
  | ([$ref] + $refs) as $explicit
  | upstream($records; $explicit) as $direct
  | [.approach.decisions[]? | select(.id as $id | $direct | index($id) != null) | .implementation_refs[]] as $owners
  | [.implementation.points[]?
     | select((.id as $id | $direct | index($id) != null) or (.design_refs | references($explicit)) or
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
  as $linked
  | [$direct[], $linked[].id] as $affected
  | [(.units[]? | select((.implementation_refs | references($imp)) or
      (.dependency_refs // [] | references($affected)) or
      (.test_refs | references($affected))) | .id)] as $units
  | upstream($records; $affected) as $closure
  | [$records[] | select(.id as $id | ($closure + $units) | index($id) != null)]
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
