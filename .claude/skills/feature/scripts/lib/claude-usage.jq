# Normalized telemetry only; never copy request IDs, bodies or tool results.
def ctok: type == "number" and . >= 0 and . == floor;
def cfields: ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"];
def csplit:
  if type != "object" then null
  elif .cache_creation != null and (.cache_creation | type) != "object" then null
  else (.cache_creation // {} | [.ephemeral_5m_input_tokens, .ephemeral_1h_input_tokens]) as $b
  | if all($b[]; . == null or ctok) then $b | map(. // 0) else null end end;
def ccomplete: . as $u | if type != "object" then false else all(cfields[]; $u[.] | ctok) end;
def cvalidsplit: (. | csplit) as $b | if $b != null and (.cache_creation_input_tokens | ctok) and ($b|add) == .cache_creation_input_tokens then $b else null end;
def csum($rows; $field): [$rows[] | .[$field]] | add // 0;
def cpart($kind; $model; $u; $b; $err):
  {kind:$kind, model:($model | if type=="string" and length>0 then . else null end),
   input_tokens:($u.input_tokens | select(ctok) // null),
   output_tokens:($u.output_tokens | select(ctok) // null),
   cache_read_input_tokens:($u.cache_read_input_tokens | select(ctok) // null),
   cache_creation_input_tokens:($u.cache_creation_input_tokens | select(ctok) // null),
   w5:$b[0], w1:$b[1],
   speed:($u.speed // "unreported"), inference_geo:($u.inference_geo // "unreported"), service_tier:($u.service_tier // "unreported"),
   error:$err};
def claude_usage_parts($model; $usage):
  ($usage | if type=="object" then . else {} end) as $u
  | ($u.iterations | if type=="array" then . else [] end) as $its
  | [$its[] | select(type=="object" and .type=="message")] as $main
  | ($u | cvalidsplit) as $top
  | (if ($main|length)>0 and all($main[]; ccomplete and cvalidsplit != null)
     then [([$main[] | cvalidsplit | .[0]]|add), ([$main[] | cvalidsplit | .[1]]|add)] else null end) as $detail
  | (if $usage == null then "USAGE_REQUESTS_MISSING"
     elif ($u|ccomplete|not) then "USAGE_FIELDS_INCOMPLETE"
     elif ($u.iterations != null and ($u.iterations|type)!="array") then "USAGE_ITERATIONS_INVALID"
     elif ($its|length)>0 and (($main|length)==0 or any($main[]; ccomplete|not)
         or any(cfields[]; . as $f | csum($main; $f) != $u[$f])
         or any($main[]; .model != null and .model != $model)) then "USAGE_ITERATIONS_CONFLICT"
     elif $top!=null and $detail!=null and $top!=$detail then "CACHE_TTL_SPLIT_CONFLICT"
     elif $top==null and ($detail==null or ($u|csplit)==null or (($u|csplit|add)>$u.cache_creation_input_tokens) or (($u|csplit) as $partial | $partial[0]>$detail[0] or $partial[1]>$detail[1])) then "CACHE_TTL_SPLIT_MISSING"
     else null end) as $err
  | [cpart("main"; $model; $u; ($top // $detail); $err) + {main_calls:(if ($its|length)==0 then 1 else ($main|length) end)}]
    + [$its[] | if type=="object" and .type=="message" then empty
      elif type=="object" and .type=="advisor_message" then
        . as $a | ($a|cvalidsplit) as $b
        | cpart("advisor"; $a.model;
            ({speed:$u.speed, inference_geo:$u.inference_geo, service_tier:$u.service_tier} + $a); $b;
            (if ($a|ccomplete|not) then "USAGE_FIELDS_INCOMPLETE" elif $b==null then "CACHE_TTL_SPLIT_MISSING" else null end))
      else cpart("unknown";null;{};null;"USAGE_ITERATION_UNKNOWN") end];
# Input part must already be validated. A tier comes from the prompt length of this part only.
def claude_rate_cost($rate):
  def cost_at($r):
    (.input_tokens * $r.input + .cache_read_input_tokens * $r.cache_read + .w5 * $r.cache_write_5m
      + .w1 * $r.cache_write_1h + .output_tokens * $r.output) / 1000000;
  if $rate.kind == "flat" then {cost:cost_at($rate), tier:null, error:null}
  elif .kind == "advisor" then {cost:null, tier:null, error:"PRICING_TIER_ADVISOR_UNVERIFIED"}
  elif .main_calls > 1 then {cost:null, tier:null, error:"PRICING_TIER_ITERATIONS_UNVERIFIED"}
  else (if .input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens <= $rate.threshold_prompt_tokens then "low" else "high" end) as $tier
    | {cost:cost_at($rate[$tier]), tier:$tier, error:null} end;
