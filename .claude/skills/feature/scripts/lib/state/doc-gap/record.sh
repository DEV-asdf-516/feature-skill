#!/usr/bin/env bash
# 새 gap 이벤트의 질문과 승인 근거를 체크포인트에 고정한다.

# key 유일화: 리뷰어 issue id(R-01 …)는 리뷰마다, 워커 미결정 번호(#1 …)는 호출마다 다시 1 부터라 서로 다른 gap 이 같은 key 를 가질 수 있다.
#   그러면 앞 gap 의 답이 새 gap 의 답으로 읽히고(사용자에게 묻지 않고 진행), 앞 gap 을 덮은 DEC 가 새 gap 의 해결로 인정된다.
#   기록 시점에 그 key 가 이미 쓰였으면(원장 링크 key·정본 resolved_gap_refs — gap-keys-taken — 이거나 앞선 해결 기록·같은 묶음의 앞 항목이 같은 key) "@2", "@3" … 을 붙인다.
#   gaps[].issue 는 원래 id 그대로다 — 사용자가 답에 달 key 는 항상 체크포인트·중단 사유에 표기된 값이다.
_doc_gap_tag_taken() { # key taken-json
  jq -e --arg t "$1" 'index($t) != null' <<< "$2" >/dev/null 2>&1
}
_doc_gap_unique_tags() { # gaps-json prior-json → gaps-json
  local gaps="$1" taken n i=0 tag cand k
  taken="$(jq -c --argjson used "$(contract_gap_keys_taken)" '[.[].tag] + $used' <<< "$2")" || return 1
  n="$(jq 'length' <<< "$gaps")" || return 1
  while [ "$i" -lt "$n" ]; do
    tag="$(jq -r --argjson i "$i" '.[$i].tag' <<< "$gaps")" || return 1
    cand="$tag"; k=1
    while _doc_gap_tag_taken "$cand" "$taken"; do k=$((k + 1)); cand="$tag@$k"; done
    gaps="$(jq -c --argjson i "$i" --arg t "$cand" '.[$i].tag=$t | .[$i].key=$t' <<< "$gaps")" || return 1
    taken="$(jq -c --arg t "$cand" '. + [$t]' <<< "$taken")" || return 1
    i=$((i + 1))
  done
  printf '%s' "$gaps"
}
# 지금 체크포인트(해결된 상태로 유효함을 호출자가 확인)의 gap 을 해결 기록으로 바꿔 기존 prior_gaps 뒤에 붙인다 → JSON 배열.
#   항목마다 원본(origin·review 경로·review 내용 해시·attempt·round·unit_id·워커 결과 경로), 이슈 ID(key·tag), 질문·선택지·근거·코드 위치(location 원문 + 구조화된 paths),
#   사용자 결정(그 시점 원장의 답 USER_DECISION canonical JSON), 그 해결을 고정한 impl 입력 지문을 함께 든다 — 여러 번의 미결정이 이어져도 앞 기록을 덮지 않는다.
_doc_gap_carry_prior() {
  local answers='{}' tag rsha
  while IFS= read -r tag; do
    answers="$(jq -c --arg t "$tag" --arg a "$(doc_gap_answer_line "$tag")" '. + {($t):$a}' <<< "$answers")" || return 1
  done < <(doc_gap_field '.gaps[].tag')
  # review_sha256 은 gap 기록 시점에 고정된 값만 넘긴다. 해시가 없던 옛 체크포인트의 리뷰를 지금 내용으로 해시하지 않는다 —
  # 사후에 만든 해시는 리뷰 발생 시점의 내용을 증명하지 못하므로, 그 기록은 검증 근거 없는 상태로 남아 doc_gap_prior_valid_tags 가 인정하지 않는다.
  rsha="$(doc_gap_field '.review_sha256 // ""')"
  jq -c --argjson ans "$answers" --arg rsha "$rsha" '
    . as $c | [(.prior_gaps // [])[], (.gaps[] | ({key, tag, issue, link_kind, question, options, refs, location, impact,
      origin:$c.origin, review:$c.review, review_sha256:$rsha, attempt:$c.attempt, round:$c.round, unit_id:$c.unit_id, result:$c.result,
      answer:($ans[.tag] // ""), resolved_impl_fingerprint:$c.resolved_impl_fingerprint, resolved_at:$c.updated_at}
      + (if .resolution then {kind,basis_ref,resolution} else {} end)
      + (if (.paths|type)=="array" then {paths} else {} end)))]' "$DOC_GAP_RESUME"   # paths 는 기록에 있을 때만 넘긴다 — 없던 기록에 사후로 만들어 넣지 않는다
}
# 앞선 해결(prior_gaps) 가운데 지금도 연결이 확인되는 것의 tag → JSON 배열. 하나라도 어긋난 항목은 조용히 빠진다(그 해결로는 계약 변경을 덮지 않는다 — fail closed).
#   · unit 워커 gap(unit_id 있음)이 아니다(그 unit 은 다시 돌았다 — 해결 예외의 근거가 아니라 이력이다)
#   · 사용자 결정: 기록된 답(answer — USER_DECISION canonical JSON)이 있고, 그 key 의 답이 지금도 원장에서 그 레코드 그대로다
#   · 원본 리뷰(리뷰 DOC_GAP): 기록된 내용 해시(review_sha256)가 있고, 기록된 경로의 리뷰 JSON 이 그 내용 그대로이며 그 리뷰에 그 이슈 ID 의 DOC_GAP 이 있다
#   검증 근거(answer·review_sha256)가 없는 기록은 인정하지 않는다 — 확인할 수 없는 이력이 계약 변경을 정당화하지 않는다. origin 이 review/worker 가 아닌 기록도 같다.
doc_gap_prior_valid_tags() {
  local out='[]' row tag cur answer review rsha
  [ -f "$DOC_GAP_RESUME" ] || { printf '[]'; return 0; }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    [ -z "$(jq -r '.unit_id // ""' <<< "$row")" ] || continue
    tag="$(jq -r '.tag // ""' <<< "$row")"; [ -n "$tag" ] || continue
    cur="$(doc_gap_answer_line "$tag")"; [ -n "$cur" ] || continue
    answer="$(jq -r '.answer // ""' <<< "$row")"; [ -n "$answer" ] && [ "$answer" = "$cur" ] || continue
    review="$(jq -r '.review // ""' <<< "$row")"; rsha="$(jq -r '.review_sha256 // ""' <<< "$row")"
    case "$(jq -r '.origin // ""' <<< "$row")" in
      review)
        [ -n "$rsha" ] && [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$rsha" ] || continue
        jq -e --arg k "$(jq -r '.issue // .key // ""' <<< "$row")" 'any(.issues[]?; .id==$k and .action=="DOC_GAP")' "$review" >/dev/null 2>&1 || continue;;
      worker) ;;   # verify 의 worker-fix·review-gap 워커 미결정: 원본은 리뷰가 아니다 — 사용자 결정 원문 일치가 근거다
      *) continue;;
    esac
    out="$(jq -c --arg t "$tag" '. + [$t]' <<< "$out")" || return 1
  done < <(jq -c '(.prior_gaps // [])[]' "$DOC_GAP_RESUME" 2>/dev/null)
  printf '%s' "$out"
}
_doc_gap_write() { # gaps-json origin review attempt round unit_id result source_tree [recovery answer] [accept proof]
  # 전제: 지금 impl 문서가 승인된 상태(최초 validator PASS 유효 또는 직전 gap 의 사용자 해결 지문 유효)여야 gap 을 기록할 수 있다 —
  # 승인되지 않은 문서 위의 gap 은 존재할 수 없고, 이 전제가 provenance 체인(PASS → 해결 → 해결 …)의 귀납 조건이다.
  impl_docs_accepted || { echo "[FAIL] doc-gap 기록 거부 — impl 문서가 승인된 상태가 아님(consensus-impl.json PASS 도 사용자 해결 지문도 현재 입력에 유효하지 않음)" >&2; return 1; }
  # 밑바탕 종류: 검증자 PASS(consensus-impl.json) 또는 합의 단계 사용자 수리(user-escalation-resume-impl.json, USER_RESOLVED). 둘은 다른 provenance 라 섞지 않는다 —
  # impl 이 사용자 수리로 워커에 들어왔으면 consensus-impl.json 은 PASS 가 아니므로(위조하지 않는다) 수리 체크포인트의 리뷰·수리 지문을 밑바탕으로 든다.
  local base_review="" base_round=0 base_fp="" base_kind=PASS
  if [ "$(user_escalation_step impl)" = USER_RESOLVED ] && ! jq -e '.next_step=="PASS"' "$WORK_DIR/consensus-impl.json" >/dev/null 2>&1; then
    base_kind=USER_RESOLVED
    base_review="$(user_escalation_field impl '.review')"; base_round="$(user_escalation_field impl '.round')"
    base_fp="$(user_escalation_field impl '.resolved_input_fingerprint')"
  elif [ -f "$WORK_DIR/consensus-impl.json" ]; then
    base_review="$(jq -r '.review // ""' "$WORK_DIR/consensus-impl.json")"; base_round="$(jq -r '.round // 0' "$WORK_DIR/consensus-impl.json")"
    base_fp="$(jq -r '.input_fingerprint // ""' "$WORK_DIR/consensus-impl.json")"
  fi
  # 지금 체크포인트가 해결된 상태로 유효하면(해결 사슬이 이어진다) 그 gap 들을 prior_gaps 로 넘긴다 — 새 gap 이 앞 해결 기록을 덮어쓰지 않는다.
  # 유효하지 않은 체크포인트(SUPERSEDED·지문 불일치)의 gap 은 넘기지 않는다: 그 위의 문서는 정상 재합의로 다시 확정됐다.
  local prior='[]' gaps review_sha="" prior_ext='[]'
  # 범위 확장 기록(prior_scope_extensions)은 질문과 따로 승계한다 — 새 체크포인트의 frozen 기준은 앞 확장이 적용된 manifest 이므로 그 근거를 잃지 않는다.
  #   해결 사슬이 이어지면 전부, 이어지지 않으면(SUPERSEDED·지문 불일치 — 질문은 다시 살리지 않는다) 경로가 지금 실행 lock 에 모두 들어 있는(완료 작업의 범위가 된) 적용 확장만 넘긴다.
  if doc_gap_resolved_current; then prior="$(_doc_gap_carry_prior)" || return 1; prior_ext="$(_doc_gap_ext_carry_prior)" || return 1
  elif [ -f "$DOC_GAP_RESUME" ]; then prior_ext="$(_doc_gap_ext_carry_locked)" || return 1; fi
  gaps="$(_doc_gap_unique_tags "$1" "$prior")" || return 1
  if [ -n "$3" ] && [ -f "$3" ]; then review_sha="$(sha256_stdin < "$3")" || return 1; fi
  # 동기화·해결 범위의 기준: gap 기록 때의 정본 바이트 그대로의 스냅샷(design 4.11)
  local recovery_publish=0
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ] && [ "$2" = worker ] && [ -n "$6" ]; then
    recovery_publish=1
    chain_recovery_gap_publish_slot_clear || return 1
  else
    cp "$CONTRACT_FILE" "$DOC_GAP_CONTRACT_BASE.tmp" && mv "$DOC_GAP_CONTRACT_BASE.tmp" "$DOC_GAP_CONTRACT_BASE" || return 1
  fi
  local n gap_fp event_id; n="$(contract_journal_lines)"; event_id="$(new_invocation_id)" && [ -n "$event_id" ] || return 1
  gap_fp="$(consensus_pass_fingerprint impl)" || return 1
  jq -n --argjson v "$DOC_GAP_RESUME_VERSION" --argjson gaps "$gaps" --argjson prior "$prior" --arg review_sha "$review_sha" --arg origin "$2" --arg review "$3" --arg attempt "${4:-0}" --arg round "${5:-0}" \
    --arg unit "$6" --arg result "$7" --arg tree "$8" --arg cbase "$DOC_GAP_CONTRACT_BASE" --arg csha "$(contract_file_sha "$CONTRACT_FILE")" \
    --arg base "$base_review" --arg base_round "$base_round" --arg base_fp "$base_fp" --arg base_kind "$base_kind" --arg gap_fp "$gap_fp" \
    --arg manifests "$(_doc_gap_manifests_hash)" --arg jl "$n" --arg jh "$(_doc_gap_journal_prefix_sha "$n")" --arg now "$(date '+%FT%T%z')" --argjson pext "$prior_ext" --arg eid "$event_id" --arg recovery_answer "${9:-}" \
    '{version:$v, event_id:$eid, origin:$origin, next_step:"WAITING_USER", review:$review, review_sha256:$review_sha, attempt:($attempt|tonumber), round:($round|tonumber), unit_id:$unit, result:$result,
      gaps:$gaps, prior_gaps:$prior, source_tree:$tree, contract_base:$cbase, contract_base_sha:$csha,
      base_kind:$base_kind, base_consensus_review:$base, base_consensus_round:($base_round|tonumber), base_pass_fingerprint:$base_fp, gap_impl_fingerprint:$gap_fp,
      manifests_hash:$manifests, journal_lines:($jl|tonumber), journal_prefix_sha256:$jh,
      resolved_impl_fingerprint:"", recorded_at:$now, updated_at:$now}
     + (if ($pext | length) > 0 then {prior_scope_extensions:$pext} else {} end)
     + (if $recovery_answer!="" then {recovery_answer:$recovery_answer} else {} end)' > "$DOC_GAP_RESUME.tmp" || return 1
  if [ "$2" = worker ] && [ -n "$6" ] && jq -e 'any(.gaps[]; (.basis_ref // "") != "")' "$DOC_GAP_RESUME.tmp" >/dev/null; then
    doc_gap_evidence_notes "$CONTRACT_FILE" "$DOC_GAP_RESUME.tmp" > "$DOC_GAP_RESUME.notes.tmp" &&
      mv "$DOC_GAP_RESUME.notes.tmp" "$DOC_GAP_RESUME.tmp" || return 1
  fi
  if [ "$recovery_publish" = 1 ]; then
    chain_recovery_gap_publish_prepare "$6" "$7" "$8" "${10:-}" &&
      chain_recovery_gap_publish_finish
  else
    mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
  fi
}
doc_gap_review_items() { # review
  # paths: code_refs 를 code_ref_path 로 바꾼 저장소 상대 파일 경로(공용 규칙 — 워커 undecided 의 paths 와 같은 검사).
  # 리뷰 루프는 validate_review_output(DOC_GAP_CODE_REF_PATH)을 통과한 리뷰만 넘기므로 여기서 빠지는 ref 는 없다 — 아래 select 는 그 검사를 거치지 않은 호출에 대한 방어일 뿐이고,
  # 하나도 정규 경로가 아니면 paths 를 넣지 않는다(빈 배열로 '연결 없음'을 확정하지 않는다).
  jq -ce "$JQ_PATH_DEFS"'[.issues[] | select(.action=="DOC_GAP") | {key:.id, tag:.id, issue:.id, link_kind:"REVIEW_ISSUE", question:.user_question, options:.options,
    refs:(.basis_refs + .code_refs), impact:.impact, location:(.code_refs|join(", ")),
    paths:([.code_refs[] | code_ref_path | select(plain_file_path)] | unique)} | if (.paths|length) == 0 then del(.paths) else . end]' "$1"
}
# 리뷰어 DOC_GAP issue → 체크포인트(WAITING_USER). 리뷰 루프가 수정자 호출 전에 부른다(같은 리뷰의 FIX_CODE 는 review-gap 워커가 함께 처리).
doc_gap_record_review() { # review attempt round source_tree
  local gaps
  gaps="$(doc_gap_review_items "$1")" || return 1
  _doc_gap_write "$gaps" review "$1" "$2" "$3" "" "" "$4"
}
# 워커 undecided → 체크포인트. kind와 명시적인 근거를 보존한다. 옛 결과의 근거는 추정하지 않는다.
# unit 호출이면 unit_id, review-gap 워커면 review 경로를 남겨 재개 시 같은 워커를 다시 부른다. key 는 <unit|review-gap>#<n>(스키마에 id 없음).
# 호출자(run_worker)가 worker_result_valid + worker_undecided_path_violations 로 paths 계약을 확인한 결과만 넘긴다.
doc_gap_record_worker() { # result unit_id review source_tree [recovery answer] [accept proof]
  local gaps prefix="${2:-review-gap}"
  gaps="$(jq -c --arg p "$prefix" '[.undecided | to_entries[] | ($p + "#" + ((.key + 1)|tostring)) as $k
    | {key:$k, tag:$k, issue:$k, link_kind:"WORKER_GAP", question:.value.decision_needed, options:.value.options, refs:[.value.location], impact:.value.kind,
       kind:.value.kind, basis_ref:(.value.basis_ref // ""), location:.value.location, paths:.value.paths}]' "$1")"
  _doc_gap_write "$gaps" worker "$3" 0 0 "$2" "$1" "$4" "${5:-}" "${6:-}"
}
