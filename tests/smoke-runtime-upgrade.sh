#!/usr/bin/env bash
# =============================================================
# 스모크: JS 런타임 시절의 피처·호출 기록이 Rust 런타임으로 올린 뒤 그대로의 의미로 이어진다 (모델 호출 0회 — 가짜 App Server, 훅 입력·Agent 전사 fixture)
# 파일 경로: tests/smoke-runtime-upgrade.sh
# 사용법: bash tests/run-smokes.sh smoke-runtime-upgrade   (Rust 런타임은 run-smokes 가 한 번 빌드·스테이징한다)
#
# "JS 시절"은 스킬 사본의 bin/ 의 feature-contract·feature-codex-app-server 를 고정된 기준 JS(tests/reference-js/e596faf, node 로 실행)로 넘기는 wrapper 로 바꾸고(feature-watch 는 스테이징된 것 그대로다)
#   (--runtime-info 만 진짜 실행 파일 값 — 실행 파일 검증은 통과한다) 런타임 계약 표식을 이전 값(4)으로 둔 설치다. 계약 처리·App Server 호출 기록·
#   합의/unit 체크포인트·native 요청은 그 설치가 쓴다. "업그레이드"는 bin/ 을 스테이징된 Rust 런타임으로, 표식을 지금 값으로 되돌리는 것이다.
# 사례:
#   U1. 종단 피처 — JS 시절에 검증자×2·워커 unit 2개·리뷰어 R1 까지 끝나고 native 수정자 요청이 발행·캡처된 피처를 Rust 로 재실행:
#       합의·unit·리뷰 체크포인트를 다시 돌리지 않고(Codex turn 0회 추가), 업그레이드 전 요청은 NATIVE_STALE_REQUEST 로 멈추며 요청의 지문은 다시 쓰지 않는다.
#       그 요청을 버린 뒤 새 런타임이 버전 1 계약 위에 발행한 요청은 재실행에도 이어지고 결과를 수용해 DONE 으로 끝난다.
#   U2. 호출 기록 — JS 런타임이 남긴 ACCEPTED(세션 원장 NEW)·CONSUMED(수용 중단: 스테이징 원장)·UNKNOWN·RUNNING·SEND_UNCONFIRMED·RESULT_READY·PREPARED 기록과
#       JS 시절 사전 검사 캐시를 Rust 로: ACCEPTED 는 같은 thread 로 재개(RESUME), 수용 중단은 확정, 불명 셋은 CODEX_TURN_UNCERTAIN(재전송 0),
#       RESULT_READY 는 새 turn 없이 결과 사용, PREPARED 는 진행, reconcile 은 JS 가 쓴 불명 기록을 turn/start 없이 복구, 캐시는 다시 만든다.
#   U3. 중단된 계약 수용 — JS 시절에 정본을 쓴 뒤 끊긴 수용 marker(contract-state.json pending)를 Rust 러너가 정본 바이트 그대로 완료한다.
# =============================================================
set -u
export FEATURE_NATIVE_CONTINUATION=manual   # 이 파일은 결과 뒤 재실행을 직접 몬다 — 자동 재개 감시자(native-continuation.sh)는 tests/smoke-native-continuation.sh 가 본다
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
REF_DIR="$PROJECT_SRC/tests/reference-js/e596faf"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-runtime-upgrade-XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/run.log" ] || tail -30 "$TMP/run.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
command -v node >/dev/null 2>&1 || fail "node 가 없다 — JS 시절 상태는 기준 JS 를 node 로 돌려 만든다(운영 경로는 node 를 쓰지 않는다)"
reference_js_verify "$REF_DIR" || fail "기준 JS 사본이 SHA256SUMS·e596faf git blob 과 맞지 않는다"
unset CODEX_APP_GUARD_REVIEWED_SHA256 CLAUDE_PID CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL NTFY_TOPIC WORKER_SESSION_ROTATE_INPUT_TOKENS FAKE_SCENARIO FAKE_APP_EDIT_CMD
export CLAUDE_CODE_SESSION_ID="sess-main" FEATURE_LIVE_TEE=1
CUR_VERSION="$(grep -E '^FEATURE_RUNTIME_CONTRACT_VERSION=' "$SKILL_SRC/scripts/lib/runtime.sh" | cut -d= -f2)"
OLD_VERSION=$((CUR_VERSION - 1))

# ---- 설치 세대 전환(스킬 사본 하나): js_era / rust_era
js_era() { # skill-dir
  local skill="$1" name ref
  for name in feature-contract feature-codex-app-server; do
    case "$name" in feature-contract) ref="$REF_DIR/scripts/feature-contract.mjs";; *) ref="$REF_DIR/scripts/codex-app-server.mjs";; esac
    { printf '#!/usr/bin/env bash\n'; printf '[ "${1:-}" != --runtime-info ] || exec %q --runtime-info\n' "$FEATURE_SMOKE_RUNTIME_DIR/$name"; printf 'echo %q >> %q\n' "$name" "$TMP/js-calls"; printf 'exec node %q "$@"\n' "$ref"; } > "$skill/bin/$name"
    chmod +x "$skill/bin/$name"
  done
  jq --arg a "$(shasum -a 256 < "$skill/bin/feature-contract" | cut -d' ' -f1)" --argjson an "$(wc -c < "$skill/bin/feature-contract" | tr -d ' ')" \
     --arg b "$(shasum -a 256 < "$skill/bin/feature-codex-app-server" | cut -d' ' -f1)" --argjson bn "$(wc -c < "$skill/bin/feature-codex-app-server" | tr -d ' ')" \
    '.binaries["feature-contract"] = {sha256:$a, size:$an} | .binaries["feature-codex-app-server"] = {sha256:$b, size:$bn}' \
    "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json" > "$skill/bin/runtime-manifest.json" || fail "JS 시절 manifest 작성 실패"
  sed -i.bak "s/^FEATURE_RUNTIME_CONTRACT_VERSION=.*/FEATURE_RUNTIME_CONTRACT_VERSION=$OLD_VERSION/" "$skill/scripts/lib/runtime.sh" && rm -f "$skill/scripts/lib/runtime.sh.bak"
  sed -i.bak "s/^REQUIRED_RUNTIME_CONTRACT_VERSION=.*/REQUIRED_RUNTIME_CONTRACT_VERSION=$OLD_VERSION/" "$skill/scripts/feature-run.sh" && rm -f "$skill/scripts/feature-run.sh.bak"
}
rust_era() { # skill-dir
  runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$1/bin" || fail "런타임 복사 실패: $RUNTIME_ARTIFACT_DETAIL"
  cp "$SKILL_SRC/scripts/lib/runtime.sh" "$1/scripts/lib/runtime.sh" && cp "$SKILL_SRC/scripts/feature-run.sh" "$1/scripts/feature-run.sh" || fail "스크립트 복원 실패"
}

# ---- 가짜 CLI
mkdir -p "$TMP/bin" "$TMP/transcripts"
export CLI_LOG="$TMP/cli.log" MOCK_LOG="$TMP/calls.log"; : > "$CLI_LOG"; : > "$MOCK_LOG"
printf '%s\n' '#!/usr/bin/env bash' "echo \"claude \$*\" >> \"$CLI_LOG\"; exit 9" > "$TMP/bin/claude"
printf '#!/usr/bin/env bash\nexec node "%s" "$@"\n' "$PROJECT_SRC/tests/fake-codex-app-server.mjs" > "$TMP/bin/codex"
printf '%s\n' '#!/usr/bin/env bash' "echo full-test >> \"$MOCK_LOG\"" > "$TMP/bin/full-test"
printf '%s\n' '#!/usr/bin/env bash' "echo unit-test >> \"$MOCK_LOG\"" > "$TMP/bin/unit-test"
chmod +x "$TMP/bin/claude" "$TMP/bin/codex" "$TMP/bin/full-test" "$TMP/bin/unit-test"

new_repo() { # dir → 스킬 사본·훅·가드가 있는 git 저장소
  local repo="$1"
  mkdir -p "$repo/.claude/hooks" "$repo/.claude/skills"
  cp -R "$SKILL_SRC" "$repo/.claude/skills/feature" && config_fixture_reset "$repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
  runtime_artifact_copy "$FEATURE_SMOKE_RUNTIME_DIR" "$repo/.claude/skills/feature/bin" || fail "런타임 복사 실패: $RUNTIME_ARTIFACT_DETAIL"
  cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$repo/.claude/hooks/core_rules.md"
  cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$repo/.claude/hooks/" || fail "훅 복사 실패"
  mkdir -p "$repo/.codex/hooks" && cp "$PROJECT_SRC/.codex/hooks/worker_guard.sh" "$repo/.codex/hooks/worker_guard.sh"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"bash .codex/hooks/worker_guard.sh"}]}]}}\n' > "$repo/.codex/hooks.json"
}

# ================= U1. 종단 피처 =================
REPO="$TMP/repo"; new_repo "$REPO"
SKILL="$REPO/.claude/skills/feature"; CFG="$SKILL/config.sh"; LOADER="$SKILL/scripts/lib/bootstrap.sh"; HOOK="$REPO/.claude/hooks/feature_native_agent.sh"
V="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$SKILL/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
RV="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$SKILL/scripts/lib/runtime.sh" | cut -d= -f2 | cut -d' ' -f1)"
sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"$TMP/bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
  s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"claude-fable-5-2\"|; s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"gpt-6-astra\"|; s|^WORKER_MODEL=.*|WORKER_MODEL=\"gpt-6-luna\"|; \
  s|^REVIEWER_MODEL=.*|REVIEWER_MODEL=\"gpt-5.6-sol\"|; s|^FIXER_MODEL=.*|FIXER_MODEL=\"claude-sonnet-5-5\"|; s|^VALIDATOR_PROFILE=.*|VALIDATOR_PROFILE=\"none\"|" "$CFG" && rm -f "$CFG.bak"
export FAKE_LOG="$TMP/fake.log" FAKE_STATE="$TMP/state"; : > "$FAKE_LOG"; mkdir -p "$FAKE_STATE"
cd "$REPO" || exit 1
git init -q
printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore
mkdir -p src && printf 'line 1\nline 2\n' > src/a.txt && printf 'b 1\n' > src/b.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work/reviews
js_era "$SKILL"
source "$PROJECT_SRC/tests/contract-fixture.sh"
# 이전 런타임이 남긴 피처는 버전 1 계약이다. 기준 JS 는 새 check 옵션을 모르므로 첫 정본은 contract_fixture_accept 가 '이미 수용된 계약'으로 심는다
export CONTRACT_FIXTURE_SCHEMA_VERSION=1
FID=smoke-runtime-upgrade
printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
export CONTRACT_FEATURE_ID="$FID"
# JS 시절 수용: 초안 인코딩·정본 수용을 JS 시절 설치(기준 JS)로 한다
CONTRACT_FIXTURE_BIN="$SKILL/bin/feature-contract" contract_fixture_impl "$REPO" "$FID" "01-core:src/a.txt:$TMP/bin/unit-test" "02-more:src/b.txt:$TMP/bin/unit-test" \
  && contract_fixture_accept "$REPO" "$FID" 1 || fail "픽스처: JS 시절 계약 정본 수용 실패"
printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}' "$V" > "$FAKE_STATE/reply-1.txt"
cp "$FAKE_STATE/reply-1.txt" "$FAKE_STATE/reply-2.txt"
printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' > "$FAKE_STATE/reply-3.txt"
printf 'echo "worker line" >> src/a.txt\n' > "$FAKE_STATE/edit-3.sh"
cp "$FAKE_STATE/reply-3.txt" "$FAKE_STATE/reply-4.txt"
printf 'echo "worker line 2" >> src/b.txt\n' > "$FAKE_STATE/edit-4.sh"
printf '{"schema_version":%s,"verdict":"REQUEST_CHANGES","issues":[{"id":"R-01","action":"FIX_CODE","category":"CONTRACT_VIOLATION","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-001"],"code_refs":["src/a.txt:L1-L1"],"reachable_scenario":"","impact":"i","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"","options":[]}]}' "$RV" > "$FAKE_STATE/reply-5.txt"
printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}' "$RV" > "$FAKE_STATE/reply-6.txt"

RUN="$SKILL/scripts/feature-run.sh"
ND="$REPO/.agent-work/native-agent"
RC=0
run() { RC=0; bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?; }
req_file() { jq -r '.request_path' "$ND/pending.json"; }
req_get() { jq -r "$1" "$(req_file)"; }
turns() { grep -c '^rpc turn/start ' "$FAKE_LOG" || true; }
MAIN_TR="$TMP/transcripts/main-sess-main.jsonl"; : > "$MAIN_TR"
sim_agent() { # report-text   환경: SIM_SIDE(Agent 부작용 명령) — tests/smoke-codex-app-server-pipeline.sh 와 같은 훅 입력·전사 모양
  local req report="$1" out prompt aid tr model effort tu="toolu_sim_$RANDOM"
  req="$(req_file)"
  out="$(jq -n --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$tu" --arg tp "$MAIN_TR" \
    '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"Agent", tool_use_id:$tu, tool_input:{subagent_type:$t, description:"sim", prompt:$p}}' | "$HOOK")"
  [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || { echo "sim: dispatch 거부됨: $out" >&2; return 1; }
  prompt="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.updatedInput.prompt')"
  aid="agent$RANDOM$RANDOM"; tr="$TMP/transcripts/agent-$aid.jsonl"
  model="$(jq -r '.model' "$req")"; effort="$(jq -r '.effort' "$req")"
  jq -n --arg tu "$tu" --arg a "$aid" --arg m "$model" --argjson i "$(printf '%s' "$out" | jq -c '.hookSpecificOutput.updatedInput')" \
    '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:$i, tool_response:{isAsync:true, status:"async_launched", agentId:$a, resolvedModel:$m, canContinueAgent:true}}' | "$HOOK"
  [ -z "${SIM_SIDE:-}" ] || ( eval "$SIM_SIDE" )
  { jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", agentId:$a, sessionId:"sess-main", message:{role:"user", content:$p}}'
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg r "$report" --arg n "$RANDOM" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m-" + $a + "-" + $n), model:$m, stop_reason:"tool_use", usage:{input_tokens:5, cache_read_input_tokens:2000, cache_creation_input_tokens:0, output_tokens:70}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
  } >> "$tr"
  jq -n --arg a "$aid" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}

# JS 시절: 검증자×2 → 워커 unit 01·02 → 리뷰어 R1 → native 수정자 요청(exit 42), 수정자 Agent 가 결과를 낸 뒤 업그레이드한다
run
[ "$RC" = 42 ] && [ "$(req_get '.slot')" = "FIXER||impl-fix-a01-round-01" ] && [ "$(turns)" -eq 5 ] \
  || fail "U1: JS 시절 실행이 수정자 요청(exit 42)·Codex turn 5회에서 멈추지 않음 (rc $RC, turn $(turns))"
grep -qx feature-contract "$TMP/js-calls" && grep -qx feature-codex-app-server "$TMP/js-calls" && [ -f .agent-work/.session-feature-worker.codex-turn.json ] \
  || fail "U1: JS 시절 실행이 기준 JS 로 계약 명령·App Server 런타임을 돌리지 않음: $(sort "$TMP/js-calls" | uniq -c)"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; echo '{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"src/a.txt:L3\"}' >> .agent-work/reviews/impl-attempt-01/fixer-dispositions-round-01.jsonl" sim_agent "수정했다." \
  || fail "U1: JS 시절 수정자 dispatch 실패"
req="$(req_file)"; req_keep="$(jq -c '{skill_fingerprint, input_fingerprint, dispatch_sha256, prompt_sha256, request_id}' "$req")"
ckpt_keep="$(find .agent-work -maxdepth 3 \( -name '*.checkpoint.json' -o -name 'consensus-*.json' -o -name 'review-impl.json' \) -type f -exec shasum -a 256 {} + | LC_ALL=C sort)"
[ -n "$ckpt_keep" ] || fail "U1: 비교할 체크포인트 파일이 없다: $(find .agent-work -maxdepth 2 -name '*.json' | sort | head -30)"
js_before="$(wc -l < "$TMP/js-calls")"
contract_keep="$(shasum -a 256 .agent-work/feature-contract.json .agent-work/contract-state.json)"
# 업그레이드: Rust 런타임·지금 런타임 계약 표식
rust_era "$SKILL"
run
grep -q 'NATIVE_STALE_REQUEST' "$TMP/run.log" || fail "U1: 업그레이드 전 native 요청이 NATIVE_STALE_REQUEST 로 멈추지 않음 (rc $RC)"
[ "$(turns)" -eq 5 ] || fail "U1: 업그레이드 뒤 재실행이 검증자·워커·리뷰어 turn 을 다시 보냈다(turn $(turns)) — 합의·unit·리뷰 체크포인트가 재사용되지 않음"
[ "$(jq -c '{skill_fingerprint, input_fingerprint, dispatch_sha256, prompt_sha256, request_id}' "$req")" = "$req_keep" ] || fail "U1: 업그레이드 전 요청의 지문이 다시 쓰였다: $(jq -c '{skill_fingerprint, input_fingerprint}' "$req")"
[ "$(shasum -a 256 .agent-work/feature-contract.json .agent-work/contract-state.json)" = "$contract_keep" ] || fail "U1: 업그레이드 뒤 정본·contract-state 가 다시 쓰였다"
[ "$(find .agent-work -maxdepth 3 \( -name '*.checkpoint.json' -o -name 'consensus-*.json' -o -name 'review-impl.json' \) -type f -exec shasum -a 256 {} + | LC_ALL=C sort)" = "$ckpt_keep" ] \
  || fail "U1: 업그레이드 뒤 체크포인트 파일이 바뀌었다"
[ ! -s "$CLI_LOG" ] && ! grep -q '^EXEC ' "$FAKE_LOG" || fail "U1: claude CLI 또는 codex exec 가 불림"
[ "$(wc -l < "$TMP/js-calls")" = "$js_before" ] || fail "U1: 업그레이드 뒤에도 기준 JS 가 실행됨"
pass "U1: JS 시절 피처 — Rust 로 올린 뒤 합의·unit·리뷰 체크포인트 재사용(Codex turn 추가 0), 정본·state 불변, 업그레이드 전 native 요청은 NATIVE_STALE_REQUEST(요청 지문 불변)"

# 사용자가 수정자의 변경을 되돌리고 낡은 요청을 버린 뒤: 새 런타임이 버전 1 계약 위에 발행한 요청은 결과 없이 다시 실행해도 같은 요청이고, 결과가 오면 그대로 수용된다
sed '$d' src/a.txt > "$TMP/a.txt" && cp "$TMP/a.txt" src/a.txt
mv .agent-work/reviews/impl-attempt-01/fixer-dispositions-round-01.jsonl "$TMP/stale-dispositions.jsonl"
bash "$SKILL/scripts/native-agent-bridge.sh" discard "$(jq -r .request_id <<< "$req_keep")" > "$TMP/discard.log" 2>&1 || fail "U1: 낡은 요청 discard 실패: $(tail -5 "$TMP/discard.log")"
run; [ "$RC" = 42 ] || fail "U1: discard 뒤 새 수정자 요청(exit 42)이 아님 (rc $RC)"
new_id="$(req_get .request_id)"; run
[ "$RC" = 42 ] && [ "$(req_get .request_id)" = "$new_id" ] && [ "$(turns)" -eq 5 ] || fail "U1: 대기 중인 같은 런타임의 요청이 이어지지 않음 (rc $RC, $new_id → $(req_get .request_id), turn $(turns))"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; echo '{\"issue_id\":\"R-01\",\"disposition\":\"ACCEPT\",\"reason\":\"src/a.txt:L3\"}' >> .agent-work/reviews/impl-attempt-01/fixer-dispositions-round-01.jsonl" sim_agent "수정했다." \
  || fail "U1: 업그레이드 뒤 수정자 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(turns)" -eq 6 ] && [ "$(jq .schema_version .agent-work/feature-contract.json)" = 1 ] \
  || fail "U1: 버전 1 피처가 같은 런타임의 요청 결과를 수용하고 리뷰어 1회로 끝나지 않음 (rc $RC, turn $(turns))"
pass "U1: 버전 1 계약 위의 대기 요청 — 같은 런타임이 발행한 요청은 재실행에도 유지되고 결과 수용 뒤 리뷰어 turn 1회로 DONE, 계약은 버전 1 그대로"

# ================= U2. 호출 기록 =================
REPO2="$TMP/repo2"; new_repo "$REPO2"
SKILL2="$REPO2/.claude/skills/feature"; CFG2="$SKILL2/config.sh"; LOADER2="$SKILL2/scripts/lib/bootstrap.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
  s/^REVIEWER_CLI=.*/REVIEWER_CLI=\"codex\"/; s/^REVIEWER_MODEL=.*/REVIEWER_MODEL=\"gpt-5.6-sol\"/" "$CFG2" && rm -f "$CFG2.bak"
export FAKE_LOG="$TMP/fake2.log" FAKE_STATE="$TMP/state2"; : > "$FAKE_LOG"; mkdir -p "$FAKE_STATE"
REPLY='{"ok":true}'; printf '%s' "$REPLY" > "$FAKE_STATE/reply-default.txt"
cd "$REPO2" || exit 1
git init -q && printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore && mkdir -p src && echo base > src/u.txt && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work "$TMP/side"
SCHEMA2="$SKILL2/schemas/impl-review.schema.json"
ro_call() { ( set -e; source "$LOADER2"; run_readonly_json_role REVIEWER "$1" "smoke-$1" "$SCHEMA2" "$TMP/side/$1.json" prompt "" ); }
accept() { ( set -e; source "$LOADER2"; role_session_accept REVIEWER "$1" "smoke-accept" ); }
cli() { bash "$SKILL2/scripts/codex-app-server.sh" "$@"; }
rec() { printf '.agent-work/.session-%s.codex-turn.json' "$1"; }
state_of() { jq -r '.state' "$(rec "$1")"; }
set_state() { jq --arg s "$2" '.state = $s | .history += [{state:$s, at:"t"}]' "$(rec "$1")" > "$TMP/rec.tmp" && cp "$TMP/rec.tmp" "$(rec "$1")"; }

js_era "$SKILL2"
ro_call acc > "$TMP/u2.log" 2>&1 && accept acc >> "$TMP/u2.log" 2>&1 || fail "U2: JS 시절 ACCEPTED 준비 실패: $(tail -5 "$TMP/u2.log")"
acc_thread="$(jq -r .thread_id .agent-work/.session-acc.codex.json)"
ro_call cons > "$TMP/u2.log" 2>&1 && [ "$(state_of cons)" = CONSUMED ] && [ -f .agent-work/.session-cons.codex.json.new ] || fail "U2: JS 시절 수용 중단(CONSUMED + 스테이징 원장) 준비 실패"
for k in unk run snd rr; do
  FAKE_SCENARIO=crash_after_turn_started ro_call "$k" > "$TMP/u2.log" 2>&1 && fail "U2: JS 시절 $k — 서버가 죽었는데 호출이 성공함"
  [ "$(state_of "$k")" = UNKNOWN ] || fail "U2: JS 시절 $k 가 UNKNOWN 이 아님($(state_of "$k"))"
done
set_state run RUNNING; set_state snd SEND_UNCONFIRMED
[ "$(cli reconcile rr 2>/dev/null | jq -r .verdict)" = RECOVERED ] && [ "$(state_of rr)" = RESULT_READY ] || fail "U2: JS 시절 RESULT_READY 준비(JS reconcile) 실패"
FAKE_SCENARIO=init_error ro_call prep > "$TMP/u2.log" 2>&1; [ "$(state_of prep)" = FAILED_BEFORE_SEND ] && set_state prep PREPARED || fail "U2: JS 시절 PREPARED 준비 실패"
jq -n --arg b "$TMP/bin/codex" '{record_version:1, preflight_version:3, ok:true, codex_bin:$b, codex_version:"codex-cli 9.9.9-fake", node_version:"v22.0.0", opt_out_notifications:[],
  capabilities:{reconcile:true, token_usage:true, agents_policy_verify:true, hooks_list:true, compaction_notify:false}, agents_policy:null, checked_at:"t"}' > .agent-work/.codex-app-server-preflight.json
t0="$(turns)"

rust_era "$SKILL2"
ro_call acc > "$TMP/u2.log" 2>&1 || fail "U2: ACCEPTED 세션의 재개 호출 실패: $(tail -5 "$TMP/u2.log")"
grep -q "^rpc thread/resume thread=$acc_thread " "$FAKE_LOG" && [ "$(turns)" -eq $((t0 + 1)) ] || fail "U2: JS 시절 ACCEPTED 세션이 같은 thread 로 재개되지 않음"
jq -e --arg rs "$(shasum -a 256 < "$SKILL2/bin/feature-codex-app-server" | cut -d' ' -f1)" '.preflight_version == 4 and .runtime_sha256 == $rs and (has("node_version") | not)' \
  .agent-work/.codex-app-server-preflight.json >/dev/null || fail "U2: JS 시절 사전 검사 캐시가 다시 만들어지지 않음"
accept cons > "$TMP/u2.log" 2>&1 && [ "$(state_of cons)" = ACCEPTED ] && [ -f .agent-work/.session-cons.codex.json ] && [ ! -e .agent-work/.session-cons.codex.json.new ] \
  || fail "U2: JS 시절 수용 중단이 확정되지 않음: $(tail -5 "$TMP/u2.log")"
t1="$(turns)"
for k in unk run snd; do
  ro_call "$k" > "$TMP/u2.log" 2>&1 && fail "U2: JS 시절 불명 기록($k) 위에서 진행됨"
  grep -q CODEX_TURN_UNCERTAIN "$TMP/u2.log" || fail "U2: JS 시절 불명 기록($k)이 CODEX_TURN_UNCERTAIN 이 아님: $(tail -5 "$TMP/u2.log")"
done
[ "$(turns)" -eq "$t1" ] || fail "U2: 불명 호출이 다시 전송됨"
ro_call rr > "$TMP/u2.log" 2>&1 && [ "$(cat "$TMP/side/rr.json")" = "$REPLY" ] && [ "$(turns)" -eq "$t1" ] || fail "U2: JS 시절 RESULT_READY 결과가 새 turn 없이 쓰이지 않음: $(tail -5 "$TMP/u2.log")"
verdict="$(cli reconcile unk 2>/dev/null)"
[ "$(printf '%s' "$verdict" | jq -r .verdict)" = RECOVERED ] && [ "$(state_of unk)" = RESULT_READY ] && [ "$(turns)" -eq "$t1" ] || fail "U2: Rust reconcile 이 JS 시절 불명 기록을 복구하지 않음: $verdict"
ro_call prep > "$TMP/u2.log" 2>&1 && [ "$(turns)" -eq $((t1 + 1)) ] || fail "U2: JS 시절 PREPARED 기록 위의 호출이 진행되지 않음: $(tail -5 "$TMP/u2.log")"
[ ! -s "$CLI_LOG" ] && ! grep -q '^EXEC ' "$FAKE_LOG" || fail "U2: claude CLI 또는 codex exec 가 불림"
pass "U2: JS 시절 호출 기록 — ACCEPTED 는 같은 thread 로 재개, 수용 중단은 확정, UNKNOWN·RUNNING·SEND_UNCONFIRMED 는 CODEX_TURN_UNCERTAIN(재전송 0), RESULT_READY 는 새 turn 없이 사용, reconcile 복구(turn/start 0), PREPARED 는 진행, JS 시절 사전 검사 캐시는 다시 만든다"

# ================= U3. 중단된 계약 수용(contract-state.json 의 수용 marker) =================
# JS 시절 수용이 정본을 쓴 뒤·marker 를 지우기 전에 끊겼다 — Rust 러너가 같은 marker 를 이어 완료한다(정본 바이트 그대로, 재계산 없음)
SRC3="$TMP/proj3"; new_repo "$SRC3"
SKILL3="$SRC3/.claude/skills/feature"; CFG3="$SKILL3/config.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/claude\"|; \
  s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG3" && rm -f "$CFG3.bak"
cd "$SRC3" || exit 1
git init -q -b main && printf '.agent-work/\n.claude/\n.codex/\n' > .gitignore && mkdir -p src && echo base > src/a.txt && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
WT3="$TMP/proj3-feature-f3"; AW3="$WT3/.agent-work"
run3() { (cd "$SRC3" && bash "$SKILL3/scripts/feature-run.sh" --feature f3) > "$TMP/run3.log" 2>&1; echo $?; }
js_era "$SKILL3"
[ "$(run3)" = 3 ] || fail "U3: JS 시절 피처 worktree 준비 실패: $(tail -5 "$TMP/run3.log")"
( cd "$WT3" && CONTRACT_FIXTURE_BIN="$SKILL3/bin/feature-contract" contract_fixture_impl "$WT3" f3 "01-core:src/a.txt:tests/a-test.sh" \
  && source "$SKILL3/scripts/lib/bootstrap.sh" && contract_fixture_seed f3 ) > "$TMP/u3.log" 2>&1 || fail "U3: JS 시절 정본 수용 실패: $(tail -5 "$TMP/u3.log")"
old_sha="$(shasum -a 256 < "$AW3/feature-contract.json" | cut -d' ' -f1)"
jq '.design.contracts[0].statement = "A changed statement."' "$AW3/feature-contract.json" > "$TMP/u3-edit.json"
"$SKILL3/bin/feature-contract" canon "$TMP/u3-edit.json" > "$AW3/feature-contract.json" && "$SKILL3/bin/feature-contract" encode "$TMP/u3-edit.json" > "$AW3/contract-draft.toon" \
  || fail "U3: JS 시절 정본 쓰기 실패"
new_sha="$(shasum -a 256 < "$AW3/feature-contract.json" | cut -d' ' -f1)"
jq --arg b "$old_sha" --arg n "$new_sha" '.pending = {role:"ORCHESTRATOR", base_sha:$b, new_sha:$n, input_path:".agent-work/contract-draft.toon", journal_lines_before:0}' \
  "$AW3/contract-state.json" > "$TMP/u3-state.json" && cp "$TMP/u3-state.json" "$AW3/contract-state.json"
rust_era "$SKILL3"
rc="$(run3)"
[ "$(jq -r .pending "$AW3/contract-state.json")" = null ] && [ "$(jq -r .canonical_sha256 "$AW3/contract-state.json")" = "$new_sha" ] \
  && [ "$(shasum -a 256 < "$AW3/feature-contract.json" | cut -d' ' -f1)" = "$new_sha" ] && [ ! -f "$AW3/contract-draft.toon" ] \
  || fail "U3: JS 시절 수용 marker 가 Rust 러너에서 완료되지 않음(rc $rc): $(jq -c '{pending, canonical_sha256}' "$AW3/contract-state.json") $(tail -5 "$TMP/run3.log")"
! grep -q 'CONTRACT_TAMPERED' "$TMP/run3.log" || fail "U3: JS 시절 정본이 Rust 에서 변조로 판정됨"
pass "U3: JS 시절 중단된 계약 수용(new_sha 상태 marker) — Rust 러너가 정본 바이트 그대로 완료(재계산·재승인 없음)"

echo "[SMOKE OK] runtime upgrade"
