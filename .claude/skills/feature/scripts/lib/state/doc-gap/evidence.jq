# Derive a unit's missing implementation note solely from the approved contract.
# Never interpret prose, select an option, extend scope or synthesize a decision.
def note($c; $unit; $g):
  select($g.kind == "DOC_GAP" and $g.link_kind == "WORKER_GAP" and $g.options == []
         and ($g.paths | type == "array" and length > 0)
         and ($g.basis_ref | type == "string")
         and ($g.basis_ref | test("^((IMP-[0-9]{3,}\\.(behavior|responsibility))|(DEC-[0-9]{3,}\\.contract))$")))
  | ($g.basis_ref | split(".")) as [$id, $field]
  | [$c.units[] | select(.id == $unit) | .implementation_refs[]] as $owned
  | [$c.implementation.points[]
     | select(.id as $p | $owned | index($p))
     | select(.changes as $changes | all($g.paths[]; . as $path |
                 any($changes[]; .kind == "EXACT_FILE" and .path == $path)))] as $points
  | select(($points|length) == 1)
  | $points[0] as $p
  | (if $field == "contract" then
       $c.approach.decisions[]
       | select(.id == $id and .mode == "REQUIRED" and .implementation_refs == [$p.id])
       | select(.change_refs as $changes | all($g.paths[]; . as $path |
                   any($changes[]?; .implementation_ref == $p.id and .path == $path)))
     else $p | select(.id == $id) end)
  | select(.[$field] == $g.question and (.[$field] | type == "string" and test("\\S")))
  | {source:"APPROVED_CONTRACT", ref:$g.basis_ref, implementation_ref:$p.id, text:.[$field]};

. as $event
| .gaps |= map(del(.resolution) | . as $g
    | [select($event.origin == "worker" and ($event.unit_id | length) > 0)
       | note($contract[0]; $event.unit_id; $g)] as $match
    | if ($match | length) == 1 and
         (any($event.prior_gaps[]?; .unit_id == $event.unit_id and .resolution == $match[0]) | not)
      then .resolution = $match[0] else . end)
