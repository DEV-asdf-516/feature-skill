#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/review-output.sh
# 리뷰어 출력 계약 검사, 무효 출력 기록(REVIEW_OUTPUT_INVALID)과 그 입력 지문
# impl-review-loop.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: INVALID_REVIEW·INVALID_REVIEW_VERSION·revalidated_pending 등(impl-review-loop.sh 가 정한다).
# =============================================================

invalid_review_active() { [ -f "$INVALID_REVIEW" ] && jq -e --argjson v "$INVALID_REVIEW_VERSION" '.version==$v and .active==true' "$INVALID_REVIEW" >/dev/null 2>&1; }
invalid_review_field() { jq -r "$1" "$INVALID_REVIEW"; }
invalid_review_close() { # status note — active=false 로 남긴다(삭제하지 않는다)
  jq --arg s "$1" --arg note "$2" --arg now "$(date '+%FT%T%z')" '.active=false | .status=$s | .closed_note=$note | .closed_at=$now' \
    "$INVALID_REVIEW" > "$INVALID_REVIEW.tmp" && mv "$INVALID_REVIEW.tmp" "$INVALID_REVIEW"
}

close_revalidated_review() {
  [ "$revalidated_pending" = 1 ] || return 0
  invalid_review_close REVALIDATED "stored output accepted by the current checker (v$REVIEW_CHECKER_VERSION) without a model call" \
    || { echo "[FAIL] invalid-review.json 갱신 실패" >&2; exit 1; }
  revalidated_pending=0
}
print_review_errors() { # errors-json
  printf '%s' "$1" | jq -r '.[] | "  [INVALID] rule=\(.rule_id) issue=\(if .issue_id=="" then "-" else .issue_id end) field=\(.field)\n      observed: \(.observed)\n      expected: \(.expected)"' >&2
}
stop_review_output_invalid() { # why — 모델 호출 없이 진단을 돌려주고 exit 4. 체크포인트는 초기화하지 않는다(무효 기록이 재개 판정의 원천)
  echo "[STOP] REVIEW_OUTPUT_INVALID: 리뷰어 출력이 계약에 어긋남 (attempt $(invalid_review_field '.attempt') round $(invalid_review_field '.round'), invocation $(invalid_review_field '.invocation_id'), 원본 $(invalid_review_field '.review')) — $1" >&2
  print_review_errors "$(invalid_review_field '.errors')"
  echo "       APPROVE/REQUEST_CHANGES 로 처리하지 않았고 수정자도 부르지 않았다. 같은 프롬프트를 같은 세션에 다시 보내지 않는다(재실행 = 모델 0회, 같은 진단)." >&2
  echo "       복구: ① 검사기 버그였으면 고친 뒤 재실행(저장된 출력을 로컬 재검증, 모델 0회) ② 새 리뷰가 필요하면 명시적으로 'feature-run.sh … --new-review-attempt'(또는 impl-review-loop.sh --new-attempt) — 새 attempt Round 1, 새 세션. 기록: $INVALID_REVIEW" >&2
  jq --arg why "$1" --arg record "$INVALID_REVIEW" \
    '{phase:"impl", status:"REVIEW_OUTPUT_INVALID", attempt, round, review, record:$record, invocation_id, errors, why:$why}' "$INVALID_REVIEW" > "$WORK_DIR/state.json"
  exit 4
}

# ---------- 리뷰어 출력 계약 검사 (스키마 → 버전 → origin/ref → basis_refs 실재 → DOC_GAP code_refs 경로 → verdict 일관성) ----------
# 정의는 재개 블록보다 앞에 둔다 — 승인 체크포인트 재사용이 저장된 승인 출력을 현재 검사기로 재검증할 때 쓴다.
# ATTEMPT_DIR·scoped_diff 는 호출 시점에만 필요하고(Round 2+ 의 fix_ref 대조), 그 호출은 둘이 정해진 뒤에만 일어난다.
# 결과: 위반 목록 JSON 배열([{issue_id, field, observed, expected, rule_id}], 통과면 []). issue 본문·verdict 는 고치지 않는다.
# 앞 단계가 깨지면 뒤 단계는 해석할 수 없으므로 거기서 멈춘다(스키마·버전). 그 뒤 단계는 위반을 전부 따로 낸다 — 하나의 문자열로 합치지 않는다.
# origin 별 필드:
#   ROUND_1                               1라운드 전용, previous_issue_id="" · fix_ref=""
#   UNRESOLVED_PREVIOUS                   직전 리뷰에 같은 id 가 있고 previous_issue_id=id · fix_ref=""
#   FIX_REGRESSION / NEWLY_EXPOSED_BY_FIX previous_issue_id="" · fix_ref 필수(scripts/lib/contract/review.sh REVIEW_FIX_REF_RULE — review_fix_ref_violation 이 git tree 로 대조)
# 수정과 신규 issue 사이의 의미적 인과관계까지는 보지 않는다(tests/reviewer-cases.md 의 몫).
validate_review_output() { # review round prev_review prev_tree cur_tree → errors JSON
  local review="$1" round="$2" prev_review="$3" prev_tree="$4" cur_tree="$5" errors prev_ids='[]' changed_list row id ref why schema_errors
  # ① 최소 형태: JSON 객체 + 숫자 schema_version (이것도 아니면 어느 계약의 출력인지조차 알 수 없다)
  if ! jq -e 'type=="object" and (.schema_version|type=="number")' "$review" >/dev/null 2>&1; then
    jq -nc --arg f "$review" '[{issue_id:"", field:"(root)", observed:("JSON 객체가 아니거나 schema_version 이 숫자가 아님: " + $f), expected:"schemas/impl-review.schema.json", rule_id:"SCHEMA_INVALID"}]'
    return 0
  fi
  # ② 계약 버전: 다른 계약의 출력은 현재 스키마로 해석하지 않는다
  if ! jq -e --argjson v "$REVIEWER_CONTRACT_VERSION" '.schema_version==$v' "$review" >/dev/null 2>&1; then
    jq -c --argjson v "$REVIEWER_CONTRACT_VERSION" '[{issue_id:"", field:"schema_version", observed:(.schema_version|tostring), expected:("현재 리뷰어 계약 버전 " + ($v|tostring)), rule_id:"SCHEMA_VERSION_MISMATCH"}]' "$review"
    return 0
  fi
  # ③ JSON Schema 전체(required·enum·minItems·minLength·additionalProperties·타입) — 스키마 파일 자체로 검사한다(scripts/lib/runtime.sh json_schema_violations).
  #    CLI 의 structured output 이 스키마를 강제했다고 가정하지 않는다. 구조가 깨진 출력에는 아래 조건부 규칙을 적용하지 않는다(해석 불가).
  schema_errors="$(json_schema_violations "$SCHEMA_FILE" "$review")" || return 1
  if [ "$(jq 'length' <<< "$schema_errors")" -gt 0 ]; then
    jq -c --slurpfile r "$review" 'map(. as $e
      | (($e.path | capture("^\\$\\.issues\\[(?<i>[0-9]+)\\]") | .i | tonumber) // null) as $i
      | {issue_id:(if $i == null then "" else (($r[0].issues[$i] | objects | .id | strings) // "") end),
         field:($e.path | sub("^\\$\\.?"; "") | if . == "" then "(root)" else . end), observed:$e.observed, expected:("스키마: " + $e.expected), rule_id:"SCHEMA_INVALID"})' <<< "$schema_errors" || return 1
    return 0
  fi
  [ -z "$prev_review" ] || prev_ids="$(jq -c '[.issues[].id]' "$prev_review")" || return 1
  errors="$(jq -c --argjson round "$round" --argjson prev "$prev_ids" '
    def e($id; $field; $obs; $exp; $rule): {issue_id:$id, field:$field, observed:($obs|tostring), expected:$exp, rule_id:$rule};
    def chk(cond; $field; obs; $exp; $rule): . as $i | if cond then [e($i.id; $field; ($i|obs); $exp; $rule)] else [] end;
    ([.issues[].id] | group_by(.) | map(select(length>1) | e(.[0]; "id"; .[0]; "issue id 는 한 리뷰 안에서 유일"; "DUPLICATE_ISSUE_ID")))
    + ([.issues[] | (
        chk(.evidence_type=="DIRECT_MISMATCH" and (.basis_refs|length)==0; "basis_refs"; "[]"; "DIRECT_MISMATCH 는 basis_refs 1개 이상"; "EVIDENCE_FIELDS")
      + chk(.evidence_type=="DIRECT_MISMATCH" and .reachable_scenario!=""; "reachable_scenario"; .reachable_scenario; "DIRECT_MISMATCH 는 reachable_scenario 빈 문자열"; "EVIDENCE_FIELDS")
      + chk(.evidence_type=="REACHABLE_FAILURE" and .reachable_scenario==""; "reachable_scenario"; ""; "REACHABLE_FAILURE 는 reachable_scenario 필수"; "EVIDENCE_FIELDS")
      + chk(.evidence_type=="REACHABLE_FAILURE" and .impact==""; "impact"; ""; "REACHABLE_FAILURE 는 impact 필수"; "EVIDENCE_FIELDS")
      + chk(.evidence_type=="SEMANTIC_REDUNDANCY" and .reachable_scenario!=""; "reachable_scenario"; .reachable_scenario; "SEMANTIC_REDUNDANCY 는 reachable_scenario 빈 문자열"; "EVIDENCE_FIELDS")
      + chk(.evidence_type=="SEMANTIC_REDUNDANCY" and (.category!="REDUNDANT_CONTROL_FLOW" and .category!="REDUNDANT_CODE"); "category"; .category; "SEMANTIC_REDUNDANCY 는 REDUNDANT_CONTROL_FLOW 또는 REDUNDANT_CODE 에만"; "EVIDENCE_FIELDS")
      + chk((.category=="REDUNDANT_CONTROL_FLOW" or .category=="REDUNDANT_CODE") and .evidence_type!="SEMANTIC_REDUNDANCY"; "evidence_type"; .evidence_type; "REDUNDANT_* category 는 SEMANTIC_REDUNDANCY"; "EVIDENCE_FIELDS")
      + chk(.category=="UNDECIDED_APPROACH" and (.action!="DOC_GAP" or .evidence_type!="DIRECT_MISMATCH" or (.code_refs|length)==0); "category"; "action=\(.action) evidence_type=\(.evidence_type) code_refs=\(.code_refs|length)"; "UNDECIDED_APPROACH 는 action=DOC_GAP · evidence_type=DIRECT_MISMATCH · code_refs 1개 이상"; "EVIDENCE_FIELDS")
      + chk(.action=="DOC_GAP" and ((.user_question // "")=="" or ((.options // [])|length)<2); "user_question/options"; "user_question 길이 \((.user_question // "")|length) / options \((.options // [])|length)개"; "DOC_GAP 은 user_question 비어 있지 않음 · options 2개 이상"; "ACTION_FIELDS")
      + chk(.action=="FIX_CODE" and ((.user_question // "")!="" or ((.options // [])|length)>0); "user_question/options"; "user_question 길이 \((.user_question // "")|length) / options \((.options // [])|length)개"; "FIX_CODE 는 user_question 빈 문자열 · options 빈 배열"; "ACTION_FIELDS")
      + chk(.required_outcome==""; "required_outcome"; ""; "required_outcome 은 모든 issue 에 필수"; "ACTION_FIELDS")
      + (if $round==1 then
          chk(.origin!="ROUND_1"; "origin"; .origin; "Round 1 의 origin 은 ROUND_1"; "INVALID_ORIGIN")
        + chk(.previous_issue_id!=""; "previous_issue_id"; .previous_issue_id; "ROUND_1 은 previous_issue_id 빈 문자열"; "INVALID_PREVIOUS_ISSUE_ID")
        + chk(.fix_ref!=""; "fix_ref"; .fix_ref; "ROUND_1 은 fix_ref 빈 문자열"; "INVALID_FIX_REF")
        else
          chk(.origin=="ROUND_1"; "origin"; .origin; "Round 2+ 의 origin 은 UNRESOLVED_PREVIOUS | FIX_REGRESSION | NEWLY_EXPOSED_BY_FIX"; "INVALID_ORIGIN")
        + chk(.origin=="UNRESOLVED_PREVIOUS" and (.previous_issue_id!=.id or (.id as $x | ($prev|index([$x]))==null)); "previous_issue_id"; "id=\(.id) previous_issue_id=\(.previous_issue_id) / 직전 리뷰 id=\($prev|join(","))"; "UNRESOLVED_PREVIOUS 는 직전 리뷰에 있는 id 이고 previous_issue_id 가 그 id 와 같다"; "INVALID_PREVIOUS_ISSUE_ID")
        + chk(.origin=="UNRESOLVED_PREVIOUS" and .fix_ref!=""; "fix_ref"; .fix_ref; "UNRESOLVED_PREVIOUS 는 fix_ref 빈 문자열"; "INVALID_FIX_REF")
        + chk((.origin=="FIX_REGRESSION" or .origin=="NEWLY_EXPOSED_BY_FIX") and .previous_issue_id!=""; "previous_issue_id"; .previous_issue_id; "FIX_REGRESSION/NEWLY_EXPOSED_BY_FIX 는 previous_issue_id 빈 문자열"; "INVALID_PREVIOUS_ISSUE_ID")
        + chk((.origin=="FIX_REGRESSION" or .origin=="NEWLY_EXPOSED_BY_FIX") and .fix_ref==""; "fix_ref"; ""; "FIX_REGRESSION/NEWLY_EXPOSED_BY_FIX 는 fix_ref 필수"; "INVALID_FIX_REF")
        end)
      )] | add // [])' "$review")" || return 1
  # basis_refs: 계약 ref 문법(contract:<ID>[/필드] · source:<경로>:La-Lb · decision:<UD>)과 실재 — 정본 레코드·필드, 저장소 파일 줄 범위, scope=design·impl 사용자 결정(feature-contract.mjs refs --stage review)
  local refs_out refs_rc=0
  refs_out="$(contract_review_refs "$review")" || refs_rc=$?
  case "$refs_rc" in
    0) ;;
    2) errors="$(jq -c --slurpfile r "$review" --argjson e "$errors" '$e + [inputs | (.pointer | capture("^/issues/(?<i>[0-9]+)/basis_refs/(?<j>[0-9]+)$")) as $m
         | {issue_id:(.id // ""), field:("basis_refs[" + $m.j + "]"), observed:($r[0].issues[$m.i | tonumber].basis_refs[$m.j | tonumber] + " — 문법 밖이거나 현재 계약·저장소·사용자 결정에서 찾을 수 없음"),
            expected:"basis_refs 는 contract:<ID>[/필드] · source:<경로>:L시작-L끝 · decision:<UD-id> 이고 실제로 존재", rule_id:"BASIS_REF_UNRESOLVED"}]' -n <<< "$refs_out")" || return 1;;
    *) return 1;;
  esac
  # DOC_GAP 의 code_refs: gap 을 구현 단위에 연결하는 유일한 입력이다(doc_gap_record_review → gaps[].paths). ref 하나라도 파일 경로로 확정할 수 없으면
  # 체크포인트를 만들기 전에 거부한다 — 비정규 ref 만 버리고 남은 경로로 기록하면 빠진 파일의 unit 은 gap 해결로 인정받지 못하고, 사용자가 그 사실을 알 수 없다.
  # 정규화는 줄 범위 제거와 선행 "./" 제거뿐이다(scripts/lib/runtime.sh code_ref_path). 파일 실재 규칙은 워커 undecided[].paths 와 같다(repo_file_path_violation).
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if [ "$(jq -r '.ok' <<< "$row")" = true ]; then
      if why="$(repo_file_path_violation "$(jq -r '.path' <<< "$row")")"; then continue; fi
    else why="저장소 상대 파일 경로가 아님(절대경로·\"..\"·glob·디렉터리 표기·설명 문구)"; fi
    errors="$(jq -c --argjson r "$row" --arg why "$why" \
      '. + [{issue_id:$r.id, field:("code_refs[" + ($r.i|tostring) + "]"), observed:($r.ref + " — " + $why), expected:"DOC_GAP 의 code_refs 는 전부 실제 저장소 상대 파일 경로:L시작-L끝", rule_id:"DOC_GAP_CODE_REF_PATH"}]' <<< "$errors")" || return 1
  done < <(jq -c "$JQ_PATH_DEFS"'.issues[] | select(.action=="DOC_GAP") | .id as $id | .code_refs | to_entries[]
             | (.value | code_ref_path) as $p | {id:$id, i:.key, ref:.value, path:$p, ok:($p | plain_file_path)}' "$review")
  # fix_ref ↔ 실제 수정 대조: 직전 리뷰 tree → 이번 리뷰 tree 의 범위 안 변경 목록과 새 버전 hunk (패치 파일 텍스트가 아니라 git tree 기준)
  if [ "$round" -gt 1 ] && [ -n "$prev_tree" ]; then
    changed_list="$ATTEMPT_DIR/.fix-changed-files.$$.tmp"
    scoped_diff --no-renames --name-only "$prev_tree" "$cur_tree" > "$changed_list" || return 1
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      id="$(jq -r '.id' <<< "$row")"; ref="$(jq -r '.fix_ref' <<< "$row")"
      if why="$(review_fix_ref_violation "$ref" "$prev_tree" "$cur_tree" "$changed_list")"; then continue; fi
      errors="$(jq -c --arg id "$id" --arg obs "$ref — $why" --arg exp "$REVIEW_FIX_REF_RULE" \
        '. + [{issue_id:$id, field:"fix_ref", observed:$obs, expected:$exp, rule_id:"INVALID_FIX_REF"}]' <<< "$errors")" || return 1
    done < <(jq -c '.issues[] | select((.origin=="FIX_REGRESSION" or .origin=="NEWLY_EXPOSED_BY_FIX") and .fix_ref!="") | {id, fix_ref}' "$review")
    rm -f "$changed_list"
  fi
  # verdict ↔ issues 일관성(스키마만 통과했다고 올바른 리뷰로 간주하지 않는다)
  jq -c --slurpfile r "$review" '
    ($r[0].verdict) as $v | ($r[0].issues|length) as $n
    | if ($v=="APPROVE" and $n>0) or ($v=="REQUEST_CHANGES" and $n==0)
      then . + [{issue_id:"", field:"verdict", observed:("verdict=" + $v + " / issues=" + ($n|tostring)), expected:"APPROVE 는 issues 0개, REQUEST_CHANGES 는 1개 이상", rule_id:"VERDICT_INCONSISTENT"}]
      else . end' <<< "$errors"
}

# 리뷰 입력 지문: 같은 입력 + 같은 계약일 때만 저장된 출력을 로컬 재검증·재사용한다.
# 리뷰어가 기준으로 읽는 계약(prompts/reviewer.md 의 [FEATURE CONTRACT]: 계약 정본 + 사용자 결정)의 **내용** 해시를 넣는다 —
# 코드(tree)가 그대로여도 계약이 바뀌었으면 저장된 출력은 다른 계약에 대한 리뷰다. 파일별로 따로 들어 무엇이 달라졌는지 진단할 수 있게 한다.
# 검사기 버전(REVIEW_CHECKER_VERSION)은 넣지 않는다 — 입력이 아니라 판정 도구이고, 넣으면 검사기를 고친 뒤의 로컬 재검증이 불가능해진다.
# (문서 목록·해시 계산은 scripts/lib/contract/review.sh review_contract_docs_json — 승인 캐시의 계약 문서 지문과 같은 함수다.)
# 직전 라운드 수정자 판정 기록(fixer-dispositions-round-NN.jsonl)은 있을 때만 키를 더한다 — 그 파일이 없던 기록의 지문 바이트는 종전과 같다.
review_input_json() { # prev_review prev_tree cur_tree approval_fingerprint round
  local prev_sha="" conv_sha="ABSENT" base_tree docs fixer_sha="" fixer_file=""
  docs="$(review_attempt_docs_json "$ATTEMPT_DIR")" || return 1
  if [ -n "$1" ]; then prev_sha="$(sha256_stdin < "$1")" || return 1; fi
  if [ -n "$CONVENTIONS_REF" ]; then conv_sha="$(sha256_stdin < "$CONVENTIONS_REF")" || return 1; fi
  if [ "${5:-1}" -gt 1 ]; then fixer_file="$ATTEMPT_DIR/fixer-dispositions-round-$(printf '%02d' "$(( $5 - 1 ))").jsonl"; fi
  if [ -n "$fixer_file" ] && [ -f "$fixer_file" ]; then fixer_sha="$(sha256_stdin < "$fixer_file")" || return 1; fi
  base_tree="$(git rev-parse -q --verify "$REVIEW_BASE^{tree}")" || return 1
  jq -nc --arg prev_tree "$2" --arg cur_tree "$3" --arg base "$base_tree" --arg fp "$4" --arg scope "$(feature_scope_hash)" \
    --arg prev_review "$1" --arg prev_sha "$prev_sha" --argjson cv "$REVIEWER_CONTRACT_VERSION" --arg conv "$conv_sha" --argjson docs "$docs" --arg fixer_sha "$fixer_sha" \
    '{prev_tree:$prev_tree, cur_tree:$cur_tree, review_base:$base, approval_fingerprint:$fp, scope_hash:$scope,
      prev_review:$prev_review, prev_review_sha256:$prev_sha, reviewer_contract_version:$cv, conventions_sha256:$conv, contract_docs_sha256:$docs}
      + (if $fixer_sha == "" then {} else {fixer_dispositions_sha256:$fixer_sha} end)'
}
record_invalid_review() { # review round errors-json input-json label session_key
  jq -n --argjson v "$INVALID_REVIEW_VERSION" --argjson attempt "$attempt" --argjson round "$2" --arg review "$1" --arg sha "$(sha256_stdin < "$1")" \
    --arg inv "${RUN_READONLY_INVOCATION_ID:-}" --arg label "$5" --arg key "$6" --argjson errors "$3" --argjson input "$4" \
    --arg ifp "$(printf '%s' "$4" | jq -Sc . | sha256_stdin)" --argjson kv "$REVIEW_CHECKER_VERSION" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, active:true, status:"REVIEW_OUTPUT_INVALID", attempt:$attempt, round:$round, review:$review, result_sha256:$sha,
      invocation_id:$inv, label:$label, session_key:$key, input:$input, input_fingerprint:$ifp, checker_version:$kv, errors:$errors, recorded_at:$now}' \
    > "$INVALID_REVIEW.tmp" && mv "$INVALID_REVIEW.tmp" "$INVALID_REVIEW"
}
