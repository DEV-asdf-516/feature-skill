#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/run-gates.sh
# 계약 영향 미리 보기, 중단된 세대 교체, G0·G1(계약 정본·원장·초안)과 그 뒤의 진입 게이트
# feature-run.sh 가 source 한다(최상위 흐름을 그 자리에서 실행한다). 직접 실행하지 않는다.
# =============================================================

# ---------- --contract-impact: 계약 문서 변경의 영향 미리 보기 (읽기 전용 — 모델·검사 명령 0회, run-state·체크포인트·지문 불변) ----------
# 워커가 진입한 뒤 합의 문서를 고치면 두 가지 비용이 생긴다: ① 합의 PASS 지문은 문서 전체를 해시하므로 참조되지 않는 절·메모 한 줄도 그 단계 검증자 재합의를 부른다
# ② unit 계약 지문은 references 가 가리키는 절 본문을 해시하므로 그 절을 고치면 그 unit 이(뒤 unit 이 완료돼 있으면 사슬째) 다시 실행된다.
# 러너는 재실행하면 이 판정대로 곧장 진행한다(유료 호출 포함). 이 미리 보기는 같은 판정 함수를 호출만 해서 '지금 재실행하면 일어날 일'을 먼저 보여 준다 —
# 판정을 바꾸거나 새 상태를 만들지 않고, 의미가 같은 변경인지도 판단하지 않는다(원문으로 되돌리면 지문이 다시 맞는다). 쓰는 것은 계약 렌더링 파생물(.unit-contract/)과
# live.log 의 출력 사본, 실행 동안의 러너 락뿐이다. worktree 부트스트랩·안전 게이트 복사·run-state 기록은 하지 않는다.
# run-state 가 DONE 이면 일반 재실행은 재개 지점 결정에서 곧장 끝난다(합의·unit 을 다시 보지 않는다). 그 동작은 그대로 두고, 여기서는 아래 판정이
# '재실행하면 일어날 일'이 아니라 '문서 변경의 잠재적 영향'임을 구분해 알린다.
rebind_check_report() { # → stdout: 재결속 대상 버전이 이 피처의 기록 형식을 그대로 읽는가. 기록을 고치거나 변환하지 않고, 낡아서 다시 돌 완료는 형식의 문제가 아니다
  local rejected="" file key why pending rc record dir records
  rebind_reject() { rejected="$rejected$1"$'\t'"$2"$'\n'; }
  rebind_format() { # file 까닭 jq-조건 [jq 인자...] — 없는 기록은 통과다
    local record="$1" reason="$2" filter="$3"; shift 3
    [ -e "$record" ] || [ -L "$record" ] || return 0
    jq -es "$@" "length == 1 and (.[0] | type == \"object\" and ($filter))" "$record" >/dev/null 2>&1 || rebind_reject "$record" "$reason"
  }
  rebind_attempt_record() { # 살아 있는·보관한 시도 기록 — 이름이 정하는 형식으로 읽는다. 없는 기록은 통과, 판정이 없는 이름은 지원하지 않는다
    local record="$1" tree
    [ -e "$record" ] || [ -L "$record" ] || return 0
    if [ -L "$record" ] || [ ! -f "$record" ]; then rebind_reject "$record" "시도 기록이 일반 파일이 아니다"; return 0; fi
    case "${record##*/}" in
      done.json) rebind_format "$record" "완료 기록 형식 $UNIT_DONE_VERSION 이 아니다" '.version == $v and (.unit_id | type) == "string"' --argjson v "$UNIT_DONE_VERSION" ;;
      done-tree.json) rebind_format "$record" "완료 tree 기록 형식 1 이 아니다" '.version == 1 and (.unit_id | type) == "string" and (.completed_at | type) == "string" and (.tree | type == "string" and test("^[0-9a-f]{40,64}$"))' ;;
      worker-result.json|test-fix-[0-9][0-9]-result.json) worker_result_valid "$record" || rebind_reject "$record" "워커 시도의 결과 형식이 아니다" ;;
      before.tree|new.tree|worker-before.tree|worker-after.tree|test-fix-[0-9][0-9]-before.tree|test-fix-[0-9][0-9]-after.tree)
        tree="$(cat "$record" 2>/dev/null)" && [[ "$tree" =~ ^[0-9a-f]{40,64}$ ]] || rebind_reject "$record" "워커 시도의 tree 기록이 tree id 가 아니다" ;;
      accepted-worker|accepted-test-fix-[0-9][0-9])
        awk -F: 'NR==1 {valid=($0 ~ /^[0-9a-f]+$/ && length($0)==64)}
          NR==2 {valid=(valid && $1=="answered-gap" && $2 ~ /^[a-zA-Z0-9_-]+$/ && $3 ~ /^[0-9a-f]+$/ && length($3)==64 &&
            (NF==3 || (NF==4 && $4 ~ /^(worker|test-fix-[0-9][0-9])$/)))}
          END {exit !(valid && NR<=2)}' "$record" 2>/dev/null || rebind_reject "$record" "워커 시도의 수용 표식 형식이 아니다" ;;
      *) rebind_reject "$record" "이 버전에 판정이 없는 시도 기록이다" ;;
    esac
  }
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-invoke.sh"

  binding_read "$ROOT" || rebind_reject "$BINDING_SOURCE" "결속 형식 $BINDING_VERSION 이 아니다"
  rebind_format "$STATE" "run-state 형식 1 이 아니다" '.version == 1 and (.stage | type) == "string" and (.status | type) == "string"'

  rebind_format "$CONTRACT_STATE" "계약 상태 형식 1 이 아니다" '.version == 1 and (.journal.lines | type) == "number" and (.journal.prefix_sha256 | type) == "string"'
  if contract_legacy_detected; then rebind_reject "$WORK_DIR" "이 버전이 읽지 않는 구 Markdown 계약이다"; fi
  if [ -f "$CONTRACT_FILE" ]; then
    pending="$(contract_state_get '.pending != null')" || pending=""
    [ "$pending" = true ] || [ "$(contract_file_sha "$CONTRACT_FILE")" = "$(contract_state_get '.canonical_sha256 // ""')" ] || rebind_reject "$CONTRACT_FILE" "마지막으로 수용한 sha 와 다르다"
    rc=0; contract_stage_gate "$(contract_stage)" "$CONTRACT_FEATURE_ID" || rc=$?
    [ "$rc" = 0 ] || rebind_reject "$CONTRACT_FILE" "이 버전의 계약 검사를 통과하지 못했다: ${CONTRACT_GATE_DETAIL:-검사를 실행하지 못했다}"
  fi
  if [ -f "$DECISIONS_JOURNAL" ] || [ "$(contract_state_get '.journal.lines')" != 0 ]; then
    feature_contract journal --view all --ledger-lines "$(contract_state_get '.journal.lines')" --ledger-sha "$(contract_state_get '.journal.prefix_sha256')" "$DECISIONS_JOURNAL" >/dev/null \
      || rebind_reject "$DECISIONS_JOURNAL" "기록된 원장 앞부분과 다르거나 읽을 수 없는 줄이 있다"
  fi

  [ ! -e "$(units_manifest_file)" ] || units_manifest_valid_file "$(units_manifest_file)" || rebind_reject "$(units_manifest_file)" "unit 목록 형식 $UNITS_MANIFEST_VERSION 이 아니다"
  [ ! -e "$(feature_scope_file)" ] || feature_scope_valid || rebind_reject "$(feature_scope_file)" "범위 형식 $FEATURE_SCOPE_VERSION 이 아니다"
  for file in "$WORK_DIR"/units/*/; do
    [ -d "$file" ] || continue
    file="${file%/}"
    [ ! -L "$file" ] || rebind_reject "$file" "시도 기록 위치가 심볼릭 링크다"
    rebind_format "$file/contract/contract.json" "계약 기준 형식 $UNIT_CONTRACT_VERSION 이 아니다" '.version == $v' --argjson v "$UNIT_CONTRACT_VERSION"
    rebind_format "$file/context-updates.json" "문맥 갱신 형식 $IMPL_CONTEXT_VERSION 이 아니다" '.version == $v' --argjson v "$IMPL_CONTEXT_VERSION"
    rebind_format "$file/worker-contract.json" "워커 턴의 계약 기록을 읽을 수 없다" '(.fingerprint | type) == "string"'
    rebind_format "$file/worker-rerun-owed.json" "재실행 의무 기록 형식 1 이 아니다" '.version == 1'
    for record in "$file"/{done,done-tree}.json "$file"/{worker,test-fix-[0-9][0-9]}-result.json "$file"/before.tree "$file"/{worker,test-fix-[0-9][0-9]}-{before,after}.tree; do
      rebind_attempt_record "$record"
    done
  done
  # 복구가 옮기거나 베껴 둔 시도 기록 — 교체·해제된 세대의 것까지 본다. 게시 전에 끊긴 staging·임시 파일은 기록이 아니다
  for dir in "$WORK_DIR/recovery" "$WORK_DIR/recovery/approved" "$WORK_DIR"/recovery/approved/* "$WORK_DIR"/recovery/approved/*/results; do
    [ ! -L "$dir" ] || rebind_reject "$dir" "시도 기록 보관 위치가 심볼릭 링크다"
  done
  for dir in "$WORK_DIR"/recovery/approved/*/results; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    records="$(find "$dir" -mindepth 1)" || { rebind_reject "$dir" "시도 기록 보관 위치를 읽을 수 없다"; continue; }
    while IFS= read -r record; do
      [ -n "$record" ] || continue
      if [ -L "$record" ]; then rebind_reject "$record" "시도 기록 보관 위치가 심볼릭 링크다"; continue; fi
      case "${record#"$dir"/}" in
        */answer-staging.*|*/initial-staging.*|*/accepted-*.??????) ;;
        */retired/*|*/late-retired/*|*/unused-before.*/*|*/late-unused.*/*|*/discarded/*/*) rebind_attempt_record "$record" ;;
        */done.json|*/done-tree.json|*/before.tree|*/worker-before.tree|*/worker-after.tree|*/worker-result.json|*/test-fix-[0-9][0-9]-*|*/accepted-*)
          rebind_attempt_record "$record" ;;
      esac
    done <<< "$records"
  done

  rc=0; why="$(chain_recovery_supersede_open)" || rc=$?
  [ "$rc" != 2 ] || rebind_reject "$WORK_DIR/recovery/supersede" "복구 세대 교체 저널을 읽을 수 없다"
  if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
    if ! chain_recovery_read_active >/dev/null || ! why="$(chain_recovery_status)" || [ "$(jq -r .status <<< "$why")" = INDETERMINATE ]; then
      rebind_reject "$WORK_DIR/recovery/active.json" "활성 복구 세대를 이 버전이 판정하지 못한다"
    fi
  elif [ "$rc" = 1 ]; then
    for file in "$WORK_DIR"/recovery/approved/*/started; do
      [ -e "$file" ] || [ -L "$file" ] || continue
      chain_recovery_generation_closed "${file%/started}" || rebind_reject "$file" "끝나지 않은 복구 세대인데 활성 기록이 없다"
    done
  fi

  for file in "$(native_pending_file)" "$(native_dir)"/requests/*.json; do
    rebind_format "${file#"$ROOT"/}" "native 요청 형식 $NATIVE_REQUEST_VERSION 이 아니다" '.version == $v and (.request_id | type) == "string"' --argjson v "$NATIVE_REQUEST_VERSION"
  done
  for file in "$WORK_DIR"/.session-*.native.json; do
    key="${file##*/.session-}"; key="${key%.native.json}"
    rebind_format "$file" "native 세션 원장 형식 $NATIVE_SESSION_LEDGER_VERSION 이 아니다" '.version == $v and .key == $key and (.role | type) == "string" and .backend == "claude_native" and (.agent_id | type == "string" and length > 0) and (.parent_session_id | type == "string" and length > 0)' \
      --argjson v "$NATIVE_SESSION_LEDGER_VERSION" --arg key "$key"
  done
  # 저널의 전제(모델·규칙 지문)는 다음 워커 호출의 게이트가 본다 — 여기서는 형식뿐이다
  rebind_format "$WORK_DIR/worker-session.json" "워커 세션 저널 형식 $WORKER_SESSION_VERSION 이 아니다" '.version == $v' --argjson v "$WORKER_SESSION_VERSION"
  [ ! -e "$WORK_DIR/worker-handoff.json" ] || worker_handoff_valid_file "$WORK_DIR/worker-handoff.json" || rebind_reject "$WORK_DIR/worker-handoff.json" "세션 이관 기록의 형식이 다르다"
  for file in "$WORK_DIR"/.session-*.codex.json; do
    key="${file##*/.session-}"; key="${key%.codex.json}"
    rebind_format "$file" "codex 세션 원장 형식이 아니다" '.version == (if .backend == "app_server" then $app else $exec end) and .key == $key and (.role | type) == "string" and .cli == "codex" and (.thread_id | type == "string" and length > 0)' \
      --argjson app "$CODEX_APP_LEDGER_VERSION" --argjson exec "$CODEX_SESSION_LEDGER_VERSION" --arg key "$key"
  done
  for file in "$WORK_DIR"/.session-*.codex-turn.json; do
    rebind_format "$file" "Codex 호출 기록 형식 $CODEX_APP_RECORD_VERSION 이 아니다" '.version == $v and (.state | type) == "string"' --argjson v "$CODEX_APP_RECORD_VERSION"
  done
  printf '%s' "$rejected" | jq -Rn --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" '[inputs | split("\t") | {record: .[0], reason: .[1]}] as $u
    | {version: $v, verdict: "REBIND_CHECK", rebind_check: {compatible: ($u == []), unsupported: $u}}'
}
if [ "$CONTRACT_IMPACT" = 1 ]; then
  CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  if [ -n "$BINDING_REBIND_CHECK" ]; then
    if [ "$COST_REPORT_JSON" = 1 ]; then rebind_check_report >&3; else rebind_check_report; fi
    exit 0
  fi
  # 미리 보기는 G0 보다 앞이다 — 끝나지 않은 적용·보관·복원의 중간 상태를 계획으로 보이지 않고, 복구도 하지 않는다(복구는 일반 실행의 G0)
  for impact_txn in "$CONTRACT_CHANGE_TXN" "$CONTRACT_CHANGE_HOLD_TXN" "$CONTRACT_CHANGE_RESTORE_TXN"; do
    [ -f "$impact_txn" ] || continue
    impact_detail="끝나지 않은 계약 변경 기록($ROOT/$impact_txn)이 있다 — 미리 보기는 그 중간 상태로 계획하지 않고 복구도 하지 않는다. 일반 실행이 계획 전에 기록대로 마저 한다(G0). 그 뒤 --contract-impact 로 다시 본다"
    [ "$COST_REPORT_JSON" != 1 ] || jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --arg d "$impact_detail" '{version:$v, verdict:"INTERRUPTED", reason:"CONTRACT_CHANGE_INTERRUPTED", detail:$d}' >&3
    stop_need_user CONTRACT_CHANGE_INTERRUPTED "$impact_detail"
  done
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  impact_supersede_rc=0; impact_supersede_id="$(chain_recovery_supersede_open)" || impact_supersede_rc=$?   # 해제 도중 중단되면 활성 기록이 이미 없을 수 있다
  if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ] || [ "$impact_supersede_rc" != 1 ]; then
    source "$SKILL_DIR/scripts/worker-session.sh"
    if ! chain_status="$(chain_recovery_status)"; then
      # 세대를 검증하지 못하면 읽을 판정 기록이 없다 — 다음 실행의 같은 가드가 낼 판정을 그대로 보인다
      if [ "$impact_supersede_rc" = 2 ]; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede"
      elif [ "$impact_supersede_rc" = 0 ]; then recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede/$impact_supersede_id/journal.json"
      elif ! chain_recovery_read_active >/dev/null; then recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"; fi
      chain_status="$(jq -c --argjson verdict "${FEATURE_RESULT_RECOVERY:-null}" '. + {verdict:$verdict, next_action:($verdict.next_action // null)}' <<< '{"status":"INDETERMINATE","next_role":"none","cost":"UNKNOWN","state":"STALE","verdict":null,"next_command":null,"condition":"활성 복구 기록을 검증할 수 없습니다. 기록을 활성화 때의 상태로 복원해야 합니다."}')"
    fi
    if [ "$COST_REPORT_JSON" = 1 ]; then
      jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --argjson rec "$chain_status"         '{version:$v, verdict:"RECOVERY_ACTIVE", chain_recovery:$rec}' >&3
    else
      printf '%s\n' "■■ 활성 사슬 복구(조회 전용)" "$chain_status"
      jq -r '"  상태: \(.state)", "  판정: \(.verdict | if . == null then "없음" else "\(.verdict) (\(.reason), unit \(.unit), \(.phase))" end)",
        "  다음 명령: \(.next_command // "없음")", "  조건: \(.condition // "없음")",
        ((.replan, .release) | select(.id != null) | "  \(.plan.kind) 계획 \(.id): 워커 턴 최대 \(.max_worker_turns)회 — \(.units | map("\(.id) \(.effect)(\(.reason))") | join(", "))")' <<< "$chain_status"
    fi
    exit 0
  fi
  impact_rc=0; contract_change_plan_resolved include || impact_rc=$?
  # A chain already stopped under its accepted contract can be planned
  # without any new draft or agreement call. No approval is consumed by this preview.
  impact_chain=""; impact_chain_rc=2   # 0 복구 계획 / 1 계획이 막힌 까닭 / 2 복구할 것이 없음
  if [ "$impact_rc" = 10 ] && [ -f "$UNITS_MANIFEST_LOCK" ] && [ -f "$FEATURE_SCOPE_LOCK" ]; then
    impact_chain_rc=0; impact_chain="$(chain_recovery_plan)" || impact_chain_rc=$?
  fi
  if [ "$COST_REPORT_JSON" = 1 ]; then
    case "$impact_rc" in
      0) [ "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" = DEFER ] || contract_change_plan_keep > /dev/null || exit 1
         cat "$CONTRACT_CHANGE_PLAN" >&3; contract_change_plan_drop; exit 0;;
      10)
        if [ "$impact_chain_rc" = 0 ]; then
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" \
             --argjson plan "$impact_chain" --arg id "$(printf '%s\n' "$impact_chain" | sha256_stdin)" \
             '{version:$v, verdict:"NO_CANDIDATE", chain_recovery:({plan_id:$id, plan:$plan} + (if $plan.version == 2 then
                {state:"RELEASED", condition:"해제된 복구 세대의 재검증 의무가 남아 있습니다. 계약을 바꿀 것이 있으면 먼저 바꾸고, 이어 가려면 사용자가 승인한 plan_id 한 줄을 .claude/ALLOW_CHAIN_RECOVERY 에 쓴 뒤 일반 실행합니다."} else {} end))}' >&3
        elif [ "$impact_chain_rc" = 1 ]; then
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --argjson blocked "$impact_chain" \
             '{version:$v, verdict:"NO_CANDIDATE", chain_recovery:{blocked:$blocked}}' >&3
        else
          jq -n --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" '{version:$v, verdict:"NO_CANDIDATE"}' >&3
        fi
        exit 0;;
      *) fail_known "변경 계획을 계산하지 못함: $CONTRACT_CHANGE_DETAIL";;
    esac
  fi
  contract_impact_report
  # 변경 계획은 후보가 있을 때만 정본 기준 보고와 미수용 초안 기준 보고 사이에 낸다(초안 기준 절은 끝까지가 '수용 뒤 판정'과 같아야 한다)
  case "$impact_rc" in
    0) [ "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" = DEFER ] || contract_change_plan_keep > /dev/null || exit 1
       echo "■■ 변경 계획(수용 전 게이트가 쓰는 같은 판정 — --json 으로 기계 판독용 출력)"
       contract_change_plan_text "$CONTRACT_CHANGE_PLAN"
       case "$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" in
         APPROVAL_REQUIRED|UNKNOWN) echo "  적용(사용자 승인 뒤에만, .claude/ALLOW_CONTRACT_CHANGE 에 계획 ID): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --contract-change-apply $(jq -r '.plan_id' "$CONTRACT_CHANGE_PLAN")";;
       esac
       contract_change_plan_drop;;
    10) case "$impact_chain_rc" in
          0) echo "■■ 사슬 복구 계획 $(printf '%s\n' "$impact_chain" | sha256_stdin) (승인 뒤에만 적용)"; printf '%s\n' "$impact_chain";;
          1) echo "■■ $(chain_recovery_blocked_text "$impact_chain")";;
        esac;;
    *) echo "■■ 변경 계획: 계산하지 못함 — $CONTRACT_CHANGE_DETAIL";;
  esac
  if doc_gap_pending && impact_gap_target="$(contract_doc_gap_supersede_target)"; then
    echo "■■ 대기 중인 DOC_GAP 체크포인트($(doc_gap_next_step)) — 파일을 옮기지 않고 닫기(사용자 승인 뒤에만, .claude/ALLOW_CONTRACT_CHANGE 에 아래 대상): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --supersede-doc-gap $impact_gap_target"
  fi
  # 초안에서 구체화된 대상을 수용 전에 찾는다. 초안도 용어 파일도 없으면 새로 찾을 것이 없어 산출물을 만들지 않는다. 초안 기준 절은 끝까지가 '수용 뒤 판정'이라 그 앞에 둔다
  if [ -f "$CONTRACT_DRAFT" ] || [ -f "$CONTRACT_EVIDENCE_TERMS_FILE" ]; then echo "$(contract_evidence_hint)"; fi
  contract_impact_draft_report
  exit 0
fi

# ---------- 중단된 세대 교체: 조회가 아닌 모든 실행이 락을 잡자마자, 완료 재사용·계약 변경 권한을 쓰기 전에 같은 기록으로 마저 끝낸다 ----------
if [ -e "$WORK_DIR/recovery/supersede" ] || [ -L "$WORK_DIR/recovery/supersede" ]; then
  CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-session.sh"
  supersede_rc=0; supersede_id="$(chain_recovery_supersede_open)" || supersede_rc=$?
  if [ "$supersede_rc" = 0 ]; then chain_recovery_supersede_resume "$supersede_id" || supersede_rc=2; fi
  if [ "$supersede_rc" = 2 ]; then
    recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede${supersede_id:+/$supersede_id/journal.json}"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "중단된 복구 세대 교체를 마저 끝낼 수 없습니다. 완료 재사용·계약 변경·워커 호출을 하지 않았고 기록은 그대로입니다. 승인 소비만 남은 교체는 .claude/ALLOW_CHAIN_RECOVERY_REPLAN 에 그 후속 ID 한 줄이 있어야 끝납니다. $(chain_recovery_verdict_text)"
  fi
  CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
fi

if [ "$NEW" = 1 ]; then
  # 이전 산출물은 삭제하지 않고 archive/ 로 이동 (rm 금지)
  archive_name="$ARCHIVE_NAME"
  archive_dir="$WORK_DIR/archive/$archive_name"
  moved=0
  for item in "$WORK_DIR"/* "$WORK_DIR"/.session-* "$WORK_DIR"/.unit-contract; do   # .unit-contract = unit 계약 렌더링(파생물) — 이전 피처 것이 남지 않게 함께 옮긴다
    [ -e "$item" ] || continue
    case "$(basename "$item")" in archive|live.log|feature.json|runtime.json) continue;; esac   # feature.json·runtime.json 은 worktree 자체의 기록과 런타임 결속 — 피처 재시작에도 남긴다
    mkdir -p "$archive_dir"; mv "$item" "$archive_dir/"; moved=1
  done
  [ "$moved" = 1 ] && log "이전 산출물 → $archive_dir"
  record_parent_session
  TEST_RETRIES=0; STALE_COUNT=0; FAST_CHECK_RETRIES=0; RUN_STATE_LOADED=1   # --new: 새 피처의 누적 값은 0 이다
  write_state preflight RUNNING "" ""
fi

# ---------- G0·G1: 계약 정본·원장·초안 (scripts/lib/contract/feature-contract.sh — 모델 호출 0회) ----------
# 러너 락 뒤다 — 수용 쓰기가 동시 실행과 겹치지 않는다. 순서: Rust 런타임 검증 → legacy 감지 → 수용 marker 복구 → 정본 sha → request.txt sha → 원장 ledger → 초안 수용.
CONTRACT_FEATURE_ID="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
export CONTRACT_FEATURE_ID   # 하위 합의 루프가 같은 id 로 게이트를 본다
contract_feature_id_required() {
  [ -n "$CONTRACT_FEATURE_ID" ] || env_error "피처 id 를 알 수 없다 — 계약의 feature_id 를 대조하려면 --feature <id> 로 실행한다($WORK_DIR/feature.json 도 없다)"
}
runtime_artifact_verify "$SKILL_DIR/bin" || env_error "RUNTIME_ARTIFACT_INVALID: $RUNTIME_ARTIFACT_DETAIL — $(runtime_repair_hint)"
. "$SKILL_DIR/scripts/lib/watch-register.sh" && watch_register_run || true
contract_legacy_detected && stop_need_user LEGACY_FEATURE_CONTRACT "$ROOT/$WORK_DIR 에 구 Markdown 계약 문서(contract_legacy_detected 의 감지 목록)가 있고 계약 정본($CONTRACT_FILE)·초안($CONTRACT_DRAFT)이 없다 — 이 런타임은 구 피처를 이어 가지 않는다(자동 변환·승계 없음). 이전 런타임으로 끝내거나, --new 로 산출물을 archive 하고 request.txt + contract-draft.toon 으로 새로 시작한다"
contract_rc=0; contract_pending_recover || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) stop_need_user CONTRACT_TAMPERED "$CONTRACT_GATE_DETAIL — 정본($ROOT/$CONTRACT_FILE)을 수용 전후 중 하나로 되돌리고 재실행한다. 자동 복구 없음";;
  3) stop_need_user DECISION_JOURNAL_TAMPERED "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 기록된 앞부분이 바뀌었다(append-only): $CONTRACT_GATE_DETAIL — 바뀐 줄을 되돌린 뒤 재실행하면 중단된 수용을 마저 끝낸다. 자동 복구 없음";;
  *) env_error "계약 수용 marker 복구 실패($CONTRACT_STATE)";;
esac
[ "$(contract_file_sha "$CONTRACT_FILE")" = "$(contract_state_get '.canonical_sha256 // ""')" ] \
  || stop_need_user CONTRACT_TAMPERED "계약 정본($ROOT/$CONTRACT_FILE)이 마지막으로 수용한 sha($(contract_state_get '.canonical_sha256 // "없음"'))와 다르다 — 정본은 초안 수용(contract-draft.toon)으로만 바꾼다. 수용한 바이트로 되돌린 뒤 재실행한다(--contract-draft 로 초안을 받아 같은 변경을 다시 넣을 수 있다). 자동 원복 없음"
contract_request_sha="$(contract_state_get '.request_txt_sha256 // ""')"
[ -z "$contract_request_sha" ] || [ "$(contract_file_sha "$CONTRACT_REQUEST_TXT")" = "$contract_request_sha" ] \
  || stop_need_user REQUEST_SOURCE_CHANGED "사용자 요구 원문($ROOT/$CONTRACT_REQUEST_TXT)이 수용 때 기록한 sha 와 다르다 — request.txt 는 최초 1회 뒤 불변이다. 원문으로 되돌리고, 요구 변경은 사용자 결정(decisions.jsonl, scope=design) + 초안의 amendment 로 한다"
# 중단된 계약 변경 적용의 복구 → 승인된 적용(--contract-change-apply) → 수용 전 게이트. 모두 원장 동기화·초안 수용보다 먼저다(scripts/contract-change.sh).
contract_rc=0; contract_change_recover || contract_rc=$?
case "$contract_rc" in
  0) ;;
  1) stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL";;   # 되돌릴 대상·방법은 멈춘 기록(적용·보관·복원)마다 detail 이 말한다
  *) env_error "계약 변경 적용 기록 복구 실패($CONTRACT_CHANGE_TXN)";;
esac
# 승인된 lock 재확정 기록은 범위 확장 사슬의 근거다 — 비었거나 깨졌으면 답 수리·워커 진입 전에 멈춘다
contract_rc=0; contract_change_rebase_check || contract_rc=$?
[ "$contract_rc" = 0 ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"
# If an active recovery lost its pointer, old completed units cannot regain
# authority just because the ordinary execution path sees no active.json.
if unit_recovery_records_present && [ ! -e "$WORK_DIR/recovery/active.json" ] &&
    [ ! -L "$WORK_DIR/recovery/active.json" ]; then
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  chain_recovery_open_obligations >/dev/null || {
    recovery_guard_publish BLOCKED_UNSAFE OBLIGATIONS_UNREADABLE "$WORK_DIR/recovery/approved" "$WORK_DIR/recovery/obligations"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "해제된 복구의 재검증 의무를 읽을 수 없습니다. 이전 완료를 재사용하지 않았고 작업과 기록을 보존했습니다."
  }
  for started in "$WORK_DIR"/recovery/approved/*/started; do
    [ -e "$started" ] || [ -L "$started" ] || continue
    ! chain_recovery_generation_closed "${started%/started}" || continue
    recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_MISSING "$started" "$WORK_DIR/recovery/active.json"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "미종결 사슬 복구의 활성 기록이 없습니다. 이전 완료를 재사용하지 않았고 작업과 복구 기록을 보존했습니다."
  done
fi
if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
  source "$SKILL_DIR/scripts/lib/contract/chain-recovery.sh"
  source "$SKILL_DIR/scripts/worker-session.sh"
  CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || {
    CHAIN_RECOVERY_PLAN=""
    recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "활성 사슬 복구 기록을 검증할 수 없습니다. 아무 단계도 재호출하지 않았습니다."
  }
  CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"
  chain_recovery_finish_activation || {
    chain_recovery_stop_verdict "" 1 APPROVAL_MISMATCH "$(chain_recovery_result_dir)/started" "$(chain_recovery_result_dir)/approval.receipt"
    stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "활성 복구의 승인 기록을 마저 확정할 수 없습니다. 작업은 그대로입니다."
  }
  chain_recovery_gap_publish_finish || {
    chain_recovery_stop_verdict "" 1 GAP_EVIDENCE_MISMATCH "$DOC_GAP_RESUME" "$(chain_recovery_result_dir)"
    stop_need_user WORKER_OUTCOME_UNCERTAIN "중단된 복구 질문의 발행 근거를 확인하거나 저장할 수 없습니다. 작업과 기록은 그대로이며 워커를 다시 부르지 않았습니다."
  }
  if [ "$(doc_gap_next_step)" = WAITING_USER ] && chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" &&
      ! chain_recovery_gap_permitted; then
    chain_recovery_restore_gap_witness || true
  fi
  if chain_recovery_gap_permitted; then
    CHAIN_RECOVERY_GAP_VALIDATED=1
    if [ "$(doc_gap_next_step)" = WORKER_PENDING ]; then
      chain_recovery_gap_accept_binding || {
        chain_recovery_stop_verdict "" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME" "$CONTRACT_FILE"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 DOC_GAP 수리 근거가 현재 복구와 다릅니다."
      }
    fi
  else
    if pending_gap_unit="$(chain_recovery_gap_undeliverable)"; then
      chain_recovery_stop_verdict "$pending_gap_unit" 1 GAP_BINDING_MISMATCH "$DOC_GAP_RESUME"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인된 복구 질문을 원래 워커 대화에 보낼 근거가 일치하지 않습니다. 워커를 부르지 않았습니다."
    fi
    recovery_rc=0; chain_recovery_inputs_current "$CHAIN_RECOVERY_PLAN" || recovery_rc=$?
    if [ "$recovery_rc" != 0 ]; then
      chain_recovery_stop_verdict "" "$recovery_rc" APPROVED_INPUTS_CHANGED "$(chain_recovery_result_dir)/plan.json" "$CONTRACT_FILE" "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"
      stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "승인한 계약·범위·index가 달라졌고 현재 DOC_GAP의 범위 안에서 승인된 변경으로 확인되지 않습니다. 아무 단계도 재호출하지 않았습니다."
    fi
  fi
  # 승인된 후속·해제 세대로의 교체는 일반 실행에서만 시작한다
  if [ -z "$RECORD_DECISION_INPUT$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] && [ "$SUPERSEDE_DOC_GAP$CONTRACT_CHANGE_HOLD$FINALIZE" = 000 ]; then
    supersede_rc=0; chain_recovery_apply_replan || supersede_rc=$?
    case "$supersede_rc" in
      0) ;;
      3)
        CHAIN_RECOVERY_PLAN=""; CHAIN_RECOVERY_ID=""
        if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then
          CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || {
            CHAIN_RECOVERY_PLAN=""
            recovery_guard_publish BLOCKED_UNSAFE ACTIVE_RECORD_INVALID "$WORK_DIR/recovery/active.json" "$WORK_DIR/recovery/approved"
            stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "교체한 복구 세대의 기록을 검증할 수 없습니다. 아무 단계도 재호출하지 않았습니다."
          }
          CHAIN_RECOVERY_ID="$(printf '%s\n' "$CHAIN_RECOVERY_PLAN" | sha256_stdin)"
        fi;;
      *)
        recovery_guard_publish BLOCKED_UNSAFE SUPERSESSION_INCOMPLETE "$WORK_DIR/recovery/supersede"
        stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "복구 세대 교체를 끝내지 못했습니다. 다음 실행이 같은 기록으로 이어 갑니다. $(chain_recovery_verdict_text)";;
    esac
  fi
  cancel_rc=0; [ -z "$CHAIN_RECOVERY_PLAN" ] || chain_recovery_cancel_if_requested || cancel_rc=$?
  case "$cancel_rc" in
    0) ;;
    2) chain_recovery_stop_verdict "" 1 RECOVERY_CANCELLED "$(chain_recovery_result_dir)/cancelled.json";;
    3) chain_recovery_stop_verdict "" 1 NATIVE_REQUEST_PENDING "$(native_pending_file)";;
    *) chain_recovery_stop_verdict "" 1 CANCEL_APPROVAL_MISMATCH "$(chain_recovery_result_dir)/cancelled.json";;
  esac
  case "$cancel_rc" in
    0) ;;
    2) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 $CHAIN_RECOVERY_ID 취소: 기존 코드·부분 결과·증거는 그대로입니다. 취소 뒤 같은 입력으로 복구를 이어가려면 --contract-impact 에 표시된 새 재개 승인 ID를 .claude/ALLOW_CHAIN_RECOVERY에 기록한 뒤 일반 실행합니다. 자동 재실행하지 않습니다.";;
    3) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "사슬 복구 $CHAIN_RECOVERY_ID 취소 대기: 아직 처리 중인 native 요청이 있습니다. 기존 요청을 확인하기 전에는 취소나 재호출을 하지 않습니다.";;
    *) stop_need_user UNIT_CHECKPOINT_CHAIN_STALE "현재 사슬 복구와 일치하지 않는 취소 승인입니다. 소스 및 증거는 그대로입니다.";;
  esac
fi
# 러너가 만든 체크포인트의 이동·삭제(증거는 남았는데 파일이 없음)는 최초 실행으로 보지 않는다
contract_checkpoint_integrity || stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL"
if [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then
  contract_rc=0; contract_change_hold || contract_rc=$?
  case "$contract_rc" in
    0) log "CONTRACT_CHANGE_HELD: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 CONTRACT_CHANGE_HELD "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"   # 보관을 시작한 뒤 멈췄다 — 기록이 남는다
       fail_known "--contract-change-hold: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "변경 후보 보관 실패($ROOT/$CONTRACT_CHANGE_DIR/held/)";;
  esac
fi
if [ -n "$CONTRACT_CHANGE_RESTORE" ]; then
  contract_rc=0; contract_change_restore "$CONTRACT_CHANGE_RESTORE" || contract_rc=$?
  case "$contract_rc" in
    0) log "CONTRACT_CHANGE_RESTORED: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 CONTRACT_CHANGE_RESTORED "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) [ ! -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || stop_need_user CONTRACT_CHANGE_INTERRUPTED "$CONTRACT_CHANGE_DETAIL"   # 복원을 시작한 뒤 멈췄다 — 기록이 남는다
       fail_known "--contract-change-restore: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "보관본 복원 실패($CONTRACT_CHANGE_RESTORE)";;
  esac
fi
if [ "$SUPERSEDE_DOC_GAP" = 1 ]; then
  contract_rc=0; contract_doc_gap_supersede "$SUPERSEDE_DOC_GAP_TARGET" || contract_rc=$?
  case "$contract_rc" in
    0) CONTRACT_CHANGE_DETAIL="$CONTRACT_CHANGE_DETAIL. $(contract_next_step)"
       log "DOC_GAP_SUPERSEDED: $CONTRACT_CHANGE_DETAIL"; feature_result_block 0 DOC_GAP_SUPERSEDED "" "$CONTRACT_CHANGE_DETAIL"; exit 0;;
    1) if [ "$CONTRACT_CHANGE_REASON" = CONTRACT_CHANGE_APPROVAL_REQUIRED ]; then
         stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL"
       fi
       fail_known "--supersede-doc-gap: $CONTRACT_CHANGE_DETAIL (아무것도 바꾸지 않았다)";;
    *) env_error "DOC_GAP 체크포인트 갱신 실패($DOC_GAP_RESUME)";;
  esac
fi
# Recover an interrupted parent approval only through the existing exact plan.
# A regular status/record action must not start a different protected mutation.
parent_decision_finish_if_current || env_error "부모 결정 적용 근거 확인 실패"
if [ -z "$CONTRACT_CHANGE_APPLY$RECORD_DECISION_INPUT$CONTRACT_CHANGE_RESTORE" ] &&
    [ "$CONTRACT_CHANGE_HOLD$SUPERSEDE_DOC_GAP$FINALIZE" = 000 ] &&
    parent_decision_valid && [ "$(parent_decision_field .state)" = PUBLISHING ] &&
    [ "$(parent_decision_field .publish_mode)" = approved ]; then
  parent_pid="$(parent_decision_field .plan_id)"
  if parent_decision_approval_receipt "$parent_pid" ||
      { [ -f "$LAUNCH_ROOT/.claude/ALLOW_CONTRACT_CHANGE" ] && [ ! -L "$LAUNCH_ROOT/.claude/ALLOW_CONTRACT_CHANGE" ] &&
        cmp -s "$LAUNCH_ROOT/.claude/ALLOW_CONTRACT_CHANGE" <(printf '%s\n' "$parent_pid"); }; then
    CONTRACT_CHANGE_APPLY="$parent_pid"
  else
    stop_need_user PARENT_DECISION_PENDING "보류 중인 부모 결정의 정확한 승인 근거가 없어 기존 원장 동기화를 시작하지 않는다."
  fi
fi
if [ -n "$CONTRACT_CHANGE_APPLY" ]; then
  contract_feature_id_required
  if parent_decision_open && [ "$(parent_decision_field .plan_id 2>/dev/null || true)" = "$CONTRACT_CHANGE_APPLY" ]; then
    contract_rc=0; parent_decision_publish "$CONTRACT_CHANGE_APPLY" approved || contract_rc=$?
    case "$contract_rc" in
       0) ;;
       1) stop_need_user "${CONTRACT_CHANGE_REASON:-CONTRACT_CHANGE_PLAN_STALE}" "$CONTRACT_CHANGE_DETAIL";;
       *) env_error "부모 결정 계획 입력 준비 실패";;
    esac
  fi
  contract_rc=0; contract_change_apply "$CONTRACT_CHANGE_APPLY" || contract_rc=$?
  case "$contract_rc" in
    0) parent_decision_finish_if_current || env_error "부모 결정 적용 근거 확인 실패"
       log "CONTRACT_CHANGE_APPLIED: 계획 $CONTRACT_CHANGE_APPLY — 정본 sha $(contract_file_sha "$CONTRACT_FILE" | cut -c1-12), 기록 $ROOT/$CONTRACT_CHANGE_DIR/applied/$CONTRACT_CHANGE_APPLY/ (모델 호출 0회)"
       # 문구 필드만 바뀐 재실행 unit(DEC-011)은 일반 실행 전에 사용자가 영향 없음으로 확정하면 워커 없이 재검증으로 유지할 수 있다 — 승인 계획에 적힌 판정을 그대로 알린다
       cc_text_only="$(jq -r '[.effects.units_rerun_fields[]? | select(.text_only) | .id] | join(", ")' "$CONTRACT_CHANGE_DIR/applied/$CONTRACT_CHANGE_APPLY/plan.json" 2>/dev/null || true)"
       cc_next="승인된 계획 $CONTRACT_CHANGE_APPLY 를 적용했다. 다음: 옵션 없는 일반 실행이 계획에 적힌 재합의·unit 재실행·리뷰를 기존 게이트로 진행한다"
       [ -z "$cc_text_only" ] || cc_next="$cc_next. 재실행 unit 가운데 문구 필드만 바뀐 unit($cc_text_only)은 워커 없이 유지할 수 있다: 일반 실행 전에 --contract-impact 가 보여 주는 답 템플릿(target_fingerprint 포함)으로 $ROOT/$UNIT_CONTRACT_IMPACT_FILE 을 쓰고 사용자가 영향 없다고 확정한 unit 을 unaffected_units 에 넣는다 — 그 unit 은 워커 없이 unit 검사·targeted test 를 다시 돌려 통과할 때만 완료를 유지하고, 넣지 않거나 실패하면 종전대로 워커로 다시 돈다"
       cc_next="$cc_next. $(contract_next_step)"
       feature_result_block 0 CONTRACT_CHANGE_APPLIED "" "$cc_next"; exit 0;;
    1) stop_need_user "${CONTRACT_CHANGE_REASON:-CONTRACT_CHANGE_PLAN_STALE}" "$CONTRACT_CHANGE_DETAIL";;
    3) stop_need_user CONTRACT_PREFLIGHT_ERROR "프로젝트 계약 preflight 를 끝까지 실행하지 못해 계획 $CONTRACT_CHANGE_APPLY 를 적용하지 않았다(정본·원장·요청 불변, 자동 원복 없음): $CONTRACT_CHANGE_DETAIL. 원인을 고친 뒤 같은 명령을 다시 실행";;
    *) env_error "계약 변경 적용 실패(계획 $CONTRACT_CHANGE_APPLY) — 기록 $ROOT/$CONTRACT_CHANGE_TXN 이 남았으면 다음 실행이 복구한다";;
  esac
fi
# A published candidate may have been interrupted between atomic file installs.
# Before syncing any provisional journal bytes, complete only the exact safe
# candidate or stop. Protected candidates stay behind the existing approval gate.
parent_decision_finish_if_current || env_error "부모 결정 적용 근거 확인 실패"
if parent_decision_valid && [ "$(parent_decision_field .state)" = PUBLISHING ] &&
    [ "$(parent_decision_field .publish_mode)" = safe ]; then
  parent_d="$(parent_decision_dir)"
  if ! { cmp -s "$parent_d/journal.jsonl" "$DECISIONS_JOURNAL" &&
         cmp -s "$parent_d/draft.toon" "$CONTRACT_DRAFT" &&
         cmp -s "$parent_d/draft.base" "$CONTRACT_DRAFT_BASE"; }; then
    parent_decision_publish "$(parent_decision_field .plan_id)" safe ||
      stop_need_user PARENT_DECISION_PENDING "중단된 안전 후보의 지문을 다시 확인할 수 없다. 원장 동기화와 신규 모델 호출을 보류한다."
  fi
fi
runner_contract_inputs() {
  local contract_rc
  [ ! -f "$CONTRACT_DRAFT" ] || contract_feature_id_required
  contract_rc=0; contract_change_gate "$([ -n "$RECORD_DECISION_INPUT" ] && echo exclude || echo include)" || contract_rc=$?
  case "$contract_rc" in
    0) ;;
    1) if [ "$CONTRACT_CHANGE_REASON" = CONTRACT_CHANGE_BLOCKED ]; then
         contract_change_next="차단 사유를 해소한 뒤 다시 계획한다. 후보(초안·ledger 뒤 새 결정 줄)를 거두려면 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-change-hold 로 보관한다(파일을 손으로 옮기거나 원장 줄을 지우지 않는다)"
       else
         contract_change_next="위 계획을 사용자에게 보이고 승인을 받으면 bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --runner-approval --contract-change-apply $(jq -r '.plan_id' "$CONTRACT_CHANGE_PLAN") 로 적용한다(적용 직전 같은 계산을 다시 해 ID 가 다르면 적용하지 않는다). 거절하면 초안을 고치거나 거둔다"
       fi
       # 이 멈춤이 승인을 기다리는 계획을 run-state 의 멈춤 항목에 함께 싣는다(write_state) — 관찰자가 applied.jsonl 의 같은 계획 ID·후보 정본 sha 로만 해결을 판정한다.
       #   run-state 를 쓰지 않는 실행(--record-decision 등)은 싣지도 않는다. 계획을 읽지 못하면 싣지 않을 뿐 멈춤은 같다
       WAIT_PLAN_ID="$(jq -r '.plan_id // empty' "$CONTRACT_CHANGE_PLAN" 2>/dev/null || true)"
       WAIT_PLAN_CANDIDATE="$(jq -r '.binding.candidate_canonical_sha256 // empty' "$CONTRACT_CHANGE_PLAN" 2>/dev/null || true)"
       stop_need_user "$CONTRACT_CHANGE_REASON" "$CONTRACT_CHANGE_DETAIL. $contract_change_next";;
    *) env_error "계약 변경 계획 계산 실패: $CONTRACT_CHANGE_DETAIL";;
  esac
  contract_rc=0; contract_journal_sync || contract_rc=$?
  case "$contract_rc" in
    0) ;;
    1) stop_need_user DECISION_JOURNAL_TAMPERED "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 기록된 앞부분이 바뀌었다(append-only): $CONTRACT_GATE_DETAIL — 바뀐 줄을 되돌린 뒤 재실행한다. 자동 복구 없음";;
    2) stop_need_docs DECISION_JOURNAL_INVALID "사용자 결정 원장($ROOT/$DECISIONS_JOURNAL)의 새 줄을 받을 수 없다(USER_DECISION 스키마·id·link·gap 답 scope·플레이스홀더): $CONTRACT_GATE_DETAIL — 오케스트레이터가 자기 새 줄을 고친 뒤 재실행";;
    *) env_error "사용자 결정 원장 검증 실패($DECISIONS_JOURNAL)";;
  esac
}
runner_contract_inputs
RUNNER_INPUTS_CHECKED=1
runner_replay_stop
if [ -n "$RECORD_DECISION_INPUT" ]; then
  source "$SKILL_DIR/scripts/lib/state/decision/submit.sh" || env_error "답 제출 모듈을 읽지 못했다"
  runner_submit_decision
  RECORD_DECISION_INPUT=""
  watch_register_run || true
  runner_contract_inputs
fi
if [ -f "$CONTRACT_DRAFT" ]; then
  contract_feature_id_required
  contract_design_accepted=0; consensus_stage_accepted design && contract_design_accepted=1
  contract_rc=0; contract_draft_accept "$CONTRACT_FEATURE_ID" "$contract_design_accepted" || contract_rc=$?
  case "$contract_rc" in
    0) log "계약 초안 수용 — 정본 $ROOT/$CONTRACT_FILE (sha $(contract_file_sha "$CONTRACT_FILE" | cut -c1-12), stage $(contract_stage))${CONTRACT_GATE_DETAIL:+, 하위 절 STALE 진단(impl 게이트가 막는다): $CONTRACT_GATE_DETAIL}";;
    1) stop_need_docs CONTRACT_DRAFT_INVALID "계약 초안($ROOT/$CONTRACT_DRAFT)을 수용하지 않았다(정본·state·원장 불변, 초안 그대로): $CONTRACT_GATE_DETAIL — 진단 전체: $ROOT/$CONTRACT_DRAFT_REJECTION. 초안을 고친 뒤 재실행";;
    3) stop_need_user CONTRACT_PREFLIGHT_ERROR "프로젝트 계약 preflight(CONTRACT_PREFLIGHT_CMD)를 끝까지 실행하지 못해 계약 초안($ROOT/$CONTRACT_DRAFT)을 수용하지 않았다(정본·state·원장 불변, 초안 그대로, 모델 호출 0회, 자동 원복 없음): $CONTRACT_GATE_DETAIL. 원인을 고친 뒤 재실행";;
    *) env_error "계약 초안 수용 중 오류($CONTRACT_DRAFT)";;
  esac
fi

# 실시간 로그 뷰어. 저장소별 lock을 먼저 선점해 러너 재실행·동시 실행이
# 같은 뷰어 터미널을 여러 개 열지 못하게 한다.
live_pid_active() { # pid-file
  local pid
  [ -f "$1" ] || return 1
  IFS= read -r pid < "$1"
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null
}
claim_live_launch_lock() {
  LIVE_LOCK_DIR="$WORK_DIR/.feature-live.lock"
  mkdir "$LIVE_LOCK_DIR" 2>/dev/null && return 0
  if live_pid_active "$LIVE_LOCK_DIR/viewer.pid" \
     || live_pid_active "$LIVE_LOCK_DIR/launcher.pid"; then
    return 1
  fi

  # 강제 종료 등으로 남은 stale lock은 고유 경로로 옮긴 뒤 회수한다.
  local stale_lock="$LIVE_LOCK_DIR.stale.$$"
  if mv "$LIVE_LOCK_DIR" "$stale_lock" 2>/dev/null; then
    rm -rf "$stale_lock"
  fi
  mkdir "$LIVE_LOCK_DIR" 2>/dev/null
}

# 공용 배치의 뷰어는 이 버전의 것이고 볼 트리를 인자로 받는다. 프로젝트 사본은 실행 루트의 파일이다
if [ "$FEATURE_LAYOUT" = shared ]; then live_viewer="$SKILL_DIR/scripts/feature-live"; live_args=(--root "$ROOT" --lock-held); live_command="'$live_viewer' --root '$ROOT' --lock-held"
else live_viewer="$ROOT/feature-live"; live_args=(--lock-held); live_command="$live_viewer --lock-held"; fi
if [ -x "$live_viewer" ] && claim_live_launch_lock; then
  printf '%s\n' "$$" > "$LIVE_LOCK_DIR/launcher.pid"
  live_launched=0
  case "$(uname)" in
    Darwin)
      # Terminal 이 응답하지 않으면(자동화 권한 대기·잠긴 화면) AppleEvent 는 120초를 기다린다. 뷰어는 편의 기능이라 러너를 세우지 않는다
      osascript -e "tell application \"Terminal\" to do script \"$live_command\"" >/dev/null 2>&1 </dev/null & live_osa=$!
      live_wait=0
      while kill -0 "$live_osa" 2>/dev/null && [ "$live_wait" -lt 50 ]; do sleep 0.1; live_wait=$((live_wait + 1)); done
      if kill -0 "$live_osa" 2>/dev/null; then
        kill "$live_osa" 2>/dev/null || true; wait "$live_osa" 2>/dev/null || true
        log "[WARN] Terminal 이 5초 안에 응답하지 않아 라이브 뷰어를 띄우지 않았다 — 직접 보려면: $live_command"
      elif wait "$live_osa"; then live_launched=1; fi
      ;;
    Linux)
      (x-terminal-emulator -e "$live_viewer" "${live_args[@]}" \
        || gnome-terminal -- "$live_viewer" "${live_args[@]}") >/dev/null 2>&1 &
      live_launched=1
      ;;
  esac
  if [ "$live_launched" = 0 ]; then
    rm -f "$LIVE_LOCK_DIR/launcher.pid"
    rmdir "$LIVE_LOCK_DIR" 2>/dev/null || true
  fi
fi
