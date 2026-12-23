#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/doc-gap.sh
# 구현 후 DOC_GAP 재개 체크포인트.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 2052–2583)
# =============================================================

# =============================================================
# 구현 후 DOC_GAP 재개 체크포인트 — $WORK_DIR/doc-gap-resume.json
#   impl consensus 는 최초 워커 진입 전의 사전 게이트다. 그 뒤 워커(unit)·리뷰어·review-gap 워커가 발견한 DOC_GAP/USER_DECISION 은
#   impl 재합의로 돌아가지 않고 사용자에게 직접 간다: NEED_USER → 오케스트레이터가 원장(decisions.jsonl)에 USER_DECISION 을 붙이고 정본 DEC 에 반영(초안 수용) → 검증자·디자이너 없이 워커 → 리뷰.
#   사용자 결정이 그 gap 의 최종 결정이며 validator PASS 와는 다른 provenance 다 — consensus-impl.json 을 위조하거나 PASS 지문을 덮어쓰지 않는다.
#   대신 이 파일이 "이미 PASS 한 impl 계약(base_consensus_review) + 사용자가 답한 gap + 동기화된 DEC" 의 지문(resolved_impl_fingerprint)을 들고,
#   러너는 consensus_pass_current impl 이 stale 이어도 그 지문이 현재 입력과 같으면 impl 단계로 되돌리지 않는다(impl_docs_accepted).
#   next_step: WAITING_USER(사용자 답 전 — 모델 호출 0회) → WORKER_PENDING(답·동기화·source tree 확인 + 리뷰 gap 이면 완료 unit 사전 검사 통과) → REVIEW_PENDING(review-gap 워커 완료) → RESOLVED.
#   gaps[].paths 는 그 gap 의 구조화된 파일 경로(워커 undecided 의 paths / 리뷰 issue 의 code_refs), gaps[].location 은 표시용 원문이다. unit 연결 판정은 paths 만 쓴다(doc_gap_links).
#     paths 는 덧붙인 필드라 포맷 버전은 그대로다 — paths 가 없는 옛 기록은 doc_gap_links 의 제한된 legacy 해석으로 읽는다.
#   gaps[].key(= gaps[].tag) 는 gap key 다 — 답 USER_DECISION 의 link.key, 정본 DEC 의 resolved_gap_refs 가 이 값을 그대로 쓴다(design 4.7·4.11).
#     리뷰어 issue  → link REVIEW_ISSUE, key <issue id>          워커 undecided → link WORKER_GAP, key <unit id | review-gap>#<n>
#     기록 시점에 그 key 가 이미 쓰였으면 "@2", "@3" … 이 붙는다(_doc_gap_unique_tags) — 다른 리뷰의 같은 issue id·다시 1 부터인 워커 번호가 앞 gap 과 섞이지 않는다.
#     gaps[].issue 는 원래 id(리뷰 issue id / <unit|review-gap>#<n>), gaps[].link_kind 는 답이 달 link.kind 다.
#   prior_gaps[] 는 이 체크포인트 이전에 해결된 gap 의 기록이다(원본 origin/review/review_sha256/attempt/round/unit_id, key·tag·질문·위치, 사용자 답 레코드, 그 해결의 입력 지문).
#     해결 사슬이 유효한 동안(doc_gap_resolved_current) 새 gap 기록이 앞 기록을 이어 붙인다. 필드는 덧붙이기만 했으므로 포맷 버전은 그대로다(없는 필드는 빈 값으로 읽는다).
#   review_sha256 은 기록 시점 리뷰 JSON 의 내용 해시, worker_run 은 review-gap 워커 실행 기록이다(아래 doc_gap_worker_identity).
#   답은 원장의 USER_DECISION(scope=impl, link 가 그 gap 의 kind·key, 비어 있지 않고 플레이스홀더가 아닌 답 — 여러 개면 마지막)이다(doc_gap_answer_line).
#   v2: md 해시 대신 gap 기록 때의 정본 스냅샷(contract_base = doc-gap-contract-base.json, contract_base_sha)과 원장 prefix(journal_lines·journal_prefix_sha256)를 든다.
# =============================================================
DOC_GAP_RESUME="$WORK_DIR/doc-gap-resume.json"
DOC_GAP_RESUME_VERSION=2
DOC_GAP_CONTRACT_BASE="$WORK_DIR/doc-gap-contract-base.json"
# 범위 확장의 기준 지문: 실행 projection 원본 두 개(구현 단위 manifest·피처 범위). 계약 정본의 해결 범위는 gap-sync 가 본다.
_doc_gap_manifests_hash() { _fingerprint_files "$WORK_DIR/implementation-units.json" "$WORK_DIR/feature-scope.json" | sha256_stdin; }
_doc_gap_journal_prefix_sha() { # n → 원장 앞 n 줄의 해시
  # n=0(gap 기록 시점에 원장이 비어 있음)은 빈 prefix 다 — BSD head 는 -n 0 을 오류로 거부하므로 따로 다룬다(해시는 빈 입력의 것으로 같다)
  if [ "$1" -eq 0 ]; then printf '' | sha256_stdin; elif [ -f "$DECISIONS_JOURNAL" ]; then head -n "$1" "$DECISIONS_JOURNAL" | sha256_stdin; else printf 'MISSING'; fi
}
_doc_gap_journal_prefix_ok() {
  local n; n="$(doc_gap_field '.journal_lines')"
  [ "$(contract_journal_lines)" -ge "$n" ] && [ "$(_doc_gap_journal_prefix_sha "$n")" = "$(doc_gap_field '.journal_prefix_sha256')" ]
}
# gap 기록 때의 정본 스냅샷 대비 현재 정본의 동기화 판정(design 4.11) → {synced, violations[{rule: DOC_GAP_SCOPE_EXCEEDED|DOC_GAP_UNSYNCED, …}]}
_doc_gap_sync_json() { contract_gap_sync "$(doc_gap_field '.contract_base')" "$(doc_gap_field '[.gaps[].key] | join(",")')"; }
# 해결 범위 검사: 정본 변경이 전부 현재 gap key 를 가진 DEC 의 추가·수정이고(그 밖의 절·삭제는 범위 밖), 원장은 기록 시점 내용을 prefix 로 유지(append-only). 0 = OK, 1 = 범위 밖 변경.
#   승계된 확장 기록의 사슬이 끊겼으면(_doc_gap_ext_chain_ok) 어느 경우든 범위 밖이다.
doc_gap_resolution_scope_ok() {
  _doc_gap_ext_chain_ok || return 1
  _doc_gap_journal_prefix_ok || return 1
  _doc_gap_sync_json | jq -e 'all(.violations[]; .rule != "DOC_GAP_SCOPE_EXCEEDED")' >/dev/null
}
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
  if [ "$recovery_publish" = 1 ]; then
    chain_recovery_gap_publish_prepare "$6" "$7" "$8" "${10:-}" &&
      chain_recovery_gap_publish_finish
  else
    mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
  fi
}
# 리뷰어 DOC_GAP issue → 체크포인트(WAITING_USER). 리뷰 루프가 수정자 호출 전에 부른다(같은 리뷰의 FIX_CODE 는 review-gap 워커가 함께 처리).
doc_gap_record_review() { # review attempt round source_tree
  local gaps
  # paths: code_refs 를 code_ref_path 로 바꾼 저장소 상대 파일 경로(공용 규칙 — 워커 undecided 의 paths 와 같은 검사).
  # 리뷰 루프는 validate_review_output(DOC_GAP_CODE_REF_PATH)을 통과한 리뷰만 넘기므로 여기서 빠지는 ref 는 없다 — 아래 select 는 그 검사를 거치지 않은 호출에 대한 방어일 뿐이고,
  # 하나도 정규 경로가 아니면 paths 를 넣지 않는다(빈 배열로 '연결 없음'을 확정하지 않는다).
  gaps="$(jq -c "$JQ_PATH_DEFS"'[.issues[] | select(.action=="DOC_GAP") | {key:.id, tag:.id, issue:.id, link_kind:"REVIEW_ISSUE", question:.user_question, options:.options,
    refs:(.basis_refs + .code_refs), impact:.impact, location:(.code_refs|join(", ")),
    paths:([.code_refs[] | code_ref_path | select(plain_file_path)] | unique)} | if (.paths|length) == 0 then del(.paths) else . end]' "$1")"
  _doc_gap_write "$gaps" review "$1" "$2" "$3" "" "" "$4"
}
# 워커 undecided(DOC_GAP·USER_DECISION 모두 — 구현 시점의 solution-shape 선택은 둘 다 사용자 판단) → 체크포인트(WAITING_USER).
# unit 호출이면 unit_id, review-gap 워커면 review 경로를 남겨 재개 시 같은 워커를 다시 부른다. key 는 <unit|review-gap>#<n>(스키마에 id 없음).
# 호출자(run_worker)가 worker_result_valid + worker_undecided_path_violations 로 paths 계약을 확인한 결과만 넘긴다.
doc_gap_record_worker() { # result unit_id review source_tree [recovery answer] [accept proof]
  local gaps prefix="${2:-review-gap}"
  gaps="$(jq -c --arg p "$prefix" '[.undecided | to_entries[] | ($p + "#" + ((.key + 1)|tostring)) as $k
    | {key:$k, tag:$k, issue:$k, link_kind:"WORKER_GAP", question:.value.decision_needed, options:.value.options, refs:[.value.location], impact:.value.kind,
       location:.value.location, paths:.value.paths}]' "$1")"   # location = 워커가 적은 원문(표시용), paths = 구조화된 경로(연결 판정용)
  _doc_gap_write "$gaps" worker "$3" 0 0 "$2" "$1" "$4" "${5:-}" "${6:-}"
}
# ---------- gap ↔ 파일 경로 (unit 연결 판정의 유일한 입력) ----------
# 후보 gap(① 현재 체크포인트의 gap — 리뷰 DOC_GAP 이거나 unit_id 가 없는 워커 미결정일 때만 ② 지금도 연결이 확인되는 prior_gaps)마다 경로를 해석한다 → JSON 배열
#   [{tag, key, prior, structured, location, paths:[저장소 상대 경로], unresolved:[{token, candidates:[…]}]}]
# · paths 가 있는 기록(신규): 그 배열만 쓴다. location/refs 는 읽지 않는다(legacy 파서를 실행하지 않는다).
# · paths 가 없는 옛 기록: **코드 위치만** 결정론적으로 해석한다(이 수정 이전에 기록된 체크포인트·prior_gaps 를 무효화하지 않기 위한 제한된 호환 경로).
#     리뷰 gap 은 원본 리뷰가 기록 당시 내용(review_sha256)으로 확인되면 그 issue 의 code_refs 배열을 쓰고(_doc_gap_legacy_code_refs), 확인되지 않으면 location 을 해석한다.
#     refs 는 읽지 않는다 — 리뷰 gap 의 refs 는 basis_refs + code_refs 라서 계약 **근거** 파일(basis)이 gap 의 코드 위치로 섞이면 무관한 unit 까지 연결된다.
#     끝의 " (설명)" 을 떼고 → " / " 와 ", " 로 파일을 나누고 → 각 조각 끝의 줄 범위(":L1-L2", ":L1-L2,L5-L9")만 뗀다. 경로 안의 ":" 를 첫 위치에서 자르지 않는다.
#     "/" 가 있는 조각은 그 경로 그대로다. basename 뿐인 조각은 **잠긴 feature-scope·units manifest 가 명시한 파일 경로 전체**(+ 저장소 루트의 같은 이름 파일)에서
#     정확히 하나와 맞을 때만 그 경로로 본다 — unit 마다 따로 맞춰 서로 다른 파일에 중복 연결하지 않고, 저장소를 검색해 추측하지도 않는다.
#     코드 위치의 조각이 0개·2개 이상과 맞으면 unresolved 로 남긴다(호출자가 DOC_GAP_LOCATION_UNRESOLVED 로 구분).
_doc_gap_path_universe() { # 잠긴 scope·manifest 가 명시한 파일 경로 전체(JSON 배열, 중복 제거)
  local fs um a='[]' b='[]'
  fs="$(feature_scope_file)"; um="$(units_manifest_file)"
  if [ -f "$fs" ]; then a="$(jq -c '[.files[]? | select(type=="string")]' "$fs" 2>/dev/null)" || a='[]'; fi
  if [ -f "$um" ]; then b="$(jq -c '[.units[]?.scope.files[]? | select(type=="string")]' "$um" 2>/dev/null)" || b='[]'; fi
  jq -nc --argjson a "${a:-[]}" --argjson b "${b:-[]}" '$a + $b | unique'
}
_doc_gap_root_files() { # 저장소 루트의 파일 이름(JSON 배열) — "/" 없는 조각이 루트 파일 자체일 수 있다
  local f
  { for f in "$PROJECT_ROOT"/* "$PROJECT_ROOT"/.[!.]*; do if [ -f "$f" ]; then printf '%s\n' "${f##*/}"; fi; done; } | jq -Rsc 'split("\n") | map(select(length > 0))'
}
# paths 없는 옛 리뷰 gap(현재 gap·prior_gaps) 가운데 원본 리뷰 JSON 이 기록 당시 내용 그대로인 것의 code_refs → {"<tag>":[code_refs…]}.
# 해시가 없거나 리뷰 파일이 달라졌거나 그 id 의 DOC_GAP 이 없으면 항목을 내지 않는다(호출자는 location 해석으로 돌아간다 — 지금 내용으로 사후 추정하지 않는다).
_doc_gap_legacy_code_refs() {
  local out='{}' row review rsha refs
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    review="$(jq -r '.review // ""' <<< "$row")"; rsha="$(jq -r '.sha // ""' <<< "$row")"
    [ -n "$rsha" ] && [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$rsha" ] || continue
    refs="$(jq -c --arg k "$(jq -r '.issue // .key' <<< "$row")" '[.issues[]? | select(.id==$k and .action=="DOC_GAP") | .code_refs[]? | select(type=="string")]' "$review" 2>/dev/null)" || continue
    [ -n "$refs" ] && [ "$refs" != "[]" ] || continue
    out="$(jq -c --arg t "$(jq -r '.tag' <<< "$row")" --argjson r "$refs" '. + {($t):$r}' <<< "$out")" || return 1
  done < <(jq -c '. as $c
    | ((if .origin == "review" then [.gaps[] | {tag, key, issue, review:($c.review // ""), sha:($c.review_sha256 // ""), paths}] else [] end)
       + [(.prior_gaps // [])[] | select(.origin == "review") | {tag, key, issue, review:(.review // ""), sha:(.review_sha256 // ""), paths}])[]
    | select(((.paths | type) == "array" and (.paths | length) > 0) | not) | select((.tag | type) == "string" and (.key | type) == "string")' "$DOC_GAP_RESUME" 2>/dev/null)
  printf '%s' "$out"
}
doc_gap_links() {
  local prior universe roots code_refs
  code_refs="$(_doc_gap_legacy_code_refs)" || return 1
  prior="$(doc_gap_prior_valid_tags)" || return 1
  universe="$(_doc_gap_path_universe)" || return 1
  roots="$(_doc_gap_root_files)" || return 1
  jq -c --argjson pv "$prior" --argjson U "$universe" --argjson RF "$roots" --argjson CR "$code_refs" "$JQ_PATH_DEFS"'
    def legacy_tokens: sub("\\s+\\([^()]*\\)\\s*$"; "")
      | [ splits("\\s+/\\s+") | splits(",\\s+") | gsub("^\\s+|\\s+$"; "")
          | select(length > 0 and (test("^L?[0-9]+(-L?[0-9]+)?$") | not)) | strip_line_ranges | select(length > 0) ];
    def resolve: . as $t
      | if ($t | canonical_path | not) then {token:$t, candidates:[]}
        elif ($t | contains("/")) or (($U | index($t)) != null) then {path:$t}
        else ([($U[] | select((split("/") | last) == $t)), ($RF[] | select(. == $t))] | unique) as $c
          | if ($c | length) == 1 then {path:$c[0]} else {token:$t, candidates:$c} end
        end;
    def link($prior):
      if (.paths | type) == "array" and (.paths | length) > 0 then
        {tag, key:(.key // ""), prior:$prior, structured:true, location:(.location // ""), paths:([.paths[] | select(plain_file_path)] | unique), unresolved:[]}
      else ((.location // "") | if type == "string" then . else "" end) as $raw
        | ($CR[.tag // ""] // []) as $cr
        | (if ($cr | length) > 0 then [$cr[] | code_ref_path | select(length > 0) | resolve]   # 검증된 원본 리뷰의 code_refs(배열 그대로 — 문자열을 다시 쪼개지 않는다)
           else [$raw | select(length > 0) | legacy_tokens[] | resolve] end) as $hard
        | {tag, key:(.key // ""), prior:$prior, structured:false, location:$raw,
           paths:([$hard[] | .path // empty] | unique),
           unresolved:(if ($raw | length) > 0 and ($hard | length) == 0 then [{token:$raw, candidates:[]}] else [$hard[] | select(has("path") | not)] end)}
      end;
    [ ((if .origin == "review" or (.unit_id // "") == "" then .gaps else [] end)[] | link(false)),
      ((.prior_gaps // [])[] | select(.tag as $t | $pv | index($t) != null) | link(true)) ]' "$DOC_GAP_RESUME"
}
doc_gap_field() { jq -r "$1" "$DOC_GAP_RESUME"; }
doc_gap_next_step() { [ -f "$DOC_GAP_RESUME" ] && jq -r --argjson v "$DOC_GAP_RESUME_VERSION" 'if .version==$v then .next_step else "" end' "$DOC_GAP_RESUME" || printf ''; }
doc_gap_pending() { case "$(doc_gap_next_step)" in WAITING_USER|WORKER_PENDING|REVIEW_PENDING) return 0;; *) return 1;; esac; }
doc_gap_set_step() { # next_step [source_tree]
  jq --arg s "$1" --arg t "${2:-}" --arg now "$(date '+%FT%T%z')" '.next_step=$s | (if $t != "" then .source_tree=$t else . end) | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# 상위 계약이 정상 재합의로 다시 확정되면(새 impl PASS / 새 사용자 수리) 그 전 문서 위에서 기록된 pending gap 은 더 이상 재개 대상이 아니다.
# 지우지 않고 SUPERSEDED 로 남긴다(근거 보존) — doc_gap_pending·doc_gap_resolved_current 모두 false 가 되고, 그 unit 은 변경 계약(CHANGED CONTRACT)으로 다시 돈다.
doc_gap_supersede() { # why
  jq --arg why "$1" --arg now "$(date '+%FT%T%z')" '.superseded_from=.next_step | .next_step="SUPERSEDED" | .superseded_reason=$why | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# gap key 의 답: 원장의 USER_DECISION 중 scope=impl + link(WORKER_GAP|REVIEW_ISSUE)의 key 가 그 gap key + 실제 답(빈 답·`<…>` 하나뿐인 플레이스홀더는 답이 아니다).
# 여러 개면 마지막 것을 쓴다. 반환값은 그 레코드의 canonical JSON(없으면 빈 출력).
doc_gap_answer_line() { # gap key
  local found
  [ -f "$DECISIONS_JOURNAL" ] || return 0
  found="$(jq -c --arg k "$1" 'select(.type == "USER_DECISION" and .scope == "impl" and (.link.kind == "WORKER_GAP" or .link.kind == "REVIEW_ISSUE") and .link.key == $k)
    | select(.answer | gsub("^\\s+|\\s+$"; "") | (. == "" or test("^<[^<>]*>$")) | not)' "$DECISIONS_JOURNAL" | tail -n 1)" || return 1
  [ -n "$found" ] || return 0
  feature_contract canon /dev/stdin <<< "$found"
}
doc_gap_unanswered() { # → 답 없는 gap 의 tag, 한 줄 하나
  local tag
  while IFS= read -r tag; do [ -n "$(doc_gap_answer_line "$tag")" ] || printf '%s\n' "$tag"; done < <(doc_gap_field '.gaps[].tag')
}
# 모든 gap key 가 기록 뒤 추가·수정된 DEC 의 resolved_gap_refs 에 덮였는가(범위 밖 변경은 doc_gap_resolution_scope_ok 가 따로 본다)
doc_gap_approach_synced() { _doc_gap_sync_json | jq -e 'all(.violations[]; .rule != "DOC_GAP_UNSYNCED")' >/dev/null; }
doc_gap_source_unchanged() { [ "$(snapshot_worktree_tree)" = "$(doc_gap_field '.source_tree')" ]; }
# 체크포인트의 밑바탕이 실제 impl consensus PASS 인가: base_consensus_review 가 지금 consensus-impl.json(포맷·계약 버전·target·PASS)이 가리키는
# 그 round 의 리뷰이고, 그 PASS 의 입력 지문(base_pass_fingerprint)이 체크포인트에 그대로이며, 리뷰 파일이 현재 계약의 실제 PASS 다.
# 밑바탕이 합의 단계 사용자 수리(base_kind=USER_RESOLVED)면 PASS 대신 그 수리 체크포인트가 온전하고(계약 버전·리뷰 내용 해시·답 수), 기록된 리뷰·수리 지문이 그대로여야 한다.
# base_kind 가 없는 옛 체크포인트는 PASS 밑바탕으로 본다.
doc_gap_base_consensus_valid() {
  local ck="$WORK_DIR/consensus-impl.json"
  if [ "$(doc_gap_field '.base_kind // "PASS"')" = USER_RESOLVED ]; then
    user_escalation_intact impl || return 1
    [ "$(user_escalation_field impl '.review')" = "$(doc_gap_field '.base_consensus_review')" ] || return 1
    [ -n "$(doc_gap_field '.base_pass_fingerprint')" ] && [ "$(user_escalation_field impl '.resolved_input_fingerprint')" = "$(doc_gap_field '.base_pass_fingerprint')" ]
    return
  fi
  [ -f "$ck" ] || return 1
  jq -e --argjson v "$VALIDATOR_CONTRACT_VERSION" --argjson cv "$CONSENSUS_CHECKPOINT_VERSION" \
    '.version==$cv and .target=="impl" and .contract_version==$v and .next_step=="PASS"' "$ck" >/dev/null 2>&1 || return 1
  [ "$(jq -r '.review // ""' "$ck")" = "$(doc_gap_field '.base_consensus_review')" ] || return 1
  [ -n "$(doc_gap_field '.base_pass_fingerprint')" ] && [ "$(jq -r '.input_fingerprint // ""' "$ck")" = "$(doc_gap_field '.base_pass_fingerprint')" ] || return 1
  [ "$(doc_gap_field '.base_consensus_review')" = "$WORK_DIR/reviews/validator-impl-round-$(printf '%02d' "$(doc_gap_field '.base_consensus_round')").json" ] || return 1
  valid_spec_pass_review "$(doc_gap_field '.base_consensus_review')"
}
# 사용자 답 수리: 답·approach 동기화·source tree 는 호출자가 확인했다. 수리는 세 단계다 — ① 사전 조건(doc_gap_accept_precheck) ② 리뷰 gap 이면 stale unit 사전 검사
# (doc_gap_repair_preflight — 체크포인트를 바꾸지 않는다) ③ 확정(doc_gap_accept). 지문을 먼저 고정하고 unit 을 검사하면, 검사 실패 뒤 사용자가 안내대로 문서를 고쳐도
# 이미 고정된 지문과 달라 재시도할 수 없다(feature 073). 그래서 ①·② 가 전부 통과한 뒤에만 ③ 이 한 번의 tmp+mv 로 지문과 단계를 함께 쓴다.
# precheck: 해결 범위(frozen 문서 불변·decisions append-only)·답 존재·밑바탕 PASS. 반환: 0 통과, 2 해결 범위 밖 변경, 1 밑바탕 무효. 상태를 바꾸지 않는다.
doc_gap_accept_precheck() {
  doc_gap_base_consensus_valid || return 1
  doc_gap_resolution_scope_ok || return 2
  [ -z "$(doc_gap_unanswered)" ] || return 2
}
# 확정: 지금의 impl 입력 지문(문서 + [scope=impl] 결정)을 사용자 해결 provenance 로 고정하고 WORKER_PENDING 으로. 인자를 주면(사전 검사가 본 지문) 지금의 지문과 같을 때만 쓴다.
# 반환: 0 수리, 2 해결 범위 밖 변경, 3 사전 검사 뒤 입력이 바뀜(체크포인트 불변), 1 밑바탕 무효/기록 실패.
doc_gap_accept() { # [사전 검사가 본 지문]
  local fp
  doc_gap_accept_precheck || return $?
  fp="$(consensus_pass_fingerprint impl)" || return 1
  [ -z "${1:-}" ] || [ "$1" = "$fp" ] || return 3
  jq --arg fp "$fp" --arg now "$(date '+%FT%T%z')" '.resolved_impl_fingerprint=$fp | .next_step="WORKER_PENDING" | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# =============================================================
# 구현 후 DOC_GAP 의 범위 확장(scope extension) — unit 워커 gap 전용, 모델 호출 0회
#   unit 워커 gap 의 사용자 결정이 그 unit scope 밖 파일(설정 파일·인접 코드 등)을 요구할 때, 계약의 IMP changes·unit 분할·순서·targeted test 는 그대로 두고
#   **정확한 파일 경로의 추가만** 사용자 해결 경로 안에서 허용한다 — impl 재합의(검증자·디자이너)로 돌아가지 않는다. 그 밖의 범위 변경은 종전대로 DOC_GAP_SCOPE_EXCEEDED.
#   입력: 오케스트레이터가 사용자에게 파일 목록을 확인받은 뒤 쓰는 요청 파일 $DOC_GAP_SCOPE_EXT_FILE (러너가 검증·적용한 뒤 .used.<ts> 로 소비한다)
#     {"version":2, "gap_tag":"<이 체크포인트 gap 의 key>", "gap_impl_fingerprint":"<체크포인트의 gap_impl_fingerprint — 중단 사유에 표기>",
#      "unit_files":{"<gap unit id>":["<경로>", …], "<진행 흔적이 없는 뒤 unit id>":["<경로>", …]}}
#     feature-scope.json·implementation-units.json 과 두 lock 은 사람이 고치지 않는다 — 러너만 고친다(원본과 lock 에 같은 내용 = 정본 + 적용된 확장의 projection).
#   승인 결속(_doc_gap_ext_decision_violation): 요청의 근거는 그 gap 의 답 USER_DECISION(doc_gap_answer_line 이 고르는 마지막 레코드)이다. 그 레코드는 ① question 에 gap 의 질문 문구를
#     그대로 담고(공백 차이 무시) ② 답이 플레이스홀더가 아니며 ③ scope_extension([{unit, paths}])에 사용자가 확인한 파일 목록을 담고,
#     그 목록이 요청 unit_files 와 unit·경로 집합으로 같아야 한다. 이 엄격한 답 검사는 범위 확장에만 쓴다(종전 답 인정 규칙·이미 수리된 체크포인트는 그대로).
#     목록이 답 레코드 안에 있으므로 decision_sha256(답 레코드 canonical 해시)이 목록까지 묶는다 — 기록 뒤 다른 답을 붙이면 이어 적용하지 않는다.
#   허용: gap unit(완료되지 않음, 필수 키)과 그 뒤의 진행 흔적 없는 unit 의 scope.files 에 경로 추가 + 그 합집합을 feature-scope 의 files 에 추가(이미 있으면 그대로).
#   거부(DOC_GAP_SCOPE_EXTENSION_INVALID): 완료·진행 중인 다른 unit, 리뷰·review-gap·verify 의 gap, 디렉터리·glob·gitignore 된 경로, 하네스 게이트·VCS 영역(_doc_gap_ext_harness_path — WORK_DIR·.git·.codex·.claude 의 hooks/settings/agents/ALLOW_* 플래그·지금 실행 중인 스킬 디렉터리), conventions 파일,
#     검사 정책 입력(TEST/LINT/FAST_CHECK/UNIT_CHECK/RISK_VERIFY 명령·모든 unit 의 targeted_test argv 가 가리키는 파일·UNIT_CHECK_POLICY_PATHS — _doc_gap_ext_policy_path) — 규칙 완화 여부를 러너가 판정할 수 없다.
#     제어 문자(탭·줄바꿈 등)가 든 경로도 거부한다(tree entry 대조·승인 목록 표기를 확정할 수 없다).
#     하네스 게이트·conventions·검사 정책·디렉터리·gitignore 판정(_doc_gap_ext_protected_why)은 설정·무시 규칙에 달렸으므로 재개(APPLYING·APPLIED)마다 다시 본다.
#     git check-ignore 가 0/1 이 아닌 종료(심볼릭 링크 아래 경로 등)면 무시되지 않은 경로로 넘기지 않고 판정 실패로 멈춘다.
#     '검증을 약화하는 변경'의 의미 판정기는 없다. 추가된 파일의 실제 변경은 전체 리뷰 diff 에 그대로 들어가 리뷰어가 본다.
#   외부 변경(DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE): 이 피처가 아직 소유하지 않은 추가 경로의 tree entry(mode·type·object)가 워커 기준선(worker-baseline.tree)과
#     gap 시점 source tree 사이에서 달라졌으면 누가 바꿨는지 확인할 수 없다 — 소유권 확인 전까지 멈춘다(자동 원복 없음). 내용이 같고 실행 권한만 바뀐 것도 변경이다.
#     gap 뒤의 변경은 종전대로 DOC_GAP_SOURCE_CHANGED 가 잡는다.
#   기록(doc-gap-resume.json 의 scope_extension): APPLYING(네 manifest 의 적용 전/후 해시·요청·답 레코드 해시 + 정본 sha + 적용 뒤 예상 manifest 지문(approved_frozen_hash)을
#     먼저 기록) → 파일마다 tmp+mv → APPLIED. 승인 지문은 journal 때 한 번만 정한다 — 재개는 지금 상태를 기록과 대조만 하고 새 지문을 만들지 않는다
#     (중단 중 정본이 바뀌었거나 적용 결과가 예상 지문과 다르면 멈춘다).
#     재실행은 파일마다 '적용 전 해시면 적용 / 적용 후 해시면 건너뜀 / 그 밖이면 멈춤'으로 이어 간다 — 중복 적용·부분 적용 상태로 진행하지 않는다.
#     적용 결과는 정본 + 적용된 확장의 projection 과 바이트가 같다 — 워커 진입의 projection 이 doc_gap_scope_extensions_json 을 같이 넘겨 같은 파일을 만든다(lock 과 어긋나지 않는다).
#     요청·답·manifest 가 승인 뒤 바뀌면 멈추고, 수리 뒤의 변경은 종전대로 고정된 해결 지문(resolved_impl_fingerprint)이 막는다. 한 체크포인트의 확장은 한 번이다.
#   승계: 해결 사슬이 이어지면 다음 gap 체크포인트의 prior_scope_extensions 로 넘어간다(앞 기록의 approved == 다음 기록의 base, 마지막 approved == 그 체크포인트의 manifests_hash).
#   consensus-impl.json·완료 unit 의 done.json·계약 기준 스냅샷은 건드리지 않는다.
# =============================================================
DOC_GAP_SCOPE_EXT_FILE="$WORK_DIR/doc-gap-scope-extension.json"
DOC_GAP_SCOPE_EXT_VERSION=2
DOC_GAP_EXT_DETAIL=""
_doc_gap_ext_manifests() { printf '%s\n' "$FEATURE_SCOPE_FILE" "$FEATURE_SCOPE_LOCK" "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; }
_doc_gap_file_sha() { if [ -f "$1" ]; then sha256_stdin < "$1"; else printf 'MISSING'; fi; }
_doc_gap_answer_sha() { printf '%s' "$(doc_gap_answer_line "$1")" | sha256_stdin; } # gap key → 답 레코드(마지막) canonical JSON 의 해시
# 적용된 범위 확장 [{unit, paths}] — 승계된 기록(prior_scope_extensions)과 이 체크포인트의 APPLIED 확장. 워커 진입의 projection 입력(design 4.9·4.11).
doc_gap_scope_extensions_json() {
  [ -f "$DOC_GAP_RESUME" ] || { printf '[]'; return 0; }
  jq -c '[((.prior_scope_extensions // []) + (if (.scope_extension.state // "") == "APPLIED" then [.scope_extension] else [] end))[]
    | .unit_files | to_entries[] | {unit:.key, paths:.value}]' "$DOC_GAP_RESUME"
}
# 원장에 사용자가 승인한 범위 확장(USER_DECISION 의 scope_extension) 가운데 지금 체크포인트의 확장 목록에도, 주어진 projection 의 feature-scope 에도 없는 경로.
# 체크포인트를 archive 로 옮긴 명시 재시작 뒤에는 그 경로가 projection 에서 빠져 lock 과 어긋난다 — 멈춤 사유가 그 원인을 이름으로 보이게 한다(판정은 바꾸지 않는다).
doc_gap_orphaned_extensions() { # projection feature-scope.json → stdout "unit:path(UD-id), …" 또는 빈 값
  [ -f "$DECISIONS_JOURNAL" ] || return 0
  local applied; applied="$(doc_gap_scope_extensions_json 2>/dev/null)" || applied='[]'
  jq -rs --argjson a "$applied" --slurpfile scope "$1" '
    ([$a[] | .unit as $u | .paths[] | "\($u) \(.)"]) as $have
    | (($scope[0].files // []) ) as $covered
    | [.[] | select(.type == "USER_DECISION" and (.scope_extension | type) == "array") | .id as $id | .scope_extension[] | .unit as $u | .paths[] as $p
       | select((any($have[]; . == "\($u) \($p)") | not) and (any($covered[]; . == $p) | not)) | "\($u):\($p)(\($id))"]
    | unique | join(", ")' "$DECISIONS_JOURNAL" 2>/dev/null || true
}
# manifest 하나의 확장 결과(stdout): 정본 + (승계된 확장 + 이번 unit_files) 의 projection 중 그 파일. lock 은 원본과 같은 바이트다.
#   계산 디렉터리는 $WORK_DIR/.doc-gap-ext 하나를 매번 덮어쓴다(파생물).
_doc_gap_ext_transform() { # manifest-path unit_files-json
  local d="$WORK_DIR/.doc-gap-ext" f
  case "$1" in "$FEATURE_SCOPE_FILE"|"$FEATURE_SCOPE_LOCK") f=feature-scope.json;; *) f=implementation-units.json;; esac
  mkdir -p "$d" || return 1
  jq -c --argjson uf "$2" '[(.prior_scope_extensions // [])[] | .unit_files | to_entries[] | {unit:.key, paths:.value}] + [$uf | to_entries[] | {unit:.key, paths:.value}]' \
    "$DOC_GAP_RESUME" > "$d/ext.json" && contract_project "$d/out" "$d/ext.json" >/dev/null && cat "$d/out/$f"
}
# 하네스 게이트·VCS 영역인가(그 경로 자체·그 아래): WORK_DIR, .git, .codex(훅·설정), .claude/hooks, .claude/settings.json, .claude/settings.local.json, .claude/agents(native 정의),
#   .claude/ALLOW_*(일회용 승인 플래그), 그리고 **지금 실행 중인 스킬 디렉터리**(FEATURE_SKILL_DIR 를 그 원본 저장소 또는 PROJECT_ROOT 기준 상대 경로로 본 것).
#   그 밖의 .claude 경로(다른 스킬·명령 등)는 막지 않는다. 러너 사본(저장소 밖의 FEATURE_SKILL_DIR)으로 이 스킬 자체를 고치는 피처라면 worktree 안의 .claude/skills/feature 는
#   실행 중인 하네스가 아니라 이 피처의 소스다 — 막지 않는다(그때도 hooks·settings·agents 는 막는다).
#   공용 배치의 런타임은 프로젝트 밖에 있다 — 프로젝트 쪽 하네스 파일인 .claude/feature(설정)와 두 스킬의 위임 파일 디렉터리를 막는다.
_doc_gap_ext_harness_path() { # path → 0 이면 하네스 게이트·VCS 영역
  local p="$1" work_rel origin r skill_rels=""
  work_rel="${WORK_DIR#"$PROJECT_ROOT"/}"
  case "$p" in
    "$work_rel"|"$work_rel"/*|.git|.git/*|.codex|.codex/*|.claude/hooks|.claude/hooks/*|.claude/settings.json|.claude/settings.local.json|.claude/agents|.claude/agents/*|.claude/ALLOW_*) return 0;;
  esac
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then
    case "$p" in
      .claude/feature|.claude/feature/*|.claude/skills/feature|.claude/skills/feature/*|.claude/skills/feature-patch|.claude/skills/feature-patch/*) return 0;;
    esac
    return 1
  fi
  origin="${FEATURE_ORIGIN_ROOT:-$(cd "${FEATURE_SKILL_DIR:-/nonexistent}/../../.." 2>/dev/null && pwd)}"
  for r in "${origin:-}" "$PROJECT_ROOT"; do
    [ -n "$r" ] || continue
    case "${FEATURE_SKILL_DIR:-}" in "$r"/*) skill_rels="$skill_rels${FEATURE_SKILL_DIR#"$r"/}"$'\n';; esac
  done
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$p" in "$r"|"$r"/*) return 0;; esac
  done <<< "$skill_rels"
  return 1
}
# 검사 정책 입력인가: UNIT_CHECK_POLICY_PATHS 의 선언(그 경로 자체·그 아래), 또는 검사·테스트 명령 문자열이 그 경로를 가리킨다.
#   명령 문자열: TEST/LINT/FAST_CHECK/UNIT_CHECK/RISK_VERIFY 명령 + **모든 unit 의 targeted_test**(lock·원본 manifest — 범위 확장은 scope.files 만 바꾸므로
#   부분 적용 중에도 같다). 워커가 자기 unit 이든 다른 unit 이든 그 unit 을 검증하는 스크립트를 고칠 수 있게 되면 안 된다.
#   명령은 실행·eval 하지 않고 문자열로만 본다(정적 판정). 따옴표·역슬래시를 떼고 중복 "/"·"/./"·"<세그먼트>/../" 를 접은 뒤, 경로가 단어 경계
#   (시작·공백·= : , ; | & ( ) < > ` { }) 뒤에 — 선행 "./" 나 저장소 루트 절대경로(PROJECT_ROOT·그 물리 경로)를 붙여도 — 나오거나, 동적 루트($VAR/ ${VAR}/ $(…)/) 바로 뒤에 나오고,
#   그 뒤가 경계(끝·공백·; | & ( ) < > ` , : })이면 정책 입력이다. 넓게 잡는 쪽(확장 거부)으로 틀린다 — 접미가 같은 다른 경로(src/tools/x)·확장자만 다른 이름은 아니다.
#   명령이 정책 파일을 간접으로 읽거나(스크립트 안의 설정·패키지 스크립트) 경로를 계산하면 문자열로는 알 수 없다 — 그런 파일은 UNIT_CHECK_POLICY_PATHS 에 선언해 막는다
#   (Unit 정적 검사를 쓰지 않으면 그 선언으로 재검증·사전 검사가 늘지는 않는다 — 다만 설정값은 native 요청의 검사 입력 지문에 들어가므로 요청 대기 중에 바꾸면 그 요청이 낡는다).
#   반환: 0 정책 입력 / 1 아님 / 2 판정 실패(호출자는 진행하지 않는다).
_doc_gap_ext_policy_path() { # path → 0 이면 정책 입력
  ( set -f
    for tok in ${UNIT_CHECK_POLICY_PATHS:-}; do
      t="${tok#./}"; while [ "${t%/}" != "$t" ]; do t="${t%/}"; done
      [ -n "$t" ] || continue
      case "$1" in "$t"|"$t"/*) exit 0;; esac
    done
    exit 1 ) && return 0
  local proot out tts='[]' f a
  proot="$(cd "$PROJECT_ROOT" 2>/dev/null && pwd -P)" || proot=""
  for f in "$UNITS_MANIFEST_LOCK" "$UNITS_MANIFEST_FILE"; do
    [ -f "$f" ] || continue
    a="$(jq -c '[.units[]? | .targeted_test.argv? | select(type == "array") | join(" ")]' "$f" 2>/dev/null)" || return 2
    tts="$(jq -nc --argjson a "$tts" --argjson b "$a" '$a + $b | unique')" || return 2
  done
  out="$(jq -rn --arg p "$1" --arg r1 "${PROJECT_ROOT%/}" --arg r2 "${proot%/}" --argjson tts "$tts" \
    --arg c1 "${TEST_CMD:-}" --arg c2 "${LINT_CMD:-}" --arg c3 "${FAST_CHECK_CMD:-}" --arg c4 "${UNIT_CHECK_CMD:-}" --arg c5 "${RISK_VERIFY_CMD:-}" '
    def esc: gsub("(?<c>[.\\[\\]{}()*+?^$|\\\\/])"; "\\\(.c)");
    def seg_up: "(?<pre>^|[\\s/=:,;|&()<>`{}])(?!\\.\\.(?:/|$))[^/\\s=:,;|&()<>`{}]+/\\.\\./";
    def norm: gsub("[\"'"'"'\\\\]"; "") | gsub("/{2,}"; "/")
      | until(test("/\\./") | not; gsub("/\\./"; "/"))
      | until(test(seg_up) | not; sub(seg_up; "\(.pre)"));
    ([$r1, $r2] | map(select(. != "") | esc + "/") | unique | join("|")) as $roots
    | ($p | esc) as $pe
    | "($|[\\s;|&()<>`,:}])" as $after
    | ("(^|[\\s=:,;|&()<>`{}])((\\./)+" + (if $roots == "" then "" else "|" + $roots end) + ")?" + $pe + $after) as $plain
    | ("(\\$[A-Za-z_][A-Za-z0-9_]*|\\}|\\))/" + $pe + $after) as $dyn
    | any($c1, $c2, $c3, $c4, $c5, $tts[]; norm | (test($plain) or test($dyn)))' 2>/dev/null)" || return 2
  case "$out" in true) return 0;; false) return 1;; *) return 2;; esac
}
# 추가 경로 하나의 설정·환경 의존 판정(하네스 게이트·VCS 영역 / conventions 파일 / 요구 출처 파일 / 검사 정책 입력 / 디렉터리 / gitignore) → 사유(막을 경로가 아니면 빈 출력).
#   manifest 의 진행 상태(부분 적용)와 무관하다 — 최초 검증과 중단 복구(APPLYING)·APPLIED 재개가 같은 판정을 쓴다(그 사이 설정·.gitignore·.git/info/exclude 가 바뀔 수 있다).
#   반환 1 = 판정 실패 — 그때 stdout 은 실패 사유다(호출자가 detail 에 싣는다). git check-ignore 는 0 = 무시됨(거부), 1 = 무시 안 됨(진행), 그 밖(심볼릭 링크 아래 경로 등)은 판정 실패다.
_doc_gap_ext_protected_why() { # path
  local conv_rel prc=0 err sources
  conv_rel="${CONVENTIONS_FILE:-}"; conv_rel="${conv_rel#"$PROJECT_ROOT"/}"
  if _doc_gap_ext_harness_path "$1"; then printf '%s' "하네스 게이트·VCS 영역(WORK_DIR·.git·.codex·.claude 의 hooks/settings/agents/ALLOW_*·실행 중인 스킬)"; return 0; fi
  if [ -n "$conv_rel" ] && [ "$1" = "$conv_rel" ]; then printf '%s' "conventions 파일(합의·계약 입력)"; return 0; fi
  sources="$(jq -r --arg p "$1" '[.request.sources[] | select(.path == $p) | .id] | join(", ")' "$CONTRACT_FILE" 2>/dev/null)" || { printf '%s' "요구 출처 판정 실패($1) — $CONTRACT_FILE 을 읽을 수 없다"; return 1; }
  if [ -n "$sources" ]; then printf '%s' "이 계약의 요구 출처($sources) — 고치면 설계·구현 합의가 무효가 된다. 요구를 이 피처가 바꾸지 않는 별도 문서에 두거나 finalize 뒤에 고친다"; return 0; fi
  _doc_gap_ext_policy_path "$1" || prc=$?
  case "$prc" in
    0) printf '%s' "검사 정책 입력(검사·테스트 명령·unit targeted_test 가 가리키는 파일 — 따옴표·./·저장소 루트·\$변수/ 표기 포함 — 또는 UNIT_CHECK_POLICY_PATHS) — 규칙 완화 여부를 러너가 판정할 수 없다"; return 0;;
    1) ;;
    *) printf '%s' "검사 정책 입력 판정 실패($1)"; return 1;;
  esac
  if [ -d "$PROJECT_ROOT/$1" ]; then printf '%s' "디렉터리"; return 0; fi
  prc=0; err="$(git -C "$PROJECT_ROOT" check-ignore -q -- "$1" 2>&1 >/dev/null)" || prc=$?
  case "$prc" in
    0) printf '%s' "gitignore 된 경로(작업 트리 스냅샷·범위 검사·리뷰·finalize 에 보이지 않는다)";;
    1) ;;
    *) printf '%s' "git check-ignore 실패(exit $prc, $1): $(printf '%s' "${err:-출력 없음}" | tr '\n' ' ') — 무시 여부를 확인할 수 없다"; return 1;;
  esac
}
# unit_files 전체의 보호 판정 → "unit_files[<unit>] <경로> — <사유>" 를 ' ; ' 로 이은 한 줄(없으면 빈 출력). 반환 1 = 판정 실패.
_doc_gap_ext_protected_reasons() { # unit_files-json
  local key p why out=""
  while IFS=$'\t' read -r key p; do
    [ -n "$p" ] || continue
    why="$(_doc_gap_ext_protected_why "$p")" || { printf '%s' "$why"; return 1; }
    [ -z "$why" ] || out="$out ; unit_files[$key] $p — $why"
  done < <(jq -r 'to_entries[] | .key as $k | .value[] | "\($k)\t\(.)"' <<< "$1")
  printf '%s' "${out# ; }"
}
# tree 안의 경로 하나의 entry → "<mode> <type> <object>"(없으면 빈 출력). 경로 이름은 -z 로 받는다(core.quotePath 로 따옴표가 붙지 않게).
_doc_gap_tree_entry() { # tree path
  local out
  out="$(git -C "$PROJECT_ROOT" --literal-pathspecs ls-tree -z "$1" -- "$2" | tr '\0' '\n')" || return 1
  P="$2" awk -F'\t' '$2 == ENVIRON["P"] { print $1; exit }' <<< "$out"
}
# unit 에 진행 흔적이 있는가(워커 호출·결과·완료·계약 스냅샷 중 하나라도).
_doc_gap_ext_unit_progressed() { # unit-id
  local d="$WORK_DIR/units/$1"
  [ -f "$d/done.json" ] || [ -f "$d/worker-before.tree" ] || [ -f "$d/worker-result.json" ] || [ -f "$d/before.tree" ] || [ -d "$d/contract" ]
}
# 요청과 같은 승인 목록의 표기(안내용): 답 USER_DECISION 의 scope_extension 값 [{"unit":…,"paths":[…]}] — 요청의 순서 그대로
_doc_gap_ext_token_for() { # request-path
  jq -c '[.unit_files | to_entries[] | {unit:.key, paths:.value}]' "$1"
}
_doc_gap_question_text() { # gap-key → 체크포인트의 질문(공백 정규화)
  jq -r --arg t "$1" '[.gaps[] | select(.tag == $t) | .question][0] // ""' "$DOC_GAP_RESUME" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}
_doc_gap_question_bound() { # gap-key 답-레코드 → 0 이면 그 레코드의 question 이 gap 의 질문 문구를 담는다(공백 차이 무시)
  local q; q="$(_doc_gap_question_text "$1")" || return 1
  [ -n "$q" ] && jq -e --arg q "$q" '.question | gsub("\\s+"; " ") | contains($q)' <<< "$2" >/dev/null
}
# 범위 확장의 근거인 답 레코드 검사(상태 변경 없음) → 위반 사유 한 줄(없으면 빈 출력). 반환 1 = 실행 실패.
#   대상은 doc_gap_answer_line 이 고르는 그 gap 의 마지막 답 레코드 하나다(그보다 앞의 레코드가 맞아도 인정하지 않는다 — 다른 경로가 보는 답과 같은 레코드여야 한다).
#   ① question 에 gap 의 질문 문구(공백 차이 무시) ② scope_extension 이 있다 ③ 그 목록 = 요청 unit_files(unit 집합·unit 별 경로 집합이 같다 — 순서 무시, 같은 unit 이 둘 이상이면 형식 위반)
#   답의 비어 있음·플레이스홀더는 doc_gap_answer_line 이 이미 거른다. 이 검사는 종전 답 인정 규칙을 바꾸지 않는다 — 범위 확장(파일 쓰기 범위가 넓어지는 결정)에만 더 엄격하다.
_doc_gap_ext_decision_violation() { # request-path
  local tag line cmp want
  tag="$(jq -r '.gap_tag' "$1")" || return 1
  want="$(_doc_gap_ext_token_for "$1")" || return 1
  line="$(doc_gap_answer_line "$tag")"
  [ -n "$line" ] || { printf '%s' "gap $tag 의 사용자 답(원장 USER_DECISION, link.key $tag)이 없다 — 범위 확장은 사용자 결정에 묶인다(답 레코드의 scope_extension 에 사용자가 확인한 목록 $want)"; return 0; }
  _doc_gap_question_bound "$tag" "$line" \
    || { printf '%s' "gap $tag 의 마지막 답 레코드($(jq -r '.id' <<< "$line"))의 question 이 gap 의 질문('$(_doc_gap_question_text "$tag")')을 담지 않는다 — 그 질문으로 사용자에게 확인받은 답이 아니다. 같은 답을 --record-decision 으로 다시 기록한다(replaces 에 그 id — 질문은 러너가 채운다)"; return 0; }
  cmp="$(jq -r --slurpfile r "$1" '
    if (.scope_extension | type) != "array" then "답 레코드에 scope_extension 이 없음"
    elif (.scope_extension | map(.unit) | (unique | length) != length) then "같은 unit 이 둘 이상"
    elif (.scope_extension | map({key:.unit, value:(.paths | unique)}) | from_entries) == ($r[0].unit_files | map_values(unique)) then ""
    else "다름" end' <<< "$line")" || return 1
  [ -z "$cmp" ] || printf '%s' "gap $tag 의 답 레코드의 scope_extension($(jq -c '.scope_extension // null' <<< "$line"))이 요청 unit_files 와 다르다($cmp) — 사용자에게 확인받은 목록과 요청이 같아야 한다. 요청과 같은 목록: $want"
}
# 확장 적용 뒤의 manifest 지문(_doc_gap_manifests_hash 와 같은 스트림 — 실제 경로 + 내용 — 에서 두 manifest 원본 자리만 확장 결과로 바꾼다). 파일은 쓰지 않는다.
_doc_gap_ext_expected_frozen_hash() { # unit_files-json
  local units scope
  units="$(_doc_gap_ext_transform "$UNITS_MANIFEST_FILE" "$1"; printf x)" && scope="$(_doc_gap_ext_transform "$FEATURE_SCOPE_FILE" "$1"; printf x)" || return 1
  { printf '%s\0%s\0' "$WORK_DIR/implementation-units.json" "${units%x}"; printf '%s\0%s\0' "$WORK_DIR/feature-scope.json" "${scope%x}"; } | sha256_stdin
}
# 요청 검증(상태 변경 없음). 사유는 DOC_GAP_EXT_DETAIL(' ; ' 로 연결). 반환: 0 유효 / 2 무효 / 3 외부 변경(무효 사유가 하나도 없을 때만) / 1 실행 실패.
_doc_gap_ext_validate() { # request-path
  local req="$1" gap_unit bad="" foreign="" ids id p why base_tree src_tree conv_rel after=0 key b s prc dv
  DOC_GAP_EXT_DETAIL=""
  gap_unit="$(doc_gap_field '.unit_id // ""')"
  if [ "$(doc_gap_field '.origin // ""')" != worker ] || [ -z "$gap_unit" ]; then
    DOC_GAP_EXT_DETAIL="범위 확장은 unit 워커 gap(origin worker + unit_id)에만 적용된다 — 이 체크포인트는 origin $(doc_gap_field '.origin // "?"')${gap_unit:+, unit $gap_unit}$( [ -n "$gap_unit" ] || printf ', unit 없음(리뷰·review-gap·verify 의 gap)'). 그 경로의 범위 변경은 종전대로 impl 재합의다"
    return 2
  fi
  bad="$(jq -r --argjson v "$DOC_GAP_SCOPE_EXT_VERSION" --slurpfile c "$DOC_GAP_RESUME" "$JQ_PATH_DEFS"'
    $c[0] as $c | . as $r
    | if type != "object" then "요청이 JSON 객체가 아님"
      else [ (if .version != $v then "version 은 \($v) 이어야 한다" else empty end),
             ((keys - ["version","gap_tag","gap_impl_fingerprint","unit_files"]) | select(length > 0) | "알 수 없는 필드(\(join(",")))"),
             (if (.gap_tag | type) != "string" or (([$c.gaps[].tag] | index($r.gap_tag)) == null) then "gap_tag 가 이 체크포인트의 gap tag(\([$c.gaps[].tag] | join(", "))) 중 하나가 아님" else empty end),
             (if .gap_impl_fingerprint != $c.gap_impl_fingerprint then "gap_impl_fingerprint 가 이 체크포인트의 값(\($c.gap_impl_fingerprint))과 다름 — 다른(이전) gap 을 보고 쓴 요청이다" else empty end),
             (if (.unit_files | type) != "object" or (.unit_files | length) == 0 then "unit_files 는 비어 있지 않은 {\"<unit id>\":[경로…]} 객체여야 한다"
              else (.unit_files | to_entries[]
                | if (.value | type) != "array" or (.value | length) == 0 then "unit_files[\(.key)] 는 비어 있지 않은 경로 배열이어야 한다"
                  elif any(.value[]; (type == "string" and plain_file_path) | not) then "unit_files[\(.key)] 에 저장소 상대 파일 경로가 아닌 값이 있다(절대경로·..·선행 ./·glob·빈 값 금지): \([.value[] | select((type == "string" and plain_file_path) | not) | tojson] | join(", "))"
                  elif (.value | unique | length) != (.value | length) then "unit_files[\(.key)] 에 중복 경로"
                  elif any(.value[]; explode | any(.[]; . < 32 or . == 127)) then "unit_files[\(.key)] 에 제어 문자(탭·줄바꿈 등)가 든 경로 — tree entry 대조·승인 목록 표기를 확정할 수 없다: \([.value[] | select(explode | any(.[]; . < 32 or . == 127)) | tojson] | join(", "))"
                  elif any(.value[]; test("[,;\\[\\]\\n]") or test("^\\s|\\s$")) then "unit_files[\(.key)] 에 답 줄의 승인 목록([scope-ext=…])으로 적을 수 없는 경로(, ; [ ] 줄바꿈·앞뒤 공백): \([.value[] | select(test("[,;\\[\\]\\n]") or test("^\\s|\\s$")) | tojson] | join(", "))"
                  elif (.key | test("[:;,\\[\\]\\s]")) then "unit_files 의 unit id \(.key | tojson) 에 답 줄의 승인 목록으로 적을 수 없는 문자(: ; , [ ] 공백)"
                  else empty end)
              end) ] | join(" ; ")
      end' "$req" 2>/dev/null)" || bad="요청 JSON 파싱 실패"
  [ -z "$bad" ] || { DOC_GAP_EXT_DETAIL="$bad"; return 2; }
  # 기준 상태: lock 이 있고 원본과 같으며, manifest 가 gap 기록 시점 그대로다(사람이 고친 manifest 를 확장으로 받지 않는다)
  if [ ! -f "$FEATURE_SCOPE_LOCK" ] || [ ! -f "$UNITS_MANIFEST_LOCK" ]; then DOC_GAP_EXT_DETAIL="워커 진입 lock(feature-scope.lock.json·implementation-units.lock.json)이 없다 — 확장의 기준이 없다"; return 2; fi
  if ! cmp -s "$FEATURE_SCOPE_FILE" "$FEATURE_SCOPE_LOCK" || ! cmp -s "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; then
    DOC_GAP_EXT_DETAIL="feature-scope.json·implementation-units.json 이 lock 과 다르다 — manifest 는 손으로 고치지 않는다(러너가 요청 파일로만 확장한다). 원본을 lock 과 같게 되돌린 뒤 재실행"; return 2
  fi
  [ "$(_doc_gap_manifests_hash)" = "$(doc_gap_field '.manifests_hash')" ] \
    || { DOC_GAP_EXT_DETAIL="implementation-units.json·feature-scope.json 이 gap 기록 시점과 다르다 — 범위 확장은 경로 추가만이고 러너가 쓴다. 그 파일을 gap 시점으로 되돌린 뒤 재실행"; return 2; }
  base_tree="$(read_worker_baseline_tree)" || return 1
  [ -n "$base_tree" ] || { DOC_GAP_EXT_DETAIL="워커 기준선(worker-baseline.tree)이 없다 — 추가 경로의 외부 변경 여부를 판정할 수 없다"; return 2; }
  src_tree="$(doc_gap_field '.source_tree // ""')"
  git cat-file -e "$src_tree^{tree}" 2>/dev/null || { DOC_GAP_EXT_DETAIL="체크포인트의 source tree($src_tree)를 읽을 수 없다"; return 2; }
  ids="$(unit_ids)" || return 1
  bad=""
  jq -e --arg u "$gap_unit" '.unit_files | has($u)' "$req" >/dev/null || bad="$bad ; unit_files 에 gap unit($gap_unit) 이 없다 — 확장은 이 gap 의 unit 에 묶인다"
  ! unit_done_valid "$gap_unit" || bad="$bad ; gap unit $gap_unit 이 이미 완료 체크포인트를 가진다"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    printf '%s\n' "$ids" | grep -qxF -- "$key" || { bad="$bad ; unit $key 는 구현 단위 manifest 에 없다"; continue; }
    if [ "$key" != "$gap_unit" ]; then
      after=0; for id in $ids; do [ "$id" != "$gap_unit" ] || after=1; [ "$id" != "$key" ] || break; done
      [ "$after" -eq 1 ] || { bad="$bad ; unit $key 는 gap unit($gap_unit) 앞의 unit 이다 — 완료된 unit 의 계약은 이 경로에서 바꾸지 않는다"; continue; }
      ! _doc_gap_ext_unit_progressed "$key" || { bad="$bad ; unit $key 는 이미 진행 흔적(units/$key/)이 있다 — gap unit 과 진행 흔적 없는 뒤 unit 만 확장할 수 있다"; continue; }
    fi
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      why=""
      if jq -e --arg id "$key" --arg p "$p" '.units[] | select(.id==$id) | .scope.files | index($p) != null' "$UNITS_MANIFEST_LOCK" >/dev/null 2>&1; then why="이미 unit $key 의 scope 에 있다"
      else
        # 하네스 게이트·conventions·검사 정책 입력·디렉터리·gitignore — 재개 경로(doc_gap_scope_extension_apply)도 같은 판정을 다시 본다
        why="$(_doc_gap_ext_protected_why "$p")" || { DOC_GAP_EXT_DETAIL="경로 판정 실패 — ${why:-$p} — 확장을 적용하지 않았다"; return 1; }
      fi
      if [ -n "$why" ]; then bad="$bad ; unit_files[$key] $p — $why"; continue; fi
      # 이 피처가 이미 소유한 경로(전체 files 에 있음 · 피처가 만든 new_file_roots 아래 파일)는 앞 unit 의 정상 변경일 수 있다 — 외부 변경 판정 대상이 아니다
      if path_in_exact_feature_files "$p" || { path_in_new_file_roots "$p" && ! path_owned_by_baseline "$base_tree" "$p"; }; then continue; fi
      # blob 해시만이 아니라 tree entry 전체(mode·type·object)를 본다 — 내용이 같고 실행 권한·심볼릭 링크 여부만 바뀐 것도 외부 변경이다
      b="$(_doc_gap_tree_entry "$base_tree" "$p")" || return 1; s="$(_doc_gap_tree_entry "$src_tree" "$p")" || return 1
      [ "$b" = "$s" ] || foreign="$foreign ; $p (워커 기준선 ${b:-없음} → gap 시점 ${s:-없음})"
    done < <(jq -r --arg k "$key" '.unit_files[$k][]' "$req")
  done < <(jq -r '.unit_files | keys_unsorted[]' "$req")
  # 승인 결속: 그 gap 의 답 줄이 실제 질문에 대한 실제 결정이고, 사용자가 확인한 파일 목록이 요청과 같다(경로 사유와 함께 모아 낸다)
  dv="$(_doc_gap_ext_decision_violation "$req")" || return 1
  [ -z "$dv" ] || bad="$bad ; $dv"
  if [ -n "$bad" ]; then DOC_GAP_EXT_DETAIL="${bad# ; }"; return 2; fi
  if [ -n "$foreign" ]; then DOC_GAP_EXT_DETAIL="${foreign# ; }"; return 3; fi
  return 0
}
# journal: 네 manifest 의 적용 전/후 해시, 요청·답 레코드 해시, 정본 sha, 적용 뒤 예상 manifest 지문(approved_frozen_hash)을 먼저 체크포인트에 쓴다(state APPLYING).
#   파일은 아직 바꾸지 않는다. 승인 지문은 여기서 한 번만 정한다 — 재개(_doc_gap_ext_roll_forward)는 이 값과 대조만 한다.
_doc_gap_ext_journal() { # request-sha
  local uf tag f base target arr='[]' impl_sha want_fz
  uf="$(jq -c '.unit_files' "$DOC_GAP_SCOPE_EXT_FILE")" || return 1
  tag="$(jq -r '.gap_tag' "$DOC_GAP_SCOPE_EXT_FILE")" || return 1
  while IFS= read -r f; do
    base="$(_doc_gap_file_sha "$f")" || return 1
    target="$(_doc_gap_ext_transform "$f" "$uf" | sha256_stdin)" || return 1
    arr="$(jq -c --arg p "$f" --arg b "$base" --arg t "$target" '. + [{path:$p, base_sha256:$b, approved_sha256:$t}]' <<< "$arr")" || return 1
  done < <(_doc_gap_ext_manifests)
  impl_sha="$(_doc_gap_file_sha "$CONTRACT_FILE")" || return 1
  want_fz="$(_doc_gap_ext_expected_frozen_hash "$uf")" || return 1
  [ -n "$want_fz" ] || return 1
  jq --argjson uf "$uf" --arg tag "$tag" --arg unit "$(doc_gap_field '.unit_id')" --arg req "$1" --arg dec "$(_doc_gap_answer_sha "$tag")" \
     --argjson m "$arr" --arg bfz "$(doc_gap_field '.manifests_hash')" --arg impl "$impl_sha" --arg afz "$want_fz" --arg now "$(date '+%FT%T%z')" \
     '.scope_extension={version:2, state:"APPLYING", gap_tag:$tag, unit_id:$unit, unit_files:$uf, added_files:([$uf[]] | add | unique),
        request_sha256:$req, decision_sha256:$dec, base_frozen_hash:$bfz, contract_sha256:$impl, approved_frozen_hash:$afz, manifests:$m, recorded_at:$now} | .updated_at=$now' \
     "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# APPLYING → APPLIED: 먼저 정본이 journal 때 그대로인지 보고(아니면 아무것도 쓰지 않고 2), 파일마다 적용 후 해시면 건너뛰고,
#   적용 전 해시면 다시 계산한 결과(적용 후 해시와 같아야 한다)로 tmp+mv, 그 밖이면 멈춘다(2). 끝에 지금 manifest 지문이 journal 의 approved_frozen_hash 와 같을 때만
#   APPLIED 로 표시한다 — 지금 상태로 새 승인 지문을 만들지 않는다.
_doc_gap_ext_roll_forward() {
  local uf n i f base target cur tmp want_impl want_fz
  uf="$(jq -c '.scope_extension.unit_files' "$DOC_GAP_RESUME")" || return 4
  n="$(jq '.scope_extension.manifests | length' "$DOC_GAP_RESUME")" || return 4
  [ "$n" -eq 4 ] || { DOC_GAP_EXT_DETAIL="scope_extension.manifests 기록이 온전하지 않다(항목 $n 개)"; return 2; }
  want_impl="$(doc_gap_field '.scope_extension.contract_sha256 // ""')" || return 4
  want_fz="$(doc_gap_field '.scope_extension.approved_frozen_hash // ""')" || return 4
  [ -n "$want_impl" ] && [ -n "$want_fz" ] \
    || { DOC_GAP_EXT_DETAIL="scope_extension 기록(APPLYING)에 정본 sha·예상 승인 지문이 없다 — 온전하지 않은 기록에 승인 지문을 새로 만들지 않는다. 체크포인트를 손으로 고치지 않는다 — 확장을 버리려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  [ "$(_doc_gap_file_sha "$CONTRACT_FILE")" = "$want_impl" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장을 기록(APPLYING)한 뒤 계약 정본이 바뀌었다 — 이어 적용하지 않는다(manifest 를 쓰지 않았고 새 승인 지문을 만들지 않는다). 정본을 기록 때 내용으로 되돌리고 재실행하거나, 새 구현 제안이면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복 없음"; return 2; }
  for ((i = 0; i < n; i++)); do
    f="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].path' "$DOC_GAP_RESUME")"
    base="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].base_sha256' "$DOC_GAP_RESUME")"
    target="$(jq -r --argjson i "$i" '.scope_extension.manifests[$i].approved_sha256' "$DOC_GAP_RESUME")"
    cur="$(_doc_gap_file_sha "$f")" || return 4
    [ "$cur" != "$target" ] || continue
    [ "$cur" = "$base" ] || { DOC_GAP_EXT_DETAIL="범위 확장 적용 도중 $f 가 적용 전(${base:0:12}…)도 적용 후(${target:0:12}…)도 아닌 내용(${cur:0:12}…)이 됐다 — 이어 쓰지 않는다(자동 원복 없음). 누가 바꿨는지 확인한 뒤 그 파일을 기록된 적용 전 또는 적용 후 내용으로 되돌리고 재실행하거나, 확장을 버리려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
    tmp="$f.scope-ext.tmp"
    _doc_gap_ext_transform "$f" "$uf" > "$tmp" || { rm -f "$tmp"; return 4; }
    [ "$(_doc_gap_file_sha "$tmp")" = "$target" ] || { rm -f "$tmp"; DOC_GAP_EXT_DETAIL="$f 의 확장 결과가 기록된 적용 후 해시와 다르다(같은 입력의 결정적 변환이어야 한다) — 쓰지 않았다"; return 4; }
    mv "$tmp" "$f" || return 4
  done
  [ "$(_doc_gap_manifests_hash)" = "$want_fz" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장 적용 뒤 implementation-units.json·feature-scope.json 의 지문이 journal 에 기록된 예상 승인 지문과 다르다 — APPLIED 로 표시하지 않았다(새 승인 지문 없음). 적용 도중 그 파일을 바꿨는지 확인한 뒤 기록 때 내용으로 되돌리고 재실행"; return 2; }
  jq --arg now "$(date '+%FT%T%z')" '.scope_extension += {state:"APPLIED", applied_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME" || return 4
}
# manifest 를 고치기 전의 공통 전제 — 이 뒤의 해결 범위 검사(doc_gap_accept_precheck)가 멈출 상태라면 manifest·lock 을 먼저 바꾸지 않는다:
#   밑바탕 합의 유효 · 원장의 gap 시점까지 줄 그대로(append-only) · 승계된 확장 사슬 온전.
# 반환: 0 / 2 무효(DOC_GAP_EXT_DETAIL) / 4 밑바탕 무효(종전 precheck 와 같이 러너가 ENV_ERROR 로 멈춘다).
_doc_gap_ext_preconditions() {
  doc_gap_base_consensus_valid || { DOC_GAP_EXT_DETAIL="doc-gap-resume.json 의 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED)이 유효하지 않다 — 범위 확장을 적용하지 않았다(체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다)"; return 4; }
  _doc_gap_journal_prefix_ok \
    || { DOC_GAP_EXT_DETAIL="원장의 기존 줄(gap 기록 시점까지의 $(doc_gap_field '.journal_lines') 줄)이 수정·삭제됐다 — 해결 범위 밖 변경이라 범위 확장을 적용하지 않았다. 그 줄을 gap 시점 내용으로 되돌린 뒤 재실행"; return 2; }
  _doc_gap_ext_chain_ok || { DOC_GAP_EXT_DETAIL="승계된 범위 확장 기록(prior_scope_extensions)의 사슬이 이 체크포인트의 frozen 기준과 맞지 않는다 — 체크포인트를 손으로 고치지 않는다"; return 2; }
}
# WAITING_USER(답·approach 동기화·source tree 확인 뒤, 해결 범위 검사 전)에서 부른다.
# 반환: 0 적용됨(이번에 적용했거나 이미 APPLIED) / 1 요청 없음(아무것도 하지 않음) / 2 무효 / 3 외부 변경 / 4 기록·적용 실패·밑바탕 무효. 사유는 DOC_GAP_EXT_DETAIL.
doc_gap_scope_extension_apply() {
  local st req_sha="" rc=0
  DOC_GAP_EXT_DETAIL=""
  st="$(doc_gap_field '.scope_extension.state // ""')" || return 4
  if [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then req_sha="$(sha256_stdin < "$DOC_GAP_SCOPE_EXT_FILE")" || return 4; fi
  case "$st" in
    "")
      [ -n "$req_sha" ] || return 1
      _doc_gap_ext_preconditions || return $?
      _doc_gap_ext_validate "$DOC_GAP_SCOPE_EXT_FILE" || { rc=$?; [ "$rc" -ne 1 ] || rc=4; return "$rc"; }
      _doc_gap_ext_journal "$req_sha" || return 4;;
    APPLYING|APPLIED)
      if [ -n "$req_sha" ] && [ "$req_sha" != "$(doc_gap_field '.scope_extension.request_sha256 // ""')" ]; then
        DOC_GAP_EXT_DETAIL="이 체크포인트의 범위 확장은 이미 기록됐다($st, $(doc_gap_field '.scope_extension.gap_tag')) — 내용이 다른 새 요청($DOC_GAP_SCOPE_EXT_FILE)은 받지 않는다(한 체크포인트의 확장은 한 번). 그 요청 파일을 치우고 재실행하거나, 파일을 더 넣어야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"
        return 2
      fi;;
    *) DOC_GAP_EXT_DETAIL="알 수 없는 scope_extension.state: $st"; return 2;;
  esac
  # 승인 결속: 그 gap 의 답 줄이 기록 때와 같아야 한다(승인 뒤 결정이 바뀌었으면 그 확장은 다른 결정의 것이다)
  [ "$(_doc_gap_answer_sha "$(doc_gap_field '.scope_extension.gap_tag')")" = "$(doc_gap_field '.scope_extension.decision_sha256')" ] \
    || { DOC_GAP_EXT_DETAIL="범위 확장을 기록한 뒤 gap $(doc_gap_field '.scope_extension.gap_tag') 의 답(원장의 마지막 답 USER_DECISION)이 바뀌었다 — 승인된 결정이 아니다. 기록 뒤 붙인 답을 확인하고, 결정을 바꾸려면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  # 경로 판정 재확인: 기록(APPLYING)·적용(APPLIED) 뒤 설정(검사 명령·targeted test·UNIT_CHECK_POLICY_PATHS·conventions·실행 중인 스킬)이나
  # 무시 규칙(.gitignore·.git/info/exclude)·디렉터리 여부가 바뀌어 추가 경로를 막아야 하면 이어 적용·요청 소비·수리를 하지 않는다 —
  # 최초 검증 때의 판정을 재개에 그대로 쓰지 않는다(manifest 부분 적용 상태에서도 같은 판정). 판정 자체가 실패하면(check-ignore 오류) 멈춘다(4).
  local pr
  pr="$(_doc_gap_ext_protected_reasons "$(doc_gap_field '.scope_extension.unit_files | tojson')")" || { DOC_GAP_EXT_DETAIL="범위 확장 재개 전 경로 판정 실패 — ${pr:-사유 없음}"; return 4; }
  [ -z "$pr" ] || { DOC_GAP_EXT_DETAIL="범위 확장을 기록($(doc_gap_field '.scope_extension.state'))한 뒤 다시 본 보호 판정에서 추가 경로가 막힌다 — $pr. 이어 적용·요청 소비·수리를 하지 않았다(manifest 는 지금 상태 그대로, 자동 원복 없음). 설정·무시 규칙(.gitignore·.git/info/exclude)을 기록 때로 되돌리고 재실행하거나, 그 파일을 범위에 둘 수 없으면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의)"; return 2; }
  if [ "$(doc_gap_field '.scope_extension.state')" != APPLIED ]; then _doc_gap_ext_preconditions || return $?; _doc_gap_ext_roll_forward || return $?; fi
  if [ -n "$req_sha" ]; then mv "$DOC_GAP_SCOPE_EXT_FILE" "$WORK_DIR/doc-gap-scope-extension.used.$(date '+%Y%m%d-%H%M%S').json" || return 4; fi
  return 0
}
# 승계된 확장 기록의 사슬: 전부 APPLIED, [i].approved_frozen_hash == [i+1].base_frozen_hash, 마지막 approved == 이 체크포인트의 manifests_hash. 기록이 없으면 통과.
#   두 지문이 다르면 그 사이에 사용자가 승인한 계약 변경의 lock 재확정(RELOCK_PROJECTION)이 있을 때만 잇는다 — 러너가 그 적용 때 남긴
#   contract-change/applied/<계획 ID>/manifests-rebase.json 의 {before, after}(적용 전 manifest 지문 → 다음 워커 진입이 확정한 manifest 지문)를 따라
#   앞 지문에서 뒤 지문에 닿아야 한다(연달아 승인한 재확정은 기록을 차례로 건넌다). 기록의 계획 ID 는 적용 완료 기록(applied.jsonl)에 있어야 하고,
#   before == after 인 기록은 쓰지 않는다(순환은 방문한 지문 집합으로 끊는다). 과거 지문은 덮어쓰지 않는다.
_doc_gap_manifest_rebases() { # → [{plan_id, before, after}] (적용 완료 기록에 있고 after 가 채워진 것)
  local dir="$WORK_DIR/contract-change" f ids out
  ids="$(jq -r '.plan_id' "$dir/applied.jsonl" 2>/dev/null || true)"
  # 러너는 pipefail 로 돈다 — 루프의 마지막 검사 실패가 파이프 실패가 되지 않게 if 로 쓰고, 출력은 한 번만 낸다
  out="$(for f in "$dir"/applied/*/manifests-rebase.json; do if [ -f "$f" ]; then cat "$f"; fi; done | jq -cs --arg ids "$ids" \
    '($ids | split("\n")) as $ok | [.[] | select(type == "object" and (.after // "") != "" and ((.plan_id // "") as $p | $ok | index($p) != null))]' 2>/dev/null)" || out='[]'
  printf '%s' "${out:-[]}"
}
_doc_gap_ext_chain_ok() {
  jq -e --argjson rb "$(_doc_gap_manifest_rebases)" '
    ([$rb[] | select(.before != .after)]) as $e
    | def reach($a): reduce range(0; ($e | length) + 1) as $_ ([$a]; . as $s | ($s + [$e[] | .before as $x | select($s | index($x) != null) | .after]) | unique);
      def link($a; $b): $a == $b or (reach($a) | index($b) != null);
    (.prior_scope_extensions // []) as $p
    | if ($p | length) == 0 then true
      else all($p[]; .state == "APPLIED")
        and all(range(0; ($p | length) - 1); link($p[.].approved_frozen_hash; $p[. + 1].base_frozen_hash))
        and link($p[-1].approved_frozen_hash; .manifests_hash) end' "$DOC_GAP_RESUME" >/dev/null 2>&1
}
# 다음 gap 체크포인트로 넘길 확장 기록(JSON 배열): 기존 prior_scope_extensions + 지금 체크포인트의 APPLIED 확장(그 해결 지문·gap tag 와 함께).
_doc_gap_ext_carry_prior() {
  jq -c '(.prior_scope_extensions // []) + (if (.scope_extension.state // "") == "APPLIED"
    then [.scope_extension + {resolved_impl_fingerprint, gap_tags:[.gaps[].tag], origin_unit_id:.unit_id}] else [] end)' "$DOC_GAP_RESUME"
}
# 해결 사슬이 끊긴 체크포인트(SUPERSEDED 등)에서 넘길 확장: 적용 확장 가운데 모든 경로가 지금 feature-scope lock 에 있고, 구현 단위 lock 이 있으면
#   그 경로가 같은 unit 의 scope 에도 그대로 있는 것(lock 이 없으면 없음) — 새 범위에 그대로 귀속된 승인만 넘긴다
_doc_gap_ext_carry_locked() {
  [ -f "$FEATURE_SCOPE_LOCK" ] || { printf '[]'; return 0; }
  local units='null'; [ ! -f "$UNITS_MANIFEST_LOCK" ] || units="$(cat "$UNITS_MANIFEST_LOCK")"
  _doc_gap_ext_carry_prior | jq -c --slurpfile lock "$FEATURE_SCOPE_LOCK" --argjson um "$units" '($lock[0].files // []) as $l
    | [.[] | select(all(.unit_files | to_entries[]; .key as $u | all(.value[]; . as $p | ($l | index($p) != null)
        and ($um == null or any($um.units[]; .id == $u and ((.scope.files // []) | index($p) != null))))))]'
}
# 사용자 안내(중단 사유에 덧붙인다): unit 워커 gap 일 때만 요청 파일 형식과 이 체크포인트의 값을 낸다. 그 밖에는 빈 출력.
doc_gap_scope_extension_hint() {
  [ -f "$DOC_GAP_RESUME" ] && [ "$(doc_gap_field '.origin // ""')" = worker ] && [ -n "$(doc_gap_field '.unit_id // ""')" ] || return 0
  # 확장 요청 때 거부될 경로는 사용자에게 선택지로 내기 전에 알린다
  local p why barred=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    why="$(_doc_gap_ext_protected_why "$p" 2>/dev/null)" || why=""
    [ -z "$why" ] || barred="$barred${barred:+, }$p($why)"
  done < <(jq -r --slurpfile s "$WORK_DIR/units/$(doc_gap_field '.unit_id')/scope.json" '[.gaps[].paths[]?] | unique - $s[0].files | .[]' "$DOC_GAP_RESUME" 2>/dev/null)
  [ -z "$barred" ] || printf ' [범위 확장 불가] 이 gap 의 경로 가운데 %s 는 승인해도 unit scope 에 더할 수 없다 — 범위 확장을 선택지로 내지 않는다. 그 파일의 변경이 꼭 필요하면 사용자가 직접 고치거나, 그 변경을 요구하는 계약 조항을 바꾼다.' "$barred"
  printf ' 결정이 이 unit scope 밖 파일(설정·인접 코드 등)을 요구하면 implementation-units.json·feature-scope.json 을 직접 고치지 않는다 — 사용자에게 추가할 정확한 파일 목록을 확인받아 ① 요청 파일 %s 에 {"version":%s,"gap_tag":"<위 key>","gap_impl_fingerprint":"%s","unit_files":{"%s":["<저장소 상대 경로>"]}} 를 쓰고(진행 흔적 없는 뒤 unit 도 키로 지정 가능) ② 아래 입력의 그 gap 항목에 같은 목록을 "scope_extension":[{"unit":"%s","paths":["<저장소 상대 경로>"]}] 로 더해 --record-decision 으로 기록한 뒤 ③ approach DEC 를 반영하고 재실행한다(러너가 검증·적용 — 파일 추가만, 승인 목록과 요청이 다르면 기록도 적용도 하지 않는다, 검증자·디자이너·impl 재합의 없음). %s' \
    "$DOC_GAP_SCOPE_EXT_FILE" "$DOC_GAP_SCOPE_EXT_VERSION" "$(doc_gap_field '.gap_impl_fingerprint')" "$(doc_gap_field '.unit_id')" "$(doc_gap_field '.unit_id')" "$(decision_record_guide DOC_GAP)"
}
# ---------- 완료 unit 진단 (gap 해결이 낳은 계약 변경이 gap 으로 설명되는가) ----------
# 지금의 $DOC_GAP_RESUME 기준으로 유효하지 않은 완료 unit 과 위치를 확정하지 못한 후보 gap 을 모은다(모델 호출 없음, 상태 변경 없음) → JSON
#   {stale:[{unit, status, global_changed, linked_tags, changed:[{block, approach, tagged, mentions}]} | {unit, status, why}], unresolved:[{tag, key, prior, location, unresolved:[…]}]}
doc_gap_units_diagnosis() {
  local id stale='[]' d st links
  for id in $(unit_ids); do
    if unit_done_valid "$id"; then continue; fi
    st="$(unit_contract_status "$id")"
    if d="$(unit_contract_drift_json "$id" 2>/dev/null)"; then
      d="$(jq -c --arg st "$st" '. + {status:$st}' <<< "$d")" || return 1
    else
      UC_WHY=""; unit_contract_current "$id" >/dev/null 2>&1 || true   # 사유(UC_WHY)는 서브셸 밖에서 다시 받아야 남는다
      d="$(jq -nc --arg id "$id" --arg st "$st" --arg why "${UC_WHY:-기준 계약 스냅샷 또는 완료 체크포인트를 읽을 수 없음}" '{unit:$id, status:$st, why:$why}')" || return 1
    fi
    stale="$(jq -c --argjson d "$d" '. + [$d]' <<< "$stale")" || return 1
  done
  links="$(doc_gap_links)" || return 1
  jq -nc --argjson stale "$stale" --argjson links "$links" '{stale:$stale, unresolved:[$links[] | select((.unresolved | length) > 0) | {tag, key, prior, location, unresolved}]}'
}
# 진단 JSON → 중단 사유(DOC_GAP_PREFLIGHT_KIND)와 보고문(DOC_GAP_PREFLIGHT_DETAIL). 0 = 통과, 2 = 중단.
#   둘째 인자 "repair"(WAITING_USER 의 최초 수리 — doc_gap_repair_preflight): **현재 gap** 의 위치가 미확정이면 유효하지 않은 unit 이 하나도 없어도 중단한다.
#     위치를 모르는 gap 의 해결을 승인하면 그 gap 이 어느 unit 의 것인지 정하지 못한 채 지문이 고정된다 — stale unit 유무와 독립인 조건이다.
#     앞서 해결된 gap(prior_gaps)의 미확정 위치는 이 조건에 넣지 않는다: 이미 승인된 이력이고, 그 해결로 덮이지 않는 unit 은 stale 로 드러난다(정상 재개 호환).
#     인자가 없으면(이미 지문이 고정된 WORKER_PENDING 재검사) 종전대로 유효하지 않은 unit 이 있을 때만 중단한다 — 승인된 체크포인트를 사후에 무효화하지 않는다.
#   DOC_GAP_SCOPE_EXCEEDED       확인 가능한 범위 위반이 하나라도 있다: 전역 입력 변경, 결정(DEC·결속 USER_DECISION)이 아닌 레코드 변경, 어느 gap 의 해결인지 key 없는 결정 변경,
#                                위치가 확정된 gap 인데 그 unit scope 와 연결되지 않는 gap 의 key 만 가진 결정, 기준 스냅샷·완료 체크포인트 무효
#   DOC_GAP_LOCATION_UNRESOLVED  남은 문제가 전부 'gap 위치를 확정할 수 없음'이다(결정이 가진 key 의 gap, 또는 repair 에서 현재 gap) — 범위 위반으로 단정하지 않는다(옛 체크포인트의 자유 문자열 위치)
DOC_GAP_PREFLIGHT_KIND=""; DOC_GAP_PREFLIGHT_DETAIL=""; DOC_GAP_PREFLIGHT_FP=""
doc_gap_diagnosis_classify() { # diagnosis-json [repair]
  local out cur=0
  DOC_GAP_PREFLIGHT_KIND=""; DOC_GAP_PREFLIGHT_DETAIL=""
  out="$(jq -c '
    ([.unresolved[].tag]) as $ut
    | def name: sub("^=== reference: "; "") | sub("^=== "; "") | sub(" ===$"; "");
      def classify: # 변경 블록 하나 → {kind: ok|scope|location, text}
        if (.approach | not) then {kind:"scope", text:("\(.block | name) — 결정(DEC)이 아닌 계약 레코드 변경(gap 해결 범위 밖)")}
        elif .tagged then {kind:"ok", text:("\(.block | name) — 연결된 gap key 있음")}
        elif ([.mentions[] | select(. as $m | $ut | index($m) != null)] | length) > 0 then
          {kind:"location", text:("\(.block | name) — gap key [\([.mentions[] | select(. as $m | $ut | index($m) != null)] | join("] ["))] 를 가졌지만 그 gap 의 위치를 확정할 수 없음")}
        elif (.mentions | length) > 0 then
          {kind:"scope", text:("\(.block | name) — gap key [\(.mentions | join("] ["))] 를 가졌지만 그 gap 의 경로가 이 unit scope 밖")}
        else {kind:"scope", text:("\(.block | name) — 어느 gap 의 해결인지 key(resolved_gap_refs) 없는 변경")} end;
      [.stale[] | if has("changed") then
          ([.changed[] | classify]) as $c
          | {unit, items:$c, extra:([ (if .global_changed then "전역 입력(request·conventions·design·unit 에 묶이지 않은 결정) 변경" else empty end),
                                      (if (.changed | length) == 0 and (.global_changed | not) then "계약은 기준과 같지만 완료 체크포인트(done.json)가 유효하지 않음" else empty end) ]),
             linked:.linked_tags}
          | . + {text:("[\(.unit)] " + (((.items | map(.text)) + .extra) | join(" / ")) + " (이 unit 과 연결된 gap key: " + (if (.linked | length) > 0 then (.linked | map("[" + . + "]") | join(" ")) else "없음" end) + ")")}
        else {unit, items:[], extra:["\(.status): \(.why)"], text:("[\(.unit)] \(.status) — \(.why)")} end] as $units
    | {n:($units | length),
       scope:([$units[] | select((.extra | length) > 0 or any(.items[]; .kind == "scope"))] | length),
       location:([$units[] | select(any(.items[]; .kind == "location"))] | length),
       units:([$units[].unit] | join(" ")),
       text:([$units[].text] | join(" ; ")),
       current_unresolved:([.unresolved[] | select(.prior | not)] | length),
       unresolved:([.unresolved[] | "[\(.tag)] 원문 \"\(.location)\" — " + ([.unresolved[] | "\"\(.token)\" 후보 \(if (.candidates | length) == 0 then "없음" else (.candidates | join(", ")) end)"] | join(" / "))] | join(" ; "))}' <<< "$1")" || return 1
  [ "${2:-}" != repair ] || cur="$(jq -r '.current_unresolved' <<< "$out")"
  if [ "$(jq -r '.n' <<< "$out")" -eq 0 ]; then
    [ "$cur" -gt 0 ] || return 0
    DOC_GAP_PREFLIGHT_KIND=DOC_GAP_LOCATION_UNRESOLVED
    DOC_GAP_PREFLIGHT_DETAIL="유효하지 않은 완료 unit 은 없다. 위치를 확정할 수 없는 gap(경로 추정·저장소 검색 없음) — $(jq -r '.unresolved' <<< "$out")"
    return 2
  fi
  if [ "$(jq -r '.scope' <<< "$out")" -eq 0 ] && { [ "$(jq -r '.location' <<< "$out")" -gt 0 ] || [ "$cur" -gt 0 ]; }; then DOC_GAP_PREFLIGHT_KIND=DOC_GAP_LOCATION_UNRESOLVED; else DOC_GAP_PREFLIGHT_KIND=DOC_GAP_SCOPE_EXCEEDED; fi
  DOC_GAP_PREFLIGHT_DETAIL="유효하지 않은 완료 unit: $(jq -r '.units' <<< "$out"). unit 별 내역 — $(jq -r '.text' <<< "$out")"
  [ -z "$(jq -r '.unresolved' <<< "$out")" ] || DOC_GAP_PREFLIGHT_DETAIL="$DOC_GAP_PREFLIGHT_DETAIL. 위치를 확정할 수 없는 gap(경로 추정·저장소 검색 없음) — $(jq -r '.unresolved' <<< "$out")"
  return 2
}
# WAITING_USER 의 최초 수리 전용 사전 검사. "지금 문서로 수리하면" 완료 unit 이 전부 유효한가를 **후보 상태**로 본다:
#   체크포인트 사본에 지금의 지문·WORKER_PENDING 을 넣은 후보 파일을 만들고, 이 함수의 서브셸 안에서만 DOC_GAP_RESUME 을 그 파일로 바꿔 기존 판정 함수
#   (unit_done_valid → unit_contract_drift_covered → doc_gap_resolved_current)를 그대로 돌린다. 실제 doc-gap-resume.json 은 읽기만 한다 — 실패하든 도중에 죽든 WAITING_USER 그대로다.
#   후보 파일은 승인 근거가 아니다: 어떤 판정도 이 경로를 체크포인트로 읽지 않고(doc_gap_next_step 은 $DOC_GAP_RESUME 만 본다), 호출마다 새로 만들고 끝나면 지운다.
#   남아 있는 잔재가 다음 실행의 검사를 건너뛰게 하지 못한다.
# 반환: 0 통과(DOC_GAP_PREFLIGHT_FP = 검사한 지문 — doc_gap_accept 에 그대로 넘긴다) / 2 중단(KIND·DETAIL) / 1 실행 실패.
DOC_GAP_CANDIDATE="$WORK_DIR/.doc-gap-resume.candidate.json"
doc_gap_repair_preflight() {
  local fp diag rc=0
  DOC_GAP_PREFLIGHT_KIND=""; DOC_GAP_PREFLIGHT_DETAIL=""; DOC_GAP_PREFLIGHT_FP=""
  [ "$(doc_gap_next_step)" = WAITING_USER ] || return 1
  fp="$(consensus_pass_fingerprint impl)" || return 1
  jq --arg fp "$fp" '.resolved_impl_fingerprint=$fp | .next_step="WORKER_PENDING"' "$DOC_GAP_RESUME" > "$DOC_GAP_CANDIDATE" || { rm -f "$DOC_GAP_CANDIDATE"; return 1; }
  diag="$( DOC_GAP_RESUME="$DOC_GAP_CANDIDATE"; doc_gap_resolved_current || exit 9; doc_gap_units_diagnosis )" || rc=$?
  rm -f "$DOC_GAP_CANDIDATE"
  [ "$rc" -eq 0 ] || return 1
  doc_gap_diagnosis_classify "$diag" repair || return $?
  DOC_GAP_PREFLIGHT_FP="$fp"
}
# 사용자 해결 provenance 가 현재 입력에 유효한가 — 다섯 가지를 모두 만족할 때만 true(어느 하나라도 깨지면 일반 impl 재합의로 돌아간다):
#   ① 활성 체크포인트(포맷 버전, 수리된 단계 WORKER_PENDING/REVIEW_PENDING/RESOLVED, 수리 지문 존재)
#   ② 밑바탕이 실제 impl consensus PASS(doc_gap_base_consensus_valid)
#   ③ 모든 pending gap 에 사용자 답이 지금도 존재
#   ④ 해결 범위 안의 변경뿐(frozen 문서 불변, decisions append-only)
#   ⑤ 수리 시점에 고정한 impl 입력 지문 == 현재 impl 입력 지문(그 뒤 approach/decisions 를 또 고쳤으면 무효)
# 정본의 DEC 가 바뀌었다는 사실만으로는 어느 조건도 만족하지 않는다 — 수리 지문은 doc_gap_accept 만 쓴다(사전 검사의 후보 파일은 그 호출 안에서만 읽힌다).
doc_gap_resolved_current() {
  [ -f "$DOC_GAP_RESUME" ] || return 1
  jq -e --argjson v "$DOC_GAP_RESUME_VERSION" '.version==$v and (.next_step=="WORKER_PENDING" or .next_step=="REVIEW_PENDING" or .next_step=="RESOLVED") and .resolved_impl_fingerprint!=""' \
    "$DOC_GAP_RESUME" >/dev/null 2>&1 || return 1
  doc_gap_base_consensus_valid || return 1
  [ -z "$(doc_gap_unanswered)" ] || return 1
  doc_gap_resolution_scope_ok || return 1
  [ "$(doc_gap_field '.resolved_impl_fingerprint')" = "$(consensus_pass_fingerprint impl)" ]
}
# 워커 이상으로 가도 되는 impl 문서 상태: 최초 validator PASS 가 현재 입력에 유효하거나, impl 합의 에스컬레이션의 사용자 수리(USER_RESOLVED)가 현재 입력에 유효하거나,
# 그 둘 중 하나 위에 사용자가 구현 후 gap 을 해결한 지문이 현재 입력과 같다.
impl_docs_accepted() { consensus_stage_accepted impl || doc_gap_resolved_current; }
# 사용자 보고문: gap 마다 key·질문·선택지·근거/코드 위치·영향 + 끝에 답을 기록하는 명령과 입력(decision_record_guide).
doc_gap_report() {
  local open
  open="$(doc_gap_unanswered | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  jq -r --argjson open "$open" '.gaps[] | .key as $id | select($open | index($id)) | "  [\(.key)] \(.question)\n      선택지: \(.options | join(" | "))\n      근거·코드: \(.refs | join(", "))\n      영향: \(.impact)\n      정본 반영: 그 결정을 담은 approach DEC 를 추가·수정하고 resolved_gap_refs 에 \(.key) 를 넣은 초안(--contract-draft)"' "$DOC_GAP_RESUME"
  printf '  %s\n' "$(decision_record_guide DOC_GAP)"
}
# Keep the final stop detail on the same unanswered set as the readable report.
doc_gap_open_detail() {
  local open
  open="$(printf '%s\n' "$1" | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  jq -r --argjson open "$open" '[.gaps[] | .tag as $tag | select($open | index($tag)) |
    "[\(.key)] \(.question) (options: \(.options|join(" | ")); link: \(.link_kind) \(.key))"] | join(" ; ")' "$DOC_GAP_RESUME"
}
# review-gap 워커 프롬프트 블록: pending gap + 원장의 사용자 결정(질문·선택지·답 원문).
doc_gap_prompt_block() {
  local tag
  jq -r '.gaps[] | "- gap \(.key) (\(.location)): \(.question)\n  options: \(.options | join(" | "))"' "$DOC_GAP_RESUME"
  printf '\nUser decisions (decisions.jsonl):\n'
  while IFS= read -r tag; do doc_gap_answer_line "$tag" | jq -r '"- [\(.link.key)] question: \(.question)\n  options: \((.options // []) | join(" | "))\n  answer: \(.answer)"'; done < <(doc_gap_field '.gaps[].tag')
  # 같은 리뷰에서 앞서 해결된 미결정(review-gap 워커가 새 미결정을 내 다시 도는 경우): 이번 체크포인트의 gap 은 워커 미결정뿐이므로 리뷰 DOC_GAP 의 결정을 함께 싣는다
  jq -r --arg r "$(doc_gap_field '.review // ""')" '
    [(.prior_gaps // [])[] | select($r != "" and (.review // "") == $r and (.answer // "") != "")]
    | if length > 0 then "\nItems decided earlier for the same review (still valid — decisions.jsonl):", (.[] | "- gap \(.key) (\(.location)): \(.question)\n  answer: \(.answer | fromjson | .answer)") else empty end' "$DOC_GAP_RESUME"
}
# ---------- review-gap 워커 실행 식별자·실행 기록 (doc-gap-resume.json 의 worker_run) ----------
# review-gap 워커 결과를 다시 쓰려면 "그 결과가 바로 이 gap 의 것"임이 증명돼야 한다. tree 비교만으로는 부족하다 — 앞 gap 의 워커가 코드를 바꾸지 않고
# DONE 으로 끝났으면 before/after tree 가 다음 gap 의 source tree 와 모두 같아, 다음 gap 의 워커를 부르지 않고 리뷰로 넘어간다(feature 061).
# 식별자 = 리뷰 경로 + 리뷰 **내용** + origin·attempt·round + 미결정 ID(key·tag·질문·선택지·위치) + 앞선 해결 기록 + 사용자 결정(답 레코드 canonical JSON)
#          + 관련 계약(수리 시점에 고정한 impl 입력 지문 — implementation/approach/범위/units/scope=impl 결정/conventions)의 해시.
#   시각·tree 는 넣지 않는다(재실행해도 같은 값). 새 gap 이 기록되면 체크포인트가 새로 쓰여 worker_run 이 없으므로 앞 gap 의 결과는 구조적으로 재사용될 수 없다.
# worker_run = {identity, state:STARTED|DONE, before_tree, result, prior_result_sha256, after_tree, result_sha256} — 체크포인트와 같은 tmp+mv 로 쓴다.
#   STARTED: 호출 직전(그 시점에 남아 있던 결과 파일의 해시 = prior_result_sha256 — 앞 gap 의 결과와 이번 호출의 결과를 구별한다)
#   DONE   : run_worker 가 모든 게이트·세션 수용을 지나 유효한 DONE 으로 돌아온 뒤(결과 파일 해시·after tree 를 식별자와 함께 고정)
doc_gap_worker_identity() {
  local review tag
  review="$(doc_gap_field '.review // ""')"
  {
    printf 'review-gap-worker-v1\0%s\0' "$review"
    if [ -n "$review" ] && [ -f "$review" ]; then sha256_stdin < "$review"; else printf 'ABSENT'; fi; printf '\0'
    jq -Sc '{origin, attempt, round, unit_id, gaps:[.gaps[] | {key, tag, question, options, location}],
             prior:[(.prior_gaps // [])[] | {tag, review:(.review // ""), answer:(.answer // "")}], resolved_impl_fingerprint}' "$DOC_GAP_RESUME" || return 1
    printf '\0'
    while IFS= read -r tag; do printf '%s\0%s\0' "$tag" "$(doc_gap_answer_line "$tag")"; done < <(doc_gap_field '.gaps[].tag')
  } | sha256_stdin
}
doc_gap_worker_run_start() { # identity before_tree result_path
  local prior_sha=""
  if [ -f "$3" ]; then prior_sha="$(sha256_stdin < "$3")" || return 1; fi
  jq --arg id "$1" --arg b "$2" --arg r "$3" --arg p "$prior_sha" --arg now "$(date '+%FT%T%z')" \
    '.worker_run={identity:$id, state:"STARTED", before_tree:$b, result:$r, prior_result_sha256:$p, started_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
doc_gap_worker_run_done() { # after_tree
  local result sha
  result="$(doc_gap_field '.worker_run.result // ""')"
  worker_result_valid "$result" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 || return 1
  sha="$(sha256_stdin < "$result")" || return 1
  jq --arg a "$1" --arg s "$sha" --arg now "$(date '+%FT%T%z')" \
    '.worker_run += {state:"DONE", after_tree:$a, result_sha256:$s, finished_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# WORKER_PENDING 에서 review-gap 워커를 부를지 판정한다(모델 호출 없음). stdout 은 사유/기대 tree, 반환값이 판정이다:
#   0  호출   — 이 gap 의 실행 기록이 없고 현재 tree == 체크포인트 source tree, 또는 시작만 기록됐고(STARTED) tree 가 호출 전 그대로이며
#               결과 파일이 없거나(run_worker 가 호출 직전에 지운다) 비었거나 시작 기록 당시 내용 그대로다(= CLI 가 결과를 쓰지 않았다)
#               (기존 정책: 결과 없이 tree 도 그대로면 재실행해도 같은 편집이 중복될 위험이 없다)
#   10 재사용 — 같은 식별자 + DONE 기록 + 호출 전 tree == 체크포인트 source tree + 현재 tree == 기록된 after tree + 결과 파일이 기록 당시 내용 그대로인 유효한 DONE.
#               코드 변경이 없던 실행(before == after)도 같은 조건으로 재사용된다
#   11 source tree 불일치 — stdout 은 기대 tree. 조용히 진행하지 않는다(DOC_GAP_SOURCE_CHANGED)
#   12 불확실 — 식별자가 다르거나, 시작만 기록됐는데 결과 파일이 시작 기록 당시와 다른 내용으로 남아 있거나(유효한 JSON 인지와 무관 — CLI 가 실제로 돌아 무언가를 썼다,
#               게이트·세션 수용 완료 여부 불명), 결과 파일이 완료 기록과 다르다. 자동 재호출하지 않는다
doc_gap_worker_run_verdict() { # identity cur_tree
  local identity="$1" cur_tree="$2" state before after result cur_sha=""
  if ! jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1; then
    [ "$cur_tree" = "$(doc_gap_field '.source_tree')" ] && return 0
    doc_gap_field '.source_tree'; return 11
  fi
  state="$(doc_gap_field '.worker_run.state // ""')"; before="$(doc_gap_field '.worker_run.before_tree // ""')"
  after="$(doc_gap_field '.worker_run.after_tree // ""')"; result="$(doc_gap_field '.worker_run.result // ""')"
  if [ "$(doc_gap_field '.worker_run.identity // ""')" != "$identity" ]; then
    printf '기록된 review-gap 워커 실행(%s)의 식별자가 지금의 리뷰 내용·미결정·사용자 결정·계약과 다르다' "$state"; return 12
  fi
  if [ -n "$result" ] && [ -f "$result" ]; then cur_sha="$(sha256_stdin < "$result")" || { printf '결과 파일 해시 계산 실패'; return 12; }; fi
  case "$state" in
    DONE)
      [ "$before" = "$(doc_gap_field '.source_tree')" ] || { printf '기록된 호출 전 tree(%s)가 체크포인트 source tree 와 다르다' "$before"; return 12; }
      [ "$cur_tree" = "$after" ] || { printf '%s' "$after"; return 11; }
      worker_result_valid "$result" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 && [ "$cur_sha" = "$(doc_gap_field '.worker_run.result_sha256 // ""')" ] \
        || { printf '결과 파일(%s)이 완료 기록 당시와 다르거나 유효한 DONE 이 아니다' "$result"; return 12; }
      return 10;;
    STARTED)
      [ "$cur_tree" = "$before" ] || { printf '%s' "$before"; return 11; }
      # 결과 파일이 시작 기록 당시와 다른 내용으로 남아 있으면 CLI 가 실제로 돌았다 — 그 내용이 유효한 결과인지와 무관하게 자동 재호출하지 않는다
      # (깨진 결과를 남긴 호출도 세션에는 턴이 들어갔을 수 있다 — 같은 프롬프트의 중복 전송 금지). 빈 파일은 결과가 아니다(run_worker 의 WORKER_RESULT_MISSING 과 같은 기준).
      if [ -n "$cur_sha" ] && [ -s "$result" ] && [ "$cur_sha" != "$(doc_gap_field '.worker_run.prior_result_sha256 // ""')" ]; then
        if worker_result_valid "$result"; then
          printf '호출은 시작됐고 이번 호출의 유효한 결과(%s, status %s)가 남아 있지만 완료 기록(게이트·세션 수용 통과)이 없다' "$result" "$(jq -r '.status' "$result")"
        else
          printf '호출은 시작됐고 결과 파일(%s)이 시작 기록 당시와 다른 내용으로 남아 있지만 유효한 결과가 아니고 완료 기록도 없다 — CLI 가 실제로 수행됐을 수 있다(원본 로그·세션 기록으로 호출이 수행되지 않았음을 확인했다면 그 결과 파일을 치우고 재실행하면 워커부터 다시 돈다)' "$result"
        fi
        return 12
      fi
      return 0;;
    *) printf '알 수 없는 worker_run.state: %s' "$state"; return 12;;
  esac
}
# REVIEW_PENDING 에서 리뷰로 들어가도 되는지 판정한다(모델 호출 없음) — WORKER_PENDING 의 재사용 판정(10)과 같은 증명을 단계가 넘어간 뒤에도 요구한다.
#   REVIEW_PENDING 은 "review-gap 워커가 끝났다"는 주장일 뿐이다: 완료 기록 뒤에 결과 파일·리뷰·결정이 바뀌었거나 체크포인트에 실행 기록이 없으면 그 주장을 믿지 않는다.
#   0  진입 — worker_run 이 DONE 이고 체크포인트 source tree == 기록된 after tree 이고 식별자가 지금과 같고 결과 파일이 완료 기록 당시 내용의 유효한 DONE 이며, (리뷰가 아직 진행되지 않았으면) 현재 tree == 기록된 after tree
#   11 source tree 불일치(stdout = 기대 tree)   12 불확실(stdout = 사유)
# tree 는 리뷰 루프가 이 워커 뒤로 아직 아무것도 진행하지 않았을 때만 본다: 리뷰어가 REQUEST_CHANGES 를 내면 수정자가 tree 를 바꾸는 것이 정상이고,
#   그 뒤의 tree 귀속은 리뷰 루프의 체크포인트(review-impl.json 의 작업 트리 지문)가 판정한다. '진행됨' = review-impl.json 이 초기화 상태(NONE)가 아니거나,
#   러너가 리뷰 루프의 사용자 반환(DEADLOCK/MAX_ROUNDS/REVIEW_OUTPUT_INVALID — 체크포인트가 초기화될 수 있다)을 worker_run.review_progressed 로 남겼다.
doc_gap_review_progressed() {
  jq -e '.worker_run.review_progressed == true' "$DOC_GAP_RESUME" >/dev/null 2>&1 && return 0
  [ -f "$WORK_DIR/review-impl.json" ] && jq -e '(.next_step // "NONE") != "NONE"' "$WORK_DIR/review-impl.json" >/dev/null 2>&1
}
doc_gap_mark_review_progressed() {
  jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1 || return 0
  jq --arg now "$(date '+%FT%T%z')" '.worker_run.review_progressed=true | .updated_at=$now' "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
doc_gap_review_entry_verdict() { # identity cur_tree
  local identity="$1" cur_tree="$2" state after result cur_sha=""
  if ! jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1; then
    printf 'REVIEW_PENDING 체크포인트에 review-gap 워커 실행 기록(worker_run)이 없다 — 워커 완료를 증명할 수 없다'; return 12
  fi
  state="$(doc_gap_field '.worker_run.state // ""')"; after="$(doc_gap_field '.worker_run.after_tree // ""')"; result="$(doc_gap_field '.worker_run.result // ""')"
  [ "$state" = DONE ] || { printf 'REVIEW_PENDING 인데 review-gap 워커 실행 기록이 완료(DONE)가 아니다(%s)' "${state:-없음}"; return 12; }
  # WORKER_PENDING 의 '호출 전 tree == source tree' 에 대응하는 검사: REVIEW_PENDING 으로 넘어갈 때 source_tree 는 워커의 after tree 로 갱신된다
  # (doc_gap_set_step REVIEW_PENDING <after>). 둘이 다르면 체크포인트와 실행 기록이 같은 실행을 가리키지 않는다.
  [ -n "$after" ] && [ "$after" = "$(doc_gap_field '.source_tree')" ] \
    || { printf '완료 기록의 after tree(%s)가 REVIEW_PENDING 체크포인트의 source tree 와 다르다' "${after:-없음}"; return 12; }
  if [ "$(doc_gap_field '.worker_run.identity // ""')" != "$identity" ]; then
    printf '완료 기록된 review-gap 워커 실행의 식별자가 지금의 리뷰 내용·미결정·사용자 결정·계약과 다르다'; return 12
  fi
  if [ -n "$result" ] && [ -f "$result" ]; then cur_sha="$(sha256_stdin < "$result")" || { printf '결과 파일 해시 계산 실패'; return 12; }; fi
  worker_result_valid "$result" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 && [ "$cur_sha" = "$(doc_gap_field '.worker_run.result_sha256 // ""')" ] \
    || { printf '결과 파일(%s)이 완료 기록 당시와 다르거나 유효한 DONE 이 아니다' "$result"; return 12; }
  if ! doc_gap_review_progressed; then
    [ "$cur_tree" = "$after" ] || { printf '%s' "$after"; return 11; }
  fi
  return 0
}
