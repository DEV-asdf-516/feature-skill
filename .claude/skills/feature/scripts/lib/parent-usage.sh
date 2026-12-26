#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/parent-usage.sh
# 대화형 부모 오케스트레이터(메인 Claude Code 세션)의 API 요청별 사용량 관측·귀속·보고.
# scripts/lib/bootstrap.sh 가 telemetry.sh 뒤에 source 한다. 단독 도구(scripts/parent-usage.sh 등)는 lib/telemetry.sh 와 함께 직접 source 한다 —
# 함수·변수 정의뿐이고 설정 변수는 WORK_DIR(호출자 값 — 저장소 루트 기준 상대 경로, 없으면 .agent-work)만 읽는다. 모델·훅·네트워크 호출 없음.
#
# 원장: <WORK_DIR>/parent-usage.jsonl (append-only, usage.jsonl 과 분리). 한 행 = 부모 세션의 API 요청 하나(request_key = session_id:message.id).
#   행은 식별자·수치·해시·enum·모델 id·도구 이름·전사 경로만 담는다 — 메시지 본문·프롬프트·도구 입출력·코드·사용자 발화는 복제하지 않는다.
#   같은 request_key 는 usage_sha(usage·귀속·목적·단계의 해시)가 바뀔 때만 다시 쓰고, 읽는 쪽은 request_key 마다 마지막 행을 쓴다(멱등). 전사가 사라지거나 다시 쓰여도 행을 지우지 않는다.
# 전사 파싱(단일 패스, jq -R 스트리밍): type assistant · isSidechain 이 true 가 아님 · message.id 가 비어 있지 않은 레코드만 부모 API 요청이다.
#   같은 message.id 의 레코드는 usage·모델은 마지막 것, tool_use 블록은 tool_use id 로 합친다(스트리밍 레코드마다 블록이 하나씩 실린다 — 새 id 는 덧붙이고 같은 id 는 나중 레코드로 바꾼다).
#   <synthetic>·isApiErrorMessage 는 요청이 아니다(따로 센다). id 없는 assistant 레코드·읽을 수 없는 줄(잘린 마지막 줄 포함)은 세고 뺀다.
#   parse_stats.trailing_unparsable_lines = 끝에 이어진 읽을 수 없는 줄(쓰는 중인 마지막 줄) — unparsable_lines 에서 이것을 뺀 나머지가 중간 손상이다.
#   subagent 전사·sidechain 레코드는 읽지 않는다 — native 자식 사용량은 usage.jsonl 에만 있다.
# 귀속: 요청이 내보낸 tool_use 와 그 요청 직전 구간(앞 요청 뒤의 레코드)이 소비한 tool_result·훅 텍스트의 증거만 쓴다
#   (native dispatch tool_use_id · 러너 실행과 그 결과 · 피처 worktree 안 경로 · 전달 레코드의 봉투 헤더 — 판정은 lib/usage-evidence.jq). 하나면 feature, 여럿이거나 다른 저장소의 피처 증거가 섞이면
#   shared(나누지 않는다), 없으면 unattributed. 다른 저장소의 피처 증거는 attribution.other_feature_evidence: true 로만 남긴다(없으면 키도 없다).
# 비용: telemetry.sh claude_model_pricing 과 native 추정의 TTL 규칙을 그대로 쓴다 — API 표준 요금 환산 추정치이지 구독 청구액이 아니다. 근거가 없으면 unknown(0 달러 아님).
# =============================================================
PARENT_USAGE_SCHEMA_VERSION=1
PARENT_USAGE_UNOBSERVED_DEFAULT_REASON="parent-usage.jsonl 행 없음 — 수집 전이거나 전사를 읽지 못했다"

_parent_usage_wd() { # worktree → 그 worktree 의 WORK_DIR 절대 경로. WORK_DIR 은 저장소 루트 기준 상대 경로다(config.sh) — 피처 지도는 worktree 마다 이 경로를 읽는다
  printf '%s/%s' "${1%/}" "${WORK_DIR:-.agent-work}"
}

_parent_usage_sha_tool() { # stdin 없이 파일 인자들 → "<sha>  <file>" 줄
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

# 피처 지도: worktree 목록 → {features:[{id, paths[], history[{stage, epoch}], requests[]}], repo_paths[], dispatch:{tool_use_id: feature_id}}
#   repo_paths = 첫 worktree 가 속한 저장소의 모든 worktree(main 포함) 루트의 논리·물리 경로. requests = 그 worktree 의 native 요청 id(봉투 헤더 검증용).
#   피처 id = <worktree>/<WORK_DIR>/feature.json 의 feature, 없으면 브랜치 feature/<id>. 둘 다 없는 worktree 는 뺀다.
#   history 의 at(러너의 지역 시각 '%F %T')은 지금 시간대 오프셋으로 epoch 로 바꾼다(단계 결속용 — 관측 근사).
_parent_usage_feature_map() { # worktree...
  local wt wd id br phys hist reqs off tzs f roots
  local files=()
  off="$(date +%z)"
  tzs=$(( (10#${off:1:2} * 3600 + 10#${off:3:2} * 60) ))
  [ "${off:0:1}" = "-" ] && tzs=$(( -tzs ))
  roots="$({ [ $# -eq 0 ] || git -C "$1" worktree list --porcelain 2>/dev/null || true; } | sed -n 's/^worktree //p' \
    | while IFS= read -r wt; do printf '%s\n' "$wt"; (cd "$wt" 2>/dev/null && pwd -P) || true; done)"
  for wt in "$@"; do
    phys="$(cd "$wt" 2>/dev/null && pwd -P)" || continue
    ! grep -qxF -- "$phys" <<< "$roots" || roots+=$'\n'"${wt%/}"
  done
  for wt in "$@"; do
    wt="${wt%/}"
    [ -d "$wt" ] || continue
    wd="$(_parent_usage_wd "$wt")"
    id="$(jq -r '.feature // empty' "$wd/feature.json" 2>/dev/null || true)"
    if [ -z "$id" ]; then
      br="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
      case "$br" in feature/?*) id="${br#feature/}" ;; *) continue ;; esac
    fi
    phys="$(cd "$wt" && pwd -P)" || continue
    hist="$(jq -c '[(.history // [])[] | objects | {stage, at}]' "$wd/run-state.json" 2>/dev/null)" || hist='[]'
    [ -n "$hist" ] || hist='[]'
    files=()
    for f in "$wd"/native-agent/requests/*.json; do [ -f "$f" ] && files+=("$f"); done
    reqs='{"tool_use_ids":[],"requests":[]}'
    if [ "${#files[@]}" -gt 0 ]; then
      reqs="$(jq -cn '[inputs | objects] | {tool_use_ids: [.[].dispatch_attempt | objects | .tool_use_id | strings | select(length > 0)], requests: [.[].request_id | strings]}' "${files[@]}" 2>/dev/null)" \
        || reqs='{"tool_use_ids":[],"requests":[]}'
    fi
    jq -nc --arg id "$id" --arg wt "$wt" --arg phys "$phys" --argjson hist "$hist" --argjson reqs "$reqs" \
      '{id: $id, paths: ([$wt, $phys] | unique), history: $hist} + $reqs'
  done | jq -sc --argjson tz "$tzs" --arg roots "$roots" '
    group_by(.id)
    | map({id: .[0].id, paths: (map(.paths[]) | unique), history: .[0].history, requests: (map(.requests[]) | unique), tool_use_ids: (map(.tool_use_ids[]) | unique)})
    | {features: map({id, paths, requests,
                      history: [.history[] | {stage, epoch: (try ((.at | strptime("%Y-%m-%d %H:%M:%S") | mktime) - $tz) catch null)} | select(.epoch != null)]}),
       repo_paths: ($roots | split("\n") | map(select(length > 0)) | unique),
       dispatch: (map(.id as $i | .tool_use_ids[] | {key: ., value: $i}) | from_entries)}'
}

# 전사 파서(단일 패스) — 행(가격·sha 전)과 마지막 줄 {parse_stats} 를 낸다. 본문은 메모리 안에서 패턴 대조만 하고 내보내지 않는다.
PARENT_USAGE_PARSE_JQ='
  def nnum: type == "number" and . >= 0;
  def empty_span: {consumed: [], feats: [], other: false, env: [], compact: false, compactions: []};
  def tooluse($cwd):
    (.name // "" | tostring) as $nm
    | (.id // "" | tostring) as $tid
    | (.input | if type == "object" then . else {} end) as $in
    | ($in.command | if type == "string" then . else "" end) as $cmd
    | ([$in.file_path, $in.path, $in.notebook_path] | map(strings) | .[0] // "") as $path
    | ($fm.dispatch[$tid] // null) as $disp
    | ev_tool($fm; $cwd) as $ev
    | {id: $tid,
       cls: (if $nm == "Agent" or $nm == "SendMessage" then (if $disp != null then "dispatch" else "exploration" end)
             elif $nm == "AskUserQuestion" then "user_decision"
             elif ($nm == "Edit" or $nm == "Write") and ($ev.local | length) > 0 and ($path | test("(^|/)(request\\.txt|contract-draft\\.toon|decisions\\.jsonl)$")) then "contract_authoring"
             elif $ev.runner then (if any($ev.runner_calls[]; .args | test("--(contract-impact|cost-report)")) then "state_check" else "runner_invocation" end)
             elif $nm == "Bash" and ($cmd | test("native-continuation\\.sh[\"\\x27]?\\s+status|run-state\\.json|live\\.log|native-agent/continuation/")) then "state_check"
             elif $nm == "Read" and ($path | test("(^|/)(run-state\\.json|live\\.log)$|/native-agent/continuation/")) then "state_check"
             else "exploration" end),
       feats: (([$disp // empty] + $ev.local) | unique), other: $ev.other, runner_calls: $ev.runner_calls,
       ref: (if $nm != "Read" then null
             elif ($path | test("/(\\.claude/skills/feature|versions/[0-9a-f]{40,64}-[^/]+)/SKILL\\.md$")) then "SKILL.md"
             elif ($path | test("/(\\.claude/skills/feature|versions/[0-9a-f]{40,64}-[^/]+)/references/[^/]+$")) then ("references/" + ($path | sub("^.*/"; "")))
             elif ($path | test("(^|/)conventions\\.md$")) then ("conventions.md" + (if ($ev.local | length) > 0 then "@" + $ev.local[0] else "" end))
             else null end)};
  def absorb($r; $runners):
    ([$r.message | objects | .content | arrays | .[] | objects | select(.type == "tool_result") | .tool_use_id | strings]) as $tr
    | ($r | ev_delivery($fm)) as $env
    | [$tr[] | $runners[.] // empty] as $ran
    | .consumed += $tr
    | .feats += ([$tr[] | $fm.dispatch[.] // empty] + [$ran[].local[]] + $env.local)
    | .other = (.other or $env.other or any($ran[]; .other))
    | .env += $env.envelope_ids
    | .compact = (.compact or $r.isCompactSummary == true
                  or ($r.type == "attachment" and ((($r.attachment | objects | .hookName) // "") == "SessionStart:compact")))
    | .compactions += (if $r.type == "system" and $r.subtype == "compact_boundary" then
                         [($r.compactMetadata | objects) // {} | {trigger: (.trigger // null), pre_tokens: (.preTokens // null), post_tokens: (.postTokens // null)}]
                       else [] end);
  def ctx3: if ([.input_tokens, .cache_read_input_tokens, .cache_creation_input_tokens] | all(nnum))
            then [.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens] else [] end;
  def epoch_of: try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null;
  reduce inputs as $line (
    {order: [], req: {}, runners: {}, pend: empty_span, st: {lines: 0, unparsable_lines: 0, trailing_unparsable_lines: 0, sidechain_records: 0, foreign_session_records: 0, synthetic_records: 0, unidentified_records: 0}};
    .st.lines += 1
    | ($line | try fromjson catch null) as $r
    | if ($r | type) == "object" then .st.trailing_unparsable_lines = 0
      elif $line | test("\\S") then .st.trailing_unparsable_lines += 1 | .st.unparsable_lines += 1
      else . end
    | if ($r | type) != "object" then .
      elif $r.isSidechain == true then .st.sidechain_records += 1
      # The bound path may be an alias, but its explicit session IDs may not.
      # Filter before deduplication AND evidence absorption; legacy rows may omit the ID.
      elif $r.sessionId != null and $r.sessionId != "" and $r.sessionId != $sid then .st.foreign_session_records += 1
      elif $r.type == "assistant" then
        (($r.message | objects) // {}) as $m
        | if ($m.model // "") == "<synthetic>" or $r.isApiErrorMessage == true then .st.synthetic_records += 1
          elif ($m.id | type) != "string" or $m.id == "" then .st.unidentified_records += 1
          else
            $m.id as $id
            | [$m.content | arrays | .[] | objects | select(.type == "tool_use") | tooluse($r.cwd | strings // null)] as $tools
            | (if .req[$id] == null then
                 .order += [$id]
                 | .req[$id] = {idx: ((.order | length) - 1), span: .pend}
                 | .pend = empty_span
               else . end)
            | .req[$id] |= (. + {at: ($r.timestamp // null), usage: $m.usage, model: ($m.model // null),
                                     rid: ($r.requestId // null), ver: ($r.version // null), effort: ($r.effort | strings // null)}
                | .tools = (reduce $tools[] as $t ((.tools // []);
                    if $t.id != "" and any(.[]; .id == $t.id) then map(if .id == $t.id then $t else . end) else . + [$t] end)))
            | if ($tools | length)==0 then . else
                .runners = (reduce ($tools[] | select(.id != "")) as $t (.runners;
                  if ($t.runner_calls | length) > 0 then .[$t.id] = {local: ($t.runner_calls | map(.local[]) | unique), other: any($t.runner_calls[]; .other)} else del(.[$t.id]) end))
              end
          end
      elif $r.type=="user" or $r.type=="attachment" or $r.isCompactSummary==true or
           ($r.type=="system" and $r.subtype=="compact_boundary") or ($r.message|type=="object")
      then .runners as $runners | .pend |= absorb($r; $runners)
      else . end)
  | . as $S
  | ($S.order[] as $id | $S.req[$id] as $q
     | ($q.usage | type == "object") as $uo
     | (if $uo then $q.usage else {} end) as $u
     | $u.iterations as $it
     | (if ($uo | not) then []
        elif $it == null or $it == [] then ($u | ctx3)
        elif ($it | type) != "array" then []
        else [$it[] | objects | select(.type == "message") | ctx3[]] end) as $calls
     | claude_usage_parts($q.model; $q.usage) as $parts
     | ($parts | map(select(.kind == "main")) | first
        | if .error == "USAGE_ITERATIONS_CONFLICT" then .error = "USAGE_ITERATION_MISMATCH" else . end) as $main
     | (if ($uo | not) then {s: "unavailable", e: "USAGE_UNAVAILABLE"}
        elif (["USAGE_FIELDS_INCOMPLETE", "USAGE_ITERATION_MISMATCH", "USAGE_ITERATIONS_INVALID"] | index($main.error)) != null
          then {s: "partial", e: $main.error}
        else {s: "transcript", e: null} end) as $obs
     | $q.tools as $tools
     | ([$tools[].cls] | unique) as $cls
     | (([$tools[].feats[]] + $q.span.feats) | unique) as $feats
     | ({local: $feats, other: ($q.span.other or any($tools[]; .other))} | ev_attribution) as $attribution
     | $attribution.kind as $kind
     | ($calls | max) as $ctx
     | ($u.output_tokens | if nnum then . else null end) as $out
     | ($q.at | if type == "string" then epoch_of else null end) as $ep
     | {schema_version: $ver,
        request_key: ($sid + ":" + $id), session_id: $sid, message_id: $id, request_id: $q.rid, request_index: $q.idx,
        transcript_path: $tp, claude_code_version: $q.ver, request_at: $q.at, observed_at: $now,
        model: $q.model, effort: $q.effort,
        service_tier: ($u.service_tier // null), speed: ($u.speed // null), inference_geo: ($u.inference_geo // null),
        input_uncached: ($u.input_tokens | if nnum then . else null end),
        cache_read: ($u.cache_read_input_tokens | if nnum then . else null end),
        cache_write: ($u.cache_creation_input_tokens | if nnum then . else null end),
        cache_write_5m: $main.w5,
        cache_write_1h: $main.w1,
        output: $out,
        context_calls: $calls, context: $ctx,
        cost_usd: null,
        usage_observation_status: $obs.s, usage_error: $obs.e,
        attribution: $attribution,
        purpose: (if $q.span.compact then "compaction_recovery"
                  elif ($cls | length) == 1 then $cls[0]
                  elif ($cls | length) > 1 then "mixed"
                  elif ($q.span.feats | length) > 0 then "result_report"
                  else "unknown" end),
        stage: (if $kind != "feature" or $ep == null then null
                else ([$fm.features[] | select(.id == $feats[0]) | .history[] | select(.epoch <= $ep)] | last | .stage // null) end),
        tool_calls: ($tools | length),
        tool_counts: (reduce $tools[] as $t ({}; .[$t.cls] += 1)),
        emitted_tool_use_ids: [$tools[].id | select(. != "")],
        consumed_tool_use_ids: ($q.span.consumed | unique),
        envelope_ids: ($q.span.env | unique),
        large_context_short_output: ($ctx != null and $out != null and $ctx >= $large and $out <= $short),
        compactions: $q.span.compactions,
        reference_reads: [$tools[].ref | strings],
        _main: $main,
        _sides: [$parts[] | select(.kind != "main")]}),
    {parse_stats: ($S.st + {requests: ($S.order | length)})}'

# 가격 패스 — 행마다 본 요청과 보조 호출(side iteration)을 따로 환산한다. $prices = {model: 가격 JSON}(claude_model_pricing 출력).
#   estimated: 가격표 모델 · 5m+1h = 캐시 쓰기 · service_tier standard/미보고 · speed fast 아님 · inference_geo us 아님. 아니면 unknown + 사유(0 달러 아님).
#   단가 적용과 구간 선택은 claude-usage.jq 의 claude_rate_cost 가 한다. pricing_tier = 본 요청에 쓴 구간(low | high, 단일 요금·unknown 은 null).
PARENT_USAGE_PRICE_JQ='
  def nnum: type == "number" and . >= 0;
  def price($p):
    if . == null then {kind: "unknown", err: "USAGE_FIELDS_INCOMPLETE", cost: null}
    elif .error != null then {kind: "unknown", err: .error, cost: null}
    elif ([.input_tokens, .cache_read_input_tokens, .cache_creation_input_tokens, .output_tokens] | all(nnum) | not) then {kind: "unknown", err: "USAGE_FIELDS_INCOMPLETE", cost: null}
    elif $p == null then {kind: "unknown", err: "PRICING_MODEL_UNKNOWN", cost: null}
    elif ((.w5 // 0) + (.w1 // 0)) != .cache_creation_input_tokens then {kind: "unknown", err: "CACHE_TTL_SPLIT_MISSING", cost: null}
    elif (.service_tier // "standard") != "standard" and .service_tier != "unreported" then {kind: "unknown", err: "SERVICE_TIER_UNPRICED", cost: null}
    elif (.speed // "standard") != "standard" and .speed != "unreported" then {kind: "unknown", err: "SPEED_FAST", cost: null}
    elif .inference_geo == "us" then {kind: "unknown", err: "INFERENCE_GEO_US", cost: null}
    else claude_rate_cost($p) | {kind: (if .error == null then "estimated" else "unknown" end), err: .error, cost, tier} end;
  if .request_key == null then .
  else
    . as $m
    | (if $m.usage_observation_status == "transcript" then ($m._main | price($prices[$m.model // ""] // null)) else {kind: "unknown", err: $m.usage_error, cost: null} end) as $c
    | $m._main as $mu
    | [$m._sides[] | . as $s | ($s | price($prices[$s.model // ""] // null)) +
         {model: $s.model, advisor: ($s.kind == "advisor"), input: $s.input_tokens, cache_read: $s.cache_read_input_tokens,
          cache_write: $s.cache_creation_input_tokens, output: $s.output_tokens}] as $side
    | del(._main, ._sides)
    | .estimated_cost_usd = $c.cost
    | .cost_kind = $c.kind
    | .usage_error = (.usage_error // $c.err)
    | .pricing_basis = (if $c.kind == "estimated" then $prices[$m.model].basis else null end)
    | .pricing_tier = $c.tier
    | .pricing_assumptions = (["API 표준 요금 환산 추정치(구독 사용량·실제 청구액 아님)"]
        + (if $c.kind == "estimated" and ($mu.speed == null or $mu.speed == "unreported") then ["speed 미보고 요청은 standard 로 가정"] else [] end)
        + (if $c.kind == "estimated" and ($mu.inference_geo == null or $mu.inference_geo == "unreported") then ["inference_geo 미보고 요청은 표준 요금(US 전용 아님)으로 가정"] else [] end))
    | .side_iterations = {count: ($side | length), advisor_count: ($side | map(select(.advisor)) | length), models: ([$side[].model | strings] | unique),
        input_uncached: ($side | map(.input | select(nnum)) | add // 0), cache_read: ($side | map(.cache_read | select(nnum)) | add // 0),
        cache_write: ($side | map(.cache_write | select(nnum)) | add // 0), output: ($side | map(.output | select(nnum)) | add // 0),
        estimated_cost_usd: (if ($side | length) == 0 then 0 else ($side | map(.cost | numbers) | add // 0) end),
        cost_unknown_iterations: ($side | map(select(.kind != "estimated")) | length),
        unknown_reasons: ([$side[] | select(.kind != "estimated") | .err] | unique),
        by_model: ([$side[] | select(.model != null)] | group_by(.model) | map({
          key: .[0].model,
          value: {advisor_iterations: (map(select(.advisor)) | length), estimated_cost_usd: (map(.cost | numbers) | add),
                  cost_unknown_iterations: (map(select(.kind != "estimated")) | length)}
        }) | from_entries)}
    | ._sha_input = ([.model, .effort, .speed, .service_tier, .inference_geo, .request_at, .input_uncached, .cache_read, .cache_write, .cache_write_5m, .cache_write_1h, .output, .context_calls,
                      .usage_observation_status, .usage_error, .cost_kind, .estimated_cost_usd, .pricing_basis, .pricing_assumptions, .side_iterations,
                      .emitted_tool_use_ids, .consumed_tool_use_ids, .envelope_ids, .compactions, .attribution, .purpose, .stage] | tojson)
  end'

# 한 전사 → <out_dir>/rows.jsonl(가격·usage_sha 포함, 저장 전) + <out_dir>/stats.json. 전사는 읽기만 한다.
_parent_usage_build() { # transcript session_id feature_map_file out_dir
  local tp="$1" sid="$2" fm="$3" out="$4" m p prices='{}' now n
  [ -r "$tp" ] || return 1
  now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  jq -L "$(dirname "${BASH_SOURCE[0]}")" -nRc --slurpfile fmv "$fm" --arg sid "$sid" --arg tp "$tp" --arg now "$now" --argjson ver "$PARENT_USAGE_SCHEMA_VERSION" \
    --argjson large "${PARENT_LARGE_CONTEXT_TOKENS:-200000}" --argjson short "${PARENT_SHORT_OUTPUT_TOKENS:-500}" \
    'include "claude-usage"; include "usage-evidence"; $fmv[0] as $fm | '"$PARENT_USAGE_PARSE_JQ" < "$tp" > "$out/parsed.jsonl" || return 1
  jq -c 'select(.parse_stats != null) | .parse_stats' "$out/parsed.jsonl" > "$out/stats.json" || return 1
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    p="$(claude_model_pricing "$m")" || continue
    prices="$(jq -c --arg m "$m" --argjson p "$p" '. + {($m): $p}' <<< "$prices")" || return 1
  done < <(jq -r 'select(.request_key != null) | .model, (._sides[]?.model) | strings' "$out/parsed.jsonl" | sort -u)
  jq -c -L "$(dirname "${BASH_SOURCE[0]}")" --argjson prices "$prices" 'include "claude-usage"; select(.request_key != null) | '"$PARENT_USAGE_PRICE_JQ" "$out/parsed.jsonl" > "$out/priced.jsonl" || return 1
  # usage_sha: 행마다 전사에서 온 사실(토큰·호출 크기·도구 id·봉투 id·압축)과 그 증거로 정해지는 귀속·목적·단계의 정규 문자열 해시 — 관측 시각은 넣지 않는다.
  #   같은 전사·같은 원장이면 값이 그대로라 멱등이고, 증거가 늦게 생겨 귀속·목적이 바뀌면 해시가 달라져 새 행이 유효 행이 된다.
  : > "$out/sha"
  if [ -s "$out/priced.jsonl" ]; then
    mkdir -p "$out/s" || return 1
    jq -r '._sha_input' "$out/priced.jsonl" > "$out/sha.in" || return 1
    (cd "$out/s" && split -l 1 -a 6 ../sha.in p && find . -type f -name 'p*' | sort | xargs -n 500 sh -c 'if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi' _) \
      | awk '{print $1}' > "$out/sha" || return 1
    n="$(grep -c . "$out/sha" || true)"
    [ "$n" = "$(grep -c . "$out/priced.jsonl" || true)" ] || return 1
  fi
  jq -nc --rawfile h "$out/sha" '($h | split("\n") | map(select(length > 0))) as $hs
    | foreach inputs as $r (-1; . + 1; $r + {usage_sha: $hs[.]} | del(._sha_input))' "$out/priced.jsonl" > "$out/rows.jsonl"
}

# parent_usage_bound_sessions <work_dir> → JSON 줄 {session_id, transcript_path|null, transcript_exists, sources[], unobserved_reason|null}
#   결속 = parent-sessions.jsonl(러너 시작 기록) · native 요청의 dispatch_attempt.session_id · 이어가기 기록의 owner.session_id.
#   전사 = dispatch_attempt.transcript_path(훅 입력), 없으면 ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/*/<session_id>.jsonl 이 정확히 하나일 때만.
parent_usage_bound_sessions() {
  local wd="$1" f line sid tp n m reason
  local reqs=() conts=() matches=()
  for f in "$wd"/native-agent/requests/*.json; do [ -f "$f" ] && reqs+=("$f"); done
  for f in "$wd"/native-agent/continuation/*.json; do [ -f "$f" ] && conts+=("$f"); done
  {
    [ ! -f "$wd/parent-sessions.jsonl" ] || jq -cR 'fromjson? | objects | select((.session_id | type) == "string" and .session_id != "") | {sid: .session_id, src: "runner", tp: null, at: (.started_at // "")}' "$wd/parent-sessions.jsonl"
    [ "${#reqs[@]}" -eq 0 ] || jq -c '.dispatch_attempt | objects | select((.session_id | type) == "string" and .session_id != "")
      | {sid: .session_id, src: "native_dispatch", tp: ((.transcript_path | strings | select(. != "")) // null), at: (.at // "")}' "${reqs[@]}" 2>/dev/null
    [ "${#conts[@]}" -eq 0 ] || jq -c '.owner | objects | select((.session_id | type) == "string" and .session_id != "") | {sid: .session_id, src: "continuation", tp: null, at: ""}' "${conts[@]}" 2>/dev/null
  } | jq -sc 'group_by(.sid) | map({session_id: .[0].sid, sources: (map(.src) | unique), transcript_path: (map(select(.tp != null)) | sort_by(.at) | last | .tp // null)}) | .[]' \
    | while IFS= read -r line; do
        sid="$(jq -r '.session_id' <<< "$line")"; tp="$(jq -r '.transcript_path // empty' <<< "$line")"; reason=""
        if [ -z "$tp" ]; then
          case "$sid" in
            *[!A-Za-z0-9._-]*|'') reason="세션 id 에 허용하지 않는 문자가 있어 전사를 찾지 않는다" ;;
            *)
              matches=()
              for m in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$sid".jsonl; do [ -f "$m" ] && matches+=("$m"); done
              n="${#matches[@]}"
              if [ "$n" -eq 1 ]; then tp="${matches[0]}"
              elif [ "$n" -eq 0 ]; then reason="전사 파일을 찾지 못함(${CLAUDE_CONFIG_DIR:-\$HOME/.claude}/projects/*/$sid.jsonl 0개)"
              else reason="전사 파일 후보가 ${n}개 — 임의로 고르지 않는다"; fi ;;
          esac
        fi
        jq -c --arg tp "$tp" --arg r "$reason" --argjson ex "$( [ -n "$tp" ] && [ -f "$tp" ] && echo true || echo false)" \
          '. + {transcript_path: (if $tp == "" then null else $tp end), transcript_exists: $ex, unobserved_reason: (if $r == "" then null else $r end)}' <<< "$line"
      done
}

# parent_usage_session_bound <work_dir> <session_id> → 0 이면 그 세션이 피처에 결속돼 있다: 위의 결속 세션 + 요청의 owner_session_id.
#   압축 복구(scripts/feature-recovery.sh)와 훅의 버전 선택(lib/manage/hook-route.sh)이 이 판정을 같이 쓴다.
parent_usage_session_bound() {
  local f
  parent_usage_bound_sessions "$1" | jq -e --arg s "$2" 'select(.session_id == $s)' >/dev/null 2>&1 && return 0
  for f in "$1"/native-agent/requests/*.json; do
    [ -f "$f" ] && [ "$(jq -r '.owner_session_id // ""' "$f" 2>/dev/null)" = "$2" ] && return 0
  done
  return 1
}

# parent_usage_rows <transcript.jsonl> <session_id> <feature_map.json> → JSON 줄(DES-001 행, 저장 전)
parent_usage_rows() {
  local tmp rc=0
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/parent-usage.XXXXXX")" || return 1
  _parent_usage_build "$1" "$2" "$3" "$tmp" && cat "$tmp/rows.jsonl" || rc=1
  rm -rf "$tmp"
  return "$rc"
}

# 피처 지도용 worktree 목록: 그 저장소의 feature/* 브랜치 worktree + 자신
_parent_usage_feature_worktrees() { # worktree
  printf '%s\n' "${1%/}"
  git -C "$1" worktree list --porcelain 2>/dev/null | awk '/^worktree /{p=substr($0,10)} /^branch refs\/heads\/feature\//{print p}' || true
}

# 결속 세션의 전사를 읽어 행을 만든다(저장하지 않는다). stdout = 행 JSON 줄, <out_dir>/sessions.jsonl = 세션별 관측 결과
_parent_usage_observe() { # worktree out_dir
  local wt="${1%/}" out="$2" wd line sid tp i=0 wts=()
  wd="$(_parent_usage_wd "$wt")"
  while IFS= read -r line; do [ -n "$line" ] && wts+=("$line"); done < <(_parent_usage_feature_worktrees "$wt")
  _parent_usage_feature_map "${wts[@]}" > "$out/fm.json" || return 1
  : > "$out/sessions.jsonl"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    i=$((i + 1))
    sid="$(jq -r '.session_id' <<< "$line")"; tp="$(jq -r '.transcript_path // empty' <<< "$line")"
    mkdir -p "$out/s$i" || return 1
    if [ -n "$tp" ] && [ -r "$tp" ] && _parent_usage_build "$tp" "$sid" "$out/fm.json" "$out/s$i" 2>/dev/null; then
      cat "$out/s$i/rows.jsonl"
      jq -c --slurpfile st "$out/s$i/stats.json" '. + {status: "observed", parse_stats: ($st[0] // null)}' <<< "$line" >> "$out/sessions.jsonl"
    else
      jq -c --arg r "$( [ -n "$tp" ] && echo "전사를 읽거나 파싱하지 못함" || echo "")" \
        '. + {status: "unobserved", unobserved_reason: (.unobserved_reason // (if $r == "" then null else $r end))}' <<< "$line" >> "$out/sessions.jsonl"
    fi
  done < <(parent_usage_bound_sessions "$wd")
}

# parent_usage_collect <worktree> [work_dir] → <work_dir>(기본: 그 worktree 의 WORK_DIR)/parent-usage.jsonl 에 새 요청·바뀐 요청의 행만 덧붙인다. stdout = 수집 요약 JSON
#   sessions[].incomplete = 이번 수집이 그 세션을 온전히 읽지 못한 이유(전사를 읽지 못함·원장 요청이 지금 전사에 없음·중간 손상 줄·id 없는 assistant 레코드) — 비면 온전하다.
#   원장에 행이 있어도 그 뒤의 지출은 원장에 없을 수 있다. 끝에 이어진 읽을 수 없는 줄은 쓰는 중인 줄이라 이유가 아니다.
parent_usage_collect() {
  local wt="${1%/}" wd ledger tmp rc=0
  wd="$(_parent_usage_wd "$wt")"; ledger="${2:-$wd}/parent-usage.jsonl"
  [ -d "$wd" ] || { echo "[parent-usage] $wd 없음" >&2; return 1; }
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/parent-usage.XXXXXX")" || return 1
  if _parent_usage_observe "$wt" "$tmp" > "$tmp/rows.jsonl"; then
    if [ -f "$ledger" ]; then
      jq -nRc 'reduce (inputs | fromjson? | objects | select((.request_key | type) == "string")) as $r ({}; .[$r.request_key] = $r.usage_sha)' "$ledger" > "$tmp/known.json" || rc=1
    else
      echo '{}' > "$tmp/known.json"
    fi
    if [ "$rc" = 0 ]; then
      jq -c --slurpfile k "$tmp/known.json" 'select($k[0][.request_key] != .usage_sha)' "$tmp/rows.jsonl" > "$tmp/new.jsonl" || rc=1
    fi
    if [ "$rc" = 0 ] && [ -s "$tmp/new.jsonl" ]; then cat "$tmp/new.jsonl" >> "$ledger" || rc=1; fi
    if [ "$rc" = 0 ]; then
      jq -nc --arg ledger "$ledger" --slurpfile s "$tmp/sessions.jsonl" --slurpfile rows "$tmp/rows.jsonl" --slurpfile new "$tmp/new.jsonl" --slurpfile k "$tmp/known.json" '
        ($rows | map(.request_key)) as $seen
        | {ledger: $ledger, observed_requests: ($rows | length), appended: ($new | length),
           sessions: [$s[] | . as $x | $x + {requests: ([$rows[] | select(.session_id == $x.session_id)] | length),
                       not_reobserved: ([$k[0] | keys[] | select(startswith($x.session_id + ":")) | select(. as $key | $seen | index($key) | not)] | length)}
                     | ((.parse_stats.unparsable_lines // 0) - (.parse_stats.trailing_unparsable_lines // 0)) as $broken
                     | . + {incomplete: [
                         if .status != "observed" then "이번 수집에서 전사를 읽지 못함(\(.unobserved_reason // "사유 없음"))" else empty end,
                         if .not_reobserved > 0 then "원장의 요청 \(.not_reobserved)건이 지금 전사에 없음" else empty end,
                         if $broken > 0 then "전사 중간의 읽을 수 없는 줄 \($broken)줄" else empty end,
                         if (.parse_stats.unidentified_records // 0) > 0 then "message.id 없는 assistant 레코드 \(.parse_stats.unidentified_records)건" else empty end]}]}'
    fi
  else
    rc=1
  fi
  rm -rf "$tmp"
  return "$rc"
}

# 집계 jq — 행 배열(request_key 마다 마지막 행)에서 DES-007 지표를 낸다. 낭비 판정은 하지 않는다(관측값만).
PARENT_USAGE_AGG_JQ='
  def num: if type == "number" then . else 0 end;
  def pct($p): sort | if length == 0 then null else .[([((length * $p) | ceil) - 1, 0] | max)] end;
  def cost_gap: .cost_kind != "estimated" or (.side_iterations.cost_unknown_iterations // 0) > 0;
  def blk: {requests: length,
            input_uncached: (map(.input_uncached | num) | add // 0), cache_read: (map(.cache_read | num) | add // 0),
            cache_write: (map(.cache_write | num) | add // 0), output: (map(.output | num) | add // 0),
            estimated_cost_usd: (map(.estimated_cost_usd | num) | add // 0),
            total_estimated_cost_usd: ((map(.estimated_cost_usd | num) | add // 0) + (map(.side_iterations.estimated_cost_usd | num) | add // 0)),
            cost_unknown_requests: (map(select(.cost_kind != "estimated")) | length),
            known_cost_requests: (map(select(.cost_kind == "estimated"
               or (.side_iterations.count // 0) > (.side_iterations.cost_unknown_iterations // 0))) | length),
            cost_unknown_requests_including_auxiliary: (map(select(cost_gap)) | length),
            usage_unobserved_requests: (map(select(.usage_observation_status != "transcript")) | length),
            auxiliary: {iterations: (map(.side_iterations.count | num) | add // 0),
                        advisor_iterations: (map(.side_iterations.advisor_count | num) | add // 0),
                        estimated_cost_usd: (map(.side_iterations.estimated_cost_usd | num) | add // 0),
                        cost_unknown_iterations: (map(.side_iterations.cost_unknown_iterations | num) | add // 0),
                        unknown_reasons: ([.[].side_iterations.unknown_reasons[]?] | unique),
                        by_model: ([.[].side_iterations.by_model | objects | to_entries[]] | group_by(.key) | map({
                          key: .[0].key,
                          value: {advisor_iterations: (map(.value.advisor_iterations | num) | add // 0),
                                  estimated_cost_usd: (map(.value.estimated_cost_usd | numbers) | add),
                                  cost_unknown_iterations: (map(.value.cost_unknown_iterations | num) | add // 0)}
                        }) | from_entries)}};
  def cost_blk: {requests: length, estimated_cost_usd: (map(.estimated_cost_usd | num) | add // 0), cost_unknown_requests: (map(select(.cost_kind != "estimated")) | length)};
  def ordered: sort_by([(.request_at // ""), (.request_index // 0)]);
  def session_view:
    ordered as $s
    | ([range(0; $s | length) as $i | ($s[$i].compactions | length) as $c | select($c > 0) | range(0; $c) | $i]) as $cp
    | {compaction_positions: $cp,
       thrash: ([range(1; $cp | length) as $j | select(($cp[$j] - $cp[$j - 1]) < $thrash)] | length),
       spans: [range(0; $s | length) as $i | select(($s[$i].compactions | length) > 0)
               | ($s[($i + 1):] | map(.attribution.kind != "unattributed") | index(true)) as $k
               | (if $k == null then $s[$i:] else $s[$i:($i + 1 + $k)] end) as $sp
               | {request_key: $s[$i].request_key, compactions: $s[$i].compactions, requests: ($sp | length),
                  cache_write: ($sp | map(.cache_write | num) | add // 0),
                  exploration_requests: ($sp | map(select(.purpose == "exploration")) | length),
                  estimated_cost_usd: ($sp | map(.estimated_cost_usd | num) | add // 0),
                  reached_feature_evidence: ($k != null)}],
       repeated_reads: ([foreach $s[] as $r (0; if ($r.compactions | length) > 0 then . + 1 else . end; . as $seg | $r.reference_reads[] | {seg: $seg, f: .})]
                        | group_by([.seg, .f]) | map(select(length > 1) | {file: .[0].f, extra_reads: (length - 1)}))};
  def metrics:
    . as $rows
    | ([$rows[] | .context_calls[]?]) as $ctx
    | ([$rows | group_by(.session_id)[] | session_view]) as $sv
    | blk + {
        tool_calls: (map(.tool_calls | num) | add // 0),
        runner_invocations: (map(.tool_counts.runner_invocation | num) | add // 0),
        dispatches: (map(.tool_counts.dispatch | num) | add // 0),
        context: {p50: ($ctx | pct(0.5)), p95: ($ctx | pct(0.95)), peak: ($ctx | max), main_model_calls: ($ctx | length),
                  context_unobserved_requests: (map(select(.context == null)) | length)},
        large_context_short_output: (map(select(.large_context_short_output == true)) | cost_blk),
        dispatch_only: (map(select(.purpose == "dispatch" or .purpose == "state_check" or .purpose == "result_report")) | cost_blk),
        minimal_dispatch_turns: (map(select(.purpose == "dispatch")) | length),
        recovery: (map(select(.purpose == "compaction_recovery")) | cost_blk),
        by_purpose: (group_by(.purpose) | map({key: .[0].purpose, value: cost_blk}) | from_entries),
        by_stage: (group_by(.stage // "none") | map({key: (.[0].stage // "none"), value: cost_blk}) | from_entries),
        compactions: {count: ([$sv[].compaction_positions | length] | add // 0),
                      events: [$rows[] | .request_key as $k | .compactions[] | . + {request_key: $k}],
                      compaction_call_cost: "unobserved",
                      thrashing: ([$sv[].thrash] | add // 0), thrash_window_requests: $thrash,
                      post_compaction_spans: [$sv[].spans[]]},
        repeated_reference_reads: {extra_reads: ([$sv[].repeated_reads[].extra_reads] | add // 0), by_file: [$sv[].repeated_reads[]]},
        envelopes: ([$rows[] | .request_key as $k | .envelope_ids[] | {e: ., k: $k}] | group_by(.e)
                    | map({id: .[0].e, consuming_requests: (map(.k) | unique | length)})
                    | {consumed: length, duplicate_consumptions: (map([.consuming_requests - 1, 0] | max) | add // 0), by_id: .})};
  def feature_view($fid):
    . as $all
    | [group_by(.session_id)[] | ordered
       | . as $s
       | ([range(0; length) as $i | select($s[$i].attribution.feature_ids | index($fid)) | $i]) as $hit
       | if ($hit | length) == 0 then empty
         else {sid: $s[0].session_id, first: $hit[0], last: $hit[-1],
               in_window: [$s[$hit[0]:($hit[-1] + 1)][] | select(.attribution.kind == "unattributed")]} end] as $w
    | {attributed: [$all[] | select(.attribution.kind == "feature" and .attribution.feature_ids == [$fid])],
       shared: [$all[] | select(.attribution.kind == "shared" and (.attribution.feature_ids | index($fid)))],
       unattributed_in_window: [$w[].in_window[]],
       windows: [$w[] | {session_id: .sid, first_index: .first, last_index: .last}]};'

# 결속 세션 목록·훅 기록 수와 행으로 피처 요약을 만든다(공용).
#   child_keys_file(선택) = 재관측으로 확인한 자식 요청 키 배열. 그 키의 행은 자식 합계에 이미 있어 모든 묶음에서 빼고 child_recorded 로 센다 — 창·세션 관측·귀속 가능 여부는 빼기 전 행으로 정한다.
_parent_usage_aggregate() { # feature_id rows_file bound_file hooks_json source_label [child_keys_file]
  jq -nc --slurpfile child "${6:-/dev/null}" --arg fid "$1" --slurpfile raw "$2" --slurpfile bound "$3" --argjson hooks "$4" --arg source "$5" \
    --argjson thrash "${PARENT_COMPACT_THRASH_REQUESTS:-10}" --arg reason "$PARENT_USAGE_UNOBSERVED_DEFAULT_REASON" "$PARENT_USAGE_AGG_JQ"'
    ($raw | map(select((.request_key | type) == "string")) | reduce .[] as $r ({}; .[$r.request_key] = $r) | [.[]]) as $rows
    | ($child[0] // [] | map({key: ., value: true}) | from_entries) as $child
    | ($rows | feature_view($fid)) as $evidence
    | ($evidence | (.attributed, .shared, .unattributed_in_window) |= map(select($child[.request_key] | not))) as $fv
    | ($rows | map(.session_id) | unique) as $seen
    | [$bound[] | select(.session_id as $s | $seen | index($s) | not)
       | {session_id, sources, reason: (.unobserved_reason // $reason)}] as $unobs
    | [$bound[] | select(.transcript_exists == false and (.session_id as $s | $seen | index($s)))] as $gone
    | ($fv.attributed + $fv.shared + $fv.unattributed_in_window) as $win
    | (($evidence.attributed | length) + ($evidence.shared | length)) as $attributable
    | ([$rows[].observed_at | strings] | max) as $obs_at
    | ($rows | map(select($child[.request_key])) | length) as $child_recorded
    | {feature_id: $fid, source: $source, observed_at: $obs_at,
       status: (if $attributable == 0 then "unobserved"
                elif ($unobs | length) > 0 or ($win | any(cost_gap or .usage_observation_status != "transcript")) then "partial"
                else "observed" end),
       main_orchestrator: (if $attributable == 0 then null else
         {status: (if ($unobs | length) > 0 or ($win | any(cost_gap or .usage_observation_status != "transcript")) then "partial" else "observed" end),
          source: $source, observed_at: $obs_at,
          attributed: ($fv.attributed | blk), shared: ($fv.shared | blk), unattributed_in_window: ($fv.unattributed_in_window | blk),
          child_recorded: $child_recorded,
          unobserved_sessions: {sessions: ($unobs | length), session_ids: [$unobs[].session_id], reasons: [$unobs[].reason] | unique},
          not_reobserved_sessions: [$gone[].session_id],
          cost_basis: "API 표준 요금 환산 추정치(구독 사용량·실제 청구액 아님) — 귀속 합계에는 attributed 만, shared·창 안 미귀속·미관측은 따로 둔다(0 달러 아님)"} end),
       attribution: {attributed: ($fv.attributed | length), shared: ($fv.shared | length), unattributed_in_window: ($fv.unattributed_in_window | length), windows: $fv.windows},
       metrics: (if ($win | length) == 0 then null else ($win | metrics) end),
       by_session: ($win | group_by(.session_id) | map({key: .[0].session_id, value: metrics}) | from_entries),
       unobserved_sessions: $unobs,
       hook_deliveries: $hooks,
       note: "요청 수 = 전사의 고유 message.id(본 모델 API 요청) · tool_calls·runner_invocations·dispatches 는 따로 센다 · context 는 개별 본 모델 호출 크기(요청 합계 아님) · 압축 호출 자체의 비용은 전사에 없어 미관측 · 짧은 출력·재읽기만으로 낭비라고 판정하지 않는다"}'
}

# parent_usage_summary <work_dir> <feature_id> [rows.jsonl] [child_keys JSON] → JSON(DES-007·DES-008 블록). 전사를 파싱하지 않고 원장(또는 주어진 행)만 읽는다.
#   child_keys = native_usage_verified_keys 의 "<session_id>:<message_id>" 배열(기본 없음)
parent_usage_summary() {
  local wd="$1" fid="$2" rows="${3:-$1/parent-usage.jsonl}" tmp rc=0 wake=0 notice=0 f
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/parent-usage.XXXXXX")" || return 1
  if [ -f "$rows" ] || [ -p "$rows" ] || [ -c "$rows" ]; then
    jq -cR 'fromjson? | objects | select((.request_key | type) == "string")' "$rows" > "$tmp/rows.jsonl" || rc=1
  else
    : > "$tmp/rows.jsonl"
  fi
  printf '%s\n' "${4:-[]}" > "$tmp/child.json"
  parent_usage_bound_sessions "$wd" > "$tmp/bound.jsonl" || rc=1
  for f in "$wd"/native-agent/continuation/*.wake.json; do [ -f "$f" ] && wake=$((wake + 1)); done
  for f in "$wd"/native-agent/continuation/*.notice.json; do [ -f "$f" ] && notice=$((notice + 1)); done
  [ "$rc" != 0 ] || _parent_usage_aggregate "$fid" "$tmp/rows.jsonl" "$tmp/bound.jsonl" \
    "{\"wake_records\":$wake,\"notice_records\":$notice,\"label\":\"훅 자체 기록(wake·notice) 수 — 전사에는 관측되지 않는 전달\"}" "$wd/parent-usage.jsonl" "$tmp/child.json" || rc=1
  rm -rf "$tmp"
  return "$rc"
}

# 비용 집계가 읽는 기록만 복사한다(work_dir → dest)
_parent_usage_copy_records() {
  local f
  mkdir -p "$2/native-agent" || return 1
  for f in feature.json run-state.json parent-sessions.jsonl usage.jsonl parent-usage.jsonl explore-usage.jsonl usage-collection.json \
      native-agent/requests native-agent/results native-agent/continuation native-agent/usage-reobservations.jsonl; do
    [ ! -e "$1/$f" ] || cp -R "$1/$f" "$2/$f" || return 1
  done
}

# feature-run.sh --cost-report — 쓰기 가능한 집계와 같은 수집(usage_collect)·요약(usage_summary)을 시스템 임시 디렉터리의 사본 위에서 돌려 출력한다. WORK_DIR·락·모델·훅은 건드리지 않는다.
parent_usage_cost_report() { # worktree feature_id [json] [archive] — 4번째 값이 있으면 첫 인자는 finalize archive 다(worktree 를 정리한 피처): 보존된 agent-work/ 의 기록만 요약하고 전사는 다시 읽지 않는다
  local wt="${1%/}" fid="$2" json="${3:-0}" archived="${4:-}" wd tmp summary='{}' parent rc=0
  if [ -n "$archived" ]; then wd="$wt/agent-work"; else wd="$(_parent_usage_wd "$wt")"; fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/parent-usage.XXXXXX")" || return 1
  if _parent_usage_copy_records "$wd" "$tmp" && { [ -n "$archived" ] || usage_collect "$wt" "$tmp" >/dev/null; }; then
    summary="$(usage_summary "$tmp/usage.jsonl" "$tmp")" || summary='{}'
    parent="$(parent_usage_summary "$tmp" "$fid" "" "$(native_usage_verified_keys "$tmp")")" || rc=1
  else
    rc=1
  fi
  rm -rf "$tmp"
  [ "$rc" = 0 ] || return 1
  # 부모의 상태는 수집 기록까지 본 요약의 값을 쓰고, 출처는 임시 사본이 아니라 원래 원장 경로로 적는다
  parent="$(jq -c --argjson m "$(jq -c '.main_orchestrator' <<< "$summary")" --arg source "$wd/parent-usage.jsonl" '.source = $source
    | if .main_orchestrator == null or $m == null then . else .status = $m.status | .main_orchestrator.status = $m.status | .main_orchestrator.source = $source end' <<< "$parent")" || return 1
  summary="$(jq -c --arg source "$wd/parent-usage.jsonl" 'if .main_orchestrator.source == null then . else .main_orchestrator.source = $source end' <<< "$summary")" || return 1
  if [ "$json" = 1 ]; then
    jq -n --arg fid "$fid" --arg wt "$wt" --argjson s "$summary" --argjson p "$parent" \
      '{feature_id: $fid, worktree: $wt, summary: $s, child: ($s | del(.explore, .feature_total)), parent: $p,
        note: "읽기 전용 조회(모델·훅·러너 락·WORK_DIR 쓰기 없음). summary 는 기록의 임시 사본에서 쓰기 가능한 집계와 같은 수집·요약을 돌린 값이고 원장과 usage-summary.json 은 갱신하지 않는다. 모든 비용은 API 표준 요금 환산 추정치다"}'
    return 0
  fi
  jq -rn --arg fid "$fid" --argjson c "$summary" --argjson p "$parent" "$USAGE_FEATURE_TOTAL_JQ"'
    def money: if . == null then "n/a" else ("$" + (. * 10000 | round / 10000 | tostring)) end;
    def observed($count; $amount): if ($count // 0)>0 then ($amount|money) else "미확인" end;
    def b:
      (if .requests == 0 then "요청 없음"
       elif .requests == .cost_unknown_requests then "미확인"
       else (.estimated_cost_usd | money) end) as $main
      | (if .auxiliary.iterations == 0 then "호출 없음"
         elif .auxiliary.iterations == .auxiliary.cost_unknown_iterations then "미확인"
         else (.auxiliary.estimated_cost_usd | money) end) as $aux
      | "\(.requests)건 \($main)(본 요청 추정 불가 \(.cost_unknown_requests)건) + 보조 호출 \($aux)(추정 불가 \(.auxiliary.cost_unknown_iterations)건)";
    "[COST REPORT] feature \($fid) — 읽기 전용(모델·훅·락·파일 쓰기 없음), 모든 금액은 API 표준 요금 환산 추정치(실제 청구액 아님)",
    (if $c == {} then "자식 호출: usage.jsonl 없음(미관측)"
     else "자식 호출 \($c.invocations)건: reported \(observed($c.reported_observed_invocations; $c.reported_cost_usd)) / estimated \(observed($c.estimated_observed_invocations; $c.estimated_cost_usd)) / 합계 추정 \(observed($c.reported_observed_invocations + $c.estimated_observed_invocations; $c.combined_cost_usd_estimate)) / 부분·미집계 \($c.incomplete_invocations)건(일부 금액 확인 \($c.partial_cost_invocations)건)" end),
    (if $p.main_orchestrator == null then "부모 오케스트레이터: 미관측(귀속 가능한 요청 없음 — 0 달러 아님) / 결속 세션 중 미관측 \($p.unobserved_sessions | length)개"
     else ($p.main_orchestrator as $m
       | "부모 오케스트레이터(\($m.status)): 귀속 \($m.attributed | b) / 공유 \($m.shared | b) / 창 안 미귀속 \($m.unattributed_in_window | b) / 미관측 세션 \($m.unobserved_sessions.sessions)개") end),
    ($c | feature_total_text // empty),
    (if $p.metrics == null then empty
     else ($p.metrics as $x
       | "부모 지표: API 요청 \($x.requests)건 · 도구 호출 \($x.tool_calls) · 러너 실행 \($x.runner_invocations) · dispatch \($x.dispatches) · cache read \($x.cache_read) · cache write \($x.cache_write) · context p50/p95/peak \($x.context.p50)/\($x.context.p95)/\($x.context.peak) · 압축 \($x.compactions.count)회 · 큰 문맥 짧은 출력 \($x.large_context_short_output.requests)건 \($x.large_context_short_output.estimated_cost_usd | money) · dispatch 전용 \($x.dispatch_only.requests)건 \($x.dispatch_only.estimated_cost_usd | money)") end)'
}

# parent-usage.sh analyze — 주어진 전사를 읽기 전용으로 분석한다(아무것도 쓰지 않는다). 귀속은 주어진 worktree 의 증거만 쓴다.
parent_usage_analyze() { # [--worktree <dir>]... <transcript.jsonl>...
  local wts=() trs=() tmp t sid ids i=0 f fid rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --worktree) [ -n "${2:-}" ] || { echo "[parent-usage] --worktree 에 경로가 없다" >&2; return 2; }; wts+=("${2%/}"); shift ;;
      *) trs+=("$1") ;;
    esac
    shift
  done
  [ "${#trs[@]}" -gt 0 ] || { echo "[parent-usage] 분석할 전사가 없다" >&2; return 2; }
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/parent-usage.XXXXXX")" || return 1
  _parent_usage_feature_map ${wts[@]+"${wts[@]}"} > "$tmp/fm.json" || { rm -rf "$tmp"; return 1; }
  : > "$tmp/rows.jsonl"; : > "$tmp/sessions.jsonl"
  for t in "${trs[@]}"; do
    i=$((i + 1)); sid="$(basename "$t" .jsonl)"; mkdir -p "$tmp/s$i"
    # Offline exports may have a friendly filename instead of the actual session UUID.
    # Only resolve such aliases on a single explicit parent assistant session.
    if [ -r "$t" ] && [[ ! "$sid" =~ ^[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}$ ]]; then
      ids="$(jq -nRr 'reduce (inputs | fromjson? | objects | select(.isSidechain != true and .type == "assistant") | .sessionId | strings | select(length > 0)) as $id
        ([]; if length > 1 or index($id) != null then . else . + [$id] end) | if length == 1 then .[0] else empty end' < "$t")"
      [ -z "$ids" ] || sid="$ids"
    fi
    if [ -r "$t" ] && _parent_usage_build "$t" "$sid" "$tmp/fm.json" "$tmp/s$i" 2>/dev/null; then
      cat "$tmp/s$i/rows.jsonl" >> "$tmp/rows.jsonl"
      jq -nc --arg sid "$sid" --arg tp "$t" --slurpfile st "$tmp/s$i/stats.json" '{session_id: $sid, transcript_path: $tp, transcript_exists: true, sources: ["analyze"], status: "observed", parse_stats: ($st[0] // null), unobserved_reason: null}' >> "$tmp/sessions.jsonl"
    else
      jq -nc --arg sid "$sid" --arg tp "$t" '{session_id: $sid, transcript_path: $tp, transcript_exists: false, sources: ["analyze"], status: "unobserved", unobserved_reason: "전사를 읽거나 파싱하지 못함"}' >> "$tmp/sessions.jsonl"
    fi
  done
  : > "$tmp/features.jsonl"
  for fid in $(jq -r '.features[].id' "$tmp/fm.json"); do
    _parent_usage_aggregate "$fid" "$tmp/rows.jsonl" "$tmp/sessions.jsonl" 'null' "offline-analysis" >> "$tmp/features.jsonl" || rc=1
  done
  [ "$rc" != 0 ] || jq -n --slurpfile rows "$tmp/rows.jsonl" --slurpfile s "$tmp/sessions.jsonl" --slurpfile fs "$tmp/features.jsonl" \
    --argjson thrash "${PARENT_COMPACT_THRASH_REQUESTS:-10}" "$PARENT_USAGE_AGG_JQ"'
    {kind: "parent_usage_analysis", label: "expected",
     note: "읽기 전용 offline 분석 — 예상 효과·관측 분해이지 실측 절감이 아니다. 귀속은 주어진 worktree 의 증거만 쓰고, 증거 없는 구간은 unattributed 로 남긴다",
     sessions: [$s[] | . as $x | $x + {metrics: ([$rows[] | select(.session_id == $x.session_id)] | if length == 0 then null else metrics end)}],
     totals: ($rows | if length == 0 then null else metrics end),
     attribution_totals: ($rows | group_by(.attribution.kind) | map({key: .[0].attribution.kind, value: blk}) | from_entries),
     features: ($fs | map({key: .feature_id, value: (del(.hook_deliveries))}) | from_entries)}' || rc=1
  rm -rf "$tmp"
  return "$rc"
}

# parent-usage.sh compare <a.json> <b.json> — 두 보고서(post-run-report.json = measured, analyze 출력 = expected)의 필수 지표를 나란히. 절감률을 단정하지 않는다.
parent_usage_compare() {
  local a="$1" b="$2"
  [ -f "$a" ] && [ -f "$b" ] || { echo "[parent-usage] 비교할 파일이 없다: $a / $b" >&2; return 2; }
  jq -n --arg an "$a" --arg bn "$b" --slurpfile A "$a" --slurpfile B "$b" '
    def srclabel: if .kind == "parent_usage_analysis" then "expected" elif (.cost_summary | type) == "object" then "measured" else "unobserved" end;
    def pm: if .kind == "parent_usage_analysis" then .totals else (.cost_summary.parent.metrics // null) end;
    def vals: (pm) as $p | {
      parent_cost_usd: ($p.total_estimated_cost_usd // $p.estimated_cost_usd),
      parent_auxiliary_unknown_iterations: $p.auxiliary.cost_unknown_iterations,
      total_cost_usd: (.cost_summary.combined_known_cost_usd_estimate // null),
      cache_read: $p.cache_read, cache_write: $p.cache_write, input_uncached: $p.input_uncached, output: $p.output,
      api_requests: $p.requests,
      dispatch_only_cost_usd: $p.dispatch_only.estimated_cost_usd, recovery_cost_usd: $p.recovery.estimated_cost_usd,
      context_p50: $p.context.p50, context_p95: $p.context.p95, context_peak: $p.context.peak,
      compactions: $p.compactions.count,
      fresh_session_cost_usd: null,
      completion_status: (if .kind == "parent_usage_analysis" then null else (.status // null) end),
      extra_fix_calls: (.cost_summary.worker_fix_turns.total.invocations // null),
      extra_review_calls: (.cost_summary.reviewer.re_invocations // null)};
    ($A[0] | srclabel) as $la | ($B[0] | srclabel) as $lb | ($A[0] | vals) as $va | ($B[0] | vals) as $vb
    | {a: $an, b: $bn,
       metrics: [$va | keys_unsorted[] as $k
         | {metric: $k,
            a: {value: $va[$k], label: (if $va[$k] == null then "unobserved" else $la end)},
            b: {value: $vb[$k], label: (if $vb[$k] == null then "unobserved" else $lb end)}}],
       note: "measured = 실행 보고서(post-run-report.json), expected = offline 분석(예상 효과), unobserved = 값 없음(0 아님). 절감률·확정 절감액은 계산하지 않는다 — 실모델 비교는 같은 모델·effort·정책·계약·snapshot·검사 환경과 사용자 승인이 전제다"}'
}
