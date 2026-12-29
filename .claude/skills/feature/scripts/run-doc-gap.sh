#!/usr/bin/env bash
# DOC_GAP 체크포인트의 한 단계만 진행한다. 다음 단계는 STAGE로 돌려준다.

run_doc_gap_stage() {
  local gap_step gap_unit gap_review gap_reason
  # 사용자 답 전에는 모델을 부르지 않는다. 답이 오면 검증자·디자이너 없이 워커 → 리뷰. 어느 substep 에서 죽어도 여기서 이어간다.
  gap_step="$(doc_gap_next_step)"; gap_unit="$(doc_gap_field '.unit_id')"; gap_review="$(doc_gap_field '.review')"
  gap_reason=UNDECIDED; [ "$(doc_gap_field '.origin')" != review ] || gap_reason=REVIEW_DOC_GAP
  # 수리된 단계(WORKER_PENDING/REVIEW_PENDING)라도 provenance 다섯 조건이 지금 깨져 있으면(답 삭제·frozen 문서 변경·밑바탕 PASS 무효) 모델 0회로 멈춘다
  if [ "$gap_step" != WAITING_USER ] && ! doc_gap_resolved_current; then
    stop_need_user DOC_GAP_SCOPE_EXCEEDED "사용자 해결 체크포인트($gap_step)의 provenance 가 현재 상태와 맞지 않는다 — 수리 뒤 계약 정본을 다시 고침(수리 시점에 고정한 지문과 불일치), 답 결정 없음, gap 해결 범위(현재 gap key 를 가진 DEC 의 추가·수정) 밖의 정본 변경, 원장 기존 줄 변경, 또는 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED) 무효. 이미 고정된 체크포인트에는 새 승인 지문을 묵시적으로 발급하지 않는다 — 해당 변경을 수리 시점 상태로 되돌리고 재실행하거나, 새 구현 제안이면 사용자 확인 뒤 파일을 옮기지 말고 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $(contract_doc_gap_supersede_target) 로 이 체크포인트를 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상) 재실행(impl 재합의). 자동 복구 없음"
  fi
  # 범위 확장 요청은 사용자 답을 기다리는(WAITING_USER) unit 워커 gap 에만 받는다 — 이미 수리된 체크포인트 위의 요청을 조용히 무시하거나 적용하지 않는다(모델 0회)
  if [ "$gap_step" != WAITING_USER ] && [ -f "$DOC_GAP_SCOPE_EXT_FILE" ]; then
    stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "범위 확장 요청($DOC_GAP_SCOPE_EXT_FILE)이 있지만 DOC_GAP 체크포인트가 이미 수리됐다($gap_step — 지문 고정) — 확장은 사용자 답을 기다리는 unit 워커 gap 에서만 적용한다. 요청 파일을 치우고 재실행하거나, 파일을 더 넣어야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 적용 없음"
  fi
  case "$gap_step" in
    WAITING_USER) run_gap_accept "$gap_unit" "$gap_review" "$gap_reason";;
    WORKER_PENDING) run_gap_worker "$gap_unit" "$gap_review";;
    REVIEW_PENDING) run_gap_review "$gap_review";;
    *) STAGE=worker;;
  esac
}

run_gap_accept() {
  local gap_unit="$1" gap_review="$2" gap_reason="$3" unanswered ext_targets gap_fp
  doc_gap_evidence_valid || stop_need_user DOC_GAP_SCOPE_EXCEEDED "승인된 계약 인용과 gap 발생 시점의 근거가 일치하지 않는다. 새 결정을 추정하거나 워커를 재호출하지 않는다."
  unanswered="$(doc_gap_unanswered)"
  if [ -n "$unanswered" ]; then
    log "사용자 결정 대기 중 — 답 없는 gap: $(printf '%s' "$unanswered" | paste -sd, -)"; doc_gap_report
    stop_need_user "$gap_reason" "$(doc_gap_wait_detail)"
  fi
  doc_gap_approach_synced \
    || stop_need_user "$gap_reason" "모든 gap 에 답은 있지만 정본에 반영되지 않았다 — gap key($(doc_gap_user_keys))마다 그 key 를 resolved_gap_refs 에 가진 approach DEC 가 gap 기록 뒤 추가·수정돼야 한다($(_doc_gap_sync_json | jq -r '[.violations[] | select(.rule == "DOC_GAP_UNSYNCED") | .message] | join(" ; ")')). 사용자 결정을 DEC 에 반영한 초안을 수용(동기화)한 뒤 재실행. 단일 레코드는 APPLY_RECORDED로 반영한다"
  doc_gap_source_unchanged \
    || stop_need_user DOC_GAP_SOURCE_CHANGED "사용자 결정을 기다리는 동안 source worktree 가 DOC_GAP 발생 시점 tree($(doc_gap_field '.source_tree'))와 달라졌다 — 기존 리뷰·워커 결과를 조용히 재사용하지 않는다. 변경을 확인한 뒤 ① 그 tree 로 명시적으로 되돌리고 재실행하거나 ② 변경을 유지하려면 $(contract_doc_gap_keep_hint) 재실행(새 리뷰가 필요). 자동 원복 없음"
  # unit 워커 gap 의 범위 확장(요청 파일 또는 적용 중인 기록): 답·동기화·source tree 확인 뒤, 해결 범위 검사 전에 러너가 manifest 를 고친다(모델 0회).
  # 적용은 journal(APPLYING) → 네 manifest tmp+mv → APPLIED 이고, 중간에 죽으면 여기서 이어 간다. 요청이 없으면 아무것도 하지 않는다.
  if [ -n "$CHAIN_RECOVERY_PLAN" ] && [ -e "$DOC_GAP_SCOPE_EXT_FILE" ]; then
    if [ -L "$DOC_GAP_SCOPE_EXT_FILE" ] ||
        ! ext_targets="$(jq -ce '.unit_files' "$DOC_GAP_SCOPE_EXT_FILE")" ||
        ! chain_recovery_scope_targets_permitted "$ext_targets"; then
      stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "이 복구에서 진행 중인 gap 또는 아직 시작하지 않은 뒤 unit만 범위를 넓힐 수 있습니다. 소스와 완료 기록은 그대로입니다."
    fi
    # The normal DOC_GAP guard below requires a separate exact user
    # answer with the approved path list; the recovery token isn't it.
  fi
  if doc_gap_scope_extension_apply; then
    log "DOC_GAP 범위 확장 적용됨($(doc_gap_field '.scope_extension.gap_tag')): $(doc_gap_field '[.scope_extension.unit_files | to_entries[] | "\(.key) +\(.value | join(","))"] | join(" ; ")') — manifest 원본·lock 갱신, impl 재합의 없음"
  else
    case $? in
      1) ;;
      2) stop_need_user DOC_GAP_SCOPE_EXTENSION_INVALID "범위 확장 요청을 적용할 수 없다(모델 호출 0회, manifest·체크포인트 단계는 그대로 WAITING_USER) — $DOC_GAP_EXT_DETAIL. 허용되는 것은 이 unit 워커 gap 의 unit(과 진행 흔적 없는 뒤 unit)의 scope 에 정확한 파일 경로를 더하는 것뿐이고, 그 목록은 사용자가 확인한 것으로 gap 의 답 USER_DECISION(질문 문구 그대로·실제 결정)의 scope_extension 과 같아야 한다. 요청($DOC_GAP_SCOPE_EXT_FILE)을 고치거나 답을 --record-decision 으로 다시 기록해(replaces 에 지금 답의 id) 재실행하거나, 범위·분할 자체를 바꿔야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복 없음. $(decision_record_guide DOC_GAP)";;
      3) stop_need_user DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE "범위에 더하려는 파일에 이 피처가 만들지 않은 변경이 있다(워커 기준선 → gap 시점, 모델 호출 0회, 확장 미적용) — $DOC_GAP_EXT_DETAIL. 누가 바꿨는지(다른 세션·사용자) 확인하기 전에는 이 피처의 범위로 가져오지 않는다. 변경의 소유자를 확인한 뒤 ① 그 변경을 정리(커밋·이동)하고 기준선과 같게 만든 뒤 재실행하거나 ② 그 파일을 요청에서 빼고 재실행. 자동 원복 없음";;
      *) env_error "DOC_GAP 범위 확장 기록·적용 실패${DOC_GAP_EXT_DETAIL:+ — $DOC_GAP_EXT_DETAIL} — doc-gap-resume.json 의 scope_extension 과 manifest 를 손으로 고치지 않는다(재실행하면 기록된 해시로 이어 간다)";;
    esac
  fi
  # 해결 범위 밖 변경(gap key 를 가진 DEC 가 아닌 정본 변경, 원장 기존 줄 변경)은 gap 해결이 아니라 새 제안 — 사용자 해결 경로로 우회하지 않는다.
  # 여기부터 확정(doc_gap_accept) 전까지는 체크포인트를 바꾸지 않는다: 어느 검사에서 멈추든 WAITING_USER 그대로라 사용자가 고친 뒤 같은 체크포인트로 재실행할 수 있다.
  if doc_gap_accept_precheck; then :; else
    case $? in
      2) stop_need_user DOC_GAP_SCOPE_EXCEEDED "gap 해결 범위(현재 gap key 를 가진 approach DEC 의 추가·수정 + 원장 append + 러너가 적용한 범위 확장) 밖의 정본 변경이 있다($(_doc_gap_sync_json | jq -r '[.violations[] | select(.rule == "DOC_GAP_SCOPE_EXCEEDED") | .message] | join(" ; ")') — 기준 스냅샷 $(doc_gap_field '.contract_base')) 또는 원장 기존 줄이 바뀌었다. 사용자 해결 경로로는 impl 재합의를 우회할 수 없다 — 의도한 새 구현 제안이면 사용자 확인 뒤 파일을 옮기지 말고 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $(contract_doc_gap_supersede_target) 로 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상) 재실행(impl 재합의), 아니면 정본을 gap 발생 시점으로 되돌리는 초안을 수용한 뒤 재실행.$(doc_gap_scope_extension_hint)";;
      *) env_error "doc-gap-resume.json 의 밑바탕(impl consensus PASS 또는 impl 사용자 수리 USER_RESOLVED)이 유효하지 않음 — 체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다";;
    esac
  fi
  # 리뷰 gap(review-gap 워커 경로): 지문을 고정하기 **전에** 완료 unit 을 후보 상태로 검사한다(doc_gap_repair_preflight — 체크포인트는 읽기만).
  # gap 해결(DEC 반영)이 그 gap 과 연결되지 않은 unit 의 계약까지 바꿨으면 그 unit 의 완료는 유효하지 않고 review-gap 워커는 그 unit 을 다시 구현하지 않는다.
  # 먼저 고정하고 검사하면 안내대로 절을 되돌리거나 tag 를 보완해도 고정된 지문과 달라 재시도가 막힌다(feature 073) — 실패는 WAITING_USER 인 채 모델 0회로 돌려준다.
  gap_fp=""
  if [ -z "$gap_unit" ] && [ -n "$gap_review" ] && [ -f "$UNITS_MANIFEST_LOCK" ]; then
    if doc_gap_repair_preflight; then gap_fp="$DOC_GAP_PREFLIGHT_FP"; else
      case $? in
        2)
          if [ "$DOC_GAP_PREFLIGHT_KIND" = DOC_GAP_LOCATION_UNRESOLVED ]; then
            stop_need_user DOC_GAP_LOCATION_UNRESOLVED "이 체크포인트의 gap(현재 gap, 또는 gap 해결로 바뀐 DEC 가 가진 key 의 gap) 위치를 파일 경로로 확정할 수 없다 — 유효하지 않은 완료 unit 이 없어도 위치를 모르는 gap 의 해결은 승인하지 않는다. '무관한 unit 의 계약 변경'으로 단정하지 않고, 경로를 추정하거나 저장소를 검색하지도 않는다(모델 호출 0회, 체크포인트는 WAITING_USER 그대로 — 지문을 고정하지 않았다). $DOC_GAP_PREFLIGHT_DETAIL. ① 그 DEC 변경이 이 gap 의 해결이 아니면 DEC 를 gap 발생 시점으로 되돌리고 재실행 ② 위치가 확정된 다른 gap 의 해결이면 그 gap 의 key 를 resolved_gap_refs 에 넣고 재실행 — 둘 다 같은 체크포인트에서 다시 평가된다 ③ 위치를 확정할 수 없는 gap 의 해결로만 설명되는 DEC 이거나 유효하지 않은 unit 없이 현재 gap 의 위치만 미확정이면 러너가 연결을 정할 수 없다: $(contract_doc_gap_keep_hint) 재실행(impl 재합의). 자동 원복·자동 재합의 없음"
          fi
          stop_need_user DOC_GAP_SCOPE_EXCEEDED "DOC_GAP($(doc_gap_field '[.gaps[].key] | join(",")')) 해결 과정에서 그 gap 으로 설명되지 않는 완료 unit 의 계약 변경이 있다(모델 호출 0회, 체크포인트는 WAITING_USER 그대로 — 지문을 고정하지 않았다). $DOC_GAP_PREFLIGHT_DETAIL. 사용자 해결 예외는 ⓐ gap 의 경로가 scope 에 속한 unit 의 ⓑ 결정(DEC) 변경 가운데 ⓒ 그 DEC 의 resolved_gap_refs 에 gap key($(doc_gap_field '[.gaps[] | "[" + .key + "]"] | join(" / ")'))가 있는 것에만 적용된다. ① 의도하지 않은 변경이면 그 DEC 를 gap 발생 시점으로 되돌리고 재실행 ② gap 해결로 고친 DEC 인데 key 만 빠졌으면 resolved_gap_refs 에 해당 key 를 넣고 재실행 — 둘 다 같은 체크포인트에서 다시 평가된다(체크포인트를 치울 필요 없음) ③ gap 과 무관하게 의도한 변경이면 새 구현 제안이다: $(contract_doc_gap_keep_hint) 재실행(impl 재합의 → 그 unit 부터 변경 계약으로 다시 돈다). 자동 원복·자동 재실행 없음";;
        *) env_error "DOC_GAP 수리 사전 검사 실패(후보 상태 구성·unit 계약 진단) — 체크포인트는 바뀌지 않았다";;
      esac
    fi
  fi
  if doc_gap_accept "$gap_fp"; then :; else
    case $? in
      2) stop_need_user DOC_GAP_SCOPE_EXCEEDED "사전 검사 뒤 gap 해결 범위 밖의 정본·원장 변경이 생겼다 — 체크포인트는 WAITING_USER 그대로다. 되돌리고 재실행";;
      3) stop_need_user DOC_GAP_SCOPE_EXCEEDED "사전 검사와 확정 사이에 impl 입력(정본·원장)이 바뀌었다 — 검사하지 않은 문서의 지문을 고정하지 않는다(체크포인트는 WAITING_USER 그대로). 편집을 마친 뒤 재실행";;
      *) env_error "doc-gap-resume.json 수리 기록 실패 — 체크포인트·consensus-impl.json·user-escalation-resume-impl.json 을 손으로 고치지 않는다";;
    esac
  fi
  if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
    chain_recovery_gap_accept_binding || {
      chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME" "$CONTRACT_FILE"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 DOC_GAP 수리 근거가 현재 복구와 다릅니다."
    }
  fi
  log "DOC_GAP 해결 근거 확인 ($(doc_gap_field '[.gaps[].key] | join(",")')) — 승인 계약 인용 또는 사용자 결정 동기화·source tree 불변 — 검증자·디자이너 없이 워커로"
}

run_gap_worker() {
  local gap_unit="$1" gap_review="$2" gap_diag cur_tree gap_identity gap_why gap_verdict
  if [ -n "$gap_unit" ]; then
    # unit 워커 DOC_GAP: 그 unit 은 완료 처리되지 않았으므로 일반 worker stage 가 첫 미완료 unit(= 그 unit)부터 직렬로 이어간다
    log "unit $gap_unit 부터 워커 재개(앞선 완료 unit 은 건너뜀)"; STAGE=worker; return 0
  fi
  if [ -z "$gap_review" ]; then
    # verify 의 worker-fix 가 낸 미결정: 결정이 정본 DEC 에 반영됐으므로 verify 로 돌아가 테스트 → 필요하면 worker-fix 가 다시 돈다
    # 빠른 검사가 설정돼 있으면 review 로 간다 — 이 미결정은 리뷰 전 빠른 검사 수정(worker-check-fix)이 낸 것일 수 있고(아직 승인이 없다),
    # verify 의 worker-fix 가 낸 것이어도 수정된 코드는 검사 → 리뷰를 다시 지나야 한다. 미설정이면 종전대로 verify(승인 지문이 stale 이면 거기서 review 로).
    doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"
    if fast_check_configured; then STAGE=review; else STAGE=verify; fi
    return 0
  fi
  # gap 해결(DEC 반영)이 그 gap 과 연결되지 않은 unit 의 계약까지 바꿨으면 그 unit 의 완료는 더 이상 유효하지 않다(unit_contract_drift_covered) —
  # review-gap 워커는 그 unit 을 다시 구현하지 않으므로 워커·리뷰어를 부르기 전에 모델 0회로 멈춘다.
  # 새로 수리되는 체크포인트는 WAITING_USER 의 사전 검사를 통과해야만 여기 온다. 이 검사는 이미 WORKER_PENDING 으로 고정된 체크포인트(이 수정 이전에 고정된 것,
  # 고정 뒤 unit 산출물이 바뀐 것)를 같은 기준으로 다시 본다 — 지문은 이미 고정돼 있으므로 여기서 문서를 고치는 복구는 없다(묵시적으로 새 지문을 발급하지 않는다).
  if [ -f "$UNITS_MANIFEST_LOCK" ]; then
    gap_diag="$(doc_gap_units_diagnosis)" || env_error "완료 unit 진단 실패"
    if doc_gap_diagnosis_classify "$gap_diag"; then :; else
      [ "$?" -eq 2 ] || env_error "완료 unit 진단 분류 실패"
      stop_need_user "$DOC_GAP_PREFLIGHT_KIND" "이미 수리된(WORKER_PENDING — 지문 고정) DOC_GAP 체크포인트($(doc_gap_field '[.gaps[].key] | join(",")'))에서 gap 으로 설명되지 않는 완료 unit 이 있다(모델 호출 0회). $DOC_GAP_PREFLIGHT_DETAIL. 사용자 해결 예외는 ⓐ gap 의 경로가 scope 에 속한 unit 의 ⓑ 결정(DEC) 변경 가운데 ⓒ 그 DEC 의 resolved_gap_refs 에 gap key($(doc_gap_field '[.gaps[] | "[" + .key + "]"] | join(" / ")'))가 있는 것에만 적용된다. 이 체크포인트의 지문은 수리 시점 문서에 고정돼 있다 — 문서를 더 고치면 고정된 지문과 달라져 provenance 불일치로 멈춘다(새 지문을 묵시적으로 발급하지 않는다). ① unit 산출물(units/<id>/)이 수리 뒤 바뀌었으면 원 상태로 되돌리고 재실행 ② 문서를 고쳐야 하면 $(contract_doc_gap_keep_hint) 재실행(impl 재합의 → 그 unit 부터 변경 계약으로 다시 돈다). 자동 원복·자동 재실행 없음"
    fi
  fi
  # 리뷰 DOC_GAP: review-gap 워커 1회. 재시작 안전성 — 이 gap 의 워커가 이미 끝났다고 **증명될 때만** 재호출 없이 리뷰로 간다.
  # 증명 = 체크포인트의 worker_run(DONE) 이 지금의 실행 식별자(리뷰 내용·미결정 ID·사용자 결정·계약)와 같고, 호출 전 tree == source tree,
  # 현재 tree == 기록된 after tree, 결과 파일이 기록 당시 내용의 유효한 DONE 이다. review-gap-*.tree / review-gap-result.json 만으로는 판정하지 않는다 —
  # 그 파일들은 앞 gap 의 워커가 남긴 것일 수 있고, 그 워커가 코드를 바꾸지 않았으면 tree 가 전부 같다(feature 061: Gap A 직후 Gap B 의 워커를 건너뜀).
  # source tree 가 기록과 다르면(외부 변경) fail closed, 완료 여부가 불확실하면 자동 재호출 없이 멈춘다. 모델 호출 없이 판정.
  cur_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패"
  gap_identity="$(doc_gap_worker_identity)" || env_error "review-gap 워커 실행 식별자 계산 실패"
  gap_why="$(doc_gap_worker_run_verdict "$gap_identity" "$cur_tree")" && gap_verdict=0 || gap_verdict=$?
  case "$gap_verdict" in
    0) ;;
    10)
      log "review-gap 워커 결과 재사용 — 같은 실행 식별자(${gap_identity:0:12}…)의 DONE 기록·결과 파일·after tree 가 현재와 일치 — 재호출 없이 리뷰로"
      doc_gap_set_step REVIEW_PENDING "$cur_tree" || env_error "doc-gap-resume.json 갱신 실패"; STAGE=review; return 0;;
    11) stop_need_user DOC_GAP_SOURCE_CHANGED "review-gap 워커 단계의 source worktree 가 기록된 tree($gap_why)와 다르다(현재 $cur_tree) — 조용히 진행하지 않는다. 그 tree 로 되돌리고 재실행하거나, 변경을 유지하려면 $(contract_doc_gap_keep_hint) 새 리뷰. 자동 원복 없음";;
    12) stop_need_user WORKER_OUTCOME_UNCERTAIN "review-gap 워커($(basename "$gap_review"))의 기존 결과를 이 gap 의 완료로 확정할 수 없다 — $gap_why. 같은 워커를 자동 재호출하지 않고 결과도 재사용하지 않는다(모델 호출 0회, 체크포인트를 손으로 고치지 않는다). 작업 트리와 $WORK_DIR/review-gap-result.json 을 확인한 뒤, 그 호출을 버리고 새 리뷰부터 다시 하려면 $(contract_doc_gap_keep_hint) 재실행(impl 지문이 stale 이면 impl 재합의를 거친다). 자동 원복 없음";;
    *) env_error "review-gap 워커 실행 기록 판정 실패 (verdict $gap_verdict)";;
  esac
  # 후속 경계 세션 교체 판단: 세션 전제 확인 뒤, 이 gap 의 워커 실행 기록을 남기기 전(결속 근거 = 체크포인트의 source tree)
  ensure_feature_worker_session
  worker_rotation_followup_boundary review-gap
  # 호출 직전에 식별자와 호출 전 tree 를 체크포인트에 남긴다 — 이 뒤에 남는 결과 파일은 이 식별자의 것으로만 해석된다
  doc_gap_worker_run_start "$gap_identity" "$cur_tree" "$WORK_DIR/review-gap-result.json" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 시작 기록)"
  write_state doc-gap RUNNING "" "review-gap worker ($(basename "$gap_review"))"
  log "=== review-gap 워커: DOC_GAP 사용자 결정 + 같은 리뷰의 FIX_CODE 를 함께 구현 ($(basename "$gap_review")) ==="
  RUN_TAG=review-gap REVIEW_FILE="$gap_review" DOC_GAP_REVIEW="$gap_review" \
    GAP_CONTEXT="$(printf 'Review JSON: %s\nDiff at review time: %s\n\nUndecided items and user decisions:\n%s' "$gap_review" "$(dirname "$gap_review")/diff-round-$(printf '%02d' "$(doc_gap_field '.round')").patch" "$(doc_gap_prompt_block)")" \
    NATIVE_WORKER_SITE=review-gap run_worker worker-review-gap.md
  # run_worker 가 돌아왔다 = 모든 게이트·세션 수용을 지난 유효한 DONE 이다(UNDECIDED 는 새 체크포인트를 쓰고 거기서 멈춘다).
  # 결과 파일 해시·after tree 를 식별자와 함께 고정한 뒤에 단계를 넘긴다 — 두 기록 사이에서 죽어도 다음 실행이 위 판정으로 재사용한다.
  doc_gap_worker_run_done "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패(review-gap 워커 완료 기록)"
  doc_gap_set_step REVIEW_PENDING "$(cat "$WORK_DIR/review-gap-after.tree")" || env_error "doc-gap-resume.json 갱신 실패"
  STAGE=review
}

run_gap_review() {
  local gap_review="$1" cur_tree gap_identity gap_why gap_verdict
  # 단계가 넘어갔다고 증명을 생략하지 않는다 — 완료 기록(worker_run DONE)·식별자·결과 파일 해시를 다시 확인하고, 리뷰가 아직 진행되지 않았으면 tree 도 본다.
  # (WORKER_PENDING 의 재사용 판정만 검사하면, 완료 기록 뒤 결과 파일·리뷰·결정이 바뀌어도 재개가 그대로 리뷰로 들어간다.) 모델 호출 없이 판정.
  cur_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패"
  gap_identity="$(doc_gap_worker_identity)" || env_error "review-gap 워커 실행 식별자 계산 실패"
  gap_why="$(doc_gap_review_entry_verdict "$gap_identity" "$cur_tree")" && gap_verdict=0 || gap_verdict=$?
  case "$gap_verdict" in
    0) ;;
    11) stop_need_user DOC_GAP_SOURCE_CHANGED "review-gap 워커 완료 뒤 리뷰가 시작되기 전에 source worktree 가 기록된 after tree($gap_why)와 달라졌다(현재 $cur_tree) — 워커 결과를 그 위의 리뷰로 조용히 잇지 않는다. 그 tree 로 되돌리고 재실행하거나, 변경을 유지하려면 $(contract_doc_gap_keep_hint) 새 리뷰. 자동 원복 없음";;
    12) stop_need_user WORKER_OUTCOME_UNCERTAIN "리뷰 대기(REVIEW_PENDING) 중인 review-gap 워커($(basename "$gap_review"))의 완료를 확정할 수 없다 — $gap_why. 리뷰로 진행하지 않고 워커도 자동 재호출하지 않는다(모델 호출 0회, 체크포인트를 손으로 고치지 않는다). 작업 트리와 $WORK_DIR/review-gap-result.json 을 확인한 뒤, 그 호출을 버리고 새 리뷰부터 다시 하려면 $(contract_doc_gap_keep_hint) 재실행(impl 지문이 stale 이면 impl 재합의를 거친다). 자동 원복 없음";;
    *) env_error "review-gap 워커 완료 기록 판정 실패 (verdict $gap_verdict)";;
  esac
  STAGE=review
}
