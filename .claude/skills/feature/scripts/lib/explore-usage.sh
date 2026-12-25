#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/explore-usage.sh
# 결속된 부모 세션이 직접 띄운 Explore 하위 Agent 의 API 요청별 사용량 — 연결·귀속·원장·요약.
# scripts/lib/bootstrap.sh 가 usage-collect.sh 뒤에 source 한다. 단독 도구는 lib/telemetry.sh·lib/parent-usage.sh·lib/usage-collect.sh 와 함께 source 한다 — 함수·변수 정의뿐이고 모델·훅·네트워크 호출 없음.
#
# 원장: <work_dir>/explore-usage.jsonl (append-only). 식별자·수치·해시·enum·모델 id·경로·사유만 담는다 — 전사 본문·프롬프트·도구 입출력은 없다.
#   row=agent  : 부모의 Agent 호출 하나(session_id:tool_use_id 마다 마지막 행) 또는 호출과 잇지 못한 Explore meta(outcome unlinked, tool_use_id null).
#     outcome = linked | agent_id_missing | transcript_missing | id_conflict | child_excluded | unlinked. 전사의 크기·mtime 이 이 행과 같으면 다시 읽지 않는다.
#     evidence = Agent 자신의 도구 사용 증거. 부모 요청의 귀속은 뒤에 바뀔 수 있어 수집마다 evidence 와 다시 합친다.
#     한 번 linked 인 Agent 는 전사가 사라지거나 바뀌어도 확인한 요청을 잃지 않는다 — 사유는 incomplete 와 수집 기록의 issues 에 남는다.
#   row=request: Agent 의 API 요청 하나(agent_key·message_id 마다 마지막 행). usage_sha 가 바뀔 때만 덧붙인다.
#     부모·자식·다른 Explore 와 겹치는 요청도 그대로 쓰고, 한 번만 세는 판정은 읽을 때 한다(늦게 도착한 관측도 반영된다).
# 증거와 가격은 부모 전사와 같은 정의를 쓴다(_parent_usage_build → usage-evidence.jq·claude-usage.jq).
# =============================================================
EXPLORE_USAGE_SCHEMA_VERSION=1

# 원장 행 배열 → {agents:{key: 마지막 행 + _n(처음 나온 순서)}, requests:{key: 마지막 행}}. 호출과 이어진 Agent 의 옛 unlinked 행은 뺀다.
_EXPLORE_USAGE_LEDGER_JQ='
  def agent_ident: if .tool_use_id == null then "\(.session_id)/\(.agent_id)" else "\(.session_id):\(.tool_use_id)" end;
  def request_ident: "\(.agent_key) \(.message_id)";
  def explore_ledger:
    reduce .[] as $r ({agents: {}, requests: {}};
      if $r.row == "agent" then ($r | agent_ident) as $k | (.agents[$k]._n // (.agents | length)) as $n | .agents[$k] = ($r + {_n: $n})
      elif $r.row == "request" then .requests[$r | request_ident] = $r
      else . end)
    | ([.agents[] | select(.tool_use_id != null and .agent_key != null) | {key: .agent_key, value: true}] | from_entries) as $called
    | .agents |= with_entries(select(.value.outcome != "unlinked" or $called[.value.agent_key] != true));'

# 부모 전사 → 이 세션이 직접 띄운 Agent 호출 {session_id, message_id, tool_use_id, explore, agent_ids, base}
_EXPLORE_USAGE_CALLS_JQ='
  reduce (inputs | select(contains("Agent") or contains("agentId")) | fromjson? | objects
          | select(.isSidechain != true and ((.sessionId // "") == "" or .sessionId == $sid))) as $r ({calls: {}, results: {}};
    [$r.message | objects | .content | arrays | .[] | objects] as $blocks
    | if $r.type == "assistant" then
        reduce ($blocks[] | select(.type == "tool_use" and .name == "Agent" and (.id | type) == "string" and .id != "")) as $t (.;
          (.calls[$t.id].n // (.calls | length)) as $n
          | .calls[$t.id] = {n: $n, message_id: ($r.message.id | strings // null),
                             explore: (($t.input | type) == "object" and $t.input.subagent_type == "Explore")})
      else
        [$r.toolUseResult | objects | .agentId | strings | select(test("^[A-Za-z0-9_-]+$"))] as $ids
        | reduce ([$blocks[] | select(.type == "tool_result")] | select(length == 1) | .[0].tool_use_id | strings) as $id (.; .results[$id] += $ids)
      end)
  | .results as $results
  | .calls | to_entries | sort_by(.value.n)[]
  | {session_id: $sid, message_id: .value.message_id, tool_use_id: .key, explore: .value.explore, agent_ids: ($results[.key] // [] | unique), base: $base}'

# 호출마다 전사를 열지 않고 정할 수 있는 상태 → {ident, session_id, tool_use_id, message_id, agent_id, path, state, parent:{local, other}, last}
#   state = 전사를 봐야 하면 check, 아니면 그 outcome. last = 원장의 마지막 행
_EXPLORE_USAGE_PLAN_JQ='
  ($metas | split("\n") | map(select(length > 0) | split("\t") | {sid: .[0], aid: .[1], path: .[2], meta: (.[3:] | join("\t") | fromjson? // null)})) as $metas
  | ($metas | map({key: "\(.sid):\(.aid)", value: .meta}) | from_entries) as $meta_of
  | ($children[0] | map({key: ., value: true}) | from_entries) as $child
  | $ledger[0].agents as $last
  | [$calls[] | . as $c
     | (.agent_ids | last) as $aid
     | $meta_of["\(.session_id):\($aid)"] as $meta
     | ($parents[0]["\(.session_id):\(.message_id)"] // {feature_ids: []}) as $p
     | (if $fm[0].dispatch[.tool_use_id] != null or any(.agent_ids[]; $child["\($c.session_id):\(.)"]) then "child_excluded"
        elif .explore | not then empty
        elif .agent_ids == [] then "agent_id_missing"
        elif (.agent_ids | length) > 1 then "id_conflict"
        elif ($meta | type) != "object" then "transcript_missing"
        elif $meta.agentType != "Explore" or $meta.toolUseId != .tool_use_id then "id_conflict"
        else "check" end) as $state
     | {session_id, tool_use_id, message_id, agent_id: $aid, path: (if $aid == null then null else "\(.base)\($aid).jsonl" end), state: $state,
        parent: {local: $p.feature_ids, other: ($p.other_feature_evidence == true)}}
     | .ident = agent_ident | .last = $last[.ident]] as $plan
  | ([$calls[] | .session_id as $s | .agent_ids[] | {key: "\($s):\(.)", value: true}] | from_entries) as $claimed
  | ([$calls[] | {key: "\(.session_id):\(.tool_use_id)", value: true}] | from_entries) as $called
  | $plan[],
    ($metas[] | select((.meta | type) == "object" and .meta.agentType == "Explore")
     | "\(.sid):\(.aid)" as $k | select(($claimed[$k] or $child[$k] or $called["\(.sid):\(.meta.toolUseId)"]) | not)
     | {session_id: .sid, tool_use_id: null, message_id: null, agent_id: .aid, path, state: "unlinked", parent: null} | .ident = agent_ident | .last = $last[.ident])'

# Agent 전사 → 부모 파서가 읽을 줄(assistant 레코드는 본 전사의 것처럼, 나머지는 줄 수만). 끝에 신원 판정 {conflict} 를 stderr 로 낸다 — 본문은 파이프로만 흐르고 파일에 쓰지 않는다.
_EXPLORE_USAGE_FEED_JQ='
  foreach (inputs, {end: true}) as $line ({conflict: false};
    if ($line | type) == "object" then .end = true
    else ($line | fromjson? // null) as $r
      | .out = (if ($r | type) == "object" then (if $r.type == "assistant" then ($r | .isSidechain = false | tojson) else "{}" end)
                elif $line | test("\\S") then "!" else "" end)
      | if ($r | type) == "object" and (($r.agentId != null and $r.agentId != $aid) or ($r.sessionId != null and $r.sessionId != $sid) or ($r.isSidechain != null and $r.isSidechain != true))
        then .conflict = true else . end
    end;
    if .end then ({conflict} | stderr | empty) else .out end)'

# 계획·관측·원장 → {agents[], requests[](usage_sha 전), issues[], outcomes}
_EXPLORE_USAGE_ASSEMBLE_JQ='
  def linked_attribution($p; $e):
    (if ($e.local | length) == 0 then {local: [], other: ($p.other or $e.other)} else {local: ($p.local + $e.local | unique), other: ($p.other or $e.other)} end) | ev_attribution;
  $ledger[0] as $old
  | ($seen | map({key: .ident, value: .}) | from_entries) as $seen
  | ($fresh | group_by(.ident) | map({key: .[0].ident, value: .}) | from_entries) as $fresh
  | ([$old.requests[]] | group_by(.agent_key) | map({key: .[0].agent_key, value: .}) | from_entries) as $known
  | [$plan[] | . as $p
     | .last as $l
     | $seen[.ident] as $s
     | (if .state != "check" then .state elif $s.how == "same" then $l.outcome elif $s.how == "missing" then "transcript_missing"
        elif $s.conflict then "id_conflict" else "linked" end) as $found
     | ($s.how == "read" and $found == "linked") as $observed
     | ($l.outcome == "linked" and $found != "linked" and $found != "child_excluded") as $kept
     | ($found == "linked" or $kept) as $linked
     | (if $kept then $l.agent_id else .agent_id end) as $aid
     | (if $aid == null then null else "\(.session_id):\($aid)" end) as $key
     | (if $observed then $fresh[.ident] // [] else [] end) as $rows
     | ($rows | map({key: .message_id, value: true}) | from_entries) as $now_ids
     | [(if $linked then $known[$key] // [] else [] end)[] | select($now_ids[.message_id] | not)] as $rest
     | (if $observed then
          {local: ([$rows[].attribution.feature_ids[]] | unique), other: any($rows[]; .attribution.other_feature_evidence == true)}
          | if ($rest | length) > 0 and $l.evidence != null then {local: (.local + $l.evidence.local | unique), other: (.other or $l.evidence.other)} else . end
        elif $linked then $l.evidence else null end) as $evidence
     | (if $linked then linked_attribution($p.parent; $evidence) else null end) as $attribution
     | {agent: {schema_version: $ver, row: "agent", agent_key: $key, session_id, agent_id: $aid, tool_use_id,
          message_id: (if $kept then $l.message_id else .message_id end), outcome: (if $kept then "linked" else $found end),
          evidence: $evidence, attribution: $attribution, transcript_path: (if $kept then $l.transcript_path else .path end),
          transcript_size: (if $s.how == "read" then $s.size elif $s.how == "same" or $kept then $l.transcript_size else null end),
          transcript_mtime: (if $s.how == "read" then $s.mtime elif $s.how == "same" or $kept then $l.transcript_mtime else null end),
          incomplete: (if $observed then
              (($s.stats.unparsable_lines // 0) - ($s.stats.trailing_unparsable_lines // 0)) as $broken
              | [if ($rest | length) > 0 then "원장의 요청 \($rest | length)건이 지금 전사에 없음" else empty end,
                 if $broken > 0 then "전사 중간의 읽을 수 없는 줄 \($broken)줄" else empty end,
                 if ($s.stats.unidentified_records // 0) > 0 then "message.id 없는 assistant 레코드 \($s.stats.unidentified_records)건" else empty end]
            elif $s.how == "read" and $kept then ["전사의 신원이 이 호출과 맞지 않아 이전에 확인한 요청만 유지"]
            elif $s.how == "same" or $kept then $l.incomplete
            else [] end)},
        last: $l,
        unconfirmed: (if $kept and $s.how != "read" then ["이번 수집에서 다시 확인하지 못함(\($found))"] else [] end),
        requests: [$rows[], ($rest[] | select(.attribution != $attribution)) | del(.ident, .usage_sha) | .attribution = $attribution]}] as $all
  | ($plan | map({key: .ident, value: true}) | from_entries) as $planned
  | ($sessions | map(select(.status == "observed") | {key: .session_id, value: true}) | from_entries) as $readable
  | {agents: [$all[] | .last as $l | .agent | select(. != ($l | if . == null then null else del(._n, .observed_at) end)) | .observed_at = $now],
     requests: [$all[].requests[]],
     outcomes: (reduce $all[].agent.outcome as $o ({linked: 0, agent_id_missing: 0, transcript_missing: 0, id_conflict: 0, unlinked: 0, child_excluded: 0}; .[$o] += 1)),
     issues: ([$all[] | (.agent.incomplete + .unconfirmed) as $r | select(($r | length) > 0) | {agent_key: .agent.agent_key, tool_use_id: .agent.tool_use_id, reasons: $r}]
       + [$old.agents | to_entries[] | select(.value.outcome == "linked" and $readable[.value.session_id] and ($planned[.key] | not)) | .value
          | {agent_key, tool_use_id, reasons: (.incomplete + ["부모 전사에 이 Agent 호출이 지금 없음"])}])}'

# explore_usage_collect <worktree> <work_dir> → 수집 기록의 Explore 부분 JSON. 입력은 <worktree>/<WORK_DIR> 의 결속·요청 기록과 전사, 원장은 <work_dir> 에서 읽고 덧붙인다.
#   {failed:false, sessions:[{session_id, status, unobserved_reason}], outcomes:{…}, read, skipped, appended, issues:[{agent_key, tool_use_id, reasons[]}]}
#   read = 이번에 연 Agent 전사 수, skipped = 크기·mtime 이 그대로라 열지 않은 수.
explore_usage_collect() {
  local tmp rc=0
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/explore-usage.XXXXXX")" || return 1
  _explore_usage_collect "${1%/}" "$2" "$tmp" || rc=1
  rm -rf "$tmp"
  return "$rc"
}
_explore_usage_collect() { # worktree work_dir tmp_dir
  local wt="$1" wd="$2" tmp="$3" in ledger="$2/explore-usage.jsonl" lib line sid tp f body wts=() ident aid path last sig opened=0 skipped=0 out
  lib="$(dirname "${BASH_SOURCE[0]}")"
  in="$(_parent_usage_wd "$wt")"
  [ -d "$in" ] || { echo "[explore-usage] $in 없음" >&2; return 1; }
  while IFS= read -r line; do [ -n "$line" ] && wts+=("$line"); done < <(_parent_usage_feature_worktrees "$wt")
  _parent_usage_feature_map "${wts[@]}" > "$tmp/fm.json" || return 1
  parent_usage_bound_sessions "$in" > "$tmp/bound.jsonl" || return 1

  : > "$tmp/calls.jsonl"; : > "$tmp/metas.tsv"; : > "$tmp/sessions.jsonl"
  while IFS= read -r line; do
    sid="$(jq -r '.session_id' <<< "$line")"; tp="$(jq -r '.transcript_path // empty' <<< "$line")"
    if [ -z "$tp" ] || [ ! -r "$tp" ] || ! jq -nRc --arg sid "$sid" --arg base "${tp%.jsonl}/subagents/agent-" "$_EXPLORE_USAGE_CALLS_JQ" "$tp" > "$tmp/session-calls.jsonl" 2>/dev/null; then
      jq -c '{session_id, status: "unobserved", unobserved_reason: (.unobserved_reason // "전사를 읽거나 파싱하지 못함")}' <<< "$line" >> "$tmp/sessions.jsonl"
      continue
    fi
    jq -c '{session_id, status: "observed", unobserved_reason: null}' <<< "$line" >> "$tmp/sessions.jsonl"
    cat "$tmp/session-calls.jsonl" >> "$tmp/calls.jsonl"
    for f in "${tp%.jsonl}"/subagents/agent-*.meta.json; do
      [ -r "$f" ] || continue
      body=""; IFS= read -r -d '' body < "$f" || true
      aid="${f##*/agent-}"; aid="${aid%.meta.json}"
      printf '%s\t%s\t%s\t%s\n' "$sid" "$aid" "${f%.meta.json}.jsonl" "${body//$'\n'/ }" >> "$tmp/metas.tsv"
    done
  done < "$tmp/bound.jsonl"

  { [ ! -f "$ledger" ] || cat "$ledger"; } | jq -nRc "$_EXPLORE_USAGE_LEDGER_JQ"'[inputs | fromjson? | objects] | explore_ledger' > "$tmp/ledger.json" || return 1
  { [ ! -f "$wd/usage.jsonl" ] || cat "$wd/usage.jsonl"; } \
    | jq -nRc '[inputs | fromjson? | objects | select(.parent_session_id != null and .agent_id != null) | "\(.parent_session_id):\(.agent_id)"] | unique' > "$tmp/children.json" || return 1
  { [ ! -f "$wd/parent-usage.jsonl" ] || cat "$wd/parent-usage.jsonl"; } \
    | jq -nRc 'reduce (inputs | fromjson? | objects | select((.request_key | type) == "string")) as $r ({}; .[$r.request_key] = $r.attribution)' > "$tmp/parents.json" || return 1
  jq -nc --slurpfile calls "$tmp/calls.jsonl" --rawfile metas "$tmp/metas.tsv" --slurpfile children "$tmp/children.json" --slurpfile ledger "$tmp/ledger.json" \
    --slurpfile parents "$tmp/parents.json" --slurpfile fm "$tmp/fm.json" "$_EXPLORE_USAGE_LEDGER_JQ$_EXPLORE_USAGE_PLAN_JQ" > "$tmp/plan.jsonl" || return 1

  : > "$tmp/seen.jsonl"; : > "$tmp/fresh.jsonl"
  jq -r 'select(.state == "check") | .agent_id as $a | [.ident, .session_id, .agent_id, .path, (.last | if .transcript_size != null and .agent_id == $a then "\(.transcript_size) \(.transcript_mtime)" else "none" end)] | join("\t")' \
    "$tmp/plan.jsonl" > "$tmp/check.tsv" || return 1
  while IFS=$'\t' read -r ident sid aid path last; do
    sig="$(_native_usage_stat "$path")"
    if [ "$sig" = "$last" ]; then
      skipped=$((skipped + 1))
      jq -nc --arg i "$ident" '{ident: $i, how: "same"}' >> "$tmp/seen.jsonl"; continue
    fi
    if [ ! -r "$path" ]; then jq -nc --arg i "$ident" '{ident: $i, how: "missing"}' >> "$tmp/seen.jsonl"; continue; fi
    opened=$((opened + 1)); out="$tmp/a$opened"
    mkdir "$out" || return 1
    if ! _parent_usage_build <(jq -nRr --arg sid "$sid" --arg aid "$aid" "$_EXPLORE_USAGE_FEED_JQ" "$path" 2> "$out/identity.json") "$sid" "$tmp/fm.json" "$out" \
        || ! jq -e 'has("conflict")' "$out/identity.json" >/dev/null 2>&1; then
      jq -nc --arg i "$ident" '{ident: $i, how: "missing"}' >> "$tmp/seen.jsonl"; continue
    fi
    jq -nc --arg i "$ident" --arg sig "$sig" --slurpfile id "$out/identity.json" --slurpfile st "$out/stats.json" \
      '($sig | split(" ")) as $s | {ident: $i, how: "read", size: ($s[0] | tonumber), mtime: $s[1], conflict: $id[0].conflict, stats: $st[0]}' >> "$tmp/seen.jsonl" || return 1
    jq -c --arg i "$ident" --arg key "$sid:$aid" --arg tool "${ident#"$sid:"}" --arg aid "$aid" --arg path "$path" --argjson ver "$EXPLORE_USAGE_SCHEMA_VERSION" '
      {ident: $i, schema_version: $ver, row: "request", request_key, session_id, message_id, request_index, agent_key: $key, agent_id: $aid, tool_use_id: $tool, link: "linked", attribution,
       transcript_path: $path, request_at, observed_at, model, service_tier, speed, inference_geo, input_uncached, cache_read, cache_write, cache_write_5m, cache_write_1h, output,
       usage_observation_status, usage_error, cost_kind, estimated_cost_usd, pricing_basis, pricing_tier, pricing_assumptions, side_iterations}' "$out/rows.jsonl" >> "$tmp/fresh.jsonl" || return 1
  done < "$tmp/check.tsv"

  jq -L "$lib" -nc --slurpfile plan "$tmp/plan.jsonl" --slurpfile seen "$tmp/seen.jsonl" --slurpfile fresh "$tmp/fresh.jsonl" --slurpfile ledger "$tmp/ledger.json" --slurpfile sessions "$tmp/sessions.jsonl" \
    --argjson ver "$EXPLORE_USAGE_SCHEMA_VERSION" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 'include "usage-evidence"; '"$_EXPLORE_USAGE_ASSEMBLE_JQ" > "$tmp/out.json" || return 1
  # usage_sha: 관측 시각과 전사 경로를 뺀 행의 해시 — 같은 사실이면 같은 값이라 다시 덧붙이지 않는다
  jq -c '.requests[]' "$tmp/out.json" > "$tmp/requests.jsonl" || return 1
  : > "$tmp/sha"
  if [ -s "$tmp/requests.jsonl" ]; then
    mkdir "$tmp/s" || return 1
    jq -c 'del(.observed_at, .transcript_path)' "$tmp/requests.jsonl" > "$tmp/sha.in" || return 1
    (cd "$tmp/s" && split -l 1 -a 6 ../sha.in p && _parent_usage_sha_tool p*) | awk '{print $1}' > "$tmp/sha"
    [ "$(grep -c . "$tmp/sha")" = "$(grep -c . "$tmp/requests.jsonl")" ] || return 1
  fi
  jq -nc --rawfile h "$tmp/sha" --slurpfile ledger "$tmp/ledger.json" --slurpfile out "$tmp/out.json" "$_EXPLORE_USAGE_LEDGER_JQ"'
    ($h | split("\n")) as $sha
    | (foreach inputs as $r (-1; . + 1; $r + {usage_sha: $sha[.]}) | select(.usage_sha != $ledger[0].requests[request_ident].usage_sha)), $out[0].agents[]' "$tmp/requests.jsonl" > "$tmp/new.jsonl" || return 1
  if [ -s "$tmp/new.jsonl" ]; then cat "$tmp/new.jsonl" >> "$ledger" || return 1; fi
  jq -c --slurpfile sessions "$tmp/sessions.jsonl" --argjson read "$opened" --argjson skipped "$skipped" --argjson appended "$(grep -c . "$tmp/new.jsonl" || true)" \
    '{failed: false, sessions: $sessions, outcomes, read: $read, skipped: $skipped, appended: $appended, issues}' "$tmp/out.json"
}

# explore_usage_summary <work_dir> <feature_id> <child_keys JSON> → usage_summary 의 explore 블록. 전사를 읽지 않는다.
#   child_keys = native_usage_verified_keys 의 "<session_id>:<message_id>" 배열. 요청 하나는 자식 → 부모 → 먼저 연결된 Explore 순으로 한 번만 센다 —
#   빠진 요청은 child_recorded_requests·duplicate_requests 로 세고 금액·토큰에 넣지 않는다.
#   cost_unknown_requests = 본 요청이나 보조 호출 중 금액을 모르는 것이 있는 요청 수. status: 원장 행 없음 = unobserved, 연결 못 한 호출·모르는 금액·불완전 관측이 있으면 partial.
explore_usage_summary() {
  local wd="$1" fid="$2"
  { [ ! -f "$wd/explore-usage.jsonl" ] || cat "$wd/explore-usage.jsonl"; } | jq -nRc --arg fid "$fid" --slurpfile child <(printf '%s\n' "$3") \
    --slurpfile parent <({ [ ! -f "$wd/parent-usage.jsonl" ] || cat "$wd/parent-usage.jsonl"; } | jq -nRc '[inputs | fromjson? | objects | .request_key | strings] | unique') "$_EXPLORE_USAGE_LEDGER_JQ"'
    def num: if type == "number" then . else 0 end;
    def unknown: .cost_kind != "estimated" or (.side_iterations.cost_unknown_iterations // 0) > 0;
    def lookup: map({key: ., value: true}) | from_entries;
    def block($agents):
      {agents: ($agents | length), requests: length,
       input_uncached: (map(.input_uncached | num) | add // 0), cache_read: (map(.cache_read | num) | add // 0), cache_write: (map(.cache_write | num) | add // 0), output: (map(.output | num) | add // 0),
       confirmed_cost_usd: (map((.estimated_cost_usd | num) + (.side_iterations.estimated_cost_usd | num)) | add // 0),
       cost_unknown_requests: (map(select(unknown)) | length),
       unknown_reasons: ([.[] | (select(.cost_kind != "estimated") | .usage_error), .side_iterations.unknown_reasons[]?] | map(strings) | unique)};
    ($child[0] | lookup) as $child | ($parent[0] | lookup) as $parent
    | [inputs | fromjson? | objects] | explore_ledger
    | [.agents[]] as $agents
    | ([$agents[] | select(.outcome == "linked")] | sort_by(._n)) as $linked
    | ($linked | map({key: .agent_key, value: .}) | from_entries) as $by_key
    | (reduce ([.requests[] | select($by_key[.agent_key] != null)] | sort_by([$by_key[.agent_key]._n, .request_index]))[] as $r ({seen: {}, rows: [], child: 0, duplicate: 0};
        if $child[$r.request_key] then .child += 1
        elif $parent[$r.request_key] or .seen[$r.request_key] then .duplicate += 1
        else .seen[$r.request_key] = true | .rows += [$r] end)) as $once
    | def in_kind($kind): .attribution | .kind == $kind and (if $kind == "feature" then .feature_ids == [$fid] elif $kind == "shared" then (.feature_ids | index($fid)) != null else true end);
      def of($kind): [$linked[] | select(in_kind($kind))] as $a | ($a | map(.agent_key) | lookup) as $keys | [$once.rows[] | select($keys[.agent_key])] | block($a);
      def outcomes($o): [$agents[] | select(.outcome == $o)] | length;
    of("feature") as $attributed | of("shared") as $shared | of("unattributed") as $unattributed
    | {linked: ($linked | length), feature: $attributed.agents, shared: $shared.agents, unattributed: $unattributed.agents,
       agent_id_missing: outcomes("agent_id_missing"), transcript_missing: outcomes("transcript_missing"), id_conflict: outcomes("id_conflict"),
       unlinked: outcomes("unlinked"), child_excluded: outcomes("child_excluded"), child_recorded_requests: $once.child, duplicate_requests: $once.duplicate} as $counts
    | {status: (if ($agents | length) == 0 then "unobserved"
                elif $counts.agent_id_missing + $counts.transcript_missing + $counts.id_conflict > 0
                  or any($attributed, $shared, $unattributed; .cost_unknown_requests > 0) or any($linked[]; .incomplete | length > 0) then "partial"
                else "observed" end),
       agents: $counts, attributed: $attributed, shared: $shared, unattributed: $unattributed}'
}
