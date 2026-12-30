#!/usr/bin/env bash
# Shared consensus project with deterministic design and implementation blockers. Source only.
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-escalation-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID
source "$PROJECT_SRC/tests/contract-fixture.sh"
FC() { "$SKILL_SRC/bin/feature-contract" "$@"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"true\"|; s|^LINT_CMD=.*|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
set_max_rounds() { sed -i.bak "s/^MAX_SPEC_ROUNDS=.*/MAX_SPEC_ROUNDS=$1/" "$CFG" && rm -f "$CFG.bak"; }
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base 01" > src/u01.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
LOOP=".claude/skills/feature/scripts/consensus-loop.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT" CONTRACT_FEATURE_ID=smoke-esc
mkdir -p "$MOCK_STATE"

# --- 공용 mock CLI. 검증자는 프롬프트로 target(design|impl)을 가리고 $MOCK_STATE/verdicts-<target> 의 첫 줄을 1회 소비한다(없으면 PASS).
#     모드: PASS | ASK(B-01 ASK_USER) | ASK2(B-01 ASK_USER + B-02 REVISE_DOC) | BLOCK <최소 계약 문구>(B-01 REVISE_DOC) | CRASH. 편집 역할(디자이너)은 아무것도 고치지 않는다 ---
cat > "$TMP/bin/mock-cli" <<'EOF'
#!/usr/bin/env bash
cli="$(basename "$0")"
out=""; schema=""; prompt=""; editing=0
while [ "$#" -gt 0 ]; do case "$1" in
  exec|-p|--json) shift;;
  -o) out="$2"; shift 2;;
  --output-schema) schema="$(cat "$2")"; shift 2;;
  --json-schema) schema="$2"; shift 2;;
  --sandbox) [ "$2" = workspace-write ] && editing=1; shift 2;;
  --permission-mode) editing=1; shift 2;;
  -m|-c|--model|--effort|--output-format|--tools|--allowedTools|--disallowedTools|--append-system-prompt|--session-id|--resume) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
[ "$cli" = codex ] && printf '{"type":"thread.started","thread_id":"mock-thread-%s"}\n' "$$"
emit() { if [ "$cli" = codex ]; then if [ -n "$out" ]; then printf '%s\n' "$1" > "$out"; else printf '%s\n' "$1"; fi; else printf '{"structured_output":%s,%s}\n' "$1" "$usage"; fi; }
case "$schema" in
  *'"blocking_issues"'*) role=validator;;
  *'"issues"'*) role=reviewer;;
  *'"context_updates"'*) role=worker;;
  "") [ "$editing" = 1 ] && role=editor || role="";;
  *) role="";;
esac
[ -n "$role" ] || { echo "UNKNOWN-ROLE" >> "$MOCK_LOG"; exit 1; }
# 사례 8·10: 워커는 [UNIT CONTRACT] 의 unit 에 한 줄(undecided-NN 표식이면 DOC_GAP 미결정), [UNIT SCOPE] 에 src/domain.txt 가 들어오면 그 파일도 만든다. 리뷰어는 APPROVE
if [ "$role" = reviewer ]; then echo "reviewer" >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0; fi
if [ "$role" = worker ]; then
  unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"; n="${unit%%-*}"
  echo "worker $unit" >> "$MOCK_LOG"; echo "worker $unit" >> "src/u$n.txt"
  ! printf '%s' "$prompt" | grep -m1 '^\[UNIT SCOPE\] ' | grep -q '"src/domain.txt"' || echo "domain" > src/domain.txt
  if [ -f "$MOCK_STATE/undecided-$n" ]; then
    mv "$MOCK_STATE/undecided-$n" "$MOCK_STATE/undecided-$n.used"
    emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"상태 전이 위치","options":["서비스","도메인 객체"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n")"; exit 0
  fi
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
if [ "$role" = editor ]; then echo "editor" >> "$MOCK_LOG"; if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0; fi
target=unknown
if printf '%s' "$prompt" | grep -q 'You are the implementation validator'; then target=impl; elif printf '%s' "$prompt" | grep -q 'You are the design validator'; then target=design; fi
q="$MOCK_STATE/verdicts-$target"; mode=PASS
if [ -s "$q" ]; then mode="$(head -1 "$q")"; tail -n +2 "$q" > "$q.tmp"; mv "$q.tmp" "$q"; fi
echo "validator $target" >> "$MOCK_LOG"
origin=ROUND_1; prev=""
if printf '%s' "$prompt" | grep -q '(closing review)'; then origin=UNRESOLVED_PREVIOUS; prev=B-01; fi
ask='{"id":"B-01","action":"ASK_USER","category":"POLICY_UNDECIDED","change_relation":"INTRODUCED_BY_FEATURE","evidence_type":"UNDECIDED_CHOICE","basis_refs":["contract:REQ-001"],"conflict_refs":[],"code_refs":[],"reachable_scenario":"","impact":"정책에 따라 동작이 갈림","why_blocks_now":"w","minimum_contract_needed":"","user_question":"어느 정책?","options":["a","b"],"origin":"ROUND_1","previous_issue_id":"","revision_ref":""}'
revise() { # id minimum_contract origin previous_issue_id
  jq -nc --arg id "$1" --arg m "$2" --arg o "$3" --arg p "$4" '{id:$id, action:"REVISE_DOC", category:"REQUIREMENT_MISSING", change_relation:"INTRODUCED_BY_FEATURE", evidence_type:"DIRECT_MISMATCH",
    basis_refs:["contract:REQ-001"], conflict_refs:["contract:DES-001"], code_refs:[], reachable_scenario:"", impact:"요구 누락", why_blocks_now:"w", minimum_contract_needed:$m,
    user_question:"", options:[], origin:$o, previous_issue_id:$p, revision_ref:""}'
}
case "$mode" in
  PASS) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}";;
  CHARTS) jq -nc --argjson v "$MOCK_VALIDATOR_CONTRACT" --argjson ask "$ask" '
    {schema_version:$v,verdict:"BLOCK",blocking_issues:[$ask + {id:"R-001",basis_refs:["contract:DES-001"],
      user_question:"Should guests be able to edit charts?",options:["Yes","No, guests must never edit charts."]}]}' > "$MOCK_STATE/charts.json"
    emit "$(cat "$MOCK_STATE/charts.json")";;
  ASK) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[$ask]}";;
  ASK2) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[$ask,$(revise B-02 "오류 응답 계약을 명시한다" ROUND_1 "")]}";;
  ASK5)
    emit "$(jq -nc --argjson v "$MOCK_VALIDATOR_CONTRACT" --argjson a "$ask"       --argjson b "$(revise B-02 '오류 응답 계약을 명시한다' ROUND_1 '')"       --argjson c "$(revise B-03 '정적 전제 검증' ROUND_1 '')"       --argjson d "$(revise B-04 '인수 테스트 정합' ROUND_1 '')"       --argjson e "$(revise B-05 '의존 구현 근거' ROUND_1 '')"       '{schema_version:$v,verdict:"BLOCK",blocking_issues:[$a,$b,$c,$d,$e]}')";;
  ASK_POLICIES2)
    second="$(jq -c '.id="B-02" | .user_question="오류 응답 계약을 명시한다" | .options=["수용","기각 — 기존 공통 오류 응답을 그대로 쓴다"]' <<< "$ask")"
    emit "$(jq -nc --argjson v "$MOCK_VALIDATOR_CONTRACT" --argjson a "$ask" --argjson b "$second" '{schema_version:$v,verdict:"BLOCK",blocking_issues:[$a,$b]}')";;
  MIXED_PASS)
    printf '%s' "$prompt" | grep -q 'UNRESOLVED TECHNICAL CLAIMS AFTER USER POLICY ANSWER' &&
      printf '%s' "$prompt" | grep -q '오류 응답 계약을 명시한다' &&
      printf '%s' "$prompt" | grep -q '정적 전제 검증' &&
      printf '%s' "$prompt" | grep -q '인수 테스트 정합' &&
      printf '%s' "$prompt" | grep -q '의존 구현 근거' || exit 1
    emit "$(jq -nc --argjson v "$MOCK_VALIDATOR_CONTRACT" '{schema_version:$v,verdict:"PASS",blocking_issues:[]}')";;
  BLOCK*) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[$(revise B-01 "${mode#BLOCK }" "$origin" "$prev")]}";;
  CRASH) exit 1;;
esac
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"; cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

N=0; UD=0
fresh() { # max_rounds — 새 피처 상태(이전 산출물은 옮겨 둔다): 정본(IMPL) + 빈 원장
  N=$((N + 1))
  [ ! -d .agent-work ] || mv .agent-work "$TMP/old-work-$N"
  mkdir -p "$TMP/old-state-$N"; mv "$MOCK_STATE"/* "$TMP/old-state-$N/" 2>/dev/null
  [ ! -e conventions.md ] || mv conventions.md "$TMP/old-conventions-$N"
  mkdir -p .agent-work/reviews
  printf '{"feature":"smoke-esc"}\n' > .agent-work/feature.json
  contract_fixture_impl "$TMP/repo" smoke-esc "01-intake:src/u01.txt:tests/u01.sh" && contract_fixture_accept "$TMP/repo" smoke-esc 1 || fail "fresh: 정본 준비 실패"
  set_max_rounds "${1:-1}"
}
verdicts() { printf '%s\n' "${@:2}" > "$MOCK_STATE/verdicts-$1"; } # target mode...
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
run_loop() { : > "$MOCK_LOG"; bash "$LOOP" "$1" > "$TMP/loop.log" 2>&1; echo $?; }
lstatus() { jq -r '.status' .agent-work/state.json; }
calls() { paste -sd'|' "$MOCK_LOG"; }
count() { grep -c "^$1" "$MOCK_LOG" 2>/dev/null || true; }
esc() { jq -r "$2" ".agent-work/user-escalation-resume-$1.json"; } # target filter
cfg() { ( source "$LOADER"; "$@" ); }
answer() { # scope key question answer — 원장에 USER_DECISION(link ESCALATION) append
  UD=$((UD + 1))
  CONTRACT_FIXTURE_QUESTION="$3" CONTRACT_FIXTURE_ANSWER="$4" contract_fixture_decision "$TMP/repo" "$(printf 'UD-%03d' "$UD")" "$1" ESCALATION "$2"
}
answer_nolink() { UD=$((UD + 1)); CONTRACT_FIXTURE_QUESTION="$2" CONTRACT_FIXTURE_ANSWER="$3" contract_fixture_decision "$TMP/repo" "$(printf 'UD-%03d' "$UD")" "$1"; } # scope question answer
redraft() { # jq-filter — 정본을 바꾼 오케스트레이터 초안을 러너의 수용 함수로 받는다
  jq "$1" .agent-work/feature-contract.json > "$TMP/next.json" && FC encode "$TMP/next.json" > .agent-work/contract-draft.toon \
    && FC canon --sha .agent-work/feature-contract.json > .agent-work/contract-draft.base && contract_fixture_accept "$TMP/repo" smoke-esc 1 || fail "초안 수용 실패: $1"
}
no_models() { [ ! -s "$MOCK_LOG" ] || fail "$1: 모델이 호출됨: $(calls)"; }
waiting() { # name target reason
  local rc; rc="$(run_loop "$2")"
  [ "$rc" -eq 2 ] && [ "$(lstatus)" = "$3" ] && [ "$(esc "$2" .next_step)" = WAITING_USER ] || { tail -10 "$TMP/loop.log"; fail "$1: 대기(exit 2/$3/WAITING_USER)가 아님 ($rc/$(lstatus)/$(esc "$2" .next_step))"; }
  no_models "$1"
}

event_fp() { cfg _decision_record_event ESCALATION "$1" | jq -r .fingerprint; } # target → 지금 대기의 이벤트 식별자
guided() { # 이름 출력-파일 target 열린-key… — 안내의 기록 명령과 채운 입력이 정확히 한 번, 손으로 원장 줄을 append 하라는 지시 없음
  local name="$1" file="$2" target="$3"; shift 3
  [ "$(grep -oF -- '--record-decision <입력 파일>' "$file" | grep -c .)" = 1 ] && ! grep -qE 'append 한 USER_DECISION|한 줄씩 append|"type":"USER_DECISION"' "$file" || { cat "$file"; fail "$name: 기록 안내가 한 번이 아니거나 손으로 쓰는 지시가 남음"; }
  sed -n 's/^.*입력: \({"version":1.*}\)$/\1/p' "$file" > "$TMP/guided.json"
  jq -e --arg t "$target" --arg fp "$(event_fp "$target")" --arg keys "$*" '.event == {kind:"ESCALATION", target:$t, fingerprint:$fp} and ([.answers[].key] | join(" ")) == $keys' "$TMP/guided.json" >/dev/null \
    || fail "$name: 채운 입력이 다름: $(cat "$TMP/guided.json")"
}
