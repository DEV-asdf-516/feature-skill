# Resolve ownership from the unmodified contract. A record_ref narrows the candidates only.
def target($ids; $a; $input):
  ($ids | unique) as $choices
  | ([$input.answers[] | select(.key == $a.link.key) | .record_ref][0]) as $ref
  | if $ref != null and ($choices | index($ref)) != null then $ref
    elif $ref == null and ($choices | length) == 1 then $choices[0]
    else error("\($a.link.key): cannot identify one contract record. record_ref candidates: \($choices | join(", ")). For changes across records use --record-decision and a draft.") end;

def cites($refs): . as $id | ($refs | index($id)) != null;
def escalation_records($ck; $refs):
  [.design.contracts[] | select(.id | cites($refs)) | .id] as $direct
  | (if $direct != [] then $direct else
      [.design.contracts[] | select(any(.requirement_refs[]; cites($refs))) | .id] end) as $design
  | if $ck.target == "design" then $design
    else [(.implementation.points[], .approach.decisions[]) | select(.id | cites($refs)) | .id] as $impl
    | if $impl != [] then $impl else
        [.implementation.points[] | select(any(.design_refs[]; cites($design))) | .id] end end;

def covers($path):
  .path as $p | if .kind == "EXACT_FILE" then $p == $path
    else ($path | startswith(($p | rtrimstr("/")) + "/")) end;
def gap_target($ck; $g; $a; $input):
  if ($g.paths | type != "array" or length == 0) then error("gap has no structured location") else . end
  | [$a.scope_extension[]? | select(.unit == $ck.unit_id) | .paths[]] as $extra
  | [$ck.unit_id as $id | .units[] | select($id == "" or .id == $id) | .implementation_refs[]] as $owned
  | [ .implementation.points[] | select(.id | cites($owned))
      | select(.changes as $changes | all(($g.paths - $extra)[]; . as $p | any($changes[]; covers($p))))
      | .id ] as $ids
  | {ref:target($ids; $a; $input), extra:$extra, key:$g.key};

def decision_targets($ck; $input; $answers):
  ($input.event.kind == "DOC_GAP") as $gap
  | (if $gap then [$ck.gaps[] | select(.resolution == null)] else $ck.issues end) as $items
  | [$items[] | if $gap then .key else .id end] as $keys
  # The journal matcher emits checkpoint order, including earlier partial replies.
  | if $keys == [] or ($keys | unique | length) != ($keys | length) or $keys != [$answers[].link.key]
    then error("missing or duplicate decision target") else . end
  | [range(0; $keys|length) as $i | $answers[$i] as $a | $items[$i] as $item
   # Worker locations are display text. Only review gaps carry structured
   # contract references in refs, while escalation issues name them directly.
   | [($item.basis_refs[]?, $item.conflict_refs[]?, ($item | select(.link_kind == "REVIEW_ISSUE") | .refs[]?))
       | select(startswith("contract:") or startswith("decision:")) | split(":")[1] | split("/")[0]] as $refs
   | (if $gap then gap_target($ck; $item; $a; $input)
      else {ref:target(escalation_records($ck; $refs); $a; $input)} end) as $t
   | if ($t.ref | startswith("DEC-")) and
        (any(.approach.decisions[]; .id == $t.ref and .mode == "REQUIRED") | not)
     then error("cannot bind a material decision to a delegated expression")
     else $t + {answer:$a, item:$item, refs:$refs} end];
