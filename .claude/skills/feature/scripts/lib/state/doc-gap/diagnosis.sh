#!/usr/bin/env bash
# gap 수리로 바뀌는 완료 unit의 영향 범위를 판정한다.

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
