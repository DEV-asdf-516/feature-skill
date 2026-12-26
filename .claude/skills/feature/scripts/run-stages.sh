#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/run-stages.sh
# 상태 기계 — 단계의 실행과 전이
# feature-run.sh 가 source 한다(최상위 흐름을 그 자리에서 실행한다). 직접 실행하지 않는다.
# =============================================================

# ---------- 상태 기계 ----------
while :; do
  write_state "$STAGE" RUNNING "" ""
  case "$STAGE" in

    design)
      : > "$WORK_DIR/consensus-failure.txt" || env_error "합의 실패 사유 파일 초기화 실패"
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" bash "$SKILL_DIR/scripts/consensus-loop.sh" design; rc=$?; set -e
      native_propagate_rc "$rc"
      case $rc in
        0) consensus_exit0_note design
           # design 이 처음 accepted 되는 순간(PASS·USER_RESOLVED 모두 이 분기) request 절을 동결한다 — 이미 있으면 바꾸지 않는다
           contract_request_freeze || env_error "request 동결 기록 실패($CONTRACT_STATE)"
           STAGE=impl;;
        2) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json" | sed 's/MAX_ROUNDS_EXCEEDED/MAX_ROUNDS/')" "설계 합의 중단 — ASK_USER 면 해당 이슈의 user_question·options 를, 그 외엔 state.json.review 의 쟁점을 사용자에게 보고. $(escalation_detail design '정본의 design 절')";;
        *) env_error "consensus-loop design 실패 (exit $rc)$(consensus_failure_note)";;
      esac;;

    impl)
      # 구현 계약은 정본의 IMPL 절이다 — 설계만 합의된 정본(stage DESIGN)이면 오케스트레이터가 초안으로 IMPL 레코드를 더한다. 검증자를 부르기 전에 전체를 검사한다(모델 0회).
      [ "$(contract_stage)" = IMPL ] \
        || stop_need_docs IMPL_DOCS_MISSING "합의된 설계의 정본(stage DESIGN)에 구현 계약이 없다 — feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-draft 로 초안($ROOT/$CONTRACT_DRAFT)을 받아 implementation·approach·units 레코드를 더하고 stage IMPL 로 올린 뒤 재실행(템플릿 $SKILL_DIR/templates/feature-contract.toon)"
      contract_feature_id_required
      contract_rc=0; contract_stage_gate IMPL "$CONTRACT_FEATURE_ID" || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        1) stop_need_docs CONTRACT_INVALID "계약 정본이 impl 게이트(check --stage IMPL)를 통과하지 못했다(검증자 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 impl 게이트 검사 실패($CONTRACT_FILE)";;
      esac
      : > "$WORK_DIR/consensus-failure.txt" || env_error "합의 실패 사유 파일 초기화 실패"
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" bash "$SKILL_DIR/scripts/consensus-loop.sh" impl; rc=$?; set -e
      native_propagate_rc "$rc"
      case $rc in
        0) consensus_exit0_note impl
           # 상위 계약이 정상 재합의로 다시 확정됐다 — 그 전 문서 위에서 기록된 pending gap 은 밑바탕이 달라졌으므로 재개 대상이 아니다(SUPERSEDED 로 보존).
           # 그 unit 은 변경 계약으로 다시 돈다. 옛 doc-gap-resume.json 으로 이 재합의를 건너뛰거나, 재합의 뒤 옛 gap 대기로 되돌아가지 않는다.
           if doc_gap_pending && ! doc_gap_base_consensus_valid; then
             log "impl 재합의 완료 — 이전 문서 위의 pending gap($(doc_gap_next_step), $(doc_gap_field '[.gaps[].key] | join(",")'))을 SUPERSEDED 로 남긴다"
             doc_gap_supersede "impl 재합의로 밑바탕 문서가 다시 확정됨" || env_error "doc-gap-resume.json 갱신 실패"
           fi
           STAGE=worker;;
        2) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json" | sed 's/MAX_ROUNDS_EXCEEDED/MAX_ROUNDS/')" "구현 문서 합의 중단 — ASK_USER 면 해당 이슈의 user_question·options 를, 그 외엔 state.json.review 의 쟁점을 사용자에게 보고. $(escalation_detail impl '정본의 implementation·approach 절')";;
        *) env_error "consensus-loop impl 실패 (exit $rc)$(consensus_failure_note)";;
      esac;;

    worker)
      if [ -n "$BRANCH" ] && [ "$(git rev-parse --abbrev-ref HEAD)" != "$BRANCH" ]; then
        git rev-parse --verify -q "$BRANCH" >/dev/null && git checkout "$BRANCH" || git checkout -b "$BRANCH"
      fi
      # 실행 projection(feature-scope.json·implementation-units.json)은 계약 정본에서 만든다(설계 4.9) — write-set 검사·리뷰 diff·승인 지문의 기준.
      # lock 이 없으면 결과가 다를 때 원본을 다시 쓴다. lock 이 있으면 원본·lock 을 쓰지 않고, 결과가 원본과 다르면 그 파일의 기존 사유로 멈춘다(재생성으로 가리지 않는다).
      contract_feature_id_required
      projection_dir="$WORK_DIR/.projection"
      # DOC_GAP 범위 확장으로 적용된 경로(설계 4.9·4.11)는 projection 에 합집합으로 들어간다 — 확장이 쓴 원본·lock 과 같은 바이트가 된다
      mkdir -p "$projection_dir" && doc_gap_scope_extensions_json > "$projection_dir/scope-extensions.json" || env_error "적용된 범위 확장 목록 기록 실패"
      projection_ext=""; [ "$(jq 'length' "$projection_dir/scope-extensions.json")" = 0 ] || projection_ext="$projection_dir/scope-extensions.json"
      projection_out="$(contract_project "$projection_dir" "$projection_ext" 2>&1)" && projection_rc=0 || projection_rc=$?
      case "$projection_rc" in
        0) ;;
        2) stop_need_docs CONTRACT_INVALID "계약 정본에서 실행 projection 을 만들 수 없다(워커 호출 전, 모델 0회): $(printf '%s' "$projection_out" | awk 'NR <= 20' | paste -sd' ' -) — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 projection 생성 실패: $projection_out";;
      esac
      for projection_pair in "$FEATURE_SCOPE_FILE|$FEATURE_SCOPE_LOCK|SCOPE_MANIFEST_CHANGED" "$UNITS_MANIFEST_FILE|$UNITS_MANIFEST_LOCK|UNITS_MANIFEST_CHANGED"; do
        projection_file="${projection_pair%%|*}"; projection_lock="${projection_pair#*|}"; projection_reason="${projection_lock#*|}"; projection_lock="${projection_lock%|*}"
        ! cmp -s "$projection_dir/$(basename "$projection_file")" "$projection_file" || continue
        projection_orphans="$(doc_gap_orphaned_extensions "$projection_dir/feature-scope.json")"
        [ ! -f "$projection_lock" ] || stop_need_user "$projection_reason" "$(basename "$projection_file") 가 지금 계약 정본의 projection 과 다르다 — 워커 진입 때 확정한 $(basename "$projection_lock") 뒤에 원본을 손으로 고쳤거나, 계약의 unit·IMP changes·targeted test 가 바뀌었다. 원본·lock 을 다시 쓰지 않았다. 의도한 범위·분할 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정 — spec 이 그대로인 unit 의 완료 체크포인트는 유지된다), 아니면 계약·원본을 lock 당시로 되돌린 뒤 재실행. 어느 쪽이 맞는지 파이프라인이 정하지 않는다${projection_orphans:+. [원인 후보] 원장에 사용자가 승인한 DOC_GAP 범위 확장 경로가 지금 gap 체크포인트에도 정본 projection 에도 없다: $projection_orphans — doc-gap-resume.json 을 archive 로 옮긴 명시 재시작 뒤라면 그 경로는 체크포인트와 함께 빠졌다. 유지하려면 사용자 결정 뒤 그 경로를 남은 unit 전용 IMP 의 changes 로 옮긴 초안을 수용한다(references/pitfalls.md 의 DOC_GAP 재시작 항목)}"
        cp "$projection_dir/$(basename "$projection_file")" "$projection_file.tmp" && mv "$projection_file.tmp" "$projection_file" || env_error "projection 기록 실패: $projection_file"
        log "계약 projection 갱신: $projection_file"
      done
      feature_scope_valid_file "$FEATURE_SCOPE_FILE" || env_error "feature-scope.json 형식 오류 — version $FEATURE_SCOPE_VERSION, files/new_file_roots 중 하나 이상, canonical 상대 경로(선행 ./ · 후행 / · '..' 금지)"
      # 원본을 lock 사본으로 확정한다. 이미 lock 이 있는데 원본과 다르면 사용자가 범위를 바꾼 것 — 어느 쪽이 맞는지 파이프라인이 정하지 않는다.
      # set -e 아래에서는 `f; rc=$?` 가 f 실패 시 바로 종료한다 — if/else 로 받아야 stop_need_user 에 도달한다
      if lock_feature_scope; then :; else
        lock_rc=$?
        case "$lock_rc" in
          2) stop_need_user SCOPE_MANIFEST_CHANGED "feature-scope.json 이 워커 진입 시 확정한 feature-scope.lock.json 과 다름. 의도한 범위 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정), 아니면 원본을 lock 과 같게 되돌린 뒤 재실행";;
          *) env_error "feature-scope.lock.json 생성 또는 확인 실패";;
        esac
      fi
      [ -f "$FEATURE_SCOPE_LOCK" ] && log "피처 범위 lock: $FEATURE_SCOPE_LOCK ($(jq -c '{files:(.files|length), roots:((.new_file_roots // [])|length)}' "$FEATURE_SCOPE_LOCK"))"
      # 워커 진입 직전 작업 트리를 기준선으로 한 번만 기록한다(같은 피처 동안 재사용, --new 가 아카이브).
      # 리뷰 diff 는 HEAD 가 아니라 이 기준선 대비다 — 피처 이전의 미커밋 변경을 이번 작업으로 오인하지 않는다.
      # 이 기준선은 '시점'의 증거이지 변경 '소유자'의 증거가 아니다 — 기준선 이후 변경을 근거로 원복하지 않는다(범위 밖 변경은 보존 후 중단).
      # 기준선 사전 검사가 켜져 있으면 이 tree 에서 재사용 없이 다시 돌리고, PASS 뒤에만 기준선을 기록한다(그 밖의 결과는 워커 호출 전에 멈추고 기준선을 남기지 않는다)
      if [ ! -f "$WORK_DIR/worker-baseline.tree" ]; then
        entry_tree="$(snapshot_worktree_tree)" || env_error "워커 진입 기준선 tree 계산 실패"
        [ "${BASELINE_CHECK:-1}" = 0 ] || baseline_check_run WORKER_ENTRY "$entry_tree"
        printf '%s\n' "$entry_tree" > "$WORK_DIR/worker-baseline.tree.tmp" && mv "$WORK_DIR/worker-baseline.tree.tmp" "$WORK_DIR/worker-baseline.tree" \
          || env_error "워커 진입 기준선 tree 기록 실패"
        log "워커 진입 기준선 tree: $(cat "$WORK_DIR/worker-baseline.tree")"
      fi
      # ---------- 구현 단위 직렬 실행 ----------
      # manifest 검증 → unit scope ⊆ 전체 범위(lock) → lock 확정 → units 순서대로 run_unit → 결과 합치기. 러너는 순서를 바꾸거나 건너뛰지 않는다.
      units_manifest_valid_file "$UNITS_MANIFEST_FILE" || env_error "$ROOT/$UNITS_MANIFEST_FILE(계약 projection) 형식 오류 — schemas/implementation-units.schema.json(version $UNITS_MANIFEST_VERSION)과 다르다"
      outside="$(units_scope_outside_global "$UNITS_MANIFEST_FILE" "$FEATURE_SCOPE_LOCK")"
      [ -z "$outside" ] || stop_need_docs IMPL_DOCS_MISSING "unit scope 가 feature-scope.lock.json 범위 밖($(printf '%s' "$outside" | paste -sd, -)) — unit scope 는 전체 범위의 부분집합이어야 한다. implementation-units.json(또는 feature-scope.json) 을 고친 뒤 재실행(impl 재합의)"
      if lock_units_manifest; then :; else
        lock_rc=$?
        case "$lock_rc" in
          2) stop_need_user UNITS_MANIFEST_CHANGED "implementation-units.json 이 워커 진입 시 확정한 implementation-units.lock.json 과 다름. 의도한 분할 변경이면 lock 을 지우고 재실행(impl 재합의 후 새 lock 확정 — spec 이 그대로인 unit 의 완료 체크포인트는 유지된다), 아니면 원본을 lock 과 같게 되돌린 뒤 재실행. 어느 쪽이 맞는지 파이프라인이 정하지 않는다";;
          *) env_error "implementation-units.lock.json 생성 또는 확인 실패";;
        esac
      fi
      log "구현 단위 lock: $UNITS_MANIFEST_LOCK ($(jq -r '[.units[].id] | length' "$UNITS_MANIFEST_LOCK") units: $(unit_ids | paste -sd' ' -))"
      contract_rc=0; contract_change_rebase_complete || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        3) stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL";;
        *) env_error "승인된 lock 재확정 기록(contract-change/applied/*/manifests-rebase.json) 갱신 실패";;
      esac
      # G2: 워커 진입 전 계약 전체를 기준선 tree 위에서 다시 검사하고(근거 줄 범위·targeted test argv 경로), 영향 확정이 필요한 unit 을 워커 호출 전에 정리한다 — 모델 0회
      contract_rc=0; contract_stage_gate IMPL "$CONTRACT_FEATURE_ID" "$(cat "$WORK_DIR/worker-baseline.tree")" || contract_rc=$?
      case "$contract_rc" in
        0) ;;
        1) stop_need_docs CONTRACT_INVALID "계약 정본이 워커 진입 게이트(check --stage IMPL --baseline-tree)를 통과하지 못했다(워커 호출 전, 모델 0회): $CONTRACT_GATE_DETAIL — --contract-draft 로 초안을 받아 고친 뒤 재실행";;
        *) env_error "계약 워커 진입 게이트 검사 실패($CONTRACT_FILE)";;
      esac
      units_contract_preflight apply
      unit_check_policy_preflight
      while :; do
        # 한 번의 읽기 전용 순회에서 검증된 앞부분만 묶는다. 모델·검사 호출 전에는 버린다.
        checked_prefix=""
        if ! unit_check_configured && [ -z "$CHAIN_RECOVERY_PLAN" ]; then
          checked_prefix="$(unit_checkpoint_batch prefix 2>/dev/null)" || checked_prefix=""
        fi
        for unit_id in $(unit_ids); do
          chain_unit_work_started=""; chain_restart_units=""
          if [ -n "$checked_prefix" ] && [ "${checked_prefix%%$'\n'*}" = "$unit_id" ]; then
            unit_check_require_readonly_restored "$unit_id" "$WORK_DIR/units/$unit_id"
            checked_prefix="${checked_prefix#"$unit_id"}"; checked_prefix="${checked_prefix#$'\n'}"
            log "unit $unit_id: 완료 체크포인트 유효(spec + 현재 계약 지문) — 건너뜀"
            continue
          fi
          checked_prefix=""
          if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
            if unit_done_valid "$unit_id"; then
              recovery_rc=0; chain_recovery_catch_up "$unit_id" || recovery_rc=$?
              [ "$recovery_rc" = 0 ] || chain_recovery_stop_verdict "$unit_id" "$recovery_rc" PROGRESS_MISMATCH "$(chain_recovery_result_dir)/progress.json" "$WORK_DIR/units/$unit_id/done-tree.json"
              [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 직전 복구 완료의 증거를 확인할 수 없습니다."
            else
              recovery_rc=0; chain_recovery_source_permitted "$unit_id" || recovery_rc=$?
              if [ "$recovery_rc" = 1 ] && { [ -e "$(native_pending_file)" ] || [ -L "$(native_pending_file)" ]; }; then chain_recovery_stop_verdict "$unit_id" 1 NATIVE_REQUEST_PENDING "$(native_pending_file)"
              elif [ "$recovery_rc" != 0 ]; then chain_recovery_stop_verdict "$unit_id" "$recovery_rc" SOURCE_CHANGED "$(chain_recovery_result_dir)/plan.json" "$(chain_recovery_result_dir)/progress.json"; fi
              if [ "$recovery_rc" = 0 ] && read -r recovery_mode recovery_link < <(chain_recovery_loop_link "$unit_id"); then
                chain_recovery_stop_at "$unit_id" "$recovery_mode" 1 RECORD_SYMLINKED "$recovery_link"
                stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 복구 기록 경로가 링크로 바뀌었습니다. 링크를 따라 쓰지 않았고 워커·검사 호출은 시작하지 않았습니다. $(chain_recovery_verdict_text)"
              fi
              [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 소스가 승인하거나 마지막으로 검증한 복구 상태와 다릅니다. 작업은 보존했고 워커·검사 호출은 시작하지 않았습니다."
              chain_unit_work_started=1
            fi
          fi
          run_unit "$unit_id"
          [ -z "$chain_restart_units" ] || continue 2
          if [ -n "$CHAIN_RECOVERY_PLAN" ] && [ -n "$chain_unit_work_started" ]; then
            recovery_rc=0; chain_recovery_progress_record "$unit_id" || recovery_rc=$?
            [ "$recovery_rc" = 0 ] || chain_recovery_stop_verdict "$unit_id" "$recovery_rc" PROGRESS_MISMATCH "$(chain_recovery_result_dir)/progress.json" "$WORK_DIR/units/$unit_id/done.json"
            [ "$recovery_rc" = 0 ] || stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "unit $unit_id: 현재 복구 진도와 증거를 확정하지 못했습니다."
          fi
        done
        # 같은 실행 안에서 앞 unit 의 계약이 바뀌었을 수 있다 — 전체 review 로 넘기기 전에 모든 완료 체크포인트를 현재 계약으로 다시 본다
        require_units_contract_current review
        recovery_finish_rc=0
        if [ -n "$CHAIN_RECOVERY_PLAN" ]; then
          chain_recovery_finish_units || recovery_finish_rc=$?
          case "$recovery_finish_rc" in
            0) ;;
            3) continue;; # one formerly provisional unit became invalid; retire and rerun it
            *) chain_recovery_stop_verdict "" 1 FINAL_CHECK_UNSETTLED "$(chain_recovery_result_dir)"
               stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 완료 기록을 확정하지 못했습니다. 리뷰와 최종 검증으로 넘기지 않았습니다. $(chain_recovery_verdict_text)";;
          esac
        fi
        break
      done
      # 모든 unit 완료 → unit 별 워커 결과를 전체 review 입력(worker-result.json)으로 합친다. 최종 품질 승인은 여기가 아니라 전체 review/verify 다.
      { for unit_id in $(unit_ids); do cat "$WORK_DIR/units/$unit_id/worker-result.json"; done; } \
        | jq -s '{status:"DONE", undecided:[], delegated_choices:(map(.delegated_choices[])), tests:(map(.tests[])), context_updates:{upsert:[],remove:[]}}' > "$WORKER_RESULT.tmp" \
        && mv "$WORKER_RESULT.tmp" "$WORKER_RESULT" || env_error "unit 결과 합치기 실패"
      log "모든 구현 단위 완료 (delegated_choices $(jq '.delegated_choices|length' "$WORKER_RESULT")건) — 전체 review 로"
      # unit 워커 DOC_GAP 을 사용자가 해결한 뒤 그 unit 부터 다시 돌아 전부 끝났다 → 사용자 해결 provenance 는 RESOLVED 로 남는다(지문은 그대로 유효)
      if [ "$(doc_gap_next_step)" = WORKER_PENDING ] && [ -n "$(doc_gap_field '.unit_id')" ]; then doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"; fi
      STAGE=review;;

    doc-gap)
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
        WAITING_USER)
          unanswered="$(doc_gap_unanswered)"
          if [ -n "$unanswered" ]; then
            log "사용자 결정 대기 중 — 답 없는 gap: $(printf '%s' "$unanswered" | paste -sd, -)"; doc_gap_report
            gap_guide="$(doc_gap_scope_extension_hint)"; [ -n "$gap_guide" ] || gap_guide=" $(decision_record_guide DOC_GAP)"
            stop_need_user "$gap_reason" "구현 중 발견된 미결정 사항 — 사용자 결정이 최종이며 검증자·디자이너를 다시 부르지 않는다. 각 gap 의 답을 --record-decision 으로 원장($ROOT/$DECISIONS_JOURNAL)에 기록하고(빈 답·플레이스홀더 불가) 그 결정을 담은 approach DEC 를 추가·수정해 resolved_gap_refs 에 그 gap key 를 넣은 초안(--contract-draft)으로 정본에 반영한 뒤 재실행. 답 없는 gap: $(printf '%s' "$unanswered" | paste -sd, -). 항목: $(doc_gap_open_detail "$unanswered").$gap_guide"
          fi
          doc_gap_approach_synced \
            || stop_need_user "$gap_reason" "모든 gap 에 답은 있지만 정본에 반영되지 않았다 — gap key($(doc_gap_field '[.gaps[].key] | join(", ")'))마다 그 key 를 resolved_gap_refs 에 가진 approach DEC 가 gap 기록 뒤 추가·수정돼야 한다($(_doc_gap_sync_json | jq -r '[.violations[] | select(.rule == "DOC_GAP_UNSYNCED") | .message] | join(" ; ")')). 사용자 결정을 DEC 에 반영한 초안을 수용(동기화)한 뒤 재실행. 러너·디자이너가 대신 쓰지 않는다"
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
          log "DOC_GAP 사용자 결정 확인 ($(doc_gap_field '[.gaps[].key] | join(",")')) — DEC 동기화·source tree 불변 — 검증자·디자이너 없이 워커로"
          continue;;
        WORKER_PENDING)
          if [ -n "$gap_unit" ]; then
            # unit 워커 DOC_GAP: 그 unit 은 완료 처리되지 않았으므로 일반 worker stage 가 첫 미완료 unit(= 그 unit)부터 직렬로 이어간다
            log "unit $gap_unit 부터 워커 재개(앞선 완료 unit 은 건너뜀)"; STAGE=worker; continue
          fi
          if [ -z "$gap_review" ]; then
            # verify 의 worker-fix 가 낸 미결정: 결정이 정본 DEC 에 반영됐으므로 verify 로 돌아가 테스트 → 필요하면 worker-fix 가 다시 돈다
            # 빠른 검사가 설정돼 있으면 review 로 간다 — 이 미결정은 리뷰 전 빠른 검사 수정(worker-check-fix)이 낸 것일 수 있고(아직 승인이 없다),
            # verify 의 worker-fix 가 낸 것이어도 수정된 코드는 검사 → 리뷰를 다시 지나야 한다. 미설정이면 종전대로 verify(승인 지문이 stale 이면 거기서 review 로).
            doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"
            if fast_check_configured; then STAGE=review; else STAGE=verify; fi
            continue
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
              doc_gap_set_step REVIEW_PENDING "$cur_tree" || env_error "doc-gap-resume.json 갱신 실패"; STAGE=review; continue;;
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
          STAGE=review; continue;;
        REVIEW_PENDING)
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
          STAGE=review; continue;;
        *) STAGE=worker; continue;;
      esac;;

    review)
      # 리뷰어를 부르기 전에 완료 unit 의 정적 검사 증거가 지금의 코드에 대한 것인지 확인한다(모델 0회 — 아니면 그 unit 의 검사만 재실행, 위반이면 사용자에게).
      unit_checks_refresh "review 진입"
      # --new-review-attempt 는 이 실행의 첫 리뷰 루프 호출에만 전달한다(verify 실패 뒤의 재리뷰까지 새 시도로 만들지 않는다)
      set +e; FEATURE_RELEASE_VERIFIED_BY="$$" FEATURE_REVIEW_NEW_ATTEMPT="$NEW_REVIEW_ATTEMPT" bash "$SKILL_DIR/scripts/impl-review-loop.sh"; rc=$?; set -e
      NEW_REVIEW_ATTEMPT=0
      native_propagate_rc "$rc"
      case $rc in
        0)
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_set_step RESOLVED || env_error "doc-gap-resume.json 갱신 실패"
          STAGE=verify;;
        2)
          # 리뷰 루프가 수정자까지 돌린 뒤 사용자에게 돌아온다(리뷰 체크포인트는 초기화됨) — tree 가 review-gap 워커의 after tree 와 달라진 것은 정상이므로 진행 사실을 남긴다
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          case "$(jq -r '.status' "$WORK_DIR/state.json")" in
            # 교착·한도는 합의 단계 에스컬레이션이 아니다 — 리뷰 루프가 남긴 review-escalation-resume.json 에 --review-resolution 으로 답한다
            DEADLOCK|MAX_ROUNDS_EXCEEDED|REVIEW_ESCALATION) stop_need_user REVIEW_ESCALATION "$(review_escalation_detail)";;
            REVIEW_RESOLUTION_STALE) stop_need_user REVIEW_RESOLUTION_STALE "수용한 리뷰 결정의 전제가 새 attempt 연결 전에 바뀌었다: $(review_escalation_drift | paste -sd, -) — 되돌리고 재실행하거나 --new-review-attempt. 모델 0회";;
            REVIEW_CONTRACT_CHANGE_PENDING) stop_need_user REVIEW_CONTRACT_CHANGE_PENDING "CONTRACT_CHANGE 로 답했지만 계약 입력이 그대로다 — 기존 계약 변경 절차로 바꾼 뒤 재실행. 모델 0회";;
            REVIEW_ESCALATION_CORRUPT) stop_need_user REVIEW_ESCALATION_CORRUPT "$(review_escalation_corrupt_detail)";;
            REVIEW_RESOLUTION_TAMPERED) stop_need_user REVIEW_RESOLUTION_TAMPERED "리뷰 결정 기록(원장·대기 기록·attempt 연결)이 맞지 않는다 — $WORK_DIR/live.log 의 [STOP] 사유를 보고 호출 전 상태로 되돌린 뒤 재실행. 자동 복구 없음";;
            *) stop_need_user "$(jq -r '.status' "$WORK_DIR/state.json")" "구현 리뷰 중단 — state.json.review 의 남은 이슈를 사용자에게 보고";;
          esac;;
        3)
          # 리뷰어 DOC_GAP: 사용자 결정. 루프가 doc-gap-resume.json(WAITING_USER, 리뷰·source tree 포함)을 남겼다 — impl 재합의 없음.
          log "리뷰어 DOC_GAP — 사용자 결정 필요:"; doc_gap_report
          stop_need_user REVIEW_DOC_GAP "리뷰어가 구현 중 미결정 solution shape 를 보고함($(jq -r '.issues' "$WORK_DIR/state.json")) — 사용자 결정이 최종이며 검증자·디자이너·impl 재합의 없이 review-gap 워커 1회(DOC_GAP 결정 + 같은 리뷰의 FIX_CODE $(jq -r '[.issues[] | select(.action=="FIX_CODE") | .id] | join(",")' "$(jq -r '.review' "$WORK_DIR/state.json")")) → 리뷰로 간다. 각 issue 의 답을 --record-decision 으로 원장($ROOT/$DECISIONS_JOURNAL)에 기록하고 그 결정을 담은 approach DEC(resolved_gap_refs 에 그 gap key)를 초안으로 정본에 반영한 뒤 재실행(gap key 는 항목에 표기된 값 그대로 — 보통 issue id, 앞선 gap 과 겹치면 @N 이 붙는다). 항목: $(doc_gap_field '[.gaps[] | "[\(.key)] \(.question) (options: \(.options|join(" | ")); refs: \(.refs|join(", ")); impact: \(.impact))"] | join(" ; ")'). $(decision_record_guide DOC_GAP)";;
        4)
          # 리뷰어 출력 계약 위반: 승인도 수정 요청도 아니다. 루프가 원본·진단·입력 지문을 reviews/invalid-review.json 에 남겼고 재실행은 리뷰어 0회다.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          stop_need_user REVIEW_OUTPUT_INVALID "리뷰어 출력이 계약에 어긋나 수용하지 않음(attempt $(jq -r '.attempt' "$WORK_DIR/state.json") round $(jq -r '.round' "$WORK_DIR/state.json"), invocation $(jq -r '.invocation_id' "$WORK_DIR/state.json")) — $(jq -r '.why' "$WORK_DIR/state.json"). 위반: $(jq -r '[.errors[] | "[\(.rule_id)] issue=\(if .issue_id=="" then "-" else .issue_id end) field=\(.field) observed=\(.observed)"] | join(" ; ")' "$WORK_DIR/state.json"). 같은 프롬프트를 같은 세션에 재전송하지 않는다 — 그대로 재실행하면 모델 호출 0회로 같은 진단이 나온다. 복구: ① 검사기 버그였으면 고친 뒤 재실행(저장된 출력을 로컬 재검증) ② 새 리뷰가 필요하면 '--new-review-attempt' 를 붙여 재실행(새 attempt Round 1, 새 세션 — 이전 미수용 세션·resume marker 는 건드리지 않는다). 기록: $WORK_DIR/reviews/invalid-review.json, 원본: $(jq -r '.review' "$WORK_DIR/state.json")";;
        5)
          # 프로젝트 빠른 검사 규칙 위반: 리뷰어는 호출되지 않았다(리뷰 체크포인트 그대로). 리뷰 JSON 이 없으므로 수정자(입력 계약 = 리뷰 JSON)를 쓰지 않고,
          # verify 실패와 같은 형태로 기존 워커 수정 1회(진단 로그 = TEST_LOG) → review 재진입 → 루프가 검사부터 다시 → 통과한 코드만 리뷰어로 간다.
          # 한도는 MAX_TEST_RETRIES 를 재사용하되 verify 재시도와 따로, 피처 전체에 누적해 센다(통과해도 되돌리지 않는다 — 수정자가 위반을 반복해 만드는 순환을 끊는다). 끝난 수정 턴만 센다.
          # 범위 밖 수정·index 변경·기준선 변조·미결정(UNDECIDED → 사용자)·결과 불확실은 run_worker 의 기존 게이트가 그대로 처리한다.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          fc_log="$(jq -r '.log' "$WORK_DIR/state.json")"; fc_record="$(jq -r '.record' "$WORK_DIR/state.json")"
          [ "$FAST_CHECK_RETRIES" -lt "$MAX_TEST_RETRIES" ] \
            || stop_need_user FAST_CHECK_RETRIES_EXHAUSTED "프로젝트 빠른 검사($(fast_check_cmd))의 규칙 위반이 자동 수정 한도(MAX_TEST_RETRIES=$MAX_TEST_RETRIES, 피처 누적 — 이미 ${FAST_CHECK_RETRIES}회 사용) 뒤에도 남아 있다 — 리뷰어를 부르지 않았고 추가 자동 수정도 하지 않는다. 진단 원본: $fc_log (기록: $fc_record, 이전 실행: $WORK_DIR/fast-check/history.jsonl). 복구: 진단이 가리키는 위반을 feature-scope 범위 안에서 직접 고치거나, 규칙·검사 명령 쪽이 틀렸으면 프로젝트의 검사 설정을 고친 뒤 같은 명령으로 재실행 — 검사부터 다시 돌고 통과해야 리뷰로 간다. 규칙이 합의 문서·conventions 와 충돌하면 어느 쪽이 맞는지 사용자가 정한다. 체크포인트·run-state·지문을 지우거나 고쳐서 넘기지 않는다"
          fc_tag="check-fix-$(printf '%02d' "$((FAST_CHECK_RETRIES + 1))")"
          write_state review RUNNING "" "$fc_tag ($((FAST_CHECK_RETRIES + 1))/$MAX_TEST_RETRIES)"
          log "빠른 검사 규칙 위반 → 워커 수정 $((FAST_CHECK_RETRIES + 1))/$MAX_TEST_RETRIES (진단 $fc_log) → 재검사"
          # 후속 경계 세션 교체 판단: 이번 턴의 진행 기록·이전 기록 이동 전(결속 근거에 닫힌 이전 check-fix 기록이 들어간다)
          ensure_feature_worker_session
          worker_rotation_followup_boundary check-fix
          # 같은 tag 의 이전 시도(사용자 결정으로 끝난 UNDECIDED 턴 등)가 남긴 tree 기록을 이번 시도의 것으로 오인하지 않게 옮겨 둔다(삭제하지 않는다)
          fc_stamp="$(date '+%Y%m%d-%H%M%S')"
          for fc_old in "$WORK_DIR/$fc_tag-before.tree" "$WORK_DIR/$fc_tag-after.tree" "$WORK_DIR/$fc_tag-merge-base.json"; do
            [ ! -f "$fc_old" ] || mv "$fc_old" "$fc_old.prev-$fc_stamp" || env_error "이전 수정 턴 기록 보존 실패: $fc_old"
          done
          # 호출 직전에 진행 기록을 남긴다 — 이 뒤 어디서 멈추든(러너 강제 종료 포함) 다음 실행이 check_fix_pending_resolve 로 이 턴의 완료·범위를 먼저 판정한다
          # 확정을 멱등하게 만드는 두 입력을 함께 남긴다: 호출 전 한도 값(retries_before)과 호출 전 worker-result.json 사본(병합의 왼쪽)
          cp "$WORKER_RESULT" "$WORK_DIR/$fc_tag-merge-base.json.tmp" && mv "$WORK_DIR/$fc_tag-merge-base.json.tmp" "$WORK_DIR/$fc_tag-merge-base.json" \
            || env_error "호출 전 worker-result.json 사본 기록 실패: $WORK_DIR/$fc_tag-merge-base.json"
          jq -n --arg tag "$fc_tag" --arg log "$fc_log" --arg now "$(date '+%FT%T%z')" --argjson retries_before "$FAST_CHECK_RETRIES" \
            '{version:1, active:true, tag:$tag, check_log:$log, retries_before:$retries_before, started_at:$now}' > "$CHECK_FIX_PENDING.tmp" \
            && mv "$CHECK_FIX_PENDING.tmp" "$CHECK_FIX_PENDING" || env_error "check-fix.pending.json 기록 실패"
          TEST_LOG="$fc_log" RUN_TAG="$fc_tag" NATIVE_WORKER_SITE=check-fix run_worker worker-check-fix.md
          check_fix_turn_accept "$fc_tag"
          STAGE=review; continue;;   # 수정된 코드는 검사부터 다시 — 수정 전 승인·리뷰는 지문이 달라져 재사용되지 않는다
        6)
          # 프로젝트 빠른 검사 실행 오류: 통과도 위반도 아니다. 코드 수정으로 풀 수 없으므로 워커·수정자를 부르지 않고 사용자에게 돌려보낸다(재실행 = 검사부터).
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          stop_need_user FAST_CHECK_ERROR "프로젝트 빠른 검사($(fast_check_cmd))를 끝까지 실행하지 못했다 — $(jq -r '.kind' "$WORK_DIR/state.json"): $(jq -r '.detail' "$WORK_DIR/state.json"). 통과·생략·규칙 위반 어느 것으로도 처리하지 않았고 리뷰어·수정자·워커를 부르지 않았다(자동 코드 수정 없음). 로그: $(jq -r '.log' "$WORK_DIR/state.json"), 기록: $(jq -r '.record' "$WORK_DIR/state.json"). 복구(kind 별): COMMAND_NOT_RUNNABLE = 도구 설치·경로·실행 권한 확인 / TIMEOUT = 검사 범위를 줄이거나(FAST_CHECK_CHANGED_FILES) config.sh 의 FAST_CHECK_TIMEOUT_SEC 조정 / UNEXPECTED_EXIT·NO_DIAGNOSTICS = 명령이 0(정상)·1(위반 + 진단 출력)·그 외(오류) 계약을 따르도록 프로젝트 어댑터를 고친다 / INVALID_CONFIG = FAST_CHECK_TIMEOUT_SEC 를 양의 정수로 / WORKTREE_MODIFIED = 검사가 파일을 바꿨다: 기록의 modified_paths 를 확인해 되돌릴지 유지할지 사용자가 정하고(자동 원복 없음) 명령에서 자동 수정·포매팅을 뺀다 / INDEX_MODIFIED = 검사가 git index 를 바꿨다: index 를 검사 전 상태로 직접 되돌린다(자동 복구 없음) — 되돌리기 전의 재실행은 검사 명령을 실행하지 않고 다시 멈춘다. 고친 뒤 같은 명령으로 재실행하면 검사부터 다시 돈다. FAST_CHECK_CMD 를 비워 검사를 끄는 것은 사용자가 명시적으로 정할 때만"
          ;;
        7)
          # 수정자가 완료 unit 의 검사 대상 코드를 바꿨다: 리뷰 루프가 다음 리뷰어를 부르기 전에 돌려보냈다(체크포인트 = 다음 라운드 REVIEWER_PENDING).
          # review 재진입의 unit_checks_refresh 가 그 unit 의 검사만 다시 돌린다(모델 0회) — 통과하면 같은 attempt 의 리뷰어부터, 위반이면 UNIT_CHECK_STALE_VIOLATION.
          [ "$(doc_gap_next_step)" != REVIEW_PENDING ] || doc_gap_mark_review_progressed || env_error "doc-gap-resume.json 갱신 실패"
          log "수정자 변경 뒤 Unit 정적 검사 증거가 낡음(unit $(jq -r '.unit' "$WORK_DIR/state.json"): $(jq -r '.why' "$WORK_DIR/state.json")) → 리뷰어 호출 전에 검사만 재실행"
          STAGE=review; continue;;
        *) env_error "impl-review-loop 실패 (exit $rc)";;
      esac;;

    verify)
      require_units_contract_current verify
      if ! verify_approved_fingerprint; then
        STALE_COUNT=$((STALE_COUNT + 1))
        [ "$STALE_COUNT" -ge 2 ] && stop_need_user APPROVAL_STALE_REPEATED "승인 후 작업 트리가 반복 변경됨 — 외부 변경 원인 확인 필요"
        log "승인 지문 불일치 → 재리뷰"; STAGE=review; continue
      fi
      STALE_COUNT=0
      # 승인된 코드가 완료 unit 의 정적 검사 증거와 같은 코드인지 확인한다 — 리뷰 루프 안에서 수정자가 이미 검사한 코드를 고쳤으면 그 unit 의 검사만 다시 돌린다(모델 0회).
      unit_checks_refresh "verify 진입"
      # ---------- 위험도별 추가 검증(선택 — RISK_VERIFY_CMD, 엔진은 scripts/fast-check.sh 의 risk_verify_run) ----------
      # 리뷰 승인(승인 지문 유효) 뒤, 전체 TEST_CMD 앞에서 프로젝트 명령 하나가 변경의 위험도를 판정하고 필요한 추가 검증을 직접 수행한다. 하네스는 위험도 규칙을 모른다.
      # 성공 캐시는 없다 — verify 에 들어올 때마다(수정 뒤 재승인, 재개 포함) 지금의 승인된 코드로 다시 실행한다. 새 모델 호출·새 수정 루프도 없다:
      #   PASS / SKIPPED(미설정) → 종전대로 TEST_CMD
      #   VIOLATION → TEST_CMD 실패와 같은 경로·같은 한도(MAX_TEST_RETRIES, test_retries 공유): 기존 worker-fix 1회 → review(재승인 필수) → verify(재검증)
      #   ERROR(도구 누락·타임아웃·읽기 전용 위반·결과 JSON 없음/형식 오류) → 자동 수정 없이 사용자(RISK_VERIFY_ERROR)
      #   NEEDS_USER(위험도 UNKNOWN / needs_human) → 자동 수정·모델 추측 없이 사용자(RISK_VERIFY_NEEDS_USER)
      rv_rc=0; risk_verify_run "verify (승인 $(cat "$WORK_DIR/approved.fingerprint" | cut -c1-12))" || rv_rc=$?
      case "$rv_rc" in
        0) log "위험도별 추가 검증 통과 — risk_level $(jq -r '.risk_level' "$CHECK_RECORD"), 실행한 검증 $(jq -c '[.checks[]? | "\(.name // "?")=\(.status // "?")"]' "$CHECK_RECORD")";;
        10) ;;
        20)
          rv_level="$(jq -r '.risk_level // "UNKNOWN"' "$CHECK_RECORD")"
          log "위험도별 추가 검증 실패(규칙·검증 위반, risk_level $rv_level) — $CHECK_LOG"
          [ "$TEST_RETRIES" -ge "$MAX_TEST_RETRIES" ] && stop_need_user RISK_VERIFY_RETRIES_EXHAUSTED "위험도별 추가 검증(${RISK_VERIFY_CMD:-})의 위반이 자동 수정 한도(MAX_TEST_RETRIES=$MAX_TEST_RETRIES, 최종 테스트 수정과 공유 — 이미 ${TEST_RETRIES}회 사용) 뒤에도 남아 있다(risk_level $rv_level) — TEST_CMD 를 실행하지 않았고 DONE 이 아니다. 진단 원본: $CHECK_LOG (기록: $CHECK_RECORD, 이전 실행: $WORK_DIR/risk-verify/history.jsonl). 복구: 진단이 가리키는 문제를 feature-scope 범위 안에서 직접 고치거나(고친 코드는 재리뷰·재검증을 지난다) 검증 명령 쪽이 틀렸으면 프로젝트 설정을 고친 뒤 같은 명령으로 재실행. 체크포인트·run-state·지문을 지우거나 고쳐서 넘기지 않는다"
          # 기존 worker-fix 프롬프트(세션 계약 지문에 포함 — 바꾸지 않는다)의 ${TEST_LOG} 로 진단 묶음을 넘긴다. 수정 뒤 기존 승인은 무효 → 재리뷰 → verify 재진입 시 재검증.
          rv_diag="${CHECK_LOG%.log}.diag.log"
          {
            echo "[RISK VERIFY DIAGNOSTICS] Diagnostic bundle built by the runner. After review approval, the project risk-based extra verification (${RISK_VERIFY_CMD:-}) reported violations (risk_level $rv_level; the full test has not run yet)."
            echo "Fix rules: fix only the problems the diagnostics point at, in code. Do not edit the verification command · verification script · rule/config files, or make the verification skip, to pass or avoid it. However, a rule/config file change that the agreed documents (implementation · approach sections) explicitly require and that is inside the feature-scope.json scope is normal implementation (implement it as is). If the agreed contract and a verification rule conflict, do not decide at will; report UNDECIDED. If the fix requires a product policy or design decision, do not decide at will; report UNDECIDED."
            echo "Verifications run: $(jq -c '.checks // []' "$CHECK_RECORD")"
            echo "Raw verification output: $CHECK_LOG"
            ! check_plan_enabled || echo "Check plan (which checks run when · declared rule paths): $WORK_DIR/check-plan.json — look at it only when needed."
            echo
            check_digest_section "$CHECK_LOG" "$([ ! -f "$(check_digest_path "$CHECK_LOG")" ] || check_digest_path "$CHECK_LOG")" || :
          } > "$rv_diag.tmp" && mv "$rv_diag.tmp" "$rv_diag" || env_error "위험도별 검증 진단 묶음 기록 실패: $rv_diag"
          ensure_feature_worker_session
          worker_rotation_followup_boundary verify-fix
          TEST_RETRIES=$((TEST_RETRIES + 1))
          write_state verify RUNNING "" "worker-fix $TEST_RETRIES/$MAX_TEST_RETRIES (risk-verify)"
          TEST_LOG="$rv_diag" WORKER_CALL_REASON=verify_fix_risk NATIVE_WORKER_SITE=verify-fix run_worker worker-fix.md
          STAGE=review; continue;;   # 워커 수정 후 기존 승인은 무효 → 재리뷰 필수 → 승인되면 verify 가 검증부터 다시 한다
        30) stop_need_user RISK_VERIFY_ERROR "위험도별 추가 검증(${RISK_VERIFY_CMD:-})을 끝까지 실행하지 못했다 — $CHECK_KIND: $CHECK_DETAIL. 통과·생략·위반 어느 것으로도 처리하지 않았고 워커·리뷰어를 부르지 않았으며 TEST_CMD 도 실행하지 않았다(DONE 아님, 자동 코드 수정 없음). 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 복구(kind 별): RESULT_INVALID = 명령이 exit 0 일 때 \$RISK_VERIFY_RESULT 에 {\"risk_level\":\"LOW|MEDIUM|HIGH|CRITICAL|UNKNOWN\", \"checks\":[{\"name\":…,\"status\":\"PASS|FAIL|SKIPPED\"}]} 를 쓰도록 프로젝트 어댑터를 고친다(결과가 없으면 위험도를 LOW 로 가정하지 않는다) / RESULT_INCONSISTENT = exit 0 인데 checks 에 FAIL 이 있다: 실패한 검증이 있으면 명령이 exit 1 + 진단을 내도록 어댑터를 고친다(코드 위반으로 처리하지 않았다 — 워커 수정 없음) / COMMAND_NOT_RUNNABLE = 도구 설치·경로·실행 권한 / TIMEOUT = RISK_VERIFY_TIMEOUT_SEC 조정 또는 검증 범위 축소 / UNEXPECTED_EXIT·NO_DIAGNOSTICS = 0(정상)·1(위반 + 진단 출력)·그 외(오류) 계약 / INVALID_CONFIG = RISK_VERIFY_TIMEOUT_SEC 를 양의 정수로 / WORKTREE_MODIFIED = 검증이 소스를 바꿨다: 기록의 modified_paths 를 확인해 되돌릴지 사용자가 정하고(자동 원복 없음 — 범위 안 변경이 남으면 승인 지문이 달라져 재리뷰를 지난다) 명령이 작업 트리 밖(임시 디렉터리)에서 산출물을 만들게 고친다 / INDEX_MODIFIED = 검증이 git index 를 바꿨다: index 를 검증 전 상태로 직접 되돌린다(자동 복구 없음) — 되돌리기 전의 재실행은 검증 명령·모델 호출 0회로 다시 멈춘다. 고친 뒤 같은 명령으로 재실행하면 검증부터 다시 돈다. RISK_VERIFY_CMD 를 비워 검증을 끄는 것은 사용자가 명시적으로 정할 때만";;
        40) stop_need_user RISK_VERIFY_NEEDS_USER "위험도별 추가 검증(${RISK_VERIFY_CMD:-})이 자동으로 통과시킬 수 없는 결과를 냈다 — $CHECK_KIND: $CHECK_DETAIL. 위험도를 LOW 로 가정하지 않았고 모델에게 판정·수정을 맡기지 않았으며 TEST_CMD 도 실행하지 않았다(DONE 아님). 판정 근거: $(jq -c '.reasons // []' "$CHECK_RECORD"), 실행한 검증: $(jq -c '.checks // []' "$CHECK_RECORD"), 로그: $CHECK_LOG, 기록: $CHECK_RECORD. 사용자에게 보고하고 결정을 받는다: RISK_UNKNOWN = 이 변경을 분류할 규칙을 프로젝트의 검증 명령에 추가한다 / HUMAN_REVIEW_REQUIRED = 프로젝트가 정한 확인 절차(검증 명령이 요구하는 승인 조건)를 사용자가 수행한다. 그 뒤 같은 명령으로 재실행하면 검증부터 다시 돈다. 사용자 지시 없이 RISK_VERIFY_CMD 를 비우거나 결과를 고쳐서 넘기지 않는다";;
        *) env_error "위험도별 추가 검증 헬퍼 실패(스냅샷·기록 불가, rc $rv_rc) — 검증 결과를 알 수 없으므로 진행하지 않는다";;
      esac
      # 로그 경로는 실행마다 고유해야 한다 — 같은 초에 verify 가 두 번 돌면(빠른 실패 → 수정 → 재승인) 초 단위 이름이 겹쳐,
      # append-only 기록(verify.history.jsonl)의 앞 행이 가리키는 로그를 덮어쓴다. 겹치면 -2, -3 … 을 붙인다(기존 이름 형식은 그대로).
      verify_stamp="$(date '+%Y%m%d-%H%M%S')"; verify_dup=1
      test_log="$WORK_DIR/reviews/verify-$verify_stamp.log"
      while [ -e "$test_log" ]; do verify_dup=$((verify_dup + 1)); test_log="$WORK_DIR/reviews/verify-$verify_stamp-$verify_dup.log"; done
      verify_limit="${VERIFY_TIMEOUT_SEC:-3600}"
      # 기준선 고지(baseline-notice.json)를 이 실행 앞에서 정하고 한 줄로 남긴다. 검증하는 tree 와 ignored 입력 digest(적용할 기준선이 있을 때만)는 명령보다 먼저 찍는다 — 귀속의 입력 신원이다
      verify_status_file="${test_log%.log}.status"; verify_digest=""; verify_owned=false; verify_attr='[]'
      : > "$verify_status_file" || env_error "최종 검증 명령별 종료 코드 기록 파일 생성 실패: $verify_status_file"
      baseline_notice_write || env_error "기준선 고지($BASELINE_NOTICE) 기록 실패"
      log "$(baseline_notice_line)"
      verify_tree="$(snapshot_worktree_tree)" || env_error "최종 검증 전 작업 트리 스냅샷 실패"
      if jq -e '.applicable' "$BASELINE_NOTICE" >/dev/null; then
        mkdir -p "$WORK_DIR/baseline-check" || env_error "기준선 작업 디렉터리 생성 실패"
        verify_digest="$(baseline_ignored_digest)" || verify_digest=""
      fi
      log "전체 테스트: $TEST_CMD (TEST_CMD+LINT_CMD 합산 제한 ${verify_limit}s)"
      verify_t0=$SECONDS
      # TEST_CMD 와 그 성공 뒤 LINT_CMD 를 한 번의 한도 실행(자기 프로세스 그룹)으로 감싼다 — 두 명령 문자열은 위치 인자로 넘겨 다시 인용하지 않는다.
      # 감싸는 셸은 TERM 을 미뤄(trap :) 안쪽 명령이 정리를 마치고 끝날 때까지 그룹 리더로 남는다(유예 동안 기다린다). 시작한 명령의 종료 코드는 로그 옆 .status 에 남는다
      set +e
      bounded_group_run verify "$verify_limit" 10 "${test_log%.log}.timeout" "$test_log" "$PWD" \
        env "${BASELINE_ENV_UNSET_ARGS[@]}" "FEATURE_TEST_RUN=runner:$test_log" bash -c 'trap : TERM; echo "start test" >> "$3"; bash -o pipefail -c "$1"; rc=$?; echo "exit test $rc" >> "$3"; [ "$rc" = 0 ] || exit "$rc"
          echo "[$(date "+%F %T")] [feature-run] 린트: $2"; echo "start lint" >> "$3"; bash -o pipefail -c "$2"; rc=$?; echo "exit lint $rc" >> "$3"; exit "$rc"' verify "$TEST_CMD" "$LINT_CMD" "$verify_status_file"
      set -e
      test_outcome_classify "$test_log"; rc="$BOUNDED_EXIT_CODE"
      ! baseline_role_trees_reach "$verify_tree" || verify_owned=true
      if [ "$TEST_OUTCOME" = FAIL ]; then
        verify_attr="$(baseline_attribution "$verify_status_file" "$verify_owned" "$verify_digest")" || env_error "최종 검증 실패의 기준선 귀속 계산 실패"
      fi
      # 실행 기록(append-only 증거 — 재개 판정에 쓰지 않는다): DONE 뒤 분석이 최종 검증 실패·재시도 횟수를 센다
      jq -nc --argjson rc "$rc" --arg log "$test_log" --argjson d "$((SECONDS - verify_t0))" --arg now "$(date '+%FT%T%z')" \
        --arg st "$TEST_OUTCOME" --argjson lim "$verify_limit" --arg cause "$TEST_OUTCOME_CAUSE" --arg gc "$BOUNDED_GROUP_CLEANUP" \
        --arg tree "$verify_tree" --argjson owned "$verify_owned" --slurpfile notice "$BASELINE_NOTICE" --argjson attr "$verify_attr" \
        '{status:$st, exit_code:$rc, log:$log, duration_sec:$d, at:$now, timeout_sec:$lim, cause:(if $cause=="" then null else $cause end), group_cleanup:$gc,
          tree:$tree, ownership_established:$owned, baseline:$notice[0], attribution:$attr}' >> "$WORK_DIR/reviews/verify.history.jsonl" \
        || env_error "최종 검증 실행 기록 저장 실패"
      # 시간 초과·불명 종료는 코드 위반이 아니다 — 워커·리뷰어를 부르지 않고 수정 한도도 쓰지 않은 채 사용자에게 돌려준다(review 로 돌아가지 않는다)
      verify_stop_detail="최종 verify — 로그 $test_log, 한도 ${verify_limit}s(TEST_CMD+LINT_CMD 합산), 원인 $TEST_OUTCOME_CAUSE, exit $rc, 그룹 정리 $BOUNDED_GROUP_CLEANUP. 워커·리뷰어 호출 없음, 수정 한도 차감 없음(test_retries=$TEST_RETRIES). 멈춘 원인을 확인한 뒤 같은 명령으로 재실행하면 승인 지문이 유효할 때 모델 재호출 없이 verify 부터 다시 돈다(한도는 VERIFY_TIMEOUT_SEC)"
      [ "$BOUNDED_GROUP_CLEANUP" != left ] || verify_stop_detail="$verify_stop_detail. 테스트 프로세스 그룹이 정리 뒤에도 남아 있다 — 직접 확인하라"
      verify_stop_detail="$verify_stop_detail. 마지막 출력(같은 실행의 다른 실패가 있을 수 있다): $(test_log_tail "$test_log")"
      case "$TEST_OUTCOME" in
        TIMEOUT) stop_need_user VERIFY_TIMEOUT "$verify_stop_detail";;
        INCONCLUSIVE) stop_need_user VERIFY_INCONCLUSIVE "$verify_stop_detail";;
      esac
      if [ $rc -ne 0 ]; then
        log "테스트/린트 실패 (exit $rc) — $test_log"; tail -30 "$test_log"
        # 명령별 귀속은 진단이다 — 아래 재시도 한도·다음 단계는 귀속과 무관하게 종전대로다
        verify_attr_lines="$(jq -r '.[].line' <<< "$verify_attr")"
        while IFS= read -r verify_attr_line; do [ -z "$verify_attr_line" ] || log "$verify_attr_line"; done <<< "$verify_attr_lines"
        [ "$TEST_RETRIES" -ge "$MAX_TEST_RETRIES" ] && stop_need_user TEST_RETRIES_EXHAUSTED "테스트 실패 $((TEST_RETRIES + 1))회 — $test_log. 명령별 귀속(진단 — 결과를 바꾸지 않는다): $(paste -sd' ' - <<< "$verify_attr_lines")"
        # 후속 경계 세션 교체 판단: TEST/LINT 가 작업 트리를 바꿀 수 있으므로 승인 지문을 이 자리에서 다시 확인한다(worker_rotation_followup_boundary)
        ensure_feature_worker_session
        worker_rotation_followup_boundary verify-fix
        TEST_RETRIES=$((TEST_RETRIES + 1))
        write_state verify RUNNING "" "worker-fix $TEST_RETRIES/$MAX_TEST_RETRIES"
        # 진단 묶음은 실행 기록이 있으면 늘 만든다(귀속 줄을 싣는다). 출력 요약(판정 아님)은 실패 위치 줄이 있을 때만 요약 절로, 아니면 원본 출력 절로 싣는다. verify.history.jsonl 의 log 는 원본 그대로
        verify_fix_log="${test_log%.log}.diag.log"; CHECK_DIGEST=""
        jq -nc --argjson rc "$rc" '{status:"FAIL", kind:"final-test", exit_code:$rc, timed_out:false}' > "$test_log.record.json" \
          && check_digest_write "$test_log" "$test_log.record.json" final-test \
          || log "[WARN] 최종 테스트·린트 출력 요약을 만들지 못했다 — 원본 출력으로 진행: $test_log"
        { echo "[VERIFY DIAGNOSTICS] Diagnostic bundle built by the runner. After review approval, the full test and lint failed (TEST_CMD then LINT_CMD, same log)."
          echo "Run: TEST_CMD=$TEST_CMD / LINT_CMD=$LINT_CMD = FAIL (exit $rc) — raw output: $test_log"
          echo "Baseline attribution per failing command (runner diagnostics from recorded statuses and identities only — not a verdict; the fix must still make TEST_CMD and LINT_CMD pass):"
          printf '%s\n' "$verify_attr_lines"
          ! check_plan_enabled || echo "Check plan (which checks run when · declared rule paths): $WORK_DIR/check-plan.json — look at it only when needed."
          echo
          check_digest_section "$test_log" "$CHECK_DIGEST" || :
        } > "$verify_fix_log.tmp" && mv "$verify_fix_log.tmp" "$verify_fix_log" || env_error "최종 검증 진단 묶음 기록 실패: $verify_fix_log"
        TEST_LOG="$verify_fix_log" WORKER_CALL_REASON=verify_fix_test NATIVE_WORKER_SITE=verify-fix run_worker worker-fix.md
        STAGE=review; continue   # 워커 수정 후 기존 승인은 무효 → 재리뷰 필수
      fi
      log "테스트·린트 통과"
      if ! verify_approved_fingerprint; then
        STALE_COUNT=$((STALE_COUNT + 1))
        [ "$STALE_COUNT" -ge 2 ] && stop_need_user APPROVAL_STALE_REPEATED "테스트·린트가 작업 트리를 반복 변경 — 스냅샷/자동 포맷 확인 필요"
        log "테스트·린트가 작업 트리를 바꿈 → 재리뷰"; STAGE=review; continue
      fi
      STAGE=done;;

    done)
      require_units_contract_current DONE
      write_state done DONE "" "Phase 3 승인 + 전체 테스트 통과. 커밋은 사용자 지시 시에만."
      notify_feature_done || true   # DONE 기록 성공 뒤에만, 피처당 1회 — 실패해도 exit 0 그대로
      anomaly_n="$(cli_anomaly_count)"
      [ "$anomaly_n" -eq 0 ] || log "[WARN] CLI 종료코드 불일치 복구 $anomaly_n 건 — $CLI_ANOMALY_LOG (raw exit code 는 usage.jsonl 에 그대로)"
      # [Added] 완료 보고: usage_summary 의 같은 숫자로 Claude 보고 비용 + 추정 비용(codex·claude native — API 표준 요금 환산) + 추정 불가 건수를 모두 적는다.
      # reported+estimated 는 실제 청구액이 아니다. interactive 오케스트레이터 자체 비용은 usage.jsonl 범위 밖이라 섞지 않는다. (중단 경로도 같은 함수)
      report_terminal_usage   # DONE 기록 뒤의 수집·회고·비용 출력(모델 호출 0회, 실패해도 DONE 유지)
      log "DONE"
      skill_reference_hint DONE ""
      feature_result_block 0 DONE "" ""
      exit 0;;

    *) env_error "알 수 없는 stage: $STAGE";;
  esac
done
