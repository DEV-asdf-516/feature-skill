#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/usage-collect.sh
# 쓰기 가능한 비용 집계 시점(일반 중단·완료·허용된 재조회·피처 예산 검사)의 사용량 수집 한 번 — 부모 원장 수집, native 호출의 재관측, Explore 수집(lib/explore-usage.sh).
# scripts/lib/bootstrap.sh 가 parent-usage.sh 뒤에 source 한다. 단독 도구는 lib/telemetry.sh·lib/parent-usage.sh 와 함께 source 한다 — 함수 정의뿐이고 모델·훅·네트워크 호출 없음.
#
# 재관측: SubagentStop 훅의 캡처 뒤에 같은 인계 범위의 전사가 늘었으면 usage.jsonl 에 같은 invocation_id 의 observation_revision 행을 덧붙인다(집계는 usage_dedup 이 최신 하나만 쓴다).
#   원장: <work_dir>/native-agent/usage-reobservations.jsonl (append-only, 전사를 한 번 볼 때마다 한 줄 — 식별자·크기·판정뿐이고 본문은 없다).
#   accepted·unchanged 줄이 '확인된 관측'이다: 그 message id 만 다음 포함 판정과 native_usage_verified_keys 에 쓴다.
#   캡처·보고·요청·인계·승인 파일은 읽기만 하고, 워커를 다시 부르거나 결과를 다시 수용하지 않는다.
# =============================================================

_native_usage_stat() { # file → "<size> <mtime>" (없으면 "- -"). 초 아래 자리까지 적어 같은 초의 교체도 가른다
  { [ -f "$1" ] && { stat -c '%s %.9Y' "$1" 2>/dev/null || stat -f '%z %Fm' "$1" 2>/dev/null; }; } || echo '- -'
}

# 전사(stdin)의 그 요청 범위를 다시 읽어 판정한다 → {outcome, reason, message_ids, request_count, settled, usage}
#   $cap[0] = 캡처, $base[0] = 확인된 관측의 message id 배열 | null, $req = 요청 경로
_NATIVE_REOBSERVE_JQ='
  include "native-usage";
  def counted: group_by(.) | map({value: .[0], n: length});
  def missing_from($have): ($have | counted) as $h | any(counted[]; . as $w | any($h[]; .value == $w.value and .n >= $w.n) | not);
  $cap[0] as $c | $base[0] as $verified
  | [inputs | select(test("\\S")) | (fromjson? | objects) // null] as $lines
  | ($lines | map(select(. != null)) | native_handoff($c.session_id; $c.agent_id; $req)) as $h
  | [$h.bound[] | select(.type == "assistant")] as $a
  | ($a | native_usage_block) as $usage
  | ($a | native_message_ids) as $ids
  | ($usage.requests // []) as $requests
  | (if $verified != null then $verified else $c.usage.requests end) as $baseline
  | (if ($lines | length) > 0 and $lines[-1] == null then {outcome: "rejected", reason: "LAST_LINE_INCOMPLETE"}
     elif $h.prompt == null or ($h.prompt.sessionId // $c.session_id) != $c.session_id or ($h.prompt.agentId // $c.agent_id) != $c.agent_id
       then {outcome: "rejected", reason: "IDENTITY_MISMATCH"}
     elif $baseline == null then {outcome: "rejected", reason: "BASELINE_UNVERIFIABLE"}
     elif (if $verified != null then ($verified - $ids | length) > 0 else ($baseline | missing_from($requests)) end)
       then {outcome: "rejected", reason: (if ($requests | length) < ($baseline | length) then "FEWER_REQUESTS" else "REPLACED" end)}
     elif ($requests | length) == ($baseline | length) then {outcome: "unchanged", reason: null}
     else {outcome: "accepted", reason: null} end)
  | . + {message_ids: (if .outcome == "rejected" then [] else $ids end), request_count: ($requests | length),
         settled: ($h.closed and all($lines[]; . != null) and (.reason == null or .reason == "BASELINE_UNVERIFIABLE")), usage: $usage}'

# native_usage_reobserve <worktree> <work_dir> → {failed:false, checked, accepted, unchanged, skipped, issues:[{invocation_id, outcome, reason}]}
#   요청·캡처는 <worktree>/<WORK_DIR> 에서, 원장은 <work_dir> 에서 읽고 쓴다. 마지막 관측과 크기·mtime 이 같거나 범위가 확정된(settled) 요청의 전사는 열지 않는다.
#   issues 는 이번에 읽지 않은 요청까지 포함해 마지막 관측이 rejected·unavailable 인 호출이다 — 그 호출의 확인액은 그대로 두고 부분 관측으로 알린다.
native_usage_reobserve() {
  local tmp rc=0
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/usage-collect.XXXXXX")" || return 1
  _native_usage_reobserve "$1" "$2" "$tmp" || rc=1
  rm -rf "$tmp"
  return "$rc"
}
_native_usage_reobserve() { # worktree work_dir tmp_dir
  local in wd="$2" tmp="$3" ledger="$2/native-agent/usage-reobservations.jsonl" f id transcript request last settled sig revision est
  local requests=() captures=() checked=0 accepted=0 unchanged=0 skipped=0
  in="$(_parent_usage_wd "$1")"
  if [ -f "$wd/usage.jsonl" ]; then
    for f in "$in"/native-agent/requests/*.json; do
      id="${f##*/}"; id="${id%.json}"
      [ -f "$in/native-agent/results/$id.capture.json" ] || continue
      requests+=("$f"); captures+=("$in/native-agent/results/$id.capture.json")
    done
  fi
  : > "$tmp/plan.tsv"; echo '{}' > "$tmp/plan.json"
  if [ "${#requests[@]}" -gt 0 ]; then
    { [ ! -f "$ledger" ] || cat "$ledger"; } | jq -nRc '[inputs | fromjson? | objects] | group_by(.request_id) | map({key: .[0].request_id, value: {
        last: .[-1], message_ids: (map(select(.outcome == "accepted" or .outcome == "unchanged")) | last | .message_ids)}}) | from_entries' > "$tmp/seen.json" || return 1
    jq -nRc "$USAGE_JQ_DEFS"' [inputs | fromjson? | objects] | usage_dedup | map(select(.backend == "claude_native" and (.request_id | type) == "string") | {key: .request_id, value: .}) | from_entries' \
      "$wd/usage.jsonl" > "$tmp/rows.json" || return 1
    jq -nc '[inputs | {key: .request_id, value: .agent_transcript_path}] | from_entries' "${captures[@]}" > "$tmp/transcripts.json" || return 1
    jq -nc --slurpfile seen "$tmp/seen.json" --slurpfile rows "$tmp/rows.json" --slurpfile tps "$tmp/transcripts.json" '
      [inputs | .request_id as $id | select($rows[0][$id] != null)
       | {key: $id, value: {request_path, transcript: $tps[0][$id], row: $rows[0][$id], last: $seen[0][$id].last, message_ids: $seen[0][$id].message_ids}}] | from_entries' \
      "${requests[@]}" > "$tmp/plan.json" || return 1
    jq -r 'to_entries[] | .value as $v | [.key, ($v.transcript // "-"), $v.request_path, (if $v.last == null then "none" else "\($v.last.transcript_size // "-") \($v.last.transcript_mtime // "-")" end),
        ($v.last.settled == true), ($v.row.observation_revision // 0)] | join("\t")' "$tmp/plan.json" > "$tmp/plan.tsv" || return 1
  fi
  while IFS=$'\t' read -r id transcript request last settled revision; do
    sig="$(_native_usage_stat "$transcript")"
    if [ "$settled" = true ] || [ "$sig" = "$last" ]; then skipped=$((skipped + 1)); continue; fi
    checked=$((checked + 1))
    jq -c --arg id "$id" '.[$id].message_ids' "$tmp/plan.json" > "$tmp/base.json" || return 1
    if [ "$sig" = '- -' ]; then
      echo '{"outcome":"unavailable","reason":"TRANSCRIPT_MISSING","message_ids":[],"request_count":null,"settled":false}' > "$tmp/seen-now.json"
    elif ! jq -L "$(dirname "${BASH_SOURCE[0]}")" -nRc --slurpfile cap "$in/native-agent/results/$id.capture.json" --slurpfile base "$tmp/base.json" --arg req "$request" \
        "$_NATIVE_REOBSERVE_JQ" "$transcript" > "$tmp/seen-now.json" 2>/dev/null; then
      echo '{"outcome":"unavailable","reason":"TRANSCRIPT_UNREADABLE","message_ids":[],"request_count":null,"settled":false}' > "$tmp/seen-now.json"
    fi
    case "$(jq -r '.outcome' "$tmp/seen-now.json")" in
      unchanged) unchanged=$((unchanged + 1)) ;;
      accepted)
        accepted=$((accepted + 1)); revision=$((revision + 1))
        jq -c --slurpfile now "$tmp/seen-now.json" '.usage = $now[0].usage' "$in/native-agent/results/$id.capture.json" > "$tmp/capture.json" || return 1
        est="$(claude_native_detailed_cost "$tmp/capture.json")" || return 1
        # 이 호출의 정체성·부가 필드는 지금 유효한 행에서 온다. usage_error 에서 관측 판정 코드를 뺀 나머지가 보고 상태 코드다
        jq -c --arg id "$id" --argjson rev "$revision" --arg now "$(date '+%FT%T%z')" '.[$id].row
          | {schema_version, invocation_id, label, role, model, request_id, exit_code, prompt_bytes, recorded_at: $now, observation_revision: $rev,
             status: ((.usage_error // "") | split("+") | map(select(test("^(?:USAGE|CACHE_TTL|PRICING)_") | not)) | join("+")), extra: del(.usage_breakdown)}
            + with_entries(select(.key == "unit_id" or .key == "worker_generation"))' "$tmp/plan.json" > "$tmp/identity.json" || return 1
        claude_native_usage_row "$tmp/capture.json" "$est" "$(jq -c '.check' <<< "$est")" "$(cat "$tmp/identity.json")" > "$tmp/row.json" || return 1
        cat "$tmp/row.json" >> "$wd/usage.jsonl" || return 1 ;;
    esac
    mkdir -p "$wd/native-agent" || return 1
    jq -c --arg id "$id" --arg sig "$sig" --argjson rev "$revision" --arg now "$(date '+%FT%T%z')" --slurpfile plan "$tmp/plan.json" '($sig | split(" ")) as $s
      | {request_id: $id, invocation_id: $plan[0][$id].row.invocation_id, transcript_size: ($s[0] | if . == "-" then null else tonumber end), transcript_mtime: ($s[1] | if . == "-" then null else . end),
         outcome, reason, revision: $rev, message_ids, request_count, settled, observed_at: $now}' "$tmp/seen-now.json" > "$tmp/line.json" || return 1
    cat "$tmp/line.json" >> "$ledger" || return 1
  done < "$tmp/plan.tsv"
  { [ ! -f "$ledger" ] || cat "$ledger"; } | jq -nRc --slurpfile plan "$tmp/plan.json" --argjson checked "$checked" --argjson accepted "$accepted" --argjson unchanged "$unchanged" --argjson skipped "$skipped" '
    (reduce (inputs | fromjson? | objects) as $l ({}; .[$l.request_id] = $l)) as $last
    | {failed: false, checked: $checked, accepted: $accepted, unchanged: $unchanged, skipped: $skipped,
       issues: [$plan[0] | keys[] | $last[.] | select(.outcome == "rejected" or .outcome == "unavailable") | {invocation_id, outcome, reason}]}'
}

# native_usage_verified_keys <work_dir> → 확인된 자식 요청의 "<parent_session_id>:<message_id>" 배열. 호출마다 마지막 accepted·unchanged 관측의 message id 를 그 usage.jsonl 행의 부모 세션으로 묶는다.
native_usage_verified_keys() {
  local wd="$1" ledger="$1/native-agent/usage-reobservations.jsonl"
  if [ ! -f "$ledger" ] || [ ! -f "$wd/usage.jsonl" ]; then echo '[]'; return 0; fi
  jq -nRc --rawfile usage "$wd/usage.jsonl" "$USAGE_JQ_DEFS"'
    ([$usage | split("\n")[] | fromjson? | objects] | usage_dedup | map(select(.invocation_id != null and .parent_session_id != null) | {key: .invocation_id, value: .parent_session_id}) | from_entries) as $sessions
    | reduce (inputs | fromjson? | objects | select(.outcome == "accepted" or .outcome == "unchanged")) as $l ({}; .[$l.invocation_id] = $l.message_ids)
    | [to_entries[] | $sessions[.key] as $sid | select($sid != null) | .value[] | "\($sid):\(.)"] | unique' "$ledger"
}

# usage_collect <worktree> <work_dir> → 수집 기록 JSON(stdout, <work_dir>/usage-collection.json 에도 쓴다). 각 수집기를 한 번씩 부르고 한 부분의 실패가 다른 부분을 막지 않는다.
#   {collected_at, parent:{failed, sessions[]}, native:{failed, checked, accepted, unchanged, skipped, issues[]}, explore:{failed, sessions[], outcomes, read, skipped, appended, issues[]}} — 실패한 부분은 failed:true 와 reason. 불완전 사유는 usage_summary 가 이 기록에서 읽는다.
usage_collect() {
  local wt="${1%/}" wd="$2" parent native explore
  parent="$(parent_usage_collect "$wt" "$wd")" \
    && parent="$(jq -ce '{failed: false, sessions: [.sessions[] | {session_id, status, requests, not_reobserved, unobserved_reason, parse_stats, incomplete}]}' <<< "$parent")" \
    || parent='{"failed":true,"reason":"수집 실패","sessions":[]}'
  native="$(native_usage_reobserve "$wt" "$wd")" || native='{"failed":true,"reason":"수집 실패","checked":0,"accepted":0,"unchanged":0,"skipped":0,"issues":[]}'
  # Explore 귀속은 이번 부모 원장의 귀속과 이번 자식 행을 읽는다 — 두 수집 뒤에 부른다
  explore="$(explore_usage_collect "$wt" "$wd")" || explore='{"failed":true,"reason":"수집 실패","sessions":[],"outcomes":{},"read":0,"skipped":0,"appended":0,"issues":[]}'
  { printf '%s\n' "$parent" "$native" "$explore"; } | jq -n --arg now "$(date '+%FT%T%z')" 'input as $parent | input as $native | input as $explore | {collected_at: $now, parent: $parent, native: $native, explore: $explore}' > "$wd/usage-collection.json.tmp" \
    && mv "$wd/usage-collection.json.tmp" "$wd/usage-collection.json" && cat "$wd/usage-collection.json"
}
