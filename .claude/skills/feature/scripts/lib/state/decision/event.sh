#!/usr/bin/env bash
# Project the current question checkpoint into a stable decision event and answer template.

# event.fingerprint 는 계약 입력 지문이 아니라 이 대기 하나의 식별자다 — 같은 계약으로 --new 를 시작하면 입력 지문이 같아서, 그것만으로는 이전 실행에서 받은 답이 새 질문에 붙는다.
# 유일성은 체크포인트를 만들 때 발급한 event_id 가 보장한다(기록 시각은 초 단위라 겹칠 수 있다). event_id 가 없는 옛 체크포인트는 null 로 들어가 나머지 재료로 구분한다.
# 재료는 기록 뒤 바뀌지 않는 값뿐이다(event_id, 피처 worktree 생성 시각, 대기 기록 시각, 발생 위치, 입력 지문, 원장 prefix, 질문·선택지). 같은 대기에서 다시 출력한 입력은 같은 값이다.
_decision_record_event() { # DOC_GAP|ESCALATION [design|impl] → {step, fingerprint, input_fingerprint, scope, unit_gap, items:[{key, question, options, link_kind}]} (체크포인트가 없거나 포맷이 다르면 빈 출력)
  local raw created id
  raw="$(_decision_record_checkpoint "$@")" || return 1
  [ -n "$raw" ] || return 0
  created=""; [ ! -f "$WORK_DIR/feature.json" ] || created="$(jq -r '.created_at // ""' "$WORK_DIR/feature.json")" || return 1
  id="$(jq -cS --arg kind "$1" --arg created "$created" '{kind:$kind, created:$created, scope, origin, input_fingerprint, items}' <<< "$raw" | sha256_stdin)" && [ -n "$id" ] || return 1
  jq -c --arg id "$id" 'del(.origin) | .fingerprint = $id' <<< "$raw"
}
_decision_record_checkpoint() { # _decision_record_event 의 인자 → 식별자를 뺀 이벤트 + origin(대기마다 고정된 값)
  case "$1" in
    DOC_GAP)
      [ -n "$(doc_gap_next_step)" ] || return 0
      jq -c '{step:.next_step, input_fingerprint:.gap_impl_fingerprint,
        origin:({event_id, recorded_at, origin, unit_id, review, review_sha256, attempt, round, source_tree, journal_lines, journal_prefix_sha256}
          + (if any(.gaps[]; has("kind")) then {contract_base_sha, gaps} else {} end)),
        scope:"impl", unit_gap:(.origin == "worker" and (.unit_id // "") != ""),
        items:[.gaps[] | select(.resolution == null) | {key, question, options:(.options // []), link_kind:(.link_kind // "WORKER_GAP")}]}' "$DOC_GAP_RESUME";;
    ESCALATION)
      [ -n "$(user_escalation_step "$2")" ] || return 0
      jq -c '{step:.next_step, input_fingerprint:.escalated.input_fingerprint, origin:{event_id, recorded_at, reason, review, review_sha256, round, journal_lines, journal_prefix_sha256}, scope:.target, unit_gap:false,
        items:[.issues[] | {key:.id, question, options:(.options // []), link_kind:"ESCALATION"}]}' "$(user_escalation_file "$2")";;
  esac
}
_decision_record_current() { # kind target key → 지금 그 key 의 답 레코드(canonical JSON, 없으면 빈 출력)
  if [ "$1" = DOC_GAP ]; then doc_gap_answer_line "$3"; else user_escalation_answer_line "$2" "$3"; fi
}
_decision_record_open() { # kind target → 답 없는 key, 한 줄 하나
  if [ "$1" = DOC_GAP ]; then doc_gap_unanswered; else user_escalation_unanswered "$2"; fi
}

# 열린 key 를 채운 입력 JSON 한 줄. 답이 모두 있으면(범위 확장 답을 다시 기록하는 경우) 모든 key 에 replaces 를 채운다.
decision_record_template() { # DOC_GAP|ESCALATION [design|impl]
  local event keys key id answers='[]' redo=0
  event="$(_decision_record_event "$1" "${2:-}")" && [ -n "$event" ] || return 1
  keys="$(_decision_record_open "$1" "${2:-}")"
  if [ -z "$keys" ]; then redo=1; keys="$(jq -r '.items[].key' <<< "$event")"; fi
  while IFS= read -r key; do
    id=""; [ "$redo" = 0 ] || id="$(_decision_record_current "$1" "${2:-}" "$key" | jq -r '.id')"
    answers="$(jq -c --arg k "$key" --arg id "$id" '. + [{key:$k, answer:"<답>"} + (if $id == "" then {} else {replaces:$id} end)]' <<< "$answers")" || return 1
  done <<< "$keys"
  jq -nc --arg kind "$1" --arg target "${2:-}" --arg fid "$(jq -r '.feature_id' "$CONTRACT_FILE")" --argjson e "$event" --argjson answers "$answers" \
    '{version:1, feature_id:$fid, event:({kind:$kind} + (if $target == "" then {} else {target:$target} end) + {fingerprint:$e.fingerprint}), answers:$answers}'
}
decision_record_guide() { # decision_record_template 의 인자 → 명령과 채울 입력을 담은 안내 한 줄(중단 사유·보고문의 끝)
  local fid open
  fid="$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)"
  open="$(_decision_record_open "$1" "${2:-}")" || return 1
  if [ -z "$open" ]; then
    printf '%s' '이 대기 이벤트의 답은 이미 기록되어 있습니다. 기존 결정을 현재 계약에 반영하고 재개하세요. 같은 질문을 다시 전달하지 마세요. 새 답이나 범위가 실제로 필요한 예외만 아래 정식 답 교체 경로를 쓰세요. '
  else
    printf '%s' '입력의 아직 답 없는 key만 현재 질문입니다. 같은 이벤트 fingerprint를 이미 전달했다면 기존 질문에 연결하고 중복 전달하지 마세요. '
  fi
  printf '승인된 답은 결과 블록의 입력으로 적용한다. 일부 기록·수동 편집용 호환 명령: bash %s%s --record-decision <입력 파일> (decisions.jsonl 기록만). 입력: %s' \
    "$(feature_shell_word "$FEATURE_SKILL_DIR/scripts/feature-run.sh")" "${fid:+ --feature $fid}" "$(decision_record_template "$@")"
}
