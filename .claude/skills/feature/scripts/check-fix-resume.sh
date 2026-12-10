#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/check-fix-resume.sh
# 빠른 검사 수정 턴(check-fix) 진행 기록의 재개 판정·수용·종결
# feature-run.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# =============================================================

check_fix_pending_active() { [ -f "$CHECK_FIX_PENDING" ] && jq -e '.active==true' "$CHECK_FIX_PENDING" >/dev/null 2>&1; }
check_fix_pending_close() { # outcome
  jq --arg o "$1" --arg now "$(date '+%FT%T%z')" '.active=false | .outcome=$o | .closed_at=$now' "$CHECK_FIX_PENDING" > "$CHECK_FIX_PENDING.tmp" \
    && mv "$CHECK_FIX_PENDING.tmp" "$CHECK_FIX_PENDING" || env_error "check-fix.pending.json 갱신 실패"
}
check_fix_session_accept() { # tag — run_worker 의 '결과 수용'(세션 확정 + 저널 동기화)을 재개 판정에서 마저 한다. 세 호출 모두 이미 끝났으면 아무것도 바꾸지 않는다
  # native: 다른 실행에서 소비된 이 호출 지점의 요청을 slot 으로 찾아 수용 표식 대상으로 둔다(못 찾으면 표식 없이 수용만)
  if [ "$(role_backend WORKER)" = claude_native ] && [ -z "${NATIVE_LAST_REQUEST_ID:-}" ]; then NATIVE_LAST_REQUEST_ID="$(native_consumed_request_id "WORKER|check-fix|$1")"; fi
  role_session_accept WORKER "$FEATURE_WORKER_SESSION" "$1 (재개 확정)" \
    || env_error "워커 세션 수용(role_session_accept) 실패 — 빠른 검사 수정 턴($1)의 세션을 확정하지 못했다. 자동 fresh 전환 없음"
  worker_session_sync_id || env_error "worker-session.json 세션 ID 동기화 실패"
  worker_session_mark_bound || env_error "worker-session.json 세션 결속(session_bound) 기록 실패"
}
check_fix_turn_accept() { # tag — 끝난 수정 턴 확정: 한도 계산 + 결과를 리뷰 입력에 합치기 + 진행 기록 닫기 (멱등 — 몇 번 불러도 한 번 반영한 것과 같다)
  local tag="$1" base="$WORK_DIR/$1-merge-base.json" retries_before
  # 한도는 '끝난 수정 턴'만 센다. 사람에게 멈춘 턴(UNDECIDED·범위 위반·결과 불확실·실행 실패)은 자동 순환이 아니다 —
  # 거기서 한도를 쓰면 사용자가 미결정에 답한 뒤 그 결정을 구현할 수정 턴이 남지 않는다.
  # 지금 값에 1 을 더하지 않고 '이 턴의 호출 전 값 + 1' 로 정한다: 한도를 저장한 뒤 진행 기록을 닫기 전에 러너가 죽으면 재실행이 같은 턴을 다시 확정한다.
  retries_before="$(jq -r --arg t "$tag" 'select(.tag==$t) | .retries_before // "" | tostring' "$CHECK_FIX_PENDING" 2>/dev/null)"
  case "$retries_before" in ''|*[!0-9]*) env_error "check-fix.pending.json 에 수정 턴($tag)의 호출 전 한도 값(retries_before)이 없다 — 이 턴을 몇 번째로 셀지 확정할 수 없다(기록을 손으로 고치지 않는다)";; esac
  [ -f "$base" ] || env_error "빠른 검사 수정 턴($tag)의 호출 전 worker-result.json 사본이 없다: $base"
  FAST_CHECK_RETRIES=$((retries_before + 1))
  write_state "$STAGE" RUNNING "" "$tag done ($FAST_CHECK_RETRIES/$MAX_TEST_RETRIES)"
  # 이 수정의 delegated_choices·tests 를 리뷰 입력(worker-result.json)에 덧붙인다 — 결과 파일($WORK_DIR/$tag-result.json)은 unit 결과를 합친 파일을 덮어쓰지 않는다.
  # 병합의 왼쪽은 지금의 worker-result.json 이 아니라 호출 전 사본이다(다시 확정해도 같은 항목이 두 번 붙지 않는다).
  jq -s '.[0] + {delegated_choices:(.[0].delegated_choices + .[1].delegated_choices), tests:(.[0].tests + .[1].tests)}' "$base" "$WORK_DIR/$tag-result.json" > "$WORKER_RESULT.tmp" \
    && mv "$WORKER_RESULT.tmp" "$WORKER_RESULT" || env_error "빠른 검사 수정 결과를 worker-result.json 에 합치지 못함"
  check_fix_pending_close DONE
}
# 이 수정 턴이 남긴 미결정 체크포인트인가: 워커 기원 · unit 아님 · 같은 결과 파일 · 그 턴의 호출 후 tree · 이 턴이 시작된 뒤에 기록됨(같은 tag 의 이전 시도가 남긴 기록과 구분)
check_fix_gap_checkpoint_recorded() { # result after_tree
  [ -n "$(doc_gap_next_step)" ] || return 1
  jq -e --arg result "$1" --arg tree "$2" --arg started "$(jq -r '.started_at // ""' "$CHECK_FIX_PENDING")" \
    '.origin=="worker" and (.unit_id // "")=="" and .result==$result and .source_tree==$tree and $started != "" and (.recorded_at // "") >= $started' "$DOC_GAP_RESUME" >/dev/null 2>&1
}
# 수정 턴이 미결정(UNDECIDED)으로 정상 종료한 직후(run_worker 가 체크포인트를 기록한 뒤, 사용자에게 돌아가기 전)에 진행 기록을 닫는다.
# 닫는 조건은 재개 판정(check_fix_pending_resolve)의 UNDECIDED 분기와 같다: 진행 기록이 이 tag 의 것이고, 사용자 결정 체크포인트가 이 턴의 결과·호출 후 tree 를 들고 있다.
# 하나라도 확인되지 않으면 열어 둔다 — 다음 실행의 재개 판정이 종전대로 판정한다(체크포인트 기록 전에 죽은 실행·이전 버전이 남긴 active 기록의 복구 경로는 그대로다).
# 한도는 쓰지 않는다(끝난 수정 턴이 아니다). 모델 호출·새 상태 파일 없음.
check_fix_pending_close_undecided() { # tag result after_tree
  check_fix_pending_active || return 0
  [ "$(jq -r '.tag // ""' "$CHECK_FIX_PENDING")" = "$1" ] || return 0
  check_fix_gap_checkpoint_recorded "$2" "$3" || return 0
  check_fix_pending_close UNDECIDED
  log "빠른 검사 수정 턴($1)은 미결정으로 끝났다 — 진행 기록을 닫는다(사용자 결정 뒤 doc-gap 경로가 이어 받는다, 한도 미소모)"
}
check_fix_pending_resolve() {
  check_fix_pending_active || return 0
  local tag before_file after_file result before after cur baseline violations path_violations
  tag="$(jq -r '.tag' "$CHECK_FIX_PENDING")"
  before_file="$WORK_DIR/$tag-before.tree"; after_file="$WORK_DIR/$tag-after.tree"; result="$WORK_DIR/$tag-result.json"
  if [ ! -f "$before_file" ]; then check_fix_pending_close NOT_STARTED; return 0; fi
  before="$(cat "$before_file")"
  cur="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패(빠른 검사 수정 턴 재개 판정)"
  # 코드를 바꾸지 않은 턴이라도 미결정(UNDECIDED)을 돌려줬으면 '아무 일도 없었다'로 닫지 않는다 — 그 질문은 아래에서 사용자 결정 경로로 보낸다
  if [ "$cur" = "$before" ] && ! { [ -f "$after_file" ] && worker_result_valid "$result" && [ "$(jq -r '.status' "$result")" = UNDECIDED ]; }; then
    log "직전 빠른 검사 수정 턴($tag)은 작업 트리를 바꾸지 않았다 — 진행 기록을 닫는다"
    check_fix_pending_close NO_CHANGE; return 0
  fi
  [ -f "$after_file" ] \
    || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 빠른 검사 수정 턴($tag)이 워커 CLI 호출 중에 중단됐고(호출 후 tree 기록 없음) 작업 트리가 호출 전 tree($before)와 다르다(현재 $cur) — 수정이 어디까지 적용됐는지 알 수 없고 범위·결과 검사도 끝나지 않았다. 그 변경을 검사·리뷰로 넘기지 않고, 같은 수정 턴을 자동 재호출하지도 원복하지도 않는다(모델 호출 0회). 변경을 확인한 뒤(git diff $before $cur) 작업 트리를 호출 전 tree 로 명시적으로 되돌리고 재실행하면 검사부터 다시 돈다. 변경을 유지하려면 사용자가 정리 방식을 명시하라(근거: $CHECK_FIX_PENDING — 이 파일을 지우거나 고쳐서 넘기지 않는다)"
  if feature_scope_present && feature_scope_valid; then
    baseline="$(read_worker_baseline_tree)" || env_error "worker-baseline.tree 가 유효한 tree 를 가리키지 않음"
    violations="$(feature_scope_violations "$before" "$cur" "$baseline")"
    [ -z "$violations" ] \
      || stop_need_user SCOPE_VIOLATION "빠른 검사 수정 턴($tag) 재개 검사: 그 턴의 호출 전 tree 이후 feature-scope 밖 경로가 바뀌어 있다($(printf '%s' "$violations" | paste -sd, -)) — 리뷰로 넘기지 않는다(모델 호출 0회). 워커 과잉 변경이면 되돌릴지 범위를 넓힐지 사용자가 결정, 다른 세션 변경이면 보존. 자동 원복 금지. 범위 밖 변경이 정리되면 재실행 시 이 턴의 결과로 이어간다"
  fi
  # 결과 계약은 run_worker 와 같은 두 검사다(구조 + undecided paths 가 실재/범위 안) — 지어낸 경로의 미결정으로 체크포인트를 만들지 않는다
  if worker_result_valid "$result"; then
    path_violations="$(worker_undecided_path_violations "$result")" || env_error "undecided paths 검사 실패: $result"
    after="$(cat "$after_file")"
    if [ -z "$path_violations" ]; then
      case "$(jq -r '.status' "$result")" in
        DONE)
          log "직전 빠른 검사 수정 턴($tag)의 유효한 DONE 결과 확인 — 범위 안 변경, 워커 재호출 없이 끝난 턴으로 확정하고 검사부터 다시 한다"
          check_fix_session_accept "$tag"
          check_fix_turn_accept "$tag"; return 0;;
        UNDECIDED)
          # 한도는 쓰지 않는다. 진행 기록은 '사용자 결정 경로가 이 미결정을 실제로 들고 있다'가 확인된 뒤에만 닫는다 —
          # 결과 JSON 만 보고 닫으면, 체크포인트 기록 전에 중단된 턴의 질문이 사라진 채 검사 → 리뷰 → DONE 으로 간다.
          if check_fix_gap_checkpoint_recorded "$result" "$after"; then
            check_fix_session_accept "$tag"
            check_fix_pending_close UNDECIDED; return 0   # 이어서 doc-gap 경로가 맡는다(답 전이면 모델 0회로 다시 NEED_USER)
          fi
          # 체크포인트가 없다(결과·호출 후 tree 저장 뒤, 체크포인트 기록 전에 중단). 그 턴의 호출 후 tree 가 그대로일 때만 run_worker 가 하려던 기록을 마저 한다.
          [ "$cur" = "$after" ] \
            || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 빠른 검사 수정 턴($tag)이 미결정(UNDECIDED)을 반환했지만 사용자 결정 체크포인트(doc-gap-resume.json)를 남기기 전에 중단됐고, 작업 트리가 그 턴의 호출 후 tree($after)와 다르다(현재 $cur) — 미결정을 어느 코드 상태 위의 질문으로 기록할지 확정할 수 없다. 미결정을 버리고 진행하지 않으며 자동 재호출·자동 원복도 없다(모델 호출 0회). 미결정 항목: $(jq -c '[.undecided[] | {location, decision_needed, options}]' "$result"). 작업 트리를 $after 로 명시적으로 되돌리고 재실행하면 미결정을 다시 기록해 사용자 결정으로 간다(근거: $CHECK_FIX_PENDING, $result — 지우거나 고쳐서 넘기지 않는다)"
          check_fix_session_accept "$tag"
          doc_gap_record_worker "$result" "" "" "$after" || env_error "doc-gap-resume.json 기록 실패(빠른 검사 수정 턴 $tag 의 미결정 복구)"
          check_fix_pending_close UNDECIDED
          log "직전 빠른 검사 수정 턴($tag)의 미결정이 체크포인트 없이 남아 있었다 — 결과 JSON 에서 다시 기록했다. 사용자 결정 필요:"; doc_gap_report
          stop_need_user UNDECIDED "빠른 검사 수정 턴($tag) 워커의 undecided 항목(중단된 실행에서 복구)을 사용자에게 질문 → 답을 --record-decision 으로 원장(decisions.jsonl)에 기록하고(명령과 입력은 이 안내 끝에 있다) → 그 결정을 담은 approach DEC 를 추가·수정해 resolved_gap_refs 에 그 key 를 넣은 초안(--contract-draft)을 수용 → 재실행(검증자·디자이너 없이 검사 → 수정 턴 재개). 단, 답이 구현 수단이 아니라 요구·외부 동작·설계 자체를 바꾸면 gap 답이 아니라 새 제품 요구다 — scope=design 결정과 request amendment·design 절 변경으로 기록한다. 항목: $(doc_gap_field '[.gaps[] | "[\(.key)] \(.question) (options: \(.options|join(" | ")); tag: \(.tag))"] | join(" ; ")'). $(decision_record_guide DOC_GAP)";;
      esac
    fi
  fi
  stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 빠른 검사 수정 턴($tag)이 작업 트리를 바꿨지만(호출 전 $before → 현재 $cur) 유효한 결과 JSON($result)이 없다 — 완료 여부를 알 수 없으므로 그 변경을 검사·리뷰로 넘기지 않고, 같은 수정 턴을 자동 재호출하지도 원복하지도 않는다(모델 호출 0회). 변경을 확인한 뒤 작업 트리를 호출 전 tree 로 명시적으로 되돌리고 재실행하면 검사부터 다시 돈다(근거: $CHECK_FIX_PENDING — 이 파일을 지우거나 고쳐서 넘기지 않는다)"
}
