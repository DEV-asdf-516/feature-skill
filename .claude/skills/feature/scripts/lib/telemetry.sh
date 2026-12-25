#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/telemetry.sh
# usage.jsonl 기록·요금표·비용 추정·usage_summary·usage_cost_report_line.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 2599–3042)
# =============================================================

# =============================================================
# usage telemetry — $WORK_DIR/usage.jsonl
#   한 행 = CLI invocation 한 번의 관측값(세션 누계 아님). 같은 session 이 여러 행에 나와도 각 행은 독립된 실행 결과다.
#   writer 는 append-only 원시 기록만 한다 — session 별 delta·누적 total·가격 추정은 하지 않는다(집계는 usage_summary 참고).
#   null = "관측 불가"(0 이 아님).
#   input_effective = input_uncached + cache_read + cache_write — 진단용 파생값이지 provider billing 공식 필드가 아니다.
#   cache_read 는 invocation 안의 model turn 들에서 읽힌 cache 누계일 수 있으므로 num_turns 와 함께 해석한다.
#   input_per_turn = floor(input_effective / num_turns) — 턴당 평균 입력, 컨텍스트 점유량의 근사치(context_last_turn 이 null 일 때의 대체값). num_turns 없으면 null.
#   context_last_turn = 그 invocation 의 마지막 model 호출이 실제로 넣은 입력(claude: stream-json 마지막 assistant usage 합, codex: rollout 마지막 token_count.last_token_usage.input_tokens,
#     native Agent: 전사의 마지막 본 모델 호출 입력 — 출처는 context_source(last_message_iteration | last_request_usage), 비용 관측 판정(usage_observation_status)과 따로 검증한다).
#     = 그 시점의 컨텍스트 창 점유량. 세션 교체 판단은 이 값을 먼저 쓴다. context_window = 모델 창 크기(claude: result.modelUsage[<워커 모델>].contextWindow — 보조 모델 항목이 섞여 오므로 워커 모델 키 우선, codex: model_context_window).
#   CLI 종료 성공/실패와 무관하게 파싱 가능한 telemetry 가 있으면 기록한다(exit_code/success). 파싱 불가면 WARN 후 생략 —
#   telemetry 는 best effort 이며 파싱 실패로 작업을 실패시키거나 같은 유료 invocation 을 재실행하지 않는다.
#   비용 필드는 provenance 로 나눈다(섞지 않는다):
#     cost_usd           = provider 가 직접 보고한 비용(claude total_cost_usd). codex 는 항상 null.
#     estimated_cost_usd = 토큰 관측값 × 명시적 가격표(codex_model_pricing) 추정치. claude 는 null. 가격표에 없는 모델은 null.
#     cost_kind          = reported | estimated | unknown,  pricing_basis = 추정에 쓴 가격표 기준(estimated 일 때만).
#   codex(v3): `codex exec --json` 이벤트 JSONL 의 turn.completed.usage 를 invocation 안에서 합산한다 —
#     input_total=Σinput_tokens(cached 포함), cache_read=Σcached_input_tokens, cache_write=Σcache_write_input_tokens, output=Σoutput_tokens,
#     reasoning_output=Σreasoning_output_tokens(output 의 부분집합 — total/cost 에 다시 더하지 않음), num_turns=turn.completed 개수.
#     input_uncached = input_total − cache_read − cache_write (진단 partition), input_effective = 그 셋의 합 = input_total, tokens_total = input_total + output.
#   schema_version 3: codex 행에 input/cache/output/reasoning_output/num_turns 채움, cost_kind/estimated_cost_usd/pricing_basis 추가. usage_summary 는 v2·legacy 행도 읽는다.
#   schema_version 4 [Modified]: codex 추정 수식을 (uncached×input + cache_read×cached + cache_write×cache_write_rate + output×output)/1M 으로 바꾸고
#     turn 단위로 가격 구간(단문/장문)을 고른다. pricing_assumptions(판단 불가 과금 조건을 명시한 가정 목록)·long_context_turns 추가.
#     v3 까지는 cache_write 토큰을 일반 입력 단가로 계산했다(캐시 쓰기 별도율 없음) — 옛 행은 rewrite 하지 않는다.
#   schema_version 6: 워커 행 delivery 에 contract{format:"toon", block:"unit"|"feature", bytes}(계약 TOON 블록 — 블록이 없으면 생략)를 더한다. 기존 필드·mode 값은 그대로다.
# =============================================================
USAGE_SCHEMA_VERSION=6

# codex 모델 가격표 — 한 곳에만 둔다(파서 안에 숫자를 흩뿌리지 않는다). per 1M tokens USD, JSON:
#   {input, cached(캐시 입력), cache_write_30m, cache_write_12h, output, long:{같은 키}|null, long_context_input_tokens}
#   long = 장문 구간(요청 입력이 long_context_input_tokens 를 초과하면 그 요청 전체가 장문 요금).
#   등록된 5종은 cache_write_*·long 에 null 이 없다. 어떤 구간의 캐시 쓰기 단가가 null 이면 추측하지 않고 estimated=null(unknown) 로 둔다.
#   실제 청구(ChatGPT/Codex 구독 결제액·크레딧 차감·service tier·리전 할증)가 아니라 API 표준 요금 환산 추정치다.
#   여기 없는 모델은 estimated_cost_usd=null, cost_kind=unknown 으로 집계된다(추측 가격 금지).
# [Modified: GOAL-6] 등록 모델 전부 short/long 두 구간과 30분/12시간 캐시 쓰기 단가를 등록한다(null 없음). 기준: OpenAI API Standard, 2026-10-30 조회
#   (developers.openai.com/api/docs/pricing · /guides/prompt-caching · /models/<id>). 규칙: long = 요청 입력 > 272,000(정확히 272,000 은 short) 일 때
#   그 요청 전체에 적용, long 단가 = 입력·캐시 입력·캐시 쓰기 short×2 / 출력 short×1.5, 30분 캐시 쓰기 = 구간 입력 단가×1.25, 12시간 = ×2.5
#   (캐시 쓰기는 입력 단가 위에 더하는 할증이 아니라 배타적 입력 토큰 분류). 정확한 모델 ID 만 매칭한다(gpt-6-sol ≠ gpt-6.1-sol).
#   gpt-6.2-astra 는 2026-11-18 같은 페이지에서 추가 조회했다(같은 규칙을 따른다 — 캐시 입력만 입력의 5%).
#   gpt-6.3-astra 는 gpt-6.2-astra 와 같은 표준 API 단가다(입력 8·캐시 입력 0.4·출력 40, 2026-12-14 사용자 제공 자료로 확인).
#   gpt-5.6-sol 단가는 2026-11-30 까지 최소 유지 예정인 프로모션 단가다(2026-11-24 확인 — 종료일이 11-21 에서 연장됐고 단가는 그대로다) — 이 날짜 뒤에는 요금표 재확인이 필요하다.
CODEX_PRICING_BASIS="openai-api-standard-2026-10-30"
# Claude 모델 가격표 — native Agent(claude_native) 호출의 비용 추정에만 쓴다. claude -p 는 CLI 가 보고한 total_cost_usd(reported)를 그대로 쓴다.
#   native subagent 는 비용을 보고하지 않고 전사에 토큰만 남긴다 → 토큰 × API 표준 요금으로 환산한다(estimated). 구독 사용량·실제 청구액이 아니다.
#   per 1M tokens USD: {input, cache_read, cache_write_5m, cache_write_1h, output}. 기준: platform.claude.com/docs/en/about-claude/pricing (2026-11-24 조회).
#   kind=flat 은 전 구간 단일 요금이다(1M context 를 표준 요금에 포함). kind=tiered(claude-haiku-5-5, 2026-12-24 조회)는 요청 하나의 프롬프트 길이
#   (입력 + 캐시 읽기 + 캐시 쓰기)가 threshold_prompt_tokens 이하면 low, 넘으면 high 요금이다 — 세션·호출 합계로 구간을 고르지 않는다.
#   요금 적용은 claude-usage.jq 의 claude_rate_cost 가 한다. basis = 그 요금의 근거. 여기 없는 모델은 estimated_cost_usd=null, cost_kind=unknown 이다(추측 가격 금지).
#   정확한 모델 ID 만 매칭한다. fast mode(usage.speed != standard)·US 전용 추론(inference_geo == us)은 요금이 달라 추정하지 않는다(unknown).
CLAUDE_PRICING_BASIS="anthropic-api-standard-2026-11-24"
claude_model_pricing() { # model → 가격 JSON(flat | tiered) / 가격표에 없으면 1
  local flat
  case "$1" in
    claude-haiku-5-5)
      printf '%s' '{"kind":"tiered","basis":"anthropic-api-standard-2026-12-24","threshold_prompt_tokens":100000,"low":{"input":0.1,"cache_read":0.01,"cache_write_5m":0.125,"cache_write_1h":0.2,"output":0.5},"high":{"input":0.5,"cache_read":0.05,"cache_write_5m":0.625,"cache_write_1h":1,"output":2.5}}'
      return 0 ;;
    claude-fable-5-2|claude-mythos-5-2) flat='"input":8,"cache_read":0.2,"cache_write_5m":10,"cache_write_1h":16,"output":40' ;;
    claude-opus-5-5|claude-opus-5-6) flat='"input":4,"cache_read":0.2,"cache_write_5m":5,"cache_write_1h":8,"output":20' ;;
    claude-opus-5)     flat='"input":5,"cache_read":0.5,"cache_write_5m":6.25,"cache_write_1h":10,"output":25' ;;
    claude-sonnet-5-5|claude-sonnet-5-6) flat='"input":2,"cache_read":0.1,"cache_write_5m":2.5,"cache_write_1h":4,"output":10' ;;
    claude-sonnet-5)   flat='"input":2,"cache_read":0.2,"cache_write_5m":2.5,"cache_write_1h":4,"output":10' ;;
    *) return 1 ;;
  esac
  printf '{"kind":"flat","basis":"%s",%s}' "$CLAUDE_PRICING_BASIS" "$flat"
}
# native Agent 전사에서 읽은 usage(capture.usage)의 관측 판정 — 추정과 usage 행이 같은 판정을 쓴다(jq 정의 한 벌).
#   transcript  : 모든 API 요청의 usage 를 읽었고 네 토큰 필드(input·output·cache_read·cache_creation)가 전부 0 이상의 숫자다.
#   partial     : 일부만 읽었다 — usage 가 없는 요청(USAGE_REQUESTS_MISSING), 필수 필드가 없거나 숫자가 아니거나 음수(USAGE_FIELDS_INCOMPLETE),
#                 요청 안의 보조 모델 호출(usage.iterations 의 advisor_message 등 — 그 토큰은 요청의 usage 합계에 들어 있지 않다, USAGE_ITERATIONS_EXCLUDED).
#                 message.id 가 없는 assistant 레코드(요청 단위로 묶을 수 없다 — 몇 건의 요청인지 모른다, USAGE_REQUEST_ID_MISSING).
#                 누락을 0 으로 읽지 않는다: 비용은 추정하지 않고(unknown) 토큰 합계도 행에 싣지 않는다(codex 의 USAGE_FIELDS_INCOMPLETE 와 같은 규칙).
#   unavailable : usage 를 하나도 읽지 못했다.
#   usage_missing_requests·usage_incomplete_requests·usage_side_iteration_requests·usage_unidentified_records 는 훅이 요청별로 센 값이다(이 값이 없는 옛 캡처는 0 으로 본다 — 합계 필드 검사는 그대로 적용된다).
CLAUDE_NATIVE_USAGE_JQ='
  def native_tok: type == "number" and . >= 0;
  def native_usage_check:
    . as $u
    | ["input_tokens","output_tokens","cache_read_input_tokens","cache_creation_input_tokens"] as $req
    | if ($u | type) != "object" or ([$req[] as $k | $u[$k]] | all(. == null)) then {status:"unavailable", error:null, detail:"usage 미관측"}
      else ([$req[] as $k | select($u[$k] | native_tok | not) | $k]
            + [("cache_write_5m_input_tokens","cache_write_1h_input_tokens") as $k | select($u[$k] != null and ($u[$k] | native_tok | not)) | $k]) as $bad
        | (($u.usage_missing_requests // 0) | if type == "number" then . else 1 end) as $miss
        | (($u.usage_incomplete_requests // 0) | if type == "number" then . else 1 end) as $inc
        | (($u.usage_side_iteration_requests // 0) | if type == "number" then . else 1 end) as $side
        | (($u.usage_unidentified_records // 0) | if type == "number" then . else 1 end) as $unid
        | if ($bad | length) > 0 or $inc > 0 then
            {status:"partial", error:"USAGE_FIELDS_INCOMPLETE",
             detail:("usage 필수 토큰 필드가 없거나 숫자가 아니거나 음수다(" + (if ($bad | length) > 0 then ($bad | join(", ")) else "요청 \($inc)건" end) + ") — 0 으로 읽지 않는다")}
          elif $unid > 0 then
            {status:"partial", error:"USAGE_REQUEST_ID_MISSING", detail:"assistant 레코드 \($unid)건에 message.id 가 없다 — API 요청 단위로 묶을 수 없어 합산·환산하지 않는다"}
          elif $miss > 0 then
            {status:"partial", error:"USAGE_REQUESTS_MISSING", detail:"API 요청 \($u.api_requests // "?")건 중 \($miss)건의 usage 가 전사에 없다 — 관측한 요청만으로 합산하지 않는다"}
          elif $side > 0 then
            {status:"partial", error:"USAGE_ITERATIONS_EXCLUDED", detail:"요청 \($side)건에 보조 모델 호출(usage.iterations 의 advisor_message 등)이 있다 — 그 토큰은 요청의 usage 합계에 들어 있지 않아 합산·환산하지 않는다"}
          else {status:"transcript", error:null, detail:null} end
      end;'
claude_native_usage_check() { # <capture.usage JSON> → {status, error, detail}
  jq -nc --argjson u "$1" "$CLAUDE_NATIVE_USAGE_JQ"' $u | native_usage_check'
}
# claude_native_estimate_cost <capture.usage JSON> <가격 JSON> → {estimated_cost_usd, assumptions}. 추정할 수 없으면 estimated_cost_usd=null 과 그 사유.
#   usage 가 불완전하면(위 판정이 transcript 가 아니면) 추정하지 않는다 — 누락 필드를 0 으로 계산한 금액은 정상 추정치처럼 보이는 틀린 값이다.
#   캐시 쓰기는 TTL 별 단가가 다르다 — 전사의 TTL 구분(5분/1시간) 합이 캐시 쓰기 총량과 맞을 때만 계산한다(구분이 없으면 추측하지 않는다).
#   speed·inference_geo 를 전사가 보고하지 않은 요청(unreported)은 표준 요금·global 로 가정해 추정하고, 그 가정을 assumptions 에 적는다
#   (codex 추정의 service tier/리전 가정과 같은 규칙. fast·us 로 보고된 요청이 하나라도 있으면 추정하지 않는다).
claude_native_estimate_cost() {
  jq -nc --argjson u "$1" --argjson r "$2" "$CLAUDE_NATIVE_USAGE_JQ"'
    ($u | native_usage_check) as $chk
    | if $chk.status != "transcript" then {estimated_cost_usd:null, assumptions:$chk.detail}
      elif $r.kind == "tiered" then {estimated_cost_usd:null, assumptions:"요청별 프롬프트 길이가 없는 집계 캡처라 구간 요금을 정할 수 없다"}
      else
        $u.cache_creation_input_tokens as $cw | ($u.cache_write_5m_input_tokens // 0) as $w5 | ($u.cache_write_1h_input_tokens // 0) as $w1
        | ($u.speeds // ["unreported"]) as $sp | ($u.inference_geos // ["unreported"]) as $geo
        | if ($w5 + $w1) != $cw then {estimated_cost_usd:null, assumptions:"캐시 쓰기 토큰의 TTL 구분(5분/1시간)이 전사에 없어 단가를 정할 수 없다"}
          elif ($sp - ["standard","unreported"] | length) > 0 then {estimated_cost_usd:null, assumptions:"fast mode 요청이 섞여 있다(표준 요금표로 환산하지 않는다)"}
          elif ($geo | index("us")) != null then {estimated_cost_usd:null, assumptions:"US 전용 추론(inference_geo us) 요청이 섞여 있다(1.1x — 표준 요금표로 환산하지 않는다)"}
          else {estimated_cost_usd: (($u.input_tokens * $r.input + $u.cache_read_input_tokens * $r.cache_read + $w5 * $r.cache_write_5m + $w1 * $r.cache_write_1h
                                      + $u.output_tokens * $r.output) / 1000000),
                assumptions: ("전사의 요청별 usage 합산 × API 표준 요금(캐시 쓰기는 TTL 별 단가). 구독 사용량·실제 청구액 아님"
                              + (if ($sp | index("unreported")) != null then " / speed 미보고 요청은 standard 로 가정" else "" end)
                              + (if ($geo | index("unreported")) != null then " / inference_geo 미보고 요청은 표준 요금(US 전용 아님)으로 가정" else "" end))} end
      end'
}
# Detailed captures carry last-per-request counters only. Price components independently.
claude_native_detailed_cost() { # capture-file
  local cap="$1" m rate rates script_lib
  script_lib="$(dirname "$BASH_SOURCE")"
  rates="$(
    while IFS= read -r m; do
      if rate="$(claude_model_pricing "$m")"; then
        jq -nc --arg model "$m" --argjson rate "$rate" '{key:$model,value:$rate}'
      fi
    done < <(jq -r '[.usage.requests[] | (.model, (.usage.iterations | arrays | .[] | objects | .model)) | strings] | unique[]' "$cap")
  )"
  jq -c -L "$script_lib" --arg rates "$rates" '
    include "claude-usage";
    def sumcost: map(.cost | numbers) | add;
    def sumtok($parts;$f): [$parts[] | .[$f] | numbers] | add;
    def toks($rows): {input:sumtok($rows;"input_tokens"),output:sumtok($rows;"output_tokens"),
      cache_read:sumtok($rows;"cache_read_input_tokens"),cache_write:sumtok($rows;"cache_creation_input_tokens")};
    def cost_errors: [.[].error | strings] | sort | group_by(.) | map({key:.[0],value:length}) | from_entries;
    ($rates | [splits("\n") | fromjson?] | from_entries) as $rates
    | .usage as $u
    | ([$u.requests[] | claude_usage_parts(.model; .usage)[]]
      + [range(0; ($u.usage_unidentified_records // 0)) | cpart("unknown";null;{};null;"USAGE_REQUEST_ID_MISSING")]) as $parts
    | [$parts[] | . as $p | $rates[$p.model // ""] as $r
      | (.error // (if $r==null then "PRICING_MODEL_UNREGISTERED"
           elif (.speed!="standard" and .speed!="unreported") then "PRICING_SPEED_UNSUPPORTED"
           elif .inference_geo=="us" then "PRICING_GEO_UNSUPPORTED"
           elif (.service_tier!="standard" and .service_tier!="default" and .service_tier!="unreported") then "PRICING_SERVICE_TIER_UNSUPPORTED"
           else null end)) as $err
      | . + (if $err!=null then {cost:null, error:$err} else claude_rate_cost($r) end)
      | . + {basis:(if .cost==null then null else $r.basis end)}] as $priced
    | [$priced[] | select(.kind=="main")] as $main
    | (any($priced[]; . as $p | any(cfields[]; $p[.] | ctok))) as $seen_token
    | ($priced | cost_errors) as $reasons
    | ($priced | map(select(.cost==null)) | length) as $unknown
    | {
        estimated_cost_usd: ($priced | sumcost),
        assumptions: ["API 표준 요금 환산, 실제 청구액 아님; 미보고 speed·inference_geo·service_tier는 표준으로 가정"],
        usage: {input_tokens:sumtok($main;"input_tokens"), output_tokens:sumtok($main;"output_tokens"),
                cache_read_input_tokens:sumtok($main;"cache_read_input_tokens"), cache_creation_input_tokens:sumtok($main;"cache_creation_input_tokens"),
                api_requests:$u.api_requests},
        check: (if ($seen_token|not)
                 then {status:"unavailable",error:($reasons|keys|first)}
                 elif ($main|length)<($u.api_requests // 0) or ($u.usage_unidentified_records // 0)>0 or any($priced[]; .kind=="unknown" or (ccomplete|not))
                 then {status:"partial",error:($reasons|keys|first)}
                 else {status:"transcript",error:null} end),
        pricing_basis: ([$main[] | .basis | strings] | unique | if length==0 then null else join("+") end),
        breakdown: {
          api_requests:$u.api_requests, advisor_requests:($priced|map(select(.kind=="advisor"))|length),
          unknown_components:$unknown,
          main_estimated_cost_usd:($main | sumcost),
          main_pricing_complete:(($u.api_requests|type)=="number" and ($main|length)==$u.api_requests
            and ($main|length)>0 and ($u.usage_unidentified_records // 0)==0 and all($main[]; .cost!=null)),
          main_priced_model:($main|map(.model)|unique|if length==1 then .[0] else null end),
          advisor_estimated_cost_usd:($priced | map(select(.kind=="advisor")) | sumcost),
          reasons:$reasons,
          by_model:($priced|group_by(.model)|map({
            model:(.[0].model // "unknown"), estimated_cost_usd:sumcost,
            unknown_components:(map(select(.cost==null))|length), reasons:cost_errors,
            main_requests:(map(select(.kind=="main"))|length),
            advisor_requests:(map(select(.kind=="advisor"))|length),
            main_tokens:toks(map(select(.kind=="main"))),
            advisor_tokens:toks(map(select(.kind=="advisor"))),
            advisor_estimated_cost_usd:(map(select(.kind=="advisor")) | sumcost)
          }))
        }
      }' "$cap"
}
# claude_native_usage_row <capture-file> <est JSON> <check JSON> <identity JSON> → usage.jsonl 행 하나. native_log_usage 의 첫 기록과 재관측(usage-collect.sh)이 같이 쓴다.
#   est = claude_native_detailed_cost 출력(집계 캡처는 {estimated_cost_usd, assumptions, pricing_basis}), check = {status, error}.
#   identity = {schema_version, invocation_id, label, role, model, request_id, exit_code, status(거부·보고 상태 코드, 없으면 ""), prompt_bytes, recorded_at, extra(행 앞에 합칠 필드)}
#     + 있을 때만 unit_id·worker_generation(WORKER 행), observation_revision(재관측 행).
claude_native_usage_row() {
  jq -nc --slurpfile c "$1" --argjson est "$2" --argjson chk "$3" --argjson id "$4" '
    $c[0] as $c | ($est.usage // (if $chk.status == "transcript" then ($c.usage // {}) else {} end)) as $u
    | (if ($c.context_last_turn | type) != "number" then {tokens:null, source:null}
       elif ($c.context_last_turn_source | type) == "string" then {tokens:$c.context_last_turn, source:$c.context_last_turn_source}
       elif $chk.status == "transcript" then {tokens:$c.context_last_turn, source:"last_request_usage"}
       else {tokens:null, source:null} end) as $ctx
    | $id.extra + { schema_version: $id.schema_version, invocation_id: $id.invocation_id, label: $id.label, role: $id.role, cli: "claude_native", backend: "claude_native", model: $id.model,
        effort: ($c.efforts_observed[0] // null), session: $c.agent_id, request_id: $id.request_id, agent_id: $c.agent_id, parent_session_id: $c.session_id,
        cost_usd: null, cost_kind: (if $est.estimated_cost_usd == null then "unknown" else "estimated" end), estimated_cost_usd: $est.estimated_cost_usd,
        pricing_basis: (if $est.estimated_cost_usd == null then null else $est.pricing_basis end), pricing_assumptions: $est.assumptions, long_context_turns: null,
        input_uncached: ($u.input_tokens // null), cache_read: ($u.cache_read_input_tokens // null), cache_write: ($u.cache_creation_input_tokens // null),
        output: ($u.output_tokens // null), reasoning_output: null,
        input_effective: (if $u.input_tokens == null then null else ($u.input_tokens + $u.cache_read_input_tokens + $u.cache_creation_input_tokens) end),
        input_per_turn: null, context_last_turn: $ctx.tokens, context_source: $ctx.source, context_window: null, context_window_source: null, tokens_total: null,
        context_peak: (if ($c.context_peak | type) == "number" then $c.context_peak else null end),
        context_first_turn: (if ($c.context_first_turn | type) == "number" then $c.context_first_turn else null end),
        context_compacted: (if ($c.compaction_observed | type) == "boolean" then $c.compaction_observed else null end),
        context_compactions: (if ($c.compaction_count | type) == "number" then $c.compaction_count else null end),
        compaction_pre_tokens: (if ($c.compaction_pre_tokens | type) == "number" then $c.compaction_pre_tokens else null end),
        num_turns: ($u.api_requests // null), duration_ms: null, duration_api_ms: null,
        exit_code: $id.exit_code, success: ($id.exit_code == 0), usage_observation_status: $chk.status,
        usage_error: ([(if $id.status == "" then empty else $id.status end), ($chk.error // empty)] | if length == 0 then null else join("+") end),
        raw_log: $c.agent_transcript_path, source: "claude-native-transcript", prompt_bytes: $id.prompt_bytes, recorded_at: $id.recorded_at }
      + (if $est.breakdown != null then {usage_breakdown:$est.breakdown} else {} end)
      + ($id | with_entries(select(.key == "unit_id" or .key == "worker_generation" or .key == "observation_revision")))'
}
codex_model_pricing() { # model → 가격 JSON / 가격표에 없으면 1
  case "$1" in
    gpt-6.2-astra|gpt-6.3-astra)
      printf '%s' '{"input":8,"cached":0.4,"cache_write_30m":10,"cache_write_12h":20,"output":40,"long_context_input_tokens":272000,"long":{"input":16,"cached":0.8,"cache_write_30m":20,"cache_write_12h":40,"output":60}}' ;;
    gpt-6-astra)
      printf '%s' '{"input":10,"cached":1,"cache_write_30m":12.5,"cache_write_12h":25,"output":50,"long_context_input_tokens":272000,"long":{"input":20,"cached":2,"cache_write_30m":25,"cache_write_12h":50,"output":75}}' ;;
    gpt-5.6-sol)
      printf '%s' '{"input":4,"cached":0.4,"cache_write_30m":5,"cache_write_12h":10,"output":20,"long_context_input_tokens":272000,"long":{"input":8,"cached":0.8,"cache_write_30m":10,"cache_write_12h":20,"output":30}}' ;;
    gpt-6-sol)
      printf '%s' '{"input":2,"cached":0.2,"cache_write_30m":2.5,"cache_write_12h":5,"output":10,"long_context_input_tokens":272000,"long":{"input":4,"cached":0.4,"cache_write_30m":5,"cache_write_12h":10,"output":15}}' ;;
    gpt-5.6-luna)
      printf '%s' '{"input":0.2,"cached":0.02,"cache_write_30m":0.25,"cache_write_12h":0.5,"output":1.2,"long_context_input_tokens":272000,"long":{"input":0.4,"cached":0.04,"cache_write_30m":0.5,"cache_write_12h":1,"output":1.8}}' ;;
    gpt-6-luna)
      printf '%s' '{"input":0.1,"cached":0.01,"cache_write_30m":0.125,"cache_write_12h":0.25,"output":0.5,"long_context_input_tokens":272000,"long":{"input":0.2,"cached":0.02,"cache_write_30m":0.25,"cache_write_12h":0.5,"output":0.75}}' ;;
    *) return 1 ;;
  esac
}
# codex turn 목록 [{i,c,w,w12,o,r}] + 가격 JSON → {estimated_cost_usd, long_context_turns, long_context_undetermined_turns, assumptions[]} (jq 만 사용).
#   turn 마다: uncached = max(0, i − c − w − w12) · 단가는 항상 표준(short) 구간 ·
#   cache_write: w12(12시간 캐시 쓰기 토큰이 이벤트에 **관측**된 경우 — cache_write_12h_input_tokens)는 12시간 단가, 나머지 w 는 30분 단가.
#   w 와 w12 는 서로 겹치지 않는 분류라고 가정한다(w12 가 w 의 부분집합으로 중복 보고되면 캐시 쓰기가 이중 계산된다 — 그 가정도 assumptions 에 남긴다).
#   TTL 근거(observed/assumed)는 w 또는 w12 중 하나라도 0 보다 크면 기록한다(12시간만 있는 turn 도 포함).
#   TTL 분류가 관측되지 않으면(w12 없음) 전부 30분으로 보고 assumptions 에 남긴다. 구간의 캐시 쓰기 단가가 없으면(미등록) 추측하지 않고 estimated=null(unknown).
#   장문 기준은 API 요청 단위다. turn(app server 는 호출 delta) 입력이 기준 이하면 그 안의 모든 요청도 기준 이하라 표준 단가가 확정이다.
#   기준을 넘는 turn 은 개별 요청이 넘었는지 알 수 없다 — 장문 단가로 확정하지 않고 표준 단가 값을 하한으로 내며 그 turn 수를 long_context_undetermined_turns 로,
#   long_context_turns 는 null 로 둔다. invocation 누적 토큰으로 판정하지 않는다(작은 turn 여럿의 합이 272K 를 넘어도 미확정이 아니다).
codex_estimate_cost() { # turns_json pricing_json → JSON
  jq -nc --argjson t "$1" --argjson p "$2" '
    def nz: if . == null or . < 0 then 0 else . end;
    ($p.long != null and $p.long_context_input_tokens != null) as $long_registered
    | [ $t[] | (.i|nz) as $i | (.c|nz) as $c | (.w|nz) as $w | (.w12|nz) as $w12 | (.o|nz) as $o
      | { undetermined: ($long_registered and $i > $p.long_context_input_tokens),
          rate_missing: (($w > 0 and $p.cache_write_30m == null) or ($w12 > 0 and $p.cache_write_12h == null)),
          cost: ( (([$i - $c - $w - $w12, 0] | max) * $p.input + $c * $p.cached + $w * ($p.cache_write_30m // 0) + $w12 * ($p.cache_write_12h // 0) + $o * $p.output) / 1000000 ) } ] as $rows
    | ($rows | any(.rate_missing)) as $missing
    | ($rows | map(select(.undetermined)) | length) as $undetermined
    | { estimated_cost_usd: (if $missing then null else ($rows | map(.cost) | add // 0) end),
        long_context_turns: (if $undetermined > 0 then null else 0 end),
        long_context_undetermined_turns: $undetermined,
        assumptions: (if $missing then ["cache_write_rate=unregistered(estimate withheld — no guessed price)"] else
          ["service_tier=standard(assumed; Flex/Batch/Fast tier and regional surcharge not observable)"]
          + (if (($t | map(.w|nz) | add // 0) > 0) or (($t | map(.w12|nz) | add // 0) > 0) then
               (if ($t | map(.w12|nz) | add // 0) > 0 then ["cache_write_ttl=observed(30m/12h split from events; cache_write_12h_input_tokens assumed disjoint from cache_write_input_tokens)"]
                else ["cache_write_ttl=30m(assumed; TTL not observable in events)"] end) else [] end)
          + (if ($long_registered | not) then ["long_context_tier=not_registered(short tier applied to every turn)"]
             elif $undetermined > 0 then ["long_context_tier=undetermined(\($undetermined) turn(s) input > \($p.long_context_input_tokens); per-request input not observable — standard tier used, estimate is a lower bound)"]
             else ["long_context_tier=standard(every turn input <= \($p.long_context_input_tokens), so every request <= \($p.long_context_input_tokens))"] end) end) }'
}

new_invocation_id() { # 호출 직전 생성. 같은 label 재시도를 구분한다
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'
  else printf '%s-%s-%s' "$(date +%s)" "$$" "$RANDOM$RANDOM"; fi
}

# [Modified] claude stream-json JSONL → type=result 이벤트가 **정확히 하나**일 때만 그 객체(= --output-format json 과 같은 객체)를 out 에 쓴다(0).
# 그 외에는 out 을 만들지 않고 1 을 돌려주며 사유를 stderr 에 남긴다 — 중간의 유효해 보이는 이벤트를 골라 승인하지 않는다(`tail -1` 선택 제거):
#   CLAUDE_RESULT_MISSING  result 0개(빈 파일 포함)        CLAUDE_RESULT_MULTIPLE result n≥2 개(하위 Agent·백그라운드 실행이 result 를 여러 번 남긴 경우)
#   CLAUDE_RESULT_INVALID  result 0개 + JSON 으로 못 읽는 줄이 있음
# 레거시 단일 객체 경로(별도·명시): 파일 전체가 `type` 필드 없는 JSON 객체 정확히 한 줄이면(구형 --output-format json 출력, 테스트 mock) 그 객체를 result 로 쓴다.
# 실제 stream-json 은 모든 이벤트에 type 이 있으므로 이 경로에 들어오지 않는다. 판정은 셸/jq 만 쓴다(추가 모델 호출 없음).
CLAUDE_RESULT_DIAG=""   # 마지막 claude_stream_extract_result 의 진단 코드(성공이면 빈 값) — 호출자가 가드·메시지에 남긴다
claude_stream_extract_result() { # stream_jsonl out_json [label]
  local f="$1" out="$2" label="${3:-}" n_r=0 n_u=0 n_b=0 n_o=0 kind n
  CLAUDE_RESULT_DIAG=""
  rm -f "$out"
  [ -f "$f" ] || { CLAUDE_RESULT_DIAG=CLAUDE_RESULT_MISSING; echo "[FAIL] CLAUDE_RESULT_MISSING${label:+ ($label)}: stream 파일 없음 — $f" >&2; return 1; }
  while read -r n kind; do
    case "$kind" in R) n_r=$n;; U) n_u=$n;; B) n_b=$n;; O) n_o=$n;; esac
  done < <(jq -R -r 'if length==0 then empty else ((fromjson? // {"__bad__":true})
            | if (type=="object" and .__bad__==true) then "B"
              elif (type=="object" and .type=="result") then "R"
              elif (type=="object" and (has("type")|not)) then "U"
              else "O" end) end' "$f" 2>/dev/null | sort | uniq -c | awk '{print $1, $2}')
  # [Modified: GOAL-6] result 가 1개여도 JSON 으로 읽을 수 없는 줄이 섞여 있으면 조용히 성공시키지 않는다(원본 보존, INVALID)
  if [ "$n_r" -eq 1 ] && [ "$n_b" -gt 0 ]; then
    CLAUDE_RESULT_DIAG=CLAUDE_RESULT_INVALID
    echo "[FAIL] CLAUDE_RESULT_INVALID${label:+ ($label)}: result 이벤트 1개 + JSON 으로 읽을 수 없는 줄 $n_b 개 — 손상된 stream 을 수용하지 않는다. 원본: $f" >&2
    return 1
  fi
  if [ "$n_r" -eq 1 ]; then
    jq -c 'select(type=="object" and .type=="result")' "$f" > "$out" && return 0
    rm -f "$out"; CLAUDE_RESULT_DIAG=CLAUDE_RESULT_INVALID; echo "[FAIL] CLAUDE_RESULT_INVALID${label:+ ($label)}: result 이벤트를 다시 읽지 못함 — $f" >&2; return 1
  fi
  if [ "$n_r" -eq 0 ] && [ "$n_b" -eq 0 ] && [ "$n_o" -eq 0 ] && [ "$n_u" -eq 1 ]; then
    jq -c 'select(type=="object")' "$f" > "$out" && return 0   # 레거시 단일 객체 경로
    rm -f "$out"; CLAUDE_RESULT_DIAG=CLAUDE_RESULT_INVALID; echo "[FAIL] CLAUDE_RESULT_INVALID${label:+ ($label)}: 단일 객체를 다시 읽지 못함 — $f" >&2; return 1
  fi
  if [ "$n_r" -ge 2 ]; then
    CLAUDE_RESULT_DIAG=CLAUDE_RESULT_MULTIPLE
    echo "[FAIL] CLAUDE_RESULT_MULTIPLE${label:+ ($label)}: stream-json 에 result 이벤트가 $n_r 개 — 어느 것도 자동 선택하지 않는다(하위 Agent/백그라운드 실행 의심). 원본: $f" >&2
  elif [ "$n_b" -gt 0 ]; then
    CLAUDE_RESULT_DIAG=CLAUDE_RESULT_INVALID
    echo "[FAIL] CLAUDE_RESULT_INVALID${label:+ ($label)}: result 이벤트 없음 + JSON 으로 읽을 수 없는 줄 $n_b 개. 원본: $f" >&2
  else
    CLAUDE_RESULT_DIAG=CLAUDE_RESULT_MISSING
    echo "[FAIL] CLAUDE_RESULT_MISSING${label:+ ($label)}: stream-json 에 result 이벤트가 없음(이벤트 $((n_u + n_o))줄). 원본: $f" >&2
  fi
  return 1
}
# claude stream-json JSONL 의 마지막 assistant 메시지 usage → 그 호출 시점의 실제 컨텍스트(input + cache_read + cache_creation). 없으면 null.
claude_stream_context_last_turn() { # stream_jsonl
  jq -c 'select(type=="object" and .type=="assistant" and (.message.usage|type)=="object") | .message.usage
         | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))' "$1" 2>/dev/null | tail -1
}
# codex thread 의 rollout(~/.codex/sessions/**/rollout-*-<thread_id>.jsonl) 마지막 token_count 이벤트 → {context_last_turn, context_window}.
# 관측 전용: 완료 판정·재실행 판단에는 쓰지 않는다(cli-exit-mismatch 불변식). 파일이 없거나 이벤트가 없으면 null.
codex_rollout_context_last_turn() { # events_jsonl
  local tid f
  tid="$(jq -r 'select(type=="object" and .type=="thread.started") | .thread_id // empty' "$1" 2>/dev/null | head -1)"
  [ -n "$tid" ] || { echo '{"context_last_turn":null,"context_window":null}'; return 0; }
  # 이 invocation 의 thread.started.thread_id 와 파일명이 일치하는 rollout 만 읽는다 — '가장 최근 rollout' 을 집으면 다른 세션 값이 섞인다.
  # 정확히 1개가 아니면(없음·중복) 측정 불가로 null — 추측으로 고르지 않는다.
  local matches; matches="$(find "${CODEX_HOME:-$HOME/.codex}/sessions" -type f -name "rollout-*-$tid.jsonl" 2>/dev/null)"
  f="$(printf '%s\n' "$matches" | grep -c . | { read -r n; [ "$n" -eq 1 ] && printf '%s' "$matches"; })"
  [ -n "$f" ] || { echo '{"context_last_turn":null,"context_window":null}'; return 0; }
  jq -c 'select(type=="object" and .type=="event_msg" and .payload.type=="token_count" and (.payload.info|type)=="object") | .payload.info
         | {context_last_turn:(.last_token_usage.input_tokens // null), context_window:(.model_context_window // null)}' "$f" 2>/dev/null | tail -1 \
    || echo '{"context_last_turn":null,"context_window":null}'
}

# claude --output-format json 결과 파일 → 행 1개.  usage 핵심 필드(usage.input_tokens)가 없으면 경고 후 생략(pipeline 실패 아님).
# 옆에 <result_file>.stream.jsonl 이 있으면 context_last_turn(마지막 assistant 메시지의 입력 합)을 채운다. context_window 는 result.modelUsage 에서.
# [Added: GOAL-6] 결과를 판정할 수 없는 claude invocation(result 0개/복수/파싱 실패) 의 행 — 비용·토큰은 null(0 아님), cost_kind=unknown.
#   stream 에서 안전하게 관측되는 것(마지막 assistant usage 의 입력 합 = context_last_turn)만 채우고 중복 합산은 하지 않는다.
#   usage_observation_status: partial(일부 관측) | unavailable(관측 없음), usage_error: 진단 코드, raw_log: 원본 경로. 완료 판정과는 별개의 telemetry 다.
log_claude_usage_unavailable() { # label role model stream_file exit_code invocation_id diag
  local label="$1" role="$2" model="$3" stream="$4" rc="${5:-0}" inv="$6" diag="${7:-CLAUDE_RESULT_MISSING}" ctx='null' status=unavailable
  [ -n "$inv" ] || inv="$(new_invocation_id)"
  if [ -f "$stream" ]; then ctx="$(claude_stream_context_last_turn "$stream")"; [ -n "$ctx" ] || ctx='null'; fi
  [ "$ctx" = null ] || status=partial
  jq -nc --arg label "$label" --arg role "$role" --arg model "$model" --arg inv "$inv" --argjson ctx "$ctx" --arg status "$status" --arg err "$diag" \
    --arg raw "$stream" --argjson rc "$rc" --argjson v "$USAGE_SCHEMA_VERSION" --arg now "$(date '+%FT%T%z')" --argjson extra "${USAGE_ROW_EXTRA_JSON:-null}" '
    ($extra // {}) + { schema_version: $v, invocation_id: $inv, label: $label, role: $role, cli: "claude", model: $model, session: null,
      cost_usd: null, cost_kind: "unknown", estimated_cost_usd: null, pricing_basis: null, pricing_assumptions: null, long_context_turns: null,
      input_uncached: null, cache_read: null, cache_write: null, output: null, reasoning_output: null, input_effective: null, input_per_turn: null,
      context_last_turn: $ctx, context_window: null, tokens_total: null, num_turns: null, duration_ms: null, duration_api_ms: null,
      exit_code: $rc, success: false, usage_observation_status: $status, usage_error: $err, raw_log: $raw,
      source: "claude-stream", recorded_at: $now }' >> "$WORK_DIR/usage.jsonl"
}
# [Modified: GOAL-6] usage 핵심 필드(usage.input_tokens)가 없어도 행을 생략하지 않고 unknown 행으로 남긴다(실제로 시작한 invocation 1개 = 행 1개).
log_claude_usage() { # label role model result_file [exit_code] [invocation_id]
  local label="$1" role="$2" model="$3" result_file="$4" rc="${5:-0}" inv="${6:-}" ctx='null'
  [ -n "$inv" ] || inv="$(new_invocation_id)"
  if ! jq -e '.usage.input_tokens != null' "$result_file" >/dev/null 2>&1; then
    echo "[WARN] usage 필드 없음 — unknown 행으로 기록(비용·토큰 null): $result_file" >&2
    log_claude_usage_unavailable "$label" "$role" "$model" "$result_file.stream.jsonl" "$rc" "$inv" USAGE_FIELDS_MISSING
    return 0
  fi
  if [ -f "$result_file.stream.jsonl" ]; then ctx="$(claude_stream_context_last_turn "$result_file.stream.jsonl")"; [ -n "$ctx" ] || ctx='null'; fi
  jq -c --arg label "$label" --arg role "$role" --arg model "$model" --arg inv "$inv" --argjson ctx "$ctx" \
    --argjson rc "$rc" --argjson v "$USAGE_SCHEMA_VERSION" --arg now "$(date '+%FT%T%z')" --argjson extra "${USAGE_ROW_EXTRA_JSON:-null}" '
    ($extra // {}) + {
      schema_version: $v,
      invocation_id: $inv,
      label: $label, role: $role, cli: "claude", model: $model,
      session: (.session_id // null),
      cost_usd: (.total_cost_usd // null),
      cost_kind: (if .total_cost_usd != null then "reported" else "unknown" end),
      estimated_cost_usd: null, pricing_basis: null,
      pricing_assumptions: null, long_context_turns: null,
      input_uncached: (.usage.input_tokens // null),
      cache_read: (.usage.cache_read_input_tokens // 0),
      cache_write: (.usage.cache_creation_input_tokens // 0),
      output: (.usage.output_tokens // null),
      reasoning_output: null,
      input_effective: ((.usage.input_tokens // 0) + (.usage.cache_read_input_tokens // 0) + (.usage.cache_creation_input_tokens // 0)),
      input_per_turn: (if ((.num_turns // 0) > 0)
                       then ((((.usage.input_tokens // 0) + (.usage.cache_read_input_tokens // 0) + (.usage.cache_creation_input_tokens // 0)) / .num_turns) | floor)
                       else null end),
      context_last_turn: $ctx,
      context_window: ((.modelUsage // {}) as $mu | ($mu[$model].contextWindow? // ($mu | to_entries | first.value.contextWindow? // null))),
      tokens_total: null,
      num_turns: (.num_turns // null),
      duration_ms: (.duration_ms // null),
      duration_api_ms: (.duration_api_ms // null),
      exit_code: $rc, success: ($rc == 0),
      usage_observation_status: "complete", usage_error: null, raw_log: null,
      source: "claude-result",
      recorded_at: $now
    }' "$result_file" >> "$WORK_DIR/usage.jsonl"
}

# [Added: 리뷰 1] codex invocation 의 usage 를 판정할 수 없을 때의 행 — 비용·토큰 null(0 아님), cost_kind unknown. 모델 재호출 없음, 원본 경로 보존.
#   status: partial(유효한 turn 이 일부 있음) | unavailable(없음). err: USAGE_EVENTS_MISSING | USAGE_EVENTS_CORRUPT | USAGE_FIELDS_INCOMPLETE
codex_usage_unknown_row() { # label role model events rc inv err status
  jq -nc --arg label "$1" --arg role "$2" --arg model "$3" --arg raw "$4" --argjson rc "$5" --arg inv "$6" --arg err "$7" --arg status "$8" \
    --argjson v "$USAGE_SCHEMA_VERSION" --arg now "$(date '+%FT%T%z')" --argjson extra "${USAGE_ROW_EXTRA_JSON:-null}" '
    ($extra // {}) + { schema_version: $v, invocation_id: $inv, label: $label, role: $role, cli: "codex", model: $model, session: null,
      cost_usd: null, cost_kind: "unknown", estimated_cost_usd: null, pricing_basis: null, pricing_assumptions: null, long_context_turns: null, long_context_undetermined_turns: null,
      input_uncached: null, cache_read: null, cache_write: null, output: null, reasoning_output: null, input_effective: null, input_per_turn: null,
      context_last_turn: null, context_window: null, tokens_total: null, num_turns: null, duration_ms: null, duration_api_ms: null,
      exit_code: $rc, success: ($rc == 0), usage_observation_status: $status, usage_error: $err, raw_log: $raw,
      source: "codex-events", recorded_at: $now }' >> "$WORK_DIR/usage.jsonl"
}
# codex exec --json 이벤트 JSONL → 행 1개. invocation 의 모든 turn.completed.usage 를 합산한다(위 v3 매핑).
# [Modified: 리뷰 1] 관측하지 못한 비용을 0 달러로 적지 않는다 — 다음 중 하나면 합산하지 않고 unknown 행 1개를 남긴다(작업 실패 아님·재실행 없음):
#   · JSON 으로 읽을 수 없는 줄이 하나라도 있음(USAGE_EVENTS_CORRUPT — 정상 이벤트만 합산해 complete 로 적으면 과소 집계다)
#   · turn.completed 중 usage 가 객체가 아니거나 필수 필드(input_tokens·output_tokens)가 숫자가 아닌 것이 있음(USAGE_FIELDS_INCOMPLETE — `usage:{}` 를 0 으로 읽지 않는다)
#   · turn.completed 가 없음(USAGE_EVENTS_MISSING). plain "tokens used" 텍스트는 읽지 않는다.
#   선택 필드(cached/cache_write/cache_write_12h/reasoning)는 없으면 0, 있는데 숫자가 아니면 INCOMPLETE. 음수는 0 으로 본다.
log_codex_usage() { # label role model events_jsonl [exit_code] [invocation_id]
  local label="$1" role="$2" model="$3" events="$4" rc="${5:-0}" inv="${6:-}" agg rates basis='null'
  [ -n "$inv" ] || inv="$(new_invocation_id)"
  # 줄 분류: B=JSON 아님, T=turn.completed(유효 usage), X=turn.completed(usage 불완전), O=그 외 이벤트
  local scan n_b=0 n_t=0 n_x=0 n kind
  scan="$(jq -R -r 'if length==0 then empty else ((fromjson? // {"__bad__":true})
      | if (type=="object" and .__bad__==true) then "B"
        elif (type=="object" and .type=="turn.completed") then
          (if ((.usage|type)=="object" and (.usage.input_tokens|type)=="number" and (.usage.output_tokens|type)=="number"
               and ([.usage.cached_input_tokens, .usage.cache_write_input_tokens, .usage.cache_write_12h_input_tokens, .usage.reasoning_output_tokens]
                    | all(. == null or type=="number"))) then "T" else "X" end)
        else "O" end) end' "$events" 2>/dev/null | sort | uniq -c | awk '{print $1, $2}')"
  while read -r n kind; do case "$kind" in B) n_b=$n;; T) n_t=$n;; X) n_x=$n;; esac; done <<< "$scan"
  local status=unavailable; [ "$n_t" -eq 0 ] || status=partial
  if [ "$n_b" -gt 0 ]; then
    echo "[WARN] codex 이벤트 JSONL 에 JSON 으로 읽을 수 없는 줄 $n_b 개 — 과소 집계를 막기 위해 unknown 행으로 기록(비용·토큰 null, 유효 turn $n_t 개는 합산하지 않음): $events" >&2
    codex_usage_unknown_row "$label" "$role" "$model" "$events" "$rc" "$inv" USAGE_EVENTS_CORRUPT "$status"; return 0
  fi
  if [ "$n_x" -gt 0 ]; then
    echo "[WARN] codex turn.completed usage 에 필수 필드(input_tokens/output_tokens 숫자)가 없는 이벤트 $n_x 개 — unknown 행으로 기록(비용·토큰 null, 0 아님): $events" >&2
    codex_usage_unknown_row "$label" "$role" "$model" "$events" "$rc" "$inv" USAGE_FIELDS_INCOMPLETE "$status"; return 0
  fi
  if [ "$n_t" -eq 0 ]; then
    echo "[WARN] codex 이벤트 JSONL 에 turn.completed usage 없음 — unknown 행으로 기록(비용·토큰 null): $events" >&2
    codex_usage_unknown_row "$label" "$role" "$model" "$events" "$rc" "$inv" USAGE_EVENTS_MISSING unavailable; return 0
  fi
  # turn 목록을 그대로 보존해(turns) 구간별 가격을 turn 단위로 고른다. w12 = cache_write_12h_input_tokens(분리 관측 시만; 없으면 0 → 전부 30분 가정).
  local turns
  turns="$(jq -R -c 'fromjson? | select(type=="object" and .type=="turn.completed") | .usage' "$events" 2>/dev/null \
    | jq -s -c 'def nz: if . == null or . < 0 then 0 else . end;
        map({i:(.input_tokens|nz), c:(.cached_input_tokens|nz), w:(.cache_write_input_tokens|nz), w12:(.cache_write_12h_input_tokens|nz), o:(.output_tokens|nz), r:(.reasoning_output_tokens|nz)})' 2>/dev/null)"
  [ -n "$turns" ] && [ "$(printf '%s' "$turns" | jq 'length')" = "$n_t" ] || { codex_usage_unknown_row "$label" "$role" "$model" "$events" "$rc" "$inv" USAGE_EVENTS_CORRUPT unavailable; return 0; }
  agg="$(printf '%s' "$turns" | jq -c '{turns:length, input_total:(map(.i)|add // 0), cache_read:(map(.c)|add // 0), cache_write:(map(.w + .w12)|add // 0), output:(map(.o)|add // 0), reasoning:(map(.r)|add // 0)}')"
  # 가격표에 있는 모델만 추정한다. 없는 모델은 est=null → cost_kind=unknown (0 달러로 적지 않는다).
  local est='{"estimated_cost_usd":null,"long_context_turns":null,"assumptions":null}'
  if rates="$(codex_model_pricing "$model")"; then
    est="$(codex_estimate_cost "$turns" "$rates")" || est='{"estimated_cost_usd":null,"long_context_turns":null,"assumptions":null}'
    basis="\"$CODEX_PRICING_BASIS\""
  fi
  local ctx; ctx="$(codex_rollout_context_last_turn "$events")"; [ -n "$ctx" ] || ctx='{"context_last_turn":null,"context_window":null}'
  jq -nc --arg label "$label" --arg role "$role" --arg model "$model" --arg inv "$inv" --argjson a "$agg" --argjson est "$est" --argjson basis "$basis" \
    --argjson ctx "$ctx" \
    --argjson rc "$rc" --argjson v "$USAGE_SCHEMA_VERSION" --arg now "$(date '+%FT%T%z')" --argjson extra "${USAGE_ROW_EXTRA_JSON:-null}" '
    ([$a.input_total - $a.cache_read - $a.cache_write, 0] | max) as $uncached
    | ($extra // {}) + {
      schema_version: $v,
      invocation_id: $inv,
      label: $label, role: $role, cli: "codex", model: $model,
      session: null,
      cost_usd: null,
      cost_kind: (if $est.estimated_cost_usd == null then "unknown" else "estimated" end),
      estimated_cost_usd: $est.estimated_cost_usd, pricing_basis: (if $est.estimated_cost_usd == null then null else $basis end),
      pricing_assumptions: $est.assumptions, long_context_turns: $est.long_context_turns, long_context_undetermined_turns: $est.long_context_undetermined_turns,
      input_uncached: $uncached, cache_read: $a.cache_read, cache_write: $a.cache_write, output: $a.output,
      reasoning_output: $a.reasoning,
      input_effective: ($uncached + $a.cache_read + $a.cache_write),
      input_per_turn: (if $a.turns > 0 then (($uncached + $a.cache_read + $a.cache_write) / $a.turns | floor) else null end),
      context_last_turn: $ctx.context_last_turn, context_window: $ctx.context_window,
      tokens_total: ($uncached + $a.cache_read + $a.cache_write + $a.output),
      num_turns: $a.turns, duration_ms: null, duration_api_ms: null,
      exit_code: $rc, success: ($rc == 0),
      usage_observation_status: "complete", usage_error: null, raw_log: null,
      source: "codex-events",
      recorded_at: $now
    }' >> "$WORK_DIR/usage.jsonl"
}

# usage 행 공통 필드(backend·effort·prompt_bytes, WORKER·REVIEWER 면 delivery) — router 가 호출 직전에 만들어 지역 변수 USAGE_ROW_EXTRA_JSON 으로 둔다.
# 여섯 기록 함수(claude CLI·codex exec·app server·native)는 그 값을 행 앞에 합친다(같은 키는 행 값이 이긴다). bytes 는 토큰이 아니다. 실패하면 {} (호출을 막지 않는다).
usage_row_extra_json() { # ROLE effort prompt conventions
  local bytes=null
  if [ -n "$3" ] || [ -n "$4" ]; then bytes="$(printf '%s%s' "$3" "$4" | LC_ALL=C wc -c | tr -d ' ')"; fi
  jq -nc --arg b "$(role_backend "$1" 2>/dev/null)" --arg e "$2" --argjson pb "$bytes" --arg role "$1" --arg d "${USAGE_DELIVERY_JSON:-}" '
    {backend:(if $b == "" then null else $b end), effort:(if $e == "" then null else $e end), prompt_bytes:$pb}
    + (if ($role == "WORKER" or $role == "REVIEWER") and $d != "" then {delivery:($d | fromjson)} else {} end)' 2>/dev/null || printf '{}'
}
# usage 행 jq 정의 한 벌 — 쓰기 측 중복 검사(native)·usage_summary·사후 보고서가 같이 쓴다(따로 다시 정의하지 않는다). 끝은 ';' 라 뒤에 프로그램을 바로 붙인다.
#   usage_obs_rank    : usage_observation_status 가 없거나 complete·transcript 2, partial 1, 그 밖 0
#   usage_dedup       : 행 배열 → invocation_id 가 같은 행을 묶어 observation_revision(없으면 0)이 가장 큰 행, 그중 관측 등급이 가장 높은 행(같으면 나중 행) 하나만.
#                       순서는 재관측 전 행의 자리다(뒤늦은 보정이 그 호출을 마지막 호출로 만들지 않는다). invocation_id 없는 행은 각각 따로
#   usage_backend_key : .backend(codex_cli 는 codex_exec), backend 가 없으면 cli 로(codex → codex_exec, claude → claude_cli), 그 밖 unknown
USAGE_JQ_DEFS='def usage_obs_rank: (.usage_observation_status // "complete") as $s | if $s == "complete" or $s == "transcript" then 2 elif $s == "partial" then 1 else 0 end;
def usage_dedup: def rev: .value.observation_revision // 0;
  to_entries | group_by(.value.invocation_id // "__row_\(.key)")
  | map(max_by([rev, (.value | usage_obs_rank), .key]) as $best | {at: ((map(select(rev == 0)) | max_by([(.value | usage_obs_rank), .key]) // $best).key), value: $best.value})
  | sort_by(.at) | map(.value);
def usage_cost_unknown: (.cost_usd == null and .estimated_cost_usd == null) or ((.usage_breakdown.unknown_components // 0) > 0);
def usage_observation_incomplete: (.usage_observation_status // "complete") | . != "complete" and . != "transcript";
def usage_backend_key: if .backend == "claude_native" or .backend == "codex_app_server" or .backend == "claude_cli" then .backend
  elif .backend == "codex_cli" then "codex_exec"
  elif .backend == null and .cli == "codex" then "codex_exec"
  elif .backend == null and .cli == "claude" then "claude_cli"
  else "unknown" end;'

# 공통 진입점 — 모든 역할 invocation 이 여기를 지나 기록 누락을 막는다.
log_role_usage() { # cli role model label raw_or_log_path [exit_code] [invocation_id]
  local cli="$1"; shift
  case "$cli" in
    claude) log_claude_usage "$3" "$1" "$2" "$4" "${5:-0}" "${6:-}" ;;
    codex)  log_codex_usage  "$3" "$1" "$2" "$4" "${5:-0}" "${6:-}" ;;
    *) echo "[WARN] usage 기록: 알 수 없는 cli '$cli'" >&2 ;;
  esac
}

# 파생 집계(별도 명령). legacy 행(in/out, v2 codex tokens_total 만 있는 행)도 읽는다. 사용: usage_summary [usage.jsonl] [work_dir]
#   work_dir(기본: usage 파일의 디렉터리)에서 부모 원장과 마지막 수집 기록(usage-collection.json — scripts/lib/usage-collect.sh)을 읽는다. 그 수집이 부모를 온전히 읽지 못했으면 부모는 partial 이다.
# 비용은 provenance 별로 따로 낸다 — 섞은 값은 이름에 estimate 를 붙인다:
#   reported_cost_usd        = provider 가 보고한 cost_usd 의 합(claude)            / cost_usd = 같은 값(외부 호환용 옛 이름, 의미 불변)
#   estimated_cost_usd       = 가격표 추정치 estimated_cost_usd 의 합(codex + native Agent 로 실행한 claude)
#   usage_unobserved_invocations = 사용량을 관측하지 못한 행 수(usage_observation_status 가 complete·transcript 가 아닌 것 — transcript 는 native Agent 전사에서 토큰을 읽은 관측이다)
#   combined_cost_usd_estimate = reported + estimated (실제 청구액이 아니라 비교용 추정치)
#   cost_unknown_invocations = 둘 다 null 인 행 수(가격표에 없는 codex 모델, telemetry 없는 행 등)
# by_role / by_label / by_session: 어느 역할·호출·Claude 세션이 cache read 를 만드는지 보는 그룹 합계(같은 지표 세트).
# cache_read_per_turn = cache_read 합 / num_turns 합(num_turns 를 보고한 행만) — turn 당 다시 읽히는 문맥 크기의 근사치.
# num_turns 가 하나도 없으면 null. 임계치·자동 판단은 두지 않는다(관측값만 제공).
# 모든 지표는 usage_dedup 으로 묶은 행으로 낸다(duplicate_usage_rows = 묶여 빠진 행 수). num_turns 의 뜻은 backend 마다 달라
# 묶음(전체·그룹)의 행이 한 backend 일 때만 num_turns·cache_read_per_turn 을 내고 섞이면 null 이다 — backend 별 합은 num_turns_by_backend.
# scope 는 러너가 띄운 자식 호출뿐이다. main_orchestrator 는 같은 디렉터리의 parent-usage.jsonl(부모 오케스트레이터 원장 — scripts/lib/parent-usage.sh)에
# 이 피처(feature.json 의 feature)에 귀속되는 행이 있을 때만 parent_usage_summary 의 값으로 바뀌고, 없으면 지금의 unobserved 객체 그대로다. 전사는 파싱하지 않는다.
# 부모 값은 자식 합계(invocations·비용·토큰)에 더하지 않는다.
# explore = 같은 디렉터리의 explore-usage.jsonl(부모가 직접 띄운 Explore — scripts/lib/explore-usage.sh)에서 자식·부모와 겹치는 요청을 뺀 별도 묶음이다. 자식 합계에 더하지 않는다.
#   자식 행·귀속 가능한 부모 행·Explore 원장이 모두 없을 때만 {} 다. explore-usage.sh 를 source 하지 않은 도구의 요약에는 explore 키가 없다(미집계 — 0건 관측이 아니다).
# feature_total = 피처 확인액(자식 + 부모 귀속 + Explore 귀속 — 재관측으로 확인한 자식 요청은 부모·Explore 에서 빼 한 번만 센다). 이 함수만 계산하고 모든 보고·예산은 옮겨 쓴다.
#   complete 는 모르는 금액(제외 항목 포함)·부분 관측·미관측 결속 세션·열린 재관측 사유가 하나도 없을 때만 true 다. incomplete_reasons 는 사유 코드(공백 없는 한 낱말)다.
#   부모·Explore 요약 함수를 source 하지 않은 도구의 요약에는 이 키가 없다.
usage_summary() {
  local f="${1:-$WORK_DIR/usage.jsonl}" s dir fid keys='[]' parent='null' explore='null' record=/dev/null unreadable=0
  dir="${2:-$(dirname "$f")}"
  [ ! -f "$dir/usage-collection.json" ] || record="$dir/usage-collection.json"
  fid="$(jq -r '.feature // empty' "$dir/feature.json" 2>/dev/null || true)"; [ -n "$fid" ] || fid="${FEATURE_ID:-}"
  if declare -F native_usage_verified_keys >/dev/null; then keys="$(native_usage_verified_keys "$dir")" || return 1; fi
  # 귀속 가능한 부모 행이 있으면 자식 행(usage.jsonl)이 없어도 부모 관측을 낸다 — 자식 행이 없을 때의 집계는 빈 입력(/dev/null)의 자식 집계다.
  if declare -F parent_usage_summary >/dev/null; then
    parent="$(parent_usage_summary "$dir" "$fid" "" "$keys" 2>/dev/null | jq -c '{main_orchestrator, observed_at, unobserved_sessions: (.unobserved_sessions // [] | length)}')" && [ -n "$parent" ] || parent='{"failed":true}'
  fi
  [ -s "$f" ] || [ -s "$dir/explore-usage.jsonl" ] || jq -e '.main_orchestrator != null' <<< "$parent" >/dev/null || { echo '{}'; return 0; }
  if declare -F explore_usage_summary >/dev/null; then
    explore="$(explore_usage_summary "$dir" "$fid" "$keys")" || return 1
  fi
  s="$(_usage_summary_child "$( [ -s "$f" ] && echo "$f" || echo /dev/null)")" || return 1
  # 호출자가 읽힌 줄만 넘겼어도 원장에 읽을 수 없는 줄이 있으면 완전 집계가 아니다
  [ ! -f "$dir/usage.jsonl" ] || unreadable="$(jq -nR '[inputs | select(test("\\S")) | (fromjson? // null) | select(type != "object")] | length' "$dir/usage.jsonl")" || return 1
  jq --argjson parent "$parent" --argjson explore "$explore" --argjson unreadable "$unreadable" --slurpfile record "$record" '
    def degrade($incomplete): if .status == "observed" and $incomplete then .status = "partial" else . end;
    def excluded($requests; $cost; $unknown): {requests: ($requests // 0), estimated_cost_usd: ($cost // 0), cost_unknown_requests: ($unknown // 0)};
    def parent_excluded: excluded(.requests; .total_estimated_cost_usd // .estimated_cost_usd; .cost_unknown_requests_including_auxiliary // .cost_unknown_requests);
    def explore_excluded: excluded(.requests; .confirmed_cost_usd; .cost_unknown_requests);
    ($record[0] // {}) as $record
    | ($record.parent | . != null and (.failed or any(.sessions[]; .incomplete | length > 0))) as $parent_partial
    | ($record.explore | . != null and (.failed or (.issues | length) > 0 or any(.sessions[]; .status != "observed"))) as $explore_partial
    | (if $parent.main_orchestrator == null then . else .main_orchestrator = ($parent.main_orchestrator | degrade($parent_partial)) end)
    | (if $explore == null then . else .explore = ($explore | degrade($explore_partial)) end)
    | if $parent == null or $explore == null then .
      else
        .explore as $x
        | ($parent.main_orchestrator // {}) as $m
        | ($m.attributed | parent_excluded) as $pa
        | {parent_shared: ($m.shared | parent_excluded), parent_unattributed_in_window: ($m.unattributed_in_window | parent_excluded),
           explore_shared: ($x.shared | explore_excluded), explore_unattributed: ($x.unattributed | explore_excluded)} as $out
        | [if .cost_unknown_invocations > 0 then "child_cost_unknown" else empty end,
           if .incomplete_invocations > .cost_unknown_invocations then "child_observation_partial" else empty end,
           if $unreadable > 0 then "child_records_unreadable" else empty end,
           if $record.native.failed == true then "child_collection_failed" else empty end,
           if ($record.native.issues // [] | length) > 0 then "child_reobservation_open" else empty end,
           if $parent.failed == true then "parent_summary_failed" elif $parent.main_orchestrator == null and $parent.observed_at == null then "parent_unobserved" else empty end,
           if $record.parent.failed == true then "parent_collection_failed" elif $parent_partial then "parent_observation_partial" else empty end,
           if ($parent.unobserved_sessions // 0) > 0 then "parent_session_unobserved" else empty end,
           if $pa.cost_unknown_requests > 0 then "parent_cost_unknown" else empty end,
           if $out.parent_shared.cost_unknown_requests > 0 then "parent_shared_cost_unknown" else empty end,
           if $out.parent_unattributed_in_window.cost_unknown_requests > 0 then "parent_unattributed_cost_unknown" else empty end,
           if $record.explore == null then "explore_not_collected" elif $record.explore.failed then "explore_collection_failed" elif $explore_partial then "explore_observation_partial" else empty end,
           if $x.agents.agent_id_missing + $x.agents.transcript_missing + $x.agents.id_conflict > 0 then "explore_agent_unresolved" else empty end,
           if $x.attributed.cost_unknown_requests > 0 then "explore_cost_unknown" else empty end,
           if $out.explore_shared.cost_unknown_requests > 0 then "explore_shared_cost_unknown" else empty end,
           if $out.explore_unattributed.cost_unknown_requests > 0 then "explore_unattributed_cost_unknown" else empty end] as $reasons
        | (.combined_cost_usd_estimate // 0) as $child
        | .feature_total = {
            confirmed_cost_usd: ($child + $pa.estimated_cost_usd + $x.attributed.confirmed_cost_usd),
            child_confirmed_cost_usd: $child, parent_confirmed_cost_usd: $pa.estimated_cost_usd, explore_confirmed_cost_usd: $x.attributed.confirmed_cost_usd,
            complete: ($reasons == []), incomplete_reasons: $reasons,
            excluded: ($out + {
              cost_unknown: {child_invocations: .cost_unknown_invocations,
                parent_requests: ($pa.cost_unknown_requests + $out.parent_shared.cost_unknown_requests + $out.parent_unattributed_in_window.cost_unknown_requests),
                explore_requests: ($x.attributed.cost_unknown_requests + $out.explore_shared.cost_unknown_requests + $out.explore_unattributed.cost_unknown_requests)},
              unobserved_parent_sessions: ($parent.unobserved_sessions // 0)})}
      end' <<< "$s"
}
# usage_summary 의 결과 → 피처 확인액 한 조각. feature_total 이 없으면 null. 종료 로그와 --cost-report 가 같이 쓴다.
USAGE_FEATURE_TOTAL_JQ='
  def feature_total_text:
    def money: "$" + (. * 10000 | round / 10000 | tostring);
    .feature_total | if . == null then null else
      .excluded as $x
      | "피처 확인액 \(.confirmed_cost_usd | money)(자식 \(.child_confirmed_cost_usd | money) + 부모 \(.parent_confirmed_cost_usd | money) + Explore \(.explore_confirmed_cost_usd | money), "
        + (if .complete then "완전 집계" else "부분 집계: " + (.incomplete_reasons | join(", ")) end)
        + ") / 제외 공유 \($x.parent_shared.estimated_cost_usd + $x.explore_shared.estimated_cost_usd | money)"
        + "·미귀속 \($x.parent_unattributed_in_window.estimated_cost_usd + $x.explore_unattributed.estimated_cost_usd | money)"
        + "·단가 미확인 \($x.cost_unknown | .child_invocations + .parent_requests + .explore_requests)건" end;'
_usage_summary_child() { # usage.jsonl → 자식 호출 집계(main_orchestrator 는 unobserved 객체)
  local f="$1"
  jq -s "$USAGE_JQ_DEFS"'
    length as $raw_rows
    | usage_dedup
    | def metrics: (map(usage_backend_key) | unique) as $backends | {
      invocations: length,
      backends: $backends,
      cost_usd: (map(.cost_usd // 0) | add),
      reported_cost_usd: (map(.cost_usd // 0) | add),
      estimated_cost_usd: (map(.estimated_cost_usd // 0) | add),
      combined_cost_usd_estimate: (map((.cost_usd // 0) + (.estimated_cost_usd // 0)) | add),
      cost_unknown_invocations: (map(select(usage_cost_unknown)) | length),
      incomplete_invocations: (map(select(usage_cost_unknown or usage_observation_incomplete)) | length),
      partial_cost_invocations: (map(select(usage_cost_unknown and (.cost_usd != null or .estimated_cost_usd != null))) | length),
      advisor_requests: (map(.usage_breakdown.advisor_requests // 0) | add // 0),
      known_advisor_estimated_cost_usd: (map(.usage_breakdown.advisor_estimated_cost_usd | numbers) | add),
      advisor_tokens: (reduce (.[] | .usage_breakdown.advisor_tokens // ([.usage_breakdown.by_model[]?.advisor_tokens] |
          reduce (.[] | to_entries[]) as $kv ({}; if ($kv.value|type)=="number" then .[$kv.key] += $kv.value else . end))
        | to_entries[]) as $kv ({input:null,output:null,cache_read:null,cache_write:null};
          if ($kv.value|type)=="number" then .[$kv.key] += $kv.value else . end)),
      unknown_components: (map(.usage_breakdown.unknown_components // 0) | add // 0),
      cost_unknown_reasons: (reduce (.[] | .usage_breakdown.reasons // {} | to_entries[]) as $kv ({}; .[$kv.key] += $kv.value)),
      # 금액별 관측 건수 — 금액과 같은 행에서 세어 합계 0 이 실제 0 인지 관측 없음인지 가른다
      reported_observed_invocations: (map(select(.cost_usd | type == "number")) | length),
      estimated_observed_invocations: (map(select(.estimated_cost_usd | type == "number")) | length),
      usage_unobserved_invocations: (map(select((.usage_observation_status // "complete") as $s | $s != "complete" and $s != "transcript")) | length),
      pricing_bases: (map(.pricing_basis // empty) | unique),
      cache_read: (map(.cache_read // 0) | add),
      num_turns: (if ($backends | length) == 1 then (map(.num_turns // 0) | add) else null end),
      output: (map(.output // .out // 0) | add),
      reasoning_output: (map(.reasoning_output // 0) | add),
      cache_read_per_turn: (
        (map(select(.num_turns != null))) as $t
        | if ($backends | length) == 1 and ($t | map(.num_turns) | add // 0) > 0
          then (($t | map(.cache_read // 0) | add) / ($t | map(.num_turns) | add))
          else null end),
      # 워커 세션 관측(native 워커 행만 값이 있다): 숫자가 아닌 값은 빼고, 해당 값이 하나도 없으면 null(0 으로 적지 않는다). cache_write 는 cache_read 와 같이 null 을 0 으로 본다
      cache_write: (map(.cache_write // 0) | add),
      num_turns_unobserved_invocations: (map(select(.num_turns == null)) | length),
      context_peak_max: (map(.context_peak | numbers) | max),
      context_compactions: (map(.context_compactions | numbers) | if length == 0 then null else add end),
      compaction_pre_tokens_max: (map(.compaction_pre_tokens | numbers) | max)
    };
    def grouped(key): group_by(key) | map({key: (.[0] | key), value: metrics}) | from_entries;
    {claude_cli: "claude -p 결과의 num_turns(CLI 보고)", codex_exec: "turn.completed 이벤트 수", codex_app_server: "호출당 1(turn/start 1회)",
     claude_native: "API 요청 수(전사의 message.id)", unknown: "출처 불명"} as $turn_meaning
    | metrics + {
      scope: "child_invocations",
      main_orchestrator: {status: "unobserved", reason: "대화형 메인 세션 전사는 다른 작업과 섞여 러너가 귀속할 수 없다 — 이 합계는 러너가 띄운 자식 호출만이다"},
      duplicate_usage_rows: ($raw_rows - length),
      failed_invocations: (map(select(.success == false)) | length),
      pricing_assumptions: ([.[] | .pricing_assumptions | (arrays | .[]), strings] | unique),
      long_context_undetermined_invocations: (map(select((.long_context_undetermined_turns // 0) > 0)) | length),
      num_turns_by_backend: (group_by(usage_backend_key) | map((.[0] | usage_backend_key) as $k | {key: $k, value: {
        meaning: $turn_meaning[$k],
        num_turns: (map(.num_turns | numbers) | if length == 0 then null else add end),
        invocations: length,
        num_turns_unobserved_invocations: (map(select(.num_turns == null)) | length)}}) | from_entries),
      input_uncached: (map(.input_uncached // .in // 0) | add),
      cache_write: (map(.cache_write // 0) | add),
      tokens_total_codex: (map(select(.cli == "codex") | .tokens_total // 0) | add),
      cost_note: "reported_cost_usd = provider 보고(claude -p) / estimated_cost_usd = 토큰 × API 표준 요금 환산 추정치(codex, native Agent 로 실행한 claude — 구독 사용량·실제 청구액 아님) / combined 는 두 값의 합(실제 청구액 아님) / cost_unknown_invocations 는 둘 다 null 인 호출 수",
      by_role: grouped(.role // "legacy"),
      by_label: grouped(.label // "legacy"),
      by_session: grouped(.session // "none"),
      by_cli: grouped(.cli // "legacy"),
      by_source: grouped(.source // "legacy"),
      by_model: ([.[] | . as $row
        | if (($row.usage_breakdown.by_model // []) | length) == 0 then .
          else $row.usage_breakdown.by_model[] | . as $model
            | ($model.main_requests > 0 and $model.main_requests == $row.num_turns and $model.model == $row.model) as $owns_context
            | $row + {model:$model.model, estimated_cost_usd:$model.estimated_cost_usd,
                      usage_breakdown:{unknown_components:$model.unknown_components, reasons:($model.reasons // {}), advisor_requests:$model.advisor_requests,
                        advisor_tokens:$model.advisor_tokens, advisor_estimated_cost_usd:$model.advisor_estimated_cost_usd},
                      context_peak:(if $owns_context then $row.context_peak else null end),
                      context_compactions:(if $owns_context then $row.context_compactions else null end),
                      compaction_pre_tokens:(if $owns_context then $row.compaction_pre_tokens else null end),
                      num_turns:$model.main_requests,
                      cache_read:([$model.main_tokens.cache_read, $model.advisor_tokens.cache_read] | map(numbers) | add),
                      cache_write:([$model.main_tokens.cache_write, $model.advisor_tokens.cache_write] | map(numbers) | add),
                      output:([$model.main_tokens.output, $model.advisor_tokens.output] | map(numbers) | add), out:null}
          end] | grouped(.model // "legacy")),
      by_unit: grouped(.unit_id // "none"),
      by_worker_generation: grouped(if .worker_generation == null then "none" else (.worker_generation | tostring) end)
    }' "$f"
}
# [Added] 러너 완료 보고용 한 줄 요약 — usage_summary 와 같은 숫자를 쓴다(별도 계산 없음). usage.jsonl 이 없으면 빈 출력.
usage_cost_report_line() { # [usage.jsonl] [already computed summary]
  local s
  if [ "$#" -ge 2 ]; then s="$2"; else s="$(usage_summary "${1:-$WORK_DIR/usage.jsonl}")" || return 1; fi
  [ "$s" != '{}' ] || return 0
  printf '%s' "$s" | jq -r "$USAGE_FEATURE_TOTAL_JQ"'
    def money: if . == null then "n/a" else ("$" + (. * 10000 | round / 10000 | tostring)) end;
    def observed($count; $amount): if ($count // 0)>0 then ($amount|money) else "미확인" end;
    (if .main_orchestrator.status == "unobserved" then "메인 오케스트레이터 미관측"
     else .main_orchestrator.attributed as $a
       | ($a.known_cost_requests // (($a.requests // 0) - ($a.cost_unknown_requests // 0)
           + ($a.auxiliary.iterations // 0) - ($a.auxiliary.cost_unknown_iterations // 0))) as $known
       | ($a.cost_unknown_requests_including_auxiliary // (($a.cost_unknown_requests // 0) + ($a.auxiliary.cost_unknown_iterations // 0))) as $unknown
       | "메인 오케스트레이터 귀속 추정 \(observed($known; $a.total_estimated_cost_usd // $a.estimated_cost_usd))" +
         "(요청 \($a.requests)건, \(.main_orchestrator.status)" +
         (if $known>0 and ($unknown>0 or .main_orchestrator.status=="partial") then " · 부분 집계" else "" end) +
         " — 자식 합계에 더하지 않음, 공유·미귀속 별도)" end) as $parent
    | "비용(usage_summary, 자식 호출 \(.invocations)건 — \($parent)): Claude 보고 비용 \(observed(.reported_observed_invocations; .reported_cost_usd)) (reported) / 추정 비용(codex·claude native) \(observed(.estimated_observed_invocations; .estimated_cost_usd)) (API 표준 요금 기준 환산, estimated) / 합계 추정 \(observed(.reported_observed_invocations + .estimated_observed_invocations; .combined_cost_usd_estimate)) (실제 청구액 아님) / 부분·미집계 \(.incomplete_invocations)건(일부 금액 확인 \(.partial_cost_invocations)건, 0 달러 아님)"
    + " — by_cli: " + ([ .by_cli | to_entries[] | "\(.key)=\(.value.invocations)건(reported \(.value.reported_cost_usd|money), estimated \(.value.estimated_cost_usd|money), unknown \(.value.cost_unknown_invocations))" ] | join(", "))
    + " — 중복 묶음 \(.duplicate_usage_rows)행 / 실패 \(.failed_invocations)건"
    + (feature_total_text | if . == null then "" else " / " + . end)'
}
