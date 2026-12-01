#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/backend/legacy/claude-cli.sh
# claude_cli backend(CLAUDE_BACKEND=legacy_cli)의 `claude -p` 실행 본문(claude_cli_run_readonly·claude_cli_run_edit)과 워커 CLI 도구 제한.
# 세션 인자·확정(claude_session_*)과 claude_session_cli_guard 는 backend/session.sh 에 있다. 라우터(backend/router.sh)만 이 함수들을 부른다.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# =============================================================

# ---------- 워커 CLI 도구 제한 (role=WORKER 에만, SH 강제) ----------
# 워커가 CLI 관리형 하위 Agent·내장 백그라운드 실행을 쓰면 한 invocation 에 result 이벤트가 여러 개 남고(claude) 결과 판정이 깨진다
# (2026-10 Unit 13: result 10개 → 약 $17 작업 폐기). 프롬프트 지시가 아니라 CLI 인자·child 환경변수로 막는다 — 최초 호출·resume·
# handoff 뒤 새 세대 모두 같은 run_edit_role 경로를 지나므로 정책이 같다. 배열로 조립하고 eval 은 쓰지 않는다.
#   claude: --disallowedTools Agent,ScheduleWakeup + child 환경변수 CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=1.
#           SendMessage 는 금지하지 않는다. Monitor 등 무관한 도구도 임의로 막지 않는다. --allowedTools 는 독점 허용 목록이 아니므로 Agent 차단을 대체하지 못한다.
#   codex : exec / exec resume 모두 -c 'agents.enabled=false' (전역 ~/.codex/config.toml 은 건드리지 않는다). 다른 -c 보다 뒤에 두어
#           호출별 설정이 덮어쓰지 못하게 한다.
# 설치된 CLI 가 이 옵션을 거부하면 그 호출은 그대로 실패한다 — 제한을 풀거나 무제한으로 재실행하지 않는다.
# 이 제한이 막는 것은 CLI 관리형 하위 Agent 와 내장 백그라운드 기능이다. 워커가 일반 Bash 에서 `&`/nohup/별도 CLI 를 직접 띄우는 것까지
# OS 수준에서 막지는 않으며, 그걸 위한 프로세스 감시는 두지 않는다(런너의 shell 게이트·result 유일성 판정이 사후에 잡는다).
WORKER_CLAUDE_DISALLOWED_TOOLS="Agent,ScheduleWakeup"   # 아래 claude_cli_run_edit 이 배열로 조립한다(bash 3.2 호환 — mapfile 미사용)

# 읽기 전용·스키마 강제 JSON 역할의 claude 실행 — run_readonly_json_role 이 model·effort·invocation id 를 계산해 넘긴다.
claude_cli_run_readonly() { # ROLE session_name usage_label schema_file out_json prompt conventions model effort invocation_id
  local role="$1" session="$2" label="$3" schema="$4" out="$5" prompt="$6" conv="$7" model="$8" effort="$9" inv="${10}" rc=0
  claude_session_cli_guard "$role" "$session" || return 1
  local session_args conv_args=()
  [ -z "$conv" ] || conv_args=(--append-system-prompt "$conv")
  session_args=$(claude_session_args "$session")
  # FEATURE_ROLE_CHILD=1: 프로젝트 UserPromptSubmit 훅(inject_conventions.sh)이 conventions 를 다시 넣지 않게 한다 — 여기서 이미 명시 전달.
  FEATURE_ROLE_CHILD=1 "$CLAUDE_BIN" -p $session_args --model "$model" --effort "$effort" \
    ${conv_args[@]+"${conv_args[@]}"} \
    --tools "Read,Grep,Glob" \
    --disallowedTools "Bash,Edit,Write,NotebookEdit" \
    --json-schema "$(cat "$schema")" --output-format json \
    "$prompt" \
    > "$out.raw" || rc=$?
  log_role_usage claude "$role" "$model" "$label" "$out.raw" "$rc" "$inv"
  [ "$rc" -eq 0 ] || { echo "[FAIL] claude 실행 실패 (모델 '$model', $role 확인)" >&2; return 1; }
  # 세션 확정(.new 커밋)은 호출자의 role_session_accept 가 한다 — 스키마·계약 검사에 떨어진 호출의 세션을 잇지 않는다.
  jq -e '.structured_output' "$out.raw" > "$out" \
    || { echo "[FAIL] 응답에 structured_output 없음: $out.raw" >&2; return 1; }
}

# 편집 역할의 claude 실행 — run_edit_role 이 model·effort·invocation id 를 계산해 넘긴다. 나머지 인자는 claude 추가 플래그.
claude_cli_run_edit() { # ROLE session_name usage_label raw_out prompt conventions schema_file out_json model effort invocation_id [claude_extra_args...]
  local role="$1" session="$2" label="$3" raw="$4" prompt="$5" conv="$6" schema="$7" out="$8" model="$9" effort="${10}" inv="${11}"; shift 11
  local rc=0 policy_args=() policy_env=()
  if [ "$role" = WORKER ]; then
    policy_args=(--disallowedTools "$WORKER_CLAUDE_DISALLOWED_TOOLS"); policy_env=(CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=1)
  fi
  claude_session_cli_guard "$role" "$session" || return 1
  local session_args conv_args=() schema_args=()
  [ -z "$conv" ] || conv_args=(--append-system-prompt "$conv")
  [ -z "$schema" ] || schema_args=(--json-schema "$(cat "$schema")")
  session_args=$(claude_session_args "$session")
  # stream-json: model 호출(assistant 메시지)마다 usage 가 오므로 '마지막 턴의 실제 컨텍스트'(context_last_turn)를 잴 수 있다.
  # 유일한 result 이벤트는 --output-format json 의 결과와 같은 객체다 — 그걸 $raw 로 뽑아 아래 소비자(structured_output·usage)는 그대로 둔다.
  # [Modified] 워커 정책: child 프로세스에만 환경변수(env …)와 --disallowedTools 를 붙인다. 다른 역할은 두 배열이 비어 있어 인자가 같다.
  env ${policy_env[@]+"${policy_env[@]}"} FEATURE_ROLE_CHILD=1 "$CLAUDE_BIN" -p $session_args --model "$model" --effort "$effort" --permission-mode acceptEdits \
    ${conv_args[@]+"${conv_args[@]}"} \
    ${schema_args[@]+"${schema_args[@]}"} \
    "$@" ${policy_args[@]+"${policy_args[@]}"} --verbose --output-format stream-json \
    "$prompt" \
    > "$raw.stream.jsonl" || rc=$?
  # [Modified] result 이벤트가 정확히 하나일 때만 $raw 를 만든다. 0개·복수·파싱 실패는 명시적 오류(CLAUDE_RESULT_*)이며 중간의 유효해 보이는
  # 이벤트를 골라 승인하지 않는다 — $raw 가 없으면 아래 structured_output 추출이 실패하고 호출자(run_worker)는 "rc≠0 + 유효 결과 없음" 경로
  # (작업 트리가 바뀌었으면 WORKER_OUTCOME_UNCERTAIN 가드, 아니면 실행 실패)를 탄다. 원본 stream.jsonl·CLI rc·호출 전후 tree 는 그대로 남는다.
  # CLI 가 0 으로 끝났어도 결과가 유일하지 않으면 성공으로 돌려주지 않는다(세션도 확정하지 않는다). 같은 작업을 자동 재호출하지 않는다.
  RUN_EDIT_ROLE_CLI_RC="$rc"
  if claude_stream_extract_result "$raw.stream.jsonl" "$raw" "$role/$label"; then
    log_role_usage claude "$role" "$model" "$label" "$raw" "$RUN_EDIT_ROLE_CLI_RC" "$inv"   # exit_code 는 CLI 의 실제 값
  else
    RUN_EDIT_ROLE_RESULT_DIAG="$CLAUDE_RESULT_DIAG"
    [ "$rc" -ne 0 ] || rc=1
    # [Added: GOAL-6] 결과를 판정할 수 없어도 실제로 시작한 invocation 이므로 usage 행 1개(cost unknown)를 남긴다 — 숨은 0건 금지, 모델 재호출 없음
    log_claude_usage_unavailable "$label" "$role" "$model" "$raw.stream.jsonl" "$RUN_EDIT_ROLE_CLI_RC" "$inv" "$CLAUDE_RESULT_DIAG"
  fi
  # [Modified: 리뷰 2] 세션 확정은 결과 검증 뒤에만 — 스키마 역할(워커)은 여기서 확정하지 않고 호출자의 role_session_accept 가
  # worker_result_valid 통과 뒤에 확정한다(codex 원장 .new 와 같은 2단계). 첫 턴의 결과가 무효면 .session-<key>.new 만 남고 다음 실행은
  # 그 대화를 잇지 않는다(실패 세션 격리). 이미 확정된 세션의 후속 턴이 무효로 끝난 경우는 되돌릴 수 없으므로 재개 프롬프트의
  # 서열(문서 → 현재 코드 → 세션 기억)이 그 턴의 기억을 덮는다. 스키마 없는 편집 역할(디자이너·수정자)은 종전처럼 rc 0 에서 확정한다.
  [ "$rc" -ne 0 ] || [ -n "$schema" ] || claude_session_commit "$session"
  # [Modified] 스키마 역할: 유일한 result($raw)가 있으면 CLI rc 와 무관하게 structured_output 을 꺼낸다 — codex 의 -o 파일과 같은 의미다.
  # rc≠0 + 유일하고 유효한 결과를 수용할지는 호출자의 CLI_EXIT_STATUS_MISMATCH 판정이 정한다(세션 확정도 호출자의 accept). structured_output 이 없으면 out 을 남기지 않는다.
  if [ -n "$schema" ] && [ -f "$raw" ]; then
    jq -e '.structured_output' "$raw" > "$out" 2>/dev/null || { rm -f "$out"; [ "$rc" -ne 0 ] || rc=1; }
  fi
  return "$rc"
}
