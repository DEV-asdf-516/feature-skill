# native Agent 전사에서 한 인계(handoff)의 레코드 범위와 사용량 — SubagentStop 훅의 캡처와 재관측(usage-collect.sh)이 같은 정의를 쓴다.
# 입력은 전사 레코드 배열이다. 요청 식별자 외의 본문은 내보내지 않는다(prompt 는 호출자가 쓰는 원 레코드다).

# 인계 프롬프트 = 문자열 content 의 user 레코드 중 FEATURE-NATIVE-REQUEST <경로> 줄을 가진 것. $request_path 가 null 이면 마지막 것, 아니면 첫 그 줄이 그 경로인 마지막 것.
# bound = 그 뒤부터 다음 인계 프롬프트 앞까지에서 다른 세션/Agent 행을 뺀 레코드(ID 없는 레거시 행은 인계 경계를 따른다). closed = 다음 인계 프롬프트가 있다.
def native_handoff($sid; $aid; $request_path):
  . as $all
  | [to_entries[] | select(.value.type=="user" and (.value.message.content|type)=="string" and (.value.message.content|test("(^|\n)FEATURE-NATIVE-REQUEST /")))
     | {at:.key, path:(.value.message.content | split("\n") | map(select(startswith("FEATURE-NATIVE-REQUEST /"))) | first | ltrimstr("FEATURE-NATIVE-REQUEST "))}] as $prompts
  | ($prompts | map(select($request_path == null or .path == $request_path)) | last) as $p
  | if $p == null then {prompt:null, prompt_index:null, bound:[], closed:false}
    else ($prompts | map(select(.at > $p.at)) | first | .at) as $next
      | {prompt:$all[$p.at], prompt_index:$p.at, closed:($next != null),
         bound:[$all[$p.at+1:($next // ($all|length))][] | select((.sessionId==null or .sessionId==$sid) and (.agentId==null or .agentId==$aid))]}
    end;

# assistant 레코드 배열 → 사용량 객체(관측한 usage 가 없으면 null).
# API 요청(message id)별 마지막 usage 를 합산한다. 누락을 0 으로 숨기지 않는다 —
#   usage 가 없는 요청 수(usage_missing_requests)와 네 토큰 필드 중 하나라도 없거나 숫자가 아니거나 음수인 요청 수(usage_incomplete_requests)를 같이 남긴다.
#   usage.iterations 에 본 요청(type message)이 아닌 항목(advisor_message 등 보조 모델 호출)이 있는 요청 수(usage_side_iteration_requests)도 센다 —
#   그 항목의 토큰은 요청의 usage 합계에 들어 있지 않다(Claude Code 2.1.330 실제 전사에서 확인: 합계 = type message 항목의 합).
#   message.id 가 비어 있지 않은 문자열이 아닌 assistant 레코드 수(usage_unidentified_records)도 센다 — id 없이는 어느 레코드가 같은 요청인지 알 수 없어
#   요청 단위로 묶지 않는다(id 없는 레코드를 한 요청으로 묶으면 마지막 것만 남아 과소 집계된다). 합계에는 id 가 있는 요청만 들어간다.
#   숫자만 모은 요청 배열에서 러너가 검증 가능한 비용만 추정한다. 완료 판정·보고 수용과는 무관한 telemetry 다.
def native_usage_block:
  def usage_model: if type=="string" and test("^[a-zA-Z0-9_.-]{1,120}$") then . else null end;
  def usage_fields:
    if type != "object" then null else
      {input_tokens,output_tokens,cache_read_input_tokens,cache_creation_input_tokens,cache_creation,speed,inference_geo,service_tier}
      | with_entries(if .key=="cache_creation" and (.value|type)=="object" then
          .value |= ({ephemeral_5m_input_tokens,ephemeral_1h_input_tokens} | with_entries(.value |= if type=="number" or .==null then . else false end))
        elif .key=="speed" or .key=="inference_geo" or .key=="service_tier" then
          .value |= if .==null then null elif type=="string" and test("^[a-zA-Z0-9_.-]{1,64}$") then . else "invalid" end
        else .value |= if type=="number" or .==null then . else false end end)
    end;
  def usage_only:
    . as $u | usage_fields
    | if .==null or $u.iterations==null then .
      elif ($u.iterations|type)!="array" then .iterations=false
      else .iterations=[$u.iterations[] | if type=="object" then
            . as $i | usage_fields
            | with_entries(select(.key as $k | ($k!="speed" and $k!="inference_geo" and $k!="service_tier") or ($i|has($k))))
            | . + {model:($i.model | usage_model),
              type:($i.type | if .=="message" or .=="advisor_message" then . else "unknown" end)}
          else false end] end;
  def num0: if type=="number" then . else 0 end;
  def objf($k): if type=="object" then .[$k] else null end;
  . as $a
  | ([.[] | {id:.message.id, model:.message.model, u:.message.usage}] | map(select((.id|type)=="string" and (.id|length) > 0)) | group_by(.id) | map(last)) as $rows
  | ($rows | map(.u)) as $reqs
  | ([$a[] | select(((.message.id|type)=="string" and (.message.id|length) > 0) | not)]) as $unid
  | ($reqs | map(select(type=="object"))) as $obs
  | if ($obs|length)==0 and ([$unid[] | select((.message.usage|type)=="object")] | length)==0 then null else {requests:[$rows[] | {model:(.model | usage_model), usage:(.u | usage_only)}],
       api_requests:($reqs|length), usage_missing_requests:(($reqs|length) - ($obs|length)),
       usage_unidentified_records:($unid|length),
       usage_incomplete_requests:($obs | map(select([.input_tokens, .output_tokens, .cache_read_input_tokens, .cache_creation_input_tokens] | all(type=="number" and . >= 0) | not)) | length),
       usage_side_iteration_requests:($obs | map(select((.iterations|type)=="array" and any(.iterations[]; (type=="object" and .type=="message") | not))) | length),
       input_tokens:($obs|map(.input_tokens|num0)|add // 0), cache_read_input_tokens:($obs|map(.cache_read_input_tokens|num0)|add // 0),
       cache_creation_input_tokens:($obs|map(.cache_creation_input_tokens|num0)|add // 0), output_tokens:($obs|map(.output_tokens|num0)|add // 0),
       cache_write_5m_input_tokens:($obs|map(.cache_creation|objf("ephemeral_5m_input_tokens")|num0)|add),
       cache_write_1h_input_tokens:($obs|map(.cache_creation|objf("ephemeral_1h_input_tokens")|num0)|add),
       speeds:($obs|map(.speed // "unreported")|unique), inference_geos:($obs|map(.inference_geo // "unreported")|unique)} end;

# assistant 레코드 배열 → 정렬된 고유 message id
def native_message_ids: [.[] | .message.id | select(type=="string" and length > 0)] | unique;
