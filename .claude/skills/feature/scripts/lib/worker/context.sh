#!/usr/bin/env bash
# 현재 세션에 전달할 구현 문맥의 형식을 정한다.

worker_prepare_context() {
  # ---------- 문맥 전달 모드(unit 호출): full = 파일 전문의 compact JSON(설계 4.12) / same = 수용 호출에 전달한 문맥과 같음(식별·경로만) / delta = 다른 unit 에서 받은 문맥 대비 변화분 ----------
  # 근거는 delivery_record_plan 이 돌려준 extras 뿐이다(재사용 조건이 맞을 때만 값이 있다 — 기록 파일은 모듈만 읽는다). 사본이 없거나 지문이 다르면 same·delta 보다 먼저 full.
  local context_compact="" context_delta=""
  local prev_extras prev_copy="" prev_sha="" prev_text=""
  prev_extras="$(jq -c '.extras // null' <<< "$delivery_plan" 2>/dev/null)" || prev_extras="null"
  [ -n "$prev_extras" ] || prev_extras="null"
  if [ -n "$unit_dir" ]; then
    context_text="$(cat "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 읽기 실패"
    context_compact="$(impl_context_compact "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 을 compact JSON 으로 보낼 수 없다(단일 객체·중복 key 없음·정수 절댓값 < 2^53 검증 실패, $IMPL_CONTEXT_FILE) — 워커를 부르지 않았다"
    context_sha="$(printf '%s' "$context_text" | sha256_stdin)"
    context_mode=full
    prev_copy="$(jq -r '.context_copy // ""' <<< "$prev_extras" 2>/dev/null)" || prev_copy=""
    prev_sha="$(jq -r '.context_sha // ""' <<< "$prev_extras" 2>/dev/null)" || prev_sha=""
    if [ "$resumed_turn" -eq 0 ]; then context_reason="fresh 세션 최초 턴"
    elif [ "$prev_extras" = null ]; then context_reason="재사용할 수용 전달 기록 없음"
    elif [ -z "$prev_copy" ] || [ ! -f "$prev_copy" ] || ! prev_text="$(cat "$prev_copy")" || [ "$(printf '%s' "$prev_text" | sha256_stdin)" != "$prev_sha" ]; then
      context_reason="수용 호출의 문맥 사본이 없거나 지문이 다름"
    elif [ "$prev_sha" = "$context_sha" ]; then
      context_mode=same; context_reason="수용 호출에 전달한 문맥과 같음"
    elif [ "$(jq -r '.unit_id // ""' <<< "$prev_extras")" != "$unit_id" ]; then
      if context_delta="$(impl_context_delta "$prev_text" 2>&1)"; then
        context_mode="delta"; context_reason="새 작업 단위 — 수용 호출의 문맥 사본 대비 변화분"
        context_base_sha="$(printf '%s' "$context_delta" | jq -r '.base_sha')"
      else
        context_reason="delta 검증 실패: $(printf '%s' "$context_delta" | tail -1)"
      fi
    else
      context_reason="같은 작업 단위 안에서 문맥 파일이 바뀜"
    fi
    case "$context_mode" in
      full) impl_context="$context_compact";;
      same) impl_context="[CONTEXT OMITTED — same as previous turn] snapshot ${context_sha:0:12}
The implementation context is identical to what the previous accepted worker turn of this session received, so it is not resent. Source: $IMPL_CONTEXT_FILE. If you do not remember the content or are unsure, reread this file.";;
      delta) impl_context="$(printf '%s' "$context_delta" | jq -r --arg f "$IMPL_CONTEXT_FILE" '
"[CONTEXT DELTA] base \(.base_sha[0:12]) (context already delivered in this session) → target \(.target_sha[0:12]), newly completed units: \(.added_units | join(", "))
Applying the updates below to base in unit order (within each update remove → upsert; the same kind·subject is replaced in place) yields the source \($f). If you do not remember base or are unsure, reread the source.
\(.updates | tojson)"')" || env_error "문맥 변화분 블록 구성 실패";;
    esac
    if [ "$context_mode" = same ] || [ "$context_mode" = delta ]; then
      local candidate_bytes full_bytes
      candidate_bytes="$(printf '%s' "$impl_context" | LC_ALL=C wc -c | tr -d ' ')"
      full_bytes="$(printf '%s' "$context_compact" | LC_ALL=C wc -c | tr -d ' ')"
      if [ "$candidate_bytes" -ge "$full_bytes" ]; then
        context_reason="$context_reason — 후보($context_mode $candidate_bytes bytes)가 전문($full_bytes bytes)보다 작지 않아 전문"
        context_mode=full; impl_context="$context_compact"; context_base_sha=""
      fi
    fi
    log "워커 문맥 전달 (unit $unit_id) [$tag]: $context_mode — $context_reason, $(printf '%s' "$impl_context" | wc -c | tr -d ' ') bytes"
  elif [ "$resumed_turn" -eq 0 ]; then
    # unit 밖 후속 호출(worker-fix·worker-check-fix·worker-review-gap)이 fresh 세션이면(후속 경계 교체 뒤 등) 문맥 블록 전문을 싣는다. 세션을 잇는 호출은 빈 문자열이다
    context_text="$(cat "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 읽기 실패"
    context_compact="$(impl_context_compact "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 을 compact JSON 으로 보낼 수 없다(단일 객체·중복 key 없음·정수 절댓값 < 2^53 검증 실패, $IMPL_CONTEXT_FILE) — 워커를 부르지 않았다"
    context_mode=full; context_reason="fresh 세션 최초 턴(후속 단계)"
    impl_context="[IMPLEMENTATION CONTEXT]
$context_compact
[/IMPLEMENTATION CONTEXT]
The block above (same as $IMPL_CONTEXT_FILE) is a compressed index of the implementation context the implementation units fixed in actual code — it is NOT a source of truth. The judgment priority is the contract (design · implementation · approach sections) > current code > this block, and you MUST still check the actual code even when the block exists."
    log "워커 문맥 전달 [$tag]: $context_mode — $context_reason, $(printf '%s' "$impl_context" | wc -c | tr -d ' ') bytes"
  fi
}
