#!/usr/bin/env bash
# =============================================================
# 스모크: 부모 오케스트레이터 사용량 관측·귀속·보고(scripts/lib/parent-usage.sh · scripts/parent-usage.sh · feature-run.sh --cost-report)
# 실제 LLM·Claude Code·네트워크 호출 없음 — 합성 전사와 훅 입력 fixture, 임시 CLAUDE_CONFIG_DIR. 실제 세션 전사는 읽지 않는다.
# 파일 경로: tests/smoke-parent-usage.sh
# 사용법: bash tests/smoke-parent-usage.sh
#
#   P1(C01). 한 부모 세션의 피처 A·B·일반 작업·A+B 요청 + A 에 결속된 두 번째 세션 → A 귀속 = A 증거 요청뿐, A+B 는 shared(나누지 않음),
#            일반 요청은 A 창 안에서만 unattributed_in_window, B 전용 요청·결속되지 않은 세션은 A 합계에 없음, 전사 없는 결속 세션은 미관측
#   P2(C02). message.id 당 스트리밍 레코드 5개(블록 하나씩 — tool_use 는 id 별 병합, 같은 id 재방출은 교체, 마지막은 text) · id 없는 assistant · 잘린 마지막 줄 · sidechain · subagent 전사 → 요청당 한 행, 두 번째 collect 는 0행,
#            전사가 자라고(재개 턴) 한 요청의 usage 가 바뀌면 그 두 행만 추가·읽는 쪽은 새 행. usage.jsonl·자식 집계는 바이트 그대로
#   P3(C03). 가격표 모델+TTL 분리 → estimated, 분리 없음·가격표 밖 모델·fast → unknown(사유), advisor 보조 호출은 따로 환산하고 본 요청은 estimated,
#            message iteration 불일치 → partial·unknown. 원장 없으면 usage_summary 는 기존 출력·unobserved 객체 그대로(옛 스키마 행 포함)
#   P4.      목적 분류·큰 문맥 짧은 출력·dispatch 전용 비용·봉투 중복 소비·압축 뒤 구간·반복 참조 읽기(C12 분석 수치)·호출 단위 context(요청 합계 아님)
#   P5(TST-002). --cost-report 는 러너 락이 잡혀 있어도 읽기만 하고 worktree·.agent-work 체크섬 불변·모델 0회, analyze 는 아무것도 쓰지 않고,
#            compare 는 measured·expected·unobserved 를 표시, 어느 기록·출력에도 메시지 본문·도구 입출력이 없다
# =============================================================
set -u
export TZ=UTC
unset CLAUDE_CODE_SESSION_ID   # 직접 실행해도 실제 세션을 결속하지 않는다(CLAUDE_CONFIG_DIR 는 아래에서 fixture 로 고정)
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-parent-usage-$$"
mkdir -p "$TMP"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# --- fixture 저장소: main + 피처 worktree 둘(feature/fa · feature/fb). 스킬 사본은 러너(--cost-report) 실행용 ---
REPO="$TMP/repo"
mkdir -p "$REPO/.claude/hooks" "$REPO/.claude/skills" "$REPO/src"
cp -R "$SKILL_SRC" "$REPO/.claude/skills/feature" && config_fixture_reset "$REPO/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
echo "core rules" > "$REPO/.claude/hooks/core_rules.md"
CFG="$REPO/.claude/skills/feature/config.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
mkdir -p "$TMP/bin"
for b in claude codex; do printf '%s\n' '#!/usr/bin/env bash' "echo $b >> \"$TMP/model-calls.log\"" 'exit 1' > "$TMP/bin/$b"; chmod +x "$TMP/bin/$b"; done
printf '.claude/skills/\n.agent-work/\n' > "$REPO/.gitignore"
echo base > "$REPO/src/x.txt"
(cd "$REPO" && git init -q -b main && git add -A && git -c user.email=s@t -c user.name=s commit -qm base) || fail "저장소 초기화 실패"
WTA="$TMP/repo-feature-fa"; WTB="$TMP/repo-feature-fb"
git -C "$REPO" worktree add -q -b feature/fa "$WTA" && git -C "$REPO" worktree add -q -b feature/fb "$WTB" || fail "worktree 생성 실패"
WDA="$WTA/.agent-work"; WDB="$WTB/.agent-work"
mkdir -p "$WDA/native-agent/requests" "$WDA/native-agent/continuation" "$WDB"
printf '{"feature":"fa"}\n' > "$WDA/feature.json"; printf '{"feature":"fb"}\n' > "$WDB/feature.json"
jq -nc '{history: [{stage: "worker", status: "RUNNING", at: "2026-01-01 00:00:00"}, {stage: "review", status: "RUNNING", at: "2026-01-01 00:05:00"}]}' > "$WDA/run-state.json"

CLAUDE_DIR="$TMP/claude"; export CLAUDE_CONFIG_DIR="$CLAUDE_DIR"
mkdir -p "$CLAUDE_DIR/projects/proj/sess-1/subagents" "$TMP/transcripts"
T1="$TMP/transcripts/sess-1.jsonl"; T2="$CLAUDE_DIR/projects/proj/sess-2.jsonl"; TO="$CLAUDE_DIR/projects/proj/sess-other.jsonl"
SKILL_MD="$REPO/.claude/skills/feature/SKILL.md"
# 결속: sess-1 = native dispatch(훅 입력의 transcript_path) · sess-2 = 러너 시작 기록(전사는 CLAUDE_CONFIG_DIR 에서 찾음) · sess-gone = 이어가기 기록(전사 없음)
jq -nc --arg tp "$T1" '{request_id: "req-a", state: "CONSUMED", dispatch_attempt: {n: 1, tool: "Agent", tool_use_id: "tu_dispatch_a", session_id: "sess-1", transcript_path: $tp, at: "2026-01-01T00:00:30Z"}}' > "$WDA/native-agent/requests/req-a.json"
jq -nc '{session_id: "sess-2", claude_pid: null, kind: "run", continuation_parent_request_id: null, started_at: "2026-01-01T00:00:00Z"}' > "$WDA/parent-sessions.jsonl"
jq -nc '{request_id: "req-a", phase: "TERMINAL", owner: {session_id: "sess-gone", claude_pid: "1"}}' > "$WDA/native-agent/continuation/req-a.json"
# 자식 호출 기록(옛 스키마 행 포함) — 부모 관측이 바꾸면 안 된다
{ jq -nc '{cli: "claude", role: "WORKER", label: "w1", in: 10, out: 5, cost_usd: 0.1}'
  jq -nc '{schema_version: 6, cli: "codex", role: "REVIEWER", label: "r1", invocation_id: "i1", input_uncached: 10, cache_read: 5, cache_write: 0, output: 3, estimated_cost_usd: 0.002, cost_kind: "estimated", usage_observation_status: "complete", success: true}'
} > "$WDA/usage.jsonl"
cp "$WDA/usage.jsonl" "$WDB/usage.jsonl"

U_DEF='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":20,"service_tier":"standard","speed":"standard","inference_geo":"global"}'
asst() { # id ts content [usage] [model] [extra]
  jq -nc --arg id "$1" --arg ts "2026-01-01T$2Z" --argjson c "$3" --argjson u "${4:-$U_DEF}" --arg m "${5:-claude-opus-5-5}" --argjson x "${6:-null}" \
    '{type: "assistant", isSidechain: false, timestamp: $ts, requestId: ("req_" + $id), version: "9.9.9",
      message: {id: $id, model: $m, role: "assistant", content: $c, usage: $u}} + ($x // {})'
}
tu() { jq -nc --arg id "$1" --arg n "$2" --argjson i "$3" '[{type: "tool_use", id: $id, name: $n, input: $i}]'; }
res() { jq -nc --arg tu "$1" '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: $tu, content: "SECRET-TOOL-OUTPUT result body"}]}}'; }
txt() { jq -nc --arg t "$1" '[{type: "text", text: $t}]'; }
read_in() { jq -nc --arg p "$1" '{file_path: $p}'; }
bash_in() { jq -nc --arg c "$1" '{command: $c}'; }
u() { jq -nc --argjson i "$1" --argjson r "$2" --argjson w "$3" --argjson o "$4" '{input_tokens: $i, cache_read_input_tokens: $r, cache_creation_input_tokens: $w, output_tokens: $o, service_tier: "standard", speed: "standard", inference_geo: "global"}'; }
it() { jq -nc --arg t "$1" --argjson i "$2" --argjson r "$3" --argjson w "$4" --argjson o "$5" --arg m "${6:-}" '{type: $t, input_tokens: $i, cache_read_input_tokens: $r, cache_creation_input_tokens: $w, output_tokens: $o} + (if $m == "" then {} else {model: $m} end)'; }
ENV_REC="$(jq -nc --arg w "$WTA" '{type: "attachment", attachment: {type: "hook_additional_context", hookEvent: "UserPromptSubmit", content: ("[FEATURE-ENVELOPE v1] id=req-x:g1:NEXT_NATIVE feature=fa worktree=" + $w + "\nSECRET-HOOK-TEXT")}}')"
ENV_REC2="$(jq -nc '{type: "user", isMeta: true, message: {role: "user", content: "[FEATURE-ENVELOPE v1] id=req-x:g1:NEXT_NATIVE feature=fa\nSECRET-NOTICE-TEXT"}}')"

write_t1() { # m22 의 output, 재개 턴 포함 여부(0/1)
  local m22out="$1" resumed="$2"
  {
    jq -nc '{type: "user", message: {role: "user", content: "SECRET-USER-UTTERANCE please run"}}'
    asst m01 00:00:09 '[{"type":"thinking","thinking":"SECRET-ASSISTANT-THINKING"}]' "$(u 10 1000 0 1)"
    asst m01 00:00:10 "$(tu tu01 Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fb")")" "$(u 10 1000 0 3)"
    asst m01 00:00:11 "$(tu tu01x Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")" "$(u 10 1000 0 5)"
    asst m01 00:00:11 "$(tu tu01 Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fa # SECRET-TOOL-INPUT")")" "$(u 10 1000 0 5)"
    asst m01 00:00:12 "$(txt "SECRET-REPORT-TEXT")"
    res tu01; res tu01x
    asst m02 00:00:20 "$(tu tu02 Read "$(read_in "$WTA/src/x.txt")")"
    res tu02
    asst m03 00:00:30 "$(tu tu_dispatch_a Agent '{"subagent_type":"feature-worker","description":"w","prompt":"SECRET-DISPATCH-PROMPT"}')"
    res tu_dispatch_a
    asst m04 00:00:40 "$(txt "SECRET-REPORT-TEXT")"
    asst m05 00:00:50 "$(tu tu05 Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fb")")"
    res tu05
    asst m06 00:01:00 "$(tu tu06 Bash "$(bash_in "ls /tmp")")"
    res tu06
    asst m07 00:01:10 "$(tu tu07 Bash "$(bash_in "diff $WTA/src/x.txt $WTB/src/x.txt")")"
    res tu07
    printf '%s\n' "$ENV_REC"
    asst m08 00:01:20 "$(tu tu08 AskUserQuestion '{"questions":[{"question":"SECRET-QUESTION?"}]}')"
    res tu08
    printf '%s\n' "$ENV_REC2"
    asst m09 00:01:30 "$(tu tu09 Edit "$(jq -nc --arg p "$WDA/decisions.jsonl" '{file_path: $p, old_string: "SECRET-OLD", new_string: "SECRET-NEW"}')")"
    res tu09
    asst m10 00:01:40 "$(tu tu10 Read "$(read_in "$WDA/run-state.json")")"
    res tu10
    asst m11 00:01:50 "$(tu tu11a Bash "$(bash_in "ls")")"
    asst m11 00:01:51 "$(jq -nc --argjson a "$(tu tu11a Bash "$(bash_in "ls")")" --argjson b "$(tu tu11b AskUserQuestion '{"questions":[]}')" '$a + $b')"
    res tu11a; res tu11b
    jq -nc '{type: "system", subtype: "compact_boundary", compactMetadata: {trigger: "auto", preTokens: 300000, postTokens: 20000}}'
    jq -nc '{type: "user", isCompactSummary: true, message: {role: "user", content: "SECRET-COMPACT-SUMMARY"}}'
    asst m12 00:02:00 "$(tu tu12 Read "$(read_in "$SKILL_MD")")"
    res tu12
    asst m13 00:02:10 "$(tu tu13 Read "$(read_in "$SKILL_MD")")"
    res tu13
    asst m14 00:06:00 "$(tu tu14 Read "$(read_in "$WTA/src/big.txt")")" "$(u 10 250000 0 100)"
    res tu14
    asst m15 00:06:10 "$(tu tu15 Read "$(read_in "$WTA/src/two.txt")")" \
      "$(jq -nc --argjson a "$(it message 5 150000 0 50)" '{input_tokens: 10, cache_read_input_tokens: 300000, cache_creation_input_tokens: 0, output_tokens: 100, service_tier: "standard", iterations: [$a, $a]}')"
    res tu15
    asst m16 00:07:00 "$(txt x)" "$(jq -nc --argjson a "$(it advisor_message 100 0 0 20 claude-sonnet-5-5)" '{input_tokens: 10, cache_read_input_tokens: 1000, cache_creation_input_tokens: 0, output_tokens: 20, iterations: [$a]}')"
    asst m17 00:07:10 "$(txt x)" "$(jq -nc --argjson a "$(it message 2 1000 0 10)" --argjson b "$(it advisor_message 100 0 0 20 claude-sonnet-5-5)" '{input_tokens: 2, cache_read_input_tokens: 1000, cache_creation_input_tokens: 0, output_tokens: 10, iterations: [$a, $b]}')"
    asst m18 00:07:20 "$(txt x)" "$(jq -nc --argjson a "$(it message 1 10 0 1)" '{input_tokens: 5, cache_read_input_tokens: 10, cache_creation_input_tokens: 0, output_tokens: 1, iterations: [$a]}')"
    asst m19 00:07:30 "$(txt x)" "$(u 10 1000 1000 20)"
    asst m20 00:07:40 "$(txt x)" "$U_DEF" claude-unknown-9
    asst m21 00:07:50 "$(txt x)" '{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":20,"speed":"fast"}'
    asst m22 00:08:00 "$(txt x)" "$(jq -nc --argjson o "$m22out" '{input_tokens: 10, cache_read_input_tokens: 1000, cache_creation_input_tokens: 100, output_tokens: $o, cache_creation: {ephemeral_5m_input_tokens: 40, ephemeral_1h_input_tokens: 60}}')"
    jq -nc '{type: "assistant", timestamp: "2026-01-01T00:08:10Z", message: {model: "claude-opus-5-5", content: [{type: "text", text: "SECRET-NOID"}], usage: {input_tokens: 1, cache_read_input_tokens: 1, cache_creation_input_tokens: 0, output_tokens: 1}}}'
    jq -nc '{type: "assistant", timestamp: "2026-01-01T00:08:20Z", message: {id: "m-syn", model: "<synthetic>", content: [{type: "text", text: "x"}], usage: {input_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 0}}}'
    jq -nc '{type: "assistant", isSidechain: true, timestamp: "2026-01-01T00:08:30Z", message: {id: "m-side", model: "claude-opus-5-5", content: [], usage: {input_tokens: 999999, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 999999}}}'
    printf '%s' '{"type":"assistant","message":{"id":"m-trunc","usage":{"input_tok'
    if [ "$resumed" = 1 ]; then
      printf '\n'
      jq -nc '{type: "user", message: {role: "user", content: "SECRET-RESUME"}}'
      asst m23 00:09:00 "$(tu tu23 Read "$(read_in "$WTA/src/x.txt")")"
    fi
  } > "$T1"
}
write_t1 50 0
{
  asst s2m1 00:00:05 "$(tu s2t1 Read "$(read_in "$WTA/src/x.txt")")"
  res s2t1
  asst s2m2 00:00:15 "$(tu s2t2 Bash "$(bash_in "ls")")"
  res s2t2
  asst s2m3 00:00:25 "$(tu s2t3 Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fb")")"
} > "$T2"
asst o1 00:00:05 "$(tu ot1 Read "$(read_in "$WTA/src/x.txt")")" > "$TO"                                   # 결속되지 않은 세션 — 읽히면 안 된다
asst sub1 00:00:05 "$(txt x)" '{"input_tokens":999999,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":1}' > "$CLAUDE_DIR/projects/proj/sess-1/subagents/agent-x.jsonl"

LIBS="source '$SKILL_SRC/scripts/lib/telemetry.sh'; source '$SKILL_SRC/scripts/lib/parent-usage.sh'"
lib() { WORK_DIR=.agent-work bash -c "$LIBS; $1"; }
LEDGER="$WDA/parent-usage.jsonl"
last_rows() { jq -sc 'reduce .[] as $r ({}; .[$r.request_key] = $r)' "$LEDGER"; }
usage_sha_before="$(shasum -a 256 < "$WDA/usage.jsonl")"
child_before="$(lib "_usage_summary_child '$WDA/usage.jsonl'")"

# ===== P2(C02) 첫 수집·멱등 재수집 =====
out1="$(lib "parent_usage_collect '$WTA'")" || fail "P2: collect 실패"
printf '%s' "$out1" | jq -e '(.sessions | map({key: .session_id, value: .}) | from_entries) as $s
  | .appended == 25 and .observed_requests == 25
  and $s["sess-1"].status == "observed" and $s["sess-1"].requests == 22 and $s["sess-1"].transcript_path != null
  and ($s["sess-1"].parse_stats | .unidentified_records == 1 and .unparsable_lines == 1 and .synthetic_records == 1 and .sidechain_records == 1 and .requests == 22)
  and $s["sess-2"].status == "observed" and $s["sess-2"].requests == 3 and $s["sess-2"].sources == ["runner"]
  and $s["sess-gone"].status == "unobserved" and ($s["sess-gone"].unobserved_reason | test("0개"))
  and ($s | has("sess-other") | not)' >/dev/null || fail "P2: 첫 수집 요약 불일치: $out1"
[ "$(jq -s 'length' "$LEDGER")" -eq 25 ] && [ "$(jq -s 'map(.request_key) | unique | length' "$LEDGER")" -eq 25 ] || fail "P2: request_key 당 한 행이 아님"
jq -se 'all(.[]; .session_id != "sess-other" and .message_id != "m-side" and .message_id != "m-syn" and .message_id != "sub1" and .message_id != "m-trunc")' "$LEDGER" >/dev/null \
  || fail "P2: sidechain·synthetic·subagent·결속 안 된 세션·잘린 줄이 원장에 들어감"
last_rows | jq -e '.["sess-1:m01"] | .output == 20 and .request_at == "2026-01-01T00:00:12Z" and .emitted_tool_use_ids == ["tu01","tu01x"] and .tool_calls == 2
  and .tool_counts == {runner_invocation: 2} and .attribution.kind == "feature" and .attribution.feature_ids == ["fa"]' >/dev/null \
  || fail "P2: 스트리밍 레코드 5개(블록 하나씩·같은 id 재방출·마지막은 text)가 마지막 usage·시각 + tool_use id 별 병합(재방출은 교체)으로 한 요청이 되지 않음: $(last_rows | jq -c '.["sess-1:m01"]')"
out2="$(lib "parent_usage_collect '$WTA'")" || fail "P2: 두 번째 collect 실패"
[ "$(printf '%s' "$out2" | jq '.appended')" -eq 0 ] && [ "$(jq -s 'length' "$LEDGER")" -eq 25 ] || fail "P2: 두 번째 collect 가 행을 더함: $out2"
write_t1 60 1
out3="$(lib "parent_usage_collect '$WTA'")" || fail "P2: 재개 뒤 collect 실패"
[ "$(printf '%s' "$out3" | jq '.appended')" -eq 2 ] && [ "$(jq -s 'length' "$LEDGER")" -eq 27 ] || fail "P2: 재개 턴·usage 변경이 정확히 두 행이 아님: $out3"
last_rows | jq -e '.["sess-1:m22"].output == 60 and (.["sess-1:m23"] | .attribution.kind == "feature")' >/dev/null || fail "P2: 읽는 쪽이 바뀐 요청의 새 행을 쓰지 않음"
[ "$(jq -s '[.[] | select(.request_key == "sess-1:m22")] | length' "$LEDGER")" -eq 2 ] || fail "P2: 바뀐 요청의 옛 행이 지워지거나 새 행이 없음"
[ "$(shasum -a 256 < "$WDA/usage.jsonl")" = "$usage_sha_before" ] && [ "$(lib "_usage_summary_child '$WDA/usage.jsonl'")" = "$child_before" ] || fail "P2: usage.jsonl·자식 집계가 바뀜"
[ "$(lib "usage_summary '$WDA/usage.jsonl'" | jq -c 'del(.main_orchestrator)')" = "$(printf '%s' "$child_before" | jq -c 'del(.main_orchestrator)')" ] || fail "P2: 부모 원장이 자식 합계를 바꿈"
pass "P2(C02): 요청당 한 행(스트리밍 묶음·id 없음·잘린 줄·sidechain·subagent·synthetic 제외), 두 번째 collect 0행, 재개·usage 변경은 두 행만, 자식 기록·집계 불변"

# ===== P1(C01) 귀속 =====
sum="$(lib "parent_usage_summary '$WDA' fa")" || fail "P1: summary 실패"
rows="$(last_rows)"
keys_of() { printf '%s' "$rows" | jq -c --arg k "$1" --arg f fa '[.[] | select(
    if $k == "attributed" then .attribution.kind == "feature" and .attribution.feature_ids == [$f]
    elif $k == "shared" then .attribution.kind == "shared" and (.attribution.feature_ids | index($f)) else false end) | .request_key] | sort'; }
[ "$(keys_of attributed)" = '["sess-1:m01","sess-1:m02","sess-1:m03","sess-1:m04","sess-1:m08","sess-1:m09","sess-1:m10","sess-1:m14","sess-1:m15","sess-1:m23","sess-2:s2m1"]' ] \
  || fail "P1: A 귀속 요청 불일치: $(keys_of attributed)"
[ "$(keys_of shared)" = '["sess-1:m07"]' ] && printf '%s' "$rows" | jq -e '.["sess-1:m07"].attribution.feature_ids == ["fa","fb"]' >/dev/null || fail "P1: A+B 요청이 shared 가 아님"
printf '%s' "$rows" | jq -e '.["sess-1:m05"].attribution == {kind: "feature", feature_ids: ["fb"]} and .["sess-2:s2m3"].attribution.feature_ids == ["fb"]
  and .["sess-1:m06"].attribution.kind == "unattributed" and .["sess-2:s2m2"].attribution.kind == "unattributed"' >/dev/null || fail "P1: B·일반 요청 귀속 불일치"
printf '%s' "$sum" | jq -e '.main_orchestrator as $m | .status == "partial" and $m.status == "partial"
  and $m.attributed.requests == 11 and $m.shared.requests == 1 and $m.unattributed_in_window.requests == 11
  and $m.unobserved_sessions.sessions == 1 and $m.unobserved_sessions.session_ids == ["sess-gone"]
  and .attribution.windows == [{session_id: "sess-1", first_index: 0, last_index: 22}, {session_id: "sess-2", first_index: 0, last_index: 0}]
  and (.metrics.requests == 23)' >/dev/null \
  || fail "P1: A 요약 불일치: $(printf '%s' "$sum" | jq -c '{status, m: (.main_orchestrator | {status, a: .attributed.requests, s: .shared.requests, u: .unattributed_in_window.requests, unobs: .unobserved_sessions}), w: .attribution.windows, n: .metrics.requests}')"
# 창 안 미귀속 = m06 m11 m12 m13 m16 m17 m18 m19 m20 m21 m22 중 m23(마지막 A 증거) 이전 — sess-2 의 s2m2(창 밖)·B 전용 요청은 없다
printf '%s' "$sum" | jq -e '(.by_session | keys) == ["sess-1","sess-2"] and .by_session["sess-2"].requests == 1' >/dev/null || fail "P1: 세션별 창 불일치: $(printf '%s' "$sum" | jq -c '.by_session | map_values(.requests)')"
pass "P1(C01): A 귀속은 A 증거 요청뿐(두 세션), A+B 는 shared(나누지 않음), 일반 요청은 A 창 안에서만, B 전용·결속 안 된 세션 없음, 전사 없는 결속 세션은 미관측"

# ===== P3(C03) 가격 =====
printf '%s' "$rows" | jq -e '
  (.["sess-1:m22"] | .cost_kind == "estimated" and (.estimated_cost_usd * 1000000 | round) == 2120 and .pricing_basis != null and .cache_write_5m == 40 and .cache_write_1h == 60)
  and (.["sess-1:m01"] | .cost_kind == "estimated" and (.estimated_cost_usd * 1000000 | round) == 640 and .cost_usd == null)
  and (.["sess-1:m19"] | .cost_kind == "unknown" and .usage_error == "CACHE_TTL_SPLIT_MISSING" and .estimated_cost_usd == null)
  and (.["sess-1:m20"] | .cost_kind == "unknown" and .usage_error == "PRICING_MODEL_UNKNOWN")
  and (.["sess-1:m21"] | .cost_kind == "unknown" and .usage_error == "SPEED_FAST")
  and (.["sess-1:m17"] | .cost_kind == "estimated" and .side_iterations.count == 1 and .side_iterations.models == ["claude-sonnet-5-5"]
       and (.side_iterations.estimated_cost_usd * 1000000 | round) == 400 and .side_iterations.cost_unknown_iterations == 0 and (.estimated_cost_usd * 1000000 | round) == 408)
  and (.["sess-1:m18"] | .usage_observation_status == "partial" and .usage_error == "USAGE_ITERATION_MISMATCH" and .cost_kind == "unknown")
  and (.["sess-1:m01"].pricing_assumptions | any(test("구독")))' >/dev/null \
  || fail "P3: 가격 판정 불일치: $(printf '%s' "$rows" | jq -c '[.["sess-1:m17","sess-1:m18","sess-1:m19","sess-1:m20","sess-1:m21","sess-1:m22"] | {message_id, cost_kind, usage_error, estimated_cost_usd, side: .side_iterations}]')"
nb="$(lib "usage_summary '$WDB/usage.jsonl'")"; cb="$(lib "_usage_summary_child '$WDB/usage.jsonl'")"
[ "$nb" = "$cb" ] && printf '%s' "$nb" | jq -e '.main_orchestrator == {status: "unobserved", reason: "대화형 메인 세션 전사는 다른 작업과 섞여 러너가 귀속할 수 없다 — 이 합계는 러너가 띄운 자식 호출만이다"} and .invocations == 2' >/dev/null \
  || fail "P3: 부모 원장 없는 usage_summary 가 기존 출력과 다름: $nb"
lib "usage_summary '$WDA/usage.jsonl'" | jq -e '.main_orchestrator.status == "partial" and .main_orchestrator.attributed.requests == 11 and .scope == "child_invocations" and .invocations == 2' >/dev/null \
  || fail "P3: 원장 있는 usage_summary 의 main_orchestrator 불일치"
# 보조 호출(advisor) 추정은 본 요청 행에 접지 않고 따로 두되 부모 합계(total_estimated_cost_usd)에는 포함한다 — 비교의 parent_cost_usd 도 같은 값을 쓴다
printf '%s' "$sum" | jq -e '.metrics as $x | ($x.auxiliary.estimated_cost_usd * 1000000 | round) == 800
  and (($x.total_estimated_cost_usd - $x.estimated_cost_usd - $x.auxiliary.estimated_cost_usd) | fabs) < 1e-9 and $x.total_estimated_cost_usd > $x.estimated_cost_usd
  and (.main_orchestrator.attributed | (.total_estimated_cost_usd - .estimated_cost_usd - .auxiliary.estimated_cost_usd) | fabs) < 1e-9' >/dev/null \
  || fail "P3: 보조 호출 추정이 부모 합계(total_estimated_cost_usd)에 포함되지 않거나 본 요청 추정에 섞임: $(printf '%s' "$sum" | jq -c '.metrics | {estimated_cost_usd, total_estimated_cost_usd, auxiliary}')"
# 자식 행(usage.jsonl)이 없어도 귀속 가능한 부모 행이 있으면 부모 관측을 낸다(없으면 지금처럼 {}) — 자식 합계는 0건
WDC="$TMP/wdc"; mkdir -p "$WDC"; cp "$WDA/feature.json" "$LEDGER" "$WDC/"; [ ! -f "$WDA/parent-sessions.jsonl" ] || cp "$WDA/parent-sessions.jsonl" "$WDC/"
: > "$WDC/usage.jsonl"
for uf in "$WDC/usage.jsonl" "$WDC/none.jsonl"; do
  lib "usage_summary '$uf'" | jq -e '.scope == "child_invocations" and .invocations == 0 and .main_orchestrator.status == "partial" and .main_orchestrator.attributed.requests == 11' >/dev/null \
    || fail "P3: 자식 행이 없는 피처의 usage_summary 가 부모 관측을 내지 않음($uf): $(lib "usage_summary '$uf'" | jq -c '{invocations, main_orchestrator: .main_orchestrator.status}')"
done
WDD="$TMP/wdd"; mkdir -p "$WDD"; cp "$WDA/feature.json" "$WDD/"
[ "$(lib "usage_summary '$WDD/usage.jsonl'")" = '{}' ] || fail "P3: 부모 원장도 자식 행도 없는데 usage_summary 가 {} 가 아님"
lib "WORK_DIR='$WDB' usage_cost_report_line '$WDB/usage.jsonl'" | grep -q '자식 호출 2건 — 메인 오케스트레이터 미관측' || fail "P3: 원장 없는 비용 줄 문구가 바뀜"
lib "usage_cost_report_line '$WDA/usage.jsonl'" | grep -q '메인 오케스트레이터 귀속 추정 \$[0-9.]*(요청 11건, partial' || fail "P3: 원장 있는 비용 줄에 부모 귀속 추정이 없음"
pass "P3(C03): estimated/unknown 사유 구분, advisor 보조 호출 별도 환산(본 요청 estimated), iteration 불일치 partial, 원장 없으면 usage_summary·비용 줄 기존 그대로"

# ===== P4 목적·지표 =====
[ "$(printf '%s' "$rows" | jq -c '[.["sess-1:m01","sess-1:m02","sess-1:m03","sess-1:m04","sess-1:m05","sess-1:m06","sess-1:m08","sess-1:m09","sess-1:m10","sess-1:m11","sess-1:m12","sess-1:m13","sess-1:m16"] | .purpose]')" \
  = '["runner_invocation","exploration","dispatch","result_report","runner_invocation","exploration","user_decision","contract_authoring","state_check","mixed","compaction_recovery","exploration","unknown"]' ] \
  || fail "P4: 목적 분류 불일치: $(printf '%s' "$rows" | jq -c '[.[] | {message_id, purpose}]')"
printf '%s' "$rows" | jq -e '(.["sess-1:m15"] | .context_calls == [150005, 150005] and .context == 150005 and .large_context_short_output == false)
  and (.["sess-1:m14"] | .context == 250010 and .large_context_short_output == true and .stage == "review")
  and (.["sess-1:m01"].stage == "worker")
  and (.["sess-1:m16"] | .context == null and .context_calls == [])
  and (.["sess-1:m08"].envelope_ids == ["req-x:g1:NEXT_NATIVE"]) and (.["sess-1:m09"].envelope_ids == ["req-x:g1:NEXT_NATIVE"])
  and (.["sess-1:m12"].compactions == [{trigger: "auto", pre_tokens: 300000, post_tokens: 20000}])' >/dev/null \
  || fail "P4: 요청 행의 context·단계·봉투·압축 불일치: $(printf '%s' "$rows" | jq -c '[.["sess-1:m14","sess-1:m15","sess-1:m16"] | {message_id, context_calls, context, large_context_short_output, stage}]')"
printf '%s' "$sum" | jq -e '.metrics as $x
  | $x.large_context_short_output.requests == 1 and ($x.large_context_short_output.estimated_cost_usd * 1000000 | round) == 52040
  and $x.dispatch_only.requests == 3 and ($x.dispatch_only.estimated_cost_usd * 1000000 | round) == 1920
  and $x.by_purpose.dispatch.requests == 1 and $x.by_purpose.mixed.requests == 1 and $x.minimal_dispatch_turns == 1
  and $x.envelopes.consumed == 1 and $x.envelopes.duplicate_consumptions == 1 and $x.envelopes.by_id[0].consuming_requests == 2
  and $x.compactions.count == 1 and $x.compactions.compaction_call_cost == "unobserved" and $x.compactions.thrashing == 0
  and $x.compactions.post_compaction_spans[0].requests == 2 and $x.compactions.post_compaction_spans[0].exploration_requests == 1
  and $x.repeated_reference_reads.extra_reads == 1 and $x.repeated_reference_reads.by_file[0].file == "SKILL.md"
  and $x.context.context_unobserved_requests == 1 and $x.context.peak == 250010 and ($x.context.main_model_calls == ($x.requests + 1 - 1))
  and $x.runner_invocations == 2 and $x.dispatches == 1 and $x.tool_calls >= $x.runner_invocations' >/dev/null \
  || fail "P4: 피처 지표 불일치: $(printf '%s' "$sum" | jq -c '.metrics | {large_context_short_output, dispatch_only, envelopes, compactions: (.compactions | {count, thrashing, post_compaction_spans}), repeated_reference_reads, context, runner_invocations, dispatches, tool_calls, requests}')"
pass "P4: 목적 분류·큰 문맥 짧은 출력·dispatch 전용 비용·봉투 중복 소비·압축 뒤 구간·반복 참조 읽기, context 는 호출 단위(두 iteration 요청은 합계로 표시하지 않음)"

# ===== P5(TST-002) --cost-report · analyze · compare =====
tree_sum() { (cd "$1" && find . | LC_ALL=C sort && find . -type f | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256; }
mkdir "$WDA/.runner.lock" && echo $$ > "$WDA/.runner.lock/pid"   # 살아 있는 러너 락 — 조회는 락을 잡지 않으므로 막히지 않아야 한다
before_a="$(tree_sum "$WTA")"; before_b="$(tree_sum "$WTB")"; before_c="$(tree_sum "$CLAUDE_DIR")"; before_r="$(tree_sum "$REPO/.claude")"
cr_json="$(cd "$REPO" && bash .claude/skills/feature/scripts/feature-run.sh --feature fa --cost-report --json 2>"$TMP/cr.err")" || fail "P5: --cost-report --json 실패: $(cat "$TMP/cr.err")"
cr_txt="$(cd "$REPO" && bash .claude/skills/feature/scripts/feature-run.sh --feature fa --cost-report 2>>"$TMP/cr.err")" || fail "P5: --cost-report 실패: $(cat "$TMP/cr.err")"
printf '%s' "$cr_json" | jq -e '.feature_id == "fa" and .child.invocations == 2 and .parent.main_orchestrator.attributed.requests == 11 and .parent.unobserved_sessions[0].session_id == "sess-gone"' >/dev/null \
  || fail "P5: --cost-report JSON 불일치: $(printf '%s' "$cr_json" | jq -c '{feature_id, c: .child.invocations, p: .parent.main_orchestrator.attributed}')"
case "$cr_txt" in *"[COST REPORT] feature fa"*"자식 호출 2건"*"부모 오케스트레이터(partial): 귀속 11건"*) ;; *) fail "P5: --cost-report 텍스트 불일치: $cr_txt";; esac
an="$(bash "$SKILL_SRC/scripts/parent-usage.sh" analyze --worktree "$WTA" --worktree "$WTB" "$T1" "$T2")" || fail "P5: analyze 실패"
[ "$(tree_sum "$WTA")" = "$before_a" ] && [ "$(tree_sum "$WTB")" = "$before_b" ] && [ "$(tree_sum "$CLAUDE_DIR")" = "$before_c" ] && [ "$(tree_sum "$REPO/.claude")" = "$before_r" ] \
  || fail "P5: --cost-report·analyze 가 worktree·.agent-work·전사·스킬 파일을 바꿈"
[ ! -e "$TMP/model-calls.log" ] || fail "P5: 모델 CLI 가 호출됨"
printf '%s' "$an" | jq -e '.kind == "parent_usage_analysis" and .label == "expected" and (.sessions | length) == 2
  and .features.fa.attribution.attributed == 11 and .features.fa.attribution.shared == 1 and .features.fb.attribution.attributed == 2
  and .sessions[0].parse_stats.unidentified_records == 1 and .totals.requests == 26' >/dev/null \
  || fail "P5: analyze 출력 불일치: $(printf '%s' "$an" | jq -c '{kind, n: (.sessions | length), fa: .features.fa.attribution, fb: .features.fb.attribution, t: .totals.requests}')"
printf '%s' "$an" > "$TMP/analysis.json"
jq -n --argjson p "$sum" '{version: 4, status: "DONE", cost_summary: {parent: $p, combined_known_cost_usd_estimate: 1.5, worker_fix_turns: {total: {invocations: 2}}, reviewer: {re_invocations: 1}}}' > "$TMP/report.json"
cmp_out="$(bash "$SKILL_SRC/scripts/parent-usage.sh" compare "$TMP/report.json" "$TMP/analysis.json")" || fail "P5: compare 실패"
printf '%s' "$cmp_out" | jq -e '(.metrics | map({key: .metric, value: .}) | from_entries) as $m
  | ($m | keys | length) >= 17 and ($m | has("dispatch_only_cost_usd") and has("recovery_cost_usd") and has("context_p95") and has("extra_review_calls"))
  and $m.parent_cost_usd.a.label == "measured" and $m.parent_cost_usd.b.label == "expected"
  and $m.total_cost_usd.a.label == "measured" and $m.total_cost_usd.b.label == "unobserved" and $m.total_cost_usd.b.value == null
  and $m.fresh_session_cost_usd.a.label == "unobserved" and $m.completion_status.a.value == "DONE" and $m.extra_review_calls.a.value == 1
  and $m.api_requests.b.value == 26 and (.note | test("절감률"))
  and ($m.parent_cost_usd.a.value == $sumv.metrics.total_estimated_cost_usd) and ($m.parent_cost_usd.a.value > $sumv.metrics.estimated_cost_usd)' --argjson sumv "$sum" >/dev/null || fail "P5: compare 출력 불일치: $cmp_out"
for f in "$LEDGER" "$WDA/parent-sessions.jsonl"; do grep -q 'SECRET' "$f" && fail "P5: 기록에 메시지 본문·도구 입출력이 들어감: $f"; done
for o in "$out1" "$out3" "$sum" "$cr_json" "$cr_txt" "$an" "$cmp_out"; do case "$o" in *SECRET*) fail "P5: 출력에 메시지 본문·도구 입출력이 들어감";; esac; done
pass "P5(TST-002): --cost-report(락 무시·쓰기 0·모델 0) · analyze(쓰기 0) · compare(measured/expected/unobserved), 어느 기록·출력에도 본문 없음"
# ===== P6. Bash 증거는 실제 실행만(echo·grep 의 인자는 증거 아님, 따옴표 안의 실제 실행은 인식), 늦은 speed 변경은 usage_sha 가 바뀐다 =====
T6="$TMP/transcripts/sess-6.jsonl"
{
  asst e1 00:00:01 "$(tu te1 Bash "$(bash_in "echo 'bash .claude/skills/feature/scripts/feature-run.sh --feature fa'")")"
  asst e2 00:00:02 "$(tu te2 Bash "$(bash_in "grep -n \"feature-run.sh --feature fa\" notes.txt")")"
  asst e3 00:00:03 "$(tu te3 Bash "$(bash_in "bash -c 'bash .claude/skills/feature/scripts/feature-run.sh --feature fa'")")"
  asst e4 00:00:04 "$(tu te4 Bash "$(bash_in "cd /somewhere && \"\$SK/feature-run.sh\" --feature fb")")"
  asst e5 00:00:05 "$(tu te5 Bash "$(bash_in "FEATURE_X=1 bash '.claude/skills/feature/scripts/feature-run.sh' --feature fa --cost-report")")"
  asst e6 00:00:06 "$(tu te6 Bash "$(bash_in "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")"
  asst e7 00:00:07 "$(tu te7 Bash "$(bash_in "true || bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")"
  asst e8 00:00:08 "$(tu te8 Bash "$(bash_in "grep -q x notes.txt && bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")"
  asst e9 00:00:09 "$(tu te9 Bash "$(bash_in "false || bash .claude/skills/feature/scripts/feature-run.sh --feature fb")")"
  asst e10 00:00:10 "$(tu te10 Bash "$(bash_in "grep -q x notes.txt || bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")"
} > "$T6"
lib "_parent_usage_feature_map '$WTA' '$WTB' > '$TMP/fm6.json'; parent_usage_rows '$T6' sess-6 '$TMP/fm6.json'" > "$TMP/rows6.jsonl" || fail "P6: 행 생성 실패"
jq -sce '(map({key: .message_id, value: {p: .purpose, k: .attribution.kind, f: .attribution.feature_ids}}) | from_entries) as $r
  | $r.e1 == {p: "exploration", k: "unattributed", f: []} and $r.e2 == {p: "exploration", k: "unattributed", f: []}
  and $r.e3 == {p: "runner_invocation", k: "feature", f: ["fa"]} and $r.e4 == {p: "runner_invocation", k: "feature", f: ["fb"]}
  and $r.e5 == {p: "state_check", k: "feature", f: ["fa"]}
  and $r.e6 == {p: "exploration", k: "unattributed", f: []} and $r.e7 == {p: "exploration", k: "unattributed", f: []} and $r.e8 == {p: "exploration", k: "unattributed", f: []}
  and $r.e9 == {p: "runner_invocation", k: "feature", f: ["fb"]} and $r.e10 == {p: "exploration", k: "unattributed", f: []}' "$TMP/rows6.jsonl" >/dev/null \
  || fail "P6: Bash 명령 문구와 실제 러너 실행이 구분되지 않음: $(jq -c '{id: .message_id, p: .purpose, a: .attribution}' "$TMP/rows6.jsonl" | tr '\n' ' ')"
T7A="$TMP/transcripts/sess-7a.jsonl"; T7B="$TMP/transcripts/sess-7b.jsonl"
asst l1 00:00:01 "$(txt x)" "$U_DEF" > "$T7A"
asst l1 00:00:01 "$(txt x)" "$(jq -c '.speed = "fast"' <<< "$U_DEF")" > "$T7B"
lib "parent_usage_rows '$T7A' sess-7 '$TMP/fm6.json'" > "$TMP/rows7a.jsonl" && lib "parent_usage_rows '$T7B' sess-7 '$TMP/fm6.json'" > "$TMP/rows7b.jsonl" || fail "P6: 행 생성 실패"
jq -se '.[0].cost_kind == "estimated"' "$TMP/rows7a.jsonl" >/dev/null && jq -se '.[0].cost_kind == "unknown" and .[0].usage_error == "SPEED_FAST"' "$TMP/rows7b.jsonl" >/dev/null \
  || fail "P6: speed fast 가 estimated 로 남거나 unknown 이 아님"
[ "$(jq -r '.usage_sha' "$TMP/rows7a.jsonl")" != "$(jq -r '.usage_sha' "$TMP/rows7b.jsonl")" ] || fail "P6: 같은 요청의 speed 만 바뀌어도 usage_sha 가 같아 collect 가 새 행을 더하지 않음"
# 같은 요청이라도 나중에 dispatch 증거(dispatch_attempt.tool_use_id)가 생겨 귀속·목적이 바뀌면 usage_sha 가 달라지고, 증거가 같으면 그대로다
T8="$TMP/transcripts/sess-8.jsonl"
asst d1 00:00:01 "$(tu tdx Agent '{"subagent_type":"x","description":"d"}')" "$U_DEF" > "$T8"
jq -c '.dispatch["tdx"] = "fa"' "$TMP/fm6.json" > "$TMP/fm8.json"
lib "parent_usage_rows '$T8' sess-8 '$TMP/fm6.json'" > "$TMP/rows8a.jsonl" && lib "parent_usage_rows '$T8' sess-8 '$TMP/fm8.json'" > "$TMP/rows8b.jsonl" && lib "parent_usage_rows '$T8' sess-8 '$TMP/fm6.json'" > "$TMP/rows8c.jsonl" || fail "P6: 행 생성 실패"
jq -se '.[0].purpose == "exploration" and .[0].attribution.kind == "unattributed"' "$TMP/rows8a.jsonl" >/dev/null && jq -se '.[0].purpose == "dispatch" and .[0].attribution.kind == "feature"' "$TMP/rows8b.jsonl" >/dev/null \
  || fail "P6: dispatch 증거 유무에 따른 귀속·목적이 다르지 않음"
[ "$(jq -r '.usage_sha' "$TMP/rows8a.jsonl")" != "$(jq -r '.usage_sha' "$TMP/rows8b.jsonl")" ] || fail "P6: 귀속·목적만 바뀌어 usage_sha 가 같아 collect 가 갱신 행을 더하지 않음"
[ "$(jq -r '.usage_sha' "$TMP/rows8a.jsonl")" = "$(jq -r '.usage_sha' "$TMP/rows8c.jsonl")" ] || fail "P6: 증거가 같은데 usage_sha 가 달라 멱등이 아님"
pass "P6: Bash 증거는 실제 러너 실행만, 늦은 speed 변경·늦게 생긴 귀속 증거는 usage_sha 가 바뀌고 같은 증거는 그대로다"
# ===== P7. PreToolUse 비용 재검사(cost-budget.sh check)의 부모 수집은 피처 worktree 마다 자기 WORK_DIR 을 읽는다 — B 요청을 A 에 귀속하지 않는다 =====
REQ7="$WDA/native-agent/requests/req-budget.json"
jq -nc --arg root "$WTA" '{request_id: "req-budget", state: "PREPARED", feature_id: "fa", worktree_root: $root, role: "REVIEWER", model: "m", effort: "e", label: "p7",
  cost_budget: {limits: {feature_max: 0.000001, feature_warn: null, role_max: {}, role_warn: {}}, policy: "warn"}}' > "$REQ7"
rc7=0; out7="$(bash "$SKILL_SRC/scripts/cost-budget.sh" check "$REQ7" 2>/dev/null)" || rc7=$?
[ "$rc7" = 1 ] && grep -q '^COST_BUDGET_EXCEEDED: ' <<< "$out7" || fail "P7: 예산 초과 재검사가 거부하지 않음(rc=$rc7): $out7"
last_rows | jq -e '.["sess-1:m05"].attribution == {kind: "feature", feature_ids: ["fb"]} and .["sess-1:m07"].attribution == {kind: "shared", feature_ids: ["fa", "fb"]}' >/dev/null \
  || fail "P7: 재검사의 부모 수집이 B 요청의 귀속을 바꿈: $(last_rows | jq -c '{m05: .["sess-1:m05"].attribution, m07: .["sess-1:m07"].attribution}')"
pass "P7: 비용 재검사의 부모 수집은 B worktree 를 B 의 WORK_DIR 로 읽어 B 전용·A+B 요청의 귀속을 그대로 둔다"
# ===== P8. 실제 구조의 혼합 TTL 복원, 부분 금액, 연속 보조 호출, 스트리밍 마지막 상태 =====
T8A="$TMP/transcripts/advisor-parent.jsonl"
MIXED='{
  "input_tokens":157,"output_tokens":4004,"cache_read_input_tokens":999262,"cache_creation_input_tokens":3807,
  "cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":1136},
  "iterations":[
    {"type":"message","input_tokens":155,"output_tokens":1031,"cache_read_input_tokens":499063,"cache_creation_input_tokens":1136,
      "cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":1136}},
    {"type":"advisor_message","model":"claude-fable-5-2","input_tokens":475531,"output_tokens":16654,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},
    {"type":"message","input_tokens":2,"output_tokens":2973,"cache_read_input_tokens":500199,"cache_creation_input_tokens":2671,
      "cache_creation":{"ephemeral_5m_input_tokens":2671,"ephemeral_1h_input_tokens":0}}
  ]}'
FIXTURE_CALL="$(tu t8b Bash "$(bash_in "bash .claude/skills/feature/scripts/feature-run.sh --feature fa")")"
{
  asst mix 00:10:00 "$FIXTURE_CALL" "$MIXED"
  asst conflict 00:10:01 "$FIXTURE_CALL" "$(jq -c '.cache_creation = {ephemeral_5m_input_tokens:3807,ephemeral_1h_input_tokens:0}' <<< "$MIXED")"
  asst side_unknown 00:10:02 "$FIXTURE_CALL" "$(jq -c '.iterations[1].model = "claude-unregistered-test"' <<< "$MIXED")"
  asst doubles 00:10:03 "$FIXTURE_CALL" "$(jq -c '.iterations += [.iterations[1], {type:"future_iteration", model:"claude-fable-5-2"}]' <<< "$MIXED")"
  asst stream 00:10:04 "$FIXTURE_CALL" "$MIXED"
  asst stream 00:10:05 "$(txt "SECRET-LAST")" null
} > "$T8A"
lib "parent_usage_rows '$T8A' sess-advisor '$TMP/fm6.json'" > "$TMP/advisor-rows.jsonl" || fail "P8: 혼합 사용량 행 생성 실패"
jq -se '
  def close($n): (. - $n | fabs) < 1e-9;
  (map({key: .message_id, value: .}) | from_entries) as $r
  | length == 5
  and ($r.mix | .cost_kind == "estimated" and .cache_write_5m == 2671 and .cache_write_1h == 1136
       and (.estimated_cost_usd | close(0.3030034)) and (.side_iterations.estimated_cost_usd | close(4.470408))
       and .side_iterations.by_model["claude-fable-5-2"].advisor_iterations == 1
       and .context_calls == [500354,502872])
  and ($r.conflict | .estimated_cost_usd == null and .usage_error == "CACHE_TTL_SPLIT_CONFLICT"
       and (.side_iterations.estimated_cost_usd | close(4.470408)))
  and ($r.side_unknown | (.estimated_cost_usd | close(0.3030034))
       and .side_iterations.cost_unknown_iterations == 1 and .side_iterations.unknown_reasons == ["PRICING_MODEL_UNKNOWN"]
       and .side_iterations.input_uncached == 475531)
  and ($r.doubles | .side_iterations.advisor_count == 2 and .side_iterations.cost_unknown_iterations == 1
       and (.side_iterations.estimated_cost_usd | close(8.940816)))
  and ($r.stream | .usage_observation_status == "unavailable" and .estimated_cost_usd == null and .side_iterations.count == 0)
' "$TMP/advisor-rows.jsonl" >/dev/null || fail "P8: 혼합 TTL·보조 호출·마지막 상태 불일치: $(jq -c '{message_id,context_calls,estimated_cost_usd,usage_error,side_iterations}' "$TMP/advisor-rows.jsonl")"
: > "$TMP/advisor-bound.jsonl"
lib "_parent_usage_aggregate fa '$TMP/advisor-rows.jsonl' '$TMP/advisor-bound.jsonl' '{}' smoke" \
  | jq -e '.main_orchestrator | .status == "partial" and (.attributed |
    .requests == 5 and .known_cost_requests == 4 and .cost_unknown_requests_including_auxiliary == 4
    and .auxiliary.advisor_iterations == 5 and .auxiliary.cost_unknown_iterations == 2
    and (.total_estimated_cost_usd - 18.7906422 | fabs) < 1e-9)' >/dev/null || fail "P8: 피처 귀속 합계 또는 요청·보조 호출 카운트 불일치"
grep -q SECRET "$TMP/advisor-rows.jsonl" && fail "P8: 본문을 복제함"
pass "P8: 혼합 TTL 복원(본 요청 0.3030034 USD + Advisor 4.4704080 USD), 모순·미등록 구성에서 알려진 비용 유지, 반복 Advisor와 마지막 불완전 스트림 구분"

# P9: a dispatch-selected path can be an alias, but a foreign session's records
# cannot count as this session or contribute evidence to it.
WD9="$TMP/identity/.agent-work"
mkdir -p "$WD9/native-agent/requests" "$WD9/native-agent/continuation"
TA="$TMP/friendly-export.jsonl"; TC="$CLAUDE_DIR/projects/proj/sess-cont.jsonl"
jq -nc --arg p "$TA" '{dispatch_attempt:{session_id:"sess-bound",transcript_path:$p}}' > "$WD9/native-agent/requests/req9.json"
jq -nc '{owner:{session_id:"sess-cont"}}' > "$WD9/native-agent/continuation/req9.json"
{
  asst same 00:11:00 '[]' "$U_DEF" '' '{"sessionId":"sess-bound"}'
  asst same 00:11:01 "$(tu forged Read "$(read_in "$WTA/src/x.txt")")" "$(u 900 0 0 20)" '' '{"sessionId":"sess-foreign"}'
  asst foreign 00:11:02 '[]' "$U_DEF" '' '{"sessionId":"sess-foreign"}'
  jq -c '.sessionId = "sess-foreign"' <<< "$ENV_REC"
  asst resume 00:11:03 '[]' "$(u 22 0 0 20)" '' '{"sessionId":"sess-bound"}'
  asst legacy 00:11:04 '[]'
} > "$TA"
asst continuation 00:11:05 '[]' "$U_DEF" '' '{"sessionId":"sess-cont"}' > "$TC"
lib "parent_usage_rows '$TA' sess-bound '$TMP/fm6.json'" > "$TMP/rows9.jsonl" || fail "P9: bound rows"
jq -es '
  map(.request_key) == ["sess-bound:same", "sess-bound:resume", "sess-bound:legacy"]
  and .[0].input_uncached == 10 and .[0].tool_calls == 0
  and .[1].input_uncached == 22 and (.[1].envelope_ids | length) == 0
  and all(.[]; .attribution.kind == "unattributed")
' "$TMP/rows9.jsonl" >/dev/null || fail "P9: foreign session emitted, overwrote usage, or contaminated evidence"
lib "parent_usage_collect '$TMP/identity'" > "$TMP/collect9.json" || fail "P9: collect"
jq -e '
  .observed_requests == 4 and .appended == 4
  and (.sessions | map(select(.session_id == "sess-bound")) | .[0].parse_stats.foreign_session_records) == 3
  and (.sessions | map(select(.session_id == "sess-cont")) | .[0].requests) == 1
' "$TMP/collect9.json" >/dev/null || fail "P9: aliases or continuation not collected independently"
cp "$TC" "$TMP/renamed-export.jsonl"
bash "$SKILL_SRC/scripts/parent-usage.sh" analyze "$TMP/renamed-export.jsonl" > "$TMP/analyze9.json" || fail "P9: analyze"
jq -e '.sessions[0].session_id == "sess-cont" and .totals.requests == 1' "$TMP/analyze9.json" >/dev/null || fail "P9: offline alias"
pass "P9: explicit foreign session skipped; transcript aliases, legacy rows, resume, and separate continuation preserved"
# P10: the real terminal helper collects a late request before publishing the
# summary file used by Watch, even with no child invocation.
runner="$SKILL_SRC/scripts/feature-run.sh"
for fn in report_usage_on_exit post_run_report_ensure report_terminal_usage; do
  sed -n "/^${fn}() {/,/^}/p" "$runner" >> "$TMP/end-functions.sh"
done
before="$(lib "parent_usage_summary '$WDA' fa" | jq -er '.main_orchestrator.attributed.total_estimated_cost_usd')"
late="$(asst terminal-late 00:12:00 "$FIXTURE_CALL" "$MIXED")"
printf '%s\n' "$late" >> "$T1"
mkdir -p "$WDA"
printf '%s\n' '{"status":"DONE","updated_at":"2026-01-01T00:12:00Z"}' > "$WDA/run-state.json"
mv "$WDA/usage.jsonl" "$TMP/child-backup.jsonl"
lib "cd '$WTA'; WORK_DIR=.agent-work; ROOT='$WTA'; BASELINE_NOTICE='$WDA/baseline-notice.json';
  log() { printf '%s\n' \"\$*\"; }; baseline_notice_write() { :; };
  source '$SKILL_SRC/scripts/lib/runtime.sh'; source '$SKILL_SRC/scripts/post-run-report.sh'; source '$TMP/end-functions.sh';
  declare -F report_terminal_usage >/dev/null && report_terminal_usage" > "$TMP/final-log.txt" || fail "P10: terminal helper unavailable"
jq -e --argjson prev "$before" --slurpfile report "$WDA/post-run-report.json" '
  .invocations == 0 and
  (.main_orchestrator.attributed.total_estimated_cost_usd as $total
   | (($total-$prev-4.7734114)|fabs)<1e-8
   and $total==$report[0].cost_summary.parent.main_orchestrator.attributed.total_estimated_cost_usd)
' "$WDA/usage-summary.json" >/dev/null || { cat "$TMP/final-log.txt" "$WDA/post-run-report.error.log"; fail "P10: post-run and Watch-accessible summaries disagree"; }
expected="$(jq -r '.main_orchestrator.attributed.total_estimated_cost_usd | . * 10000 | round / 10000 | tostring' "$WDA/usage-summary.json")"
grep -Fq "메인 오케스트레이터 귀속 추정 \$$expected" "$TMP/final-log.txt" || fail "P10: terminal line lost collected cost"
pass "P10: late parent request in the terminal log, Watch summary and post-run report; no child required"
# P11: accepted terminal re-open refreshes only derived reporting, not run-state.
# The ordinary frozen exit path (e.g. a rejected re-approval) must not publish anything.
before="$(jq -er '.main_orchestrator.attributed.total_estimated_cost_usd' "$WDA/usage-summary.json")"
proof_before="$(shasum -a 256 "$WDA/run-state.json")"
late="$(asst terminal-later 00:12:01 "$FIXTURE_CALL" "$MIXED")"
printf '%s\n' "$late" >> "$T1"
snapshot_hash="$(shasum -a 256 "$WDA/usage-summary.json")"
lib "cd '$WTA'; WORK_DIR=.agent-work; source '$TMP/end-functions.sh'; STATE_WRITES_FROZEN=1 report_usage_on_exit" \
  > "$TMP/frozen-ordinary.log" || fail "P11: frozen nonterminal exit"
[ ! -s "$TMP/frozen-ordinary.log" ] && [ "$(shasum -a 256 "$WDA/usage-summary.json")" = "$snapshot_hash" ] || fail "P11: frozen nonterminal snapshot was changed"
lib "cd '$WTA'; WORK_DIR=.agent-work; ROOT='$WTA'; BASELINE_NOTICE='$WDA/baseline-notice.json';
  log() { printf '%s\n' \"\$*\"; }; baseline_notice_write() { :; };
  source '$SKILL_SRC/scripts/lib/runtime.sh'; source '$SKILL_SRC/scripts/post-run-report.sh'; source '$TMP/end-functions.sh';
  STATE_WRITES_FROZEN=1 report_terminal_usage" > "$TMP/frozen-terminal.log" || fail "P11: frozen terminal observation"
jq -e --argjson prev "$before" --slurpfile report "$WDA/post-run-report.json" '
  .main_orchestrator.attributed.total_estimated_cost_usd as $total
  | (($total-$prev-4.7734114)|fabs)<1e-8
  and $total==$report[0].cost_summary.parent.main_orchestrator.attributed.total_estimated_cost_usd
' "$WDA/usage-summary.json" >/dev/null || fail "P11: frozen terminal reporting mismatch"
[ "$(shasum -a 256 "$WDA/run-state.json")" = "$proof_before" ] || fail "P11: frozen terminal run-state changed"
pass "P11: frozen terminal re-open updates reporting without rewriting run-state; ordinary frozen exit stays read-only"

echo "[SMOKE DONE] tests/smoke-parent-usage.sh"
