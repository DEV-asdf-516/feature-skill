#!/usr/bin/env bash
# =============================================================
# 스모크: 프로젝트의 위임 훅(templates/project/delegator.sh)과 훅 버전 선택(feature-skill hook, lib/manage/hook-route.sh). 모델 호출·cargo 빌드 없음, 임시 홈·저장소·프로젝트
# 파일 경로: tests/smoke-hook-delegation.sh
# 사용법: bash tests/run-smokes.sh smoke-hook-delegation
#
# 두 버전 A·B 는 임시 소스 저장소의 커밋을 실제 update 로 설치한 것이고 역할 템플릿과 Rust 런타임의 기능 세대가 다르다. 모든 훅·스크립트의 첫 줄이 "주 프로그램|자기 경로" 를 남겨 어느 버전의 훅이 돌았는지 경로로 본다.
# 기본 버전은 B 다. 요청은 실제 러너가 발행한 것이고, 이벤트는 Claude Code 실모델 POC 에서 관측한 모양이다(하위 Agent 전사는 <세션>/subagents/agent-<id>.jsonl).
# 사례:
#   R1. 한 저장소의 A·B 피처와 다른 저장소의 B 피처 — 호출 전·후, 깨우기(exit 2 전달), 인계 보고, 종료(재개된 Agent 의 마지막 요청 줄)를 섞어 보내도 그 요청의 버전이 처리한다
#   R2. 이어가기 알림·러너 출력·압축 복구·PreCompact: 두 버전이 각자 자기 피처만 내고, 둘에 결속된 세션에는 어느 행동도 고르지 않는다
#   N1. 평범한 이벤트: 무출력·exit 0·버전 훅 실행 0회·쓰기 없음
#   D1. 요청 없는 feature 역할 호출은 기본 버전이 거부한다. 인계 줄이 없는 보고는 기본 버전이 검사한다
#   M1. 버전이 없거나 manifest 가 결속과 다르거나 요청을 읽을 수 없으면 dispatch 거부(요청은 PREPARED), 그 밖에는 흔적 한 줄과 메시지 하나, 다른 버전의 피처는 그대로 처리
#   S1. 저장소가 없는 기기(jq 도 없는 경우 포함): dispatch 거부, 나머지는 무출력. 위임 파일·훅 등록·버전 디렉터리는 바뀌지 않는다
#   F1. 기본 버전의 관리 명령이 판정 없이 끝난다(관리 모듈이 없다·jq 가 없다·판정 없는 exit 0·깨진 이벤트): dispatch 는 거부(요청은 PREPARED), 다른 이벤트는 그 실패를 그대로 돌려준다
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_CONFIG_QUERY_ONLY_PID FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_PROJECT_DIR WORK_DIR FEATURE_WORKTREE_PARENT FEATURE_BRANCH_PREFIX \
  FEATURE_BOOTSTRAP_DEBUG_HOOK FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_NATIVE_CONTINUATION FEATURE_NATIVE_DEFER_PRINT NTFY_TOPIC FEATURE_ROLE_CHILD FEATURE_DELIVERY_MODE \
  FEATURE_NATIVE_HOOK_TRACE_DIR FEATURE_TOOL_OUTPUT_COMPACT FEATURE_TOOL_OUTPUT_MAX_BYTES
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-hook-delegation-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
stop_watchers() { # 이 스모크가 띄운 자동 재개 감시자를 끝낸다
  local record pid
  for record in "$TMP"/world/*/.agent-work/native-agent/continuation/native-*.json; do
    case "$record" in *.wake.json|*.notice.json) continue ;; esac
    pid="$(jq -r '.supervisor.pid // empty' "$record" 2>/dev/null)"
    [ -z "$pid" ] || ! ps -o command= -p "$pid" 2>/dev/null | grep -qF "$record" || kill "$pid" 2>/dev/null
  done
}
trap 'stop_watchers; shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -20 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
STORE="$FEATURE_SKILL_HOME"; W="$TMP/world"; PROJ="$W/proj"; OTHER="$W/other"; LAUNCHER="$STORE/bin/feature-skill"
mkdir -p "$W" "$TMP/bin"
export CALLS="$TMP/calls"; MARKS_FILE="$TMP/marks"; : > "$CALLS"; : > "$MARKS_FILE"
for cli in claude codex; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH" FEATURE_CONTINUATION_POLL_SEC=0.2

# ---- 두 버전: 훅과 스크립트에 표식, 역할 템플릿은 서로 다르다
SOURCE="$TMP/source"
shared_layout_source "$SOURCE" && git init -q -b main "$SOURCE" || fail "소스 준비 실패"
while IFS= read -r script; do
  awk 'NR == 2 { print "[ -z \"${MARKS:-}\" ] || echo \"$0|${BASH_SOURCE[0]}\" >> \"$MARKS\"" } { print }' "$script" > "$TMP/marked" && cat "$TMP/marked" > "$script" || fail "표식을 넣지 못함: $script"
done < <(find "$SOURCE/.claude/skills/feature/scripts" "$SOURCE/.claude/hooks" -name '*.sh')
_shared_layout_commit "$SOURCE" A "2026-01-01T00:00:00+00:00" || fail "소스 커밋 실패"
for role in validator worker; do echo "버전 B" >> "$SOURCE/.claude/skills/feature/agents/feature-$role.md"; done
shared_layout_generation "$SOURCE" "$TMP/runtime-b" && _shared_layout_commit "$SOURCE" B "2026-01-02T00:00:00+00:00" || fail "소스 커밋 실패"
manage() { (shared_layout_manage "$@"); }
for ref in A B; do
  [ "$ref" = A ] && runtime="$FEATURE_SMOKE_RUNTIME_DIR" || runtime="$TMP/runtime-b"
  manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$runtime" "$ref" > "$TMP/out" 2>&1 || fail "버전 $ref 설치 실패"
done
VA="$(release_version_id "$(git -C "$SOURCE" rev-parse A)")"; VB="$(release_version_id "$(git -C "$SOURCE" rev-parse B)")"; A="$STORE/versions/$VA"; B="$STORE/versions/$VB"
for project in "$PROJ" "$OTHER"; do
  shared_layout_project "$project" "$A" || fail "프로젝트 준비 실패"
  for pair in CLAUDE_BACKEND=native VALIDATOR_MODEL=claude-opus-5-5 VALIDATOR_PROFILE=none WORKER_MODEL=claude-opus-5-5; do config_fixture_set "$project/.claude/feature/config.sh" "${pair%%=*}" "${pair#*=}"; done
done
if stat -c %Y / >/dev/null 2>&1; then STAT=(-c '%Y %a %n'); else STAT=(-f '%m %Lp %N'); fi
# 살아 있는 감시자의 heartbeat(continuation/)는 뺀다
digest() { (cd "$1" && { find . \( -path '*/.git' -o -path '*/native-agent/continuation' \) -prune -o -exec stat "${STAT[@]}" {} + ; find . \( -path '*/.git' -o -path '*/native-agent/continuation' \) -prune -o -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort | shasum -a 256); }
delegators_before="$(cd "$PROJ" && shasum -a 256 $SHARED_LAYOUT_DELEGATED .claude/settings.json)"

# ---- 피처: 그 버전으로 시작해 검증자 요청(PREPARED)과 감시자까지 간다
tree_of() { printf '%s-feature-%s\n' "$1" "$2"; }
run_feature() { # project id version-dir → RC, 출력 $TMP/run-<id>.log
  RC=0; (cd "$1" && env MARKS= CLAUDE_CODE_SESSION_ID=sess-main bash "$3/scripts/feature-run.sh" --feature "$2") > "$TMP/run-$2.log" 2>&1 < /dev/null || RC=$?
}
request_of() { jq -r .request_path "$(tree_of "$1" "$2")/.agent-work/native-agent/pending.json"; }
start_request() { # project id version-dir
  local tree; tree="$(MARKS= shared_layout_feature "$1" "$2" "$3")" && contract_fixture_design "$tree" "$2" || fail "피처 $2 준비 실패"
  run_feature "$1" "$2" "$3"
  [ "$RC" = 42 ] && [ "$(jq -r .state "$(request_of "$1" "$2")")" = PREPARED ] || fail "피처 $2 가 PREPARED 요청에서 멈추지 않음(rc $RC): $(tail -5 "$TMP/run-$2.log")"
}
start_request "$PROJ" fa "$A"; start_request "$PROJ" fb "$B"; start_request "$OTHER" fc "$B"; start_request "$PROJ" miss "$A"
REQ_A="$(request_of "$PROJ" fa)"; REQ_B="$(request_of "$PROJ" fb)"; REQ_C="$(request_of "$OTHER" fc)"; REQ_M="$(request_of "$PROJ" miss)"
[ "$(jq -r .agent_definition "$REQ_A")" != "$(jq -r .agent_definition "$REQ_B")" ] && [ "$(jq -r .agent_definition "$REQ_B")" = "$(jq -r .agent_definition "$REQ_C")" ] \
  || fail "정의 이름이 템플릿 내용을 따르지 않음"
manage "$LAUNCHER" status --json | jq -e --arg b "$VB" '.default == $b' > /dev/null || fail "기본 버전이 B 가 아님"

# ---- 이벤트
HOOKS=.claude/hooks; OUT=""; ERR=""
fire() { # project hook-path(프로젝트 기준) payload-json [env...] → RC OUT ERR
  local project="$1" hook="$2" payload="$3"; shift 3
  : > "$MARKS_FILE"; RC=0
  printf '%s' "$payload" | (cd "$project" && env MARKS="$MARKS_FILE" CLAUDE_PROJECT_DIR="$project" "$@" "$project/$hook") > "$TMP/hook.out" 2> "$TMP/hook.err" || RC=$?
  OUT="$(cat "$TMP/hook.out")"; ERR="$(cat "$TMP/hook.err")"
}
handled_by() { # label version-dir... — 시작점 뒤에 돈 훅 프로그램이 차례로 그 버전들의 것인가(인자가 없으면 아무 버전의 훅도 돌지 않았다)
  local label="$1" ran want; shift
  ran="$(awk -F'|' '$1 == $2 && $1 ~ /\/hooks\/[^\/]*\.sh$/ { sub(/\/(scripts\/)?hooks\/[^\/]*$/, "", $1); print $1 }' "$MARKS_FILE")"
  want="$([ "$#" = 0 ] || printf '%s\n' "$@")"
  [ "$ran" = "$want" ] || fail "$label: 처리한 버전이 다름: [$ran] (기대 [$want]) — $OUT $ERR"
  [ "$#" != 0 ] || [ -z "$(awk -F'|' '$1 !~ /\/feature-skill\.sh$/' "$MARKS_FILE")" ] || fail "$label: 버전의 프로그램이 돎: $(sort -u "$MARKS_FILE")"
}
MAIN="$TMP/claude/projects/p/sess-main.jsonl"; mkdir -p "${MAIN%.jsonl}/subagents"; : > "$MAIN"
call_payload() { # event request tool-use-id — Agent 호출 전(dispatch 한 줄) / 후(주입된 본문과 실행 응답)
  jq -n --arg e "$1" --slurpfile r "$2" --rawfile body "$(jq -r .prompt_path "$2")" --arg tu "$3" --arg tp "$MAIN" '$r[0] as $q
    | {hook_event_name: $e, session_id: "sess-main", transcript_path: $tp, tool_name: "Agent", tool_use_id: $tu,
       tool_input: {subagent_type: $q.agent_definition, description: "sim", prompt: (if $e == "PreToolUse" then $q.dispatch_line else $body end)}}
      + (if $e == "PostToolUse" then {tool_response: {isAsync: true, status: "async_launched", agentId: ("agent-" + $tu), resolvedModel: $q.model}} else {} end)'
}
transcript_of() { printf '%s/subagents/agent-agent-%s.jsonl\n' "${MAIN%.jsonl}" "$1"; }
write_transcript() { # tool-use-id request [앞서 받은 다른 요청] — 마지막 인계 프롬프트가 <request> 다. 앞의 요청이 있으면 재개된 Agent 의 포장까지 흉내 낸다
  local file; file="$(transcript_of "$1")"
  {
    [ -z "${3:-}" ] || jq -nc --rawfile p "$(jq -r .prompt_path "$3")" --arg a "agent-$1" '{type: "user", agentId: $a, sessionId: "sess-main", message: {role: "user", content: $p}}'
    if [ -n "${3:-}" ]; then
      jq -nc --rawfile p "$(jq -r .prompt_path "$2")" --arg a "agent-$1" '{type: "user", isMeta: true, agentId: $a, sessionId: "sess-main",
        message: {role: "user", content: ("The coordinator sent a message while you were working:\n" + $p + "\n\nAddress this before completing your current task.")}}'
    else
      jq -nc --rawfile p "$(jq -r .prompt_path "$2")" --arg a "agent-$1" '{type: "user", agentId: $a, sessionId: "sess-main", message: {role: "user", content: $p}}'
    fi
    # 도구 결과에 인용된 요청 줄은 인계 프롬프트가 아니다
    jq -nc --arg t "FEATURE-NATIVE-REQUEST /elsewhere/native-agent/requests/native-quoted.json" '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: "t", content: $t}]}}'
    jq -nc --slurpfile r "$2" --arg a "agent-$1" --arg v "$PASS_JSON" '{type: "assistant", agentId: $a, sessionId: "sess-main", requestedModel: $r[0].model, effort: $r[0].effort,
      message: {id: ("m-" + $a), model: $r[0].model, stop_reason: "tool_use", usage: {input_tokens: 5, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 7},
        content: [{type: "tool_use", name: "SubagentHandback", input: {message: $v}}]}}'
  } > "$file"
}
PASS_JSON="{\"schema_version\":$(sed -n 's/^VALIDATOR_CONTRACT_VERSION=\([0-9]*\).*/\1/p' "$A/scripts/lib/runtime.sh"),\"verdict\":\"PASS\",\"blocking_issues\":[]}"
handback_payload() { # tool-use-id agent-type message [전사 경로를 싣는가]
  jq -n --arg a "agent-$1" --arg t "$2" --arg m "$3" --arg tp "$MAIN" --arg atp "${4:-}" \
    '{hook_event_name: "PreToolUse", session_id: "sess-main", transcript_path: $tp, agent_id: $a, agent_type: $t, tool_name: "SubagentHandback", tool_use_id: "hb", tool_input: {message: $m}}
     + (if $atp == "" then {} else {agent_transcript_path: $atp} end)'
}
stop_payload() { # tool-use-id agent-type
  jq -n --arg a "agent-$1" --arg t "$2" --arg atp "$(transcript_of "$1")" '{hook_event_name: "SubagentStop", session_id: "sess-main", agent_id: $a, agent_type: $t, agent_transcript_path: $atp, stop_hook_active: false}'
}
decision() { jq -r '.hookSpecificOutput.permissionDecision // empty' <<< "$OUT" 2>/dev/null; }
state_of() { jq -r .state "$1"; }
type_of() { jq -r .agent_definition "$1"; }
record_of() { printf '%s/continuation/%s.json\n' "$(dirname "$(dirname "$1")")" "$(jq -r .request_id "$1")"; }
wait_record() { # request jq-condition label
  local n=0
  until jq -e "$2" "$(record_of "$1")" > /dev/null 2>&1; do n=$((n + 1)); [ "$n" -lt 300 ] || fail "$3: 감시 기록이 '$2' 가 되지 않음: $(jq -c '{phase, outcome}' "$(record_of "$1")")"; sleep 0.1; done
}

# ===== R1 =====
AGENT="$HOOKS/feature_native_agent.sh"; WAKE="$HOOKS/feature_native_wake.sh"
each_request() { # function — 세 요청을 섞은 순서로 (project request version tool-use-id 이름)
  "$1" "$PROJ" "$REQ_B" "$B" tu-b "B 피처"; "$1" "$PROJ" "$REQ_A" "$A" tu-a "A 피처"; "$1" "$OTHER" "$REQ_C" "$B" tu-c "다른 저장소의 B 피처"
}
dispatch() {
  fire "$1" "$AGENT" "$(call_payload PreToolUse "$2" "$4")"
  handled_by "R1 호출 전($5)" "$3"; [ "$RC" = 0 ] && [ "$(decision)" = allow ] && [ "$(state_of "$2")" = DISPATCHING ] || fail "R1 호출 전($5): 통과하지 않음(rc $RC): $OUT"
  jq -j '.hookSpecificOutput.updatedInput.prompt' <<< "$OUT" | cmp -s - "$(jq -r .prompt_path "$2")" || fail "R1 호출 전($5): 주입한 본문이 요청의 payload 와 다름"
}
each_request dispatch
confirm() {
  fire "$1" "$AGENT" "$(call_payload PostToolUse "$2" "$4")"
  handled_by "R1 호출 뒤($5)" "$3"; [ "$RC" = 0 ] && [ "$(state_of "$2")" = DISPATCHED ] || fail "R1 호출 뒤($5): DISPATCHED 가 아님"
}
each_request confirm
wake() {
  fire "$1" "$WAKE" "$(call_payload PostToolUse "$2" "$4")" FEATURE_WAKE_MAX_SEC=0 FEATURE_WAKE_POLL_SEC=0.1
  handled_by "R1 깨우기($5)" "$3"; [ "$RC" = 2 ] && grep -q "WAKE_TIMEOUT" <<< "$ERR" && grep -qF "$(jq -r .request_id "$2")" <<< "$ERR" || fail "R1 깨우기($5): exit 2 와 stderr 가 그대로 전달되지 않음(rc $RC): $ERR"
}
each_request wake
write_transcript tu-a "$REQ_A" "$REQ_B"; write_transcript tu-b "$REQ_B"; write_transcript tu-c "$REQ_C" "$REQ_A"
handback() {
  fire "$1" "$AGENT" "$(handback_payload "$4" "$(type_of "$2")" '{"broken":')"
  handled_by "R1 깨진 보고($5)" "$3"; [ "$(decision)" = deny ] && grep -q 'not exactly one JSON object' <<< "$OUT" || fail "R1 깨진 보고($5): 거부하지 않음: $OUT"
  fire "$1" "$AGENT" "$(handback_payload "$4" "$(type_of "$2")" "$PASS_JSON" "$(transcript_of "$4")")"
  handled_by "R1 보고($5)" "$3"; [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "R1 보고($5): 온전한 보고에 출력이 있음: $OUT"
}
each_request handback
stop() {
  fire "$1" "$AGENT" "$(stop_payload "$4" "$(type_of "$2")")"
  handled_by "R1 종료($5)" "$3"; [ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(jq -r .result_ready_at "$2")" != null ] || fail "R1 종료($5): 캡처되지 않음(rc $RC): $OUT $(tail -2 "$(dirname "$(dirname "$2")")/hook-trace.jsonl")"
}
each_request stop
resumed() { # 감시자가 결속 버전의 러너로 이어 간다
  wait_record "$2" '.phase == "TERMINAL" or .phase == "STOPPED"' "R1 자동 재개($5)"
  [ "$(jq -r '"\(.outcome.code) \(.runner)"' "$(record_of "$2")")" = "NEED_DOCS $3/scripts/feature-run.sh" ] && [ "$(state_of "$2")" = CONSUMED ] || fail "R1 자동 재개($5): $(jq -c '{phase, outcome, runner}' "$(record_of "$2")")"
}
each_request resumed
pass "R1: 섞인 호출 전·후·깨우기·보고·종료 이벤트를 그 요청이 결속된 버전의 훅이 처리하고 exit 2·출력·자동 재개가 그대로다"

# ===== R2 =====
prompt='{"hook_event_name":"UserPromptSubmit","session_id":"sess-main","prompt":"계속"}'
fire "$PROJ" "$HOOKS/feature_continuation_notice.sh" "$prompt"
# 버전의 차례는 색인에 먼저 나오는 기록의 차례다
first="$(jq -r .runtime_id "$(head -1 "$(ls "$PROJ/.agent-work/native-continuations"/*.path | head -1)")")"
if [ "$first" = "$VA" ]; then handled_by "R2 알림" "$A" "$B"; else handled_by "R2 알림" "$B" "$A"; fi
for pair in "fa $REQ_A $A $B" "fb $REQ_B $B $A"; do
  read -r id request version foreign <<< "$pair"
  [ "$(grep -c "^\[FEATURE-ENVELOPE v1\] id=$(jq -r .request_id "$request"):.* feature=$id " <<< "$OUT")" = 1 ] || fail "R2 알림: 피처 $id 의 결과가 정확히 한 번 나오지 않음: $OUT"
  section="$(awk -v id="feature=$id " '/^\[FEATURE-ENVELOPE v1\]/ { on = index($0, id) } on' <<< "$OUT")"
  grep -qF "$version/references/" <<< "$section" && ! grep -qF "$foreign/references/" <<< "$section" || fail "R2 알림: 피처 $id 의 안내가 자기 버전의 문서가 아님: $section"
done
! grep -q 'feature=fc ' <<< "$OUT" || fail "R2 알림: 다른 저장소의 결과가 섞임"
fire "$PROJ" "$HOOKS/feature_continuation_notice.sh" "$prompt"; [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "R2 알림: 이미 보여 준 결과를 다시 냄: $OUT"
# 러너를 다시 실행하면 위 결과는 처리된 것이 되므로 알림 뒤에 본다
for pair in "fa $A" "fb $B"; do
  id="${pair% *}"; version="${pair#* }"
  : > "$TMP/noise"; for n in 1 2 3 4 5 6 7 8; do cat "$TMP/run-$id.log" >> "$TMP/noise"; done
  run_feature "$PROJ" "$id" "$version"; [ "$RC" = 3 ] || fail "R2 러너 출력($id): 문서 대기로 끝나지 않음(rc $RC)"
  { grep -v 'FEATURE-RESULT v1\]' "$TMP/noise"; cat "$TMP/run-$id.log"; } > "$TMP/stdout"
  jq -n --rawfile o "$TMP/stdout" --arg c "cd $PROJ && bash $version/scripts/feature-run.sh --feature $id" '{hook_event_name: "PostToolUse", session_id: "sess-main", tool_name: "Bash", tool_use_id: "toolu_out", duration_ms: 60000,
    tool_input: {command: $c}, tool_response: {stdout: $o, stderr: "", interrupted: false, isImage: false}}' > "$TMP/bash.json"
  fire "$PROJ" .claude/skills/feature/scripts/hooks/tool-output.sh "$(cat "$TMP/bash.json")"
  handled_by "R2 러너 출력($id)" "$version"
  jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<< "$OUT" | grep -q '^\[원문\] ' || fail "R2 러너 출력($id): 줄인 표현이 나오지 않음: $OUT $(tail -1 "$(tree_of "$PROJ" "$id")/.agent-work/tool-output.jsonl")"
done
# 피처 miss 는 아래 M1 이 쓴다 — 여기서는 다른 세션의 것으로 둔다
only_two() { # 세션 sess-two 를 fa·fb 에만 결속한다
  local id
  for id in fa fb; do jq -nc '{session_id: "sess-two", claude_pid: null, kind: "run", continuation_parent_request_id: null, started_at: "2026-01-01T00:00:00Z"}' >> "$(tree_of "$PROJ" "$id")/.agent-work/parent-sessions.jsonl"; done
}
only_two
compact='{"hook_event_name":"SessionStart","source":"compact","session_id":"sess-two"}'; precompact='{"hook_event_name":"PreCompact","trigger":"auto","session_id":"sess-two"}'
before="$(digest "$W")"
fire "$PROJ" "$HOOKS/compact_recovery.sh" "$compact"; handled_by "R2 압축 복구" "$A" "$B"
for pair in "fa $A" "fb $B"; do
  id="${pair% *}"; version="${pair#* }"
  [ "$(grep -c "^- feature $id · worktree $(tree_of "$PROJ" "$id") " <<< "$OUT")" = 1 ] && grep -qF "bash $version/scripts/feature-run.sh" <<< "$OUT" && grep -qF "1. $version/SKILL.md 를 다시 읽는다." <<< "$OUT" || fail "R2 압축 복구: 피처 $id 가 자기 버전의 명령·문서로 나오지 않음: $OUT"
done
[ "$(grep -c '진행 중 피처가 2개다 — 어느 피처를 이어 갈지 사용자에게 확인하기 전에는' <<< "$OUT")" = 2 ] && ! grep -qE '^  다음 허용 행동:|FEATURE-NATIVE-DISPATCH' <<< "$OUT" || fail "R2 압축 복구: 두 버전에 결속된 세션에 사용자 확인 없이 행동을 줌: $OUT"
fire "$PROJ" .claude/skills/feature/scripts/hooks/precompact.sh "$precompact"; handled_by "R2 PreCompact" "$A" "$B"
[ "$(grep -c '^- feature=f[ab] ' <<< "$OUT")" = 2 ] || fail "R2 PreCompact: 두 피처의 상태 줄이 하나씩이 아님: $OUT"
fire "$PROJ" "$HOOKS/compact_recovery.sh" "$(jq -c '.session_id = "sess-one"' <<< "$compact")"; [ -z "$OUT" ] && [ "$RC" = 0 ] || fail "R2: 결속된 피처가 없는 세션에 출력이 있음: $OUT"
[ "$(digest "$W")" = "$before" ] || fail "R2: 복구·요약 훅이 무언가를 씀"
# WORK_DIR 을 바꾼 프로젝트 — 설정의 값으로 세션 결속을 찾고, 설정을 읽지 않는 복구 스크립트에도 그 값을 준다
config_fixture_set "$OTHER/.claude/feature/config.sh" WORK_DIR .state && echo ".state/" >> "$OTHER/.gitignore"
run_feature "$OTHER" fw "$A"; [ "$RC" = 3 ] && [ -f "$(tree_of "$OTHER" fw)/.state/run-state.json" ] || fail "R2(WORK_DIR): 피처 준비 실패(rc $RC)"
jq -nc '{session_id: "sess-work", claude_pid: null, kind: "run", continuation_parent_request_id: null, started_at: "2026-01-01T00:00:00Z"}' >> "$(tree_of "$OTHER" fw)/.state/parent-sessions.jsonl"
fire "$OTHER" "$HOOKS/compact_recovery.sh" "$(jq -c '.session_id = "sess-work"' <<< "$compact")"; handled_by "R2(WORK_DIR)" "$A"
grep -q '^- feature fw ' <<< "$OUT" || fail "R2(WORK_DIR): 바뀐 WORK_DIR 의 피처가 나오지 않음: $OUT"
pass "R2: 알림·러너 출력·압축 복구·PreCompact 는 버전마다 자기 피처만 내고, 두 버전에 결속된 세션에는 사용자 확인 문구만 준다"

# ===== N1 =====
before="$(digest "$W")"
ordinary() { # label hook payload
  fire "$PROJ" "$2" "$3"
  [ "$RC" = 0 ] && [ -z "$OUT$ERR" ] || fail "N1($1): 출력이나 종료 코드가 있음(rc $RC): $OUT$ERR"
  handled_by "N1($1)"
}
ordinary_agent() { # label payload — Agent·SendMessage 이벤트는 두 훅에 온다
  ordinary "$1" "$AGENT" "$2"; ordinary "$1, 깨우기" "$WAKE" "$2"
}
ordinary_agent "일반 Agent 호출" '{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_use_id":"t","session_id":"s","tool_input":{"subagent_type":"Explore","prompt":"본문 안의 FEATURE-NATIVE-DISPATCH /x/native-agent/requests/native-1.json"}}'
ordinary_agent "둘째 줄의 요청 줄" "$(jq -nc --arg p "설명"$'\n'"FEATURE-NATIVE-DISPATCH $REQ_M" '{hook_event_name: "PreToolUse", tool_name: "Agent", tool_input: {subagent_type: "general-purpose", prompt: $p}}')"
ordinary_agent "일반 Agent 완료" '{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_use_id":"t","session_id":"s","tool_input":{"subagent_type":"Explore","prompt":"p"},"tool_response":{"status":"async_launched","agentId":"a"}}'
ordinary_agent "SendMessage" '{"hook_event_name":"PreToolUse","tool_name":"SendMessage","tool_input":{"to":"x","message":"계속해"}}'
ordinary_agent "구조화된 SendMessage" '{"hook_event_name":"PostToolUse","tool_name":"SendMessage","tool_input":{"to":"x","message":{"type":"shutdown"}},"tool_response":{"success":true}}'
ordinary "다른 subagent 종료" "$AGENT" "$(stop_payload tu-a Explore)"
ordinary "이름만 비슷한 subagent 종료" "$AGENT" "$(stop_payload tu-a feature-worker-custom)"
ordinary "다른 subagent 의 보고" "$AGENT" "$(handback_payload tu-a general-purpose "평문 보고")"
ordinary "디자이너의 평문 보고" "$AGENT" "$(handback_payload tu-a feature-designer "평문 보고")"
ordinary "깨진 입력" "$AGENT" 'not json'
TOOL_OUTPUT=.claude/skills/feature/scripts/hooks/tool-output.sh
bash_payload() { jq -nc --arg o "$1" '{hook_event_name: "PostToolUse", tool_name: "Bash", tool_input: {command: "cat log"}, tool_response: {stdout: $o, stderr: "", interrupted: false, isImage: false}}'; }
ordinary "Bash 출력" "$TOOL_OUTPUT" "$(bash_payload "평범한 출력")"
ordinary "다른 곳의 결과 블록" "$TOOL_OUTPUT" "$(bash_payload "[FEATURE-RESULT v1] exit=0 status=DONE reason=-"$'\n'"  worktree: /no/such/tree"$'\n'"[/FEATURE-RESULT v1]")"
ordinary "결과 블록 둘" "$TOOL_OUTPUT" "$(jq -c '.tool_response.stdout += ("\n" + .tool_response.stdout)' "$TMP/bash.json")"
ordinary "세션 시작" "$HOOKS/compact_recovery.sh" "$(jq -c '.source = "startup"' <<< "$compact")"
fire "$PROJ" "$HOOKS/compact_recovery.sh" "$compact" FEATURE_ROLE_CHILD=1; [ "$RC" = 0 ] && [ -z "$OUT$ERR" ] || fail "N1(child 압축): 출력이 있음"; handled_by "N1(child 압축)"
git init -q "$W/plain"; before="$(digest "$W")"
fire "$W/plain" "../proj/$HOOKS/feature_continuation_notice.sh" "$prompt"; [ "$RC" = 0 ] && [ -z "$OUT$ERR" ] || fail "N1(색인 없는 프로젝트의 입력): 출력이 있음"; handled_by "N1(색인 없는 프로젝트의 입력)"
[ "$(digest "$W")" = "$before" ] || fail "N1: 평범한 이벤트가 무언가를 씀"
pass "N1: 평범한 이벤트는 무출력·exit 0 이고 어느 버전의 훅도 시작하지 않는다"

# ===== D1 =====
for name in feature-worker "$(type_of "$REQ_A")"; do
  fire "$PROJ" "$AGENT" "$(jq -nc --arg t "$name" '{hook_event_name: "PreToolUse", tool_name: "Agent", tool_use_id: "t", session_id: "sess-main", tool_input: {subagent_type: $t, prompt: "직접 시킨 일"}}')"
  handled_by "D1 직접 호출($name)" "$B"; [ "$(decision)" = deny ] && grep -q 'feature-run.sh 가 발행한 요청' <<< "$OUT" || fail "D1: 요청 없는 $name 호출을 거부하지 않음: $OUT"
done
fire "$PROJ" "$AGENT" "$(handback_payload tu-none "$(type_of "$REQ_A")" '{"broken":')"
handled_by "D1 인계 줄 없는 보고" "$B"; [ "$(decision)" = deny ] || fail "D1: 전사가 없는 깨진 보고를 거부하지 않음: $OUT"
pass "D1: 요청 없는 feature 역할 호출과 인계 줄이 없는 보고는 기본 버전이 판정한다"

# ===== M1 =====
TREE_M="$(tree_of "$PROJ" miss)"; ND_M="$TREE_M/.agent-work/native-agent"; prepared="$(shasum -a 256 < "$REQ_M")"; trace="$ND_M/hook-trace.jsonl"
lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
denied() { # label project payload reason-regex
  fire "$2" "$AGENT" "$3"; handled_by "M1($1)"
  [ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -qE "$4" <<< "$OUT" && grep -q 'PREPARED 그대로다' <<< "$OUT" || fail "M1($1): 사유와 함께 거부하지 않음(rc $RC): $OUT"
  [ "$(shasum -a 256 < "$REQ_M")" = "$prepared" ] || fail "M1($1): 요청이 바뀜"
}
reported() { # label hook payload message-filter — 메시지 하나와 흔적 한 줄, 버전 훅 실행 없음
  local count; count="$(lines "$trace")"
  fire "$PROJ" "$2" "$3"; handled_by "M1($1)"
  [ "$RC" = 0 ] && [ "$(jq -r "$4" <<< "$OUT" 2>/dev/null | grep -c 'RUNTIME_VERSION_MISSING')" = 1 ] || fail "M1($1): 메시지가 하나가 아님(rc $RC): $OUT$ERR"
  [ "$(lines "$trace")" = $((count + 1)) ] && tail -1 "$trace" | jq -e --arg r "$REQ_M" --arg h "${2##*/}" '.reason == "RUNTIME_UNRESOLVED" and .request == $r and .detail.hook == $h' > /dev/null || fail "M1($1): 흔적 한 줄이 남지 않음: $(tail -1 "$trace")"
  [ "$(shasum -a 256 < "$REQ_M")" = "$prepared" ] || fail "M1($1): 요청이 바뀜"
}
write_transcript tu-m "$REQ_M"
chmod u+w "$A/release-manifest.json"; cp "$A/release-manifest.json" "$TMP/manifest.good"; echo ' ' >> "$A/release-manifest.json"
denied "다른 manifest" "$PROJ" "$(call_payload PreToolUse "$REQ_M" tu-m)" "RUNTIME_VERSION_INVALID: manifest"
cat "$TMP/manifest.good" > "$A/release-manifest.json"; chmod 444 "$A/release-manifest.json"
hook="$A/hooks/feature_native_agent.sh"; cat "$hook" > "$TMP/hook.good"; chmod u+w "$hook"; echo "touch '$TMP/tampered-ran'" >> "$hook"; chmod 555 "$hook"
denied "바뀐 훅 파일" "$PROJ" "$(call_payload PreToolUse "$REQ_M" tu-m)" "RUNTIME_VERSION_INVALID: sha256: hooks/feature_native_agent.sh"
[ ! -e "$TMP/tampered-ran" ] || fail "M1: 바뀐 훅 파일이 실행됨"
chmod u+w "$hook"; cat "$TMP/hook.good" > "$hook"; chmod 555 "$hook"
for bad in "/no/native-agent/requests/native-x.json" "../requests/x.json"; do denied "없는 요청 $bad" "$PROJ" "$(call_payload PreToolUse "$REQ_M" tu-m | jq -c --arg p "FEATURE-NATIVE-DISPATCH $bad" '.tool_input.prompt = $p')" "요청 파일이 없거나 읽을 수 없다"; done
binding="$TREE_M/.agent-work/runtime.json"; mv "$binding" "$TMP/binding.moved"
denied "결속이 사라진 피처" "$PROJ" "$(call_payload PreToolUse "$REQ_M" tu-m)" "RUNTIME_BINDING_MISSING"
mv "$TMP/binding.moved" "$binding"
stop_watchers   # A 를 치우면 A 의 감시자도 할 일이 없다
n=0; while kill -0 "$(jq -r .supervisor.pid "$(record_of "$REQ_M")")" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
jq '.supervisor.heartbeat_epoch = 0' "$(record_of "$REQ_M")" > "$TMP/record" && cat "$TMP/record" > "$(record_of "$REQ_M")"
chmod u+w "$A" && mv "$A" "$TMP/version-a" || fail "M1: 버전을 옮기지 못함"
denied "없는 버전" "$PROJ" "$(call_payload PreToolUse "$REQ_M" tu-m)" "RUNTIME_VERSION_MISSING"
reported "호출 뒤" "$AGENT" "$(call_payload PostToolUse "$REQ_M" tu-m)" .systemMessage
count="$(lines "$trace")"; fire "$PROJ" "$WAKE" "$(call_payload PostToolUse "$REQ_M" tu-m)"
[ "$RC" = 0 ] && [ -z "$OUT$ERR" ] && [ "$(lines "$trace")" = $((count + 1)) ] || fail "M1(깨우기): 같은 이벤트의 문제를 두 번 알렸거나 흔적이 없음(rc $RC): $OUT$ERR"
reported "종료" "$AGENT" "$(stop_payload tu-m "$(type_of "$REQ_M")")" .systemMessage
reported "보고" "$AGENT" "$(handback_payload tu-m "$(type_of "$REQ_M")" '{"broken":')" .systemMessage
[ -z "$(decision)" ] || fail "M1(보고): 검사할 버전이 없는 보고를 거부해 Agent 를 붙잡음"
fire "$PROJ" "$HOOKS/feature_continuation_notice.sh" "$prompt"; [ "$(grep -cF "$VA" <<< "$OUT")" -ge 1 ] && grep -q 'RUNTIME_VERSION_MISSING' <<< "$OUT" || fail "M1(알림): 없는 버전의 기록을 알리지 않음: $OUT"
handled_by "M1(알림)" "$B"
fire "$PROJ" "$HOOKS/feature_continuation_notice.sh" "$prompt"; [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "M1(알림): 같은 문제를 입력마다 되풀이함: $OUT"
fire "$PROJ" "$HOOKS/compact_recovery.sh" "$compact"; handled_by "M1(압축 복구)" "$B"
grep -q 'RUNTIME_VERSION_MISSING' <<< "$OUT" && grep -q '^- feature fb ' <<< "$OUT" && grep -q '진행 중 피처가 2개다' <<< "$OUT" || fail "M1(압축 복구): 없는 버전을 알리고 남은 버전의 피처를 내지 않음: $OUT"
mv "$TMP/version-a" "$A" && chmod u-w "$A" || fail "M1: 버전을 되돌리지 못함"
# 알림은 기록의 runtime_id 로 나눈다 — 피처의 결속을 읽을 수 없어도 그 버전이 자기 기록을 처리한다
for id in fa miss; do mv "$(tree_of "$PROJ" "$id")/.agent-work/runtime.json" "$TMP/runtime-$id.json"; done
fire "$PROJ" "$HOOKS/feature_continuation_notice.sh" "$prompt"
[ "$RC" = 0 ] && grep -qF "$A/hooks/feature_continuation_notice.sh|$A/hooks/feature_continuation_notice.sh" "$MARKS_FILE" && ! grep -q 'RUNTIME_BINDING_MISSING' <<< "$OUT$ERR" || fail "M1(알림): 기록의 runtime_id 로 A 를 고르지 않음(rc $RC): $OUT$ERR"
for id in fa miss; do mv "$TMP/runtime-$id.json" "$(tree_of "$PROJ" "$id")/.agent-work/runtime.json"; done
dispatch "$PROJ" "$REQ_M" "$A" tu-m "되돌린 버전"
pass "M1: 버전을 정하지 못하면 dispatch 는 거부되고 요청은 그대로, 그 밖에는 흔적 한 줄과 메시지 하나이며 다른 버전의 피처는 계속 처리된다"

# ===== S1 =====
start_request "$PROJ" away "$B"; REQ_W="$(request_of "$PROJ" away)"; prepared="$(shasum -a 256 < "$REQ_W")"
mkdir -p "$TMP/nojq" "$TMP/empty-store/bin" && ln -s "$(command -v bash)" "$TMP/nojq/bash" && ln -s "$(command -v cat)" "$TMP/nojq/cat" && cp "$LAUNCHER" "$TMP/empty-store/bin/"
for variant in "FEATURE_SKILL_HOME=$TMP/no-store" "FEATURE_SKILL_HOME=$TMP/empty-store" "FEATURE_SKILL_HOME=$TMP/no-store PATH=$TMP/nojq"; do
  # shellcheck disable=SC2086 # NAME=값 목록을 인자로 나눈다
  fire "$PROJ" "$AGENT" "$(call_payload PreToolUse "$REQ_W" tu-w)" $variant
  [ "$RC" = 0 ] && [ "$(decision)" = deny ] && [ "$(shasum -a 256 < "$REQ_W")" = "$prepared" ] || fail "S1($variant): dispatch 를 거부하지 않았거나 요청이 바뀜(rc $RC): $OUT$ERR"
  for event in "$AGENT|$(call_payload PostToolUse "$REQ_W" tu-w | jq -c .)" "$WAKE|$(call_payload PostToolUse "$REQ_W" tu-w | jq -c .)" "$AGENT|$(stop_payload tu-a "$(type_of "$REQ_A")" | jq -c .)" \
    "$AGENT|$(jq -nc --arg p "\"prompt\":\"FEATURE-NATIVE-DISPATCH /x 를 설명해 줘" '{hook_event_name: "PreToolUse", tool_name: "Agent", tool_input: {subagent_type: "Explore", prompt: $p}}')" \
    "$HOOKS/feature_continuation_notice.sh|$prompt" "$HOOKS/compact_recovery.sh|$compact" "$TOOL_OUTPUT|$(jq -c . "$TMP/bash.json")"; do
    # shellcheck disable=SC2086
    fire "$PROJ" "${event%%|*}" "${event#*|}" $variant
    [ "$RC" = 0 ] && [ -z "$OUT$ERR" ] || fail "S1($variant): ${event%%|*} 가 조용하지 않음(rc $RC): $OUT$ERR"
  done
done
# 기본 버전의 관리 명령이 판정 없이 실패해도(모듈이 없다·jq 가 없다) dispatch 는 거부한다. 피처 요청이 아닌 이벤트는 그 실패를 그대로 돌려줄 뿐 막지 않는다
mkdir -p "$TMP/broken-store/bin" "$TMP/broken-store/versions/broken/scripts" "$TMP/tools" && cp "$LAUNCHER" "$TMP/broken-store/bin/" \
  && cp "$B/scripts/feature-skill.sh" "$TMP/broken-store/versions/broken/scripts/" && ln -s versions/broken "$TMP/broken-store/current" || fail "F1: 준비 실패"
for tool in bash cat readlink dirname basename mktemp rm sed awk grep tr head tail cut date ps uname env sort wc ls mkdir mv chmod cp sha256sum shasum; do
  ! command -v "$tool" >/dev/null 2>&1 || ln -s "$(command -v "$tool")" "$TMP/tools/$tool"
done
for variant in "관리 모듈을 읽지 못했다|FEATURE_SKILL_HOME=$TMP/broken-store" "jq 가 없어|PATH=$TMP/tools"; do
  # shellcheck disable=SC2086 # NAME=값 목록을 인자로 나눈다
  fire "$PROJ" "$AGENT" "$(call_payload PreToolUse "$REQ_W" tu-w)" ${variant#*|}
  [ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -q '판정 없이 실패했다' <<< "$OUT" && grep -qF "${variant%%|*}" <<< "$ERR" && [ "$(shasum -a 256 < "$REQ_W")" = "$prepared" ] \
    || fail "F1(${variant%%|*}): 실패한 관리 명령 뒤에 dispatch 를 거부하지 않았거나 요청이 바뀜(rc $RC): $OUT$ERR"
  # shellcheck disable=SC2086
  fire "$PROJ" "$AGENT" "$(call_payload PostToolUse "$REQ_W" tu-w)" ${variant#*|}
  [ "$RC" = 1 ] && [ -z "$(decision)" ] && grep -qF "${variant%%|*}" <<< "$ERR" || fail "F1(${variant%%|*}): 피처 요청이 아닌 이벤트의 실패를 그대로 돌려주지 않음(rc $RC): $OUT$ERR"
done
# 관리 명령이 판정 없이 exit 0 으로 끝나거나(입력 저장 실패 등) 이벤트를 JSON 으로 읽지 못해도 dispatch 는 거부한다
mkdir -p "$TMP/silent-store/bin" "$TMP/silent-store/versions/silent/scripts" && cp "$LAUNCHER" "$TMP/silent-store/bin/" && ln -s versions/silent "$TMP/silent-store/current" \
  && printf '#!/usr/bin/env bash\ncat > /dev/null\necho "simulated input capture failure" >&2\nexit 0\n' > "$TMP/silent-store/versions/silent/scripts/feature-skill.sh" || fail "F1: 준비 실패"
fire "$PROJ" "$AGENT" "$(call_payload PreToolUse "$REQ_W" tu-w)" "FEATURE_SKILL_HOME=$TMP/silent-store"
[ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -q '판정을 내지 않았다' <<< "$OUT" && [ "$(shasum -a 256 < "$REQ_W")" = "$prepared" ] || fail "F1(판정 없는 exit 0): dispatch 를 거부하지 않음(rc $RC): $OUT$ERR"
# 판정 문자열이 있어도 JSON 하나가 아니거나, deny·allow 가 아니거나, allow 가 이 호출의 dispatch 필드에 본문을 넣은 입력이 아니면 판정이 아니다
event_w="$(call_payload PreToolUse "$REQ_W" tu-w)"
allow_of() { jq -c '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "allow", updatedInput: (.tool_input | '"$1"')}}' <<< "$event_w"; } # 이벤트의 tool_input 에 적용할 jq 식
allow_body="$(allow_of '.prompt = "BODY"')"
for variant in "잘린 allow|${allow_body%???}" \
  "모양이 다른 JSON|{\"permissionDecision\":\"allow\"}" "updatedInput 없는 allow|{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\"}}" \
  "표식 그대로인 allow|$(allow_of '.')" "JSON 두 개|$allow_body$allow_body" \
  "updatedInput 없는 ask|{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\"}}" \
  "빈 본문 allow|$(allow_of '.prompt = "  "')" "prompt 대신 message 인 allow|$(allow_of '.message = "BODY"')" \
  "다른 입력을 바꾼 allow|$(allow_of '.prompt = "BODY" | .subagent_type = "general-purpose"')"; do
  printf '#!/usr/bin/env bash\ncat > /dev/null\nprintf %%s %q\n' "${variant#*|}" > "$TMP/silent-store/versions/silent/scripts/feature-skill.sh"
  fire "$PROJ" "$AGENT" "$(call_payload PreToolUse "$REQ_W" tu-w)" "FEATURE_SKILL_HOME=$TMP/silent-store"
  [ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -q '판정을 내지 않았다' <<< "$OUT" && [ "$(shasum -a 256 < "$REQ_W")" = "$prepared" ] || fail "F1(${variant%%|*}): dispatch 를 거부하지 않음(rc $RC): $OUT$ERR"
done
printf '#!/usr/bin/env bash\ncat > /dev/null\nprintf %%s %q\n' "$allow_body" > "$TMP/silent-store/versions/silent/scripts/feature-skill.sh"
fire "$PROJ" "$AGENT" "$(call_payload PreToolUse "$REQ_W" tu-w)" "FEATURE_SKILL_HOME=$TMP/silent-store"
[ "$RC" = 0 ] && [ "$OUT" = "$allow_body" ] || fail "F1(올바른 allow): 판정을 그대로 돌려주지 않음(rc $RC): $OUT$ERR"
RC=0; (cd "$PROJ" && env CLAUDE_PROJECT_DIR="$PROJ" "$PROJ/$AGENT" < /) > "$TMP/hook.out" 2> "$TMP/hook.err" || RC=$?; OUT="$(cat "$TMP/hook.out")"
[ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -q '입력을 읽지 못했다' <<< "$OUT" || fail "F1(입력 읽기 실패): 막지 않음(rc $RC): $OUT$(cat "$TMP/hook.err")"
fire "$PROJ" "$AGENT" "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Agent\",\"tool_input\":{\"prompt\":\"FEATURE-NATIVE-DISPATCH $REQ_W\"}"
[ "$RC" = 0 ] && [ "$(decision)" = deny ] && grep -q '판정을 내지 않았다' <<< "$OUT" && [ "$(shasum -a 256 < "$REQ_W")" = "$prepared" ] || fail "F1(깨진 이벤트): dispatch 를 거부하지 않음(rc $RC): $OUT$ERR"
for hook in $SHARED_LAYOUT_DELEGATED; do cmp -s "$PROJ/$hook" "$B/templates/project/delegator.sh" && [ -x "$PROJ/$hook" ] || fail "S1: 위임 파일이 여섯 이름에 똑같지 않음: $hook"; done
[ "$(cd "$PROJ" && shasum -a 256 $SHARED_LAYOUT_DELEGATED .claude/settings.json)" = "$delegators_before" ] || fail "S1: 위임 파일이나 훅 등록이 바뀜"
stop_watchers
[ "$(cd "$A" && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort | shasum -a 256)" = "$(cd "$A" && jq -r '.files[] | "\(.sha256)  ./\(.path)"' release-manifest.json | { cat; printf '%s  ./release-manifest.json\n' "$(shasum -a 256 < release-manifest.json | awk '{print $1}')"; } | LC_ALL=C sort | shasum -a 256)" ] || fail "S1: 버전 A 의 파일이 바뀜"
[ ! -s "$CALLS" ] || fail "모델 CLI 가 불렸다: $(cat "$CALLS")"
pass "S1·F1: 저장소나 기본 버전이 없거나 관리 명령이 판정 없이 실패하면 dispatch 만 거부하고, 나머지는 조용하거나 그 실패를 그대로 돌려준다 — 위임 파일·등록·버전은 그대로다"
echo "smoke-hook-delegation: 모두 통과"
