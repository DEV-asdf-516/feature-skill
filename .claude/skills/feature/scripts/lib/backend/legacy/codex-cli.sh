#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/backend/legacy/codex-cli.sh
# codex_cli backend(CODEX_BACKEND=legacy_exec)의 `codex exec`/`exec resume` 실행 본문(codex_cli_run_readonly·codex_cli_run_edit)과 그 원장 확정(codex_cli_session_accept).
# codex 세션 어댑터(codex_session_*·codex_resume_*)는 App Server·러너와 함께 쓰므로 backend/session.sh 에 있다. 라우터·role_session_accept 만 이 함수들을 부른다.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# =============================================================

# 읽기 전용·스키마 강제 JSON 역할의 codex exec 실행 — run_readonly_json_role 이 model·effort·invocation id 를 계산해 넘긴다.
codex_cli_run_readonly() { # ROLE session_name usage_label schema_file out_json prompt conventions model effort invocation_id
  local role="$1" session="$2" label="$3" schema="$4" out="$5" prompt="$6" conv="$7" model="$8" effort="$9" inv="${10}" rc=0
  [ -z "$conv" ] || prompt="$conv"$'\n\n'"$prompt"
  # 세션 정책은 key 가 정한다: 같은 key 의 수용된 원장이 있으면 그 thread 로 exec resume, 없으면 새 exec (역할·CLI 이름으로 추론하지 않음).
  codex_session_begin "$role" "$session" "$model" "$effort" || return 1
  # invocation 전용 임시 -o 경로: 이번 호출이 만든 파일은 이것 하나뿐이다. 이전 실행·픽스처가 $out 에 남긴 파일을 이번 결과로 오인하지 않고,
  # 내용·mtime 으로 provenance 를 추론하지도 않는다(같은 JSON 을 다시 써도 새 결과다). usable 할 때만 $out 으로 atomic move.
  local tmp_out="$out.invocation-$inv.tmp"
  rm -f "$tmp_out"
  # --json: stdout 은 이벤트 JSONL(usage telemetry 원천, $out.events.jsonl), stderr 는 진단($out.stderr.log) — 한 파일에 섞으면 JSONL 이 깨진다.
  # structured result 는 계속 invocation 전용 -o 파일만 인정한다(telemetry 와 result provenance 는 별개) — resume 이어도 이전 결과를 새 결과로 오인하지 않는다.
  if [ "$CODEX_SESSION_MODE" = resume ]; then
    # 저장된 thread_id 로만 resume(--last·자동 검색 금지). 읽기 전용 샌드박스·스키마 강제·모델/effort·stdout/stderr 분리를 신규 호출과 동일하게 유지한다.
    codex_resume_cli_check || return 1
    local sandbox_args=(-c 'sandbox_mode="read-only"')
    [ "$CODEX_RESUME_HAS_SANDBOX_FLAG" -eq 1 ] && sandbox_args+=(--sandbox read-only)
    codex_resume_marker_write "$session" "$inv" "$label" || return 1
    "$CODEX_BIN" exec resume "$CODEX_SESSION_ID" --json -m "$model" -c "model_reasoning_effort=\"$effort\"" \
      "${sandbox_args[@]}" --output-schema "$schema" -o "$tmp_out" \
      "$prompt" > "$out.events.jsonl" 2> "$out.stderr.log" || rc=$?
  else
    "$CODEX_BIN" exec --json -m "$model" -c "model_reasoning_effort=\"$effort\"" --sandbox read-only \
      --output-schema "$schema" -o "$tmp_out" \
      "$prompt" > "$out.events.jsonl" 2> "$out.stderr.log" || rc=$?
  fi
  log_role_usage codex "$role" "$model" "$label" "$out.events.jsonl" "$rc" "$inv"   # raw exit code 그대로 (exit_code/success 위조 없음)
  if ! { [ -s "$tmp_out" ] && jq -e 'type=="object"' "$tmp_out" >/dev/null 2>&1; }; then
    rm -f "$tmp_out"
    if [ "$CODEX_SESSION_MODE" = resume ]; then
      # 스레드에 메시지가 전달됐을 수 있다 — 새 세션으로 자동 전환하지 않고 marker 를 유지해 다음 실행도 모델 호출 0회로 멈춘다.
      echo "[FAIL] codex resume 실행 실패 또는 결과 JSON 없음 (exit $rc, $role/$session) — 자동 새 세션 전환 없음. resume marker 유지: $(codex_resume_marker "$session")" >&2
    else
      echo "[FAIL] codex 실행 실패 또는 결과 JSON 없음 (exit $rc, 모델 '$model', $role 확인)" >&2
    fi
    tail -20 "$out.stderr.log" >&2; return 1
  fi
  if [ "$rc" -ne 0 ]; then
    # rc ≠ 0 이어도 이번 호출이 파싱 가능한 결과 JSON 을 썼으면 즉시 폐기하지 않는다 — 호출자의 schema/contract 검사가 최종 게이트다.
    # (codex 는 작업을 정상 완료한 뒤 프로세스 종료코드가 간헐적으로 1 이 되는 사례가 있다.)
    echo "[WARN] CLI_EXIT_STATUS_MISMATCH: $role codex exited $rc, but current invocation produced a JSON result ($tmp_out); using it subject to the caller's schema/contract checks" >&2
    record_cli_anomaly "$role" codex "$label" "$rc" STRUCTURED_RESULT "$out"
  fi
  if [ "$CODEX_SESSION_MODE" = resume ]; then
    codex_session_check_resumed "$session" "$out.events.jsonl" \
      || { rm -f "$tmp_out"; echo "[FAIL] codex resume($session) 이벤트의 thread id 가 원장과 다름 — 이번 호출 결과 불수용(marker 유지, 자동 재실행 없음)." >&2; return 1; }
  else
    # 신규 세션: thread.started.thread_id 가 유일할 때만 스테이징. 유일하지 않으면 세션 확정 금지(WARN) — 결과 자체는 유효할 수 있으므로
    # 여기서 버리지 않고, 세션 재사용이 계약인 호출자의 role_session_accept 가 "확정할 세션 없음"으로 명시적 오류를 낸다.
    # 재사용하지 않는 역할(호출마다 고유 key)은 accept 를 부르지 않으므로 영향이 없다.
    codex_session_stage "$role" "$session" "$model" "$effort" "$out.events.jsonl" 2>/dev/null \
      || echo "[WARN] codex 호출($session)의 thread.started.thread_id 미확정 — 세션 원장 스테이징 생략(이 key 는 세션을 잇지 못한다)" >&2
  fi
  mv "$tmp_out" "$out"
}

# 편집 역할의 codex exec 실행 — run_edit_role 이 model·effort·invocation id 를 계산해 넘긴다. role=WORKER 면 하위 Agent 금지(-c agents.enabled=false).
codex_cli_run_edit() { # ROLE session_name usage_label raw_out prompt conventions schema_file out_json model effort invocation_id
  local role="$1" session="$2" label="$3" raw="$4" prompt="$5" conv="$6" schema="$7" out="$8" model="$9" effort="${10}" inv="${11}"
  local rc=0 policy_args=()
  if [ "$role" = WORKER ]; then
    policy_args=(-c 'agents.enabled=false')
  fi
  [ -z "$conv" ] || prompt="$conv"$'\n\n'"$prompt"
  # 읽기 전용 역할과 같은 세션 어댑터를 쓴다(역할별 복사 구현 없음). 수용된 같은 key 원장이 있을 때만 resume — 호출마다 고유 key 를
  # 쓰거나 호출자가 accept 하지 않는 역할(현재 워커·디자이너)은 기존처럼 항상 새 exec 다.
  codex_session_begin "$role" "$session" "$model" "$effort" || return 1
  local schema_args=()
  [ -z "$schema" ] || schema_args=(--output-schema "$schema" -o "$out")
  # --json stdout(이벤트 JSONL) 과 stderr 를 분리한다 — tee 로 합치면 JSONL 이 깨지고 pipe rc 가 섞인다. raw codex rc 를 그대로 돌려준다.
  # 워커 정책(-c agents.enabled=false)은 resume/new 양쪽에 같은 위치(다른 -c 뒤)로 들어간다.
  if [ "$CODEX_SESSION_MODE" = resume ]; then
    codex_resume_cli_check || return 1
    local sandbox_args=(-c 'sandbox_mode="workspace-write"')
    [ "$CODEX_RESUME_HAS_SANDBOX_FLAG" -eq 1 ] && sandbox_args+=(--sandbox workspace-write)
    codex_resume_marker_write "$session" "$inv" "$label" || return 1
    "$CODEX_BIN" exec resume "$CODEX_SESSION_ID" --json -m "$model" -c "model_reasoning_effort=\"$effort\"" \
      "${sandbox_args[@]}" ${policy_args[@]+"${policy_args[@]}"} ${schema_args[@]+"${schema_args[@]}"} "$prompt" > "$raw.events.jsonl" 2> "$raw.stderr.log" || rc=$?
  else
    "$CODEX_BIN" exec --json -m "$model" -c "model_reasoning_effort=\"$effort\"" --sandbox workspace-write \
      ${policy_args[@]+"${policy_args[@]}"} ${schema_args[@]+"${schema_args[@]}"} "$prompt" > "$raw.events.jsonl" 2> "$raw.stderr.log" || rc=$?
  fi
  log_role_usage codex "$role" "$model" "$label" "$raw.events.jsonl" "$rc" "$inv"
  RUN_EDIT_ROLE_CLI_RC="$rc"
  if [ "$CODEX_SESSION_MODE" = resume ]; then
    # 불일치면 이번 호출의 -o 결과도 제거한다 — 호출자(run_worker 의 "rc≠0 + 유효 결과" 복구 경로)가
    # 어느 스레드의 것인지 모르는 결과를 수용하지 못하게 한다. 작업 트리 변경은 원복하지 않는다(worker-outcome 가드가 판정).
    codex_session_check_resumed "$session" "$raw.events.jsonl" \
      || { [ -z "$schema" ] || rm -f "$out"; echo "[FAIL] codex resume($session) 이벤트의 thread id 가 원장과 다름 — 이번 호출 결과 불수용(marker 유지)." >&2; return 1; }
  else
    # 편집 역할의 신규 세션: 결과 게이트(worker_result_valid·지문·write-set)는 호출자에 있으므로 thread id 미확정이 호출 실패는 아니다 —
    # 이 key 는 세션을 잇지 않을 뿐이다(WARN). 읽기 전용 역할의 strict 규칙과 의도적으로 다르다.
    codex_session_stage "$role" "$session" "$model" "$effort" "$raw.events.jsonl" 2>/dev/null \
      || echo "[WARN] codex 편집 호출($session)의 thread.started.thread_id 미확정 — 세션 원장 스테이징 생략(재사용 없음)" >&2
  fi
  return "$rc"
}

# legacy_exec 원장 확정 — role_session_accept 가 부른다(.new 확정 + resume marker 해제).
codex_cli_session_accept() { # key [label]
  local key="$1" label="${2:-}" ledger
  ledger="$(codex_session_ledger "$key")"
  if [ -f "$ledger.new" ]; then mv "$ledger.new" "$ledger"; fi
  # accept 를 부른다는 것은 이 key 의 세션 재사용이 계약이라는 뜻이다 — 확정할 세션이 없으면(첫 호출의 thread.started 미확정)
  # 조용히 넘어가 다음 라운드가 소리 없이 fresh 로 돌지 않게 명시적 오류를 낸다(GOAL: 세션 확정 금지 + 명시적 오류).
  [ -f "$ledger" ] || { echo "[FAIL] $key: 확정할 codex 세션이 없음 — 이번 호출의 이벤트 JSONL 에서 thread.started.thread_id 를 얻지 못했다." >&2; return 1; }
  jq --arg label "$label" --arg now "$(date '+%FT%T%z')" '.last_accepted_label=$label | .last_accepted_at=$now' \
    "$ledger" > "$ledger.tmp" && mv "$ledger.tmp" "$ledger"
  rm -f "$(codex_resume_marker "$key")"
}
