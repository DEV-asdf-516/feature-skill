#!/usr/bin/env bash
# Shared two-unit project with worker and reviewer gap outputs. Source only.
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-docgap-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=.*|LINT_CMD=\"echo full-lint >> $TMP/calls.log\"|" "$CFG" && rm -f "$CFG.bak"
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && for u in 01 02; do echo "base $u" > "src/u$u.txt"; done
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"
printf '%s\n' '#!/usr/bin/env bash' 'echo "test-$1" >> "$MOCK_LOG"' > "$TMP/bin/test-unit"; chmod +x "$TMP/bin/test-unit"

# --- 계약 fixture: 정본·원장(초안 수용) ---
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
FID=smoke-doc-gap
export CONTRACT_FEATURE_ID="$FID"
mkdir -p .agent-work/reviews && printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
contract_fixture_json "$FID" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-drop:src/u02.txt:$TMP/bin/test-unit" \
  | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"

# --- 공용 mock CLI (역할은 스키마로 판별). 리뷰어는 $MOCK_STATE/review-next 의 모드(DOCGAP|MIXED|APPROVE|CRASH)를 1회 소비하고 APPROVE 로 되돌린다 ---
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
role=""
case "$schema" in
  *'"blocking_issues"'*) role=validator;;
  *'"issues"'*) role=reviewer;;
  *'"context_updates"'*) role=worker;;
  "") [ "$editing" = 1 ] && role=editor;;
esac
[ -n "$role" ] || { echo "UNKNOWN-ROLE" >> "$MOCK_LOG"; exit 1; }
issue_base='"category":"UNDECIDED_APPROACH","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-001"],"code_refs":["src/u01.txt:L1-L1"],"reachable_scenario":"","impact":"Map 이면 사전 인덱스 1개, 선형이면 항목마다 탐색","why_blocks_now":"w","required_outcome":"문서가 Map 과 선형 탐색 중 하나를 정한다","origin":"ROUND_1","previous_issue_id":"","fix_ref":""'
docgap_issue="{\"id\":\"R-01\",\"action\":\"DOC_GAP\",$issue_base,\"user_question\":\"Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가\",\"options\":[\"Map 사전 인덱스\",\"항목별 선형 탐색\"]}"
fix_issue='{"id":"R-02","action":"FIX_CODE","category":"CONTRACT_VIOLATION","evidence_type":"DIRECT_MISMATCH","basis_refs":["contract:IMP-002"],"code_refs":["src/u02.txt:L1-L1"],"reachable_scenario":"","impact":"","why_blocks_now":"w","required_outcome":"u02 가 문서대로","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"","options":[]}'
case "$role" in
  validator) echo "validator" >> "$MOCK_LOG"; emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  editor) echo "editor" >> "$MOCK_LOG"; if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
  reviewer)
    mode="$(cat "$MOCK_STATE/review-next" 2>/dev/null || echo APPROVE)"; printf 'APPROVE' > "$MOCK_STATE/review-next"
    echo "reviewer $mode" >> "$MOCK_LOG"
    printf '%s' "$prompt" > "$MOCK_STATE/reviewer-prompt.txt"
    case "$mode" in
      DOCGAP) emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[$docgap_issue]}";;
      MIXED)  emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[$docgap_issue,$fix_issue]}";;
      CRASH)  exit 1;;
      *)      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}";;
    esac; exit 0;;
esac
# ---- 워커: unit 호출([UNIT CONTRACT] TOON 의 unit 레코드) / review-gap 호출([REVIEW GAP CONTEXT] 블록) ----
if printf '%s' "$prompt" | grep -q '^\[REVIEW GAP CONTEXT\]$'; then
  echo "review-gap-worker" >> "$MOCK_LOG"
  printf '%s' "$prompt" > "$MOCK_STATE/review-gap-prompt.txt"
  if [ -f "$MOCK_STATE/crash-review-gap" ]; then rm -f "$MOCK_STATE/crash-review-gap"; exit 7; fi
  [ -f "$MOCK_STATE/gap-nochange" ] || { echo "review-gap fix" >> src/u01.txt; echo "review-gap fix" >> src/u02.txt; }   # gap-nochange: 코드 변경 없이 DONE 으로 끝나는 정상 실행
  if [ -f "$MOCK_STATE/gap-again" ]; then
    rm -f "$MOCK_STATE/gap-again"
    emit '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u02.txt","paths":["src/u02.txt"],"decision_needed":"정렬 기준","options":["이름","날짜"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
  fi
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"gap","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
n="${unit%%-*}"
echo "worker ${unit:-none}" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/worker-$n.txt"
echo "worker $unit" >> "src/u$n.txt"
if [ -f "$MOCK_STATE/items-$n.json" ]; then
  emit "$(jq -c '{status:"UNDECIDED",undecided:.,delegated_choices:[],tests:[],context_updates:{upsert:[],remove:[]}}' "$MOCK_STATE/items-$n.json")"
  [ -e "$MOCK_STATE/repeat" ] || rm -f "$MOCK_STATE/items-$n.json"
  exit 0
fi
if [ -f "$MOCK_STATE/undecided-$n" ]; then
  rm -f "$MOCK_STATE/undecided-$n"
  emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"drop 시 상태 전이 위치","options":["서비스","도메인 객체"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n")"; exit 0
fi
emit "$(printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"u%s","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}' "$n")"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"; cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

fake_pass() { bash .claude/skills/feature/scripts/consensus-loop.sh "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }; }
fake_pass design; fake_pass impl
# 사례 사이 초기화의 기준: 정본·state·합의 체크포인트·검증자 리뷰(원장 없음)
mkdir -p "$TMP/aw-base" && cp .agent-work/feature-contract.json .agent-work/contract-state.json .agent-work/consensus-design.json .agent-work/consensus-impl.json "$TMP/aw-base/" \
  && cp -R .agent-work/reviews "$TMP/aw-base/reviews" || fail "픽스처: 기준 상태 보관 실패"
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" 2>/dev/null || true; }
gap() { jq -r "$1" .agent-work/doc-gap-resume.json; }
names_close() { # label — 정지 사유가 지금 체크포인트를 대상으로 한 공식 닫기 명령을 안내하고 파일을 옮기라고 하지 않는다
  local d; d="$(jq -r .detail .agent-work/run-state.json)"
  grep -qF -- "--supersede-doc-gap $FID:$(gap .event_id):$(shasum -a 256 .agent-work/doc-gap-resume.json | cut -c1-64) " <<< "$d" && ! grep -qE 'doc-gap-resume\.json 을 (옮기고|치우고)' <<< "$d" \
    || fail "$1: 안내가 대상이 붙은 --supersede-doc-gap 이 아님: $d"
}
index_hash() { git ls-files --stage -v -z | shasum -a 256 | cut -c1-64; }
no_reconsensus() { # 검증자·디자이너·impl consensus 가 끼지 않았다
  [ "$(calls validator)" -eq 0 ] || fail "$1: 검증자가 호출됨 ($(paste -sd'|' "$MOCK_LOG"))"
  [ "$(calls editor)" -eq 0 ] || fail "$1: 디자이너/수정자(편집 역할)가 호출됨 ($(paste -sd'|' "$MOCK_LOG"))"
  grep -q 'consensus-loop impl\|impl 부터\|NEED_DOCS\|APPROACH_GAP' "$TMP/run.log" && fail "$1: impl 재합의 경로로 빠짐: $(grep 'impl 부터\|NEED_DOCS\|APPROACH_GAP' "$TMP/run.log")"
  return 0
}
reset_tree() { # 테스트 환경 정리(파이프라인 동작 아님)
  git checkout -q -- src
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-result.json .agent-work/review-gap-result.json .agent-work/review-gap-*.tree .agent-work/review-impl.json .agent-work/approved.fingerprint \
    .agent-work/reviews .agent-work/.session-* .agent-work/worker-session.json .agent-work/worker-session.migrate* .agent-work/worker-handoff.json \
    .agent-work/doc-gap-resume.json .agent-work/doc-gap-contract-base.json .agent-work/worker-outcome.guard.json .agent-work/decisions.jsonl \
    .agent-work/contract-draft.toon .agent-work/contract-draft.base .agent-work/contract-draft.rejection.json "${MOCK_STATE:?}"/*
  cp "$TMP/aw-base/feature-contract.json" "$TMP/aw-base/contract-state.json" "$TMP/aw-base/consensus-design.json" "$TMP/aw-base/consensus-impl.json" .agent-work/
  cp -R "$TMP/aw-base/reviews" .agent-work/reviews
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
}
# 사용자·오케스트레이터 역할: 원장에 답 한 줄 + 그 결정을 담은 DEC 초안(오케스트레이터가 하는 일 — 디자이너 호출 없음)
answer() { # link-kind gap-key question answer
  CONTRACT_FIXTURE_QUESTION="$3" CONTRACT_FIXTURE_ANSWER="$4" contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl "$1" "$2"
}
answer_review_gap() {
  answer REVIEW_ISSUE R-01 'Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가' 'Map 사전 인덱스'
  contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 R-01
}

plan_line() { # 이름 — gap 반환의 [SKILL REFERENCE] 줄에 계약 작성 계획의 절대 경로와 요약이 있다
  grep '^\[SKILL REFERENCE\] NEED_USER' "$TMP/run.log" | grep -qF " || [CONTRACT PLAN] $(pwd -P)/.agent-work/contract-plan.json — 계약 단계 IMPL · " \
    && jq -e '.kind == "contract-plan" and .binding.contract_stage == "IMPL"' .agent-work/contract-plan.json >/dev/null || { tail -5 "$TMP/run.log"; fail "$1: gap 반환의 참조 줄에 계약 작성 계획이 없음"; }
}

event_fp() { bash -c "source $LOADER; _decision_record_event DOC_GAP" | jq -r .fingerprint; } # 지금 대기의 이벤트 식별자
guide_once() { # 이름 event-kind key 답 — detail 의 기록 명령·입력이 정확히 한 번이고 손으로 원장 줄을 붙이라는 지시가 없다. 답(<답>)을 채운 입력을 $TMP/guide.json 에 남긴다
  local d; d="$(jq -r .detail .agent-work/run-state.json)"
  [ "$(grep -oF -- '--record-decision <입력 파일>' <<< "$d" | grep -c .)" = 1 ] && [ "$(grep -oF '입력: {"version":1' <<< "$d" | grep -c .)" = 1 ] || fail "$1: detail 의 기록 명령·입력이 한 번이 아님: $d"
  ! grep -qE 'USER_DECISION ?\(scope|한 줄로 붙이|"type":"USER_DECISION"' "$TMP/run.log" .agent-work/run-state.json || fail "$1: 손으로 원장 줄을 붙이라는 지시가 남음"
  sed -n 's/^.*입력: \({"version":1.*}\)$/\1/p' <<< "$d" | jq -c --arg a "$4" '.answers[].answer = $a' > "$TMP/guide.json"
  jq -e --arg k "$2" --arg key "$3" --arg fp "$(event_fp)" '.event == {kind:$k, fingerprint:$fp} and [.answers[].key] == [$key]' "$TMP/guide.json" >/dev/null || fail "$1: 채운 입력이 다름: $(cat "$TMP/guide.json")"
}
record_guide() { # 이름 — 채운 입력이 그대로 기록된다(모델 0회)
  local rc=0; : > "$MOCK_LOG"; bash "$RUN" --record-decision "$TMP/guide.json" > "$TMP/rec.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && grep -q 'status=DECISION_RECORDED' "$TMP/rec.log" && [ ! -s "$MOCK_LOG" ] || { cat "$TMP/rec.log"; fail "$1: 안내의 입력이 기록되지 않음(exit $rc)"; }
}

approved_note() {
  jq -nc '[{kind:"DOC_GAP",location:"src/u02.txt:L1",paths:["src/u02.txt"],basis_ref:"IMP-002.behavior",decision_needed:"Answers within one second.",options:[]}]'
}
