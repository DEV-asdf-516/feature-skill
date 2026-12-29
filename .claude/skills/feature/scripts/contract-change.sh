#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/contract-change.sh
# 실행 중 계약 변경의 수용 전 게이트 — 변경 계획(plan) 계산 · 일반 실행 게이트 · 승인 결속 적용(--contract-change-apply) · 중단 복구
# feature-run.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
#
# 변경 후보 = 미수용 초안(contract-draft.toon) + 원장(decisions.jsonl)의 ledger 뒤에 직접 붙인 USER_DECISION 줄.
#   후보는 승인·안전 판정 전에는 활성 계약이 아니다 — 게이트는 원장 동기화(contract_journal_sync)·초안 수용(contract_draft_accept)보다 먼저 돈다.
# 판정은 같은 함수(contract_change_plan)가 한다: 미리 보기(--contract-impact [--json])·일반 실행 게이트·적용 직전 재계산이 같은 계산을 쓴다.
#   before = 정본 + 원장 ledger 앞부분 / after = 임시 사본에서 초안을 실제 수용 함수로 수용한 정본 + 원장 전체. 둘 다 임시 사본에서 계산한다(권위 파일 불변).
#   합의(design·impl)·구현 리뷰 승인·unit 완료 체크포인트·진행 중 unit 의 워커 계약·실행 projection(lock)·native 요청을 기존 판정 함수로 본다(LLM·자연어 판단 없음).
# 판정: NO_EFFECT(정본 바이트·결정 그대로) · SAFE(보호 상태 아님 = 기존 최초 수용·합의 흐름, 또는 DOC_GAP 경로) ·
#       APPROVAL_REQUIRED(재합의·완료 unit 무효화·리뷰 재호출·PREPARED 요청 폐기·lock 재확정) · UNKNOWN(영향을 증명할 수 없는 unit) · BLOCKED(활성 native 실행 등)
#   DEFER = 후보가 형식·원장 검사에서 거부된다 — 판정하지 않고 기존 거부 경로(CONTRACT_DRAFT_INVALID·DECISION_JOURNAL_*)가 같은 사유로 멈춘다.
# 계획 ID 는 판정에 관여하는 권위 입력(정본·초안·원장·작업 트리·HEAD·체크포인트·lock·native 요청 상태·계약 실행 파일·conventions)과 판정 결과를 정규 직렬화한 sha256 이다.
#   시각·로그·run-state 의 시각 필드는 넣지 않는다. 적용(--contract-change-apply <plan-id>)은 같은 계산을 다시 해 ID 가 같을 때만 진행한다.
# 적용 트랜잭션: contract-change/txn.json(PREPARED) → native PREPARED 요청을 HELD 로(dispatch 훅은 PREPARED 만 보낸다) → 초안 수용(기존 marker·preflight) →
#   원장 ledger → lock 보관(재확정 승인 시) → 요청 ABANDONED → COMMITTED. 중단되면 다음 실행이 정본 sha 로 앞(roll back)·뒤(roll forward)를 정하고, 둘 다 아니면 멈춘다.
# =============================================================
CONTRACT_CHANGE_DIR="$WORK_DIR/contract-change"
CONTRACT_CHANGE_TXN="$WORK_DIR/contract-change/txn.json"
CONTRACT_CHANGE_PLAN_VERSION=1
CONTRACT_CHANGE_DETAIL=""   # 마지막 게이트·적용 함수의 사람용 사유
CONTRACT_CHANGE_PLAN=""     # 마지막으로 계산한 계획 JSON 파일(임시 — 호출자가 보관 여부를 정한다)

# ledger 뒤에 붙은 USER_DECISION 줄(오케스트레이터가 직접 붙인 새 결정). 러너가 쓰는 DISPOSITION 은 후보가 아니다.
contract_change_tail_decisions() { # → JSON 배열(줄 원문 그대로)
  local lines
  lines="$(contract_state_get '.journal.lines')" || return 1
  [ -f "$DECISIONS_JOURNAL" ] || { printf '[]'; return 0; }
  tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" | jq -cs '[.[] | select(type == "object" and .type == "USER_DECISION")]' 2>/dev/null || printf 'null'
}
# 같은 줄들과 원장 안의 줄 번호 — 대기 질문의 답인지(그 질문을 기록한 뒤에 붙었는지) 가린다
contract_change_tail_entries() { # → [{ln, rec}]
  local lines
  lines="$(contract_state_get '.journal.lines')" || return 1
  [ -f "$DECISIONS_JOURNAL" ] || { printf '[]'; return 0; }
  tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" | jq -Rsc --argjson off "$lines" \
    '[split("\n") | to_entries[] | (.value | try fromjson catch null) as $v | select(($v | type) == "object" and $v.type == "USER_DECISION") | {ln:(.key + $off + 1), rec:$v}]'
}

# 지금 기다리는 질문(DOC_GAP gap·합의 에스컬레이션)과 그 답으로 인정할 줄의 조건. 답은 이 이벤트를 기록한 뒤(journal_lines 뒤)에 붙고,
#   그 질문의 key·link kind·scope 와 같아야 한다. DOC_GAP 은 WAITING_USER 이거나, 수리로 지문을 고정한(WORKER_PENDING·REVIEW_PENDING) 그 상태가 지금도 유효할 때만이다
#   (고정 뒤 붙인 줄은 지문을 바꾸므로 유효하지 않다 — 그 줄은 새 결정이다).
contract_change_answer_ctx() { # → {gap, escalation:{design, impl}}
  local gap=null step fixed=false t esc='{}' e
  step="$(doc_gap_next_step)"
  case "$step" in
    WAITING_USER|WORKER_PENDING|REVIEW_PENDING)
      [ "$step" = WAITING_USER ] || ! doc_gap_resolved_current || fixed=true
      gap="$(jq -c --arg s "$step" --argjson f "$fixed" '{step:$s, event_id:(.event_id // null), journal_lines:((.journal_lines // 0) | tonumber), unit:(.unit_id // ""), fixed_current:$f,
        items:[.gaps[] | select(.resolution == null) | {key, link_kind:(.link_kind // "WORKER_GAP")}]}' "$DOC_GAP_RESUME" 2>/dev/null)" || gap=null;;
  esac
  for t in design impl; do
    e=null
    if [ "$(user_escalation_step "$t")" = WAITING_USER ]; then
      e="$(jq -c '{event_id:(.event_id // null), journal_lines:((.journal_lines // 0) | tonumber), items:[.issues[] | {key:.id}]}' "$(user_escalation_file "$t")" 2>/dev/null)" || e=null
    fi
    esc="$(jq -c --arg t "$t" --argjson e "$e" '. + {($t): $e}' <<< "$esc")" || return 1
  done
  jq -nc --argjson g "$gap" --argjson e "$esc" '{gap:$g, escalation:$e}'
}

# 검사 정책 지문: 적용 직전에 실제로 도는 프로젝트 preflight 와 검사 명령·정책 경로 설정(config.sh 의 값). 계획 뒤 바뀌면 그 계획을 적용하지 않는다
contract_change_policy_sha() {
  local v
  for v in CONTRACT_PREFLIGHT_CMD CONTRACT_PREFLIGHT_TIMEOUT_SEC TEST_CMD LINT_CMD FAST_CHECK_CMD UNIT_CHECK_CMD RISK_VERIFY_CMD \
           UNIT_CHECK_POLICY_PATHS TEST_POLICY_PATHS LINT_POLICY_PATHS FAST_CHECK_POLICY_PATHS RISK_VERIFY_POLICY_PATHS; do
    printf '%s=%s\0' "$v" "${!v-}"
  done | sha256_stdin
}

# 한 상태(지금 CONTRACT_FILE·DECISIONS_JOURNAL·UNIT_CONTRACT_RENDER_ROOT 가 가리키는 사본)의 판정 요약 JSON. 기존 판정 함수만 부른다.
contract_change_eval() {
  local d=NONE i=NONE ap=NONE units='[]' id ud progress st valid wcur fp unknown=false changes text_only nd=NOT_STARTED ni=NOT_STARTED nig=NOT_STARTED
  if [ -f "$CONTRACT_FILE" ]; then
    # 실제 다음 합의 동작(consensus_next_action — 판정 함수 실패는 UNDETERMINED). impl 은 DOC_GAP 체크포인트를 닫은 뒤의 값도 따로 든다(SUPERSEDE_DOC_GAP 계획용)
    nd="$(consensus_next_action design)" || nd=UNDETERMINED
    ni="$(consensus_next_action impl)" || ni=UNDETERMINED
    nig="$(consensus_next_action impl gap-closed)" || nig=UNDETERMINED
    if consensus_stage_accepted design; then d=ACCEPTED
    elif [ -f "$WORK_DIR/consensus-design.json" ] || [ -f "$(user_escalation_file design)" ]; then d=STALE; fi
    if consensus_stage_accepted impl; then i=ACCEPTED
    elif doc_gap_resolved_current; then i=GAP_RESOLVED
    elif [ -f "$WORK_DIR/consensus-impl.json" ] || [ -f "$(user_escalation_file impl)" ]; then i=STALE; fi
  fi
  if [ -f "$WORK_DIR/review-impl.json" ] && jq -e '.next_step=="APPROVE"' "$WORK_DIR/review-impl.json" >/dev/null 2>&1; then
    if impl_approval_current; then ap=VALID; else ap=INVALID; fi
  fi
  # unit 목록은 lock, 없으면 projection 원본에서 읽는다(units_manifest_file) — 승인된 lock 재확정(RELOCK_PROJECTION)이 lock 을 보관한 뒤 새 lock 이 확정되기 전에도
  #   완료 기록을 그 unit 들로 판정한다. 워커가 진입했고 완료 기록이 있는데 목록을 얻지 못하면 영향 없음이 아니라 판정 불가(units_unknown)다.
  if [ -f "$(units_manifest_file)" ] && [ -f "$CONTRACT_FILE" ]; then
    for id in $(unit_ids); do
      ud="$WORK_DIR/units/$id"
      if [ -f "$ud/done.json" ]; then progress=DONE
      elif [ -f "$ud/worker-before.tree" ] || [ -f "$ud/worker-result.json" ]; then progress=IN_PROGRESS
      else progress=NOT_STARTED; fi
      st="$(unit_contract_status "$id")"
      fp=""; if [ "$st" != UNRESOLVED ] && unit_contract_current "$id"; then fp="$UC_LOCAL:$UC_GLOBAL"; fi   # 상태 판정은 명령 치환(서브셸) 안이라 UC_* 를 이 셸에서 다시 잡는다
      valid=false; [ "$progress" != DONE ] || ! unit_done_valid "$id" || valid=true
      wcur=false; [ "$progress" != IN_PROGRESS ] || ! unit_worker_contract_current "$id" "$ud" || wcur=true
      # 완료 unit 의 바뀐 closure 필드와 문구만 변경 여부(DEC-011 — 문구만이면 사용자 확정 + 워커 없는 재검증으로 유지할 수 있다)
      changes='[]'; text_only=false
      if [ "$progress" = DONE ] && [ "$st" = STALE ]; then
        if changes="$(unit_contract_text_only "$id")"; then text_only=true; fi
        [ -n "$changes" ] || changes='[]'
      fi
      units="$(jq -c --arg id "$id" --arg p "$progress" --arg s "$st" --arg fp "$fp" --argjson v "$valid" --argjson w "$wcur" --argjson ch "$changes" --argjson to "$text_only" \
        '. + [{id:$id, progress:$p, status:$s, fingerprint:$fp, done_valid:$v, worker_contract_current:$w, changes:[$ch[] | {id, path, op}], text_only:$to}]' <<< "$units")" || return 1
    done
  fi
  if [ "$units" = '[]' ] && compgen -G "$WORK_DIR/units/*/done.json" >/dev/null; then unknown=true; fi
  jq -nc --arg d "$d" --arg i "$i" --arg ap "$ap" --argjson u "$units" --argjson un "$unknown" --arg nd "$nd" --arg ni "$ni" --arg nig "$nig" \
    '{consensus:{design:$d, impl:$i}, next:{design:$nd, impl:$ni}, impl_next_gap_closed:$nig, review_approval:$ap, units:$u, units_list_unknown:$un}'
}

# 원장에서 승인된 DOC_GAP 범위 확장 가운데 이미 lock(feature-scope.lock.json)에 들어가 완료 작업의 범위가 된 경로인데, 지금 gap 체크포인트에 근거가 없는 것.
#   근거 = 현재 체크포인트의 gap key(답·적용 대기 중) 또는 승계·적용된 확장 기록. 승인됐지만 아직 적용 전인 확장은 lock 에 없으므로 여기 들지 않는다.
#   체크포인트를 옮기면(명시 재시작) 이 경로가 projection 에서 빠져 완료 unit 이 다시 돈다 — 사례 1 의 원인이다.
contract_change_orphaned_extensions() { # → "unit:path(UD-id), …" 또는 빈 값
  local applied='[]' keys='[]'
  [ -f "$DECISIONS_JOURNAL" ] && [ -f "$FEATURE_SCOPE_LOCK" ] || return 0
  if [ -f "$DOC_GAP_RESUME" ]; then
    applied="$(doc_gap_scope_extensions_json 2>/dev/null)" || applied='[]'
    keys="$(jq -c '[(.gaps // [])[].key]' "$DOC_GAP_RESUME" 2>/dev/null)" || keys='[]'
  fi
  jq -rs --argjson a "$applied" --argjson k "$keys" --slurpfile lock "$FEATURE_SCOPE_LOCK" '
    ([$a[] | .unit as $u | .paths[] | "\($u) \(.)"]) as $have | (($lock[0].files // [])) as $locked
    | [.[] | select(type == "object" and .type == "USER_DECISION" and (.scope_extension | type) == "array" and ((.link.key // "") as $x | $k | index($x) | not))
       | .id as $id | .scope_extension[] | .unit as $u | .paths[] as $p
       | select((any($have[]; . == "\($u) \($p)") | not) and any($locked[]; . == $p)) | "\($u):\($p)(\($id))"]
    | unique | join(", ")' "$DECISIONS_JOURNAL" 2>/dev/null || true
}

# 실행 projection(정본 + 적용된 범위 확장)이 워커 진입 때 확정한 lock 과 같은가 + 근거를 잃은 적용 범위 확장
#   + 이 projection 에서 귀속을 잃는 적용 확장(unattributed_extensions): 확장이 걸린 unit 이 없거나 그 unit 의 scope 에 경로가 없다.
#     승인 하나에 여러 unit 이 들어 있으면 다음 gap 기록이 그 승인 전체를 승계하지 못해(_doc_gap_ext_carry_locked) 다른 완료 unit 의 확장 근거까지 잃는다.
contract_change_projection_eval() { # out-dir → {units_lock_changed, scope_lock_changed, orphaned_extensions, unattributed_extensions}
  local dir="$1" ext="" u=false s=false orph unattr="" extensions
  # RELOCK_PROJECTION 직후 두 lock 이 보관돼 있어도 기존 확장은 후보의 같은 unit 에 남아야 한다.
  extensions="$(doc_gap_scope_extensions_json)" || return 1
  if [ "$extensions" = '[]' ] && [ ! -f "$UNITS_MANIFEST_LOCK" ] && [ ! -f "$FEATURE_SCOPE_LOCK" ]; then
    printf '{"units_lock_changed":false,"scope_lock_changed":false,"orphaned_extensions":"","unattributed_extensions":""}'
    return 0
  fi
  mkdir -p "$dir" || return 1
  if [ "$extensions" != '[]' ]; then
    ext="$dir/scope-extensions.json"
    printf '%s\n' "$extensions" > "$ext" || return 1
  fi
  contract_project "$dir" "$ext" > /dev/null 2>&1 || { printf '{"units_lock_changed":null,"scope_lock_changed":null,"orphaned_extensions":"","unattributed_extensions":""}'; return 0; }
  [ ! -f "$UNITS_MANIFEST_LOCK" ] || cmp -s "$dir/implementation-units.json" "$UNITS_MANIFEST_LOCK" || u=true
  [ ! -f "$FEATURE_SCOPE_LOCK" ] || cmp -s "$dir/feature-scope.json" "$FEATURE_SCOPE_LOCK" || s=true
  orph="$(contract_change_orphaned_extensions)"
  if [ -n "$ext" ]; then
    unattr="$(jq -r --slurpfile um "$dir/implementation-units.json" '[.[] | .unit as $u | .paths[] as $p
      | select(any(($um[0].units // [])[]; .id == $u and ((.scope.files // []) | index($p) != null)) | not) | "\($u):\($p)"] | unique | join(", ")' "$ext")" || return 1
  fi
  jq -nc --argjson u "$u" --argjson s "$s" --arg o "$orph" --arg x "$unattr" '{units_lock_changed:$u, scope_lock_changed:$s, orphaned_extensions:$o, unattributed_extensions:$x}'
}

_contract_change_file_sha() { if [ -f "$1" ]; then sha256_stdin < "$1"; elif [ -e "$1" ] || [ -L "$1" ]; then printf 'NOT_FILE'; else printf 'MISSING'; fi; }
_contract_change_plan_sha() { # 계획 파일 → 계획 ID 로 쓰는 투영의 sha. 온전한 JSON 객체 하나뿐인 파일이 아니면(뒤에 붙은 쓰레기·두 번째 값) 빈 값
  local p
  p="$(jq -cSs 'if length == 1 and (.[0] | type) == "object" then .[0] | {verdict, binding, protected, effects, blocked, actions} else error("not one plan object") end' "$1" 2>/dev/null)" || return 0
  printf '%s\n' "$p" | sha256_stdin
}
# 권위 JSON 기록(트랜잭션·보관·복원 기록, native 요청·pending, 완료 표시)은 온전한 객체 하나일 때만 읽는다 — jq 는 첫 값을 내고 뒤의 쓰레기·두 번째 값에서야 실패한다
_contract_change_json() { # 파일 jq-식 [jq 인자…] → 식의 값(-r). 객체 하나가 아니거나 식이 실패하면 실패(출력 없음)
  local f="$1" e="$2" v; shift 2
  [ -f "$f" ] || return 1
  v="$(jq -rs "$@" "if length == 1 and (.[0] | type) == \"object\" then .[0] | ($e) else error(\"not one object\") end" "$f" 2>/dev/null)" || return 1
  printf '%s' "$v"
}
_CC_JQ_DEFS='def sha: type == "string" and test("^[0-9a-f]{64}$"); def fp: sha or . == "MISSING"; def led: type == "object" and (.lines | type == "number" and . >= 0 and . == floor) and (.prefix_sha256 | sha);'
_contract_change_txn_ok() { # [기록 파일] — 적용 기록이 판정·남은 단계에 쓰는 필드를 모두 그 형식대로 가진 객체 하나인가(아니면 CONTRACT_CHANGE_DETAIL).
  #   조치 키가 없는 것을 null(조치 없음)로 읽지 않는다. 쓰는 쪽도 이 검사를 통과한 기록만 설치한다 — 복구가 거부할 기록을 남기지 않는다
  local f="${1:-$CONTRACT_CHANGE_TXN}" why
  why="$(_contract_change_json "$f" "$_CC_JQ_DEFS"'
      . as $t | [ ("version", "plan_id", "phase", "base_canonical_sha256", "candidate_canonical_sha256", "draft", "ledger_before", "ledger_after", "input_dir",
                   "request_id", "request_path", "relock", "doc_gap_target", "inputs", "applied_before") | select(. as $k | $t | has($k) | not) | "\(.) 없음" ] as $miss
      | if ($miss | length) > 0 then $miss else
        [ (if .version == 2 then empty else "version" end), (if (.plan_id | sha) then empty else "plan_id" end), (if (.phase | IN("PREPARED", "COMMITTED", "DONE")) then empty else "phase" end),
          (if (.base_canonical_sha256 | sha) and (.candidate_canonical_sha256 | sha) then empty else "정본 지문" end), (if (.draft | type) == "boolean" then empty else "draft" end),
          (if (.ledger_before | led) and (.ledger_after | led) then empty else "ledger_before·ledger_after" end),
          (if (.input_dir | type) == "string" and (.input_dir | length) > 0 then empty else "input_dir" end),
          (if (.request_id == null and .request_path == null) or ((.request_id | type) == "string" and (.request_id | length) > 0 and (.request_path | type) == "string") then empty else "request_id·request_path" end),
          (if (.relock | type) == "boolean" then empty else "relock" end), (if .doc_gap_target == null or (.doc_gap_target | type) == "string" then empty else "doc_gap_target" end),
          (if (.inputs | type) == "object" and (.inputs.journal_sha256 | fp) and (.inputs.draft_sha256 | fp) and (.inputs.draft_base_sha256 | fp) then empty else "inputs" end),
          (if (.applied_before | type) == "object" and (.applied_before.lines | type) == "number" and (.applied_before.sha256 | fp) then empty else "applied_before" end),
          (if has("fixed") | not then empty elif (.fixed | type) == "object" and (.fixed.draft_sha256 | fp) and (.fixed.base_sha256 | fp) then empty else "fixed" end),
          (if has("manifests_before") | not then empty elif .manifests_before | sha then empty else "manifests_before" end),
          (if has("relock_locks") | not then empty elif (.relock_locks | type) == "object" and all(.relock_locks[]; sha) then empty else "relock_locks" end),
          (if has("rollback_stamp") | not then empty elif (.rollback_stamp | type) == "string" and (.rollback_stamp | length) > 0 then empty else "rollback_stamp" end) ] end
      | join(", ")')" || why="온전한 JSON 객체 하나가 아니다"
  [ -n "$why" ] || return 0
  CONTRACT_CHANGE_DETAIL="적용 기록($f)을 판정할 수 없다 — $why. 기록만으로 앞뒤를 정할 수 없어 멈춘다. 기록을 사용자와 확인한다(자동 원복·모델 호출 없음)"; return 1
}
_contract_change_hold_rec_ok() { # 보관 기록 파일 — 판정에 쓰는 필드를 그 형식대로 가진 객체 하나인가(기준 sha 지문이 없는 기록은 복원이 따로 거부한다)
  [ "$(_contract_change_json "$1" "$_CC_JQ_DEFS"'
      (.dest | type) == "string" and (.ledger_lines | type) == "number" and (.journal_lines | type) == "number" and (.ledger_prefix_sha256 | sha)
      and (.journal_sha256 | fp) and (.draft_sha256 | fp) and (.base_sha256 == null or (.base_sha256 | fp))')" = true ]
}

# 판정에 관여하는 권위 입력(시각·로그 제외). 계획 ID 의 재료다. run-state 는 재개 힌트라 넣지 않는다(게이트의 NEED_USER 기록이 ID 를 바꾸면 안 된다) — DONE 여부는 protected 로 들어간다.
contract_change_inputs_json() { # → JSON 한 줄
  local cps='{}' f tree index head native='null'
  for f in "$WORK_DIR"/consensus-design.json "$WORK_DIR"/consensus-impl.json "$WORK_DIR"/user-escalation-resume-design.json "$WORK_DIR"/user-escalation-resume-impl.json \
           "$DOC_GAP_RESUME" "$WORK_DIR/review-impl.json" "$WORK_DIR/approved.fingerprint" "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK" "$WORK_DIR/worker-baseline.tree" \
           "$WORK_DIR"/units/*/done.json "$WORK_DIR"/units/*/contract/contract.json "$WORK_DIR"/units/*/worker-contract.json; do
    [ -f "$f" ] || continue
    cps="$(jq -c --arg k "${f#"$WORK_DIR"/}" --arg v "$(sha256_stdin < "$f")" '. + {($k): $v}' <<< "$cps")" || return 1
  done
  tree="$(snapshot_worktree_tree)" || return 1
  index="$(compute_index_fingerprint)" || return 1
  head="$(git rev-parse -q --verify HEAD 2>/dev/null || printf 'NONE')"
  if native_pending_present; then
    native="$(jq -nc --arg id "$(native_pending_field '.request_id')" --arg st "$(native_request_field '.state')" --arg slot "$(native_pending_field '.slot')" \
      --arg pre "$(native_request_field '.pre_tree')" '{request_id:$id, state:$st, slot:$slot, pre_tree:$pre}')" || return 1
  fi
  jq -nc --arg fid "${CONTRACT_FEATURE_ID:-}" --arg canon "$(_contract_change_file_sha "$CONTRACT_FILE")" --arg draft "$(_contract_change_file_sha "$CONTRACT_DRAFT")" \
    --arg dbase "$(_contract_change_file_sha "$CONTRACT_DRAFT_BASE")" --arg journal "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" \
    --argjson ledger "$(contract_state_get '.journal | tojson')" --arg state "$(_contract_change_file_sha "$CONTRACT_STATE")" \
    --arg req "$(_contract_change_file_sha "$CONTRACT_REQUEST_TXT")" --arg ext "$(_contract_change_file_sha "$DOC_GAP_SCOPE_EXT_FILE")" \
    --arg conv "$({ conventions_contract_content || printf '(absent)'; } | sha256_stdin)" --arg tool "$(feature_contract version 2>/dev/null | jq -cS . 2>/dev/null | sha256_stdin)" \
    --arg rcv "${FEATURE_RUNTIME_CONTRACT_VERSION:-}" --arg tree "$tree" --arg index "$index" --arg policy "$(contract_change_policy_sha)" --arg head "$head" \
    --argjson cps "$cps" --argjson native "$native" \
    '{feature_id:$fid, canonical_sha256:$canon, draft_sha256:$draft, draft_base_sha256:$dbase, journal_sha256:$journal, ledger:$ledger,
      contract_state_sha256:$state, request_txt_sha256:$req, scope_extension_request_sha256:$ext, conventions_sha256:$conv, contract_tool_sha256:$tool,
      runtime_contract_version:$rcv, worktree_tree:$tree, index_fingerprint:$index, check_policy_sha256:$policy, head:$head, checkpoints:$cps, native_request:$native}'
}

# 변경 계획 계산. 반환: 0 계획 있음(CONTRACT_CHANGE_PLAN) / 10 후보 없음 / 2 환경 오류(CONTRACT_CHANGE_DETAIL)
#   draft-mode: include(초안 포함 — 일반 실행·미리 보기·적용) | exclude(--record-decision: 그 모드는 초안을 수용하지 않는다)
contract_change_plan() { # draft-mode
  local mode="${1:-include}" tail ovl rc fid draft=0 cand_sha base_sha before after proj protected_why='[]' native='null' inputs st answerable gapstep tree ctx entries
  CONTRACT_CHANGE_DETAIL=""; CONTRACT_CHANGE_PLAN=""
  tail="$(contract_change_tail_decisions)" || { CONTRACT_CHANGE_DETAIL="원장 ledger 를 읽지 못함"; return 2; }
  [ "$mode" = exclude ] || [ ! -f "$CONTRACT_DRAFT" ] || draft=1
  if [ "$draft" = 0 ] && { [ "$tail" = '[]' ] || [ "$tail" = null ]; }; then return 10; fi
  fid="${CONTRACT_FEATURE_ID:-${FEATURE_ID:-}}"
  ovl="$(mktemp -d "${TMPDIR:-/tmp}/feature-contract-change-XXXXXX")" || { CONTRACT_CHANGE_DETAIL="임시 디렉터리 생성 실패"; return 2; }
  mkdir -p "$ovl/before" "$ovl/after" || { rm -rf "$ovl"; return 2; }
  # before: 정본 + ledger 앞부분만(후보 결정은 아직 효력이 없다)
  (
    [ ! -f "$CONTRACT_FILE" ] || cp "$CONTRACT_FILE" "$ovl/before/feature-contract.json" || exit 2
    [ ! -f "$CONTRACT_STATE" ] || cp "$CONTRACT_STATE" "$ovl/before/contract-state.json" || exit 2
    if [ -f "$DECISIONS_JOURNAL" ]; then awk -v n="$(contract_state_get '.journal.lines')" 'NR <= n' "$DECISIONS_JOURNAL" > "$ovl/before/decisions.jsonl" || exit 2; fi
    CONTRACT_FILE="$ovl/before/feature-contract.json"; CONTRACT_STATE="$ovl/before/contract-state.json"; DECISIONS_JOURNAL="$ovl/before/decisions.jsonl"
    [ -f "$DECISIONS_JOURNAL" ] || DECISIONS_JOURNAL="$ovl/before/absent.jsonl"
    UNIT_CONTRACT_RENDER_ROOT="$ovl/before/unit-contract"
    contract_change_eval > "$ovl/before.json" || exit 2
    contract_change_projection_eval "$ovl/before/projection" > "$ovl/before-projection.json" || exit 2
  ) || { rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="변경 전 상태를 판정하지 못함(임시 사본·계약 실행 파일 오류)"; return 2; }
  # after: 원장 전체(새 줄 검증 포함) + 초안을 실제 수용 함수로 수용한 정본(프로젝트 preflight 는 미리 보기 모드 — 적용 직전에 실제로 돈다)
  rc=0
  (
    cp "$CONTRACT_STATE" "$ovl/after/contract-state.json" 2>/dev/null || :
    [ ! -f "$CONTRACT_FILE" ] || cp "$CONTRACT_FILE" "$ovl/after/feature-contract.json" || exit 2
    [ ! -f "$DECISIONS_JOURNAL" ] || cp "$DECISIONS_JOURNAL" "$ovl/after/decisions.jsonl" || exit 2
    if [ "$draft" = 1 ]; then
      cp "$CONTRACT_DRAFT" "$ovl/after/contract-draft.toon" || exit 2
      [ ! -f "$CONTRACT_DRAFT_BASE" ] || cp "$CONTRACT_DRAFT_BASE" "$ovl/after/contract-draft.base" || exit 2
    fi
    CONTRACT_FILE="$ovl/after/feature-contract.json"; CONTRACT_STATE="$ovl/after/contract-state.json"; DECISIONS_JOURNAL="$ovl/after/decisions.jsonl"
    CONTRACT_DRAFT="$ovl/after/contract-draft.toon"; CONTRACT_DRAFT_BASE="$ovl/after/contract-draft.base"; CONTRACT_DRAFT_REJECTION="$ovl/after/contract-draft.rejection.json"
    CONTRACT_DRAFTS_DIR="$ovl/after/contract-drafts"; UNIT_CONTRACT_RENDER_ROOT="$ovl/after/unit-contract"; CONTRACT_PREFLIGHT_PREVIEW=1
    r=0; contract_journal_sync || r=$?
    [ "$r" = 0 ] || exit 11
    if [ "$draft" = 1 ]; then
      a=0; consensus_stage_accepted design && a=1
      r=0; contract_draft_accept "$fid" "$a" || r=$?
      case "$r" in 0) ;; 1) exit 12;; *) exit 2;; esac
    fi
    contract_change_eval > "$ovl/after.json" || exit 2
    contract_change_projection_eval "$ovl/after/projection" > "$ovl/after-projection.json" || exit 2
    _contract_change_file_sha "$CONTRACT_FILE" > "$ovl/after.sha" || exit 2
  ) || rc=$?
  case "$rc" in
    0) ;;
    11|12) jq -nc --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --arg why "$([ "$rc" = 11 ] && echo DECISION_JOURNAL_REJECTED || echo DRAFT_REJECTED)" \
             '{version:$v, verdict:"DEFER", defer_reason:$why}' > "$ovl/plan.json" \
           && mkdir -p "$CONTRACT_CHANGE_DIR" && mv "$ovl/plan.json" "$CONTRACT_CHANGE_DIR/.plan.tmp.$$" || { rm -rf "$ovl"; return 2; }
           rm -rf "$ovl"; CONTRACT_CHANGE_PLAN="$CONTRACT_CHANGE_DIR/.plan.tmp.$$"; return 0;;
    *) rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="변경 후 상태를 판정하지 못함(임시 사본·계약 실행 파일 오류)"; return 2;;
  esac
  base_sha="$(_contract_change_file_sha "$CONTRACT_FILE")"; cand_sha="$(cat "$ovl/after.sha")"
  # 보호 상태: 워커 진입·활성 native 요청·DONE — 이 상태의 변경은 이 판정 없이 수용하지 않는다.
  #   구현 합의 확정만으로는 보호하지 않는다: 워커 진입 전 재합의는 정상 합의 루프다(완료 작업이 없다).
  tree="$(snapshot_worktree_tree)" || { rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="작업 트리 스냅샷 실패"; return 2; }
  if native_pending_present; then
    native="$(jq -nc --arg id "$(native_pending_field '.request_id')" --arg st "$(native_request_field '.state')" --arg slot "$(native_pending_field '.slot')" \
      --arg role "$(native_pending_field '.role')" --arg pre "$(native_request_field '.pre_tree')" --arg cur "$tree" \
      '{request_id:$id, state:$st, slot:$slot, role:$role, pre_tree:$pre, tree_matches:($pre == $cur)}')"
  fi
  gapstep="$(doc_gap_next_step)"
  st="$(jq -r '.status // ""' "$STATE" 2>/dev/null || true)"
  protected_why="$(jq -nc --argjson b "$(cat "$ovl/before.json")" --argjson n "$native" --arg lock "$([ -f "$UNITS_MANIFEST_LOCK" ] && echo 1)" \
    --arg base "$([ -f "$WORK_DIR/worker-baseline.tree" ] && echo 1)" --arg st "$st" '
    [ (if $n != null then "ACTIVE_NATIVE_REQUEST" else empty end),
      (if $lock == "1" or $base == "1" then "WORKER_ENTERED" else empty end),
      (if $st == "DONE" or $st == "USER_ACCEPTED_UNAPPROVED" then "FEATURE_FINISHED" else empty end) ]')"
  # 대기 중인 질문(DOC_GAP gap·합의 에스컬레이션)의 답은 기존 승인 전이다 — 새 결정 후보가 아니다(그 경로의 provenance 검사가 판정한다).
  #   답으로 빼는 줄은 그 이벤트 뒤에 붙고 key·link kind·scope·대기 단계가 맞는 것뿐이다(contract_change_answer_ctx)
  ctx="$(contract_change_answer_ctx)" && entries="$(contract_change_tail_entries)" || { rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="대기 질문·원장 줄을 읽지 못함"; return 2; }
  answerable="$(jq -nc --arg rv "$(review_escalation_open 2>/dev/null && echo 1)" '{review_escalation:($rv == "1")}')"
  inputs="$(contract_change_inputs_json)" || { rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="계획 입력 지문 계산 실패"; return 2; }
  jq -nc --argjson v "$CONTRACT_CHANGE_PLAN_VERSION" --arg fid "$fid" --arg base "$base_sha" --arg cand "$cand_sha" --argjson draft "$([ "$draft" = 1 ] && echo true || echo false)" \
    --argjson tail "$tail" --argjson before "$(cat "$ovl/before.json")" --argjson after "$(cat "$ovl/after.json")" \
    --argjson bp "$(cat "$ovl/before-projection.json")" --argjson ap "$(cat "$ovl/after-projection.json")" --argjson native "$native" \
    --argjson protected "$protected_why" --arg gap "$gapstep" --argjson inputs "$inputs" --argjson ans "$answerable" --argjson ctx "$ctx" --argjson ent "$entries" \
    --arg recovery "$([ -f "$WORK_DIR/recovery/active.json" ] && echo 1)" --arg st "$st" \
    --arg recovery_gap "${CHAIN_RECOVERY_GAP_VALIDATED:-}" \
    --arg gt "$(doc_gap_pending && contract_doc_gap_supersede_target)" --arg gkeys "$(doc_gap_pending && doc_gap_field '[.gaps[].key] | join(",")')" \
    --arg preflight "$(if contract_preflight_configured 2>/dev/null; then echo NOT_RUN; else echo NOT_CONFIGURED; fi)" '
    def ids(f): [.[] | select(f) | .id];
    ($before.units | map({key:.id, value:.}) | from_entries) as $bu
    | def gap_answer($e): $ctx.gap as $g | $g != null and $e.rec.scope == "impl" and $e.ln > $g.journal_lines
          and ($g.step == "WAITING_USER" or $g.fixed_current)
          and any($g.items[]; .key == ($e.rec.link.key // null) and .link_kind == ($e.rec.link.kind // null));
      def escalation_answer($e): ($e.rec.link.kind // "") == "ESCALATION" and ($e.rec.scope | IN("design","impl"))
          and ($ctx.escalation[$e.rec.scope] as $x | $x != null and $e.ln > $x.journal_lines and any($x.items[]; .key == ($e.rec.link.key // null)));
      [ $ent[] | select((gap_answer(.) or escalation_answer(.)) | not) | .rec ] as $newdec
    | ($cand == $base and ($tail | length) == 0) as $noop
    | ($gap == "WAITING_USER" and ($newdec | length) == 0) as $gap_answer_only
    | (($tail | length) > 0 and ($newdec | length) == 0 and ($cand == $base)) as $answers_only
    | ($gt != "" and ($noop | not) and ($gap_answer_only | not) and ($answers_only | not) and ($protected | length) > 0) as $supersede
    # 이 계획의 조치를 모두 적용한 뒤의 합의 동작(consensus_next_action) — gap 을 닫는 계획이면 impl 은 닫은 뒤의 값이다
    | {design:$after.next.design, impl:(if $supersede then $after.impl_next_gap_closed else $after.next.impl end)} as $eff
    | [ ("design", "impl") as $t | select(($before.consensus[$t] == "ACCEPTED" or $before.consensus[$t] == "GAP_RESOLVED") and ($eff[$t] | IN("ACCEPTED","GAP_PATH") | not)) | $t ] as $reconsensus
    | [ ("design", "impl") as $t | select(($eff[$t] | IN("VALIDATOR", "RESUME_ROLE_UNDETERMINED")) and ($reconsensus | index($t) | not)) | $t ] as $reconsensus_pending
    | [ $after.units[] | . as $a | $bu[$a.id] as $b | select($b != null and $b.progress == "DONE" and $b.done_valid and ($a.done_valid | not)) ] as $broken
    | [ $broken[] | select(.status == "STALE") | .id ] as $stale
    | [ $broken[] | select(.status != "STALE") | {id, status} ] as $unknown
    | [ $before.units[] | select(.progress == "DONE" and (.done_valid | not)) | .id ] as $stale_before
    | [ $after.units[] | . as $a | $bu[$a.id] as $b | select($b != null and $b.progress == "IN_PROGRESS" and $b.worker_contract_current and ($a.worker_contract_current | not)) | .id ] as $inprog
    | [ $after.units[] | select(.id as $i | ($stale + $inprog) | index($i)) | .id ][0] as $first
    | (if $first == null then [] else
         [ $after.units | to_entries[] | select(.value.id == $first) | .key ][0] as $fi
         | [ $after.units | to_entries[] | select(.key > $fi and .value.progress == "DONE") | .value.id ] end) as $chain
    | ($before.review_approval == "VALID" and $after.review_approval != "VALID") as $rereview
    | (($ap.units_lock_changed == true or $ap.scope_lock_changed == true) and ($bp.units_lock_changed != true and $bp.scope_lock_changed != true)) as $relock
    | (($ap.units_lock_changed == null) or ($ap.scope_lock_changed == null) or $before.units_list_unknown or $after.units_list_unknown) as $proj_unknown
    | [ (if ($protected | index("FEATURE_FINISHED")) and ($noop | not)
          then {code:"FEATURE_FINISHED", detail:"피처가 이미 끝났다(run-state \($st)) — 끝난 피처의 계약은 이 피처에서 바꾸지 않는다(재합의·재검증으로 돌아가는 재개 경로가 없다). 변경은 새 피처(--new)로 한다"} else empty end),
        (if $native != null and ($native.state | IN("DISPATCHING","DISPATCHED","RESULT_READY")) and ($noop | not)
          then {code:"NATIVE_REQUEST_ACTIVE", detail:"native 요청 \($native.request_id)(\($native.role), \($native.state))이 처리 중이다 — 그 요청은 지금 계약으로 만들어졌다. 결과를 기존 게이트로 처리(DISPATCHING 은 기존 복구 절차)한 뒤 새 상태에서 다시 계획한다"} else empty end),
        (if $native != null and ($native.state | IN("PREPARED","DISPATCHING","DISPATCHED","RESULT_READY") | not) and ($noop | not)
          then {code:"NATIVE_REQUEST_STATE_UNKNOWN", detail:"native 요청 \($native.request_id)의 state(\($native.state))를 판정할 수 없다"} else empty end),
        (if $native != null and $native.state == "PREPARED" and ($native.tree_matches | not) and ($noop | not)
          then {code:"NATIVE_REQUEST_TREE_CHANGED", detail:"미전송 요청 \($native.request_id)의 호출 전 tree(\($native.pre_tree[0:12]))와 지금 작업 트리가 다르다 — 기존 discard 와 같은 조건으로 폐기하지 않는다. 변경을 확인·정리한 뒤 다시 계획한다"} else empty end),
        (if $recovery == "1" and ($recovery_gap == "1" and $gap_answer_only and ($relock | not) and ($proj_unknown | not) and $native == null | not) then {code:"RECOVERY_ACTIVE", detail:"사슬 복구(.agent-work/recovery/active.json)가 활성 상태다 — 이미 승인한 계약과 기록을 보호한다. 기존 복구를 먼저 이어서 마친 뒤 새 계약 변경을 계획한다"} else empty end),
        (if $bp.orphaned_extensions != "" then {code:"SCOPE_EXTENSION_EVIDENCE_MISSING", detail:"원장의 DOC_GAP 범위 확장이 gap 체크포인트에도 lock 에도 없다: \($bp.orphaned_extensions) — - 체크포인트가 이동·삭제됐다. 계약 변경 전에 체크포인트를 되돌린다"} else empty end),
        (if ($ap.unattributed_extensions // "") != "" and ($noop | not)
          then {code:"SCOPE_EXTENSION_UNATTRIBUTED", detail:"적용된 DOC_GAP 범위 확장이 후보 projection 에서 같은 unit·경로에 귀속되지 않는다: \($ap.unattributed_extensions) — 확장이 걸린 unit 의 id 를 바꾸거나 없애면 그 승인(같은 승인의 다른 완료 unit 확장 포함)의 근거가 다음 gap 기록에서 사라진다. 확장이 걸린 unit 의 id 를 유지한다(id 변경은 지원하지 않는다)"} else empty end) ] as $blocked
    | [ (if $native != null and $native.state == "PREPARED" and ($noop | not)
          then {action:"DISCARD_PREPARED_REQUEST", request_id:$native.request_id, slot:$native.slot, pre_tree:$native.pre_tree} else empty end),
        (if $supersede then {action:"SUPERSEDE_DOC_GAP", target:$gt, step:$gap, keys:$gkeys, impl_next:$eff.impl} else empty end),
        (if $relock then {action:"RELOCK_PROJECTION", units_lock_changed:$ap.units_lock_changed, scope_lock_changed:$ap.scope_lock_changed} else empty end) ] as $actions
    | (if $noop and $recovery != "1" then "NO_EFFECT"
       elif ($blocked | length) > 0 then "BLOCKED"
       elif ($protected | length) == 0 then "SAFE"
       elif $gap == "WAITING_USER" and ($newdec | length) == 0 and $native == null then "SAFE"
       elif ($tail | length) > 0 and ($newdec | length) == 0 and ($cand == $base) and $native == null then "SAFE"
       elif ($unknown | length) > 0 or $proj_unknown then "UNKNOWN"
       elif ($reconsensus | length) > 0 or ($stale | length) > 0 or ($inprog | length) > 0 or $rereview or ($actions | length) > 0 or $cand != $base or ($newdec | length) > 0 then "APPROVAL_REQUIRED"
       else "SAFE" end) as $verdict
    | {version:$v, verdict:$verdict, feature_id:$fid,
       binding:{base_canonical_sha256:$base, candidate_canonical_sha256:$cand, draft:$draft, candidate_decisions:$tail, pending_question_answers:(($tail | length) - ($newdec | length)),
                answer_context:$ctx, inputs:$inputs},
       protected:$protected, doc_gap_step:$gap, review_escalation_waiting:$ans.review_escalation,
       effects:({reconsensus:$reconsensus, reconsensus_pending:$reconsensus_pending, units_rerun:$stale, units_in_progress_rerun:$inprog, units_chain_after_first_rerun:$chain,
                units_rerun_fields:[ $after.units[] | select(.id as $i | $stale | index($i)) | {id, changes:(.changes // []), text_only:(.text_only // false)} ],
                units_unknown:$unknown, review_reapproval:$rereview, projection_relock:$relock, native_request:$native,
                units_kept:[ $after.units[] | select(.progress == "DONE" and .done_valid) | .id ], units_stale_before:$stale_before}
                + (if ($chain | length) > 0 then {unit_checkpoint_chain_stop:{reason:"UNIT_CHECKPOINT_CHAIN_STALE", stale_unit:$first, chain_units:$chain, automatic_recovery:false}} else {} end)),
       blocked:$blocked, actions:$actions,
       cost:{model_calls:([ (("design", "impl") as $t | select(($reconsensus + $reconsensus_pending) | index($t))
                              | if $eff[$t] == "RESUME_ROLE_UNDETERMINED" then "consensus-\($t)(first role decided at next run)" else "validator-\($t)(+designer)" end ),
                            (($stale + $inprog)[] | "worker-unit:\(.)"),
                            (if $rereview or (($stale + $inprog) | length) > 0 then "reviewer" else empty end) ]),
             rerun_unit_count:(($stale + $inprog) | length), tokens:"UNKNOWN", duration:"UNKNOWN"},
       project_preflight:$preflight,
       before:$before, after:$after, projection:{before:$bp, after:$ap}}' > "$ovl/plan.json" \
    || { rm -rf "$ovl"; CONTRACT_CHANGE_DETAIL="계획 직렬화 실패"; return 2; }
  # plan_id = 판정 결과와 권위 입력의 정규 직렬화 sha256(jq -S 로 키 순서 고정)
  jq -cS '{verdict, binding, protected, effects, blocked, actions}' "$ovl/plan.json" | sha256_stdin > "$ovl/plan.id" || { rm -rf "$ovl"; return 2; }
  mkdir -p "$CONTRACT_CHANGE_DIR" && jq --arg id "$(cat "$ovl/plan.id")" '.plan_id = $id' "$ovl/plan.json" > "$CONTRACT_CHANGE_DIR/.plan.tmp.$$" \
    || { rm -rf "$ovl"; return 2; }
  rm -rf "$ovl"
  CONTRACT_CHANGE_PLAN="$CONTRACT_CHANGE_DIR/.plan.tmp.$$"
}

# 계획 파일을 plans/<id>.json 으로 보관하고 CONTRACT_CHANGE_PLAN 을 그 경로로 바꾼다(같은 ID 면 같은 내용 — 덮어도 같다). 명령 치환 안에서 부르지 않는다
contract_change_plan_keep() {
  local id dest
  id="$(jq -r '.plan_id' "$CONTRACT_CHANGE_PLAN")" || return 1
  mkdir -p "$CONTRACT_CHANGE_DIR/plans" || return 1
  dest="$CONTRACT_CHANGE_DIR/plans/$id.json"
  mv "$CONTRACT_CHANGE_PLAN" "$dest" || return 1
  CONTRACT_CHANGE_PLAN="$dest"
}
contract_change_plan_drop() { [ -z "$CONTRACT_CHANGE_PLAN" ] || [ "${CONTRACT_CHANGE_PLAN#"$CONTRACT_CHANGE_DIR/plans/"}" != "$CONTRACT_CHANGE_PLAN" ] || rm -f "$CONTRACT_CHANGE_PLAN"; CONTRACT_CHANGE_PLAN=""; }

# 계획의 사람용 요약(같은 계획 JSON 에서 만든다 — 출력 문장을 파싱해 판정하지 않는다)
contract_change_plan_text() { # plan-file
  jq -r '
    def l(a): if (a | length) == 0 then "없음" else (a | join(", ")) end;
    "판정 \(.verdict) (계획 ID \(.plan_id // "-"))",
    (if .draft_rejected then "  [주의] 함께 있던 계약 초안은 거부된다 — 이 계획은 초안을 뺀 새 결정만이다(초안 진단은 일반 실행의 CONTRACT_DRAFT_INVALID)" else empty end),
    (if .verdict == "DEFER" then "  후보가 형식·원장 검사에서 거부된다(\(.defer_reason)) — 기존 거부 경로가 같은 사유로 멈춘다" else
    "  보호 상태: \(l(.protected))\(if .doc_gap_step == "WAITING_USER" then " / DOC_GAP 답 대기 중(gap 답·결속 DEC 는 gap 경로가 판정)" elif (.doc_gap_step // "") != "" then " / DOC_GAP \(.doc_gap_step)" else "" end)",
    "  정본: \(.binding.base_canonical_sha256[0:12]) → \(.binding.candidate_canonical_sha256[0:12])\(if .binding.draft then " (초안)" else "" end) / 새 결정 \(.binding.candidate_decisions | length)줄\(if (.binding.candidate_decisions | length) > 0 then " (" + ([.binding.candidate_decisions[] | .id // "?"] | join(", ")) + ")" else "" end)",
    "  재합의: 이 변경으로 \(l(.effects.reconsensus)) / 이미 대기 중 \(l(.effects.reconsensus_pending // [])) / 리뷰 재승인: \(if .effects.review_reapproval then "필요" else "없음" end)",
    "  완료 unit 재실행: \(l(.effects.units_rerun)) / 진행 중 unit 재실행: \(l(.effects.units_in_progress_rerun)) / 첫 재실행 뒤 완료 unit(사슬 — 기존 UNIT_CHECKPOINT_CHAIN_STALE 정책): \(l(.effects.units_chain_after_first_rerun))",
    (if .effects.unit_checkpoint_chain_stop != null then .effects.unit_checkpoint_chain_stop
      | "  [재개 주의] \(.stale_unit) 의 재실행이 필요하고 뒤 unit(\(.chain_units | join(", ")))의 완료 기록이 남아 있으면, 재합의 뒤 워커를 부르기 전에 \(.reason) 로 멈춘다. 이 계획의 승인은 계약 변경만 승인한다. 자동 원복·replay 는 없다. 실제 재합의와 정지 뒤 별도 사슬 복구 계획과 그 승인이 필요하다" else empty end),
    ((.effects.units_rerun_fields // [])[] | "    \(.id) 의 바뀐 필드: \(l([.changes[] | "\(.id)\(.path)\(if .op == "MODIFY" then "" else "(\(.op))" end)"]))\(if .text_only then " — 문구만(확정 가능): 일반 실행 전에 --contract-impact 의 답 템플릿으로 unit-contract-impact.json 의 unaffected_units 에 넣으면 워커 없이 재검증으로 유지한다" else " — 문구만의 변경이 아니다: 종전대로 다시 돈다" end)"),
    "  영향 판정 불가 unit(UNKNOWN — 기존 영향 확정 unit-contract-impact.json 대상): \(l([.effects.units_unknown[] | "\(.id)(\(.status))"]))",
    "  유지되는 완료 unit: \(l(.effects.units_kept)) / 이 변경 전부터 유효하지 않던 완료 unit(이번 변경 탓이 아니다 — 기존 재개 정책이 다룬다): \(l(.effects.units_stale_before))",
    "  실행 projection lock 재확정: \(if .effects.projection_relock then "필요(unit 범위·분할이 lock 과 달라진다 — impl 재합의 뒤 새 lock)" else "없음" end)",
    "  native 요청: \(if .effects.native_request == null then "없음" else "\(.effects.native_request.request_id) \(.effects.native_request.state) (\(.effects.native_request.slot))" end)",
    (if .review_escalation_waiting then "  [주의] 구현 리뷰 교착(REVIEW_ESCALATION)이 사용자 결정을 기다린다 — 그 답은 원장 결정이 아니라 --review-resolution 으로 낸다. 원장에 붙인 새 결정은 impl 합의 입력을 바꾸는 계약 변경이다" else empty end),
    (.blocked[] | "  [차단] \(.code): \(.detail)"),
    (.actions[] | "  [조치] \(.action)" + (if .action == "DISCARD_PREPARED_REQUEST" then " — 미전송 요청 \(.request_id) 를 보존(ABANDONED)하고 다음 실행이 새 계약으로 새 요청을 발행한다"
      elif .action == "RELOCK_PROJECTION" then " — implementation-units·feature-scope lock 을 contract-change/applied/ 에 보존하고 다음 워커 진입이 새로 확정한다"
      elif .action == "SUPERSEDE_DOC_GAP" then " — 대기 중인 DOC_GAP 체크포인트(\(.step), gap \(.keys))는 이 변경으로 밑바탕 계약이 바뀌어 재개할 수 없다. 적용과 함께 SUPERSEDED 로 닫는다(파일·답·적용된 범위 확장 기록 보존). 닫은 뒤 impl 합의: \(
        {ACCEPTED:"유효하다(재합의 없음)", VALIDATOR:"재합의 — 다음 실행은 impl 검증자부터다", RESUME_ROLE_UNDETERMINED:"진행 중인 합의를 이어 간다(첫 역할은 다음 실행이 정한다)",
         WAITS_FOR_ANSWERS:"에스컬레이션이 사용자 답을 기다린다", RESOLVES_WITHOUT_VALIDATOR:"에스컬레이션이 사용자 답으로 검증자 없이 수리된다", NOT_STARTED:"아직 합의 전이다"}[.impl_next // ""]
        // "다음 실행이 정한다"). gap unit 은 새 계약으로 다시 돈다(대상 \(.target))"
      else "" end)),
    "  예정 모델 호출\(if .effects.unit_checkpoint_chain_stop != null then "(워커·리뷰어는 사슬 문제를 해소한 경우)" else "" end): \(l(.cost.model_calls)) (재실행 unit \(.cost.rerun_unit_count)개, 토큰·시간 \(.cost.tokens))",
    "  프로젝트 계약 preflight: \(.project_preflight) — 적용 직전에 실제로 실행한다" end)' "$1"
}

# 판정 경로 하나(미리 보기·일반 게이트가 같이 쓴다): 초안이 거부되면(DEFER/DRAFT_REJECTED) 같은 후보의 새 결정 줄은 다음 동기화에서 활성화될 수 있다 —
#   초안을 뺀 후보(결정만)를 다시 판정한 계획을 낸다. 반환은 contract_change_plan 과 같다
#   초안을 뺀 후보가 없으면(결정이 없다) 원래의 DEFER 계획을 낸다 — '후보 없음'으로 바꾸지 않는다. 결정만의 계획에는 draft_rejected 를 붙인다(계획 ID 재료 밖 필드).
contract_change_plan_resolved() { # draft-mode
  local rc=0 deferred
  contract_change_plan "${1:-include}" || return $?
  [ "${1:-include}" = include ] && [ "$(jq -r '.verdict + "/" + (.defer_reason // "")' "$CONTRACT_CHANGE_PLAN")" = DEFER/DRAFT_REJECTED ] || return 0
  deferred="$CONTRACT_CHANGE_PLAN.deferred"
  mv "$CONTRACT_CHANGE_PLAN" "$deferred" || return 2
  CONTRACT_CHANGE_PLAN=""
  contract_change_plan exclude || rc=$?
  case "$rc" in
    10) mv "$deferred" "$CONTRACT_CHANGE_DIR/.plan.tmp.$$" || return 2; CONTRACT_CHANGE_PLAN="$CONTRACT_CHANGE_DIR/.plan.tmp.$$"; return 0;;
    0) rm -f "$deferred"
       jq '. + {draft_rejected:{reason:"DRAFT_REJECTED", note:"함께 있던 계약 초안은 형식·소유권 검사에서 거부된다(일반 실행이 CONTRACT_DRAFT_INVALID 로 진단한다) — 이 계획은 초안을 뺀 새 결정만이다"}}' \
         "$CONTRACT_CHANGE_PLAN" > "$CONTRACT_CHANGE_PLAN.tmp" && mv "$CONTRACT_CHANGE_PLAN.tmp" "$CONTRACT_CHANGE_PLAN" || return 2
       return 0;;
    *) rm -f "$deferred"; return "$rc";;
  esac
}

# 일반 실행 게이트(feature-run.sh G0, 원장 동기화·초안 수용 전). 반환: 0 진행(기존 경로) / 1 멈춤(CONTRACT_CHANGE_DETAIL·CONTRACT_CHANGE_REASON) / 2 환경 오류
CONTRACT_CHANGE_REASON=""
contract_change_gate() { # draft-mode
  local rc=0 verdict path
  CONTRACT_CHANGE_REASON=""
  contract_change_plan_resolved "${1:-include}" || rc=$?
  case "$rc" in 0) ;; 10) return 0;; *) return 2;; esac
  verdict="$(jq -r '.verdict' "$CONTRACT_CHANGE_PLAN")" || return 2
  case "$verdict" in
    NO_EFFECT|SAFE|DEFER) contract_change_plan_drop; return 0;;
  esac
  contract_change_plan_keep || return 2
  path="$CONTRACT_CHANGE_PLAN"
  CONTRACT_CHANGE_REASON="CONTRACT_CHANGE_$verdict"
  CONTRACT_CHANGE_DETAIL="$(contract_change_plan_text "$path" | paste -sd' ' - | sed 's/  */ /g') — 계획: $path. 정본·원장·체크포인트·요청·작업 트리는 그대로다(모델 호출 0회)"
  return 1
}

# 적용 트랜잭션(scripts/contract-change-txn.sh). 고정된 피처는 자기 버전의 모듈을 써야 하므로 이 파일 위치에서 찾는다
[ -f "$(dirname "${BASH_SOURCE[0]}")/contract-change-txn.sh" ] || { echo "[FAIL] 스크립트 없음: $(dirname "${BASH_SOURCE[0]}")/contract-change-txn.sh (계약 변경 적용 트랜잭션) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)" >&2; return 1; }
source "$(dirname "${BASH_SOURCE[0]}")/contract-change-txn.sh" || return $?

# ---------- 디자이너 candidate 의 수용 전 판정(consensus-loop.sh 가 부른다) ----------
# 워커 진입 뒤(재합의 — 보통 승인된 계약 변경을 적용한 뒤)의 디자이너 candidate 도 정본을 바꾸는 진입점이다. 지금 정본·원장 대비 candidate(+ 그 disposition 줄)가
#   새로 무효화하는 완료 unit·진행 중 워커 계약·실행 projection lock 을 임시 사본에서 기존 판정 함수로 계산한다(권위 파일 불변, 모델 호출 없음).
#   이미 무효인 unit(승인된 변경이 예고한 재실행)은 세지 않는다 — 승인 범위 안의 재합의는 그대로 수용된다.
# 반환: 0 효과 JSON 출력 / 10 candidate 를 풀 수 없음(수용 함수가 같은 진단으로 거부한다) / 2 환경 오류
contract_change_worker_entered() { [ -f "$UNITS_MANIFEST_LOCK" ] || [ -f "$WORK_DIR/worker-baseline.tree" ]; }
contract_change_candidate_effect() { # candidate.toon [dispositions.jsonl — 판정에 쓰지 않는다]
  local cand="$1" disp="$2" ovl rc=0
  ovl="$(mktemp -d "${TMPDIR:-/tmp}/feature-candidate-effect-XXXXXX")" || return 2
  mkdir -p "$ovl/before" "$ovl/after" || { rm -rf "$ovl"; return 2; }
  feature_contract decode "$cand" > "$ovl/after/feature-contract.json" 2>/dev/null || { rm -rf "$ovl"; return 10; }
  (
    [ ! -f "$CONTRACT_FILE" ] || cp "$CONTRACT_FILE" "$ovl/before/feature-contract.json" || exit 2
    [ ! -f "$CONTRACT_STATE" ] || cp "$CONTRACT_STATE" "$ovl/before/contract-state.json" || exit 2
    [ ! -f "$DECISIONS_JOURNAL" ] || cp "$DECISIONS_JOURNAL" "$ovl/before/decisions.jsonl" || exit 2
    CONTRACT_FILE="$ovl/before/feature-contract.json"; CONTRACT_STATE="$ovl/before/contract-state.json"; DECISIONS_JOURNAL="$ovl/before/decisions.jsonl"
    UNIT_CONTRACT_RENDER_ROOT="$ovl/before/unit-contract"
    contract_change_eval > "$ovl/before.json" && contract_change_projection_eval "$ovl/before/projection" > "$ovl/before-projection.json"
  ) || rc=2
  [ "$rc" != 0 ] || (
    [ ! -f "$CONTRACT_STATE" ] || cp "$CONTRACT_STATE" "$ovl/after/contract-state.json" || exit 2
    [ ! -f "$DECISIONS_JOURNAL" ] || cp "$DECISIONS_JOURNAL" "$ovl/after/decisions.jsonl" || exit 2   # disposition 파일은 원장 형식이 아니고(수용 함수가 원장 줄로 바꾼다) unit 계약 지문과 무관하다 — 붙이지 않는다
    CONTRACT_FILE="$ovl/after/feature-contract.json"; CONTRACT_STATE="$ovl/after/contract-state.json"; DECISIONS_JOURNAL="$ovl/after/decisions.jsonl"
    UNIT_CONTRACT_RENDER_ROOT="$ovl/after/unit-contract"
    contract_change_eval > "$ovl/after.json" && contract_change_projection_eval "$ovl/after/projection" > "$ovl/after-projection.json"
  ) || rc=2
  [ "$rc" != 0 ] || jq -n --slurpfile b "$ovl/before.json" --slurpfile a "$ovl/after.json" --slurpfile bp "$ovl/before-projection.json" --slurpfile ap "$ovl/after-projection.json" '
    ($b[0].units | map({key:.id, value:.}) | from_entries) as $bu
    | {units_rerun:[ $a[0].units[] | . as $x | $bu[$x.id] as $y | select($y != null and $y.progress == "DONE" and $y.done_valid and ($x.done_valid | not)) | .id ],
       units_in_progress_rerun:[ $a[0].units[] | . as $x | $bu[$x.id] as $y | select($y != null and $y.progress == "IN_PROGRESS" and $y.worker_contract_current and ($x.worker_contract_current | not)) | .id ],
       unattributed_extensions:($ap[0].unattributed_extensions // ""),
       projection_relock:(($ap[0].units_lock_changed == true or $ap[0].scope_lock_changed == true) and ($bp[0].units_lock_changed != true and $bp[0].scope_lock_changed != true)),
       projection_unknown:($ap[0].units_lock_changed == null or $ap[0].scope_lock_changed == null or $b[0].units_list_unknown or $a[0].units_list_unknown)}' || rc=2
  rm -rf "$ovl"
  return "$rc"
}
# 효과가 있는 candidate 를 오케스트레이터 초안으로 옮긴다 — 그 뒤는 일반 계약 변경 경로(수용 전 게이트 → 계획 → 사용자 승인 → --contract-change-apply)다.
#   disposition 은 원장에 붙이지 않고 reviews/ 에 그대로 둔다. 이미 초안이 있으면 옮기지 않는다(덮어쓰지 않는다). 반환: 0 옮김 / 1 초안이 이미 있음 / 2 오류
contract_change_candidate_to_draft() { # candidate.toon
  [ ! -e "$CONTRACT_DRAFT" ] || return 1
  cp "$1" "$CONTRACT_DRAFT.tmp.$$" && contract_file_sha "$CONTRACT_FILE" > "$CONTRACT_DRAFT_BASE.tmp.$$" \
    && mv "$CONTRACT_DRAFT_BASE.tmp.$$" "$CONTRACT_DRAFT_BASE" && mv "$CONTRACT_DRAFT.tmp.$$" "$CONTRACT_DRAFT" || return 2
}

# ---------- 체크포인트 무결성(증거 유실 탐지) ----------
# 체크포인트를 옮기는 명시 재시작 자체는 기존 경로다(gap 체크포인트를 치우고 impl 재합의). 막는 것은 그 이동으로 **완료 작업이 기대는 증거**가 사라지는 경우다:
#   범위 확장: 원장의 승인된 DOC_GAP 범위 확장 경로가 이미 lock 에 들어가 완료 unit 의 범위가 됐는데, 지금 gap 체크포인트에 그 근거가 없다 —
#     이대로 진행하면 projection 에서 그 경로가 빠져 완료 unit 이 다시 실행된다(사례 1). 적용 전 확장(lock 에 없음)·현재 gap 의 답은 해당하지 않는다.
#   impl 합의: 워커 진입 lock 이 있는데 consensus-impl.json·user-escalation-resume-impl.json 이 둘 다 없다 — 워커 진입은 impl 합의 뒤에만 일어난다.
# 반환: 0 / 1 (CONTRACT_CHANGE_REASON·CONTRACT_CHANGE_DETAIL)
contract_checkpoint_integrity() {
  local orph
  CONTRACT_CHANGE_REASON=""; CONTRACT_CHANGE_DETAIL=""
  orph="$(contract_change_orphaned_extensions)"
  if [ -n "$orph" ]; then
    CONTRACT_CHANGE_REASON=CHECKPOINT_MISSING
    CONTRACT_CHANGE_DETAIL="완료 작업의 범위가 된 DOC_GAP 범위 확장($orph)의 근거가 gap 체크포인트($DOC_GAP_RESUME)에 없다 — 체크포인트가 옮겨지거나 바뀌었다. 이대로 진행하면 그 경로가 실행 projection 에서 빠져 완료 unit 이 다시 실행된다(최초 실행으로 보지 않는다). 옮긴 체크포인트를 같은 경로로 되돌린 뒤 재실행한다. pending gap 을 닫으려면 파일을 옮기지 말고 --supersede-doc-gap <대상 — --contract-impact 가 보여 준다>(기록 보존, 사용자 승인)을 쓰고, 확장한 범위 자체를 거두려면 계약 변경(초안 → 계획 → 승인 → --contract-change-apply, lock 재확정)으로 한다. 자동 복구·모델 호출 없음"
    return 1
  fi
  if [ -f "$UNITS_MANIFEST_LOCK" ] && [ ! -f "$WORK_DIR/consensus-impl.json" ] && [ ! -f "$(user_escalation_file impl)" ]; then
    CONTRACT_CHANGE_REASON=CHECKPOINT_MISSING
    CONTRACT_CHANGE_DETAIL="워커 진입 lock($UNITS_MANIFEST_LOCK)이 있는데 impl 합의 체크포인트($WORK_DIR/consensus-impl.json · $(user_escalation_file impl))가 없다 — 옮겨지거나 지워졌다. 최초 합의로 보지 않는다(검증자 재호출 없음). 옮긴 파일을 같은 경로로 되돌린 뒤 재실행한다. 자동 복구·모델 호출 없음"
    return 1
  fi
}

# 사용자 결정으로 pending DOC_GAP 체크포인트를 닫는다(파일·gap·범위 확장 기록 보존 — 체크포인트를 옮기는 대신). 처리 중인 native 요청이 있으면 하지 않는다.
#   승인 대상은 체크포인트 하나다: <피처 id>:<gap event_id>:<체크포인트 파일 sha256>(contract_doc_gap_supersede_target). 명령 인자가 지금 체크포인트와 같을 때만 닫는다 —
#   훅(pre_bash_guard.sh)은 그 인자와 1회용 승인 플래그 내용이 같은지를, 러너는 인자와 실제 체크포인트가 같은지를 본다.
# 반환: 0 / 1 대상 없음·거부(CONTRACT_CHANGE_DETAIL) / 2 오류
contract_doc_gap_supersede_target() {
  local fid
  fid="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)}"
  [ -f "$DOC_GAP_RESUME" ] || return 1
  printf '%s:%s:%s' "${fid:-none}" "$(jq -r '.event_id // "none"' "$DOC_GAP_RESUME" 2>/dev/null)" "$(sha256_stdin < "$DOC_GAP_RESUME")"
}
# 변경을 유지하며 이 체크포인트를 벗어나는 안내 한 구절(DOC_GAP_SOURCE_CHANGED 등): 파일을 옮기지 않고 대상이 붙은 공식 닫기 명령을 쓴다 —
#   체크포인트를 옮기면 적용된 범위 확장의 근거가 사라져 다음 실행이 CHECKPOINT_MISSING 으로 되돌리라고 한다. 처리 중인 native 요청이 있으면 닫기도 거부된다
contract_doc_gap_keep_hint() {
  local t; t="$(contract_doc_gap_supersede_target 2>/dev/null)" || t="<대상 — --contract-impact 로 확인>"
  printf '사용자 확인·승인 뒤 파일을 옮기지 말고 bash %s/scripts/feature-run.sh%s --runner-approval --supersede-doc-gap %s 로 이 체크포인트를 닫고(승인 플래그 .claude/ALLOW_CONTRACT_CHANGE 에 그 대상, 파일·답·적용된 범위 확장 기록 보존)' \
    "$SKILL_DIR" "${FEATURE_ID:+ --feature $FEATURE_ID}" "$t"
}
contract_doc_gap_supersede() { # 대상(contract_doc_gap_supersede_target 값)
  local st want="$1" now
  st="$(doc_gap_next_step)"
  case "$st" in
    WAITING_USER|WORKER_PENDING|REVIEW_PENDING) ;;
    *) CONTRACT_CHANGE_DETAIL="닫을 pending DOC_GAP 체크포인트가 없다(단계 ${st:-없음})"; return 1;;
  esac
  now="$(contract_doc_gap_supersede_target)" || { CONTRACT_CHANGE_DETAIL="체크포인트를 읽지 못함"; return 1; }
  [ "$want" = "$now" ] || { CONTRACT_CHANGE_DETAIL="승인한 대상($want)이 지금 체크포인트($now)가 아니다 — 다른 피처·다른 gap 이벤트이거나 승인 뒤 체크포인트가 바뀌었다. 지금 체크포인트를 사용자에게 다시 보이고 승인받는다"; return 1; }
  if native_pending_present; then
    CONTRACT_CHANGE_DETAIL="처리되지 않은 native 요청($(native_pending_field '.request_id'), state $(native_request_field '.state'))이 있다 — 그 요청은 지금 gap 체크포인트 위에서 만들어졌다. 요청을 기존 절차로 처리하거나 사용자 결정 뒤 discard 한 다음 다시 실행한다"
    return 1
  fi
  [ ! -f "$CONTRACT_CHANGE_TXN" ] || { CONTRACT_CHANGE_DETAIL="계약 변경 적용 기록($CONTRACT_CHANGE_TXN)이 남아 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  contract_change_take_approval "$want" || return 1
  doc_gap_supersede "explicit user decision (--supersede-doc-gap $want) at $st" || return 2
  CONTRACT_CHANGE_DETAIL="DOC_GAP 체크포인트($(doc_gap_field '[.gaps[].key] | join(",")'), $st)를 SUPERSEDED 로 닫았다 — 파일·gap·적용된 범위 확장 기록은 그대로다"
}

# 상태를 바꾸되 진행하지 않는 명령(DOC_GAP 닫기·승인된 계약 변경 적용)의 결과 끝 줄: 명령 뒤 지금 상태(정본·체크포인트)에서 옵션 없는 일반 실행이 시작할 단계와 첫 모델 역할.
#   단계별 값은 consensus_next_action 이다 — 계획 조각이나 이전 출력으로 정하지 않는다. 판정 함수가 실패하면 추측하지 않고 다음 실행이 정한다고 쓴다.
contract_next_step() {
  local t v
  [ -f "$CONTRACT_FILE" ] || { echo "다음(지금 상태 기준): 다음 일반 실행이 정한다(계약 정본 없음)"; return 0; }
  for t in design impl; do
    v="$(consensus_next_action "$t" 2>/dev/null)" || { echo "다음(지금 상태 기준): 다음 일반 실행이 정한다($t 합의 상태를 판정하지 못했다)"; return 0; }
    case "$v" in
      ACCEPTED) continue;;
      VALIDATOR) echo "다음(지금 상태 기준): 옵션 없는 일반 실행은 $t 합의(재합의)부터 — 첫 역할은 $t 검증자";;
      RESUME_ROLE_UNDETERMINED) echo "다음(지금 상태 기준): 옵션 없는 일반 실행은 진행 중인 $t 합의를 이어 간다 — 첫 역할(디자이너 또는 검증자)은 다음 실행이 정한다";;
      WAITS_FOR_ANSWERS) echo "다음(지금 상태 기준): $t 합의 에스컬레이션이 사용자 답을 기다린다 — 옵션 없는 일반 실행은 모델 호출 없이 다시 멈춘다";;
      RESOLVES_WITHOUT_VALIDATOR) echo "다음(지금 상태 기준): 옵션 없는 일반 실행은 $t 합의 에스컬레이션을 사용자 답으로 검증자 없이 수리하고 다음 단계로 간다";;
      GAP_PATH) echo "다음(지금 상태 기준): 옵션 없는 일반 실행은 대기 중인 DOC_GAP 경로($(doc_gap_next_step))부터 — 첫 역할은 다음 실행이 정한다";;
      NOT_STARTED) echo "다음(지금 상태 기준): 옵션 없는 일반 실행은 $t 합의를 시작한다 — 첫 역할은 다음 실행이 정한다";;
      *) echo "다음(지금 상태 기준): 다음 일반 실행이 정한다($t 합의 상태 $v)";;
    esac
    return 0
  done
  echo "다음(지금 상태 기준): 합의는 유효하다 — 옵션 없는 일반 실행은 워커 단계부터(어느 unit 부터인지는 다음 실행이 정한다)"
}

# 변경 후보를 활성 경로 밖으로 보관한다(--contract-change-hold): 초안·기준 sha 와, ledger 뒤에 붙은 원장 줄(아직 동기화되지 않은 후보)을 contract-change/held/<시각>/ 로 옮긴다.
#   차단(BLOCKED)된 후보를 거둬 처리 중인 요청의 결과를 지금 계약으로 처리할 수 있게 한다. ledger 앞부분은 건드리지 않는다(append-only). 되돌리려면 보관한 초안을
#   제자리로 옮기고 보관한 원장 줄을 원장 끝에 다시 붙인다.
#   복구 가능한 순서: 사본(원장 끝 줄·초안) → 기록(hold.json: 원장 전체 지문·초안 지문·기준 sha 지문) → 원장 줄 사본 재작성·대조 → 원장 절단 → 초안 이동 → 완료 대조 → 기록 보관. 중단되면 다음 실행(G0)이 기록대로 마저 한다.
# 반환: 0 / 1 보관할 후보 없음·원장 앞부분 변경·마저 할 수 없는 보관(CONTRACT_CHANGE_DETAIL — 마지막은 보관 기록이 남는다) / 2 오류
CONTRACT_CHANGE_HOLD_TXN="$WORK_DIR/contract-change/hold.json"
contract_change_hold() {
  local lines sha now dest tail_n=0 total=0 jsha=MISSING dsha=MISSING bsha=MISSING
  [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관 기록($CONTRACT_CHANGE_HOLD_TXN)이 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  lines="$(contract_state_get '.journal.lines')" && sha="$(contract_state_get '.journal.prefix_sha256')" || return 2
  if [ -f "$DECISIONS_JOURNAL" ]; then
    _contract_change_prefix_is "$lines" "$sha" \
      || { CONTRACT_CHANGE_DETAIL="원장의 기록된 앞부분이 ledger 와 다르다 — 보관하지 않았다(DECISION_JOURNAL_TAMPERED 절차가 먼저다)"; return 1; }
    total="$(contract_journal_lines)"; tail_n=$(( total - lines )); jsha="$(sha256_stdin < "$DECISIONS_JOURNAL")"
  fi
  [ -f "$CONTRACT_DRAFT" ] || [ "$tail_n" -gt 0 ] || { CONTRACT_CHANGE_DETAIL="보관할 변경 후보(초안·ledger 뒤 원장 줄)가 없다"; return 1; }
  # 끝난 보관은 활성 경로에 초안·기준 sha 가 없어야 한다(바로 복원할 수 있게) — 초안 없이 남은 기준 sha 는 옮길 단위가 아니라 보관을 끝낼 수 없다
  [ -f "$CONTRACT_DRAFT" ] || [ ! -e "$CONTRACT_DRAFT_BASE" ] || { CONTRACT_CHANGE_DETAIL="초안 없이 기준 sha($CONTRACT_DRAFT_BASE)만 있다 — 보관하지 않았다(아무것도 바꾸지 않았다). 기준 sha 만 남은 까닭을 사용자와 확인한다"; return 1; }
  now="$(date '+%Y%m%d-%H%M%S')"; dest="$CONTRACT_CHANGE_DIR/held/$now"
  [ ! -e "$dest" ] || dest="$dest-$$"
  mkdir -p "$dest" || return 2
  [ "$tail_n" -le 0 ] || tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" > "$dest/decisions.tail.jsonl" || return 2
  if [ -f "$CONTRACT_DRAFT" ]; then
    dsha="$(sha256_stdin < "$CONTRACT_DRAFT")" && cp "$CONTRACT_DRAFT" "$dest/contract-draft.toon" && [ "$(_contract_change_file_sha "$dest/contract-draft.toon")" = "$dsha" ] || return 2
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || { bsha="$(sha256_stdin < "$CONTRACT_DRAFT_BASE")" && cp "$CONTRACT_DRAFT_BASE" "$dest/contract-draft.base" \
      && [ "$(_contract_change_file_sha "$dest/contract-draft.base")" = "$bsha" ]; } || return 2
  fi
  jq -n --arg d "$dest" --argjson l "$lines" --arg p "$sha" --argjson t "$total" --arg j "$jsha" --arg ds "$dsha" --arg bs "$bsha" --arg at "$(date '+%FT%T%z')" \
    '{version:1, dest:$d, ledger_lines:$l, ledger_prefix_sha256:$p, journal_lines:$t, journal_sha256:$j, draft_sha256:$ds, base_sha256:$bs, started_at:$at}' > "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" \
    && _contract_change_hold_rec_ok "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" && mv "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$" "$CONTRACT_CHANGE_HOLD_TXN" \
    || { rm -f "$CONTRACT_CHANGE_HOLD_TXN.tmp.$$"; CONTRACT_CHANGE_DETAIL="보관 기록을 복구가 받는 형식으로 쓰지 못했다(지문 계산 실패 등) — 보관을 시작하지 않았다(활성 경로 불변, 사본: $dest)"; return 2; }
  _contract_change_fault after-hold-record
  contract_change_hold_finish
}
contract_change_hold_finish() { # 보관 기록의 남은 단계(멱등). 반환: 0 / 1 원장·보관본이 기록과 달라 마저 할 수 없음(CONTRACT_CHANGE_DETAIL, 기록 유지) / 2 오류
  local dest lines psha total jsha dsha bsha cur moved="" tail_f trunc=0 bad="" df bf
  _contract_change_hold_rec_ok "$CONTRACT_CHANGE_HOLD_TXN" || { CONTRACT_CHANGE_DETAIL="보관 기록($CONTRACT_CHANGE_HOLD_TXN)이 온전한 JSON 객체 하나가 아니거나 판정에 쓰는 필드의 형식이 다르다 — 기록만으로 마저 할 수 없어 멈춘다. 기록을 사용자와 확인한다(자동 원복·모델 호출 없음)"; return 1; }
  dest="$(jq -r '.dest' "$CONTRACT_CHANGE_HOLD_TXN")" && lines="$(jq -r '.ledger_lines' "$CONTRACT_CHANGE_HOLD_TXN")" && psha="$(jq -r '.ledger_prefix_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" \
    && total="$(jq -r '.journal_lines' "$CONTRACT_CHANGE_HOLD_TXN")" && jsha="$(jq -r '.journal_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" && dsha="$(jq -r '.draft_sha256' "$CONTRACT_CHANGE_HOLD_TXN")" \
    && bsha="$(jq -r '.base_sha256 // ""' "$CONTRACT_CHANGE_HOLD_TXN")" || return 2
  _contract_change_prefix_is "$lines" "$psha" \
    || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장이 기록 때와 다르다. 앞 ${lines}줄의 지문과 줄바꿈을 확인한 뒤 다시 실행한다"; return 1; }
  tail_f="$dest/decisions.tail.jsonl"
  if [ "$total" -gt "$lines" ]; then
    cur="$(contract_journal_lines)"
    if [ "$cur" = "$total" ] && [ "$(sha256_stdin < "$DECISIONS_JOURNAL")" = "$jsha" ]; then
      # 자른 원장 끝은 보관본 사본에만 남는다 — 중단 사이에 사본이 없어지거나 바뀌었을 수 있으니 자르기 전에 온전한 원장에서 다시 뜬다
      mkdir -p "$dest" && tail -n +"$((lines + 1))" "$DECISIONS_JOURNAL" > "$tail_f.tmp.$$" || { rm -f "$tail_f.tmp.$$"; return 2; }
      [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f.tmp.$$"; } | sha256_stdin)" = "$jsha" ] && mv "$tail_f.tmp.$$" "$tail_f" \
        || { rm -f "$tail_f.tmp.$$"; CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장 줄 사본을 원장에서 다시 떠 대조하지 못했다 — 원장을 자르지 않고 멈춘다"; return 1; }
      trunc=1
    elif [ "$cur" != "$lines" ] || ! _contract_change_prefix_is "$lines" "$psha"; then
      CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장이 기록 때(${total}줄)와도, 절단 뒤(${lines}줄)와도 다르다 — 원장 줄을 잃지 않도록 멈춘다. 보관 사본: $dest"
      return 1
    fi
    if [ ! -f "$tail_f" ] || [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f"; } | sha256_stdin)" != "$jsha" ]; then
      if [ "$trunc" = 1 ]; then CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장 줄 사본($tail_f)을 원장과 맞추지 못했다 — 원장을 자르지 않고 멈춘다"
      else CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)의 원장은 이미 잘렸는데 원장 줄 사본($tail_f)이 없거나 보관 기록과 다르다 — 보관을 마치지 않고 멈춘다. 잘린 원장 끝 $(( total - lines ))줄을 되찾아 그 경로에 두면 다음 실행이 마저 한다"; fi
      return 1
    fi
    # 자른 원장은 ledger 의 앞 줄 그대로일 때만 바꾼다 — 읽기가 끊긴 절단이 ledger 앞부분까지 잃지 않게
    [ "$trunc" = 0 ] || { _contract_change_journal_prefix "$lines" > "$DECISIONS_JOURNAL.tmp.$$" && [ "$(sha256_stdin < "$DECISIONS_JOURNAL.tmp.$$")" = "$psha" ] \
      && mv "$DECISIONS_JOURNAL.tmp.$$" "$DECISIONS_JOURNAL"; } || { rm -f "$DECISIONS_JOURNAL.tmp.$$"; return 2; }
    moved="원장 끝 $(( total - lines ))줄 → $tail_f"
  fi
  _contract_change_fault after-hold-truncate
  if [ "$dsha" != MISSING ] && [ -f "$CONTRACT_DRAFT" ] && [ "$(sha256_stdin < "$CONTRACT_DRAFT")" = "$dsha" ]; then
    mv "$CONTRACT_DRAFT" "$dest/contract-draft.toon" || return 2
    _contract_change_fault after-hold-draft
  fi
  # 초안 이동 직후 중단돼도 기준 파일까지 보관한다. 새 초안이나 보관 때와 다른 기준 파일은 건드리지 않는다(보관본 사본이 없어져도 기록한 지문으로 가린다).
  if [ "$dsha" != MISSING ] && [ ! -e "$CONTRACT_DRAFT" ] && [ -f "$CONTRACT_DRAFT_BASE" ] \
      && [ "$(contract_file_sha "$dest/contract-draft.toon")" = "$dsha" ] && [ "$(contract_file_sha "$CONTRACT_DRAFT_BASE")" = "$bsha" ]; then
    mv "$CONTRACT_DRAFT_BASE" "$dest/contract-draft.base" || return 2
    _contract_change_fault after-hold-base
  fi
  local here
  here="$(pwd -P)"   # 안내 명령은 어느 디렉터리에서 실행해도 같은 보관본을 가리키게 절대 경로로 쓴다(러너의 작업 디렉터리 = 피처 worktree)
  case "$dest" in /*) ;; *) dest="$here/$dest";; esac
  # 완료 대조: 단계마다 '이미 했다'와 '할 수 없었다'가 같아 보인다. 기록을 옮기면 끝난 보관이므로, 그 전에 ledger·원장(보관한 후보의 모양과 무관하게 ledger 의 줄 그대로)·
  #   보관본 전체·활성 경로(보관한 모양과 무관하게 초안·기준 sha 가 없다 — 결정만 보관했어도)를 기록의 지문과 맞춘다. 끝난 보관은 바로 복원할 수 있어야 한다.
  #   기록의 MISSING 은 대조를 건너뛰라는 뜻이 아니라 그 경로에 파일이 없어야 한다는 뜻이다
  tail_f="$dest/decisions.tail.jsonl"; df="$dest/contract-draft.toon"; bf="$dest/contract-draft.base"
  [ "$(_contract_change_ledger)" = "$(jq -ncS --argjson l "$lines" --arg p "$psha" '{lines:$l, prefix_sha256:$p}')" ] || bad="$bad, ledger($CONTRACT_STATE — 보관 때 ${lines}줄 그대로여야 한다)"
  [ "$(contract_journal_lines)" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha" \
    || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 뒤에는 ledger 의 앞 ${lines}줄 그대로여야 한다)"
  if [ "$total" -gt "$lines" ]; then
    [ -f "$tail_f" ] && [ "$( { _contract_change_journal_prefix "$lines"; cat "$tail_f"; } | sha256_stdin)" = "$jsha" ] || bad="$bad, 원장 줄 사본($tail_f — 끝 $(( total - lines ))줄)"
  else
    [ ! -e "$tail_f" ] || bad="$bad, 기록에 없는 원장 줄 사본($tail_f)"
  fi
  [ "$(_contract_change_file_sha "$df")" = "$dsha" ] || bad="$bad, 초안($df — $( [ "$dsha" = MISSING ] && echo '보관 기록에 없다' || echo "sha $dsha"))"
  case "$bsha" in
    "") bad="$bad, 기준 sha 지문(기록에 없어 대조할 수 없다)";;
    *) [ "$(_contract_change_file_sha "$bf")" = "$bsha" ] || bad="$bad, 기준 sha($bf — $( [ "$bsha" = MISSING ] && echo '보관 기록에 없다' || echo "sha $bsha"))";;
  esac
  [ ! -e "$CONTRACT_DRAFT" ] || bad="$bad, 활성 초안($CONTRACT_DRAFT — 보관한 초안$( [ "$dsha" = MISSING ] || printf '(sha %s)' "${dsha:0:12}")이 아니라 옮기지 않았다)"
  [ ! -e "$CONTRACT_DRAFT_BASE" ] || bad="$bad, 활성 기준 sha($CONTRACT_DRAFT_BASE — 보관한 기준 sha 가 아니라 옮기지 않았다)"
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관($CONTRACT_CHANGE_HOLD_TXN)을 마치지 않고 멈춘다 — 보관본·활성 경로가 기록과 다르다: ${bad#, }. 이대로 끝내면 복원할 수 없는 보관본이 된다. 없어지거나 바뀐 파일은 보관 때 내용으로 되돌리고, 보관 뒤 생긴 파일(초안·기준 sha)은 사용자 확인 뒤 활성 경로 밖으로 옮기면 다음 실행이 마저 한다(보관 기록 유지, 자동 원복·모델 호출 없음)"; return 1; }
  [ "$dsha" = MISSING ] || moved="${moved:+$moved, }초안 → $dest/contract-draft.toon$([ ! -f "$dest/contract-draft.base" ] || printf ', 기준 sha → %s' "$dest/contract-draft.base")"
  mv "$CONTRACT_CHANGE_HOLD_TXN" "$dest/hold.json" || return 2
  CONTRACT_CHANGE_DETAIL="변경 후보를 보관했다: $moved. 정본·ledger·체크포인트·요청은 그대로다. 되돌리려면(사용자 확인 뒤, 파일을 손으로 옮기거나 원장에 붙이지 않는다): bash $SKILL_DIR/scripts/feature-run.sh${FEATURE_ID:+ --feature $FEATURE_ID} --contract-change-restore '$dest' — 보관 뒤 새 초안·원장 줄·ledger 변경이 있으면 아무것도 바꾸지 않고 거부한다(그때는 보관본의 변경을 지금 초안·결정으로 새로 옮긴다). 그 뒤 일반 실행이나 --contract-impact 로 다시 계획한다"
}
contract_change_hold_recover() { [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] || contract_change_hold_finish; }

# 보관본 복원(--contract-change-restore <held 디렉터리>): 러너 락 안에서, 보관 뒤 원장·ledger·초안·기준 sha 가 그대로이고(보관한 것의 종류와 무관) 보관본 파일이 hold.json 지문과 같을 때만 보관 때 상태로 되돌린다.
#   보관 뒤 다른 작업(새 결정·새 초안)이 있으면 어떤 파일도 바꾸지 않는다 — 결정 ID 를 다시 매기면 초안의 참조가 어긋나므로 자동으로 합치지 않는다.
#   멱등: 중단 뒤 재실행은 끝난 단계(원장 덧붙임·초안 이동)를 상태로 알아보고 건너뛴다. 끝난 보관본은 restored.json 으로 표시해 다시 붙이지 않는다.
#   첫 변경 전에 복원 기록(restore.json)을 남긴다 — 중단되면 다음 실행의 G0 가 그 기록대로 마저 하므로 일반 실행이 부분 복원 상태를 후보로 보지 않는다.
# 반환: 0 / 1 충돌·이미 복원·잘못된 대상(CONTRACT_CHANGE_DETAIL) / 2 오류
CONTRACT_CHANGE_RESTORE_TXN="$WORK_DIR/contract-change/restore.json"
contract_change_restore() { # held-dir
  local dest held_root rec lines psha total jsha dsha bsha led_l led_p cur appended=0 draft_moved=0 conflicts="" dup tail_f base_f mdest=""
  held_root="$(cd "$CONTRACT_CHANGE_DIR/held" 2>/dev/null && pwd -P)" && dest="$(cd "$1" 2>/dev/null && pwd -P)" \
    || { CONTRACT_CHANGE_DETAIL="보관본 디렉터리가 없다: $1"; return 1; }
  [ "${dest%/*}" = "$held_root" ] || { CONTRACT_CHANGE_DETAIL="$1 은 이 피처의 보관본($held_root/<시각>)이 아니다"; return 1; }
  rec="$dest/hold.json"; tail_f="$dest/decisions.tail.jsonl"
  [ -f "$rec" ] || { CONTRACT_CHANGE_DETAIL="보관이 끝나지 않은 보관본이다($rec 없음) — 일반 실행으로 보관을 마저 끝낸다"; return 1; }
  _contract_change_hold_rec_ok "$rec" || { CONTRACT_CHANGE_DETAIL="보관 기록($rec)이 온전한 JSON 객체 하나가 아니거나 판정에 쓰는 필드의 형식이 다르다 — 보관본을 대조할 수 없어 복원하지 않는다. 기록을 사용자와 확인한다"; return 1; }
  [ ! -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || mdest="$(_contract_change_json "$CONTRACT_CHANGE_RESTORE_TXN" '.dest | strings')" \
    || { CONTRACT_CHANGE_DETAIL="복원 기록($CONTRACT_CHANGE_RESTORE_TXN)이 보관본 경로를 가진 온전한 JSON 객체 하나가 아니다 — 어느 보관본의 복원인지 확정할 수 없어 멈춘다. 기록을 사용자와 확인한다"; return 1; }
  [ -z "$mdest" ] || [ "$mdest" = "$dest" ] || { CONTRACT_CHANGE_DETAIL="다른 보관본($mdest)의 복원이 끝나지 않았다 — 일반 실행으로 그 복원을 먼저 마친다"; return 1; }
  if [ -e "$dest/restored.json" ]; then
    if [ -n "$mdest" ]; then   # 완료 표시 뒤 복원 기록을 치우기 전에 멈췄다 — 표시만 믿지 않고 복원한 상태를 다시 대조하고, 표시가 온전하지 않으면 대조를 마친 뒤 다시 쓴다
      _contract_change_restore_done "$dest" || return $?
      _contract_change_restored_ok "$dest" || _contract_change_restored_write "$dest" || return 2
      mv "$CONTRACT_CHANGE_RESTORE_TXN" "$dest/restore.json" || return 2
      CONTRACT_CHANGE_DETAIL="보관본($dest)의 중단된 복원을 마쳤다"; return 0
    fi
    _contract_change_restored_ok "$dest" || { CONTRACT_CHANGE_DETAIL="완료 표시($dest/restored.json)가 이 보관본·이 보관 기록을 가리키는 온전한 JSON 객체 하나가 아니다 — 복원했는지 확정할 수 없어 다시 붙이지 않는다. 표시와 보관본을 사용자와 확인한다"; return 1; }
    [ "${CONTRACT_CHANGE_RESTORE_RECOVERED:-}" != "$dest" ] || { CONTRACT_CHANGE_DETAIL="보관본($dest)의 중단된 복원을 이번 실행의 복구(G0)가 마쳤다. 다음 일반 실행이나 --contract-impact 가 다시 계획한다"; return 0; }
    CONTRACT_CHANGE_DETAIL="이미 복원한 보관본이다($(jq -r '.restored_at // ""' "$dest/restored.json")) — 다시 붙이지 않는다"; return 1
  fi
  [ ! -f "$CONTRACT_CHANGE_HOLD_TXN" ] && [ ! -f "$CONTRACT_CHANGE_TXN" ] || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관·적용 기록이 있다 — 일반 실행으로 먼저 복구한다"; return 1; }
  lines="$(jq -r '.ledger_lines' "$rec")" && psha="$(jq -r '.ledger_prefix_sha256' "$rec")" && total="$(jq -r '.journal_lines' "$rec")" \
    && jsha="$(jq -r '.journal_sha256' "$rec")" && dsha="$(jq -r '.draft_sha256' "$rec")" && bsha="$(jq -r '.base_sha256 // empty' "$rec")" || return 2
  [ -n "$bsha" ] || { CONTRACT_CHANGE_DETAIL="보관 기록($rec)에 기준 sha 지문이 없다 — 보관본을 대조할 수 없어 복원하지 않는다. 보관한 변경이 필요하면 지금 초안·결정으로 새로 옮긴다"; return 1; }
  led_l="$(contract_state_get '.journal.lines')" && led_p="$(contract_state_get '.journal.prefix_sha256')" || return 2
  [ "$led_l" = "$lines" ] && [ "$led_p" = "$psha" ] || conflicts="$conflicts ; ledger 가 보관 뒤 바뀌었다(보관 때 ${lines}줄, 지금 ${led_l}줄)"
  cur="$(contract_journal_lines)"
  if [ "$cur" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha"; then
    if [ "$total" -gt "$lines" ]; then
      [ -f "$tail_f" ] && [ "$(awk 'END { print NR }' "$tail_f")" = "$(( total - lines ))" ] \
        && [ "$( { [ ! -f "$DECISIONS_JOURNAL" ] || cat "$DECISIONS_JOURNAL"; cat "$tail_f"; } | sha256_stdin)" = "$jsha" ] \
        || conflicts="$conflicts ; 보관한 원장 줄($tail_f)이 없거나 보관 기록(끝 $(( total - lines ))줄, 붙인 뒤 원장 sha $jsha)과 다르다 — 빠지거나 바뀐 결정을 붙이지 않는다"
    else
      [ ! -e "$tail_f" ] || conflicts="$conflicts ; 보관 기록에 없는 원장 줄 파일($tail_f)이 있다"
    fi
  elif [ "$total" -gt "$lines" ] && [ "$cur" = "$total" ] && [ "$(sha256_stdin < "$DECISIONS_JOURNAL")" = "$jsha" ]; then appended=1
  else conflicts="$conflicts ; 원장($DECISIONS_JOURNAL)이 보관 뒤 바뀌었다(보관 직후 ${lines}줄, 지금 ${cur}줄) — 그 사이 기록한 결정과 보관한 결정의 ID 가 겹칠 수 있다"; fi
  if [ "$appended" = 0 ] && [ -s "$tail_f" ] && [ -f "$DECISIONS_JOURNAL" ]; then
    dup="$(jq -rs --slurpfile t "$tail_f" '[.[] | .id? // empty] as $have | [$t[] | .id? // empty | select(. as $i | $have | index($i))] | unique | join(",")' "$DECISIONS_JOURNAL")" || return 2
    [ -z "$dup" ] || conflicts="$conflicts ; 보관한 결정 ID($dup)가 지금 원장에 이미 있다"
  fi
  base_f="$dest/contract-draft.base"
  if [ "$dsha" != MISSING ]; then
    if [ -f "$dest/contract-draft.toon" ]; then
      [ "$(contract_file_sha "$dest/contract-draft.toon")" = "$dsha" ] || conflicts="$conflicts ; 보관한 초안($dest/contract-draft.toon)이 보관 기록(sha $dsha)과 다르다"
      [ ! -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 초안($CONTRACT_DRAFT)이 있다 — 보관 뒤 만든 초안을 덮어쓰지 않는다"
      [ ! -f "$CONTRACT_DRAFT_BASE" ] || [ -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
    elif [ -f "$CONTRACT_DRAFT" ] && [ "$(sha256_stdin < "$CONTRACT_DRAFT")" = "$dsha" ]; then draft_moved=1
      [ ! -f "$base_f" ] || [ ! -f "$CONTRACT_DRAFT_BASE" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
      [ -f "$base_f" ] || base_f="$CONTRACT_DRAFT_BASE"   # 기준 파일까지 옮긴 뒤 중단됐다
    else conflicts="$conflicts ; 보관한 초안($dest/contract-draft.toon)이 없다"; fi
  else
    [ ! -f "$CONTRACT_DRAFT" ] || conflicts="$conflicts ; 활성 초안($CONTRACT_DRAFT)이 있다 — 보관 뒤 만든 초안 위에 보관한 결정을 붙이지 않는다"
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || conflicts="$conflicts ; 활성 기준 sha($CONTRACT_DRAFT_BASE)가 있다"
    [ ! -e "$dest/contract-draft.toon" ] || conflicts="$conflicts ; 보관 기록에 없는 초안($dest/contract-draft.toon)이 있다"
  fi
  if [ "$bsha" = MISSING ]; then [ ! -e "$dest/contract-draft.base" ] || conflicts="$conflicts ; 보관 기록에 없는 기준 sha($dest/contract-draft.base)가 있다"
  elif [ "$(contract_file_sha "$base_f")" != "$bsha" ]; then conflicts="$conflicts ; 보관한 기준 sha($base_f)가 없거나 보관 기록과 다르다"; fi
  [ -z "$conflicts" ] || { CONTRACT_CHANGE_DETAIL="보관본($dest)을 복원하지 않았다${conflicts# ;}. 보관본과 지금 작업은 그대로다 — 보관한 변경이 아직 필요하면 지금 초안·결정으로 새로 옮긴다(결정 ID·원장 줄을 손으로 고치지 않는다)"; return 1; }
  [ -n "$mdest" ] || { jq -n --arg d "$dest" --arg at "$(date '+%FT%T%z')" '{version:1, dest:$d, started_at:$at}' > "$CONTRACT_CHANGE_RESTORE_TXN.tmp.$$" \
    && mv "$CONTRACT_CHANGE_RESTORE_TXN.tmp.$$" "$CONTRACT_CHANGE_RESTORE_TXN"; } || return 2
  _contract_change_fault after-restore-record
  # 붙인 원장은 보관 전 원장 전체 지문(journal_sha256)과 같을 때만 바꾼다 — 읽기가 끊긴 사본이 원장을 덮지 않게
  if [ -s "$tail_f" ] && [ "$appended" = 0 ]; then
    { if [ -f "$DECISIONS_JOURNAL" ]; then cp "$DECISIONS_JOURNAL" "$DECISIONS_JOURNAL.tmp.$$"; else : > "$DECISIONS_JOURNAL.tmp.$$"; fi; } && cat "$tail_f" >> "$DECISIONS_JOURNAL.tmp.$$" \
      && [ "$(sha256_stdin < "$DECISIONS_JOURNAL.tmp.$$")" = "$jsha" ] && mv "$DECISIONS_JOURNAL.tmp.$$" "$DECISIONS_JOURNAL" || { rm -f "$DECISIONS_JOURNAL.tmp.$$"; return 2; }
  fi
  _contract_change_fault after-restore-journal
  if [ "$dsha" != MISSING ]; then
    [ "$draft_moved" = 1 ] || mv "$dest/contract-draft.toon" "$CONTRACT_DRAFT" || return 2
    _contract_change_fault after-restore-draft
    [ ! -f "$dest/contract-draft.base" ] || mv "$dest/contract-draft.base" "$CONTRACT_DRAFT_BASE" || return 2
    _contract_change_fault after-restore-base
  fi
  _contract_change_restore_done "$dest" || return $?
  _contract_change_restored_write "$dest" || return 2
  _contract_change_fault after-restore-marked
  mv "$CONTRACT_CHANGE_RESTORE_TXN" "$dest/restore.json" || return 2
  CONTRACT_CHANGE_DETAIL="보관본($dest)을 되돌렸다:$([ ! -s "$tail_f" ] || printf ' 원장 끝 %s줄' "$(awk 'END{print NR}' "$tail_f")")$([ "$dsha" = MISSING ] || printf ' 초안·기준 sha'). 다음 일반 실행이나 --contract-impact 가 다시 계획한다"
}
# 완료 표시(restored.json)는 이 보관본과 그 보관 기록(hold.json 지문)을 가리킨다 — 다른 보관본에서 옮겨 온 표시나 손상된 표시를 완료로 보지 않는다
_contract_change_restored_ok() { [ "$(_contract_change_json "$1/restored.json" '.dest == $d and .hold_sha256 == $h and (.restored_at | type) == "string"' --arg d "$1" --arg h "$(contract_file_sha "$1/hold.json")")" = true ]; }
_contract_change_restored_write() {
  jq -n --arg at "$(date '+%FT%T%z')" --arg d "$1" --arg h "$(contract_file_sha "$1/hold.json")" '{restored_at:$at, dest:$d, hold_sha256:$h}' > "$1/restored.json.tmp.$$" \
    && mv "$1/restored.json.tmp.$$" "$1/restored.json" || { rm -f "$1/restored.json.tmp.$$"; return 1; }
}
_contract_change_restore_done() { # 보관본 — 복원 완료를 표시하기 전 대조: ledger 그대로, 원장 = 보관 전 전체, 초안·기준 sha = 보관 때 지문(보관본에서 빠짐). 반환: 0 / 1(CONTRACT_CHANGE_DETAIL) / 2
  local d="$1" r="$1/hold.json" lines psha total jsha dsha bsha bad=""
  lines="$(jq -r '.ledger_lines' "$r")" && psha="$(jq -r '.ledger_prefix_sha256' "$r")" && total="$(jq -r '.journal_lines' "$r")" \
    && jsha="$(jq -r '.journal_sha256' "$r")" && dsha="$(jq -r '.draft_sha256' "$r")" && bsha="$(jq -r '.base_sha256 // ""' "$r")" || return 2
  [ "$(_contract_change_ledger)" = "$(jq -ncS --argjson l "$lines" --arg p "$psha" '{lines:$l, prefix_sha256:$p}')" ] || bad="$bad, ledger($CONTRACT_STATE — 보관 때 ${lines}줄)"
  if [ "$total" -gt "$lines" ]; then
    [ "$(contract_journal_lines)" = "$total" ] && [ "$(_contract_change_file_sha "$DECISIONS_JOURNAL")" = "$jsha" ] || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 전 ${total}줄)"
  else
    [ "$(contract_journal_lines)" = "$lines" ] && _contract_change_prefix_is "$lines" "$psha" || bad="$bad, 원장($DECISIONS_JOURNAL — 보관 전 ${lines}줄)"
  fi
  # 기록의 MISSING 은 보관 때 그 경로에 파일이 없었다는 뜻이다 — 복원 뒤에도 없어야 한다(보관 뒤 생긴 초안·기준 sha 를 복원 결과로 받지 않는다)
  [ "$(_contract_change_file_sha "$CONTRACT_DRAFT")" = "$dsha" ] && [ ! -e "$d/contract-draft.toon" ] \
    || bad="$bad, 초안($CONTRACT_DRAFT — $( [ "$dsha" = MISSING ] && echo '보관 때 없었다' || echo "sha ${dsha:0:12}"))"
  case "$bsha" in
    "") bad="$bad, 기준 sha 지문(보관 기록에 없어 대조할 수 없다)";;
    *) [ "$(_contract_change_file_sha "$CONTRACT_DRAFT_BASE")" = "$bsha" ] && [ ! -e "$d/contract-draft.base" ] \
         || bad="$bad, 기준 sha($CONTRACT_DRAFT_BASE — $( [ "$bsha" = MISSING ] && echo '보관 때 없었다' || echo "sha ${bsha:0:12}"))";;
  esac
  [ -z "$bad" ] || { CONTRACT_CHANGE_DETAIL="보관본($d)의 복원을 마치지 않고 멈춘다 — 복원한 상태가 보관 기록과 다르다: ${bad#, }. 복원 기록($CONTRACT_CHANGE_RESTORE_TXN)은 그대로다. 그 파일을 보관 때 상태로 되돌리면(보관 때 없던 파일은 사용자 확인 뒤 활성 경로 밖으로) 다음 실행이 마저 한다(자동 원복·모델 호출 없음)"; return 1; }
}
contract_change_restore_recover() { # G0: 끝나지 않은 복원을 기록대로 마저 한다. 반환은 contract_change_restore 와 같다
  local dest rc=0
  [ -f "$CONTRACT_CHANGE_RESTORE_TXN" ] || return 0
  dest="$(_contract_change_json "$CONTRACT_CHANGE_RESTORE_TXN" '.dest | strings')" \
    || { CONTRACT_CHANGE_DETAIL="끝나지 않은 보관본 복원 기록($CONTRACT_CHANGE_RESTORE_TXN)이 보관본 경로를 가진 온전한 JSON 객체 하나가 아니다 — 어느 보관본의 복원인지 확정할 수 없어 멈춘다. 기록을 사용자와 확인한다"; return 1; }
  contract_change_restore "$dest" || rc=$?
  case "$rc" in
    0) CONTRACT_CHANGE_RESTORE_RECOVERED="$dest";;
    1) CONTRACT_CHANGE_DETAIL="끝나지 않은 보관본 복원($CONTRACT_CHANGE_RESTORE_TXN)을 마저 하지 못한다: $CONTRACT_CHANGE_DETAIL"; return 1;;
    *) return 2;;
  esac
}
