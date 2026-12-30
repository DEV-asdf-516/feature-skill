#!/usr/bin/env bash
# 세션에서 유효한 블록 전달 내역을 기준으로 이번 호출의 전달 기록을 만든다.

worker_delivery_record() {
  # 전달 기록(delivery): 이 호출의 식별·재호출 사유와 블록별 전달 모드·bytes(계약 TOON 블록은 contract — 블록이 없으면 생략) — usage 행에만 남고 프롬프트 원문은 복사하지 않는다(bytes 는 토큰이 아니다).
  # 참조 블록은 본문을 뺀 메타데이터만 인자로 넘긴다(인자 크기 한도).
  local ref_meta
  ref_meta="$(jq -c 'del(.blocks[].text)' <<< "$ref_blocks")" || env_error "참조 블록 메타데이터 계산 실패"
  delivery="$(jq -nc --arg stage "$tag" --arg site "$(if [ -n "$unit_dir" ]; then printf unit; else printf '%s' "${NATIVE_WORKER_SITE:-feature}"; fi)" \
    --arg unit "$unit_id" --arg gen "$journal_gen" --arg cr "${WORKER_CALL_REASON:-}" --arg tr "${TEST_RETRIES:-}" \
    --argjson rd "$rules_delivery" --argjson rb "$(printf '%s' "$worker_rules" | LC_ALL=C wc -c | tr -d ' ')" --argjson ab "$all_blocks_delivery" \
    --arg cm "$context_mode" --arg crs "$context_reason" --argjson cb "$(printf '%s' "$impl_context" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg cs "$context_sha" --arg cbs "$context_base_sha" \
    --argjson refb "$(printf '%s' "$reference_code" | LC_ALL=C wc -c | tr -d ' ')" --arg refj "$ref_meta" \
    --arg refr "$ref_reason" --argjson refo "$ref_omit" \
    --arg rlk "$prompt_file" --arg rlm "$role_mode" --argjson rlb "$(printf '%s' "$role_rules" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg cpm "$(if [ -n "$check_plan" ]; then printf '%s' "$check_plan_mode"; else printf none; fi)" --argjson cpb "$(printf '%s' "$check_plan" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg ctk "$(if [ -n "$unit_dir" ]; then printf unit; else printf feature; fi)" --argjson ctb "$(printf '%s' "$unit_contract$feature_contract" | LC_ALL=C wc -c | tr -d ' ')" \
    --argjson pb "$(printf '%s' "$prompt" | LC_ALL=C wc -c | tr -d ' ')" '
    def nn: if . == "" then null else . end;
    (($stage | capture("^(test-fix|check-fix)-(?<n>[0-9]+)$")) // null) as $m
    | (if $site == "unit" then (if $stage == "worker" then "unit_implement" elif ($stage | startswith("test-fix-")) then "unit_test_fix" else null end)
       elif ($stage | startswith("check-fix-")) then "check_fix"
       elif $stage == "review-gap" then "review_gap"
       elif $site == "verify-fix" then (if $cr == "verify_fix_test" or $cr == "verify_fix_risk" then $cr else null end)
       else null end) as $reason
    | {call:{stage:$stage, site:$site, unit_id:($unit | nn), generation:(if ($gen | test("^[0-9]+$")) then ($gen | tonumber) else null end), reason:$reason,
             attempt:(if $m != null then ($m.n | tonumber) elif $reason == "unit_implement" or $reason == "review_gap" then 1
                      elif $site == "verify-fix" then (if ($tr | test("^[0-9]+$")) then ($tr | tonumber) else null end) else null end),
             native_resume_pass:false},
       blocks:$ab,
       rules:($rd + {bytes:$rb}),
       context:{mode:$cm, reason:($crs | nn), bytes:$cb, snapshot_sha:($cs | nn), base_sha:(if $cm == "delta" then ($cbs | nn) else null end)},
       reference:({mode:(($refj | fromjson) as $r | ($r.blocks | length) as $n
                         | if $n == 0 then "none" elif ($refo | length) == 0 then "full" elif ($refo | length) == $n then "omitted" else "partial" end),
                   bytes:$refb, reason:$refr, omitted:($refo | length),
                   omitted_bytes:(($refj | fromjson) as $r | [$r.blocks[] | select(. as $b | any($refo[]; .key == $b.key and .sha == $b.sha)) | .bytes] | add // 0),
                   } + (if $refj == "" then {candidates:null, blocks:null, truncated:null, overflow:null, missing:null, dedup_bytes:null, archive:null, block_keys:null}
         else ($refj | fromjson) as $r | {candidates:$r.candidates, blocks:($r.blocks | length), truncated:$r.truncated, overflow:($r.overflow | length),
           missing:($r.missing | length), dedup_bytes:$r.dedup_bytes, archive:$r.archive, block_keys:[$r.blocks[] | {key, sha}]}
           + (if $r.relevance then {relevance:$r.relevance} else {} end) end)),
       role_rules:{key:$rlk, mode:$rlm, bytes:$rlb},
       check_plan:{mode:$cpm, bytes:$cpb},
       prompt_bytes:$pb}
    + (if $ctb > 0 then {contract:{format:"toon", block:$ctk, bytes:$ctb}} else {} end)')" || env_error "워커 전달 기록(delivery) 구성 실패"
  # 수용 뒤 세션 항목에 남길 extras: 이 호출이 Agent 에게 남기는 문맥(unit 호출과 문맥 블록을 실은 unit 밖 fresh 호출)의 지문·작업 영역 사본, 검사 계획 지문
  if [ -n "$unit_dir" ] || [ "$resumed_turn" -eq 0 ]; then
    context_copy="$(delivery_copy_put "$context_text")" || env_error "문맥 사본 기록 실패"
  fi
  delivery="$(jq -c --arg u "$unit_id" --arg cs "$(if [ -n "$context_copy" ]; then printf '%s' "$context_sha"; fi)" --arg cc "$context_copy" \
      --arg cp "$(jq -r '.[0].sha // ""' <<< "$check_plan_delivery")" \
      'def nn: if . == "" then null else . end; .record_extras = {unit_id:($u | nn), context_sha:($cs | nn), context_copy:($cc | nn), check_plan_sha:($cp | nn)}' <<< "$delivery")" \
    || env_error "워커 전달 기록(delivery) 구성 실패"
}

worker_prepare_delivery() {
  # These outputs are shared with run_worker: prompt, resolved_gaps, delivery, raw and stamp.
  local worker_rules reference_code ref_blocks="" unit_contract="" unit_scope_block="" feature_contract=""
  local gap_context="${GAP_CONTEXT:-}" check_plan_file="${unit_dir:-$WORK_DIR}/check-plan.json"
  local impl_context="" context_mode=none context_reason="" context_text="" context_sha="" context_base_sha="" context_copy=""
  # 턴 구분: 이 key 의 '수용된' 세션이 있으면(claude 평문 파일 또는 codex 원장 — session_exists) 후속 턴(resume)이다 —
  # 공통 규칙은 최초 턴에 이미 세션에 있으므로 전체를 중복 주입하지 않고 짧은 재명시만 넣는다(참조 블록은 아래 확인 집합으로 따로 정한다).
  # 실제 강제는 러너의 shell 게이트(write-set·index·manifest)가 하므로 재명시가 잊혀도 통과하지 않는다.
  # unit 템플릿 본문(턴별 필수 계약)은 매 턴 그대로 간다.
  local resumed_turn=0
  session_exists "$FEATURE_WORKER_SESSION" && resumed_turn=1
  # 규칙 블록(CORE_RULES·CONVENTIONS·WORKER_SKILL)은 전달 기록($WORK_DIR/worker-delivered.json — lib/state/delivery-record.sh)으로 정한다:
  # 같은 실제 세션의 마지막 수용 호출이 압축 없이(false) 같은 내용을 실었다고 기록이 보여 줄 때만 생략하고, 바뀐 블록은 대체 머리말과 함께, 사라진 블록은 철회 줄로 알린다.
  # 새 unit·러너 재실행은 그 판정의 입력이 아니다. fresh 세션·다른 세대·압축 true/unknown·기록 없음·손상·불일치면 전문이다.
  # 문맥(unit 호출)도 같은 계획의 수용 세션 항목 extras(unit_id·context_sha·context_copy·check_plan_sha)로 정한다 — 프로세스 메모리는 판단 입력이 아니다.
  local journal_gen
  journal_gen="$(worker_journal_generation)"
  # 환경 변수 대입 안의 command substitution 실패는 뒤의 render_prompt 가 성공하면 묻힌다 — 먼저 별도 변수로 받아 실패를 확정한다
  local rule_texts rule_shas='[]' rule_blocks delivery_plan='{"base":null,"omit":[],"changed":[],"withdrawn":[]}' delivery_blocks rule_i rule_text rule_notice
  rule_texts="$(worker_rule_blocks_json)" || env_error "워커 규칙 또는 필수 워커 스킬(WORKER_SKILLS) 로드 실패 — 워커를 실행하지 않음"
  for rule_i in $(jq -r 'keys[]' <<< "$rule_texts"); do
    rule_text="$(jq -r --argjson i "$rule_i" '.[$i].text' <<< "$rule_texts")" \
      && rule_shas="$(jq -c --arg s "$(printf '%s' "$rule_text" | sha256_stdin)" '. + [$s]' <<< "$rule_shas")" \
      || env_error "워커 규칙 블록 지문 계산 실패"
  done
  rule_blocks="$(jq -c --argjson s "$rule_shas" '[to_entries[] | .value + {sha:$s[.key]}]' <<< "$rule_texts")" || env_error "워커 규칙 블록 구성 실패"
  # 고정 역할 지시(prompts/role-rules/<템플릿 이름>) — 템플릿과 같은 변수 목록으로 렌더링한 블록(kind ROLE_RULES, key = 템플릿 이름)
  local prompt_vars='${WORKER_RULES} ${REFERENCE_CODE} ${ROLE_RULES} ${REUSE_RULES} ${WORK_DIR} ${TEST_CMD} ${TEST_LOG} ${UNIT_CONTRACT} ${UNIT_SCOPE} ${FEATURE_CONTRACT} ${UNIT_ID} ${IMPL_CONTEXT} ${REVIEW_FILE} ${GAP_CONTEXT} ${UNIT_TURN} ${CHANGED_CONTRACT} ${CHECK_PLAN} ${RECOVERY_LATER_CHANGES}'
  local role_text role_block role_rules role_mode
  role_text="$(WORK_DIR="$WORK_DIR" TEST_CMD="$TEST_CMD" render_prompt "$SKILL_DIR/prompts/role-rules/$prompt_file" "$prompt_vars")" \
    || env_error "워커 고정 역할 지시 렌더링 실패: $SKILL_DIR/prompts/role-rules/$prompt_file"
  role_block="$(printf '%s' "$role_text" | jq -Rsc --arg key "$prompt_file" --arg sha "$(printf '%s' "$role_text" | sha256_stdin)" '{kind:"ROLE_RULES", key:$key, sha:$sha, text:.}')" \
    || env_error "워커 고정 역할 지시 블록 구성 실패"
  # 참조 블록: 지문은 렌더링한 블록 본문(머리 포함)의 sha — 리뷰어 참조 전달과 같은 방식
  local ref_shas='[]' ref_i ref_text ref_delivery ref_omit='[]' ref_reason
  # 본문 자리의 우선순위에 쓰는 사실: unit 의 쓰기 범위 + 이 턴이 고치는 실패(테스트·검사 로그 또는 리뷰 issue 의 code_refs)가 가리키는 파일
  local ref_paths="" ref_part ref_relevant
  if [ -n "$unit_scope" ]; then
    ref_part="$(jq -r '.files[]?, ((.new_file_roots // [])[] | sub("/+$"; "") + "/")' "$unit_scope")" || env_error "unit $unit_id: scope.json 읽기 실패(참조 선택)"
    ref_paths="$ref_part"
  fi
  if [ -n "${TEST_LOG:-}" ] && [ -f "$TEST_LOG" ]; then
    ref_part="$(reference_log_paths "$unit_id" "$TEST_LOG")" || env_error "실패 로그의 참조 경로 확인 실패: $TEST_LOG"
    ref_paths="$ref_paths"$'\n'"$ref_part"
  fi
  if [ -n "${REVIEW_FILE:-}" ] && [ -f "$REVIEW_FILE" ]; then
    ref_part="$(jq -r '.issues[]?.code_refs[]? | sub(":L[0-9]+(-L[0-9]+)?$"; "")' "$REVIEW_FILE")" || env_error "리뷰 issue 의 경로 확인 실패: $REVIEW_FILE"
    ref_paths="$ref_paths"$'\n'"$ref_part"
  fi
  ref_relevant="$(reference_relevance_json "$unit_id" <<< "$ref_paths")" || env_error "참조 관련 경로 계산 실패"
  ref_blocks="$(reference_blocks_json "$unit_id" "$ref_relevant")" || env_error "REFERENCE CODE 로드 실패"
  [ "$(jq 'has("relevance")' <<< "$ref_blocks")" = false ] || log "워커 참조 선택${unit_id:+ (unit $unit_id)} [$tag]: 상한 $REF_MAX_REFS 중 관련 블록 $(jq -r '"\(.relevance.slots)개(인용 순서로는 상한 밖이던 것 \(.relevance.promoted)개), 상한 초과 \(.overflow | length)개"' <<< "$ref_blocks")"
  for ref_i in $(jq -r '.blocks | keys[]' <<< "$ref_blocks"); do
    ref_text="$(jq -r --argjson i "$ref_i" '.blocks[$i].text' <<< "$ref_blocks")" \
      && ref_shas="$(jq -c --arg s "$(printf '%s' "$ref_text" | sha256_stdin)" '. + [$s]' <<< "$ref_shas")" \
      || env_error "참조 블록 지문 계산 실패"
  done
  ref_delivery="$(jq -c --argjson s "$ref_shas" '[.blocks | to_entries[] | {kind:"REFERENCE", key:.value.key, sha:$s[.key], text:.value.text}]' <<< "$ref_blocks")" \
    || env_error "참조 블록 구성 실패"
  # ---------- 검사 계획(check plan — scripts/fast-check.sh): 이 턴 뒤에 하네스가 돌릴 결정론적 검사를 워커가 코드를 쓰기 전에 알게 한다 ----------
  # 설정과 작업 트리만으로 만든다(검사 명령·모델 호출 0회). 검사·안내 문서가 전부 미설정이면 파일도 프롬프트 블록도 없다(종전 프롬프트 그대로).
  # CHECK_GUIDE_FILE 이 틀렸으면 여기서 멈춘다 — 모델 호출 전이다. 전달은 전달 기록으로 정한다(kind CHECK_PLAN, key = WORK_DIR 기준 계획 파일 경로):
  #   full  = 전문 블록의 sha 가 수용된 세션 항목에 없음(fresh·기록 없음·계획 변경 포함) / short = 같은 sha 를 이미 실음(경로·지문·변경 없음만)
  # 블록은 ${CHECK_PLAN} 자리가 있는 템플릿(worker-unit.md · worker-unit-fix.md · worker-implement.md)에만 들어간다. check-fix 템플릿은 계획 파일 경로를 고정 문장으로 가리킨다.
  # 러너 밖(tests/worker-regression.sh — fast-check.sh 를 읽지 않는다)에서는 이 구간이 통째로 빠진다.
  local check_plan="" check_plan_mode="" check_plan_full="" check_plan_delivery='[]'
  if declare -F check_plan_prepare >/dev/null; then
    check_plan_prepare "$check_plan_file" "$unit_id" "$unit_dir" \
      || env_error "검사 계획(check plan)을 만들 수 없다 — ${CHECK_PLAN_ERROR:-원인 불명}. 워커를 부르지 않았다(모델·검사 명령 호출 0회)"
    if [ "$CHECK_PLAN_STATUS" = enabled ] && grep -qF '${CHECK_PLAN}' "$SKILL_DIR/prompts/$prompt_file"; then
      check_plan_full="$(check_plan_prompt_block "$check_plan_file" full)" || env_error "검사 계획 프롬프트 블록 구성 실패: $check_plan_file"
      check_plan_delivery="$(printf '%s' "$check_plan_full" | jq -Rsc --arg key "${check_plan_file#"$WORK_DIR"/}" --arg sha "$(printf '%s' "$check_plan_full" | sha256_stdin)" \
        '[{kind:"CHECK_PLAN", key:$key, sha:$sha, text:.}]')" || env_error "검사 계획 블록 구성 실패"
    fi
  fi
  delivery_blocks="$(printf '%s\n%s\n%s\n%s\n' "$rule_blocks" "[$role_block]" "$ref_delivery" "$check_plan_delivery" | jq -sc 'add')" || env_error "워커 전달 블록 구성 실패"
  if [ "$resumed_turn" -eq 1 ]; then
    delivery_plan="$(delivery_record_plan "$WORK_DIR/worker-delivered.json" "$FEATURE_WORKER_SESSION" "$journal_gen" "$delivery_blocks")" || env_error "워커 전달 계획 계산 실패"
  fi
  # 철회는 규칙 블록(CORE_RULES·CONVENTIONS·WORKER_SKILL)만이다 — 역할 지시·참조·검사 계획은 작업마다 고르는 블록이라 이번 호출에 없다는 것이 철회가 아니다(세션 항목에 남아 다시 쓰일 때 생략된다)
  delivery_plan="$(jq -c '.withdrawn |= map(select(.kind == "CORE_RULES" or .kind == "CONVENTIONS" or .kind == "WORKER_SKILL"))' <<< "$delivery_plan")" || env_error "워커 전달 계획 계산 실패"
  worker_rules=""
  if [ "$resumed_turn" -eq 1 ]; then
    worker_rules="[CORE RULES]
(This prompt carries the complete, authoritative rule set for this turn: the [CORE RULES]/[PROJECT CONVENTIONS]/[WORKER SKILL] blocks below, each delivered in full or listed as already delivered with a copy path. A rule block delivered earlier in this Feature Worker session that is neither below nor listed no longer applies, and where an earlier version differs from the one here, the one here wins. Mandatory constraints restated: no edits outside the current unit scope · no implementing later units in advance · no out-of-scope refactoring or cleanup · no git commit/push · no git index operations · no file deletion · no full test-suite runs · final output only as the result JSON schema. If session memory conflicts with the documents or current code, judge in the order agreed documents → current code → session memory; if the context was compacted or resumed, reread $WORK_DIR/implementation-context.json and the agreed documents. If you do not remember the rule text or are unsure, do not guess; reread it from disk: $(worker_rules_source_paths))"
  fi
  for rule_i in $(jq -r --argjson p "$delivery_plan" 'to_entries[] | select(.value as $b | any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) | not) | .key' <<< "$rule_blocks"); do
    rule_text="$(jq -r --argjson i "$rule_i" --argjson p "$delivery_plan" '.[$i] as $b
        | (if any($p.changed[]; .kind == $b.kind and .key == $b.key) then "[\($b.kind) \($b.key) — replaces the version delivered earlier in this session]\n" else "" end) + $b.text' <<< "$rule_blocks")" \
      || env_error "워커 규칙 블록 렌더링 실패"
    worker_rules="${worker_rules:+$worker_rules

}$rule_text"
  done
  rule_notice="$(delivery_blocks_notice "$delivery_plan" "$rule_blocks")" || env_error "워커 규칙 생략 안내 구성 실패"
  [ -z "$rule_notice" ] || worker_rules="${worker_rules:+$worker_rules

}$rule_notice"
  # 고정 역할 지시: 같은 수용 세션에 같은 내용을 실었으면 안내(사본 경로)만, 바뀌었으면 대체 머리말과 전문
  if jq -e --argjson p "$delivery_plan" '. as $b | any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha)' <<< "$role_block" >/dev/null; then
    role_mode=omitted; role_rules="$(delivery_blocks_notice "$(jq -c '.withdrawn = []' <<< "$delivery_plan")" "[$role_block]")" || env_error "워커 고정 역할 지시 안내 구성 실패"
  elif jq -e --argjson p "$delivery_plan" '. as $b | any($p.changed[]; .kind == $b.kind and .key == $b.key)' <<< "$role_block" >/dev/null; then
    role_mode=changed; role_rules="[ROLE_RULES $prompt_file — replaces the version delivered earlier in this session]
$role_text"
  else
    role_mode=full; role_rules="$role_text"
  fi
  # ---------- 참조 블록 전달: 같은 수용 세션에 이미 실은 블록(kind·key·sha 같음, 사본 확인)만 생략한다 ----------
  ref_omit="$(jq -c --argjson p "$delivery_plan" --arg dir "$WORK_DIR/delivered" '[.blocks[] | . as $b | first($p.omit[] | select(.kind == "REFERENCE" and .key == $b.key)) as $o
      | {key, sha, copy:"\($dir)/\($o.sha[0:12]).txt"}]' <<< "$ref_blocks")" \
    || env_error "참조 블록 생략 집합 계산 실패"
  if [ "$(jq -r '.candidates' <<< "$ref_blocks")" = 0 ]; then ref_reason="후보 없음"
  elif [ "$resumed_turn" -eq 0 ]; then ref_reason="fresh 세션 최초 턴"
  elif [ "$(jq -r '.base // ""' <<< "$delivery_plan")" = "" ]; then ref_reason="재사용할 수용 전달 기록 없음"
  else ref_reason="수용 호출 $(jq -r '.base' <<< "$delivery_plan") 대비 생략 $(jq 'length' <<< "$ref_omit")개"
  fi
  reference_code="$(reference_code_render "$ref_blocks" "$ref_omit")" || env_error "REFERENCE CODE 로드 실패"
  if [ -n "$check_plan_full" ]; then
    check_plan_mode=full; check_plan="$check_plan_full"
    if jq -e --argjson p "$delivery_plan" '.[0] as $b | any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha)' <<< "$check_plan_delivery" >/dev/null; then
      check_plan_mode=short; check_plan="$(check_plan_prompt_block "$check_plan_file" short)" || env_error "검사 계획 프롬프트 블록 구성 실패: $check_plan_file"
    fi
  fi
  [ "${CHECK_PLAN_STATUS:-}" != enabled ] || log "검사 계획${unit_id:+ (unit $unit_id)} [$tag]: $check_plan_file (지문 ${CHECK_PLAN_FP:0:12}$([ "$CHECK_PLAN_CHANGED" != 1 ] || printf ', 직전 계획에서 바뀜')) — 프롬프트 전달 ${check_plan:+$check_plan_mode, }$(printf '%s' "$check_plan" | wc -c | tr -d ' ') bytes"
  # 전달 범위를 로그에 남긴다(비용 점검·회귀 근거): full = 규칙 원문 전체, short = 필수 불변식 재명시(+ conventions drift 블록)
  # 블록별 전달 모드(DEC-007): full·omitted·changed·removed(계획의 withdrawn). bytes 는 렌더링 본문의 바이트 수(removed 는 예전 크기를 기록하지 않아 null)
  local rules_delivery all_blocks_delivery block_modes_jq
  block_modes_jq='(if $fresh == "1" then "fresh session" elif $p.base == null then "no reusable accepted delivery record" else "not delivered on accepted call \($p.base)" end) as $why
      | [.[] | . as $b
         | {kind, key, sha, bytes:(.text | utf8bytelength)}
           + (if any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) then {mode:"omitted", reason:"same content delivered on accepted call \($p.base)"}
              elif any($p.changed[]; .kind == $b.kind and .key == $b.key) then {mode:"changed", reason:"content differs from accepted call \($p.base)"}
              else {mode:"full", reason:$why} end)]
      | . + [$p.withdrawn[] | {kind, key, sha:null, bytes:null, mode:"removed", reason:"no longer present since accepted call \($p.base)"}]'
  rules_delivery="$(jq -c --argjson p "$delivery_plan" --arg fresh "$([ "$resumed_turn" -eq 0 ] && echo 1 || echo 0)" "$block_modes_jq"'
      | {mode:([.[] | select(.mode != "removed") | .mode == "omitted"] | if all then (if length > 0 then "omitted" else "full" end) elif any then "partial" else "full" end),
         reason:$why, plan:$p, blocks:.}' <<< "$rule_blocks")" || env_error "워커 규칙 전달 기록 구성 실패"
  # DEC-007 최상위 blocks: 이 호출이 계획한 모든 종류(규칙·ROLE_RULES·REFERENCE·CHECK_PLAN)의 블록별 모드·바이트 — 보고서(post-run-report)가 역할·종류별로 합친다
  all_blocks_delivery="$(jq -c --argjson p "$delivery_plan" --arg fresh "$([ "$resumed_turn" -eq 0 ] && echo 1 || echo 0)" "$block_modes_jq" <<< "$delivery_blocks")" \
    || env_error "워커 블록 전달 기록 구성 실패"
  log "워커 규칙 전달${unit_id:+ (unit $unit_id)} [$tag]: $(jq -r '.mode' <<< "$rules_delivery") — $(jq -r '[.blocks[] | "\(.kind) \(.key) \(.mode)"] | join(", ")' <<< "$rules_delivery"), $(printf '%s' "$worker_rules" | wc -c | tr -d ' ') bytes"
  worker_prepare_context
  worker_render_prompt
  worker_delivery_record
  stamp="$(date '+%Y%m%d-%H%M%S')"; raw="$out_dir/$tag-$stamp.log"
  mkdir -p "$out_dir"
  # 전달 결정은 호출 발행 전에 한 번만 기록한다(calls·bases). native 재실행 pass 는 이 구간을 건너뛰고 다시 정하지 않는다 — 세션 항목은 수용 뒤에만 바뀐다
  delivery_record_issue "$WORK_DIR/worker-delivered.json" "$tag-$stamp" "$FEATURE_WORKER_SESSION" "$delivery_plan" "$delivery_blocks" "$unit_id" \
    || env_error "워커 전달 기록(worker-delivered.json) 발행 기록 실패"
}
