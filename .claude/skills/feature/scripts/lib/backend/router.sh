#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/backend/router.sh
# 역할 → CLI/backend 라우팅(role_cli·role_backend·role_bin·require_role_bins)·run_readonly_json_role/run_edit_role(backend 별 구현으로 위임만)·role_raw_diag_tail.
# 레거시 실행 본문은 backend/legacy/claude-cli.sh(claude -p·워커 CLI 도구 제한)·backend/legacy/codex-cli.sh(codex exec)에, native·App Server 는 브리지·연결부에 있다.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 577–887)
# =============================================================

# =============================================================
# 역할 → CLI 라우팅과 공통 호출 헬퍼
# 역할별 CLI 를 스크립트에 고정하지 않는다. 모델 ID(또는 <ROLE>_CLI 명시)로 claude/codex 를 고르고,
# 역할이 요구하는 실행 형태(읽기 전용+스키마 JSON / 편집)를 두 CLI 의 플래그로 각각 옮긴다.
# =============================================================
cli_for_model() { # model → claude|codex (이름으로 정할 수 없으면 1)
  case "$1" in
    claude*)                 printf 'claude' ;;
    gpt-*|o[0-9]*|codex*)    printf 'codex' ;;
    *)                       return 1 ;;
  esac
}
role_model()  { local v="${1}_MODEL"; [ "$1" = DESIGNER ] && v=DESIGN_REVISION_MODEL; printf '%s' "${!v}"; } # DESIGNER 역할은 DESIGN_REVISION_MODEL 을 읽는다
role_effort() { local v="${1}_EFFORT"; printf '%s' "${!v}"; }
role_cli() { # ROLE(DESIGNER|VALIDATOR|WORKER|REVIEWER|FIXER) → claude|codex
  local role="$1" override_var="${1}_CLI" override model
  override="${!override_var:-}"; model="$(role_model "$role")"
  if [ -n "$override" ]; then
    case "$override" in
      claude|codex) ;;
      *) echo "[FAIL] config.sh $override_var='$override' — claude 또는 codex 만 허용" >&2; return 1 ;;
    esac
    # native 라우팅에서는 모델 이름이 backend 를 정한다 — 이름으로 판정되는 모델을 반대 CLI 로 강제하는 모순된 재정의를 조용히 받지 않는다.
    # (이름으로 판정할 수 없는 모델에 대한 명시 지정은 그대로 허용한다. legacy_cli 는 종전 의미 그대로다. 줄이 없거나 빈 값이면 native 다.)
    if [ "${CLAUDE_BACKEND:-native}" = native ]; then
      local by_name; by_name="$(cli_for_model "$model" || true)"
      if [ -n "$by_name" ] && [ "$by_name" != "$override" ]; then
        echo "[FAIL] ROLE_CLI_CONFLICT: $role 모델 '$model' 은 이름으로 $by_name 인데 config.sh $override_var='$override' 가 반대로 강제한다 — 모델 기준 라우팅(CLAUDE_BACKEND=native)에서는 허용하지 않는다. $override_var 를 비우거나 모델을 바꿔라" >&2
        return 1
      fi
    fi
    printf '%s' "$override"; return 0
  fi
  cli_for_model "$model" \
    || { echo "[FAIL] 모델 '$model'($role) 의 CLI 를 이름으로 정하지 못함 — config.sh 에 $override_var=claude|codex 를 지정" >&2; return 1; }
}
# 실행 backend: 모델(→ role_cli)과 CLAUDE_BACKEND 가 정한다. 역할 이름으로 분기하지 않는다.
#   codex_cli        = `codex exec` / `codex exec resume` (CODEX_BACKEND=legacy_exec — 명시했을 때만)
#   codex_app_server = 하네스가 직접 띄운 `codex app-server` JSON-RPC (CODEX_BACKEND=app_server — 이 줄이 없거나 빈 값인 config.sh 포함)
#   CLAUDE_BACKEND 도 같다: 줄이 없거나 빈 값이면 native, legacy_cli 는 명시했을 때만.
# role_cli 는 모델 계열(claude|codex)만 답한다 — 실행 수단은 반드시 이 함수로 가린다(codex 라는 이유로 exec 경로에 들어가지 않게).
role_backend() { # ROLE → claude_native | claude_cli | codex_cli | codex_app_server
  local cli; cli="$(role_cli "$1")" || return 1
  case "$cli" in
    codex)
      case "${CODEX_BACKEND:-app_server}" in
        app_server) printf 'codex_app_server' ;;
        legacy_exec) printf 'codex_cli' ;;
        *) echo "[FAIL] config.sh CODEX_BACKEND='${CODEX_BACKEND}' — app_server 또는 legacy_exec 만 허용" >&2; return 1 ;;
      esac ;;
    claude)
      case "${CLAUDE_BACKEND:-native}" in
        native) printf 'claude_native' ;;
        legacy_cli) printf 'claude_cli' ;;
        *) echo "[FAIL] config.sh CLAUDE_BACKEND='${CLAUDE_BACKEND}' — native 또는 legacy_cli 만 허용" >&2; return 1 ;;
      esac ;;
  esac
}
role_service_tier() { # ROLE → Codex App Server 로 도는 역할의 유효 서비스 등급(미설정·다른 backend 면 출력 없음)
  local v="${1}_SERVICE_TIER" backend tier
  backend="$(role_backend "$1")" || return 1
  [ "$backend" = codex_app_server ] || return 0
  tier="${!v:-}"
  case "$tier" in
    fast|priority) printf 'priority' ;;
    *) printf '%s' "$tier" ;;
  esac
}
role_bin() { # ROLE → 실행 파일 (native Agent 는 실행 파일이 없다 — 빈 값)
  case "$(role_backend "$1")" in claude_cli) printf '%s' "$CLAUDE_BIN" ;; codex_cli|codex_app_server) printf '%s' "$CODEX_BIN" ;; claude_native) printf '' ;; *) return 1 ;; esac
}
require_role_bins() { # ROLE... [+ 공용 도구...] : 설정된 역할이 실제로 쓰는 CLI 만 설치 확인
  local item bin
  for item in "$@"; do
    case "$item" in
      DESIGNER|VALIDATOR|WORKER|REVIEWER|FIXER)
        bin="$(role_bin "$item")" || return 1 ;;
      *) bin="$item" ;;
    esac
    [ -n "$bin" ] || continue   # native Agent 로 라우팅된 역할은 CLI 설치를 요구하지 않는다
    command -v "$bin" >/dev/null 2>&1 || { echo "[FAIL] '$bin' 미설치 (${item})" >&2; return 1; }
  done
}

# 읽기 전용·스키마 강제 JSON 역할(검증자·리뷰어).
#   결과 JSON → $out. 부산물: claude 는 $out.raw(전체 응답, structured_output 추출 전), codex 는 $out.events.jsonl(--json stdout) + $out.stderr.log.
#   conventions: 프롬프트에 이미 들어 있으면 "" 를 넘긴다. claude 는 --append-system-prompt, codex 는 프롬프트 앞 블록으로 붙인다.
#   두 CLI 모두 같은 session_name(key) 이면 '수용된' 세션을 이어간다(claude --resume / codex exec resume). 호출자가 호출마다 다른 이름을 주면
#   fresh 다(합의 루프의 검증자). 세션 확정은 호출자의 role_session_accept 가 한다 — 이 함수는 스테이징까지만.
#   두 CLI 모두 invocation 마다 usage.jsonl 에 행 1개(log_role_usage).
RUN_READONLY_INVOCATION_ID=""   # 마지막 run_readonly_json_role 의 invocation id — 호출자가 무효 출력 기록(invalid-review.json)에 남긴다
run_readonly_json_role() { # ROLE session_name usage_label schema_file out_json prompt conventions
  local role="$1" session="$2" label="$3" schema="$4" out="$5" prompt="$6" conv="$7" model effort cli inv
  ! declare -F parent_decision_guard >/dev/null || parent_decision_guard
  model="$(role_model "$role")"; effort="$(role_effort "$role")"; cli="$(role_cli "$role")" || return 1
  local USAGE_ROW_EXTRA_JSON; USAGE_ROW_EXTRA_JSON="$(usage_row_extra_json "$role" "$effort" "$prompt" "$conv")"   # 이 호출 트리의 usage 기록 함수만 본다(동적 범위)
  # native Agent backend: 요청 발행(exit 42) 또는 캡처된 결과의 검증·물질화. 반환했다면 $out 은 이번 요청의 결과다(스키마·계약 검사는 호출자 그대로).
  if [ "$(role_backend "$role")" = claude_native ]; then
    native_role_call readonly "$role" "$session" "$label" "$prompt" "$conv" "$schema" "$out" "" || return 1
    RUN_READONLY_INVOCATION_ID="$NATIVE_LAST_REQUEST_ID"
    return 0
  fi
  native_pending_guard "$role" "$label"   # 다른 호출 지점의 native 요청이 남아 있으면 그 위에서 CLI 를 부르지 않는다(없으면 no-op)
  # Codex App Server backend: 같은 인자·같은 $out·같은 종료 의미로 런타임에 위임한다(scripts/codex-app-server.sh). 아래 codex exec 분기는 legacy_exec 전용이다.
  # 부산물은 $out.appserver.jsonl(서버 stdout 원문) · $out.appserver.sent.jsonl · $out.stderr.log — codex exec 의 $out.events.jsonl 과 형식이 달라 이름을 나눈다.
  if [ "$(role_backend "$role")" = codex_app_server ]; then
    codex_app_run_readonly "$role" "$session" "$label" "$schema" "$out" "$prompt" "$conv"; return $?
  fi
  cost_budget_admit "$role" "$model" "$effort" "$label"   # 비용 예산(설정했을 때만): 넘으면 invocation 을 만들기 전에 멈춘다(scripts/lib/cost-budget.sh)
  inv="$(new_invocation_id)"; RUN_READONLY_INVOCATION_ID="$inv"
  case "$cli" in
    codex)  codex_cli_run_readonly "$role" "$session" "$label" "$schema" "$out" "$prompt" "$conv" "$model" "$effort" "$inv" ;;
    claude) claude_cli_run_readonly "$role" "$session" "$label" "$schema" "$out" "$prompt" "$conv" "$model" "$effort" "$inv" ;;
  esac
}

# 읽기 전용 역할 호출 하나(결과 JSON $out, 세션 key)의 컨텍스트 압축 관측: true / false / unknown. 세션 수용(role_session_accept) 뒤에 부른다.
# false 는 그 backend 의 기록이 압축 없음을 증명할 때만 낸다:
#   native     — 캡처(기본 $out.raw, 워커는 넷째 인자로 준 캡처 파일)의 boolean compaction_observed.
#   App Server — preflight 가 서버의 thread/compacted 알림 지원을 확인했고(capabilities.compaction_notify), 이 key 의 호출 기록이 수용(ACCEPTED)된
#                재조정 아닌 호출이며 그 기록의 로그·thread 가 이 결과·확정 원장과 같고, 로그의 모든 줄이 JSON 이고, 그 thread·turn 의 turn/completed 가 있을 때.
#                그 thread 의 압축 알림(thread/compacted 또는 contextCompaction item)이 보이면 true.
#   claude CLI json·codex exec — 압축 이벤트가 보이면 true, 아니면 unknown(압축 없음을 증명하지 못한다).
readonly_role_compaction_state() { # ROLE out_json key [native-capture-file]
  local out="$2" key="${3:-}" capture="${4:-$2.raw}" state rec log thr turn
  case "$(role_backend "$1")" in
    claude_native)
      state="$(jq -r 'if (.compaction_observed | type) == "boolean" then (.compaction_observed | tostring) else "unknown" end' "$capture" 2>/dev/null)" || state=unknown
      printf '%s' "${state:-unknown}" ;;
    codex_app_server)
      log="$out.appserver.jsonl"; rec="$WORK_DIR/.session-$key.codex-turn.json"
      [ -n "$key" ] && [ -s "$log" ] && [ -f "$rec" ] || { printf unknown; return 0; }
      thr="$(jq -r 'select(.state == "ACCEPTED" and (.recovered // false) != true) | .thread_id // empty' "$rec" 2>/dev/null)"
      turn="$(jq -r '.turn_id // empty' "$rec" 2>/dev/null)"
      [ -n "$thr" ] && [ -n "$turn" ] && [ "$(jq -r '.events_log // ""' "$rec" 2>/dev/null)" = "$log" ] \
        && [ "$(jq -r '.thread_id // ""' "$WORK_DIR/.session-$key.codex.json" 2>/dev/null)" = "$thr" ] || { printf unknown; return 0; }
      state="$(jq -Rrn --arg thr "$thr" --arg turn "$turn" --argjson notify "$(jq -c '.capabilities.compaction_notify == true' "$WORK_DIR/.codex-app-server-preflight.json" 2>/dev/null || echo false)" '
        [inputs | (fromjson? // "BAD")] as $ev
        | def mine: (.params.threadId // .params.thread_id // "") == $thr;
          if any($ev[]; type == "object" and mine and (.method == "thread/compacted" or .params.item.type? == "contextCompaction")) then "true"
          elif ($notify | not) or any($ev[]; type != "object" or ((.feature_skill_note | type) == "string" and (.feature_skill_note | test("dropped")))) then "unknown"
          elif any($ev[]; .method == "turn/completed" and mine and .params.turn.id? == $turn) then "false"
          else "unknown" end' "$log" 2>/dev/null)" || state=unknown
      printf '%s' "${state:-unknown}" ;;
    *)
      if grep -Eqs '"subtype"[[:space:]]*:[[:space:]]*"compact_boundary"|"type"[[:space:]]*:[[:space:]]*"[A-Za-z_.]*compact[A-Za-z_.]*"' "$out.raw" "$out.events.jsonl"; then printf true
      else printf unknown; fi ;;
  esac
}

# 편집 역할(디자이너·수정자·워커). 원문 출력을 $raw(claude) 또는 $raw.events.jsonl + $raw.stderr.log(codex) 에 남기고 CLI 종료 코드를 그대로 돌려준다(호출자가 set +e 로 받는다).
#   schema_file/out_json 이 비어 있지 않으면 스키마 강제 JSON 을 out_json 에 남긴다(워커). claude 는 structured_output 을 추출한다.
#   conventions 는 run_readonly_json_role 과 같다. 나머지 인자는 claude 에만 붙는 추가 플래그(예: --allowedTools Bash).
#   role=WORKER 면 위 워커 CLI 도구 제한이 두 CLI 모두에 붙는다(DESIGNER/FIXER 는 그대로).
#   [Added] 전역 출력: RUN_EDIT_ROLE_CLI_RC = CLI 프로세스의 실제 종료 코드(반환값과 다를 수 있다 — claude result 판정 실패 시 반환값은 1 이지만 CLI rc 는 그대로 남긴다),
#   RUN_EDIT_ROLE_RESULT_DIAG = claude result 판정 진단(CLAUDE_RESULT_MISSING|MULTIPLE|INVALID, 정상이면 빈 값). 호출자가 가드·보고에 쓴다.
RUN_EDIT_ROLE_CLI_RC=0; RUN_EDIT_ROLE_RESULT_DIAG=""; RUN_EDIT_ROLE_INVOCATION_ID=""
run_edit_role() { # ROLE session_name usage_label raw_out prompt conventions schema_file out_json [claude_extra_args...]
  local role="$1" session="$2" label="$3" raw="$4" prompt="$5" conv="$6" schema="$7" out="$8"; shift 8
  local model effort cli rc=0 inv rr_before
  RUN_EDIT_ROLE_CLI_RC=0; RUN_EDIT_ROLE_RESULT_DIAG=""; RUN_EDIT_ROLE_INVOCATION_ID=""
  ! declare -F parent_decision_guard >/dev/null || parent_decision_guard
  model="$(role_model "$role")"; effort="$(role_effort "$role")"; cli="$(role_cli "$role")" || return 1
  local USAGE_ROW_EXTRA_JSON; USAGE_ROW_EXTRA_JSON="$(usage_row_extra_json "$role" "$effort" "$prompt" "$conv")"   # 이 호출 트리의 usage 기록 함수만 본다(동적 범위)
  # native Agent backend: 도구 제한은 agent 정의(tools allowlist — Agent·ScheduleWakeup 없음)가 강제하므로 claude 전용 추가 인자("$@")는 쓰지 않는다.
  # 반환값은 CLI rc 와 같은 의미다(0 = 보고 수신, 1 = Agent 는 돌았지만 쓸 수 있는 보고 없음) — 호출자의 기존 게이트·가드가 그대로 판정한다.
  # 편집 역할은 리뷰 결정 기록(scripts/lib/state/review-resolution.sh)을 쓸 수 없다 — 호출 전후 해시를 대조한다. native 재실행 pass 는 요청 발행 때의 값과 비교한다(값이 없는 옛 요청은 비교하지 않는다).
  if [ "$(role_backend "$role")" = claude_native ]; then
    if native_resume_active "$role" "$label"; then rr_before="$(native_pre_get review_resolution_state 2>/dev/null)" || rr_before=""
    else rr_before="$(review_resolution_state_hash)"; native_pre_put review_resolution_state "$rr_before"; fi
    native_role_call edit "$role" "$session" "$label" "$prompt" "$conv" "$schema" "$out" "$raw" || rc=$?
    [ -z "$rr_before" ] || review_resolution_edit_check "$rr_before" "$role $label"
    RUN_EDIT_ROLE_INVOCATION_ID="$NATIVE_LAST_REQUEST_ID"; RUN_EDIT_ROLE_CLI_RC="$rc"
    [ "$rc" -eq 0 ] || RUN_EDIT_ROLE_RESULT_DIAG="NATIVE_REPORT_UNUSABLE"
    # 세션 확정 시점은 claude CLI 경로와 같다: 스키마 없는 편집 역할(디자이너·수정자)은 보고를 받은 호출(rc 0)에서 확정하고,
    # 스키마 역할(워커)은 호출자의 role_session_accept 가 결과 검증 뒤에 확정한다. 리뷰 결정 기록을 바꾼 호출의 세션은 확정하지 않는다.
    if [ "$rc" -eq 0 ] && [ -z "$schema" ] && ! review_resolution_guard_active; then native_session_accept "$role" "$session" "$label" || return 1; fi
    return "$rc"
  fi
  native_pending_guard "$role" "$label"
  rr_before="$(review_resolution_state_hash)"
  # Codex App Server backend: 런타임에 위임한다. 워커의 하위 Agent 금지(agents.enabled=false)는 그 호출의 자식 프로세스 인자로만 들어가 다른 역할에 새지 않는다.
  # 반환값: 0 완료 / 10 turn/start 전 실패(모델 0회) / 20 turn 실패 / 30 완료 여부 불명 / 1 호출 전 중단. claude 전용 추가 인자("$@")는 쓰지 않는다.
  # 30(불명)은 '끝났지만 종료 코드만 비정상'이 아니다 — 호출자는 범위 안 변경이 있어도 다음 검증자·리뷰어로 넘기지 않는다(codex_app_stop_if_uncertain).
  if [ "$(role_backend "$role")" = codex_app_server ]; then
    codex_app_run_edit "$role" "$session" "$label" "$raw" "$prompt" "$conv" "$schema" "$out"; rc=$?
    review_resolution_edit_check "$rr_before" "$role $label"
    return "$rc"
  fi
  cost_budget_admit "$role" "$model" "$effort" "$label"   # 비용 예산(설정했을 때만): 넘으면 invocation 을 만들기 전에 멈춘다
  inv="$(new_invocation_id)"; RUN_EDIT_ROLE_INVOCATION_ID="$inv"   # CLI 실행 전 preflight 실패(위 return 1)는 invocation 이 아니다
  case "$cli" in
    codex)  codex_cli_run_edit "$role" "$session" "$label" "$raw" "$prompt" "$conv" "$schema" "$out" "$model" "$effort" "$inv" ;;
    claude) claude_cli_run_edit "$role" "$session" "$label" "$raw" "$prompt" "$conv" "$schema" "$out" "$model" "$effort" "$inv" "$@" ;;
  esac
  rc=$?   # 위임 함수를 || 조건 안에서 부르지 않는다 — 기준 인라인 코드처럼 호출자의 errexit 가 위임 함수 안에서도 그대로 적용된다
  review_resolution_edit_check "$rr_before" "$role $label"
  # claude 스키마 없는 편집 역할(디자이너·수정자)의 세션 확정 — 리뷰 결정 기록을 바꾼 호출의 세션은 확정하지 않는다
  [ "$cli" != claude ] || [ "$rc" -ne 0 ] || [ -n "$schema" ] || review_resolution_guard_active || claude_session_commit "$session"
  return "$rc"
}
# 편집 역할 실패 진단용 tail: codex 는 $raw.stderr.log, claude 는 $raw.
role_raw_diag_tail() { # raw
  if [ -f "$1.stderr.log" ]; then tail -20 "$1.stderr.log"; elif [ -f "$1" ]; then tail -20 "$1"; fi
}
