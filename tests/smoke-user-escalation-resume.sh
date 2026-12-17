#!/usr/bin/env bash
# =============================================================
# 스모크: 합의 단계 사용자 에스컬레이션 수리 — 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별), 임시 저장소
# 파일 경로: tests/smoke-user-escalation-resume.sh
# 사용법: bash tests/smoke-user-escalation-resume.sh
#
# 불변식: design/impl 합의의 사용자 에스컬레이션(ASK_USER / DEADLOCK / MAX_ROUNDS_EXCEEDED)에 대한 명시적 사용자 결정은 최종이다.
#   모든 blocker 에 대해 원장(decisions.jsonl)에 USER_DECISION(scope=<target>, link{ESCALATION, <id>}, 질문 문구 포함)이 발생 뒤 append 되면
#   그 단계의 검증자·디자이너 호출 0회로 다음 단계로 간다. USER_RESOLVED 는 검증자 PASS 가 아니다 — consensus-<target>.json·리뷰 JSON 을 위조하지 않는다.
#   계약은 tests/contract-fixture.sh 로 쓰고 계약 변경은 러너의 초안 수용 함수로 한다.
# 사례:
#   1. design ASK_USER → 답 없는 재실행·link 없음·다른 scope·다른 key·질문 문구 불일치·발생 전에 기록된 답·계약 미반영(docs_unsynced)은 모델 0회 대기,
#      placeholder 답 줄은 원장 게이트가 거부(JOURNAL_PLACEHOLDER, 모델 0회 — 오케스트레이터가 그 새 줄을 고친다)
#      → 답 + design 절 반영 → design 검증자/디자이너 0회 USER_RESOLVED(답 = 원장 결정 id), 루프 단독 재실행도 0회, 러너는 design 검증자 없이 impl 합의로 간다
#   2. impl ASK_USER(blocker 2개: ASK_USER + REVISE_DOC) → 하나만 답하면 모델 0회 대기 → 전부 답 → impl 검증자/디자이너 0회 USER_RESOLVED
#   3. design/impl 각각 DEADLOCK · MAX_ROUNDS_EXCEEDED 도 같은 우회(마지막 실제 리뷰 보존, state.json.review)
#   7. 잘못된 우회 차단: 대기 중 request 절 / conventions.md / units 절 / 원장 기존 줄 변경 → SUPERSEDED + Round 1 재합의,
#      수리 뒤 계약 추가 변경·계약 버전 변경·리뷰 JSON 변조·손으로 만든 USER_RESOLVED → 무효
#   8. impl 사용자 수리 뒤 워커 DOC_GAP → 사용자 답(원장) + DEC 반영 → 기존 doc-gap 직접 재개(검증자 0회, base_kind=USER_RESOLVED) → DONE
#  10. impl 사용자 수리 위 unit 워커 gap 의 범위 확장(답 USER_DECISION 의 scope_extension) → 검증자 0회로 DONE, 밑바탕 provenance·impl 수리 체크포인트 불변
#  11. --record-decision: detail 의 입력으로 blocker 답을 기록(모두 또는 전무) → 재전송·replaces·거부·중단 → 기존 경로로 USER_RESOLVED
# =============================================================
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
  ASK) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[$ask]}";;
  ASK2) emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[$ask,$(revise B-02 "오류 응답 계약을 명시한다" ROUND_1 "")]}";;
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

# ===== 사례 1: design ASK_USER =====
fresh; verdicts design ASK
answer design B-01 "어느 정책?" "a"   # 발생 전에 기록된 답 — 인정되지 않는다
rc="$(run_loop design)"
[ "$rc" -eq 2 ] && [ "$(lstatus)" = ASK_USER ] && [ "$(calls)" = "validator design" ] || { tail -20 "$TMP/loop.log"; fail "1: exit 2/ASK_USER 기대, 실제 $rc/$(lstatus) / $(calls)"; }
REVIEW_1="$(esc design .review)"
jq -e --argjson cv "$CONTRACT" '.version==2 and .target=="design" and .reason=="ASK_USER" and .next_step=="WAITING_USER" and .contract_version==$cv and (.issues|length)==1
  and .issues[0].id=="B-01" and .issues[0].question=="어느 정책?" and (.issues[0].options|length)==2 and .issues[0].basis_refs==["contract:REQ-001"]
  and .review_sha256!="" and .escalated.input_fingerprint!="" and .frozen_inputs_hash!="" and .journal_lines==1 and .journal_prefix_sha256!="" and .resolved_input_fingerprint==""' \
  .agent-work/user-escalation-resume-design.json >/dev/null || fail "1: 에스컬레이션 체크포인트 불일치: $(cat .agent-work/user-escalation-resume-design.json)"
grep -q -- '--record-decision' "$TMP/loop.log" && grep -qF '"answers":[{"key":"B-01","answer":"<답>"}]' "$TMP/loop.log" || fail "1: 보고문에 답 기록 명령과 입력이 없음"
guided 1 "$TMP/loop.log" design B-01
waiting "1(발생 전 답·재실행)" design ASK_USER
guided '1(대기)' "$TMP/loop.log" design B-01
grep '^\[STOP\] 사용자 결정 대기 중' "$TMP/loop.log" | grep -q -- '--record-decision' || fail "1(대기): 대기 안내가 기록 명령을 가리키지 않음"
answer_nolink design "어느 정책?" a;                    waiting "1(link 없음)" design ASK_USER
answer impl B-01 "어느 정책?" a;                        waiting "1(scope 불일치)" design ASK_USER
answer design B-99 "어느 정책?" a;                      waiting "1(key 불일치)" design ASK_USER
journal_n="$(awk 'END { print NR }' .agent-work/decisions.jsonl)"
answer design B-01 "어느 정책?" "<답>"; rc="$(run_loop design)"
[ "$rc" -eq 1 ] && grep -q 'JOURNAL_PLACEHOLDER' "$TMP/loop.log" && [ "$(esc design .next_step)" = WAITING_USER ] \
  || { tail -10 "$TMP/loop.log"; fail "1(플레이스홀더 답): 원장 게이트 거부(exit 1·JOURNAL_PLACEHOLDER)가 아님 ($rc/$(esc design .next_step))"; }
no_models "1(플레이스홀더 답)"
awk -v n="$journal_n" 'NR <= n' .agent-work/decisions.jsonl > "$TMP/journal.fixed" && mv "$TMP/journal.fixed" .agent-work/decisions.jsonl   # 오케스트레이터가 자기 새 줄을 고친다
answer design B-01 "다른 질문" a;                       waiting "1(질문 불일치)" design ASK_USER
[ "$(esc design '.answers|length')" -eq 0 ] || fail "1: 잘못된 답이 기록됨"
answer design B-01 "어느 정책?" a; GOOD_UD="$(printf 'UD-%03d' "$UD")"
waiting "1(계약 미반영)" design ASK_USER
jq -e '.docs_unsynced==true and .unanswered==""' .agent-work/state.json >/dev/null || fail "1(계약 미반영): docs_unsynced 가 아님: $(cat .agent-work/state.json)"
pass "1: design ASK_USER → 답 없음·발생 전 답·link 없음·scope/key/질문 불일치·계약 미반영은 모델 0회로 대기, 플레이스홀더 답 줄은 원장 게이트 거부(모델 0회)"
redraft '.design.contracts[0].statement += " Policy a (user decision B-01)."'
rc="$(run_loop design)"
[ "$rc" -eq 0 ] && [ "$(lstatus)" = USER_RESOLVED ] || { tail -10 "$TMP/loop.log"; fail "1: 답 + 반영 뒤 USER_RESOLVED exit 0 이 아님 ($rc/$(lstatus))"; }
no_models "1(수리)"
jq -e --arg d "$GOOD_UD" '.next_step=="USER_RESOLVED" and .resolved_input_fingerprint!="" and .answers==[{"id":"B-01","decision":$d}]' .agent-work/user-escalation-resume-design.json >/dev/null \
  || fail "1: USER_RESOLVED 기록이 원장 결정 id 가 아님: $(cat .agent-work/user-escalation-resume-design.json)"
[ "$(jq -r .next_step .agent-work/consensus-design.json)" != PASS ] || fail "1: consensus-design.json 이 PASS 로 위조됨"
cfg consensus_pass_current design && fail "1: 사용자 수리가 검증자 PASS 로 판정됨"
jq -e '.verdict=="BLOCK"' "$REVIEW_1" >/dev/null || fail "1: 리뷰 JSON 의 BLOCK 이 덮어써짐"
rc="$(run_loop design)"; [ "$rc" -eq 0 ] && [ "$(lstatus)" = USER_RESOLVED ] || fail "1: 루프 단독 재실행이 USER_RESOLVED exit 0 이 아님 ($rc)"; no_models "1(루프 재실행)"
verdicts impl CRASH
rc="$(run_runner)"
[ "$(calls)" = "validator impl" ] || { tail -20 "$TMP/run.log"; fail "1: 러너가 design 검증자 없이 impl 합의로 가지 않음 (rc $rc / $(calls))"; }
pass "1: 답 + design 절 반영 → design 검증자·디자이너 0회 USER_RESOLVED(PASS 아님), 루프 재실행 0회, 러너는 impl 합의로 진행"

# ===== 사례 2: impl ASK_USER (blocker 2개) =====
fresh; verdicts impl ASK2
rc="$(run_loop impl)"
[ "$rc" -eq 2 ] && [ "$(lstatus)" = ASK_USER ] && [ "$(esc impl '[.issues[].id]|join(",")')" = "B-01,B-02" ] || { tail -20 "$TMP/loop.log"; fail "2: impl ASK_USER(B-01,B-02) 기대, 실제 $rc/$(lstatus)"; }
answer impl B-01 "어느 정책?" b
redraft '.approach.decisions[0].contract += " Policy b."'
waiting "2(일부 답)" impl ASK_USER
guided '2(일부 답)' "$TMP/loop.log" impl B-02
jq -e '.unanswered=="B-02"' .agent-work/state.json >/dev/null || fail "2(일부 답): 미답 blocker 가 B-02 가 아님"
answer impl B-02 "오류 응답 계약을 명시한다" "기각 — 기존 공통 오류 응답을 그대로 쓴다"
rc="$(run_loop impl)"
[ "$rc" -eq 0 ] && [ "$(lstatus)" = USER_RESOLVED ] && [ "$(esc impl '.answers|length')" -eq 2 ] || { tail -10 "$TMP/loop.log"; fail "2: 전부 답한 뒤 USER_RESOLVED 가 아님 ($rc)"; }
no_models "2(수리)"
[ "$(jq -r .next_step .agent-work/consensus-impl.json)" != PASS ] || fail "2: consensus-impl.json 이 PASS 로 위조됨"
pass "2: impl ASK_USER — 일부 답은 모델 0회 대기, 전부 답하면 impl 검증자·디자이너 0회 USER_RESOLVED"

# ===== 사례 3: DEADLOCK · MAX_ROUNDS_EXCEEDED × design · impl =====
for target in design impl; do
  for kind in DEADLOCK MAX_ROUNDS_EXCEEDED; do
    if [ "$kind" = DEADLOCK ]; then fresh 2; verdicts "$target" "BLOCK 같은 불변식" "BLOCK 같은 불변식"
    else fresh 1; verdicts "$target" "BLOCK 불변식 v1" "BLOCK 불변식 v2"; fi
    rc="$(run_loop "$target")"
    [ "$rc" -eq 2 ] && [ "$(lstatus)" = "$kind" ] || { tail -20 "$TMP/loop.log"; fail "3($target/$kind): exit 2/$kind 기대, 실제 $rc/$(lstatus)"; }
    [ "$(calls)" = "validator $target|editor|validator $target" ] || fail "3($target/$kind): 호출 불일치: $(calls)"
    review="$(esc "$target" .review)"
    [ "$review" = ".agent-work/reviews/validator-$target-round-02.json" ] && [ "$(jq -r .review .agent-work/state.json)" = "$review" ] && [ "$(esc "$target" .reason)" = "$kind" ] \
      && [ "$(esc "$target" '.issues[0].id')" = B-01 ] && [ "$(esc "$target" .round)" -eq 2 ] || fail "3($target/$kind): 마지막 실제 리뷰가 보존되지 않음"
    [ "$(jq -r .next_step ".agent-work/consensus-$target.json")" = VALIDATOR_PENDING ] || fail "3($target/$kind): 합의 체크포인트 상태가 예상과 다름"
    waiting "3($target/$kind, 답 없음)" "$target" "$kind"
    answer "$target" B-01 "$(esc "$target" '.issues[0].question')" "기각 — 요구 범위 밖"
    rc="$(run_loop "$target")"
    [ "$rc" -eq 0 ] && [ "$(lstatus)" = USER_RESOLVED ] || { tail -10 "$TMP/loop.log"; fail "3($target/$kind): 답 뒤 USER_RESOLVED exit 0 이 아님 ($rc)"; }
    no_models "3($target/$kind, 수리)"
    jq -e '.verdict=="BLOCK"' "$review" >/dev/null || fail "3($target/$kind): 리뷰 BLOCK 이 덮어써짐"
  done
done
pass "3: design/impl × DEADLOCK/MAX_ROUNDS_EXCEEDED — 마지막 리뷰 보존, 답 전 모델 0회, 답 뒤(계약 변경 없이 기각) 검증자·디자이너 0회 USER_RESOLVED"

# ===== 사례 3b: 답이 다 있는 대기 에스컬레이션의 미리 보기(--contract-impact) — 다음 실행처럼 검증자 없이 수리된다고 보고한다 =====
fresh 1; verdicts design "BLOCK 불변식 v1" "BLOCK 불변식 v2"
rc="$(run_loop design)"; [ "$rc" -eq 2 ] && [ "$(lstatus)" = MAX_ROUNDS_EXCEEDED ] || { tail -20 "$TMP/loop.log"; fail "3b: design MAX_ROUNDS_EXCEEDED 기대, 실제 $rc/$(lstatus)"; }
answer design B-01 "$(esc design '.issues[0].question')" "수용 — 불변식을 design 절에 적는다"
redraft '.design.contracts[0].statement += " Invariant stated (user decision B-01)."'
[ "$(esc design .next_step)" = WAITING_USER ] && [ "$(cfg consensus_next_action design)" = RESOLVES_WITHOUT_VALIDATOR ] || fail "3b: 답·반영 뒤 design 다음 동작이 RESOLVES_WITHOUT_VALIDATOR 가 아님: $(cfg consensus_next_action design)"
: > "$MOCK_LOG"; bash "$RUN" --contract-impact > "$TMP/impact3b.log" 2>&1 || { cat "$TMP/impact3b.log"; fail "3b: --contract-impact 실패"; }
no_models "3b(미리 보기)"
grep -q '^  design: .*검증자·디자이너 없이 사용자 수리(USER_RESOLVED)로 넘어간다' "$TMP/impact3b.log" && ! grep -q 'design 검증자부터 다시 돈다' "$TMP/impact3b.log" \
  && ! grep -qE '요약: 검증자 재합의 [^/]*design' "$TMP/impact3b.log" || { cat "$TMP/impact3b.log"; fail "3b: 미리 보기가 답이 다 있는 design 에스컬레이션을 검증자 재실행으로 보고함"; }
verdicts impl CRASH
rc="$(run_runner)"
[ "$(count 'validator design')" = 0 ] && [ "$(count editor)" = 0 ] && [ "$(esc design .next_step)" = USER_RESOLVED ] || { tail -20 "$TMP/run.log"; fail "3b: 다음 일반 실행이 design 검증자·디자이너를 불렀거나 수리되지 않음 (rc $rc / $(calls))"; }
pass "3b: 답·반영이 끝난 design MAX_ROUNDS 대기 — 미리 보기는 검증자 재실행이 아니라 검증자 없는 수리로 보고하고(재합의 요약에 없음), 다음 일반 실행도 design 검증자·디자이너 0회로 수리"

# ===== 사례 7: 잘못된 우회 차단 =====
fresh; verdicts design ASK; rc="$(run_loop design)"; [ "$rc" -eq 2 ] || fail "7-a: 전제 실패"
answer design B-01 "어느 정책?" a; redraft '.request.requirements[0].statement += " New."'
rc="$(run_loop design)"
[ "$rc" -eq 0 ] && [ "$(calls)" = "validator design" ] && [ "$(esc design .next_step)" = SUPERSEDED ] && [ "$(lstatus)" = PASS ] \
  || { tail -10 "$TMP/loop.log"; fail "7-a: request 절 변경이 사용자 결정으로 우회됨 ($rc / $(calls) / $(esc design .next_step))"; }
fresh; verdicts design ASK; rc="$(run_loop design)"; [ "$rc" -eq 2 ] || fail "7-b: 전제 실패"
answer design B-01 "어느 정책?" a; printf '# conventions\n- 규칙\n' > conventions.md
rc="$(run_loop design)"
[ "$(calls)" = "validator design" ] && [ "$(esc design .next_step)" = SUPERSEDED ] || fail "7-b: conventions 변경이 우회됨 ($(calls) / $(esc design .next_step))"
fresh; answer_nolink design "기존 결정" "기존 답"; verdicts design ASK; rc="$(run_loop design)"; [ "$rc" -eq 2 ] || fail "7-c: 전제 실패"
sed -i.bak 's/기존 답/고친 답/' .agent-work/decisions.jsonl && rm -f .agent-work/decisions.jsonl.bak; answer design B-01 "어느 정책?" a
rc="$(run_loop design)"
[ "$(calls)" = "validator design" ] && [ "$(esc design .next_step)" = SUPERSEDED ] || fail "7-c: 원장 기존 줄 수정이 우회됨 ($(calls) / $(esc design .next_step))"
fresh; verdicts impl ASK; rc="$(run_loop impl)"; [ "$rc" -eq 2 ] || fail "7-d: 전제 실패"
answer impl B-01 "어느 정책?" a; redraft '.units[0].goal += " (확장)"'
rc="$(run_loop impl)"
[ "$(count 'validator impl')" -eq 1 ] && [ "$(esc impl .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/loop.log"; fail "7-d: units 절 변경이 우회됨 ($(calls) / $(esc impl .next_step))"; }
fresh; verdicts design ASK; rc="$(run_loop design)"; [ "$rc" -eq 2 ] || fail "7-e: 전제 실패"
answer design B-01 "어느 정책?" a; redraft '.design.contracts[0].statement += " Policy a."'
rc="$(run_loop design)"; [ "$rc" -eq 0 ] && [ "$(esc design .next_step)" = USER_RESOLVED ] || fail "7-e: 전제(USER_RESOLVED) 실패"
cfg consensus_stage_accepted design || fail "7-e: 전제 — 수리 직후 design 진입 권한이 없음"
( source "$LOADER"; VALIDATOR_CONTRACT_VERSION=$((VALIDATOR_CONTRACT_VERSION + 1)); user_escalation_resolved_current design ) && fail "7-f: 검증 계약 버전이 바뀌었는데 수리 상태가 유효함"
( source "$LOADER"; CONSENSUS_CHECKPOINT_VERSION=$((CONSENSUS_CHECKPOINT_VERSION + 1)); user_escalation_resolved_current design ) && fail "7-f: 체크포인트 버전이 바뀌었는데 수리 상태가 유효함"
review="$(esc design .review)"; cp "$review" "$TMP/review.keep"
jq '.verdict="PASS" | .blocking_issues=[]' "$TMP/review.keep" > "$review"
cfg user_escalation_resolved_current design && fail "7-g: 리뷰 JSON 이 변조됐는데 수리 상태가 유효함"
cp "$TMP/review.keep" "$review"; cfg user_escalation_resolved_current design || fail "7-g: 리뷰를 되돌렸는데 수리 상태가 복구되지 않음"
redraft '.design.contracts[0].statement += " Again."'
cfg consensus_stage_accepted design && fail "7-e: 수리 뒤 design 절을 또 바꿨는데 design 진입 권한이 유지됨"
printf '{"stage":"impl","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
verdicts impl CRASH
rc="$(run_runner)"
grep -q 'design 부터' "$TMP/run.log" && [ "$(count 'validator design')" -eq 1 ] && [ "$(esc design .next_step)" = SUPERSEDED ] || { tail -20 "$TMP/run.log"; fail "7-e: 수리 뒤 계약 변경이 design 재합의를 거치지 않음 ($(calls))"; }
fresh; verdicts design ASK; rc="$(run_loop design)"; [ "$rc" -eq 2 ] || fail "7-h: 전제 실패"
jq '.next_step="USER_RESOLVED"' .agent-work/user-escalation-resume-design.json > "$TMP/forged.json" && cp "$TMP/forged.json" .agent-work/user-escalation-resume-design.json
cfg consensus_stage_accepted design && fail "7-h: 답·수리 지문 없는 USER_RESOLVED 가 유효로 판정됨"
jq --arg fp "$(cfg consensus_pass_fingerprint design)" '.resolved_input_fingerprint=$fp' "$TMP/forged.json" > .agent-work/user-escalation-resume-design.json
cfg consensus_stage_accepted design && fail "7-h: 답 기록 없는 USER_RESOLVED 가 유효로 판정됨"
pass "7: request·conventions·units·원장 기존 줄 변경·수리 뒤 추가 변경·계약 버전 변경·리뷰 변조·손으로 만든 상태 → 우회 차단(정상 재합의 또는 무효)"

# ===== 사례 8: impl 사용자 수리 뒤 워커 DOC_GAP → 기존 doc-gap 직접 재개 =====
mkdir -p tests && printf '%s\n' '#!/usr/bin/env bash' 'echo test-01 >> "$MOCK_LOG"' > tests/u01.sh   # fixture targeted test(argv bash tests/u01.sh) — 워커 기준선 전부터 있는 파일
DONE_TAIL="worker 01-intake|test-01|reviewer"
fresh; verdicts impl ASK2
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = ASK_USER ] && [ "$(calls)" = "validator design|validator impl" ] || { tail -20 "$TMP/run.log"; fail "8: 전제(impl ASK_USER) 실패 — $rc / $(calls)"; }
answer impl B-01 "어느 정책?" b; redraft '.approach.decisions[0].contract += " Policy b."'
answer impl B-02 "오류 응답 계약을 명시한다" "기각 — 기존 공통 오류 응답을 그대로 쓴다"
touch "$MOCK_STATE/undecided-01"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = UNDECIDED ] && [ "$(calls)" = "worker 01-intake" ] || { tail -20 "$TMP/run.log"; fail "8: 수리 뒤 impl 검증자 0회·워커 DOC_GAP 기대, 실제 $rc / $(calls)"; }
[ "$(esc impl .next_step)" = USER_RESOLVED ] && [ "$(jq -r .next_step .agent-work/consensus-impl.json)" != PASS ] || fail "8: 전제 — impl USER_RESOLVED 가 아니거나 PASS 로 위조됨"
jq -e '.version==2 and .next_step=="WAITING_USER" and .origin=="worker" and .base_kind=="USER_RESOLVED" and .base_pass_fingerprint!="" and .gaps[0].key=="01-intake#1"' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "8: doc-gap 체크포인트의 밑바탕이 USER_RESOLVED 가 아님: $(cat .agent-work/doc-gap-resume.json)"
[ "$(jq -r .base_pass_fingerprint .agent-work/doc-gap-resume.json)" = "$(esc impl .resolved_input_fingerprint)" ] || fail "8: 밑바탕 지문이 impl 수리 지문과 다름"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = UNDECIDED ] || fail "8(답 없음): $rc"; no_models "8(답 없음)"
UD=$((UD + 1)); CONTRACT_FIXTURE_QUESTION='상태 전이 위치' CONTRACT_FIXTURE_ANSWER='도메인 객체' contract_fixture_decision "$TMP/repo" "$(printf 'UD-%03d' "$UD")" impl WORKER_GAP '01-intake#1'
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 '01-intake#1' && contract_fixture_accept "$TMP/repo" smoke-esc 1 || fail "8: gap DEC 수용 실패(대기 중 G1 제한)"
cfg user_escalation_resolved_current impl && fail "8: 전제 — gap 해결로 impl 입력이 바뀌었는데 수리 지문이 여전히 현재와 같음"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(jq -r .status .agent-work/run-state.json)" = DONE ] || { tail -30 "$TMP/run.log"; fail "8: exit 0/DONE 기대, 실제 $rc"; }
[ "$(calls)" = "$DONE_TAIL" ] || fail "8: 호출 순서 불일치(검증자·디자이너 0, 워커 → 테스트 → 리뷰): $(calls)"
[ "$(jq -r .next_step .agent-work/doc-gap-resume.json)" = RESOLVED ] && [ "$(esc impl .next_step)" = USER_RESOLVED ] && [ "$(jq -r .base_kind .agent-work/doc-gap-resume.json)" = USER_RESOLVED ] \
  || fail "8: doc-gap RESOLVED(밑바탕 USER_RESOLVED) / impl USER_RESOLVED 가 아님"
pass "8: impl 사용자 수리 → 워커 DOC_GAP → 원장 답 + DEC → 검증자 0회로 doc-gap 직접 재개(밑바탕 USER_RESOLVED 수용) → DONE"

# ===== 사례 10: impl 사용자 수리(USER_RESOLVED) 위의 unit 워커 gap 범위 확장 — 밑바탕 provenance 보존 =====
fresh; verdicts impl ASK
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = ASK_USER ] || fail "10: 전제(impl ASK_USER) 실패"
answer impl B-01 "어느 정책?" a; redraft '.approach.decisions[0].contract += " Policy a."'
touch "$MOCK_STATE/undecided-01"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "10: 전제(USER_RESOLVED 뒤 unit 01 gap) 실패 — $rc"; }
jq -e '.base_kind == "USER_RESOLVED"' .agent-work/doc-gap-resume.json >/dev/null || fail "10: 전제 — 밑바탕이 USER_RESOLVED 가 아님"
ESC_SHA="$(shasum -a 256 .agent-work/user-escalation-resume-impl.json | cut -c1-64)"
BASE="$(jq -c '{base_kind, base_consensus_review, base_consensus_round, base_pass_fingerprint}' .agent-work/doc-gap-resume.json)"
UD=$((UD + 1)); CONTRACT_FIXTURE_QUESTION='상태 전이 위치' CONTRACT_FIXTURE_ANSWER='도메인 객체' CONTRACT_FIXTURE_SCOPE_EXTENSION='[{"unit":"01-intake","paths":["src/domain.txt"]}]' \
  contract_fixture_decision "$TMP/repo" "$(printf 'UD-%03d' "$UD")" impl WORKER_GAP '01-intake#1'
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 '01-intake#1'
jq -n --arg fp "$(jq -r .gap_impl_fingerprint .agent-work/doc-gap-resume.json)" '{version:2, gap_tag:"01-intake#1", gap_impl_fingerprint:$fp, unit_files:{"01-intake":["src/domain.txt"]}}' > .agent-work/doc-gap-scope-extension.json
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(jq -r .status .agent-work/run-state.json)" = DONE ] || { tail -30 "$TMP/run.log"; fail "10: USER_RESOLVED 밑바탕 위의 범위 확장 → DONE 기대, 실제 $rc/$(jq -r .reason .agent-work/run-state.json)"; }
[ "$(calls)" = "$DONE_TAIL" ] || fail "10: 호출 순서 불일치(검증자·디자이너 0): $(calls)"
[ "$(jq -c '{base_kind, base_consensus_review, base_consensus_round, base_pass_fingerprint}' .agent-work/doc-gap-resume.json)" = "$BASE" ] || fail "10: doc-gap 밑바탕 provenance 가 바뀜: $(jq -c '{base_kind, base_consensus_review, base_pass_fingerprint}' .agent-work/doc-gap-resume.json)"
[ "$(shasum -a 256 .agent-work/user-escalation-resume-impl.json | cut -c1-64)" = "$ESC_SHA" ] && [ "$(esc impl .next_step)" = USER_RESOLVED ] || fail "10: impl 사용자 수리 체크포인트가 바뀜"
[ "$(jq -r .next_step .agent-work/consensus-impl.json)" != PASS ] || fail "10: consensus-impl.json 이 PASS 로 위조됨"
jq -e '.next_step == "RESOLVED" and .scope_extension.state == "APPLIED" and .resolved_impl_fingerprint != ""' .agent-work/doc-gap-resume.json >/dev/null || fail "10: 확장·해결 기록 불일치"
jq -e '.units[0].scope.files == ["src/domain.txt","src/u01.txt"]' .agent-work/implementation-units.lock.json >/dev/null && jq -e '.files == ["src/domain.txt","src/u01.txt"]' .agent-work/feature-scope.lock.json >/dev/null \
  || fail "10: manifest 확장 불일치"
[ -f src/domain.txt ] || fail "10: 확장된 범위의 파일을 워커가 만들지 못함"
cfg doc_gap_resolved_current && cfg impl_docs_accepted || fail "10: 확장 뒤 사용자 해결 지문이 현재 입력에 유효하지 않음"
for f in request design implementation approach decisions; do [ ! -e ".agent-work/$f.md" ] || fail "10: .agent-work/$f.md 가 생김"; done
pass "10: impl USER_RESOLVED 밑바탕 위 unit 워커 gap 범위 확장(scope_extension) → 검증자 0회로 DONE, 밑바탕(base_kind·리뷰·지문)·impl 수리 체크포인트 불변, PASS 위조 없음"

# ===== 사례 11: --record-decision 으로 에스컬레이션 답 기록 =====
record() { : > "$MOCK_LOG"; bash "$RUN" --record-decision "$1" > "$TMP/rec.log" 2>&1; echo $?; }
frozen_state() { local f; for f in decisions.jsonl feature-contract.json contract-state.json run-state.json last-result.json user-escalation-resume-impl.json; do if [ -f ".agent-work/$f" ]; then shasum -a 256 < ".agent-work/$f"; else echo MISSING; fi; done | paste -sd, -; }
fresh; verdicts impl ASK2
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(jq -r .reason .agent-work/run-state.json)" = ASK_USER ] || fail "11: 전제(impl ASK_USER) 실패"
grep -q '"type":"USER_DECISION"' .agent-work/run-state.json "$TMP/run.log" && fail "11: 안내가 손으로 채울 원장 줄을 출력함"
jq -r .detail .agent-work/run-state.json > "$TMP/detail.txt"; guided 11 "$TMP/detail.txt" impl B-01 B-02; cp "$TMP/guided.json" "$TMP/tpl.json"
jq -e --arg fp "$(event_fp impl)" '. == {version:1, feature_id:"smoke-esc", event:{kind:"ESCALATION", target:"impl", fingerprint:$fp}, answers:[{key:"B-01", answer:"<답>"}, {key:"B-02", answer:"<답>"}]}' "$TMP/tpl.json" >/dev/null \
  || fail "11: detail 의 입력에 event·지문·열린 key 가 채워져 있지 않음: $(cat "$TMP/tpl.json")"
refuse() { # label jq-식 문구
  local before rc; jq -c "$2" "$TMP/both.json" > "$TMP/bad.json"; before="$(frozen_state)"; rc="$(record "$TMP/bad.json")"
  [ "$rc" -eq 3 ] && grep -q 'reason=DECISION_INPUT_INVALID' "$TMP/rec.log" && grep -qF -- "$3" "$TMP/rec.log" && [ "$(frozen_state)" = "$before" ] || { tail -8 "$TMP/rec.log"; fail "11($1): 거부·상태 불변·사유 '$3' 기대, 실제 rc $rc"; }
  no_models "11($1)"
}
jq -c '.answers[0].answer = "b" | .answers[1] += {answer:"기각 — 기존 공통 오류 응답을 그대로 쓴다", source_kind:"USER_MESSAGE"}' "$TMP/tpl.json" > "$TMP/both.json"
refuse placeholder '.answers[0].answer = "<답>"' '플레이스홀더'
refuse stale '.event.fingerprint = "old"' 'event.fingerprint'
refuse target '.event.target = "design"' 'ESCALATION(design) 이벤트가 없다'
refuse extension '.answers[0].scope_extension = [{unit:"01-intake", paths:["src/a.txt"]}]' 'unit 워커 gap 의 답에만'
printf '# conventions\n- 규칙\n' > conventions.md; refuse premise . '전제가 깨졌다'; mv conventions.md "$TMP/old-conventions-11"
killed_record() { # 원장 교체(mv) 직전에 러너를 SIGKILL 한다
  ( mv() { case "$*" in *decisions.jsonl.record.tmp*) kill -9 $$;; *) command mv "$@";; esac; }
    export -f mv; bash "$RUN" --record-decision "$TMP/both.json" > "$TMP/rec.log" 2>&1; echo $? ) 2>/dev/null
}
rc="$(killed_record)"
[ "$rc" -eq 137 ] && [ ! -f .agent-work/decisions.jsonl ] || fail "11: 교체 전 중단이 두 답 중 일부를 남김 (rc $rc)"
rc="$(record "$TMP/both.json")"
[ "$rc" -eq 0 ] && grep -q 'status=DECISION_RECORDED' "$TMP/rec.log" || { cat "$TMP/rec.log"; fail "11: 두 blocker 기록 실패 (rc $rc)"; }
no_models "11(기록)"
jq -se '[.[] | [.id, .scope, .question, .answer, .link.kind, .link.key, .source.kind]] == [["UD-001","impl","어느 정책?","b","ESCALATION","B-01","ASK_USER_QUESTION"],
  ["UD-002","impl","오류 응답 계약을 명시한다","기각 — 기존 공통 오류 응답을 그대로 쓴다","ESCALATION","B-02","USER_MESSAGE"]] and .[0].options == ["a","b"] and (.[1] | has("options") | not)' .agent-work/decisions.jsonl >/dev/null \
  || fail "11: 기록된 줄 불일치: $(cat .agent-work/decisions.jsonl)"
[ "$(esc impl .next_step)" = WAITING_USER ] || fail "11: 기록만으로 에스컬레이션이 수리됨"
rc="$(record "$TMP/both.json")"; [ "$rc" -eq 0 ] && grep -q 'status=DECISION_UNCHANGED' "$TMP/rec.log" && [ "$(awk 'END { print NR }' .agent-work/decisions.jsonl)" -eq 2 ] || fail "11: 재전송이 중복 기록됨 (rc $rc)"
refuse changed '.answers[0].answer = "a"' '"replaces":"UD-001"'
jq -c '.answers[0] += {answer:"a", replaces:"UD-001"}' "$TMP/both.json" > "$TMP/rep.json"
rc="$(record "$TMP/rep.json")"; [ "$rc" -eq 0 ] && grep -q 'B-01 → UD-003' "$TMP/rec.log" && grep -q 'B-02 → UD-002' "$TMP/rec.log" && [ "$(awk 'END { print NR }' .agent-work/decisions.jsonl)" -eq 3 ] || { cat "$TMP/rec.log"; fail "11: 바뀐 답만 추가되지 않음 (rc $rc)"; }
waiting "11(계약 미반영)" impl ASK_USER
redraft '.approach.decisions[0].contract += " Policy a."'
rc="$(run_loop impl)"; [ "$rc" -eq 0 ] && [ "$(lstatus)" = USER_RESOLVED ] && [ "$(esc impl '[.answers[].decision] | join(",")')" = "UD-003,UD-002" ] || { tail -10 "$TMP/loop.log"; fail "11: 기록된 답으로 USER_RESOLVED 가 되지 않음 ($rc)"; }
no_models "11(수리)"
refuse resolved . '단계 USER_RESOLVED'
# 같은 계약·같은 질문으로 처음부터 다시 시작하면 입력 지문은 같지만 다른 대기다 — 이전 실행의 답은 붙지 않고, 새로 출력된 입력만 받는다
old_input_fp="$(esc impl .escalated.input_fingerprint)"; old_at="$(esc impl .recorded_at)"; cp .agent-work/user-escalation-resume-impl.json "$TMP/old-esc.json"
fresh; verdicts impl ASK2
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(esc impl .escalated.input_fingerprint)" = "$old_input_fp" ] && [ "$(esc impl .recorded_at)" != "$old_at" ] || fail "11(새 실행): 전제(입력 지문은 같고 기록 시각은 다른 대기) 실패"
# 기록 시각까지 같아도(같은 초) event_id 로 구분한다
jq --arg at "$old_at" '.recorded_at = $at' .agent-work/user-escalation-resume-impl.json > "$TMP/same-sec.json" && cp "$TMP/same-sec.json" .agent-work/user-escalation-resume-impl.json
jq -se '(.[0].event_id | type == "string" and . != "") and .[0].event_id != .[1].event_id and (.[0] | {recorded_at, reason, review, review_sha256, round, journal_lines, journal_prefix_sha256, issues, escalated}) == (.[1] | {recorded_at, reason, review, review_sha256, round, journal_lines, journal_prefix_sha256, issues, escalated})' \
  .agent-work/user-escalation-resume-impl.json "$TMP/old-esc.json" >/dev/null || fail "11(새 실행): 전제(event_id 만 다른 대기) 실패"
refuse restarted . 'event.fingerprint 가 이 대기의 것이 아니다'
grep -qF "$(event_fp impl)" "$TMP/rec.log" && fail "11(새 실행): 거부 사유가 바꿔 넣을 지문을 알려 준다"
waiting "11(새 실행 대기)" impl ASK_USER; guided "11(새 실행)" "$TMP/loop.log" impl B-01 B-02
jq -c '.answers[0].answer = "b" | .answers[1].answer = "기각"' "$TMP/guided.json" > "$TMP/both.json"
rc="$(record "$TMP/both.json")"; [ "$rc" -eq 0 ] && grep -q 'status=DECISION_RECORDED' "$TMP/rec.log" || { cat "$TMP/rec.log"; fail "11(새 실행): 다시 출력한 입력이 기록되지 않음 (rc $rc)"; }
pass "11: --record-decision — detail 의 입력으로 두 blocker 를 함께 기록(질문 원문·선택지), 재전송 추가 없음, 다른 답은 replaces, 전제·지문·대상 불일치 거부, 같은 계약으로 새로 시작한 대기에 이전 입력 거부, 기록만으로 수리되지 않고 일반 경로가 USER_RESOLVED"

rm -rf "$TMP"
echo "smoke-user-escalation-resume: 전부 통과"
