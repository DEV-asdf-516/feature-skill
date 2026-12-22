#!/usr/bin/env bash
# =============================================================
# 스모크: App Server 런타임 차등 시험 — 고정된 기준 JS(tests/reference-js/e596faf/scripts/codex-app-server.mjs, node 로 실행)와
#   Rust feature-codex-app-server 를 같은 가짜 서버 시나리오·같은 호출 기록 사본으로 돌려 비교한다. 실제 codex·모델 호출 0회
# 파일 경로: tests/smoke-app-server-parity.sh
# 사용법: bash tests/run-smokes.sh smoke-app-server-parity   (Rust 런타임은 run-smokes 가 한 번 빌드·스테이징한다)
#
# 비교(시각·PID·임시 경로만 정규화하고 순서는 정렬하지 않는다): 종료 코드, stdout, stderr 진단 줄, 호출 기록(필드·history·outcome·null/부재·모르는 필드 보존),
#   sent 로그(보낸 RPC 의 method·params·순서·개수), events 로그, stderr 로그(자식 stderr), 결과 파일 바이트, 가짜 서버가 받은 호출 로그.
# 모든 사례에서 두 구현 모두: turn/interrupt 는 1회 이하, 가짜 서버 프로세스가 남지 않는다. turn/start 를 받은 순간 기록은 SEND_UNCONFIRMED 다.
# 사례:
#   P0 기준 JS 사본의 SHA256SUMS 검증과 e596faf git blob 대조
#   W1 가짜 서버가 RUNNING 을 기다리다 한도를 넘긴 사례 — 비교하지 않고 사례 이름과 함께 판정 불가. 실패가 없으면 스모크는 125 로 끝난다
#   P1 run — 정상·출력 스키마·재개(되살림)·보관 실패/미지원·사용량(누락·손상·중복·되감김)·결과 선택(중복 item·final 없음·delta 만)·외부 이벤트·순서 뒤바뀜·
#      thread 유일성·설정 불일치·초기화 실패·잡음 줄·서버 비정상 종료(응답 전·시작 뒤·완료 전·부분 줄·완료 직후)·재라우팅·turn 실패/중단
#   P2 프레이밍 — CRLF·빈 줄·줄 가운데에서 나뉜 조각·여러 메시지 한 번에 쓰기·파이프를 쥔 손자 프로세스·초과 줄 폐기(Rust 계약 별도 검사)
#   P3 감시기 — 공백 폭주(중단·완료·짧은 덩어리·조각 안쪽·조각 경계·다른 turn)·승인 거절(응답 전/같은 write/뒤·2개·외부 id·스스로 완료·interrupt 무시/오류/무응답)·
#      turn 시간 한도·하위 Agent(item·thread)
#   P4 게이트 — 하위 Agent 금지 확인(설정 조회 오류·null·덮어쓰기 무시·끝없는 목록·thread 기준 v2), 필수 훅(사양 없음·목록 미지원·스크립트 없음/옛 세대/미검토·
#      목록 오류·형태·cwd·이벤트·출처·명령·matcher·꺼짐·async·미신뢰·변경됨·모르는 신뢰·thread 기준 미신뢰·managed), 입력 지문(prompt·schema), 기록 상태·없는 기록·없는 codex
#   P5 신호·기록 — TERM/INT/HUP(전송 전·후)·반복 신호, 실행 중 기록 소유 변경·기록 쓰기 실패
#   P6 hooks 명령 — 통과·훅 상태별 실패·사양 결함·없는 codex·읽을 수 없는 사양
#   P7 reconcile — 기준 JS run 이 남긴 기록(불명·완료·폭주 감지·거절 흔적·이벤트 로그·기록 조작·thread 기록 조작)과 각본 가짜 서버(turn·item 쪽수 넘김·
#      쪽수 상한·증거 없음·형태 이상·상태별·조회 오류·서버 요청·서버 종료·시간 초과), 읽을 수 없는 기록. 조회 sent/events 로그도 비교하고 turn/start 는 0회
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN
# 차등 실행 전부(pcase·hcase·rcase 시드, 두 런타임)에서 가짜 서버의 동기화 스위치를 켠다 — turn/start 응답과 그 뒤 이벤트의 읽기 경계를 고정하고(호출 기록이 RUNNING 이 될 때까지 대기),
# 공백 시나리오는 공백 delta 뒤 완료를 이 turn 의 turn/interrupt 수신까지 미룬다(tests/fake-codex-app-server.mjs FAKE_PARITY_SYNC_MS)
export FAKE_PARITY_SYNC_MS=3000
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/runtime-fixture.sh"
REF_DIR="$ROOT/tests/reference-js/e596faf"
REF="$REF_DIR/scripts/codex-app-server.mjs"
RUST="$FEATURE_SMOKE_RUNTIME_DIR/feature-codex-app-server"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-app-server-parity-XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
fails=0; cases=0; inconclusive=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
command -v node > /dev/null 2>&1 || { echo "node 가 없다 — 기준 JS·가짜 서버를 실행할 수 없다" >&2; exit 1; }

# ---- P0. 기준 JS 사본 무결성
reference_js_verify "$REF_DIR" || exit 1
echo "ok: P0 기준 JS SHA256SUMS·e596faf git blob"

# ---- 작업 루트·가짜 codex·필수 훅
REPO="$WORK/repo"; mkdir -p "$REPO/.codex/hooks" "$REPO/src" "$WORK/bin"
cp "$ROOT/.codex/hooks/worker_guard.sh" "$REPO/.codex/hooks/worker_guard.sh"
printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"bash .codex/hooks/worker_guard.sh"}]}]}}\n' > "$REPO/.codex/hooks.json"
echo base > "$REPO/src/a.txt"
GUARD_SHA="$(shasum -a 256 "$REPO/.codex/hooks/worker_guard.sh" | cut -d' ' -f1)"
# 가짜 codex: 자기 pid 를 남기고 가짜 서버로 exec 한다(호출 뒤 남은 서버 프로세스 확인용)
cat > "$WORK/bin/codex" <<EOF
#!/usr/bin/env bash
echo \$\$ >> "\$FAKE_STATE/pids"
exec node "$ROOT/tests/fake-codex-app-server.mjs" "\$@"
EOF
chmod +x "$WORK/bin/codex"
SPEC="$(jq -nc --arg root "$REPO" --arg sha "$GUARD_SHA" '{event:"preToolUse", script:".codex/hooks/worker_guard.sh", command:"bash .codex/hooks/worker_guard.sh",
  script_contract:"WORKER_GUARD_CONTRACT=3", reviewed_sha256:[$sha], source_paths:[$root + "/.codex/hooks.json"], list_supported:true}')"
EDIT='{role:"WORKER", role_kind:"edit", sandbox:"workspace-write", disable_agents:true,
  agents_policy_overrides:["agents.enabled=false","features.multi_agent_v2=false","features.multi_agent=false"], required_hook:$spec}'

NORM="$WORK/norm.py"
cat > "$NORM" <<'EOF'
import json, re, sys
ISO = re.compile(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z')
d, kind = sys.argv[1], sys.argv[2]
def s(x): return re.sub(r'\.tmp-\d+', '.tmp-<N>', ISO.sub('<T>', x.replace(d, '<D>')))
def walk(v, k=None):
    if k in ('runtime_pid', 'emittedAtMs', 'completedAtMs', 'pid'): return '<N>'
    # log_state: Rust 런타임만 쓰는 로그 마감 표시(참조 JS 런타임에는 없다)
    if isinstance(v, dict): return {kk: walk(x, kk) for kk, x in v.items() if kk != 'log_state'}
    if isinstance(v, list): return [walk(x) for x in v]
    if isinstance(v, str): return s(v)
    return v
raw = sys.stdin.buffer.read().decode('utf-8', 'surrogateescape')
if kind == 'json':
    try: print(json.dumps(walk(json.loads(raw)), ensure_ascii=False, indent=1))
    except ValueError: print(s(raw))
    sys.exit(0)
for line in raw.split('\n'):
    try:
        v = json.loads(line)
        print(json.dumps(walk(v), ensure_ascii=False) if isinstance(v, (dict, list)) else s(line))
    except ValueError:
        print(re.sub(r'\.tmp-\d+', '.tmp-<N>', s(line)))
EOF

# 기록 하나 — side 디렉터리 기준 경로와 정규화되지 않는 고정값, 그리고 jq 덮어쓰기
mkrec() { # dir jq-override
  local d="$1" over="$2" psha
  printf 'Review the change.\n한국어 프롬프트 😀\n' > "$d/prompt.txt"
  psha="$(shasum -a 256 "$d/prompt.txt" | cut -d' ' -f1)"
  printf '{"type":"object","properties":{"ok":{"type":"boolean"}}}' > "$d/schema.json"
  jq -n --arg d "$d" --arg root "$REPO" --arg bin "$WORK/bin/codex" --arg ps "$psha" --arg ss "$(shasum -a 256 "$d/schema.json" | cut -d' ' -f1)" \
    --argjson spec "$SPEC" "
    {version:1, backend:\"app_server\", state:\"PREPARED\", invocation_id:\"inv-0001\", key:\"reviewer-a01\", role:\"REVIEWER\", role_kind:\"review\", label:\"l\",
     mode:\"new\", thread_id:null, turn_id:null, project_root:\$root, model:\"gpt-fake\", effort:\"medium\", sandbox:\"read-only\", approval_policy:\"never\",
     contract_version:\"1\", disable_agents:false, required_hook:null, agents_policy_overrides:[], schema_file:null, schema_sha256:\"\",
     prompt_file:(\$d + \"/prompt.txt\"), prompt_sha256:\$ps, prompt_bytes:1, result_tmp:(\$d + \"/result.tmp\"), events_log:(\$d + \"/events.jsonl\"),
     sent_log:(\$d + \"/sent.jsonl\"), stderr_log:(\$d + \"/stderr.log\"), codex_bin:\$bin, codex_version:\"9.9.9-fake\", opt_out_notifications:[],
     timeouts:{rpc_ms:8000, turn_ms:0, shutdown_ms:3000, deny_grace_ms:1500}, watchdog:{whitespace_run_chars:2000, grace_ms:1500, active:true},
     usage_baseline:null, runner_pid:1, pre_tree:null, pre_index:null, extra_unknown:{keep:[1,\"x\",null]}, created_at:\"t\", updated_at:\"t\",
     history:[{state:\"PREPARED\", at:\"t\"}]} | $over" > "$d/rec.json" || fail "mkrec: jq 실패 ($over)"
}

# 한 쪽 실행: side 디렉터리에서 가짜 서버 상태·로그를 따로 쓴다. ASYNC 가 있으면 백그라운드로 띄우고 $ASYNC 를 실행한다(신호·기록 조작)
run_side() { # side dir cmd file env...
  local side="$1" d="$2" cmd="$3" file="$4"; shift 4
  local -a rt; if [ "$side" = js ]; then rt=(node "$REF"); else rt=("$RUST"); fi
  if [ -n "${ASYNC:-}" ]; then
    env FAKE_STATE="$d/state" FAKE_LOG="$d/fake.log" FAKE_RECORD="$d/rec.json" "$@" "${rt[@]}" "$cmd" "$file" > "$d/out" 2> "$d/err" &
    local pid=$!
    D="$d" PID="$pid" bash -c "$ASYNC"
    wait "$pid"; local rc=$?; chmod u+w "$d"; echo "$rc" > "$d/rc"
  else
    env FAKE_STATE="$d/state" FAKE_LOG="$d/fake.log" FAKE_RECORD="$d/rec.json" "$@" "${rt[@]}" "$cmd" "$file" > "$d/out" 2> "$d/err"; echo $? > "$d/rc"
  fi
}

# 가짜 서버가 RUNNING 을 기다리다 한도를 넘긴 사례는 두 런타임이 같은 읽기 경계를 봤다는 보장이 없다 — 비교하지 않고 판정 불가로 센다
compare() { # label base — js/ 와 rs/ 의 산출물을 비교한다
  local label="$1" b="$2" f k expired
  expired="$(grep -hs '^parity-wait-expired ' "$b"/js/fake.log "$b"/js/seed.log "$b"/rs/fake.log "$b"/rs/seed.log | paste -sd'|' -)"
  if [ -n "$expired" ]; then
    echo "INCONCLUSIVE: $label: 가짜 서버가 RUNNING 을 기다리다 한도를 넘겼다 — 비교하지 않음($expired)" >&2
    inconclusive=$((inconclusive + 1)); return 0
  fi
  [ "$(cat "$b/js/rc")" = "$(cat "$b/rs/rc")" ] || fail "$label: exit JS $(cat "$b/js/rc") / Rust $(cat "$b/rs/rc") — JS err: $(tail -c 300 "$b/js/err") / Rust err: $(tail -c 300 "$b/rs/err")"
  for f in out:lines err:lines rec.json:json sent.jsonl:lines events.jsonl:lines stderr.log:lines fake.log:lines result.tmp:raw recon.sent:lines recon.events:lines; do
    k="${f#*:}"; f="${f%%:*}"
    [ -e "$b/js/$f" ] || [ -e "$b/rs/$f" ] || continue
    if [ "$k" = raw ]; then cmp -s "$b/js/$f" "$b/rs/$f" || fail "$label: $f 바이트 다름"; continue; fi
    python3 "$NORM" "$b/js" "$k" < "$b/js/$f" 2>/dev/null > "$b/js.$f.n"
    python3 "$NORM" "$b/rs" "$k" < "$b/rs/$f" 2>/dev/null > "$b/rs.$f.n"
    cmp -s "$b/js.$f.n" "$b/rs.$f.n" || fail "$label: $f 다름 — $(diff "$b/js.$f.n" "$b/rs.$f.n" | head -c 900)"
  done
  for s in js rs; do
    n="$(grep -c '"method":"turn/interrupt"' "$b/$s/sent.jsonl" 2>/dev/null)"
    [ "${n:-0}" -le 1 ] || fail "$label($s): turn/interrupt 가 두 번 이상"
    if grep -q '^rpc turn/start' "$b/$s/fake.log" 2>/dev/null; then
      grep -q '^record-state-at-turn-start SEND_UNCONFIRMED$' "$b/$s/fake.log" || fail "$label($s): turn/start 를 받은 순간 기록이 SEND_UNCONFIRMED 가 아니다"
    fi
    for pid in $(cat "$b/$s/state/pids" 2>/dev/null); do kill -0 "$pid" 2>/dev/null && { fail "$label($s): 가짜 서버(pid $pid)가 남았다"; kill -9 "$pid" 2>/dev/null; }; done
  done
  cases=$((cases + 1))
}

# pcase 이름 "ENV=값 ..." 'jq 덮어쓰기' [사전 단계 jq 덮어쓰기(같은 상태에서 먼저 실행 — 재개용)]
pcase() {
  local name="$1" envs="$2" over="$3" seed="${4:-}" b="$WORK/c/$1" side tid
  for side in js rs; do
    mkdir -p "$b/$side/state"
    if [ -n "$seed" ]; then
      mkdir -p "$b/$side/seed"
      mkrec "$b/$side/seed" "$seed"
      FAKE_STATE="$b/$side/state" FAKE_LOG="$b/$side/seed.log" FAKE_RECORD="$b/$side/seed/rec.json" node "$REF" run "$b/$side/seed/rec.json" > /dev/null 2>&1
      tid="$(jq -r '.thread_id // ""' "$b/$side/seed/rec.json")"
      [ -n "$tid" ] || fail "$name: 재개용 첫 호출이 thread 를 만들지 못함"
      mkrec "$b/$side" "$over | .thread_id = \"$tid\""
      jq --argjson baseline "$(jq -c '.usage.final_total' "$b/$side/seed/rec.json")" '.usage_baseline = {thread_id:.thread_id, invocation_id:"inv-seed", total:$baseline}' "$b/$side/rec.json" > "$b/$side/rec.tmp" \
        && mv "$b/$side/rec.tmp" "$b/$side/rec.json"
    else
      mkrec "$b/$side" "$over"
    fi
    [ -z "${REPLY_TEXT:-}" ] || printf '%s' "$REPLY_TEXT" > "$b/$side/state/reply-default.txt"
    # shellcheck disable=SC2086 # envs 는 공백으로 나눈 VAR=값 목록이다
    run_side "$side" "$b/$side" run "$b/$side/rec.json" $envs
  done
  compare "$name" "$b"
}

finish() { # 실패가 있으면 1, 없고 판정 불가가 있으면 125
  echo "----"
  [ "$fails" = 0 ] || { echo "smoke-app-server-parity: 실패 $fails / $cases (판정 불가 $inconclusive)"; exit 1; }
  [ "$inconclusive" = 0 ] || { echo "smoke-app-server-parity: 판정 불가 $inconclusive — 비교한 $cases 사례는 모두 같음"; exit 125; }
  echo "smoke-app-server-parity: $cases 사례 모두 같음"
}

# ---- W1. 기다림 한도 초과 — 기록이 RUNNING 이 되지 않는 1ms 한도의 사례. 이 스모크의 집계에는 넣지 않는다
( pcase "expired wait" "FAKE_PARITY_SYNC_MS=1 FAKE_RECORD=/dev/null" '.'; echo "counts $fails $cases $inconclusive"; finish ) > "$WORK/expired.out" 2>&1; rc=$?
[ "$rc" = 125 ] && grep -q '^INCONCLUSIVE: expired wait: ' "$WORK/expired.out" && grep -qx 'counts 0 0 1' "$WORK/expired.out" \
  || fail "W1: 한도를 넘긴 사례가 판정 불가(125)가 아님(exit $rc): $(cat "$WORK/expired.out")"
( inconclusive=1; fail "W1 표본"; finish ) > /dev/null 2>&1; rc=$?
[ "$rc" = 1 ] || fail "W1: 실패와 판정 불가가 함께 있을 때 exit 1 이 아님($rc)"
echo "ok: W1 기다림 한도 초과는 판정 불가"

# ---- P1. run 기본 경로
pcase "normal" "" '.'
pcase "schema" "" '.schema_file = ($d + "/schema.json") | .schema_sha256 = $ss'
REPLY_TEXT='not json' pcase "schema not json" "" '.schema_file = ($d + "/schema.json") | .schema_sha256 = $ss'
pcase "worker normal" "" "$EDIT"
pcase "resume" "" '.mode = "resume"' '.'
pcase "resume usage_reset" "FAKE_SCENARIO=usage_reset" '.mode = "resume"' '.'
pcase "resume wrong thread" "FAKE_SCENARIO=resume_wrong_thread" '.mode = "resume"' '.'
pcase "resume unarchive_error" "FAKE_SCENARIO=unarchive_error" '.mode = "resume"' '.'
pcase "resume unarchive_hang" "FAKE_SCENARIO=unarchive_hang" '.mode = "resume" | .timeouts.rpc_ms = 1500' '.'
pcase "resume replay" "FAKE_SCENARIO=resume_replay_dup" '.mode = "resume"' '.'
for sc in archive_error archive_unsupported no_usage usage_bad usage_dup usage_last_bad usage_last_no_input dup_items no_final_phase delta_only \
  foreign_events reorder extra_thread_started garbage_before_init garbage_mid_turn crash_before_turn_response crash_after_turn_started crash_before_completed \
  partial_line_exit exit_nonzero_after_complete exit_right_after_completed late_completed init_error exit_before_init init_hang ephemeral_true settings_model \
  settings_sandbox settings_approval rerouted turn_failed failed_with_message turn_interrupted compaction no_client_id stderr_lines; do
  over='.'; [ "$sc" = init_hang ] && over='.timeouts.rpc_ms = 1500'
  pcase "scenario $sc" "FAKE_SCENARIO=$sc" "$over"
done
for side in js rs; do
  grep -q '^warn: first$' "$WORK/c/scenario stderr_lines/$side/stderr.log" && grep -q '^warn: third$' "$WORK/c/scenario stderr_lines/$side/stderr.log" \
    || fail "scenario stderr_lines($side): 자식 stderr 가 stderr 로그에 남지 않았다"
done
echo "ok: P1 run 기본 경로"

# ---- P2. 프레이밍·종료 경계
for fr in crlf blank split; do pcase "framing $fr" "FAKE_FRAMING=$fr" '.'; done
pcase "merged write" "FAKE_SCENARIO=approval_self_complete" '.'
# 기준 JS는 초과 줄의 일부를 events 로그에 남길 수 있다. 이 사례만 기존 버그와의
# 바이트 동일성이 아니라 Rust의 폐기·후속 프레임 계약을 검증한다.
oversize="$WORK/c/oversize"
mkdir -p "$oversize/state"
mkrec "$oversize" '.'
run_side rs "$oversize" run "$oversize/rec.json" FAKE_SCENARIO=frame_oversize
# 완료 통지는 읽되, 파싱 오류가 있으면 결과는 확정하지 않고 reconcile 경로로 남긴다.
[ "$(cat "$oversize/rc")" = 30 ] && [ ! -e "$oversize/result.tmp" ] &&
  jq -e '.state == "UNKNOWN" and .outcome.code == "CODEX_APP_SERVER_EVENT_PARSE" and .turn_status == "completed"' \
    "$oversize/rec.json" >/dev/null \
  || fail "oversize line: 완료 수신 뒤 UNKNOWN·EVENT_PARSE·결과 없음 기대"
jq -se '
  ([.[] | select(.feature_skill_note? == "line over size limit dropped")] | length) == 1
  and ([.[] | select(.method? == "warning")] | length) == 0
  and ([.[] | select(.method? == "turn/completed")] | length) == 1
' "$oversize/events.jsonl" >/dev/null \
  || fail "oversize line: 폐기 표식 1개·유효한 JSONL·다음 완료 프레임 기대"
for pid in $(cat "$oversize/state/pids" 2>/dev/null); do
  if kill -0 "$pid" 2>/dev/null; then
    fail "oversize line: 가짜 서버(pid $pid)가 남았다"; kill -9 "$pid" 2>/dev/null
  fi
done
cases=$((cases + 1))
pcase "grandchild holds pipe" "FAKE_SCENARIO=grandchild_pipe" '.'
echo "ok: P2 프레이밍·종료 경계"

# ---- P3. 감시기
for sc in ws_flood ws_flood_complete ws_ignore_interrupt ws_below ws_inner ws_split ws_other_turn,reorder ws_other_turn_first,reorder \
  approval approval_early approval_same_write approval_hold_response approval_twice approval_foreign_ids approval_self_complete approval_ignore_interrupt \
  approval_interrupt_error approval_interrupt_hang approval_record_completed ws_flood,approval subagent_item subagent_thread; do
  over='.'; case "$sc" in subagent_*) over="$EDIT";; approval_interrupt_hang) over='.timeouts.rpc_ms = 1000';; esac
  pcase "watchdog $sc" "FAKE_SCENARIO=$sc" "$over"
done
pcase "ws_below limit off" "FAKE_SCENARIO=ws_flood_complete" '.watchdog.active = false'
pcase "turn timeout" "FAKE_SCENARIO=hang_turn" '.timeouts.turn_ms = 1200'
pcase "turn timeout before denial grace" "FAKE_SCENARIO=approval_ignore_interrupt" '.timeouts.turn_ms = 600 | .timeouts.deny_grace_ms = 5000'
echo "ok: P3 감시기"

# ---- P4. 게이트·입력
for sc in policy_config_error policy_agents_null policy_override_ignored policy_list_endless policy_thread_v2_on; do pcase "policy $sc" "FAKE_SCENARIO=$sc" "$EDIT"; done
pcase "policy no overrides" "" "$EDIT | .agents_policy_overrides = []"
for sc in hook_list_error hook_bad_shape hook_wrong_cwd hook_wrong_event hook_wrong_source hook_wrong_command hook_matcher hook_disabled hook_async \
  hook_untrusted hook_modified hook_trust_weird hook_thread_untrusted hook_managed hook_missing; do pcase "hook $sc" "FAKE_SCENARIO=$sc" "$EDIT"; done
pcase "hook spec missing" "" "$EDIT | .required_hook = null"
pcase "hook list unsupported" "" "$EDIT | .required_hook.list_supported = false"
pcase "hook script missing" "" "$EDIT | .required_hook.script = \".codex/hooks/none.sh\""
pcase "hook script unreviewed" "" "$EDIT | .required_hook.reviewed_sha256 = [\"$(printf '0%.0s' $(seq 1 64))\"]"
pcase "hook contract outdated" "" "$EDIT | .required_hook.script_contract = \"WORKER_GUARD_CONTRACT=99\""
pcase "prompt changed" "" '.prompt_sha256 = "0"'
pcase "prompt unreadable" "" '.prompt_file = ($d + "/none.txt")'
pcase "schema changed" "" '.schema_file = ($d + "/schema.json") | .schema_sha256 = "0"'
pcase "schema unreadable" "" '.schema_file = ($d + "/none.json") | .schema_sha256 = "0"'
pcase "not prepared" "" '.state = "RUNNING"'
pcase "codex missing" "" '.codex_bin = ($d + "/no-codex")'
pcase "no history field" "" 'del(.history)'
for side in js rs; do mkdir -p "$WORK/c/missing/$side/state"; run_side "$side" "$WORK/c/missing/$side" run "$WORK/c/missing/$side/none.json"; done
[ "$(cat "$WORK/c/missing/js/rc")" = "$(cat "$WORK/c/missing/rs/rc")" ] || fail "없는 기록: exit 다름"; cases=$((cases + 1))
for side in js rs; do mkdir -p "$WORK/c/usage/$side"; run_side "$side" "$WORK/c/usage/$side" bogus x; done
[ "$(cat "$WORK/c/usage/js/rc")" = 2 ] && [ "$(cat "$WORK/c/usage/rs/rc")" = 2 ] || fail "사용법 오류: exit 2 가 아님"; cases=$((cases + 1))
echo "ok: P4 게이트·입력"

# ---- P5. 신호·기록 조작 — 기록이 RUNNING(전송 뒤) 또는 서버 기동 뒤(전송 전)가 된 순간 조작한다
# 기록이 RUNNING 이 되고 런타임이 응답 뒤 이벤트(hang_turn 의 마지막은 item/completed)까지 받아 이벤트 로그에 남긴 뒤에 조작한다 — 신호가 이벤트 수신과 겹치지 않게
WAIT_RUNNING='for i in $(seq 1 100); do grep -q "\"state\": \"RUNNING\"" "$D/rec.json" 2>/dev/null && grep -q "\"method\":\"item/completed\"" "$D/events.jsonl" 2>/dev/null && break; sleep 0.1; done'
WAIT_SPAWN='for i in $(seq 1 100); do [ -s "$D/state/pids" ] && break; sleep 0.1; done; sleep 0.3'
for sig in TERM INT HUP; do
  ASYNC="$WAIT_RUNNING; kill -$sig \$PID" pcase "signal $sig after send" "FAKE_SCENARIO=hang_turn" '.'
done
ASYNC="$WAIT_SPAWN; kill -TERM \$PID" pcase "signal TERM before send" "FAKE_SCENARIO=init_hang" '.'
# 신호는 하나씩 보낸다 — 첫 TERM 이 기록(detail SIGTERM)에 남은 것을 확인한 뒤 TERM·INT 를 더 보낸다(대기 중 신호의 처리 순서가 구현마다 갈리지 않게)
WAIT_SIGTERM='for i in $(seq 1 100); do grep -q "\"detail\": \"SIGTERM\"" "$D/rec.json" 2>/dev/null && break; sleep 0.1; done'
ASYNC="$WAIT_RUNNING; kill -TERM \$PID; $WAIT_SIGTERM; kill -TERM \$PID 2>/dev/null; kill -INT \$PID 2>/dev/null" pcase "repeated signals" "FAKE_SCENARIO=hang_turn" '.'
ASYNC="$WAIT_RUNNING"'; jq ".invocation_id = \"inv-other\"" "$D/rec.json" > "$D/rec.other" && mv "$D/rec.other" "$D/rec.json"' \
  pcase "ownership changed" "FAKE_SCENARIO=hang_turn" '.timeouts.turn_ms = 2000'
ASYNC="$WAIT_RUNNING"'; chmod 555 "$D"' pcase "record write failure" "FAKE_SCENARIO=hang_turn" '.timeouts.turn_ms = 2000'
chmod -R u+w "$WORK/c" 2>/dev/null
echo "ok: P5 신호·기록 조작"

# ---- P6. hooks 명령
hcase() { # 이름 "ENV" jq-사양-덮어쓰기
  local name="$1" envs="$2" over="$3" b="$WORK/h/$1" side
  for side in js rs; do
    mkdir -p "$b/$side/state"
    jq -n --arg root "$REPO" --arg bin "$WORK/bin/codex" --argjson spec "$SPEC" --arg d "$b/$side" "{project_root:\$root, codex_bin:\$bin, required_hook:\$spec, rpc_ms:5000} | $over" > "$b/$side/spec.json"
    # shellcheck disable=SC2086
    run_side "$side" "$b/$side" hooks "$b/$side/spec.json" $envs
  done
  compare "hooks $name" "$b"
}
hcase ok "" '.'
for sc in hook_untrusted hook_missing hook_matcher hook_wrong_command hook_wrong_source hook_bad_shape hook_list_error hook_async hook_disabled hook_modified \
  hook_trust_weird hook_wrong_cwd hook_managed init_error exit_before_init; do hcase "$sc" "FAKE_SCENARIO=$sc" '.'; done
hcase "list unsupported" "" '.required_hook.list_supported = false'
hcase "spec missing" "" '.required_hook = null'
hcase "codex missing" "" '.codex_bin = ($d + "/no-codex")'
hcase "no project_root" "" 'del(.project_root) | .required_hook.list_supported = false'
for side in js rs; do mkdir -p "$WORK/h/bad/$side/state"; printf '{bad' > "$WORK/h/bad/$side/spec.json"; run_side "$side" "$WORK/h/bad/$side" hooks "$WORK/h/bad/$side/spec.json"; done
[ "$(cat "$WORK/h/bad/js/rc")" = 2 ] && [ "$(cat "$WORK/h/bad/rs/rc")" = 2 ] || fail "hooks 읽을 수 없는 사양: exit 2 가 아님"; cases=$((cases + 1))
echo "ok: P6 hooks 명령"

# ---- P7. reconcile — 기록은 기준 JS run 이 쓴다(각 쪽 상태 디렉터리에서 따로). 조회 로그(<events_log>.reconcile-<ms>.*)는 고정 이름으로 옮겨 비교한다
# 각본 가짜 서버: 상태 디렉터리의 script.json({method: [응답...]}, 차례로 쓰고 마지막 것을 반복)으로 답한다.
#   응답 항목: result | error | pre(먼저 보낼 줄) | steal(FAKE_RECORD 의 invocation_id 를 바꾼다 — 기록 소유 변경) | exit | hang
cat > "$WORK/scripted-fake.mjs" <<'EOF'
import fs from 'node:fs';
import readline from 'node:readline';
const ST = process.env.FAKE_STATE; const LOG = process.env.FAKE_LOG || '/dev/null';
const log = (l) => fs.appendFileSync(LOG, `${l}\n`);
log(`spawn ${process.argv.slice(2).join(' ')}`);
const script = JSON.parse(fs.readFileSync(`${ST}/script.json`, 'utf8'));
const seen = {};
const send = (m) => process.stdout.write(`${JSON.stringify(m)}\n`);
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  let msg; try { msg = JSON.parse(line); } catch { log(`bad ${line}`); return; }
  if (msg.method === undefined) { log(`response ${line}`); return; }
  log(`rpc ${msg.method} ${JSON.stringify(msg.params ?? null)}`);
  if (msg.id === undefined) return;
  const list = script[msg.method] ?? (msg.method === 'initialize' ? [{ result: {} }] : [{ error: { code: -32601, message: `method not found: ${msg.method}` } }]);
  const i = seen[msg.method] = (seen[msg.method] ?? -1) + 1;
  const r = list[Math.min(i, list.length - 1)];
  for (const pre of r.pre || []) send(pre);
  if (r.steal) { const rec = JSON.parse(fs.readFileSync(process.env.FAKE_RECORD, 'utf8')); rec.invocation_id = 'inv-other'; fs.writeFileSync(process.env.FAKE_RECORD, JSON.stringify(rec)); }
  if (r.exit !== undefined) process.exit(r.exit);
  if (r.hang) return;
  send({ id: msg.id, ...(r.error ? { error: r.error } : { result: r.result }) });
});
rl.on('close', () => process.exit(0));
EOF
cat > "$WORK/bin/codex-scripted" <<EOF
#!/usr/bin/env bash
echo \$\$ >> "\$FAKE_STATE/pids"
exec node "$WORK/scripted-fake.mjs" "\$@"
EOF
chmod +x "$WORK/bin/codex-scripted"

recon_side() { # side dir
  local side="$1" d="$2" f
  run_side "$side" "$d" reconcile "$d/rec.json"
  for f in "$d"/*.reconcile-*.sent.jsonl; do [ -e "$f" ] && mv "$f" "$d/recon.sent"; done
  for f in "$d"/*.reconcile-*.jsonl; do [ -e "$f" ] && mv "$f" "$d/recon.events"; done
}
recon_check() { # label base
  local s
  for s in js rs; do ! grep -q '^rpc turn/start' "$2/$s/fake.log" 2>/dev/null || fail "$1($s): reconcile 이 turn/start 를 보냈다"; done
  compare "reconcile $1" "$2"
}

# rcase 이름 "시드 ENV" '시드 jq' ['기록 jq' ['threads.json jq']] — 기준 JS run 으로 기록을 만든 뒤(POST 가 있으면 $D 에서 실행) 양쪽 런타임으로 reconcile
rcase() {
  local name="$1" envs="$2" seed="$3" rover="${4:-}" tover="${5:-}" b="$WORK/r/$1" side d
  for side in js rs; do
    d="$b/$side"; mkdir -p "$d/state"; mkrec "$d" "$seed"
    [ -z "${REPLY_TEXT:-}" ] || printf '%s' "$REPLY_TEXT" > "$d/state/reply-default.txt"
    # shellcheck disable=SC2086 # envs 는 공백으로 나눈 VAR=값 목록이다
    env FAKE_STATE="$d/state" FAKE_LOG="$d/seed.log" FAKE_RECORD="$d/rec.json" $envs node "$REF" run "$d/rec.json" > /dev/null 2>&1
    : > "$d/state/pids"
    if [ -n "$rover" ]; then jq --arg d "$d" "$rover" "$d/rec.json" > "$d/rec.tmp" && mv "$d/rec.tmp" "$d/rec.json" || fail "$name: 기록 jq 실패"; fi
    if [ -n "$tover" ]; then jq "$tover" "$d/state/threads.json" > "$d/state/t.tmp" && mv "$d/state/t.tmp" "$d/state/threads.json" || fail "$name: threads jq 실패"; fi
    [ -z "${POST:-}" ] || D="$d" bash -c "$POST"
    recon_side "$side" "$d"
  done
  recon_check "$name" "$b"
}
TFAIL='.threads["thr-1"].turns[0].status = "failed"'
rcase "unknown before turn response" "FAKE_SCENARIO=crash_before_turn_response" '.'
rcase "unrecorded turn" "FAKE_SCENARIO=crash_before_turn_response,crash_unrecorded" '.'
for sc in crash_after_turn_started crash_before_completed partial_line_exit; do rcase "unknown $sc" "FAKE_SCENARIO=$sc" '.'; done
rcase "settled record" "" '.'
rcase "hang turn timeout" "FAKE_SCENARIO=hang_turn" '.timeouts.turn_ms = 1200'
rcase "degenerate after grace" "FAKE_SCENARIO=ws_flood_complete,hang_turn" '.watchdog.grace_ms = 800'
rcase "degenerate before turn id" "FAKE_SCENARIO=reorder,ws_flood_complete,crash_before_completed" '.'
rcase "degenerate per turn" "FAKE_SCENARIO=reorder,ws_flood_complete,ws_other_turn,crash_before_completed" '.'
rcase "degenerate per turn reversed" "FAKE_SCENARIO=reorder,ws_other_turn_first,ws_flood_complete,crash_before_completed" '.'
rcase "approval recorded completed" "FAKE_SCENARIO=approval_record_completed" '.' '.state = "UNKNOWN"'
rcase "no client id" "FAKE_SCENARIO=crash_before_completed,no_client_id" '.'
rcase "no client id by client" "FAKE_SCENARIO=crash_before_turn_response,no_client_id" '.'
rcase "no evidence" "FAKE_SCENARIO=crash_before_completed,no_client_id" '.' '.prompt_sha256 = "0"'
rcase "delta only" "FAKE_SCENARIO=crash_before_completed,delta_only" '.'
rcase "no final phase" "FAKE_SCENARIO=crash_before_completed,no_final_phase" '.'
rcase "schema json" "FAKE_SCENARIO=crash_before_completed" '.schema_file = ($d + "/schema.json") | .schema_sha256 = $ss'
REPLY_TEXT='not json' rcase "schema not json" "FAKE_SCENARIO=crash_before_completed" '.schema_file = ($d + "/schema.json") | .schema_sha256 = $ss'
REPLY_TEXT='   ' rcase "blank final" "FAKE_SCENARIO=crash_before_completed" '.'
for st in RUNNING SEND_UNCONFIRMED PREPARED; do rcase "state $st" "FAKE_SCENARIO=crash_before_completed" '.' ".state = \"$st\""; done
rcase "no thread id" "FAKE_SCENARIO=crash_before_completed" '.' '.thread_id = null'
rcase "wrong turn id" "FAKE_SCENARIO=crash_before_completed" '.' '.turn_id = "turn-9"'
rcase "unknown thread" "FAKE_SCENARIO=crash_before_completed" '.' '.thread_id = "thr-9"'
rcase "codex missing" "FAKE_SCENARIO=crash_before_completed" '.' '.codex_bin = ($d + "/no-codex")'
rcase "server request other turn" "FAKE_SCENARIO=crash_before_completed" '.' '.server_requests = [{turn_id:"turn-9", method:"x"}]'
rcase "server request unbound" "FAKE_SCENARIO=crash_before_completed" '.' '.server_requests = [{turn_id:null, method:"x"}]'
rcase "request denial" "FAKE_SCENARIO=crash_before_completed" '.' '.request_denial = {method:"x"}'
rcase "interrupt request denied" "FAKE_SCENARIO=crash_before_completed" '.' '.turn_interrupts = [{reason:"whitespace"},{reason:"request_denied"}]'
rcase "outcome denied timeout" "FAKE_SCENARIO=crash_before_completed" '.' '.outcome.code = "CODEX_APP_SERVER_REQUEST_DENIED_TIMEOUT"'
rcase "all denial fields" "FAKE_SCENARIO=crash_before_completed" '.' '.server_requests = [{}] | .request_denial = {} | .turn_interrupts = [{reason:"request_denied"}] | .outcome.code = "CODEX_APP_SERVER_REQUEST_DENIED"'
rcase "events log missing" "FAKE_SCENARIO=crash_before_completed" '.' '.events_log = ($d + "/none.jsonl")'
POST='printf "{\"id\":7,\"method\":\"item/tool/requestUserInput\",\"params\":{}}\n" >> "$D/events.jsonl"' rcase "events log request" "FAKE_SCENARIO=crash_before_completed" '.'
POST='printf "{\"id\":null,\"method\":\"x\"}\r{\"method\":\"y\"}\r\n" >> "$D/events.jsonl"' rcase "events log null id" "FAKE_SCENARIO=crash_before_completed" '.'
POST='printf "garbage\n[1]\n" >> "$D/events.jsonl"' rcase "events log garbage over" "FAKE_SCENARIO=crash_before_completed" '.' '.events.parse_errors = 1'
POST='printf "garbage\n[1]\n" >> "$D/events.jsonl"' rcase "events log garbage allowed" "FAKE_SCENARIO=crash_before_completed" '.' '.events.parse_errors = 2'
POST='printf " \n\n" > "$D/events.jsonl"' rcase "events log empty" "FAKE_SCENARIO=crash_before_completed" '.'
rcase "summary other turn" "FAKE_SCENARIO=crash_before_completed" '.' '.output_degenerate = {turn_id:"turn-9", whitespace_run_chars:1, limit:1}'
rcase "summary no turn id" "FAKE_SCENARIO=crash_before_completed" '.' '.output_degenerate = {whitespace_run_chars:2500, limit:2000}'
rcase "per turn falsy" "FAKE_SCENARIO=crash_before_completed" '.' '.output_degenerate_turns = {"turn-1": 0}'
rcase "result dir missing" "FAKE_SCENARIO=crash_before_completed" '.' '.result_tmp = ($d + "/none/result.tmp")'
rcase "history not array" "FAKE_SCENARIO=crash_before_completed" '.' '.history = "x"'
rcase "turn failed" "FAKE_SCENARIO=crash_before_completed" '.' '' "$TFAIL"
rcase "turn interrupted" "FAKE_SCENARIO=crash_before_completed" '.' '' '.threads["thr-1"].turns[0].status = "interrupted"'
rcase "turn in progress" "FAKE_SCENARIO=crash_before_completed" '.' '' '.threads["thr-1"].turns[0].status = "inProgress"'
rcase "turn status other" "FAKE_SCENARIO=crash_before_completed" '.' '' '.threads["thr-1"].turns[0].status = "queued"'
rcase "turn failed history broken" "FAKE_SCENARIO=crash_before_completed" '.' '.history = 1' "$TFAIL"

# scase 이름 'script.json 을 만드는 jq' ['기록 jq'] — 각본 서버로 조회한다(기록: UNKNOWN · thr-s · 읽을 수 있는 이벤트 로그 한 줄)
SREC=".state = \"UNKNOWN\" | .thread_id = \"thr-s\" | .codex_bin = \"$WORK/bin/codex-scripted\" | .events = {parse_errors:0}"
scase() {
  local name="$1" script="$2" rover="${3:-.}" b="$WORK/s/$1" side d
  for side in js rs; do
    d="$b/$side"; mkdir -p "$d/state"; mkrec "$d" "$SREC | $rover"
    jq -n "$script" > "$d/state/script.json" || fail "$name: 각본 jq 실패"
    printf '{"method":"turn/started","params":{}}\n' > "$d/events.jsonl"
    recon_side "$side" "$d"
  done
  recon_check "$name" "$b"
}
READ='"thread/read": [{result:{thread:{id:"thr-s"}}}]'
USER='{type:"userMessage", id:"u", clientId:"inv-0001", content:[{type:"text", text:"x"}]}'
FIN='{type:"agentMessage", id:"m", text:"{\"ok\":true}", phase:"final_answer"}'
OTHERS='[range(20) | {id:"t-\(.)", status:"completed"}]'
ONE='"thread/turns/list": [{result:{data:[{id:"t-a", status:"completed"}]}}]'
scase "turn pages" "{$READ, \"thread/turns/list\": [{result:{data:$OTHERS, nextCursor:\"c1\"}}, {result:{data:[{id:\"t-x\", status:\"completed\"}], nextCursor:null}}],
  \"thread/items/list\": [{result:{data:[{turnId:\"t-y\", item:$FIN}, {turnId:\"t-x\", item:$USER}], nextCursor:\"i1\"}}, {result:{data:[{turnId:\"t-x\", item:$FIN}]}}]}" '.turn_id = "t-x"'
scase "turn page limit" "{$READ, \"thread/turns/list\": [{result:{data:$OTHERS, nextCursor:\"more\"}}]}" '.turn_id = "t-x"'
scase "item page limit" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:{type:\"userMessage\", clientId:\"inv-other\"}}], nextCursor:5}}]}"
scase "client lookup scans turns" "{$READ, \"thread/turns/list\": [{result:{data:[{id:\"t-a\", status:\"completed\"}, {id:\"t-b\", status:\"completed\"}], nextCursor:\"c\"}}],
  \"thread/items/list\": [{result:{data:[]}}, {result:{data:[{turnId:\"t-b\", item:$USER}, {turnId:\"t-b\", item:$FIN}]}}]}"
scase "prompt parts and null phase" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[
    {turnId:\"t-a\", item:{type:\"userMessage\", content:[{type:\"text\", text:\"Review the change.\n\"}, {type:\"image\"}, {type:\"text\", text:\"한국어 프롬프트 😀\n\"}]}},
    {turnId:\"t-a\", item:{type:\"agentMessage\", id:\"m1\", text:\"first\", phase:\"commentary\"}}, {turnId:\"t-a\", item:{type:\"agentMessage\", text:\"last\", phase:null}}, {turnId:\"t-a\"}]}}]}" '.turn_id = "t-a"'
scase "final before later message" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:$USER}, {turnId:\"t-a\", item:$FIN},
    {turnId:\"t-a\", item:{type:\"agentMessage\", id:\"m2\", text:\"later\"}}]}}]}" '.turn_id = "t-a"'
scase "commentary only" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:$USER}, {turnId:\"t-a\", item:{type:\"agentMessage\", id:\"m\", text:\"c\", phase:\"commentary\"}}]}}]}" '.turn_id = "t-a"'
scase "status missing" "{$READ, \"thread/turns/list\": [{result:{data:[{id:\"t-a\"}]}}], \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:$USER}]}}]}" '.turn_id = "t-a"'
scase "turn without id" "{$READ, \"thread/turns/list\": [{result:{data:[{status:\"failed\"}]}}], \"thread/items/list\": [{result:{data:[{item:$USER}]}}]}"
scase "thread read other" '{"thread/read": [{result:{thread:{id:"thr-x"}}}]}'
scase "thread read empty" '{"thread/read": [{result:null}]}'
scase "thread read error" '{"thread/read": [{error:{code:-32600, message:"thread not found"}}]}'
scase "initialize error" '{initialize: [{error:{code:-1, message:"boom"}}]}'
scase "turns data null" "{$READ, \"thread/turns/list\": [{result:{data:null}}]}"
scase "turns data number" "{$READ, \"thread/turns/list\": [{result:{data:5}}]}"
scase "turns data object" "{$READ, \"thread/turns/list\": [{result:{data:{a:1}}}]}"
scase "turns data null entry" "{$READ, \"thread/turns/list\": [{result:{data:[null]}}]}" '.turn_id = "t-a"'
scase "turns data string" "{$READ, \"thread/turns/list\": [{result:{data:\"ab\"}}]}" '.turn_id = "t-a"'
scase "items null entry" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[null]}}]}"
scase "content not array" "{$READ, $ONE, \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:{type:\"userMessage\", clientId:\"inv-0001\", content:\"x\"}}]}}]}" '.turn_id = "t-a"'
scase "server request during query" "{$READ, \"thread/turns/list\": [{pre:[{id:77, method:\"item/commandExecution/requestApproval\", params:{threadId:\"thr-s\"}}, {id:78, method:\"unknown/request\", params:{}}],
    result:{data:[{id:\"t-a\", status:\"completed\"}]}}], \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:$USER}, {turnId:\"t-a\", item:$FIN}]}}]}" '.turn_id = "t-a"'
scase "ownership lost" "{$READ, \"thread/turns/list\": [{steal:true, result:{data:[{id:\"t-a\", status:\"failed\"}]}}], \"thread/items/list\": [{result:{data:[{turnId:\"t-a\", item:$USER}]}}]}" '.turn_id = "t-a"'
scase "server exits" "{$READ, \"thread/turns/list\": [{exit:3}]}"
scase "rpc timeout" "{$READ, \"thread/turns/list\": [{hang:true}]}" '.timeouts.rpc_ms = 800'

# 읽을 수 없는 기록: 없는 파일·JSON 아님·null·객체 아님 — exit·stdout 은 같고 stderr 는 같은 접두("[codex-app-server] 치명적 오류: <오류 종류>")
for kind in missing bad null array number; do
  b="$WORK/r/unreadable-$kind"
  for side in js rs; do
    mkdir -p "$b/$side/state"
    case "$kind" in bad) printf '{bad' > "$b/$side/rec.json";; null) printf 'null' > "$b/$side/rec.json";; array) printf '[1]' > "$b/$side/rec.json";; number) printf '5' > "$b/$side/rec.json";; esac
    run_side "$side" "$b/$side" reconcile "$b/$side/rec.json"
  done
  [ "$(cat "$b/js/rc")" = "$(cat "$b/rs/rc")" ] && cmp -s "$b/js/out" "$b/rs/out" || fail "reconcile 읽을 수 없는 기록($kind): exit/stdout 다름 — JS $(cat "$b/js/rc") $(cat "$b/js/out") / Rust $(cat "$b/rs/rc") $(cat "$b/rs/out")"
  [ "$(head -n1 "$b/js/err" | cut -d: -f1-2)" = "$(head -n1 "$b/rs/err" | cut -d: -f1-2)" ] || fail "reconcile 읽을 수 없는 기록($kind): stderr 다름 — $(head -n1 "$b/js/err") / $(head -n1 "$b/rs/err")"
  cases=$((cases + 1))
done
echo "ok: P7 reconcile"

finish
