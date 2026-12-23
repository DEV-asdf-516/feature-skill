#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/decision-record.sh
# 대기 이벤트(DOC_GAP·합의 ESCALATION)에 대한 사용자 답을 체크포인트의 질문으로 원장에 기록한다(feature-run.sh --record-decision).
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# 답 매칭·원장 유효성·범위 확장 결속 판정은 기존 함수(doc-gap.sh·escalation.sh·feature-contract.sh)가 한다. 체크포인트·정본은 읽기만 한다.
#   입력: {"version":1, "feature_id":"…", "event":{"kind":"DOC_GAP"|"ESCALATION", "target":"design"|"impl"(ESCALATION 만), "fingerprint":"…"},
#          "answers":[{"key":"…", "answer":"…", "source_kind"?, "scope_extension"?:[{"unit","paths"}], "replaces"?:"UD-…"}]}
# =============================================================
DECISION_RECORD_STATUS=""   # DECISION_RECORDED | DECISION_UNCHANGED
DECISION_RECORD_DETAIL=""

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
      jq -c '{step:.next_step, input_fingerprint:.gap_impl_fingerprint, origin:{event_id, recorded_at, origin, unit_id, review, review_sha256, attempt, round, source_tree, journal_lines, journal_prefix_sha256}, scope:"impl", unit_gap:(.origin == "worker" and (.unit_id // "") != ""),
        items:[.gaps[] | {key, question, options:(.options // []), link_kind:(.link_kind // "WORKER_GAP")}]}' "$DOC_GAP_RESUME";;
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
  printf '답 기록: 아래 JSON 의 <답> 을 사용자가 실제로 정한 답으로 바꿔 %s/ 아래 파일로 저장하고 bash %s/scripts/feature-run.sh%s --record-decision <입력 파일> 을 실행한다(질문·선택지·scope·link·id·시각은 러너가 체크포인트에서 채운다 — 원장 줄을 손으로 만들지 않는다). 입력: %s' \
    "$WORK_DIR" "$FEATURE_SKILL_DIR" "${fid:+ --feature $fid}" "$(decision_record_template "$@")"
}

# 입력의 형식 검사 → {bad:[사유…], usable:[형식이 맞는 answers 항목…]}. 이벤트·원장과의 대조는 호출자가 한다.
_decision_record_shape() { # canonical-input feature-id request-unit_files(표시용)
  jq -c --arg fid "$2" --arg req "$3" "$JQ_PATH_DEFS"'
    def extra($ok; $at): (keys - $ok) | select(length > 0) | "\($at)알 수 없는 필드(\(join(", ")))";
    def ext_bad:
      if type != "array" or length == 0 or any(.[]; (type == "object" and keys == ["paths","unit"] and (.unit | type) == "string" and (.paths | type) == "array" and (.paths | length) > 0) | not)
      then "scope_extension 은 비어 있지 않은 [{\"unit\":\"<unit id>\",\"paths\":[\"<경로>\",…]}] 이어야 한다"
      else . as $ext
        | (group_by(.unit)[] | select(length > 1) | "scope_extension 에 같은 unit(\(.[0].unit))이 둘 이상 — 승인 \($ext | tojson) / 요청 \($req)"),
          ([.[].paths[] | select(plain_file_path | not) | tojson] | select(length > 0) | "scope_extension 에 저장소 상대 파일 경로가 아닌 값(\(join(", "))) — 승인 \($ext | tojson) / 요청 \($req)")
      end;
    def answer_bad:
      if type != "object" then "객체가 아니다"
      else extra(["key","answer","source_kind","scope_extension","replaces"]; ""),
        (if (.key | type) != "string" then "key 가 문자열이 아니다" else empty end),
        (if (.answer | type) != "string" or (.answer | test("\\S") | not) then "answer 가 비었다"
         elif .answer | gsub("^\\s+|\\s+$"; "") | test("^<[^<>]*>$") then "answer 가 플레이스홀더(\(.answer))다 — 사용자의 실제 답이 아니다"
         else empty end),
        (if has("source_kind") and (.source_kind | IN("ASK_USER_QUESTION", "USER_MESSAGE") | not) then "source_kind 는 ASK_USER_QUESTION 또는 USER_MESSAGE 다" else empty end),
        (if has("replaces") and (.replaces | type) != "string" then "replaces 가 문자열이 아니다" else empty end),
        (if has("scope_extension") then .scope_extension | ext_bad else empty end)
      end;
    if type != "object" then {bad:["입력이 JSON 객체가 아니다"], usable:[]}
    else {
      bad: [
        extra(["version","feature_id","event","answers"]; ""),
        (if .version != 1 then "version 은 1 이어야 한다" else empty end),
        (if .feature_id != $fid then "feature_id(\(.feature_id | tojson))가 이 피처(\($fid))가 아니다" else empty end),
        (.event | if type != "object" then "event 는 {kind, target?, fingerprint} 객체여야 한다"
          else extra(["kind","target","fingerprint"]; "event 에 "),
            (if .kind == "ESCALATION" then (if .target | IN("design", "impl") then empty else "ESCALATION 의 event.target 은 design 또는 impl 이다" end)
             elif .kind == "DOC_GAP" then (if has("target") then "event.target 은 ESCALATION 에만 쓴다" else empty end)
             else "event.kind(\(.kind | tojson))는 DOC_GAP 또는 ESCALATION 이다 — 구현 리뷰 교착(REVIEW_ESCALATION)의 결정은 --review-resolution <결정 JSON> 으로 내고, 체크포인트에 질문이 없는 새 사용자 결정은 그 질문과 함께 원장(decisions.jsonl)에 USER_DECISION 으로 직접 append 한다" end)
          end),
        (.answers | if type != "array" or length == 0 then "answers 는 비어 있지 않은 배열이어야 한다"
          else (map(objects | .key | strings) | group_by(.)[] | select(length > 1) | "key \(.[0]) 가 둘 이상이다"),
            (to_entries[] | .key as $i | .value | (if type == "object" and (.key | type) == "string" then "answers[\($i)](\(.key))" else "answers[\($i)]" end) as $at | answer_bad | "\($at): \(.)")
          end)],
      usable: (reduce (.answers | arrays | .[]) as $a ([]; if [$a | answer_bad] == [] and (any(.[]; .key == $a.key) | not) then . + [$a] else . end))
    } end' <<< "$1"
}

# 입력 전체를 검사하고, 모두 맞을 때만 새 줄을 한 번의 rename 으로 원장에 넣는다.
# 반환: 0 기록됨·이미 기록됨(DECISION_RECORD_STATUS) / 2 입력 거부(원장 불변) / 1 환경 오류. 사유·요약은 DECISION_RECORD_DETAIL.
decision_record_run() { # input-file
  local journal="$DECISIONS_JOURNAL" DECISIONS_JOURNAL="$DECISIONS_JOURNAL" cand="$DECISIONS_JOURNAL.record.tmp"
  local input shape kind target="" event="" step why bad="" rc=0 old_sha old_lines num now req="없음" req_tag="" ans item key cur cur_id line written="" kept="" check_ext=0 out open
  DECISION_RECORD_STATUS=""; DECISION_RECORD_DETAIL=""
  input="$(feature_contract canon "$1")" || rc=$?
  case "$rc" in
    0) ;;
    2) DECISION_RECORD_DETAIL="입력이 올바른 JSON 이 아니다: $(paste -sd' ' - <<< "$input")"; return 2;;
    *) DECISION_RECORD_DETAIL="입력($1)을 읽지 못함"; return 1;;
  esac
  if [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then req="$(jq -c '.unit_files' "$DOC_GAP_SCOPE_EXT_FILE" 2>/dev/null)" || req="읽을 수 없음"; fi
  shape="$(_decision_record_shape "$input" "$(jq -r '.feature_id' "$CONTRACT_FILE" 2>/dev/null)" "$req")" || { DECISION_RECORD_DETAIL="입력 형식 검사 실행 실패"; return 1; }
  bad="$(jq -r '.bad[] | " ; " + .' <<< "$shape" | tr -d '\n')"

  kind="$(jq -r '.event | objects | .kind | strings | select(IN("DOC_GAP", "ESCALATION"))' <<< "$input" 2>/dev/null || true)"
  if [ "$kind" = ESCALATION ]; then
    target="$(jq -r '.event.target | strings | select(IN("design", "impl"))' <<< "$input")"; [ -n "$target" ] || kind=""
  fi
  if [ -n "$kind" ]; then
    event="$(_decision_record_event "$kind" "$target")" || { DECISION_RECORD_DETAIL="대기 체크포인트를 읽지 못함"; return 1; }
    step="$(jq -r '.step' <<< "$event")"
    if [ "$step" != WAITING_USER ]; then
      bad="$bad ; 답을 기다리는 $kind${target:+($target)} 이벤트가 없다($([ -n "$step" ] && echo "단계 $step — 이미 처리됐거나 대체됐다" || echo "체크포인트 없음"))"
      event=""
    else
      [ "$(jq -c '.event.fingerprint' <<< "$input")" = "$(jq -c '.fingerprint' <<< "$event")" ] \
        || bad="$bad ; event.fingerprint 가 이 대기의 것이 아니다 — 다른(이전) 질문을 보고 쓴 입력이다. 지문만 바꿔 다시 내지 말고, 옵션 없이 러너를 실행해 이 대기의 질문과 입력을 새로 받아 사용자에게 확인한다"
      if [ "$kind" = ESCALATION ]; then why="$(user_escalation_premise_violation "$target")"
      else
        why=""
        doc_gap_base_consensus_valid || why="체크포인트의 밑바탕(impl consensus PASS 또는 impl 사용자 수리)이 유효하지 않다"
        _doc_gap_journal_prefix_ok || why="${why:+$why, }원장의 gap 기록 시점까지의 줄이 바뀌었다"
        doc_gap_source_unchanged || why="${why:+$why, }source worktree 가 gap 발생 시점 tree($(doc_gap_field '.source_tree'))와 다르다(입력 파일을 작업 트리에 저장했으면 $WORK_DIR/ 아래로 옮긴다. 그 밖의 변경은 DOC_GAP_SOURCE_CHANGED 절을 따른다 — 자동 원복 없음)"
      fi
      [ -z "$why" ] || bad="$bad ; 대기 이벤트의 전제가 깨졌다: $why"
    fi
  fi

  if [ -n "$event" ]; then
    # 이 뒤의 조회·검사는 읽은 시점의 사본(+ 새 줄)만 본다
    if [ -f "$journal" ]; then cp "$journal" "$cand" && old_sha="$(contract_file_sha "$cand")"; else : > "$cand" && old_sha=""; fi \
      || { DECISION_RECORD_DETAIL="원장 사본($cand)을 만들지 못함"; return 1; }
    DECISIONS_JOURNAL="$cand"
    old_lines="$(contract_journal_lines)"
    num="$(jq -rs '[.[] | select(.type == "USER_DECISION") | .id | ltrimstr("UD-") | tonumber] | max // 0' "$cand")" || { DECISION_RECORD_DETAIL="원장의 id 를 읽지 못함"; return 1; }
    now="$(date '+%FT%T%z')"
    if [ "$kind" = DOC_GAP ] && [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then
      req_tag="$(jq -r --argjson e "$event" 'select(type == "object" and (.unit_files | type) == "object" and all(.unit_files[]; type == "array") and .gap_impl_fingerprint == $e.input_fingerprint)
        | .gap_tag as $t | select(any($e.items[]; .key == $t)) | $t' "$DOC_GAP_SCOPE_EXT_FILE" 2>/dev/null)" || req_tag=""
      [ -n "$req_tag" ] || bad="$bad ; 범위 확장 요청($DOC_GAP_SCOPE_EXT_FILE, 목록 $req)의 형식·gap_tag·gap_impl_fingerprint 가 이 대기의 것이 아니다"
    fi
    while IFS= read -r ans; do
      item="$(jq -c --argjson a "$ans" '[.items[] | select(.key == $a.key)][0] // empty' <<< "$event")"
      if [ -z "$item" ]; then bad="$bad ; key $(jq -c '.key' <<< "$ans") 는 이 대기의 질문이 아니다(이 이벤트의 key: $(jq -r '[.items[].key] | join(", ")' <<< "$event"))"; continue; fi
      key="$(jq -r '.key' <<< "$item")"
      if jq -e 'has("scope_extension")' <<< "$ans" >/dev/null; then
        if [ "$(jq -r '.unit_gap' <<< "$event")" != true ]; then bad="$bad ; $key: scope_extension 은 unit 워커 gap 의 답에만 쓴다"
        elif [ "$req_tag" != "$key" ]; then bad="$bad ; $key: 승인 목록에 맞는 범위 확장 요청($DOC_GAP_SCOPE_EXT_FILE)이 없다 — 승인 $(jq -c '.scope_extension' <<< "$ans") / 요청 $req"; fi
      fi
      [ "$req_tag" != "$key" ] || check_ext=1
      cur="$(_decision_record_current "$kind" "$target" "$key")" || { DECISION_RECORD_DETAIL="$key 의 현재 답을 읽지 못함"; return 1; }
      cur_id=""
      if [ -n "$cur" ]; then
        cur_id="$(jq -r '.id' <<< "$cur")"
        # 범위 확장의 답은 질문 문구까지 맞아야 결속된다 — 질문이 다른 기존 줄은 글·목록이 같아도 이 승인의 기록이 아니다
        if jq -ne --argjson a "$ans" --argjson c "$cur" 'def norm: if . == null then null else map({unit, paths:(.paths | unique)}) | sort end;
             $a.answer == $c.answer and ($a.scope_extension | norm) == ($c.scope_extension | norm)' >/dev/null \
           && { jq -e 'has("scope_extension") | not' <<< "$ans" >/dev/null || _doc_gap_question_bound "$key" "$cur"; }; then
          kept="$kept, $key → $cur_id"; continue
        fi
      fi
      if [ -z "$cur_id" ]; then
        jq -e 'has("replaces") | not' <<< "$ans" >/dev/null || bad="$bad ; $key: replaces 를 썼지만 이 key 의 현재 답이 없다"
      elif [ "$(jq -r '.replaces // ""' <<< "$ans")" != "$cur_id" ]; then
        bad="$bad ; $key: 이미 답 $cur_id($(jq -c '.answer' <<< "$cur"))가 있고 이 입력과 다르다 — 사용자가 그 답을 바꾼 것이 맞으면 \"replaces\":\"$cur_id\" 를 넣는다"
      fi
      num=$((num + 1))
      line="$(jq -nc --argjson i "$item" --argjson a "$ans" --arg scope "$(jq -r '.scope' <<< "$event")" --arg id "$(printf 'UD-%03d' "$num")" --arg now "$now" '
        {type:"USER_DECISION", id:$id, scope:$scope, question:$i.question, answer:$a.answer}
        + (if ($i.options | length) > 0 then {options:$i.options} else {} end) + {link:{kind:$i.link_kind, key:$i.key}}
        + (if $a | has("scope_extension") then {scope_extension:$a.scope_extension} else {} end)
        + {source:{kind:($a.source_kind // "ASK_USER_QUESTION")}, recorded_at:$now}')" \
        && printf '%s\n' "$line" >> "$cand" || { DECISION_RECORD_DETAIL="원장 줄을 만들지 못함($key)"; return 1; }
      written="$written, $key → $(printf 'UD-%03d' "$num")"
    done < <(jq -c '.usable[]' <<< "$shape")

    if [ -n "$written" ]; then
      rc=0; out="$(feature_contract journal --view all --ledger-lines "$(contract_state_get '.journal.lines')" --ledger-sha "$(contract_state_get '.journal.prefix_sha256')" "$cand")" || rc=$?
      case "$rc" in
        0) while IFS= read -r line; do
             key="$(jq -r '.link.key' <<< "$line")"
             [ "$(_decision_record_current "$kind" "$target" "$key")" = "$(feature_contract canon /dev/stdin <<< "$line")" ] || bad="$bad ; $key: 새 줄이 기존 답 매칭 규칙으로 이 질문의 답이 되지 않는다"
           done < <(tail -n +"$((old_lines + 1))" "$cand");;
        2) bad="$bad ; 새 줄이 원장 검사를 통과하지 못한다: $(printf '%s\n' "$out" | awk 'NR <= 20' | paste -sd' ' -)";;
        *) DECISION_RECORD_DETAIL="원장 검사 실행 실패"; return 1;;
      esac
    fi
    if [ "$check_ext" = 1 ]; then
      why="$(_doc_gap_ext_decision_violation "$DOC_GAP_SCOPE_EXT_FILE")" || { DECISION_RECORD_DETAIL="범위 확장 승인 대조 실행 실패"; return 1; }
      [ -z "$why" ] || bad="$bad ; $why"
    fi
  fi

  if [ -n "$bad" ]; then rm -f "$cand"; DECISION_RECORD_DETAIL="${bad# ; }"; return 2; fi
  DECISIONS_JOURNAL="$journal"
  if [ -n "$written" ]; then
    [ "$(contract_file_sha "$journal")" = "$old_sha" ] || { rm -f "$cand"; DECISION_RECORD_DETAIL="기록하는 동안 원장($journal)이 바뀌었다 — 아무것도 기록하지 않았다. 같은 명령을 다시 실행한다"; return 1; }
    mv "$cand" "$journal" || { DECISION_RECORD_DETAIL="원장 교체 실패"; return 1; }
    contract_journal_sync || { DECISION_RECORD_DETAIL="답은 원장에 기록됐지만(${written#, }) 원장 기준 sha 갱신에 실패했다 — 다음 실행이 새 줄을 검증해 이어 간다"; return 1; }
    DECISION_RECORD_STATUS=DECISION_RECORDED
  else
    rm -f "$cand"; DECISION_RECORD_STATUS=DECISION_UNCHANGED
  fi
  open="$(_decision_record_open "$kind" "$target" | paste -sd, -)"
  if [ -n "$open" ]; then why="남은 key 의 답도 같은 명령으로 기록한다"
  elif [ "$kind" = DOC_GAP ]; then why="그 결정을 담은 approach DEC 를 resolved_gap_refs 에 gap key 를 넣어 초안(--contract-draft)으로 반영한 뒤 일반 실행"
  else
    why="결정을 $target 단계 절에 초안(--contract-draft)으로 반영한 뒤 일반 실행(DEADLOCK·MAX_ROUNDS 에서 검증자 요구를 기각했으면 반영 없이 일반 실행)"
    # 어느 레코드도 가리키지 않는 결정은 모든 unit 의 전역 입력이다 — 끝난 unit 이 있으면 다음 실행이 전부에 대해 영향 확정을 요구한다
    if ls "$WORK_DIR"/units/*/done.json > /dev/null 2>&1; then
      why="$why. 완료된 unit 이 있으니 기각한 결정도 그대로 두지 않는다: 이 결정이 정한 레코드(남은 unit 의 DEC·IMP)의 user_decision_refs 에 새 UD id 를 넣은 초안을 먼저 수용시킨다. 묶지 않으면 완료 unit 전부가 UNIT_CONTRACT_IMPACT_REQUIRED 로 멈춘다"
    fi
  fi
  DECISION_RECORD_DETAIL="${written:+기록: ${written#, }. }${kept:+이미 기록됨(추가 없음): ${kept#, }. }답 없는 key: ${open:-없음}. 다음: $why. 합의·gap 해결·범위 확장은 일반 실행이 판정한다"
}
