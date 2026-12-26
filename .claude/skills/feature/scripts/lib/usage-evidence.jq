# Feature evidence from transcript records. Commands are only analysed lexically — nothing here is evaluated or run.
# $fm = {features:[{id, paths, history, requests}], repo_paths, dispatch} (_parent_usage_feature_map).

# ===== Command lexer =====
# Drops comments and heredoc bodies: their text is neither a command nor an operand.
def ev_uncomment: if contains("#") then gsub("(?<q>\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S])|(?<![^\\s;&|()])#[^\\n]*"; .q // "") else . end;
def ev_text:
  . as $s
  | (if contains("<<") | not then null else
       first(match("\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S]|(?<![^\\s;&|()])#[^\\n]*|<<<|<<(?<dash>-?)[ \\t]*(?:\u0027(?<a>[^\u0027\\n]+)\u0027|\"(?<b>[^\"\\n]+)\"|\\\\?(?<c>[A-Za-z_][A-Za-z0-9_.-]*))"; "g")
         | . + {cap: (.captures | map({key: .name, value: .string}) | from_entries)}
         | select(.cap.a != null or .cap.b != null or .cap.c != null)) // null end) as $m
  | if $m == null then ev_uncomment
    else
      ($m.cap.a // $m.cap.b // $m.cap.c) as $end
      | ($s[$m.offset + $m.length:] | split("\n")) as $lines
      | (first(range(1; $lines | length) | select(($lines[.] | if $m.cap.dash == "-" then sub("^\\t+"; "") else . end) == $end)) // null) as $close
      | ($s[:$m.offset] | ev_uncomment) + " " + ($lines[0] + (if $close == null then "" else "\n" + ($lines[$close + 1:] | join("\n")) end) | ev_text)
    end;
# Blanks and shell separators inside quotes (or escaped) move to a private code range, so a quoted text stays one word.
def ev_mask:
  if test("[\u0027\u0022\\\\]") then gsub("(?<q>\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|\\\\[\\s\\S])";
    if .q == "\\\n" then "" else .q | gsub("(?<c>[ \\t\\n;&|()<>])"; .c | explode | map(. + 57344) | implode) end) else . end;
def ev_unmask: explode | map(if . >= 57344 and . < 57472 then . - 57344 else . end) | implode;
def ev_unquote:
  if test("[\u0027\u0022\\\\\uE000-\uE07f]") then
  [match("\u0027(?<s>[^\u0027]*)\u0027|\"(?<d>(?:[^\"\\\\]|\\\\[\\s\\S])*)\"|\\\\(?<e>[\\s\\S])|(?<p>[^\u0027\"\\\\]+|[\u0027\"\\\\])"; "g")
   | .captures | map({key: .name, value: .string}) | from_entries
   | .s // (.d | strings | gsub("\\\\(?<c>[\"\\\\$`])"; .c)) // .e // .p // ""] | join("") | ev_unmask else . end;
def ev_redirections: if contains(">") or contains("<") then gsub("(?:(?<![^\\s;&|()])[0-9]+|&)?(?:>>|>\\||>&|<&|<>|<<<|>|<)[ \\t]*[^\\s;&|()<>]*"; " ") else . end;
def ev_lead_skip: until((.[0] // "") | test("^(?:[A-Za-z_][A-Za-z0-9_]*=.*|(?:env|time|command|exec|nohup)$)") | not; .[1:]);
def ev_base: sub("^.*/"; "");

# Shell invocation words → {body} for -c, {script, args} for a script file, null for anything else.
def ev_shell:
  if (.[0] // "" | test("(?:^|/)(?:ba|z|da)?sh$") | not) then null
  else {rest: .[1:], c: false, end: false}
    | until(.end or ((.rest[0] // "") | test("^[-+].") | not);
        .rest[0] as $o
        | if $o == "--" then .rest |= .[1:] | .end = true
          else .c = (.c or ($o | test("^-[A-Za-z]*c[A-Za-z]*$"))) | .rest = .rest[(if $o | test("^[-+][A-Za-z]*[oO]$") then 2 else 1 end):] end)
    | if .c then {body: (.rest[0] // "")} elif (.rest | length) > 0 then {script: .rest[0], args: .rest[1:]} else null end
  end;

def ev_norm: reduce (split("/")[] | select(. != "" and . != ".")) as $p ([]; if $p == ".." then .[:-1] else . + [$p] end) | "/" + join("/");
def ev_resolve($dir): if startswith("/") then ev_norm elif $dir == null then null else ($dir + "/" + .) | ev_norm end;
def ev_within($roots): . as $p | any($roots[]?; . as $w | $p == $w or ($p | startswith($w + "/")));

# Directory after `cd <args>`; {lost: true} when the target is not a literal directory.
def ev_cd($dir):
  until((.[0] // "") | test("^-[LPe@]+$") | not; .[1:])
  | (if .[0] == "--" then .[1:] else . end)
  | if length != 1 or (.[0] | test("^(?:-.*|~.*|)$|[$`*?\\[]")) then {dir: null, lost: true} else {dir: (.[0] | ev_resolve($dir)), lost: false} end;

# Executed simple commands with the directory each one runs in (dir null = unknown).
# After `&&` a command counts only when the previous one normally succeeds, after `||` only when it is `false`; a cd whose execution is uncertain makes the directory unknown.
def ev_split($cwd; $lost):
  ev_text | ev_mask | ev_redirections
  | reduce match("(?<sep>&&|\\|\\||[;&|\\n()])|(?<seg>[^;&|\\n()]+)"; "g") as $t
      ({run: "yes", st: "unknown", dir: $cwd, lost: $lost, stack: [], out: []};
       if $t.captures[0].string != null then
         $t.captures[0].string as $s
         | if $s == "&&" then .run = ({ok: "yes", fail: "no"}[.st] // "maybe")
           elif $s == "||" then .run = ({ok: "no", fail: "yes"}[.st] // "maybe")
           elif $s == "|" then .
           elif $s == "(" then .stack += [{dir, lost}]
           elif $s == ")" then (if (.stack | length) > 0 then .stack[-1] as $o | .dir = $o.dir | .lost = $o.lost | .stack |= .[:-1] else . end)
           else .run = "yes" | .st = "unknown" end
       else
         ([$t.captures[1].string | splits("[ \\t]+") | select(length > 0)] | ev_lead_skip | map(ev_unquote)) as $w
         | if ($w | length) == 0 then .
           else
             ($w[0] | test("^(?:cd|pushd|popd)$")) as $moves
             | ($moves or (($w[0] | test("^(?:if|then|elif|else|while|until|do|!|\\{)$")) and ($w[1] // "" | test("^(?:cd|pushd|popd)$")))) as $may_move
             | if .run != "yes" then (if .run == "maybe" and $may_move then .dir = null | .lost = true else . end)
               else
                 (if .lost then null else .dir end) as $dir
                 | .lost as $was_lost
                 | ($w | ev_shell) as $sh
                 | .out += (if $sh.body != null then ($sh.body | ev_split($dir; $was_lost)) else [{words: $w, dir: $dir}] end)
                 | .st = ($w[0] | if test("^(?:cd|pushd|popd|export|source|\\.|true|:|unset|echo|printf)$") then "ok" elif . == "false" then "fail" else "unknown" end)
                 | if .lost then .
                   elif $w[0] == "cd" then . + ($w[1:] | ev_cd($dir))
                   elif $may_move then .dir = null | .lost = true
                   else . end
               end
           end
       end)
  | .out;
def ev_commands($cwd): ev_split($cwd; false);

# ===== Runner execution =====
# Command {words, dir} → argument words of the runner it executes, or null.
def ev_runner_args:
  (.words | ev_shell) as $sh
  | if .words[0] | test("(?:^|/)feature-run\\.sh$") then .words[1:]
    elif (.words[0] | test("(?:^|/)feature-skill(?:\\.sh)?$")) and .words[1] == "run" then .words[2:]
    elif $sh.script != null and ($sh.script | test("(?:^|/)feature-run\\.sh$")) then $sh.args
    else null end;
def ev_runner_call($fm):
  .dir as $dir
  | ev_runner_args
  | if . == null then empty
    else . as $a
      | [range(0; $a | length) | if $a[.] == "--feature" then $a[. + 1] // "" elif $a[.] | startswith("--feature=") then $a[.][10:] else empty end
         | select(test("^[A-Za-z0-9._-]+$"))] as $ids
      | [$fm.features[].id] as $known
      | ($a | join(" ")) as $args
      | if $dir == null then {args: $args, local: [], other: false}
        elif ($dir | ev_within($fm.repo_paths) | not) then {args: $args, local: [], other: true}
        else {args: $args, local: ($ids - ($ids - $known) | unique), other: (($ids - $known | length) > 0)} end
    end;

# ===== Path evidence =====
# Options that take the next word as their value, per command: short letters, long names, long names taking two words.
def ev_value_options:
  {grep: {s: "ABCmDdef", l: "regexp|file|include|exclude|exclude-dir|exclude-from|max-count|context|after-context|before-context|label|binary-files|devices|directories"},
   rg: {s: "ABCEMTdefgjmrt", l: "regexp|file|glob|iglob|type|type-not|type-add|max-depth|max-count|max-columns|max-filesize|context|after-context|before-context|replace|sort|sortr|color|colors|threads|encoding|engine|pre|pre-glob|ignore-file|context-separator|field-match-separator|path-separator"},
   sed: {s: "efl", l: "expression|file|line-length"},
   awk: {s: "Fvf", l: "field-separator|assign|file"},
   jq: {s: "fL", l: "from-file|indent|library-path", l2: "arg|argjson|slurpfile|rawfile"},
   head: {s: "nc", l: "lines|bytes"}, tail: {s: "ncbs", l: "lines|bytes|sleep-interval|pid"},
   less: {s: "pPtTbhjkoOxyz", l: "pattern|prompt|tag"}, stat: {s: "fct", l: "format|printf"}, touch: {s: "tdA", l: "date|time"},
   mkdir: {s: "m", l: "mode"}, file: {s: "FmP", l: "separator|magic-file"}, ls: {s: "ITw", l: "ignore|hide|width|tabsize"},
   diff: {s: "xXUCILFW", l: "exclude|unified|context|label|ignore-matching-lines|show-function-line|width"},
   python: {s: "WX", l: ""}, node: {s: "r", l: "require|import|loader"}};
# Words after the command name → {operands, opts[]}: option values are left out, `--name=value` keeps its value.
def ev_operands($o):
  reduce .[] as $x ({operands: [], opts: [], skip: 0, rest: false};
    if .skip > 0 then .skip -= 1
    elif .rest or ($x | test("^-.") | not) then .operands += [$x]
    elif $x == "--" then .rest = true
    elif $x | startswith("--") then
      ($x[2:] | split("=")[0]) as $n
      | .opts += [$n]
      | if $n | test("^(?:" + ($o.l2 // "-") + ")$") then .skip = 2
        elif $n | test("^(?:" + ($o.l // "-") + ")$") then (if $x | contains("=") then . else .skip = 1 end)
        elif $x | contains("=") then .values += [$x | sub("^[^=]*="; "")]
        else . end
    else
      (if ($o.s // "") == "" then null else ($x[1:] | match("[" + $o.s + "]") | .offset) // null end) as $k
      | if $k == null then (if $x | contains("=") then .values += [$x | sub("^[^=]*="; "")] else . end)
        else .opts += [$x[$k + 1:$k + 2]] | (if $k + 2 == ($x | length) then .skip = 1 else . end) end
    end);
# Command {words, dir} → the words that name files.
def ev_file_words:
  .words as $w
  | ($w[0] | ev_base) as $c
  | ev_value_options as $table
  | ({egrep: "grep", fgrep: "grep", python3: "python", cmp: "diff"}[$c] // $c) as $family
  | $table[$family] as $o
  | if $c | test("^(?:ba|z|da)?sh$") then ($w | ev_shell | .script // empty)
    elif $family == "python" or $family == "node" then
      ($w[1:] | (first(range(0; length) as $i | select(.[$i] | startswith("-") | not) | $i) // length) as $n
        | if any(.[:$n][]; test($family | if . == "python" then "^-[A-Za-z]*[cm]" else "^(?:-[ep]+|--eval.*|--print.*)$" end)) then empty
          else ev_operands($o) | .operands[0] // empty end)
    elif $c == "find" then ($w[1:] | until((.[0] // "") | test("^-[HLPEXdsx]+$") | not; .[1:]) | .[:(map(test("^(?:-.*|!|\\()$")) | index(true)) // length][])
    elif $family | test("^(?:grep|rg|sed|awk|jq)$") then
      ($w[1:] | (if $c == "sed" and (index("-i") as $i | $i != null and (.[$i + 1] // "-" | test("^(?:\\..*|)$"))) then index("-i") as $i | .[:$i + 1] + .[$i + 2:] else . end)
        | ev_operands($o)
        | (.values // [])[], (if any(.opts[]; test("^(?:e|f|regexp|expression|file|from-file)$")) or ($family == "rg" and any(.opts[]; . == "files")) then .operands[] else .operands[1:][] end))
    elif $c | test("^(?:cat|head|tail|less|more|wc|ls|stat|file|diff|cmp|cp|mv|rm|mkdir|touch|tee)$") then ($w[1:] | ev_operands($o) | (.values // [])[], .operands[])
    else empty end
  | select(contains("/") and (test("://|^~|[\\s;&|()$`]") | not));

# {path, dir, is_dir} → {local, other}. Only a path written as absolute can point at another repository's worktree, by its <name>-feature-<id> directory.
def ev_path($fm):
  . as $in
  | (.path | ev_resolve($in.dir)) as $p
  | if $p == null then {local: [], other: false}
    else
      [$fm.features[] | . as $f | select($p | ev_within($f.paths)) | .id] as $ids
      | {local: $ids,
         other: (($ids | length) == 0 and ($in.path | startswith("/")) and ($p | ev_within($fm.repo_paths) | not)
                 and any($p | split("/") | (if $in.is_dir or ($in.path | endswith("/")) then . else .[:-1] end)[]; test("^[^-].*-feature-[A-Za-z0-9._-]+$")))}
    end;

# tool_use block → {local, other, runner, runner_calls: [{args, local, other}]}
def ev_tool($fm; $cwd):
  (.name // "" | tostring) as $nm
  | (.input | if type == "object" then . else {} end) as $in
  | (if $nm == "Bash" then $in.command | strings | ev_commands($cwd) else [] end // []) as $cmds
  | [$cmds[] | ev_runner_call($fm)] as $runs
  | [(if $nm | test("^(?:Read|Edit|Write|NotebookEdit|Grep|Glob)$") then
        ($in.file_path, $in.notebook_path, $in.path) | strings | select(. != "") | {path: ., dir: $cwd, is_dir: ($nm == "Grep" or $nm == "Glob")}
      else
        $cmds[] | . as $c | ev_file_words | {path: ., dir: $c.dir, is_dir: ($c.words[0] | ev_base | test("^(?:ls|find|mkdir)$"))}
      end) | ev_path($fm)] as $paths
  | {local: ([($runs, $paths)[].local[]] | unique), other: any(($runs, $paths)[]; .other), runner: (($runs | length) > 0), runner_calls: $runs};

# ===== Delivery records =====
def ev_delivery_texts:
  def texts: strings, (arrays | .[] | strings, (objects | select(.type == "text") | .text | strings));
  if .type == "attachment" then
    .attachment | objects
    | if (.type == "hook_success" or .type == "hook_additional_context") and .hookEvent == "UserPromptSubmit" then .content | texts
      elif .type == "hook_additional_context" and .hookEvent == "PostToolUse" and .hookName == "PostToolUse:Agent" then .content | texts
      elif .type == "queued_command" and .commandMode == "task-notification" then .prompt | texts
      else empty end
  elif .type == "user" and (.origin.kind? == "task-notification" or (.isMeta == true and .origin == null)) then .message | objects | .content | texts
  else empty end;
# Non-assistant record → {local, other, envelope_ids}
def ev_delivery($fm):
  (if .type=="attachment" and (.attachment|type)=="object" and .attachment.hookEvent=="PostToolUse"
   then ($fm.dispatch[(.attachment.toolUseID | strings // "")] // "")
   else null end) as $post_owner
  | [ev_delivery_texts
   | select(contains("[FEATURE-ENVELOPE v1]"))
   | match("(?:^|\\n|\"PostToolUse:(?:Agent|SendMessage)\": )\\[FEATURE-ENVELOPE v1\\] id=(?<r>[^\\s:]+):(?<g>[^\\s:]+):(?<o>[^\\s:]+) feature=(?<f>[A-Za-z0-9._-]+) worktree=(?<w>/[^\\r\\n]*)"; "g")
   | (.captures | map({key: .name, value: .string}) | from_entries)
   | . as $h
   | select($post_owner==null or $post_owner==$h.f)
   | ($h.w | sub("\\s+$"; "") | ev_norm) as $w
   | if any($fm.features[]; .id == $h.f and (.paths | index($w)) != null and (.requests | index($h.r)) != null) then {local: [$h.f], other: false, id: ($h.r + ":" + $h.g + ":" + $h.o)}
     elif $w | ev_within($fm.repo_paths + [$fm.features[].paths[]]) then empty
     else {local: [], other: true, id: null} end]
  | {local: (map(.local[]) | unique), other: any(.[]; .other), envelope_ids: map(.id | strings)};

def ev_attribution:
  {kind: (if (.local | length) == 0 then "unattributed" elif (.local | length) == 1 and (.other | not) then "feature" else "shared" end), feature_ids: .local}
  + (if .other then {other_feature_evidence: true} else {} end);
