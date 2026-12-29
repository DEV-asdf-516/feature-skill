#!/usr/bin/env bash
# Deliver resolved gaps to their unit and detect a repeated worker question.

# unit 워커가 UNDECIDED 로 멈춘 뒤 사용자 답이 원장에 붙고 러너가 체크포인트를 WORKER_PENDING 으로 수리했을 때,
# 같은 unit 의 다음 워커 턴에만 "원 질문·선택지·답(원문) + 그 gap key 를 가진 DEC id"를 ${GAP_CONTEXT} 로 넣는다(설계 4.11 [RESOLVED GAPS]). 연결은 key 로만 한다 —
# doc-gap-resume.json 의 gaps[].key(<unit-id>#<n>[@m]) 와 원장 USER_DECISION 의 link.key, 정본 DEC 의 resolved_gap_refs. 다른 unit 의 gap 은 넣지 않는다.
# DEC id 는 이 unit 의 closure(feature-contract closure 출력 local.json)에서 읽는다.
# 정상 최초 호출(체크포인트 없음/다른 unit/미수리)에는 빈 문자열이다. 답이 없는 항목은 doc_gap_resolved_current 가 거르므로 여기 오지 않는다.
# 부산물: unit-dir/resolved-gaps.json(이번 턴에 전달한 해결 항목 — RESOLVED_GAP_REPEATED 판정의 근거). 모델 호출 없음.
unit_resolved_gaps_json() { # unit-id → JSON 배열([{key,tag,question,options,location,answer,decision,decs}]) 또는 빈 출력
  local id="$1" tag answer rows='[]'
  [ -f "$DOC_GAP_RESUME" ] || return 0
  [ "$(doc_gap_next_step)" = WORKER_PENDING ] && [ "$(doc_gap_field '.origin')" = worker ] && [ "$(doc_gap_field '.unit_id')" = "$id" ] || return 0
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then chain_recovery_open_worker_gap "$id" || return 0; fi
  doc_gap_resolved_current || return 0
  unit_contract_current "$id" || return 1
  while IFS= read -r tag; do
    answer="$(doc_gap_answer_line "$tag")"
    rows="$(printf '%s' "$rows" | jq -ce --arg tag "$tag" --argjson a "${answer:-null}" --slurpfile g "$DOC_GAP_RESUME" --slurpfile l "$UC_DIR/local.json" '
      . + [ ($g[0].gaps[] | select(.tag==$tag) |
        if .resolution.source == "APPROVED_CONTRACT" then
          .resolution as $r | ($r.ref | split(".")) as [$id,$field]
          | if any($l[0].records[]; .id == $id and .[$field] == $r.text)
            then {key, tag, question, options, location, answer:$r.text, resolution:$r}
            else error("approved citation absent from unit") end
        elif $a != null then {key, tag, question, options, location, answer:$a.answer, decision:$a,
          decs:[$l[0].records[] | select((.id | startswith("DEC-")) and ((.resolved_gap_refs // []) | index($tag)) != null) | .id]}
        else error("missing gap answer") end) ]')" || return 1
  done < <(jq -r --arg p "$id#" '.gaps[] | select(.key|startswith($p)) | .tag' "$DOC_GAP_RESUME")
  [ "$(printf '%s' "$rows" | jq 'length')" -gt 0 ] || return 0
  printf '%s' "$rows"
}
# RESOLVED_GAP_REPEATED 가드(unit-dir/resolved-gap-repeated.json): 활성이면 현재 작업 트리가 expected(반복 턴 이전 tree)와 같아야 통과(가드 비활성화).
# 다르면 1 — 호출자가 모델 호출 없이 중단. 반복 턴의 변경은 이미 결정된 사항을 모른 채 만들어졌으므로 자동으로 이어 받지 않는다(자동 원복도 없음).
require_resolved_gap_repeated_guard_resolved() { # unit-dir
  local g="$1/resolved-gap-repeated.json" expected current
  [ -f "$g" ] || return 0
  jq -e '.active == true' "$g" >/dev/null 2>&1 || return 0
  expected="$(jq -r '.expected' "$g")"
  current="$(snapshot_worktree_tree)" || return 1
  if [ "$current" != "$expected" ]; then
    echo "[STOP] 직전 워커 턴($(jq -r '.label' "$g"))이 이미 결정된 미결정을 다시 반환했고 그 턴의 코드 변경이 남아 있음 — 기대: $expected / 현재: $current. 자동 복구하지 않음." >&2
    return 1
  fi
  jq '.active = false' "$g" > "$g.tmp" && mv "$g.tmp" "$g"
}
# 반복 판정: 해결 항목(resolved-gaps)과 이번 결과의 undecided 를 '질문 + 위치(location)' 완전 일치(공백 trim)로 대조한다 — 질문 문자열만 비교하면
# 같은 문구가 다른 위치에서 새로 생긴 미결정을 오탐한다. 출력: 반복 항목 JSON 배열(없으면 []).
resolved_gap_repeated_items() { # resolved-gaps-json result-path
  jq -c --argjson rg "$1" '
    def norm: (. // "") | gsub("^\\s+|\\s+$"; "");
    [ .undecided[] | (.decision_needed|norm) as $q | (.location|norm) as $loc
      | ($rg[] | select((.question|norm) == $q and (.location|norm) == $loc)) as $r
      | select($r.resolution == null or (.kind=="DOC_GAP" and .basis_ref==$r.resolution.ref and .options==[]))
      | {key:$r.key, tag:$r.tag, question:$r.question, location:$r.location, answer:$r.answer, returned:{location, decision_needed, options, kind}} ]' "$2"
}
unit_resolved_gap_context() { # resolved-gaps-json → 프롬프트 블록 텍스트(질문·선택지·답은 원장 USER_DECISION 원문 그대로)
  printf '%s' "$1" | jq -r '.[] |
    if .resolution then "- [\(.key)] (\(.location)) APPROVED_CONTRACT \(.resolution.ref) — \(.resolution.text)\n  Use the cited field as written. Scope and permissions are unchanged."
    else "- [\(.key)] (\(.location)) user decision \(.decision.id) — question: \(.decision.question)\n  options: \((.decision.options // .options) | join(" | "))\n  answer: \(.decision.answer)\n  reflected in: \(if (.decs | length) > 0 then (.decs | join(", ")) + " — reread that DEC in [UNIT CONTRACT] and implement it as is" else "none (no DEC in this unit closure carries this gap key)" end)" end'
}
