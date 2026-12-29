#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/run-control.sh
# 러너 단일 실행 락, 상태 기록, 정지 출구(NEED_USER·NEED_DOCS·native 인계·ENV_ERROR), 예기치 않은 종료 처리
# feature-run.sh 가 source 한다(최상위 흐름을 그 자리에서 실행한다). 직접 실행하지 않는다.
# =============================================================

# ---------- 러너 단일 실행 락 (원자적 claim) ----------
# pid 파일만으로는 "확인 → 기록" 사이에 두 러너가 같은 트리에 들어올 수 있다. mkdir 은 원자적이라 먼저 만든 쪽만 진입한다.
# 죽은 pid 가 남긴 stale 락은 회수한다. 다른 피처의 부트스트랩도 이 락의 pid 로 이 트리에 러너가 살아 있는지 본다(feature-worktree.sh).
RUNNER_LOCK_DIR="$WORK_DIR/.runner.lock"
runner_lock_pid_alive() { # pid-file
  local pid
  [ -f "$1" ] || return 1
  IFS= read -r pid < "$1"
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null
}
# claim 은 mkdir + pid 기록까지 한 단위다. 락은 있는데 pid 가 아직 없으면 "다른 러너가 mkdir 직후 pid 를 쓰는 중"일 수 있으므로
# stale 로 보고 훔치지 않는다(활성 락 탈취 방지가 pid 없이 죽은 극단적 stale 의 자동 회수보다 우선). pid 가 있고 죽었을 때만 회수한다.
write_runner_lock_pid() { printf '%s\n' "$$" > "$RUNNER_LOCK_DIR/pid" || { rmdir "$RUNNER_LOCK_DIR" 2>/dev/null || true; return 1; }; }
claim_runner_lock() {
  if mkdir "$RUNNER_LOCK_DIR" 2>/dev/null; then write_runner_lock_pid; return $?; fi
  [ -f "$RUNNER_LOCK_DIR/pid" ] || return 1
  runner_lock_pid_alive "$RUNNER_LOCK_DIR/pid" && return 1
  local stale="$RUNNER_LOCK_DIR.stale.${BASHPID:-$$}"
  mv "$RUNNER_LOCK_DIR" "$stale" 2>/dev/null || return 1
  rm -rf "$stale"
  mkdir "$RUNNER_LOCK_DIR" 2>/dev/null || return 1
  write_runner_lock_pid
}
# native 자동 재개(native-continuation.sh)가 띄운 실행은 락 경합을 75 로 알린다 — 감시자가 환경 오류(1)와 구별해 state 를 다시 보고 기다린다.
if ! claim_runner_lock; then
  lock_pid="$(cat "$RUNNER_LOCK_DIR/pid" 2>/dev/null || true)"
  cont_dir="$ROOT/$WORK_DIR/native-agent"
  cont_status_cmd="bash $(feature_shell_word "$SKILL_DIR/scripts/native-continuation.sh") status --dir $(feature_shell_word "$cont_dir")"
  if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null \
    && holder_rid="$(bash "$SKILL_DIR/scripts/native-continuation.sh" status --dir "$cont_dir" --holder-pid "$lock_pid" 2>/dev/null)"; then
    echo "[FAIL] 이 트리($ROOT)에서 러너가 이미 실행 중(pid $lock_pid) — 자동 재개 요청 $holder_rid 가 진행을 소유한다. 같은 명령을 다시 실행하지 않고 [FEATURE-CONTINUATION] 알림을 기다린다. 상태 확인(읽기 전용): $cont_status_cmd" >&2
  else
    echo "[FAIL] 이 트리($ROOT)에서 러너가 이미 실행 중이거나 시작 중(pid ${lock_pid:-기록 중}) — 이 피처의 다른 러너가 돌고 있다. 같은 트리에서 러너를 두 번 돌리지 않는다. 상태 확인(읽기 전용): $cont_status_cmd. pid 없이 남은 락이 확실히 죽은 것이면 $RUNNER_LOCK_DIR 을 직접 지운다" >&2
  fi
  [ -z "${FEATURE_CONTINUATION_PARENT:-}" ] || exit 75; exit 1
fi
release_runner_lock() { [ "$(cat "$RUNNER_LOCK_DIR/pid" 2>/dev/null)" = "$$" ] && rm -rf "$RUNNER_LOCK_DIR"; return 0; }
# 부모 세션 결속 기록(parent-sessions.jsonl — 부모 오케스트레이터 사용량 귀속의 근거, scripts/lib/parent-usage.sh 가 읽는다). 락을 잡은 실행마다 한 줄, 읽기 전용 미리 보기는 제외.
# 세션 id 는 이 실행을 띄운 Claude Code 세션의 환경 값이다 — 없으면 기록하지 않는다. 기록 실패는 경고만(실행을 막지 않는다).
record_parent_session() {
  [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ "$CONTRACT_IMPACT" = 0 ] || return 0
  jq -nc --arg sid "$CLAUDE_CODE_SESSION_ID" --arg pid "${CLAUDE_PID:-}" --arg cp "${FEATURE_CONTINUATION_PARENT:-}" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg kind "$(if [ -n "${FEATURE_CONTINUATION_PARENT:-}" ]; then echo continuation; elif [ "$NEW" = 1 ]; then echo new; elif [ "$NEW_REVIEW_ATTEMPT" = 1 ]; then echo new-review-attempt; elif [ "$FINALIZE" = 1 ]; then echo finalize; elif [ "$APPLY_DECISION" = 1 ]; then echo apply-decision; elif [ -n "$RECORD_DECISION_INPUT" ]; then echo record-decision; else echo run; fi)" \
    '{session_id: $sid, claude_pid: (if $pid == "" then null else $pid end), kind: $kind,
      continuation_parent_request_id: (if $cp == "" then null else $cp end), started_at: $at}' >> "$WORK_DIR/parent-sessions.jsonl" \
    || echo "[WARN] 부모 세션 결속 기록 실패($WORK_DIR/parent-sessions.jsonl) — 이 실행의 부모 사용량 귀속 근거가 빠진다" >&2
}
# --new 에서는 이전 결속을 archive 한 뒤 새 세션만 기록한다.
[ "$NEW" = 1 ] || record_parent_session
# 자동 재개로 뜬 실행은 락을 잡은 뒤 재개 대상이 그대로인지 본다 — 감시자의 재개 직전 확인과 락 획득 사이에 다른 실행이 처리했으면 아무것도 하지 않고 75 로 돌려준다.
if [ -n "${FEATURE_CONTINUATION_PARENT:-}" ]; then
  cont_req="$(jq -r '.request_path // empty' "$WORK_DIR/native-agent/pending.json" 2>/dev/null || true)"
  if [ "$(jq -r '.request_id // empty' "$WORK_DIR/native-agent/pending.json" 2>/dev/null || true)" != "$FEATURE_CONTINUATION_PARENT" ] \
     || [ "$(jq -r '.state // empty' "$cont_req" 2>/dev/null || true)" != RESULT_READY ]; then
    echo "[CONTINUATION] 락 획득 뒤 확인: pending 이 재개 대상 요청($FEATURE_CONTINUATION_PARENT, RESULT_READY)이 아니다 — 다른 실행이 처리했다. 아무것도 하지 않는다" >&2
    release_runner_lock; exit 75
  fi
fi

STATE="$WORK_DIR/run-state.json"
RUNNER_PREVIOUS_STOP="$(runner_previous_stop)"
WORKER_RESULT="$WORK_DIR/worker-result.json"
WORKER_SCHEMA="$SKILL_DIR/schemas/worker-result.schema.json"

# --new에서는 tee가 live.log를 열기 전에 이전 로그를 아카이브한다.
# 열린 파일을 나중에 mv하면 tee가 아카이브된 inode에 계속 쓰게 된다.
ARCHIVE_NAME="${ARCHIVE_AS:-$(date '+%Y%m%d-%H%M%S')}"
if [ "$NEW" = 1 ] && [ -f "$WORK_DIR/live.log" ]; then
  mkdir -p "$WORK_DIR/archive/$ARCHIVE_NAME"
  mv "$WORK_DIR/live.log" "$WORK_DIR/archive/$ARCHIVE_NAME/live.log"
fi
# Claude Code는 3·42를 도구 오류로 처리할 수 있어 PostToolUse만으로는 반복 출력을 줄일 수 없다.
# 감시자가 읽는 자동 재개 로그와 진단은 그대로 둔다. 업무 판정과 종료 코드는 이 필터를 거치지 않는다.
if feature_parent_view && [ -z "${FEATURE_CONTINUATION_PARENT:-}" ] && [ -s "$SKILL_DIR/scripts/lib/parent-output.awk" ]; then
  exec > >(tee -a "$WORK_DIR/live.log" | LC_ALL=C awk -f "$SKILL_DIR/scripts/lib/parent-output.awk") 2>&1
else
  exec > >(tee -a "$WORK_DIR/live.log") 2>&1
fi

# 하위 루프가 같은 live.log에 tee를 중첩해 로그를 중복 기록하지 않게 한다.
export FEATURE_LIVE_TEE=1

# ---------- 상태 기록 (임시 파일 + mv 원자 교체) ----------
# state 는 재개 '힌트'다. 각 stage 진입 시 필요한 산출물 존재·지문을 별도로 확인한다.
# 재개 지점(아래 '재개 지점 결정')에서 run-state 를 읽기 전의 기록(G0·G1 의 멈춤 — 계약 변경 게이트·변조 탐지 등)은 아직 읽지 않은 누적 값을 0 으로 덮지 않는다:
#   test_retries·fast_check_retries·stale_count 와 stage 힌트는 기존 run-state 의 값을 그대로 잇는다(멈춤·보관만으로 유료 수정 한도가 초기화되지 않는다).
RUN_STATE_LOADED=0
write_state() { # stage status reason detail
  [ "${STATE_WRITES_FROZEN:-0}" = 0 ] || return 0
  local now; now="$(date '+%F %T')"
  local stage="$1" retries="${TEST_RETRIES:-0}" stale="${STALE_COUNT:-0}" fcr="${FAST_CHECK_RETRIES:-0}" state_in="$STATE"
  [ -f "$STATE" ] || state_in=/dev/null
  if [ "$RUN_STATE_LOADED" != 1 ] && [ -f "$STATE" ]; then
    retries="$(jq -r '.test_retries // 0' "$STATE")"; stale="$(jq -r '.stale_count // 0' "$STATE")"; fcr="$(jq -r '.fast_check_retries // 0' "$STATE")"
    stage="$(jq -r --arg s "$1" '.stage // $s' "$STATE")"
  fi
  # NEED_USER 멈춤에 WAIT_PLAN_ID·WAIT_PLAN_CANDIDATE(계약 변경 승인 대기)가 있으면 그 계획을 history 항목에 싣는다 — 멈춤과 기다리는 계획이 한 번의 교체로 게시된다.
  #   바로 앞 항목이 같은 사유·같은 계획의 멈춤이면 그 대기의 처음 시각(plan.since)을 잇는다. 러너는 읽지 않는다(관찰자 Feature Watch 용)
  #   기존 history 는 명령행 인자가 아니라 파일에서 읽는다 — 긴 history 가 인자 길이 한도를 넘어 상태 전이를 잃지 않게 한다(파일 없음 = 빈 history)
  jq -s --arg stage "$stage" --arg status "$2" --arg reason "$3" --arg detail "$4" --arg now "$now" \
    --argjson retries "$retries" --argjson stale "$stale" --argjson fast_check_retries "$fcr" \
    --arg plan "${WAIT_PLAN_ID:-}" --arg cand "${WAIT_PLAN_CANDIDATE:-}" --argjson action "${FEATURE_NEXT_ACTION:-null}" \
    '(.[0].history // []) as $history
     | (if $reason=="" then null else $reason end) as $r
     | (if $status == "NEED_USER" and $plan != "" and $cand != "" then
          ($history | last) as $prev
          | {id:$plan, candidate_canonical_sha256:$cand,
             since:(if ($prev | type) == "object" and $prev.status == "NEED_USER" and $prev.reason == $r and ($prev.plan | type) == "object"
                       and $prev.plan.id == $plan and ($prev.plan.since | type) == "string" then $prev.plan.since else $now end)}
        else null end) as $p
     | {version:1, stage:$stage, status:$status, reason:$r,
      detail:(if $detail=="" then null else $detail end), test_retries:$retries, stale_count:$stale, fast_check_retries:$fast_check_retries,
      updated_at:$now, history:($history + [{stage:$stage,status:$status,reason:$r,at:$now} + (if $p == null then {} else {plan:$p} end)])}
      + (if $action == null then {} else {next_action:$action} end)' \
    "$state_in" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
log() { echo "[$(date '+%F %T')] [feature-run] $*"; }
# [Added: GOAL-6] 종료 공통 비용 보고 — DONE 뿐 아니라 NEED_USER/NEED_DOCS/ENV_ERROR 로 멈출 때도 usage_summary 의 같은 숫자로 보고하고 usage-summary.json 을 갱신한다.
# 일반 중단은 요약 직전에 usage_collect 를 한 번 부른다(완료·재조회는 사후 보고서가 이미 불렀다). 수집이 실패하거나 온전하지 않으면 usage_summary 가 확인한 부모 금액을 부분 집계(partial)로 낸다.
# 자식은 usage.jsonl 을 다시 집계할 뿐이라 이중 카운트가 없다. usage.jsonl 도 귀속된 부모 요청도 없으면(실제 invocation 전 실패) 빈 상태로 표시한다. 모델 호출 없음, 종료 코드·상태 불변.
report_usage_on_exit() { # [terminal-observation]
  # 완료 상태 보호는 그대로 유지한다. 확정 종료/재조회에서만 파생 비용 요약을 갱신한다.
  [ "${STATE_WRITES_FROZEN:-0}" = 0 ] || [ "${1:-}" = terminal-observation ] || return 0
  local summary cost_line collected
  if [ "${1:-}" != terminal-observation ]; then
    collected="$(usage_collect "$ROOT" "$WORK_DIR" 2>/dev/null)" || collected='{"parent":{"failed":true},"native":{"failed":true}}'
    ! jq -e '.parent.failed' <<< "$collected" >/dev/null 2>&1 || log "[WARN] 부모 오케스트레이터 사용량 수집 실패 — 부모 비용은 이전에 확인한 금액까지만 반영한다(0 달러 아님)"
    ! jq -e '.native.failed' <<< "$collected" >/dev/null 2>&1 || log "[WARN] native 호출 사용량 재관측 실패 — 자식 비용은 이전에 확인한 금액까지만 반영한다(0 달러 아님)"
  fi
  if ! summary="$(usage_summary "$WORK_DIR/usage.jsonl" 2>/dev/null)"; then
    log "[WARN] 비용(usage_summary): $WORK_DIR/usage.jsonl 을 집계하지 못했다(읽을 수 없는 줄이 있을 수 있다) — 비용 미관측(0 달러 아님), usage-summary.json 은 갱신되지 않았다"
    return 0
  fi
  if [ "$summary" = '{}' ]; then
    log "비용(usage_summary): child invocation 없음 — usage.jsonl 없음(시작 전 중단)"
    return 0
  fi
  printf '%s\n' "$summary" > "$WORK_DIR/usage-summary.json.tmp" && mv "$WORK_DIR/usage-summary.json.tmp" "$WORK_DIR/usage-summary.json" \
    || log "[WARN] 비용 요약 파일을 갱신하지 못했다: $WORK_DIR/usage-summary.json"
  cost_line="$(usage_cost_report_line "$WORK_DIR/usage.jsonl" "$summary")" || cost_line=""
  [ -z "$cost_line" ] || log "$cost_line (상세: $WORK_DIR/usage-summary.json)"
  return 0
}
stop_need_user() { # reason detail
  log "NEED_USER ($1): $2"
  # 복구 정지는 모두 판정을 싣는다 — 분류를 넘기지 않은 정지 지점도 모델을 부를 수 없는 판정으로 끝난다.
  if [ -z "${FEATURE_RESULT_RECOVERY:-}" ]; then
    case "$1" in
      UNIT_CHECKPOINT_CHAIN_STALE) recovery_guard_publish BLOCKED_UNSAFE GUARD_UNCLASSIFIED;;
      WORKER_OUTCOME_UNCERTAIN)
        if [ -e "$WORK_DIR/recovery/active.json" ] || [ -L "$WORK_DIR/recovery/active.json" ]; then recovery_guard_publish BLOCKED_UNSAFE GUARD_UNCLASSIFIED; fi;;
    esac
  fi
  [ -z "${FEATURE_RESULT_RECOVERY:-}" ] || log "사슬 복구 판정: $FEATURE_RESULT_RECOVERY"
  runner_action_prepare NEED_USER "$1"
  runner_progress_mark NEED_USER "$1"
  write_state "$STAGE" NEED_USER "$1" "$2"
  report_usage_on_exit
  skill_reference_hint NEED_USER "$1"
  feature_result_block 2 NEED_USER "$1" "$2"
  exit 2
}
stop_need_docs() {
  log "NEED_DOCS ($1): $2"
  runner_action_prepare NEED_DOCS "$1"
  runner_progress_mark NEED_DOCS "$1"
  write_state "$STAGE" NEED_DOCS "$1" "$2"
  report_usage_on_exit
  skill_reference_hint NEED_DOCS "$1"
  feature_result_block 3 NEED_DOCS "$1" "$2"
  exit 3
}
# ---------- native Agent 인계 (scripts/native-agent-bridge.sh) ----------
# exit 42 NATIVE_AGENT_REQUIRED: 실패도 사용자 질문도 아니다 — 메인 Claude Code 가 pending 요청을 dispatch(또는 완료 대기)한 뒤 같은 명령을 재실행한다.
# 하위 루프(consensus/impl-review)가 42 로 끝났을 때와 이 프로세스 안의 호출(run_worker)이 요청을 발행했을 때 모두 여기로 온다 — ENV_ERROR·성공으로 바꾸지 않는다.
# exit 42 전에 결과 준비 뒤의 재개 책임을 런타임 감시자(scripts/native-continuation.sh)에 넘긴다 — dispatch 안내보다 먼저.
# 감시자를 띄우지 못하면 dispatch 안내 없이 멈춘다(요청은 PREPARED 그대로, 유료 dispatch 전). FEATURE_NATIVE_CONTINUATION=manual 은 명시적 수동 재실행 선택이다.
NATIVE_CONTINUATION_STATUS=""
NATIVE_CONTINUATION_WAIT_CMD=""   # 이미 dispatch 된 요청에 살아 있는 깨우기가 없을 때의 후속 대기 명령
native_continuation_arm() {
  [ -z "$NATIVE_CONTINUATION_STATUS" ] || return 0
  local req state rid out
  case "${FEATURE_NATIVE_CONTINUATION:-auto}" in
    auto) ;;
    manual) NATIVE_CONTINUATION_STATUS=manual; return 0;;
    *) env_error "FEATURE_NATIVE_CONTINUATION 은 auto 또는 manual 이어야 한다: '${FEATURE_NATIVE_CONTINUATION}'";;
  esac
  req="$(native_request_file)"; state="$(native_request_field '.state')"; rid="$(native_request_field '.request_id')"
  case "$state" in PREPARED|DISPATCHING|DISPATCHED|RESULT_READY) ;; *) NATIVE_CONTINUATION_STATUS=not_applicable; return 0;; esac
  # 자동 재개로 띄운 실행이 같은 요청 그대로 다시 42 면 새 감시자를 띄우지 않는다(같은 결과의 반복 재개 금지 — 감시자가 RESUME_NO_PROGRESS 로 남긴다).
  if [ "${FEATURE_CONTINUATION_PARENT:-}" = "$rid" ]; then NATIVE_CONTINUATION_STATUS=no_progress; return 0; fi
  if out="$(bash "$SKILL_DIR/scripts/native-continuation.sh" start --dir "$(native_dir)" --request "$req" --launch-root "$LAUNCH_ROOT" \
        --runner "$SKILL_DIR/scripts/feature-run.sh" ${FEATURE_ID:+--feature "$FEATURE_ID"} --origin "$LAUNCH_ORIGIN" --launch-env "$LAUNCH_ENV_JSON" --launch-env-names "$LAUNCH_ENV_NAMES_JSON" --resume-argv "$RESUME_ARGV_JSON" --runtime-id "$(binding_runtime_id)" 2>&1)"; then
    NATIVE_CONTINUATION_STATUS=armed
    NATIVE_CONTINUATION_WAIT_CMD="$(sed -n 's/^\[CONTINUATION\] WAKE_UNREGISTERED wait-command: //p' <<< "$out")"
    log "$out"
    return 0
  fi
  NATIVE_CONTINUATION_STATUS=failed
  NATIVE_DISPATCH_PRINTED=1
  stop_need_user NATIVE_CONTINUATION_UNAVAILABLE "native 요청 $rid($state)의 자동 재개 감시자를 띄우지 못했다 — dispatch 하지 않는다(요청은 그대로, 모델 호출 0회): $out. 원인을 해소한 뒤 같은 feature-run 명령을 다시 실행한다. 감시 없이 수동 재실행으로 진행하려면 사용자 결정 뒤 FEATURE_NATIVE_CONTINUATION=manual 로 실행한다"
}
stop_native_required() {
  local req state range_ok=0 detail
  native_continuation_arm
  req="$(native_request_file)"; state="$(native_request_field '.state')"
  case "$state" in
    DISPATCHED|RESULT_READY) range_ok=1;;
    PREPARED) case "$(native_request_field '.agent_definition_written')" in ""|null) range_ok=2;; esac;;
  esac
  log "NATIVE_AGENT_REQUIRED (request $(native_request_field '.request_id'), $(native_request_field '.role'), state ${state:-?}): $req"
  detail="native Agent 요청 $req — 메인 Claude Code 가 pending.json 의 dispatch 한 줄로 Agent/SendMessage 를 한 번 호출한다(DISPATCHING·DISPATCHED 면 다시 보내지 않는다). 재개: $( [ "$NATIVE_CONTINUATION_STATUS" = armed ] && echo "결과 준비 뒤 자동(감시자)" || echo "같은 명령 재실행(${NATIVE_CONTINUATION_STATUS:-감시 없음})")"
  # 러너 출력 축약(scripts/hooks/tool-output.sh)은 결과 블록의 detail 만 남긴다 — 후속 대기 명령은 여기에도 싣는다
  [ -z "$NATIVE_CONTINUATION_WAIT_CMD" ] || detail="$detail. 후속 대기 필요(이 세대를 기다리는 깨우기 없음): Bash run_in_background: true 로 한 번 실행한다 — $NATIVE_CONTINUATION_WAIT_CMD"
  write_state "$STAGE" NATIVE_AGENT_REQUIRED "${state:-PREPARED}" "$detail"
  [ -n "${NATIVE_DISPATCH_PRINTED:-}" ] || native_print_dispatch
  report_usage_on_exit
  skill_reference_hint NATIVE_AGENT_REQUIRED "" "$range_ok"
  feature_result_block 42 NATIVE_AGENT_REQUIRED "${state:-PREPARED}" "$detail"
  exit 42
}
# 하위 루프는 dispatch 안내를 출력하지 않고 42 로 올린다 — 이 프로세스가 감시자를 띄운 뒤에 출력한다(감시 준비 전의 안내로 dispatch 되지 않게).
export FEATURE_NATIVE_DEFER_PRINT=1
# 브리지가 이 프로세스 안에서 요청을 발행·거부했을 때 부르는 콜백(하위 루프에는 정의되지 않는다 — 그쪽은 종료 코드로 올라온다).
native_on_required() { NATIVE_DISPATCH_PRINTED=1; stop_native_required; }
# NATIVE_AGENT_RESTART_REQUIRED 는 결과 불수용이 아니다 — 요청을 만들기 전(또는 PREPARED 요청을 dispatch 하기 전)에 agent 정의의 등록 증거가 없어 멈춘 것이다.
# 같은 43 경로로 올라오지만 사유 코드를 그대로 NEED_USER 의 reason 으로 쓴다(세션 재시작 뒤 같은 명령을 재실행하면 진행한다).
native_on_rejected() {
  [ "$1" != NATIVE_AGENT_RESTART_REQUIRED ] || stop_need_user NATIVE_AGENT_RESTART_REQUIRED "$2"
  stop_need_user NATIVE_RESULT_REJECTED "native Agent 결과 불수용 — $1: $2. 자동 재호출·자동 원복·자동 fresh 없음. 요청·캡처: $WORK_DIR/native-agent/ (pending.json, requests/, results/). 그대로 재실행하면 모델 호출 0회로 같은 사유로 멈춘다"
}
# 하위 루프의 종료 코드 42/43/44 를 그대로 올린다(모든 stage 의 case 가 먼저 부른다).
# 44 = 하위 루프가 새 유료 호출 직전에 비용 예산으로 멈췄다(scripts/lib/cost-budget.sh) — 그 기록(cost-budget-stop.json)의 사유로 이 프로세스가 같은 멈춤을 한다.
native_propagate_rc() { # rc
  local stop
  case "$1" in
    42) stop_native_required;;
    43) native_on_rejected "$(cut -d: -f1 "$WORK_DIR/native-agent/last-rejection.txt" 2>/dev/null || echo NATIVE_RESULT_REJECTED)" "$(cut -d: -f2- "$WORK_DIR/native-agent/last-rejection.txt" 2>/dev/null | sed 's/^ //')";;
    44) stop="$WORK_DIR/cost-budget-stop.json"
        jq -e '(.reason | type) == "string" and (.detail | type) == "string"' "$stop" >/dev/null 2>&1 \
          || env_error "하위 루프가 비용 예산 멈춤(exit 44)으로 끝났지만 그 기록($stop)을 읽지 못했다"
        [ "$(jq -r '.status' "$stop")" != ENV_ERROR ] || env_error "$(jq -r '.detail' "$stop")"
        stop_need_user "$(jq -r '.reason' "$stop")" "$(jq -r '.detail' "$stop")";;
  esac
}
env_error() {
  log "ENV_ERROR: $*"
  runner_action_prepare ENV_ERROR ENV_ERROR
  write_state "${STAGE:-preflight}" ENV_ERROR ENV_ERROR "$*"
  report_usage_on_exit
  skill_reference_hint ENV_ERROR ""
  feature_result_block 1 ENV_ERROR ENV_ERROR "$*"
  exit 1
}
# [Modified: 리뷰 3] 예기치 않은 종료(set -e·시그널 등 명시적 종료 함수를 거치지 않은 경로)에도 비용 보고를 남긴다. 명시적 경로(DONE/stop_need_user/
# stop_need_docs/env_error)는 이미 report_usage_on_exit 를 불렀고 상태를 기록했으므로, 여기서는 상태가 아직 ENV_ERROR 가 아닐 때만 1회 보고한다(이중 출력 없음).
# 결과 블록은 명시적 종료가 이미 냈으면 다시 내지 않는다. 동결된(DONE·사용자 수용) 실행의 exit 1 은 재승인 거부·인자 조합 거부다 — 상태를 쓰지 않으므로 블록도 내지 않는다.
# 사유를 이미 아는 exit 1 은 '예기치 않은 종료'가 아니다 — 그 문장을 결과 블록의 detail 로 쓴다
FEATURE_EXIT_DETAIL=""
fail_known() { FEATURE_EXIT_DETAIL="$*"; echo "[FAIL] $*" >&2; exit 1; }
on_unexpected_exit() { # rc
  local why="${FEATURE_EXIT_DETAIL:-예기치 않은 종료 (exit $1)}"
  runner_action_prepare ENV_ERROR ENV_ERROR
  if ! jq -e '.status=="ENV_ERROR"' "$STATE" >/dev/null 2>&1; then
    write_state "${STAGE:-preflight}" ENV_ERROR ENV_ERROR "$why"
    [ -z "${WORK_DIR:-}" ] || report_usage_on_exit
  fi
  [ "${STATE_WRITES_FROZEN:-0}" = 1 ] || feature_result_block "$1" ENV_ERROR ENV_ERROR "$why"
}
# 미리 보기는 어느 종료 경로(preflight 의 env_error·예기치 않은 종료 포함)에서도 run-state·usage-summary 를 쓰지 않는다 —
# 조회가 DONE 을 ENV_ERROR 로 덮으면 다음 일반 재실행이 DONE 조기 종료를 지나쳐 다시 돈다. 사유는 로그·종료 코드로만 남는다.
if [ "$CONTRACT_IMPACT" = 1 ]; then write_state() { :; }; report_usage_on_exit() { :; }; feature_result_block() { :; }; fi
# 답 기록도 run-state·usage-summary·last-result.json 을 쓰지 않는다 — 대기 중인 반환이 다음 일반 실행의 재개 근거다. 결과 블록은 출력만 한다.
if [ -n "$RECORD_DECISION_INPUT" ] && [ "$APPLY_DECISION" = 0 ]; then write_state() { :; }; report_usage_on_exit() { :; }; FEATURE_RESULT_NO_PERSIST=1; fi
# 계약 변경 적용도 run-state 를 쓰지 않는다 — 적용 뒤 일반 실행이 산출물로 재개 지점을 정한다
if [ -n "$CONTRACT_CHANGE_APPLY$CONTRACT_CHANGE_RESTORE" ] || [ "$SUPERSEDE_DOC_GAP" = 1 ] || [ "$CONTRACT_CHANGE_HOLD" = 1 ]; then write_state() { :; }; report_usage_on_exit() { :; }; FEATURE_RESULT_NO_PERSIST=1; fi
# DONE 피처의 재실행(옵션 없음·--reapprove)은 run-state·usage-summary 를 쓰지 않는다. DONE 분기 앞의 기존 중단점(결정 태그 검사·환경 오류)도
# stop_need_user·env_error·EXIT trap 으로 상태를 쓰는데, DONE 이 NEED_USER·ENV_ERROR 로 바뀌면 다음 옵션 없는 재실행이 유료 단계로 이어진다.
# --new 는 산출물을 옮기고 상태를 새로 시작하므로 제외한다. 해제는 reapprove_start 의 review RUNNING 전이만 한다.
STATE_WRITES_FROZEN=0
if [ "$NEW" = 0 ] && jq -e '.status=="DONE" or .status=="USER_ACCEPTED_UNAPPROVED"' "$STATE" >/dev/null 2>&1; then STATE_WRITES_FROZEN=1; fi
trap 'rc=$?; case $rc in 0|2|3|42) ;; *) on_unexpected_exit "$rc";; esac; release_runner_lock' EXIT
[ -z "$FEATURE_ID" ] || log "피처 worktree: $ROOT (feature $FEATURE_ID, branch $BRANCH, $FEATURE_WORKTREE_MODE${FEATURE_SNAPSHOT_TREE:+, snapshot tree $FEATURE_SNAPSHOT_TREE}) — 문서·산출물은 $ROOT/$WORK_DIR"
