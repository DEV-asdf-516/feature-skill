# Render a previously checked set of bindings into a single contract candidate.
def text($a): "User decision \($a.id) — \($a.question) \($a.answer)";
def bind($a): .user_decision_refs = ((.user_decision_refs // []) + [$a.id]);
def escalation($ref; $a):
  if $ref | startswith("DES-") then
    (.design.contracts[] | select(.id == $ref)) |= (bind($a) | .statement += "\n" + text($a))
  elif $ref | startswith("DEC-") then
    (.approach.decisions[] | select(.id == $ref)) |=
      (bind($a) | .contract += "\n" + text($a))
  else
    (.implementation.points[] | select(.id == $ref)) |= (bind($a) | .behavior += "\n" + text($a))
  end;

def next_dec:
  [.approach.decisions[].id] as $taken
  | first(range(1; ($taken|length)+2) | tostring
          | "DEC-" + (if length < 3 then ("00"+.)[-3:] else . end)
          | select(. as $d | $taken | index($d) == null));
def gap($ref; $key; $extra; $a):
  next_dec as $id
  | .schema_version as $v
  | .approach.decisions += [
      {id:$id, implementation_refs:[$ref], mode:"REQUIRED", category:"USER_OR_CONVENTION",
       contract:text($a), basis_refs:[$a.id], user_decision_refs:[$a.id], evidence:[], resolved_gap_refs:[$key]}
      # Code locations identify the owner. Only explicitly approved extra files
      # can add file requirements to the decision.
      + (if $v == 2 then {change_refs:[$extra[] | {implementation_ref:$ref, path:.}]} else {} end)];

def render_decisions($kind; $targets):
  reduce $targets[] as $t (.;
    if $kind == "DOC_GAP" then gap($t.ref; $t.key; $t.extra; $t.answer)
    else escalation($t.ref; $t.answer) end);
