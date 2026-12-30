#!/usr/bin/env bash
# 검사 가능한 리뷰어 출력 한 건을 확보한다.

review_snapshot() {
  local snapshot_fingerprint
  # ---------- 리뷰 단계: 판정 무결성을 위해 이 실행은 읽기 도구만 허용 ----------
  # (리뷰 실행이 코드를 만질 수 있으면 "고치면서 동시에 APPROVE"가 가능해져
  #  모든 수정은 다음 라운드에서 재검증된다는 불변식이 깨진다)
  diff_file="$ATTEMPT_DIR/diff-round-$tag.patch"
  status_file="$ATTEMPT_DIR/status-round-$tag.txt"
  # 리뷰 입력 스냅샷의 지문 — 승인 시 현재 지문과 일치해야만 승인으로 인정
  # (리뷰 도중 작업 트리가 바뀌면 리뷰되지 않은 변경이 승인에 섞이는 것을 차단)
  # 지문을 diff/status 캡처보다 먼저 찍고 직후 재비교해, 캡처 도중 변경까지 배제한다
  review_fingerprint=$(compute_approval_fingerprint)
  # 이 리뷰가 기준으로 읽는 계약 문서의 지문 — 승인 체크포인트에 남기고, 승인 직전에 다시 대조한다(리뷰 도중 계약이 바뀐 승인을 남기지 않는다)
  review_docs="$(review_attempt_docs_json "$ATTEMPT_DIR" approval)" || { echo "[FAIL] 계약 문서 지문 계산 실패" >&2; exit 1; }
  cur_tree=$(snapshot_worktree_tree) || { echo "[FAIL] 작업 트리 스냅샷(tree 객체) 생성 실패" >&2; exit 1; }
  scoped_diff "$REVIEW_BASE" "$cur_tree" > "$diff_file"
  scoped_diff --name-status "$REVIEW_BASE" "$cur_tree" > "$status_file"
  snapshot_fingerprint=$(compute_approval_fingerprint)
  if [ "$snapshot_fingerprint" != "$review_fingerprint" ]; then
    echo "[FAIL] 리뷰 입력 스냅샷 생성 중 작업 트리가 변경됨. 재실행 필요." >&2
    exit 1
  fi
}

review_delivery_plan() {
  local ref_relevant ref_shas ref_i ref_text ref_delivery review_role_text ref_omit review_kind review_slot review_notice review_conv_notice
  # ---------- 리뷰어 전달 블록(lib/state/delivery-record.sh): FEATURE_CONTRACT · ROLE_RULES · CONVENTIONS · REFERENCE ----------
  # 같은 attempt 의 수용된 리뷰어 세션이 압축 없이(false) 같은 내용을 받았다고 기록이 보여 줄 때만 생략한다. 기록은 세션 수용 뒤에만 그 세션 key 에 합쳐진다(거부된 출력의 블록은 남지 않는다).
  # native 재실행 pass 는 계획을 다시 세우지 않는다 — 요청 발행 때 pre-state 에 저장한 계획으로 같은 프롬프트를 렌더링한다(브리지의 payload 지문 대조가 그대로 지킨다).
  review_label="impl-review-a$attempt_tag-round-$tag"
  ref_record="$ATTEMPT_DIR/reference-delivered.json"
  # 참조 본문 자리는 이 리뷰의 diff 가 바꾼 파일과 직전 리뷰 issue 가 가리킨 파일에 먼저 준다. contract-evidence.json 은 쓰지 않는다 — native 재실행 pass 가 프롬프트를 다시 렌더링하므로,
  # 요청 발행 뒤 언제든 갱신될 수 있는 참고 파일이 선택을 바꾸면 유효한 리뷰가 낡은 요청으로 거부된다(diff 는 승인 지문이, 직전 리뷰는 라운드 체크포인트가 고정하는 입력이다)
  ref_relevant="$( { scoped_diff --name-only --no-renames -z "$REVIEW_BASE" "$cur_tree" | tr '\0' '\n'
      [ -z "$prev_review" ] || jq -r '.issues[]?.code_refs[]? | sub(":L[0-9]+(-L[0-9]+)?$"; "")' "$prev_review"; } | reference_relevance_json)" \
    || { echo "[FAIL] 참조 관련 경로 계산 실패(변경 파일 또는 ${prev_review:-직전 리뷰 없음})" >&2; exit 1; }
  ref_blocks="$(reference_blocks_json "" "$ref_relevant")" || { echo "[FAIL] 참조 코드 로드 실패" >&2; exit 1; }
  [ "$(jq 'has("relevance")' <<< "$ref_blocks")" = false ] || echo "리뷰어 참조 선택: 상한 $REF_MAX_REFS 중 관련 블록 $(jq -r '"\(.relevance.slots)개(인용 순서로는 상한 밖이던 것 \(.relevance.promoted)개), 상한 초과 \(.overflow | length)개"' <<< "$ref_blocks")"
  ref_shas='[]'
  for ref_i in $(jq -r '.blocks | keys[]' <<< "$ref_blocks"); do
    ref_text="$(jq -r --argjson i "$ref_i" '.blocks[$i].text' <<< "$ref_blocks")" \
      && ref_shas="$(jq -c --arg s "$(printf '%s' "$ref_text" | sha256_stdin)" '. + [$s]' <<< "$ref_shas")" \
      || { echo "[FAIL] 참조 블록 지문 계산 실패" >&2; exit 1; }
  done
  ref_delivery="$(jq -c --argjson s "$ref_shas" '[.blocks | to_entries[] | {kind:"REFERENCE", key:.value.key, sha:$s[.key], text:.value.text}]' <<< "$ref_blocks")" \
    || { echo "[FAIL] 참조 블록 지문 계산 실패" >&2; exit 1; }
  # 리뷰어의 계약 입력(설계 4.12): 전체 IMPL 계약 + scope=design·impl 사용자 결정 TOON 한 번 — Markdown 문서 경로를 주지 않는다
  feature_contract_block="$(contract_feature_payload reviewer)" || { echo "[FAIL] [FEATURE CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE)" >&2; exit 1; }
  feature_contract_text="[FEATURE CONTRACT]
$feature_contract_block
[/FEATURE CONTRACT]"
  review_role_text="$(WORK_DIR="$WORK_DIR" CONVENTIONS_FILE="$CONVENTIONS_REF" render_prompt "$SKILL_DIR/prompts/role-rules/reviewer.md" '${WORK_DIR} ${CONVENTIONS_FILE}')" \
    || { echo "[FAIL] 리뷰어 고정 역할 지시 렌더링 실패: $SKILL_DIR/prompts/role-rules/reviewer.md" >&2; exit 1; }
  review_blocks="$( { printf '%s' "$feature_contract_text" | jq -Rsc --arg sha "$(printf '%s' "$feature_contract_text" | sha256_stdin)" '{kind:"FEATURE_CONTRACT", key:"feature-contract", sha:$sha, text:.}'
                      printf '%s' "$review_role_text" | jq -Rsc --arg sha "$(printf '%s' "$review_role_text" | sha256_stdin)" '{kind:"ROLE_RULES", key:"reviewer.md", sha:$sha, text:.}'
                      [ -z "$PROJECT_CONVENTIONS" ] || printf '%s' "$PROJECT_CONVENTIONS" | jq -Rsc --arg key "${CONVENTIONS_REF#"$PROJECT_ROOT"/}" --arg sha "$(printf '%s' "$PROJECT_CONVENTIONS" | sha256_stdin)" '{kind:"CONVENTIONS", key:$key, sha:$sha, text:.}'
                      jq -c '.[]' <<< "$ref_delivery"; } | jq -sc '.')" || { echo "[FAIL] 리뷰어 전달 블록 구성 실패" >&2; exit 1; }
  review_rerun=0
  if [ "$reuse_review" != 1 ] && native_resume_active REVIEWER "$review_label"; then review_rerun=1; fi
  if [ "$review_rerun" = 1 ]; then
    review_plan="$(native_pre_get delivery_plan)" || { echo "[FAIL] 리뷰어 native 요청에 호출 전 상태(전달 계획)가 없음: $(native_request_file)" >&2; exit 1; }
  else
    # 철회는 CONVENTIONS 뿐이다 — 참조 블록은 라운드마다 고르는 블록이라 이번 라운드에 없다는 것이 철회가 아니다
    review_plan="$(delivery_record_plan "$ref_record" "reviewer-a$attempt_tag" "" "$review_blocks" | jq -c '.withdrawn |= map(select(.kind == "CONVENTIONS"))')" \
      || { echo "[FAIL] 리뷰어 전달 계획 계산 실패: $ref_record" >&2; exit 1; }
  fi
  # 계획은 발행 때 것을 다시 쓰지만(기록 유실과 무관), 생략한 블록의 사본이 지금 없거나 바뀌었으면 리뷰어가 그 블록을 복원할 근거가 없었다 —
  # 입력 지문에 넣어 재실행 pass 에서 NATIVE_STALE_REQUEST 로 불수용한다. 아래 delivery_copy_put 이 사본을 다시 쓰기 전에 본다.
  review_copies_state="$(delivery_copies_state "$review_plan")" || { echo "[FAIL] 리뷰어 생략 블록 사본 확인 실패" >&2; exit 1; }
  ref_omit="$(jq -c --argjson p "$review_plan" --arg dir "$WORK_DIR/delivered" '[.blocks[] | . as $b | first($p.omit[] | select(.kind == "REFERENCE" and .key == $b.key)) as $o
      | {key, sha, copy:"\($dir)/\($o.sha[0:12]).txt"}]' <<< "$ref_blocks")" \
    || { echo "[FAIL] 참조 블록 생략 집합 계산 실패" >&2; exit 1; }
  reviewer_reference="$(reference_code_render "$ref_blocks" "$ref_omit")" || { echo "[FAIL] 참조 코드 로드 실패" >&2; exit 1; }
  # 블록별 자리: 생략이면 빈 값(안내가 대신), 바뀌었으면 대체 머리말 + 전문, 아니면 전문
  for review_kind in FEATURE_CONTRACT ROLE_RULES CONVENTIONS; do
    review_slot="$(jq -r --arg k "$review_kind" --argjson p "$review_plan" '.[] | select(.kind == $k) | . as $b
        | if any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) then empty
          elif any($p.changed[]; .kind == $b.kind and .key == $b.key) then "[\($b.kind) \($b.key) — replaces the version delivered earlier in this session]\n" + $b.text
          else $b.text end' <<< "$review_blocks")" || { echo "[FAIL] 리뷰어 전달 블록 렌더링 실패" >&2; exit 1; }
    printf -v "review_slot_$review_kind" '%s' "$review_slot"
  done
  review_notice="$(delivery_blocks_notice "$(jq -c '.withdrawn = []' <<< "$review_plan")" "$(jq -c '[.[] | select(.kind == "FEATURE_CONTRACT" or .kind == "ROLE_RULES")]' <<< "$review_blocks")")" \
    && review_conv_notice="$(delivery_blocks_notice "$review_plan" "$(jq -c '[.[] | select(.kind == "CONVENTIONS")]' <<< "$review_blocks")")" \
    || { echo "[FAIL] 리뷰어 생략 안내 구성 실패" >&2; exit 1; }
  review_contract="${review_notice:+$review_notice
}$review_slot_FEATURE_CONTRACT"
  review_conv="$review_slot_CONVENTIONS${review_conv_notice:+${review_slot_CONVENTIONS:+
}$review_conv_notice}"
}

review_prepare_prompt() {
  local worker_result_path="$WORK_DIR/worker-result.json"
  local prev_context fix_diff fix_files fixer_dispositions fixer_decisions_ref review_changes contract_copy
  # Round 1 은 입장 조건을 만족하는 issue 를 전부 낸다. Round 2+ 는 재감사가 아니라 종결 검토다 — 직전 결과·처분·수정 diff 를 먼저 읽고, 누적 diff·전체 계약·직접 의존 코드는 필요할 때 연다.
  prev_context="This is Round 1. Emit every issue that meets the admission conditions in this round — do not defer any to a later round. Every issue has origin ROUND_1."
  if [ -n "$prev_review" ]; then
    fix_diff="$ATTEMPT_DIR/fix-diff-round-$tag.patch"
    fix_files="$ATTEMPT_DIR/fix-files-round-$tag.txt"
    scoped_diff "$prev_tree" "$cur_tree" > "$fix_diff"
    scoped_diff --no-renames --name-only "$prev_tree" "$cur_tree" > "$fix_files"
    fixer_dispositions="$ATTEMPT_DIR/fixer-dispositions-round-$(printf '%02d' "$((round - 1))").jsonl"
    if [ -f "$fixer_dispositions" ]; then fixer_decisions_ref="$fixer_dispositions (the Round $((round - 1)) fixer dispositions of this attempt — one {issue_id, disposition: ACCEPT|REJECT|DEFER, reason} per line. Other DISPOSITION records in the ledger (decisions.jsonl) belong to other attempts or rounds and are not a judgment basis)"
    else fixer_decisions_ref="none (the fixer was not called in the previous round of this attempt — DISPOSITION records in the ledger belong to other attempts and are not a judgment basis)"; fi
    review_changes="$(jq -r 'if .base == null then "not tracked — this prompt carries the full current contract and rules; a contract, rule or conventions block from an earlier round that is not in this prompt no longer applies"
        else ([.changed[] | select(.kind != "REFERENCE") | "\(.kind) \(.key) (changed — its current text is in this prompt)"] + [.withdrawn[] | "\(.kind) \(.key) (withdrawn)"])
             | if length == 0 then "none" else join("; ") end end' <<< "$review_plan")" || { echo "[FAIL] 리뷰어 계약 변경 요약 실패" >&2; exit 1; }
    contract_copy="$(delivery_copy_put "$feature_contract_text")" || { echo "[FAIL] 계약 사본 기록 실패" >&2; exit 1; }
    prev_context="This is Round $round (closing review). Primary inputs (read these first): previous review JSON = $prev_review; the fixer ACCEPT/REJECT record = $fixer_decisions_ref; the diff the fixer made since the previous review = $fix_diff (for reading what changed); the list of source files that fix actually changed = $fix_files; contract or rule change since the previous round = $review_changes. On-demand evidence (read when needed to check unresolved issues, regressions in callers or shared state, deletions, renames, moves, an empty fix diff or a verdict change): the current full diff = $diff_file, the changed file list = $status_file, the feature contract copy = $contract_copy, and code within your evidence exploration scope. ONLY three kinds of issue are allowed in this round, marked by origin: UNRESOLVED_PREVIOUS (the previous issue is unresolved — the same id from the previous review in id and previous_issue_id, fix_ref an empty string) / FIX_REGRESSION (a direct regression the fix created — previous_issue_id an empty string, fix_ref required) / NEWLY_EXPOSED_BY_FIX (a problem not visible in the previous round, first exposed by the fix — previous_issue_id an empty string, fix_ref required). $REVIEW_FIX_REF_RULE. The fix_ref path MUST equal one line of $fix_files exactly; if it points at $fix_diff itself or a line number inside it, the runner rejects the output. Do NOT raise separate problems that were already visible in the previous round. Drop resolved issues. Do NOT re-raise a REJECTed issue unless there is a new evidence location."
  fi
  [ "$rr_linked" = 0 ] || prev_context="$prev_context $(review_resolution_context "$ATTEMPT_DIR" "$round")"
  [ "$rr_carried" = 0 ] || prev_context="$prev_context $(review_resolution_carry_context "$ATTEMPT_DIR")"

  reviewer_prompt="$(REFERENCE_CODE="$reviewer_reference" ROLE_RULES="$review_slot_ROLE_RULES" DIFF_FILE="$diff_file" STATUS_FILE="$status_file" \
       WORKER_RESULT="$worker_result_path" WORK_DIR="$WORK_DIR" PREV_CONTEXT="$prev_context" REVIEWER_CONTRACT_VERSION="$REVIEWER_CONTRACT_VERSION" CONVENTIONS_FILE="$CONVENTIONS_REF" \
       FEATURE_CONTRACT="$review_contract" \
      render_prompt "$SKILL_DIR/prompts/reviewer.md" '${REFERENCE_CODE} ${ROLE_RULES} ${FEATURE_CONTRACT} ${DIFF_FILE} ${STATUS_FILE} ${WORK_DIR} ${WORKER_RESULT} ${PREV_CONTEXT} ${REVIEWER_CONTRACT_VERSION} ${CONVENTIONS_FILE}')"
  # 리뷰어 usage 행의 전달 기록(DEC-011): 블록별 모드·바이트(bytes 는 토큰이 아니다)
  review_delivery="$(jq -c --argjson p "$review_plan" --arg l "$review_label" --argjson a "$attempt" --argjson r "$round" --arg rr "$review_rerun" \
      --argjson pb "$(printf '%s%s' "$reviewer_prompt" "$review_conv" | LC_ALL=C wc -c | tr -d ' ')" '
      (if $p.base == null then "no reusable accepted delivery record" else "not delivered on accepted call \($p.base)" end) as $why
      | {call:{label:$l, attempt:$a, round:$r, native_resume_pass:($rr == "1")},
         blocks:([.[] | . as $b | {kind, key, sha, bytes:(.text | utf8bytelength)}
                   + (if any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) then {mode:"omitted", reason:"same content delivered on accepted call \($p.base)"}
                      elif any($p.changed[]; .kind == $b.kind and .key == $b.key) then {mode:"changed", reason:"content differs from accepted call \($p.base)"}
                      else {mode:"full", reason:$why} end)]
                 + [$p.withdrawn[] | {kind, key, sha:null, bytes:null, mode:"removed", reason:"no longer present since accepted call \($p.base)"}]),
         prompt_bytes:$pb}' <<< "$review_blocks")" || { echo "[FAIL] 리뷰어 전달 기록 구성 실패" >&2; exit 1; }
}

review_invoke_readonly() {
  local reviewer_guard_before
  # 리뷰어 CLI 는 REVIEWER_MODEL 로 라우팅. 결과 JSON 은 $review, 원문은 $review.raw(claude) / $review.events.jsonl + $review.stderr.log(codex).
  if [ "$reuse_review" = 1 ]; then
    echo "--- 리뷰어 호출 생략: 저장된 출력 재사용 ($review, invocation $(invalid_review_field '.invocation_id')) ---"
  else
    # native Agent: 1차는 요청 발행 후 exit 42, 재실행 pass 는 캡처된 결과를 물질화해 돌아온다. 요청 발행 뒤 리뷰 입력(승인 지문·계약 문서)이 바뀌었으면 브리지가 불수용한다.
    NATIVE_INPUT_FP="$review_fingerprint|$(printf '%s' "$review_docs" | sha256_stdin)|$(printf '%s' "$review_copies_state" | sha256_stdin)"
    NATIVE_INPUT_FP_DETAIL="$(sed -n 's/^\(.\{12\}\).*:missing$/\1/p' <<< "$review_copies_state" | tr '\n' ' ')"
    [ -z "$NATIVE_INPUT_FP_DETAIL" ] || NATIVE_INPUT_FP_DETAIL="생략한 블록의 사본이 없거나 바뀜: ${NATIVE_INPUT_FP_DETAIL% }"
    # G3: 호출 전 정본 sha·원장. native 재실행 pass 에서는 요청 발행 때 저장한 값을 쓴다. 전달 기록의 calls 는 발행 pass 에서만 쓴다.
    if [ "$review_rerun" = 1 ]; then
      reviewer_guard_before="$(native_pre_get contract_guard_before)" || { echo "[FAIL] 리뷰어 native 요청에 호출 전 상태가 없음: $(native_request_file)" >&2; exit 1; }
    else
      delivery_record_issue "$ref_record" "$review_label" "reviewer-a$attempt_tag" "$review_plan" "$review_blocks" \
        || { echo "[FAIL] 리뷰어 전달 기록 실패: $ref_record" >&2; exit 1; }
      reviewer_guard_before="$(contract_guard_snapshot)"
      native_pre_begin REVIEWER && native_pre_put fast_check_receipt "$review_fast_receipt" && native_pre_put contract_guard_before "$reviewer_guard_before" && native_pre_put delivery_plan "$review_plan" \
        || { echo "[FAIL] 리뷰어 호출 전 상태 기록 실패" >&2; exit 1; }
    fi
    USAGE_DELIVERY_JSON="$review_delivery"
    run_readonly_json_role REVIEWER "reviewer-a$attempt_tag" "$review_label" "$SCHEMA_FILE" "$review" "$reviewer_prompt" "$review_conv" \
      || exit 1
    USAGE_DELIVERY_JSON=""
    NATIVE_INPUT_FP=""; NATIVE_INPUT_FP_DETAIL=""
    contract_guard_stop "리뷰어 attempt $attempt round $round" "$reviewer_guard_before"
  fi
}

review_check_verdict() {
  local review_errors review_input issue_count
  # 출력 계약 검사: 스키마 → 버전 → origin/ref → verdict 일관성. 위반은 '재리뷰 예약'이 아니라 REVIEW_OUTPUT_INVALID 다 —
  # 원본 결과·이벤트·invocation id 를 그대로 두고 구조화 진단을 기록한 뒤 exit 4. 세션을 수용하지 않고 수정자도 부르지 않는다.
  review_errors="$(validate_review_output "$review" "$round" "$prev_review" "$prev_tree" "$cur_tree")" \
    || { echo "[FAIL] 리뷰 출력 검사 실행 실패(검사기 오류): $review" >&2; exit 1; }
  if [ "$(jq 'length' <<< "$review_errors")" -gt 0 ]; then
    if [ "$reuse_review" = 1 ]; then
      # 재개 판정이 방금 유효로 본 출력이 여기서 무효다 = 그 사이 입력이 바뀌었다. 기록은 active 그대로 두고 멈춘다(다음 실행이 입력 지문으로 다시 판정)
      stop_review_output_invalid "저장된 출력 재사용 도중 리뷰 입력이 바뀜"
    fi
    review_input="$(review_input_json "$prev_review" "$prev_tree" "$cur_tree" "$review_fingerprint" "$round")" || { echo "[FAIL] 리뷰 입력 지문 계산 실패" >&2; exit 1; }
    record_invalid_review "$review" "$round" "$review_errors" "$review_input" "impl-review-a$attempt_tag-round-$tag" "reviewer-a$attempt_tag" \
      || { echo "[FAIL] invalid-review.json 기록 실패" >&2; exit 1; }
    save_review_checkpoint "$attempt" "$round" REVIEW_OUTPUT_INVALID "$prev_review" "$prev_tree" ""
    stop_review_output_invalid "리뷰어 응답 수신 직후 검사"
  fi
  if [ "$reuse_review" = 1 ]; then
    # 여기서 닫지 않는다 — 아래 세션 확정과 이 리뷰의 체크포인트 전환(APPROVE / FIXER_PENDING / 사용자 반환)이 끝난 뒤 close_revalidated_review 가 닫는다
    revalidated_pending=1; reuse_review=0
  fi
  verdict=$(jq -er '.verdict' "$review")
  issue_count=$(jq '.issues | length' "$review")
  echo "리뷰어 verdict: $verdict / issues: $issue_count"
  jq -r '.issues[]? | "  [\(.id)] \(.category) / \(.evidence_type) / \(.action) / origin=\(.origin)\n      코드: \(.code_refs | join(", "))" + (if (.basis_refs|length)>0 then "\n      근거: \(.basis_refs | join(", "))" else "" end) + (if .reachable_scenario != "" then "\n      경로: \(.reachable_scenario)\n      영향: \(.impact)" else "" end) + "\n      지금 막는 이유: \(.why_blocks_now)" + "\n      → 필요한 결과: \(.required_outcome)"' "$review"
}

review_accept_session() {
  local ref_sid ref_compaction
  # 스키마·계약·근거·일관성 게이트를 모두 지난 뒤에만 이 invocation 의 세션을 수용한다 — 리뷰어 세션은 같은 attempt 안에서만
  # 재사용되고(claude --resume / codex exec resume), 거부된 응답의 대화는 다음 실행이 잇지 않는다. attempt 가 바뀌면 key 가 바뀌어 fresh 다.
  role_session_accept REVIEWER "reviewer-a$attempt_tag" "impl-review-a$attempt_tag-round-$tag" \
    || { echo "[FAIL] 리뷰어 세션 확정 실패" >&2; exit 1; }
  # 수용된 호출(저장된 출력 재사용 수용 포함)이 실은 블록을 그 세션 key 에 합친다 — key 가 같으면 이번 sha.
  # 기록에는 확정된 세션의 실제 ID 와 이번 호출의 압축 관측을 함께 남긴다. 압축·불명이거나 ID 를 읽지 못하면 블록 목록을 비워 다음 라운드가 전문을 싣게 하고,
  # 직전 기록이 다른 대화의 것이면 이어 붙이지 않는다.
  if [ -f "$ref_record" ] && jq -e --arg l "impl-review-a$attempt_tag-round-$tag" '.calls | has($l)' "$ref_record" >/dev/null 2>&1; then
    ref_sid="$(session_identity "reviewer-a$attempt_tag")" || ref_sid=""
    ref_compaction="$(readonly_role_compaction_state REVIEWER "$review" "reviewer-a$attempt_tag")"
    delivery_record_accept "$ref_record" "reviewer-a$attempt_tag" "impl-review-a$attempt_tag-round-$tag" "$ref_compaction" "" \
      || { echo "[FAIL] 참조 전달 기록 실패: $ref_record" >&2; exit 1; }
    echo "리뷰어 전달 기록: 세션 ${ref_sid:-불명} · 압축 $ref_compaction$([ "$ref_compaction" = false ] && [ -n "$ref_sid" ] || printf ' — 다음 라운드는 계약·지시·참조 전문을 싣는다')"
  fi
}

review_readonly_turn() {
  # The loop consumes verdict, cur_tree, review_docs and review_fingerprint.
  local diff_file status_file review_label review_rerun review_plan review_blocks review_copies_state
  local ref_record ref_blocks feature_contract_text feature_contract_block review_delivery reviewer_prompt
  local review_slot_FEATURE_CONTRACT review_slot_CONVENTIONS review_slot_ROLE_RULES reviewer_reference review_conv review_contract
  review_snapshot
  review_delivery_plan
  review_prepare_prompt
  review_invoke_readonly
  review_check_verdict
  review_accept_session
}
