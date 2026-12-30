# Compare explicit constraints. A match can stop an append. It never authorizes a
# replacement, selects an option, translates a reply or rewrites either input.
def normalized:
  ascii_downcase | gsub("\\s+"; " ") | sub("^ +"; "") | sub("[ .!?。]+$"; "");
def assertion:
  normalized | sub("^(yes|no|네|아니요)[,，] *"; "");
def clauses:
  splits("[.!?。;]\\s+|[\\r\\n]+") | select(test("\\S"));

# Literal assignments retain the case of the key and value.
def assignment:
  capture("^\\s*(?<name>[\\w.-]+)\\s*[:=]\\s*(?<value>[\\w.-]+?)\\.?\\s*$");

# The complete subject and action are significant, including qualifiers.
def policy:
  assertion
  | (capture("^(?<subject>.+?) (?<mode>(?:(?:may|must|can|should|shall|will|do|does|is|are) (?:not |never )?(?:(?:be )?(?:allowed|permitted|able) to |(?:forbidden|prohibited) (?:to |from ))?|(?:cannot|can['’]t|mustn['’]t|shouldn['’]t|never) ))(?<action>.+)$")
    | {topic:(.subject+" "+.action), denied:(.mode | test("not |never |n['’]t |forbidden |prohibited "))}),
    (capture("^(?<topic>.+?) *(?<mode>할 수 있다|할 수 없다|허용|금지|가능|불가)$")
    | {topic,denied:(.mode | IN("할 수 없다","금지","불가"))});

# Short answers get their subject only from a positive question in the
# checkpoint. Do not infer polarity from the order of the options.
def question_topic:
  normalized
  | if test("^(may|can|should|must|shall|is|are) ") then
      sub("^[a-z]+ "; "") | sub(" (be )?(allowed|permitted|able) to "; " ")
    elif test("할 수 있(나요|습니까|어)$") then sub("할 수 있(나요|습니까|어)$"; "")
    else empty end;

def reply_policies($a):
  [$a.answer | clauses | policy] as $statements
  | $statements[],
    ($a.question | question_topic as $topic
     | $a.answer | normalized
     | capture("^(?<word>yes|no|네|예|아니요|아니오|허용|금지|불가|가능|안 돼)(?<suffix>[,，].+)?$")
     # A preface alone cannot approve an exception. If the text repeats the
     # exact subject, keep both polarities so disagreement stops publication.
     | select(.suffix == null or any($statements[]; .topic == $topic))
     | {topic:$topic,denied:(.word | IN("no","아니요","아니오","금지","불가","안 돼"))});

# Only disjoint upper/lower bounds qualify. Unit conversions preserve equality.
def duration:
  normalized
  | gsub("(?<n>\\d+(?:\\.\\d+)?) *(?<unit>밀리초|초|분|시간) *(?<op>이상|이하|이내|안에)";
         "\(if .op == "이상" then "최소" else "최대" end) \(.n)\(.unit)")
  | match("\\b(within|at most|no more than|at least|no less than|최소|최대) *(\\d+(?:\\.\\d+)?|one|two|three|four|five|six|seven|eight|nine|ten) *(milliseconds?|ms|seconds?|s|minutes?|min|hours?|h|밀리초|초|분|시간)(?![a-z])"; "g")
  | [.captures[].string] as [$op,$value,$unit]
  | (try ($value|tonumber) catch (["zero","one","two","three","four","five","six","seven","eight","nine","ten"]|index($value))) as $n
  | {lower:($op | IN("at least","no less than","최소")),
     ms:($n * (if $unit | test("^(ms|milli|밀리초)") then 1 elif $unit | test("^(s|초)") then 1000
               elif $unit | test("^(m|분)") then 60000 else 3600000 end))};

def reply_claims:
  . as $a | {value:(.answer|assertion), options:[.options[]? | assertion],
    topics:[.question | question_topic], policies:[reply_policies($a)], bounds:[.answer | duration],
    assignments:[.answer | clauses | assignment]};

# A yes/no question can reopen a permission already fixed by the contract.
# An exception or an unrecognised reply to that question needs a manual draft.
def policy_needs_review($reply):
  . as $rule
  | [$reply.policies[] | select(.topic == $rule.topic)] as $same
  | any($same[]; .denied != $rule.denied) or
    ($same == [] and ($reply.topics | index($rule.topic)) != null);

def contradicts($reply):
  assertion as $text
  | if $reply.assignments != [] and any(clauses | assignment; . as $old
       | any($reply.assignments[]; .name == $old.name and .value != $old.value)) then true
    elif ($reply.policies != [] or $reply.topics != []) and any(clauses | policy; policy_needs_review($reply)) then true
    elif $text == $reply.value then false
    elif ($reply.options | index($text)) != null and ($reply.options | index($reply.value)) != null then true
    else $reply.bounds != [] and any(duration; . as $b | any($reply.bounds[];
      .lower != $b.lower and (if .lower then .ms > $b.ms else .ms < $b.ms end))) end;
