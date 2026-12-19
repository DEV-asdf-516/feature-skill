#!/usr/bin/env bash
# Optional authoring aid. Does not run any project checks or gate a runner.
# args: original required-ID JSON array, rows [{id, unit, status, evidence}].
set -eu
if [ "$#" != 2 ]; then printf '%s\n' 'usage: bash compare-required-coverage.sh required-ids.json assignment-rows.json' >&2; exit 2; fi
jq -n --slurpfile r "$1" --slurpfile m "$2" '
  def str: type=="string" and test("\\S");
  def ids: [.[] | select(str)];
  def dup: group_by(.) | [ .[] | select(length > 1) | .[0] ];
  if ($r | length)!=1 or ($m | length)!=1 or ($r[0] | type)!="array" or ($m[0] | type)!="array"
    or any($r[0][]; str|not) or any($m[0][]; type!="object" or (.id|str|not))
  then error("expected one required-ID array and one array of objects with IDs")
  else
    ($r[0]|unique) as $required | $m[0] as $rows
    | ($rows|group_by(.id)|map({key:.[0].id,value:.})|from_entries) as $map
    | [$required[] | . as $k | ($map[$k] // []) as $found |
       if ($found|length)==0 then {id:$k, finding:"unassigned"}
       elif ($found|length)>1 then {id:$k, finding:"multiple_accountable_rows", units:[$found[].unit]}
       else $found[0] | {id, unit, status, evidence,
          finding:(if (.unit|str|not) and .status!="approved_exception" then "unassigned"
                   elif (.status | IN("pass","planned","blocked","approved_exception") | not) or (.evidence | str | not) then "evidence_missing"
                   elif .status=="approved_exception" and (.decision|str|not) then "decision_missing"
                   else .status end)}
       end ] as $report
    | {required:($required|length), duplicate_required:($r[0]|dup),
       outside_required:([$map|keys[] | . as $k | select(($required|index($k)) == null)]),
       counts:($report|group_by(.finding)|map({key:.[0].finding,value:length})|from_entries),
       rows:$report}
  end
'
