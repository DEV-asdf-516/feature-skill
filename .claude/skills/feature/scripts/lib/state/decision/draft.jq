# Build a candidate from the exact answers the existing journal matcher selected.
# No natural-language parsing. A single record must own each change.
def target($ids; $a):
  ($ids | unique) as $choices
  | ([$input[0].answers[] | select(.key == $a.link.key) | .record_ref][0]) as $ref
  | if $ref != null and ($choices | index($ref)) != null then $ref
    elif $ref == null and ($choices | length) == 1 then $choices[0]
    else error("\($a.link.key): cannot identify one contract record. record_ref candidates: \($choices | join(", ")). For changes across records use --record-decision and a draft.") end;

def cites($refs): . as $id | ($refs | index($id)) != null;
def escalation_records($ck; $a):
  [$ck.issues[] | select(.id == $a.link.key) | (.basis_refs + .conflict_refs)[]
    | select(startswith("contract:")) | ltrimstr("contract:")] as $refs
  | [.design.contracts[] | select(.id | cites($refs)) | .id] as $direct
  | (if $direct != [] then $direct else
      [.design.contracts[] | select(any(.requirement_refs[]; cites($refs))) | .id] end) as $design
  | if $ck.target == "design" then $design
    else [(.implementation.points[], .approach.decisions[]) | select(.id | cites($refs)) | .id] as $impl
    | if $impl != [] then $impl else
        [.implementation.points[] | select(any(.design_refs[]; cites($design))) | .id] end end;

def text($a): "User decision \($a.id) — \($a.question) \($a.answer)";
def bind($a): .user_decision_refs = ((.user_decision_refs // []) + [$a.id]);
def escalation($ck; $a):
  target(escalation_records($ck; $a); $a) as $ref
  | if $ck.target == "design" then
      (.design.contracts[] | select(.id == $ref)) |= (bind($a) | .statement += "\n" + text($a))
    elif $ref | startswith("DEC-") then
      (.approach.decisions[] | select(.id == $ref)) |=
        (if .mode != "REQUIRED" then error("cannot bind a material decision to a delegated expression") else
         bind($a) | .contract += "\n" + text($a) end)
    else
      (.implementation.points[] | select(.id == $ref)) |= (bind($a) | .behavior += "\n" + text($a))
    end;

def next_dec:
  [.approach.decisions[].id] as $taken
  | first(range(1; ($taken|length)+2) | tostring
          | "DEC-" + (if length < 3 then ("00"+.)[-3:] else . end)
          | select(cites($taken) | not));
def covers($path):
  .path as $p | if .kind == "EXACT_FILE" then $p == $path
    else ($path | startswith(($p | rtrimstr("/")) + "/")) end;
def gap($ck; $a):
  ($ck.gaps[] | select(.key == $a.link.key and .resolution == null)) as $g
  | if ($g.paths | type != "array" or length == 0) then error("gap has no structured location") else . end
  | [$a.scope_extension[]? | select(.unit == $ck.unit_id) | .paths[]] as $extra
  | [$ck.unit_id as $id | .units[] | select($id == "" or .id == $id) | .implementation_refs[]] as $owned
  | [ .implementation.points[] | select(.id | cites($owned))
      | select(.changes as $changes | all(($g.paths - $extra)[]; . as $p | any($changes[]; covers($p))))
      | .id ] as $ids
  | target($ids; $a) as $ref
  | next_dec as $id
  | .schema_version as $v
  | .approach.decisions += [
      {id:$id, implementation_refs:[$ref], mode:"REQUIRED", category:"USER_OR_CONVENTION",
       contract:text($a), basis_refs:[$a.id], user_decision_refs:[$a.id], evidence:[], resolved_gap_refs:[$g.key]}
      # Code locations identify the owner. Only explicitly approved extra files
      # can add file requirements to the decision.
      + (if $v == 2 then {change_refs:[$extra[] | {implementation_ref:$ref, path:.}]} else {} end)];

reduce $answers[] as $a (.;
  if $input[0].event.kind == "DOC_GAP" then gap($checkpoint[0]; $a)
  else escalation($checkpoint[0]; $a) end)
