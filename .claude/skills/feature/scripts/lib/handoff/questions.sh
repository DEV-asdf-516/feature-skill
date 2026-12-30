#!/usr/bin/env bash
# Prepare the open questions and their editable input file for a single handoff.

# Keep the parent's edits across retries. A different set of open keys gets a different file.
runner_input_path() { # prefix, original template
  local digest path tmp
  digest="$(printf '%s' "$2" | sha256_stdin)" && [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  path="$(cd "$WORK_DIR" && pwd -P)/$1-$digest.json" || return 1
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    tmp="$(mktemp "$WORK_DIR/.input-XXXXXX")" || return 1
    printf '%s\n' "$2" > "$tmp" && ln "$tmp" "$path" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
  fi
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  printf '%s' "$path"
}

runner_decision_action() { # DOC_GAP|ESCALATION, target
  local kind="$1" target="$2" open template key line path msg code when questions event ck
  event="$(_decision_record_event "$kind" "$target")" &&
    jq -e '.step=="WAITING_USER" and (.items|length)>0' <<< "$event" >/dev/null || return 1
  open="$(_decision_record_open "$kind" "$target")" || return 1
  template="$(decision_record_template "$kind" "$target")" || return 1
  if [ "$kind" = DOC_GAP ]; then ck="$DOC_GAP_RESUME"; else ck="$(user_escalation_file "$target")"; fi
  if [ -n "$open" ]; then
    code=ANSWER_ONCE; when=after_user_answer
    msg="아직 묻지 않은 항목만 원문으로 전달한다. 입력 파일의 answer에 실제 답을 채운 뒤 한 번 실행한다. 새 요구·외부 동작 변경은 이 명령 대신 설계 변경으로 처리한다."
    if [ "$kind" = DOC_GAP ]; then
      questions="$(jq -c --argjson t "$template" '
        [.gaps[] | select(.key as $k | any($t.answers[]; .key==$k))
         | {key, kind:(.kind // (if .link_kind=="REVIEW_ISSUE" then "REVIEW_DOC_GAP" else .impact end)),
            question, options, location, paths, refs, impact}]' "$ck")" || return 1
      if [ "$(jq -r .unit_gap <<< "$event")" = true ]; then
        msg="$msg 범위 확장은 승인받은 정확한 목록만 해당 답에 한 번 적는다 — \"scope_extension\":[{\"unit\":\"$(doc_gap_field .unit_id)\",\"paths\":[\"<경로>\"]}].$(doc_gap_blocked_paths)"
      fi
    else
      questions="$(jq -c --argjson t "$template" '
        [.issues[] | select(.id as $k | any($t.answers[]; .key==$k))
         | {key:.id, kind:.action, question, options, basis_refs, conflict_refs, code_refs, impact}]' "$ck")" || return 1
    fi
  else
    code=APPLY_RECORDED; when=after_checking_record
    msg="재질문하지 않는다. 기록된 답과 전제가 같고 단일 레코드에 반영할 수 있으면 한 번 실행한다."
    questions='[]'
    while IFS= read -r key; do
      line="$(_decision_record_current "$kind" "$target" "$key")" && [ -n "$line" ] || return 1
      template="$(jq -c --argjson a "$line" '(.answers[] | select(.key==$a.link.key)) |=
         ({key,answer:$a.answer,source_kind:$a.source.kind} + ($a | if has("scope_extension") then {scope_extension} else {} end))' <<< "$template")" || return 1
    done < <(jq -r '.items[].key' <<< "$event")
  fi
  msg="$msg 정본·원장과 이번 답 전체가 양립할 때만 자동 반영한다. 충돌이나 불확실성이 있으면 DECISION_CONTRACT_CONFLICT 절을 따른다."
  path="$(runner_input_path decision-input "$template")" || return 1
  jq -c --argjson event "$event" --argjson questions "$questions" --arg path "$path" --arg code "$code" --arg when "$when" \
    --arg text "$msg" --arg cmd "$(runner_command --apply-decision "$path")" \
    '{code:$code,when:$when,text:$text,command:$cmd,input:$path,event_id,event_fingerprint:$event.fingerprint,questions:$questions,
      approved_notes:[.gaps[]? | select(.resolution.source=="APPROVED_CONTRACT") | {key,ref:.resolution.ref}]}' "$ck"
}

runner_review_action() {
  local data path
  if [ "${REVIEW_RESOLUTION_OUTCOME:-}" = STOP ]; then
    jq -ce '{code:"USER_PAUSED",when:"stop",command:null,event_id:.escalation_id,
      text:"사용자가 리뷰를 보류했다. 새 결정 전까지 질문·재실행을 중단한다."}' "$REVIEW_ESCALATION"
    return
  elif [ "$(review_escalation_step)" = WAITING_USER ] && data="$(review_resolution_template)" &&
       path="$(runner_input_path review-resolution-input "$data")"; then
    jq -ce --arg cmd "$(runner_command --review-resolution "$path")" --arg path "$path" '
      {code:"REVIEW_DECISION",when:"after_user_answer",command:$cmd,input:$path,event_id:.escalation_id,
       text:"이슈별 위험과 선택지를 전달한다. 입력 사본에 실제 결정만 적는다. DISPUTE는 근거가 필요하며 미승인 수용은 모든 이슈를 명시적으로 수용할 때만 가능하다.",
       questions:[.issues[] | {key:.id,kind:"REVIEW_ISSUE",question:.required_outcome,options:.allowed_actions,category,code_refs,basis_refs,why_blocks_now}]}' "$REVIEW_ESCALATION"
    return
  fi
  return 1
}
