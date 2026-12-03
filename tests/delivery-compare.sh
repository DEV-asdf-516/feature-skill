#!/usr/bin/env bash
# =============================================================
# 워커 전달(렌더링 입력) 전후 비교 — 모델 호출 0회(실제 feature-run.sh + 가짜 native Agent + mock codex)
# 사용: bash tests/delivery-compare.sh <기준 러너 사본 루트> [출력 디렉터리 — 기본 임시 디렉터리]
#   기준 = <사본 루트>/.claude/skills/feature · .claude/hooks, 현재 = 이 저장소의 같은 두 디렉터리. 둘 다 읽기만 하고 fixture 임시 저장소로 복사한 뒤 복사본만 고친다.
# 같은 fixture(unit 셋, 첫 unit 은 targeted test 1회 실패 → test-fix 1회)를 두 스킬로 각각 돌려 가짜 Agent 가 받은 payload 를
#   <출력>/<base|current>/<순번>-<label>.txt 로 보존하고, 호출별 payload bytes·블록 표식별 bytes 와 양쪽 호출 수·합계를
#   <출력>/summary.tsv(기계용)·summary.txt(사람용)에 쓴다. 결과는 렌더링 입력의 차이이며 비용 절감의 증명이 아니다.
# fixture 준비(임시 저장소·mock codex·sim_agent·전사 모양)는 tests/smoke-native-worker.sh 를 따른다. tests/run-smokes.sh 대상이 아니다.
# =============================================================
set -u
usage() { echo "사용: bash tests/delivery-compare.sh <기준 러너 사본 루트> [출력 디렉터리]" >&2; }
[ "$#" -ge 1 ] && [ -n "$1" ] || { usage; exit 2; }
[ -d "$1/.claude/skills/feature" ] && [ -d "$1/.claude/hooks" ] || { usage; echo "기준 사본에 .claude/skills/feature 또는 .claude/hooks 가 없음: $1" >&2; exit 2; }
BASE_ROOT="$(cd "$1" && pwd)"
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-delivery-compare.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
if [ "$#" -ge 2 ] && [ -n "$2" ]; then OUT="$2"; else OUT="$(mktemp -d "${TMPDIR:-/tmp}/feature-delivery-compare-out.XXXXXX")" || exit 2; fi
for name in base current summary.tsv summary.txt; do
  if [ -e "$OUT/$name" ] || [ -L "$OUT/$name" ]; then echo "[COMPARE FAIL] 출력 디렉터리에 이미 있어 쓰지 않음(아무것도 바꾸지 않았다): $OUT/$name" >&2; exit 2; fi
done
mkdir -p "$OUT/base" "$OUT/current" && OUT="$(cd "$OUT" && pwd)" || exit 2
die() { echo "[COMPARE FAIL] $*" >&2; [ ! -f "${SIDE_DIR:-/nonexistent}/run.log" ] || tail -25 "$SIDE_DIR/run.log" >&2; exit 1; }

unset CLAUDE_PID FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_EFFORT_LEVEL \
  WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS WORKER_SESSION_ROTATE_CONTEXT_RATIO
for v in $(env | sed -n 's/^\(NTFY_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
export CLAUDE_CODE_SESSION_ID="sess-main"

DONE_JSON_FOR() { # unit-id — 그 unit 의 결과(문맥 갱신 하나씩 — 다음 unit 의 문맥 전달에 차이가 드러나게)
  printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[{"kind":"REUSE","subject":"Sym.%s","note":"note for %s"}],"remove":[]}}' "$1" "$1"
}

# ---- 한 쪽 실행: side(base|current) skill-dir hooks-dir ----
run_side() {
  local side="$1" skill_src="$2" hooks_src="$3"
  # 두 쪽의 임시 경로 길이를 같게 둔다(payload 에 절대 경로가 실린다)
  SIDE_DIR="$TMP/$( [ "$side" = base ] && echo base || echo curr )"
  local bin="$SIDE_DIR/bin" repo="$SIDE_DIR/repo"
  mkdir -p "$bin" "$repo/.claude/hooks" "$repo/.claude/skills" "$SIDE_DIR/transcripts" "$SIDE_DIR/state"
  cp -R "$skill_src" "$repo/.claude/skills/feature" || die "$side: 스킬 복사 실패"
  cp "$hooks_src/core_rules.md" "$repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$repo/.claude/hooks/core_rules.md"
  cp "$hooks_src/feature_native_agent.sh" "$repo/.claude/hooks/" || die "$side: 훅 복사 실패"
  HOOK="$repo/.claude/hooks/feature_native_agent.sh"
  local cfg="$repo/.claude/skills/feature/config.sh" runtime_lib="$repo/.claude/skills/feature/scripts/lib/runtime.sh"
  export CLI_LOG="$SIDE_DIR/cli.log" MOCK_LOG="$SIDE_DIR/calls.log" MOCK_STATE="$SIDE_DIR/state"; : > "$CLI_LOG"; : > "$MOCK_LOG"
  # 러너 사본 config 의 원본 저장소 지정(FEATURE_ORIGIN_ROOT)은 환경 값이 이긴다 — 양쪽 모두 fixture 저장소로 둔다(현재 스킬의 기본값과 같은 위치)
  export FEATURE_ORIGIN_ROOT="$repo"
  MOCK_CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$runtime_lib" | cut -d= -f2 | cut -d' ' -f1)"
  MOCK_REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$runtime_lib" | cut -d= -f2 | cut -d' ' -f1)"
  export MOCK_CONTRACT MOCK_REVIEW_CONTRACT
  cat > "$bin/claude" <<'EOS'
#!/usr/bin/env bash
echo "claude $*" >> "$CLI_LOG"; exit 9
EOS
  cat > "$bin/codex" <<'EOS'
#!/usr/bin/env bash
out=""; schema=""; help=0
while [ "$#" -gt 0 ]; do case "$1" in
  --help) help=1; shift;; -o) out="$2"; shift 2;; --output-schema) schema="$(cat "$2")"; shift 2;; *) shift;;
esac; done
[ "$help" = 0 ] || { echo "usage: codex exec resume [--json] [--output-schema] [--output-last-message] [--sandbox]"; exit 0; }
printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
case "$schema" in
  *'"blocking_issues"'*) echo "codex validator" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"PASS","blocking_issues":[]}\n' "$MOCK_CONTRACT" > "$out";;
  *'"context_updates"'*) echo "codex WORKER" >> "$CLI_LOG"; exit 9;;
  *'"issues"'*) echo "codex reviewer" >> "$CLI_LOG"; printf '{"schema_version":%s,"verdict":"APPROVE","issues":[]}\n' "$MOCK_REVIEW_CONTRACT" > "$out";;
  *) echo "codex other" >> "$CLI_LOG";;
esac
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}\n'
EOS
  printf '%s\n' '#!/usr/bin/env bash' 'echo full-test >> "$MOCK_LOG"' > "$bin/full-test"
  chmod +x "$bin/claude" "$bin/codex" "$bin/full-test"
  # fixture 설정은 그 줄의 현재 값과 무관하게 덮어쓴다(사본 config 의 검사 명령은 실제 래퍼라 fixture 안에서 돌면 안 된다)
  sed -i.bak "s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$bin/codex\"|; \
    s|^TEST_CMD=.*|TEST_CMD=\"$bin/full-test\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|; \
    s|^FAST_CHECK_CMD=.*|FAST_CHECK_CMD=\"\"|; s|^UNIT_CHECK_CMD=.*|UNIT_CHECK_CMD=\"\"|; s|^CHECK_GUIDE_FILE=.*|CHECK_GUIDE_FILE=\"\"|; \
    s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"native\"|; s|^WORKER_MODEL=.*|WORKER_MODEL=\"claude-opus-5-5\"|; s|^DESIGN_REVISION_MODEL=.*|DESIGN_REVISION_MODEL=\"gpt-6-sol\"|; \
    s|^VALIDATOR_MODEL=.*|VALIDATOR_MODEL=\"gpt-6.2-astra\"|; s|^REVIEWER_MODEL=.*|REVIEWER_MODEL=\"gpt-5.6-sol\"|; s|^FIXER_MODEL=.*|FIXER_MODEL=\"gpt-5.6-sol\"|" "$cfg" && rm -f "$cfg.bak"
  local kv
  for kv in "CLAUDE_BIN=\"$bin/claude\"" 'CODEX_BACKEND="legacy_exec"' "CODEX_BIN=\"$bin/codex\"" "TEST_CMD=\"$bin/full-test\"" 'LINT_CMD="true"' \
    'FAST_CHECK_CMD=""' 'UNIT_CHECK_CMD=""' 'CHECK_GUIDE_FILE=""' 'CLAUDE_BACKEND="native"' 'WORKER_MODEL="claude-opus-5-5"' \
    'DESIGN_REVISION_MODEL="gpt-6-sol"' 'VALIDATOR_MODEL="gpt-6.2-astra"' 'REVIEWER_MODEL="gpt-5.6-sol"' 'FIXER_MODEL="gpt-5.6-sol"'; do
    [ "$(grep -cxF "$kv" "$cfg")" = 1 ] && [ "$(grep -c "^${kv%%=*}=" "$cfg")" = 1 ] || die "$side: config fixture 설정이 적용되지 않음: $kv"
  done

  cd "$repo" || die "$side: fixture 저장소 이동 실패"
  git init -q
  printf '.agent-work/\n.claude/\n' > .gitignore
  mkdir -p src && for u in 01 02 03; do echo "base $u" > "src/u$u.txt"; done
  git add -A && git -c user.email=compare@test -c user.name=compare commit -qm baseline
  mkdir -p .agent-work/reviews
  for doc in request design implementation approach; do printf '# %s\n' "$doc" > ".agent-work/$doc.md"; done
  printf '\n## 01\nunit 01 contract\n\n## 02\nunit 02 contract\n\n## 03\nunit 03 contract\n' >> .agent-work/implementation.md
  : > .agent-work/decisions.md
  printf '{"version":1,"files":["src/u01.txt","src/u02.txt","src/u03.txt"],"new_file_roots":[]}\n' > .agent-work/feature-scope.json
  for u in 01 02 03; do
    printf '%s\n' '#!/usr/bin/env bash' "echo test-$u >> \"$MOCK_LOG\"" "[ ! -f \"$MOCK_STATE/fail-test-$u\" ] || { rm -f \"$MOCK_STATE/fail-test-$u\"; echo \"unit $u test failed\"; exit 1; }" > "$bin/test-$u"
    chmod +x "$bin/test-$u"
  done
  cat > .agent-work/implementation-units.json <<EOF
{"version":1,"units":[
 {"id":"01-intake","title":"접수","goal":"unit 01","requirements":["REQ-01"],"scope":{"files":["src/u01.txt"],"new_file_roots":[]},"references":["implementation.md#01"],"targeted_test":"$bin/test-01"},
 {"id":"02-drop","title":"Drop","goal":"unit 02","requirements":["REQ-02"],"scope":{"files":["src/u02.txt"],"new_file_roots":[]},"references":["implementation.md#02"],"targeted_test":"$bin/test-02"},
 {"id":"03-reassign","title":"재배정","goal":"unit 03","requirements":["REQ-03"],"scope":{"files":["src/u03.txt"],"new_file_roots":[]},"references":["implementation.md#03"],"targeted_test":"$bin/test-03"}
]}
EOF
  local t
  for t in design impl; do
    bash .claude/skills/feature/scripts/consensus-loop.sh "$t" > "$SIDE_DIR/consensus-$t.log" 2>&1 || { cat "$SIDE_DIR/consensus-$t.log" >&2; die "$side: $t 합의 PASS 체크포인트 생성 실패"; }
  done
  : > "$CLI_LOG"
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
  touch "$MOCK_STATE/fail-test-01"

  ND="$repo/.agent-work/native-agent"; MAIN_TR="$SIDE_DIR/transcripts/main-sess-main.jsonl"; : > "$MAIN_TR"; SIM_SEQ=0
  local rc n=0 req slot unit label file
  : > "$SIDE_DIR/rows.tsv"
  while :; do
    rc=0; bash .claude/skills/feature/scripts/feature-run.sh > "$SIDE_DIR/run.log" 2>&1 || rc=$?
    [ "$rc" = 42 ] || break
    [ "$n" -lt 12 ] || die "$side: 요청이 12회를 넘음 — 시나리오가 끝나지 않는다"
    n=$((n + 1))
    req="$(jq -r '.request_path' "$ND/pending.json")"
    slot="$(jq -r '.slot' "$req")"
    [ "$(jq -r '.role' "$req")" = WORKER ] || die "$side: 워커가 아닌 native 요청: $slot"
    unit="$(printf '%s' "$slot" | cut -d'|' -f2)"
    label="$unit:$(jq -r '.label' "$req" | sed -E 's/-[0-9]{8}-[0-9]{6}$//')"
    file="$OUT/$side/$n-$(printf '%s' "$label" | tr ':|/' '---').txt"
    cp "$(jq -r '.prompt_path' "$req")" "$file" || die "$side: payload 보존 실패"
    printf '%s\t%s\t%s\t%s\n' "$side" "$n" "$label" "$file" >> "$SIDE_DIR/rows.tsv"
    sim_agent "$req" "$unit" || die "$side: $label dispatch 실패"
  done
  [ "$rc" = 0 ] && [ "$(jq -r '.status' .agent-work/run-state.json)" = DONE ] \
    || die "$side: 시나리오가 DONE 으로 끝나지 않음 (rc $rc, $(jq -r '.status + " / " + (.reason // "")' .agent-work/run-state.json 2>/dev/null))"
  [ "$(grep -c '^test-01$' "$MOCK_LOG")" = 2 ] || die "$side: 첫 unit 의 targeted test 가 실패 1 + 통과 1 이 아님"
  ! grep -q '^claude\|codex WORKER' "$CLI_LOG" || die "$side: 워커에 CLI 가 불림: $(cat "$CLI_LOG")"
  cd "$TMP" || exit 1
}

# 메인 세션 + Claude Code 흉내(tests/smoke-native-worker.sh 의 sim_agent 와 같은 모양): req unit — Agent 가 그 unit 파일을 고치고 결과를 보고한다
sim_agent() {
  local req="$1" unit="$2" report out aid tr model effort intent tool prompt tu file
  intent="$(jq -r '.session_intent' "$req")"
  SIM_SEQ=$((SIM_SEQ + 1)); tu="toolu_sim_$SIM_SEQ"
  if [ "$intent" = RESUME ]; then
    tool=SendMessage
    out="$(jq -n --arg to "$(jq -r '.resume_agent_id' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$tu" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"SendMessage", tool_use_id:$tu, tool_input:{to:$to, message:$p}}' | "$HOOK")"
  else
    tool=Agent
    out="$(jq -n --arg t "$(jq -r '.agent_definition' "$req")" --arg p "$(jq -r '.dispatch_line' "$req")" --arg tu "$tu" --arg tp "$MAIN_TR" \
      '{hook_event_name:"PreToolUse", session_id:"sess-main", transcript_path:$tp, tool_name:"Agent", tool_use_id:$tu, tool_input:{subagent_type:$t, description:"sim", prompt:$p}}' | "$HOOK")"
  fi
  [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision')" = allow ] || { echo "sim: dispatch 거부됨: $out" >&2; return 1; }
  prompt="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.updatedInput | (.prompt // .message)')"
  aid="$(jq -r '.resume_agent_id // empty' "$req")"; [ -n "$aid" ] || aid="agentcompare$SIM_SEQ"
  tr="$SIDE_DIR/transcripts/agent-$aid.jsonl"
  model="$(jq -r '.model' "$req")"; effort="$(jq -r '.effort' "$req")"
  if [ "$tool" = Agent ]; then
    jq -n --arg tu "$tu" --arg a "$aid" --arg m "$model" --argjson i "$(printf '%s' "$out" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"Agent", tool_use_id:$tu, tool_input:$i, tool_response:{isAsync:true, status:"async_launched", agentId:$a, resolvedModel:$m, canContinueAgent:true}}' | "$HOOK"
  else
    jq -n --arg tu "$tu" --arg a "$aid" --argjson i "$(printf '%s' "$out" | jq -c '.hookSpecificOutput.updatedInput')" \
      '{hook_event_name:"PostToolUse", session_id:"sess-main", tool_name:"SendMessage", tool_use_id:$tu, tool_input:$i, tool_response:{success:true, message:("Resuming agent " + $a), resumedAgentId:$a, revivedAgentId:$a}}' | "$HOOK"
  fi
  # unit 호출이면 그 unit 의 파일, unit 밖 호출이면 마지막 unit 파일을 고친다
  case "$unit" in 01-*) file=src/u01.txt;; 02-*) file=src/u02.txt;; *) file=src/u03.txt;; esac
  echo "worker $SIM_SEQ" >> "$file"
  report="$(DONE_JSON_FOR "$unit")"
  { if [ "$tool" = SendMessage ]; then
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", isMeta:true, agentId:$a, sessionId:"sess-main", message:{role:"user", content:("The coordinator sent a message while you were working:\n" + $p + "\n" + "\n\nAddress this before completing your current task.")}}'
    else
      jq -nc --arg p "$prompt" --arg a "$aid" '{type:"user", agentId:$a, sessionId:"sess-main", message:{role:"user", content:$p}}'
    fi
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m1-" + ($a)), model:$m, stop_reason:"tool_use", usage:{input_tokens:10,cache_read_input_tokens:1000,cache_creation_input_tokens:100,output_tokens:50}, content:[{type:"tool_use", name:"Edit", input:{}}]}}'
    jq -nc --arg a "$aid" --arg m "$model" --arg e "$effort" --arg r "$report" \
      '{type:"assistant", agentId:$a, sessionId:"sess-main", requestedModel:$m, effort:$e, message:{id:("m2-" + ($a)), model:$m, stop_reason:"tool_use", usage:{input_tokens:5,cache_read_input_tokens:2000,cache_creation_input_tokens:0,output_tokens:70}, content:[{type:"tool_use", name:"SubagentHandback", input:{message:$r}}]}}'
  } >> "$tr"
  jq -n --arg a "$aid" --arg t "$(jq -r '.agent_definition' "$req")" --arg tp "$tr" \
    '{hook_event_name:"SubagentStop", session_id:"sess-main", agent_id:$a, agent_type:$t, agent_transcript_path:$tp, stop_hook_active:false}' | "$HOOK"
  [ "$(jq -r '.state' "$req")" = RESULT_READY ] || { echo "sim: 캡처되지 않음(state $(jq -r '.state' "$req"))" >&2; return 1; }
}

# 블록 표식별 bytes: 표식 줄(줄 머리의 접두사)부터 다음 블록 표식 또는 템플릿 본문 시작 줄("당신은 ") 직전까지.
# 닫는 표식([/이름])은 앞 블록에 속하고, 다른 블록 표식은 어디에 있든(다른 블록 안쪽 포함) 새 블록의 시작이다. 같은 규칙을 양쪽에 적용한다.
# 출력: payload bytes + 다섯 블록 bytes(탭 구분)
block_bytes() { # payload-file
  LC_ALL=C awk '
    function kind(l) {
      if (index(l, "[CORE RULES") == 1) return 1
      if (index(l, "[RULES RECHECK") == 1) return 2
      if (index(l, "[IMPLEMENTATION CONTEXT]") == 1) return 3
      if (index(l, "[REFERENCE CODE") == 1) return 4
      if (index(l, "[CHECK PLAN") == 1) return 5
      return 0
    }
    { total += length($0) + 1 }
    index($0, "당신은 ") == 1 { cur = 0; next }
    { k = kind($0); if (k) cur = k; if (cur) sum[cur] += length($0) + 1 }
    END { printf "%d\t%d\t%d\t%d\t%d\t%d\n", total, sum[1] + 0, sum[2] + 0, sum[3] + 0, sum[4] + 0, sum[5] + 0 }' "$1"
}

run_side base "$BASE_ROOT/.claude/skills/feature" "$BASE_ROOT/.claude/hooks" || exit 1
run_side current "$PROJECT_SRC/.claude/skills/feature" "$PROJECT_SRC/.claude/hooks" || exit 1

TSV="$OUT/summary.tsv"
printf 'side\tseq\tlabel\tpayload_bytes\tcore_rules\trules_recheck\timplementation_context\treference_code\tcheck_plan\n' > "$TSV"
for side in base curr; do
  while IFS="$(printf '\t')" read -r s seq label file; do
    printf '%s\t%s\t%s\t%s\n' "$s" "$seq" "$label" "$(block_bytes "$file")" >> "$TSV"
  done < "$TMP/$side/rows.tsv"
done
for side in base current; do
  awk -F'\t' -v s="$side" 'NR > 1 && $1 == s { c++; for (i = 4; i <= 9; i++) t[i] += $i }
    END { printf "%s\ttotal\tcalls=%d", s, c; for (i = 4; i <= 9; i++) printf "\t%d", t[i] + 0; printf "\n" }' "$TSV" >> "$TSV"
done
{
  echo "렌더링 입력 비교 — 비용 절감의 증명이 아니다(모델·캐시 미반영)"
  echo "기준: $BASE_ROOT  ·  현재: $PROJECT_SRC  ·  fixture: unit 3개, 첫 unit targeted test 1회 실패 → test-fix 1회. 단위 bytes."
  echo "base 호출 수 $(awk -F'\t' 'NR > 1 && $1 == "base" && $2 != "total"' "$TSV" | wc -l | tr -d ' ') · current 호출 수 $(awk -F'\t' 'NR > 1 && $1 == "current" && $2 != "total"' "$TSV" | wc -l | tr -d ' ')"
  echo
  column -t -s "$(printf '\t')" "$TSV"
} > "$OUT/summary.txt"
cat "$OUT/summary.txt"
echo "payload: $OUT/base · $OUT/current"
