# Small validator and reviewer fixtures use unordered one-to-one issue matching.
def matches($want):
  . as $issue
  | [ $want | to_entries[]
      | select($mode != "gate" or .key == "action" or .key == "action_any_of")
      | if .key == "code_refs_match" then
          all(.value[]; . as $pattern | any($issue.code_refs[]?; test($pattern)))
        elif (.key | endswith("_any_of")) then
          ($issue[(.key | sub("_any_of$"; ""))] as $v | (.value | index([$v])) != null)
        else ($issue[.key] == .value) end
    ] | all;

def matches_all($wants):
  if ($wants | length) == 0 then length == 0
  else . as $remaining | any(range(length);
    . as $i | ($remaining[$i] | matches($wants[0])) and
    ($remaining | del(.[$i]) | matches_all($wants[1:])))
  end;

$exp[0] as $e
| .[$field] as $issues
| if .verdict == $e.verdict and ($issues | type == "array") and
     ($issues | length) == ($e.issues | length) and ($issues | matches_all($e.issues))
  then true
  else error("verdict=\(.verdict)(기대 \($e.verdict)) issues=\($issues|length)(기대 \($e.issues|length)) 실제: \([$issues[]? | {id,action,category,evidence_type,origin,code_refs}])")
  end
