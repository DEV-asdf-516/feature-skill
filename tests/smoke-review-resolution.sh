#!/usr/bin/env bash
# =============================================================
# 스모크: 구현 리뷰 DEADLOCK/MAX_ROUNDS 의 사용자 리뷰 결정(--review-resolution) — 실제 LLM 호출 없음(공용 mock CLI), 임시 저장소
# 파일 경로: tests/smoke-review-resolution.sh
# 사용법: bash tests/smoke-review-resolution.sh
#
# 불변식: 현재 계약에 맞게 리뷰 blocker 를 해결하는 결정(FIX/DISPUTE)은 합의 입력 지문·unit 계약·완료 기록을 바꾸지 않는다.
#   계약을 바꿔야 할 때(CONTRACT_CHANGE)만 기존 재합의·영향 확정 경로로 간다. 잘못된 답·낡은 답·변조는 모델 호출 전에 막힌다.
# 사례:
#   1. 결함 재현: 완료 unit 2개 + 리뷰 DEADLOCK. 옛 경로(원장에 scope=impl USER_DECISION)는 impl 지문·unit 영향 확정을 바꾼다(사본에서 확인 + 새 게이트의 사전 차단).
#      새 경로(FIX)는 design/impl 지문·consensus 체크포인트·done.json 불변, 검증자·디자이너·워커 0회, 수정자부터 → 리뷰 APPROVE → verify → DONE
#   2. 복수 결정: DISPUTE 만 → 수정자 0회, 리뷰어가 근거를 받아 재판정. FIX+DISPUTE → 수정자는 FIX 이슈만. DISPUTE 가 기각돼 다시 막히면 새 에스컬레이션 ID(R37: 이전 결정·반복 blocker·누적 호출 이력),
#      이전 답 재전송 거부, 실제 APPROVE 없이 DONE 금지
#   3. 응답 검증: 무응답·일부 답·잘못된 ID/attempt/digest/feature·중복·schema 위반·플레이스홀더·STOP → 모델 0회, 대기·체크포인트·원장 불변
#   4. 실제 계약 변경: 대기 중 USER_DECISION 추가 → FIX 거부(사전 차단). CONTRACT_CHANGE → 계약 그대로면 0회 대기, 바꾸면 기존 impl 재합의·영향 확정
#   5. 경쟁·재개: 대기 중 source 변경 → 거부, 원본 리뷰 변조 → 거부, 수용 직후 중단 뒤 source 변경 → STALE, 수정자 실패 뒤 재실행은 결정 재소비 없이 같은 attempt,
#      수정자가 리뷰 결정 원장을 건드림 → TAMPERED(되돌리기 전 0회)
#   6. 승인: 결정으로 얻은 APPROVE 는 contract-impact·impl_approval_current 에서 유효, 원장의 판정 이력(DISPOSITION) 추가로 깨지지 않는다
#   12. G3: 수정자가 계약 정본을 고치면 CONTRACT_TAMPERED(원복 없음), 수정자 판정은 라운드별 disposition 파일 → 원장 DISPOSITION(role FIXER)
#   13. ACCEPT_CURRENT(goal 71 R38~R40): 섞인 답 거부, 수용 뒤 모델 없는 최종 검사(실패·코드 변경은 수정 턴 없이 중단), 통과 → USER_ACCEPTED_UNAPPROVED(DONE·승인 지문 아님), 종료 뒤 재호출 0·상태 불변,
#       사후 보고서 outcome 이 리뷰 미승인·검사·사용자 수용·반영 상태를 나눠 적음(§15.4 — 반영 뒤 재실행이 apply_status 갱신)
#   14. --apply-unapproved(goal 71 R41·R42·R44·R45): 정상 finalize·재승인 거부, 수용 뒤 바뀐 worktree 거부, 읽기 전용 계획, 검사 안 한 병합 결과는 그 tree 지정 결정 뒤에만 반영, 원본 다른 세션 변경·실제 index·HEAD 보존, 재적용 없음
#   15. 미승인 반영 충돌(goal 71 R43): 계획에 충돌 경로, 지정 없는 반영·잘못된 지정 거부, --resolve-conflict <경로>=feature|source 로 만든 결과 tree 를 --accept-merge 로 결정한 뒤에만 반영
#   16. 확정 전 수용(검사 실패)에서 --new-review-attempt → 수용을 닫고 새 리뷰 / 원본이 그대로면 --accept-merge 없이 반영(SAME_AS_VERIFIED_TREE)
# 계약 fixture: unit 01-intake(IMP-001, src/u01.txt) · 02-store(IMP-002, src/u02.txt) — tests/contract-fixture.sh
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: fix | decide | gates | accept
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-review-resolution-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

# ===== 0. 정적 모델 입력 영어화(design.md 4.13) — 모델 호출 없음 =====
# 원문 인용 목적으로 한글을 허용하는 파일 목록(skill 상대 경로). 기본은 비어 있다.
HANGUL_ALLOW=""
hangul_lines() { perl -CSD -ne 'print "$ARGV:$.\n" if /\p{Hangul}/; close ARGV if eof' "$@"; }
for f in "$SKILL_SRC"/prompts/*.md "$SKILL_SRC"/prompts/*/*.md "$SKILL_SRC"/agents/*.md; do
  case " $HANGUL_ALLOW " in *" ${f#"$SKILL_SRC"/} "*) continue;; esac
  [ -z "$(hangul_lines "$f")" ] || fail "0: 모델 입력 템플릿에 한글이 남음: $(hangul_lines "$f" | head -3 | paste -sd' ' -)"
done
for s in spec-review impl-review worker-result feature-contract implementation-units; do
  [ -z "$(jq -r '.. | objects | .description? // empty' "$SKILL_SRC/schemas/$s.schema.json" | hangul_lines)" ] || fail "0: 모델용 스키마 $s 의 description 에 한글이 남음"
done
fix_rule="$(sed -n "s/^REVIEW_FIX_REF_RULE='\(.*\)'\$/\1/p" "$SKILL_SRC/scripts/lib/contract/review.sh")"
[ -n "$fix_rule" ] && [ "$(grep -cF -- "$fix_rule" "$SKILL_SRC/prompts/reviewer.md")" = 1 ] \
  && [ "$(jq -r '.properties.issues.items.properties.fix_ref.description' "$SKILL_SRC/schemas/impl-review.schema.json" | grep -cF -- "$fix_rule")" = 1 ] \
  || fail "0: REVIEW_FIX_REF_RULE 이 review.sh·reviewer.md·impl-review 스키마 설명에서 바이트 동일하지 않음"
for pair in 'worker-unit.md:[IMPLEMENTATION CONTEXT]' 'worker-unit.md:[UNIT TURN]' 'worker-unit.md:[CHANGED CONTRACT]' 'worker-unit.md:[RESOLVED GAPS]' \
            'worker-unit.md:${ROLE_RULES}' 'role-rules/worker-unit.md:[CHECK PLAN]' 'role-rules/worker-unit.md:[CORE RULES]' 'role-rules/worker-unit.md:[PROJECT CONVENTIONS]' 'role-rules/worker-unit.md:[REFERENCE CODE]' \
            'worker-unit-fix.md:[IMPLEMENTATION CONTEXT]' 'worker-review-gap.md:[REVIEW GAP CONTEXT]' 'validator-review-design.md:[USER DECISIONS]' \
            'validator-review-impl.md:[REQUEST SOURCES]' 'reviewer.md:[FEATURE CONTRACT]' 'reviewer.md:[PROJECT CONVENTIONS]'; do
  grep -qF -- "${pair#*:}" "$SKILL_SRC/prompts/${pair%%:*}" || fail "0: 보존 표지 ${pair#*:} 가 ${pair%%:*} 에서 사라짐"
done
for a in reviewer validator worker; do
  grep -qF '[OUTPUT CONTRACT]' "$SKILL_SRC/agents/feature-$a.md" || fail "0: 보존 표지 [OUTPUT CONTRACT] 가 feature-$a.md 에서 사라짐"
done
for f in "$SKILL_SRC"/prompts/*.md; do
  grep -q '^You are ' "$f" || fail "0: $(basename "$f") 에 'You are ' 로 시작하는 역할 선언이 없음"
done
pass "0: 프롬프트·에이전트 정의·모델용 스키마 설명에 한글 없음(허용 목록 비어 있음), REVIEW_FIX_REF_RULE 세 곳 동일, 보존 표지·역할 선언 유지"

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=.*|LINT_CMD=\"echo full-lint >> $TMP/calls.log\"|; s/^MAX_IMPL_ROUNDS=.*/MAX_IMPL_ROUNDS=1/; s/^MAX_SPEC_ROUNDS=.*/MAX_SPEC_ROUNDS=1/" "$CFG" && rm -f "$CFG.bak"
# 모든 역할을 claude mock 으로(세션 id 가 고정이라 같은 attempt 의 resume 이 그대로 이어진다)
sed -i.bak 's/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="claude"/; s/^REVIEWER_CLI=.*/REVIEWER_CLI="claude"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/' "$CFG" && rm -f "$CFG.bak"
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && echo "base 01" > src/u01.txt && echo "base 02" > src/u02.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"

# --- 공용 mock CLI(claude 형식). 역할은 스키마·프롬프트로 가린다.
#     리뷰어: $MOCK_STATE/reviews 의 첫 줄을 1회 소비 — "APPROVE" 또는 "ISSUES <id>…"(Round 1 이면 ROUND_1, 아니면 UNRESOLVED_PREVIOUS). 없으면 APPROVE.
#     수정자: REVIEW_FILE 의 issue id 를 로그에 남기고 src/u01.txt 에 한 줄, 이번 라운드 disposition 파일에 ACCEPT. fixer-fail / fixer-tamper / fixer-contract 표식이 있으면 1회 실패·리뷰 결정 원장 변조·정본 변조 ---
cat > "$TMP/bin/mock-cli" <<'EOF'
#!/usr/bin/env bash
out=""; schema=""; prompt=""; editing=0
while [ "$#" -gt 0 ]; do case "$1" in
  -p|--json) shift;;
  --json-schema) schema="$2"; shift 2;;
  --permission-mode) editing=1; shift 2;;
  -m|-c|--model|--effort|--output-format|--tools|--allowedTools|--disallowedTools|--append-system-prompt|--session-id|--resume) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
emit() { printf '{"structured_output":%s,%s}\n' "$1" "$usage"; }
role=""
case "$schema" in
  *'"blocking_issues"'*) role=validator;;
  *'"issues"'*) role=reviewer;;
  *'"context_updates"'*) role=worker;;
  "") [ "$editing" = 1 ] && role=editor;;
esac
[ -n "$role" ] || { echo "UNKNOWN-ROLE" >> "$MOCK_LOG"; exit 1; }
case "$role" in
  validator)
    target=design; printf '%s' "$prompt" | grep -q 'You are the implementation validator' && target=impl
    echo "validator $target" >> "$MOCK_LOG"
    printf '{"structured_output":{"schema_version":%s,"verdict":"PASS","blocking_issues":[]},%s}\n' "$MOCK_VALIDATOR_CONTRACT" "$usage"; exit 0;;
  reviewer)
    q="$MOCK_STATE/reviews"; mode=APPROVE
    if [ -s "$q" ]; then mode="$(head -1 "$q")"; tail -n +2 "$q" > "$q.tmp"; mv "$q.tmp" "$q"; fi
    r=2; printf '%s' "$prompt" | grep -q 'This is Round 1\.' && r=1
    ctx=0; printf '%s' "$prompt" | grep -q '\[USER REVIEW DECISION' && ctx=1
    n=$(( $(cat "$MOCK_STATE/reviewer.n" 2>/dev/null || echo 0) + 1 )); printf '%s' "$n" > "$MOCK_STATE/reviewer.n"; printf '%s' "$prompt" > "$MOCK_STATE/reviewer-prompt-$n"
    echo "reviewer r$r ctx=$ctx" >> "$MOCK_LOG"
    if [ "$mode" = APPROVE ]; then emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0; fi
    # 모드: "ISSUES <id>[~변형]…"(FIX_CODE — 변형은 required_outcome 만 바꾼다) / "DOCGAP <id>"(같은 id 를 DOC_GAP 으로) / "INVALID"(APPROVE 인데 이슈가 있는 무효 출력)
    kind="${mode%% *}"; action=FIX_CODE; category=CONTRACT_VIOLATION; question=""; options='[]'; verdict=REQUEST_CHANGES
    case "$kind" in
      DOCGAP) action=DOC_GAP; category=UNDECIDED_APPROACH; question="Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가"; options='["Map 사전 인덱스","항목별 선형 탐색"]';;
      INVALID) verdict=APPROVE; mode="INVALID R-01";;
    esac
    issues=""
    for tok in ${mode#* }; do
      id="${tok%%~*}"; variant=""; [ "$tok" = "$id" ] || variant=" ${tok#*~}"
      if [ "$r" = 1 ]; then o=ROUND_1; p=""; else o=UNRESOLVED_PREVIOUS; p="$id"; fi
      issues="$issues${issues:+,}$(jq -nc --arg id "$id" --arg o "$o" --arg p "$p" --arg a "$action" --arg c "$category" --arg q "$question" --argjson opts "$options" --arg out "outcome $id$variant" \
        '{id:$id, action:$a, category:$c, evidence_type:"DIRECT_MISMATCH",
        basis_refs:["contract:IMP-001"], code_refs:["src/u01.txt:L1-L1"], reachable_scenario:"", impact:"", why_blocks_now:"w", required_outcome:$out,
        origin:$o, previous_issue_id:$p, fix_ref:"", user_question:$q, options:$opts}')"
    done
    emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"$verdict\",\"issues\":[$issues]}"; exit 0;;
  editor)
    if printf '%s' "$prompt" | grep -q '^You are the fixer\. '; then
      if [ -f "$MOCK_STATE/fixer-fail" ]; then mv "$MOCK_STATE/fixer-fail" "$MOCK_STATE/fixer-fail.used"; echo "fixer FAIL" >> "$MOCK_LOG"; exit 1; fi
      rf="$(printf '%s' "$prompt" | grep -m1 '^You are the fixer\. ' | sed -n 's/^You are the fixer\. You do NOT act as a reviewer\. For the action=FIX_CODE issues listed in \(.*\), implement only.*/\1/p')"
      disp="$(printf '%s' "$prompt" | grep -oE '[^ ]*fixer-dispositions-round-[0-9]+\.jsonl' | head -1)"
      ids="$(jq -r '[.issues[].id] | join(",")' "$rf")"
      echo "fixer $ids" >> "$MOCK_LOG"
      echo "fixed $ids" >> src/u01.txt
      for id in ${ids//,/ }; do jq -nc --arg id "$id" '{issue_id:$id, disposition:"ACCEPT", reason:"src/u01.txt:L1"}' >> "$disp"; done
      if [ -f "$MOCK_STATE/fixer-contract" ]; then mv "$MOCK_STATE/fixer-contract" "$MOCK_STATE/fixer-contract.used"; printf ' ' >> .agent-work/feature-contract.json; fi
      if [ -f "$MOCK_STATE/fixer-tamper" ]; then mv "$MOCK_STATE/fixer-tamper" "$MOCK_STATE/fixer-tamper.used"; echo '{"forged":true}' >> .agent-work/review-resolutions.jsonl; fi
    else echo "designer" >> "$MOCK_LOG"; fi
    printf '{"result":"ok",%s}\n' "$usage"; exit 0;;
esac
if printf '%s' "$prompt" | grep -q '^\[REVIEW GAP CONTEXT\]$'; then
  echo "review-gap-worker" >> "$MOCK_LOG"
  echo "review-gap fix" >> src/u01.txt
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"gap","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
if [ -z "$unit" ]; then   # unit 없는 워커 턴(빠른 검사 위반 수정 등)
  echo "worker check-fix" >> "$MOCK_LOG"; echo "check fix" >> src/u01.txt
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
n="${unit%%-*}"
echo "worker ${unit:-none}" >> "$MOCK_LOG"
echo "worker $unit" >> "src/u$n.txt"
emit "$(printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"u%s","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}' "$n")"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"; cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
FID=smoke-review-resolution
export CONTRACT_FEATURE_ID="$FID"
printf '%s\n' '#!/usr/bin/env bash' 'echo "test-$1" >> "$MOCK_LOG"' > "$TMP/bin/test-unit"; chmod +x "$TMP/bin/test-unit"
user_decision() { CONTRACT_FIXTURE_QUESTION="$1" CONTRACT_FIXTURE_ANSWER="$2" contract_fixture_decision "${3:-$TMP/repo}" "$(contract_fixture_next_ud "${3:-$TMP/repo}")" impl ${4:+"$4"} ${5:+"$5"}; }
N=0
fresh() { # 새 피처 상태(테스트 환경 정리: 이전 산출물은 옮겨 둔다) — 완료 unit 2개를 만들 manifest
  N=$((N + 1))
  [ ! -d .agent-work ] || mv .agent-work "$TMP/old-work-$N"
  mkdir -p "$TMP/old-state-$N"; mv "$MOCK_STATE"/* "$TMP/old-state-$N/" 2>/dev/null
  git checkout -q -- src
  mkdir -p .agent-work/reviews && printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
  contract_fixture_json "$FID" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-store:src/u02.txt:$TMP/bin/test-unit" \
    | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract.json" \
    && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"
}
reviews() { printf '%s\n' "$@" > "$MOCK_STATE/reviews"; }
run_runner() { : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { paste -sd'|' "$MOCK_LOG"; }
no_models() { [ ! -s "$MOCK_LOG" ] || fail "$1: 모델/테스트가 호출됨: $(calls)"; }
esc() { jq -r "$1" .agent-work/review-escalation-resume.json; }
cfg() { ( source "$LOADER"; "$@" ); }
# 결정 입력: 러너가 쓴 템플릿에서 action 만 채운다(id·digest 는 러너가 발급한 값 그대로). 인자: "<issue>=<ACTION>[:<evidence>]" …
answer_file() { # out spec...
  local out="$1" f; shift
  f="$(jq -c . .agent-work/review-resolution.template.json)"
  for spec in "$@"; do
    f="$(jq -c --arg id "${spec%%=*}" --arg rest "${spec#*=}" '
      ($rest | split(":")) as $p
      | .resolutions |= map(if .issue_id == $id then {issue_id, action:$p[0]} + (if ($p|length) > 1 then {evidence:($p[1:]|join(":"))} else {} end) else . end)' <<< "$f")"
  done
  printf '%s\n' "$f" > "$out"
}
# 계약·완료 상태 지문(합의 입력·합의 체크포인트·unit 완료 기록·unit 계약 기준) — 리뷰 결정 전후로 같아야 한다
contract_state() {
  {
    cfg consensus_pass_fingerprint design; cfg consensus_pass_fingerprint impl
    cat .agent-work/consensus-design.json .agent-work/consensus-impl.json
    find .agent-work/units -name done.json | LC_ALL=C sort | xargs cat
    find .agent-work/units -path '*contract/baseline*' -type f | LC_ALL=C sort | xargs cat
    [ ! -f .agent-work/decisions.jsonl ] || jq -c 'select(.type == "USER_DECISION")' .agent-work/decisions.jsonl
    cat .agent-work/feature-contract.json
  } | shasum -a 256 | awk '{print $1}'
}
DEADLOCK_RUN="validator design|validator impl|worker 01-intake|test-01|worker 02-store|test-02|reviewer r1 ctx=0|fixer R-01,R-02|reviewer r2 ctx=0"
# 완료 unit 2개를 만든 뒤 리뷰가 같은 이슈 2개로 교착한 상태까지
to_deadlock() {
  fresh; reviews "ISSUES R-01 R-02" "ISSUES R-01 R-02"
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(status)" = NEED_USER ] && [ "$(reason)" = REVIEW_ESCALATION ] || { tail -30 "$TMP/run.log"; fail "$1: 리뷰 교착 → NEED_USER/REVIEW_ESCALATION 기대, 실제 $rc/$(status)/$(reason)"; }
  [ "$(calls)" = "$DEADLOCK_RUN" ] || fail "$1: 교착까지의 호출 불일치: $(calls)"
}

# 여러 묶음이 쓰는 도우미 — 묶음 밖에 둔다
snap() { cat .agent-work/review-escalation-resume.json .agent-work/review-impl.json .agent-work/consensus-*.json; [ ! -f .agent-work/review-resolutions.jsonl ] || cat .agent-work/review-resolutions.jsonl; }
invalid() { # label file expected-substring
  rc="$(run_runner --review-resolution "$2")"
  [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_INVALID ] || { tail -5 "$TMP/run.log"; fail "3($1): REVIEW_RESOLUTION_INVALID 기대, 실제 $rc/$(reason)"; }
  jq -r '.detail' .agent-work/run-state.json | grep -qF -- "$3" || fail "3($1): 진단에 '$3' 없음: $(jq -r .detail .agent-work/run-state.json)"
  no_models "3($1)"
  [ "$(snap | shasum -a 256)" = "$S0" ] || fail "3($1): 대기 기록·체크포인트·원장이 바뀜"
}
cfg_set() { sed -i.bak "s|^$1=.*|$1=\"$2\"|" "$CFG" && rm -f "$CFG.bak"; }

cp "$CFG" "$TMP/cfg.orig"   # 사례가 바꾸기 전의 설정 — 여러 묶음이 이것으로 되돌린다

if smoke_case fix; then
# ===== 사례 1: 결함 재현 + 새 FIX 경로 =====
to_deadlock 1
jq -e '.next_action.code=="REVIEW_DECISION" and .next_action.when=="after_user_answer" and
   (.next_action.command|contains(" --review-resolution ")) and [.next_action.questions[].key]==["R-01","R-02"]' .agent-work/last-result.json >/dev/null ||
  fail "1: 리뷰 교착에 이슈별 결정 명령이 없음"
jq -es 'length==2 and .[0]==.[1]' .agent-work/review-resolution.template.json "$(jq -r .next_action.input .agent-work/last-result.json)" >/dev/null ||
  fail "1: 검증된 템플릿과 부모의 입력 사본이 다름"
jq -e '.version==2 and .next_step=="WAITING_USER" and .reason=="DEADLOCK" and .attempt==1 and .round==2 and ([.issues[].id]==["R-01","R-02"])
  and (.escalation_id|startswith("rev-esc-a01-r02-")) and .review_sha256!="" and .snapshot.contract.impl_pass_fingerprint!="" and .resolution==null' \
  .agent-work/review-escalation-resume.json >/dev/null || fail "1: 대기 기록 불일치: $(cat .agent-work/review-escalation-resume.json)"
jq -e '.resolutions | map(.action) == ["FIX|DISPUTE|CONTRACT_CHANGE|STOP|ACCEPT_CURRENT","FIX|DISPUTE|CONTRACT_CHANGE|STOP|ACCEPT_CURRENT"]' .agent-work/review-resolution.template.json >/dev/null || fail "1: 템플릿 불일치"
jq -r '.detail' .agent-work/run-state.json | grep -q -- '--review-resolution' || fail "1: detail 에 입력 명령이 없음"
jq -r '.detail' .agent-work/run-state.json | grep -q '원장(decisions.jsonl)에 쓰지 않는다' || fail "1: detail 이 원장 기록을 막지 않음"
grep -q 'exit-states-resume.md:L[0-9]*-L[0-9]* (### `REVIEW_ESCALATION`' "$TMP/run.log" || fail "1: [SKILL REFERENCE] 가 REVIEW_ESCALATION 절을 가리키지 않음: $(grep 'SKILL REFERENCE' "$TMP/run.log")"
[ "$(jq -r '.next_step' .agent-work/review-impl.json)" = NONE ] || fail "1: 리뷰 체크포인트가 초기화되지 않음"
BEFORE="$(contract_state)"
# (옛 경로 재현 — 사본) 리뷰 답을 일반 impl 결정으로 적으면 impl 합의 지문이 바뀌고 완료 unit 영향 확정이 필요해진다
cp -R "$TMP/repo" "$TMP/repo-oldpath"
( cd "$TMP/repo-oldpath" || exit 1
  impl_before="$(cfg consensus_pass_fingerprint impl)"
  user_decision 'R-01·R-02 를 어떻게 할까' '지적대로 고친다' "$TMP/repo-oldpath"
  [ "$(cfg consensus_pass_fingerprint impl)" != "$impl_before" ] || exit 11
  bash "$RUN" --contract-impact > ../oldpath-impact.log 2>&1 || exit 12
  grep -q 'impl: 무효' ../oldpath-impact.log && grep -q 'UNIT_CONTRACT_IMPACT_REQUIRED' ../oldpath-impact.log || exit 13
  # 계약 변경 수용 전 게이트(feature_007): 워커 진입 뒤 원장에 붙인 새 결정은 동기화 전에 변경 계획으로 멈추고, 대기 중인 리뷰 결정은 --review-resolution 이라고 알린다(모델 0회)
  : > "$MOCK_LOG"; bash "$RUN" > ../oldpath-run.log 2>&1; [ $? -eq 2 ] || exit 14
  case "$(jq -r .reason .agent-work/run-state.json)" in CONTRACT_CHANGE_APPROVAL_REQUIRED|CONTRACT_CHANGE_UNKNOWN) ;; *) exit 15;; esac
  jq -r .detail .agent-work/run-state.json | grep -q -- '--review-resolution' && jq -r .detail .agent-work/run-state.json | grep -q 'impl 합의 입력' || exit 15
  [ ! -s "$MOCK_LOG" ] || exit 16 ) || fail "1(옛 경로 재현): 단계 $? 실패 — $(tail -5 "$TMP/oldpath-impact.log" 2>/dev/null)"
grep -q '■ 리뷰 결정' "$TMP/oldpath-impact.log" && grep -q '에스컬레이션 이후 바뀐 계약 입력' "$TMP/oldpath-impact.log" || fail "1(옛 경로): contract-impact 가 리뷰 결정과 계약 변경을 구분하지 않음"
# (새 경로) FIX 결정
answer_file "$TMP/a1.json" R-01=FIX R-02=FIX
rc="$(run_runner --review-resolution "$TMP/a1.json")"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "1: FIX 결정 → DONE 기대, 실제 $rc/$(status)/$(reason)"; }
[ "$(calls)" = "fixer R-01,R-02|reviewer r2 ctx=1|full-test|full-lint" ] || fail "1: FIX 결정 뒤 호출 불일치(검증자·디자이너·워커 0회, 수정자부터): $(calls)"
[ "$(contract_state)" = "$BEFORE" ] || fail "1: 리뷰 결정이 합의 지문·합의 체크포인트·unit 완료 기록·unit 계약 기준·사용자 결정을 바꿨다"
[ -f .agent-work/decisions.jsonl ] && jq -e 'select(.type == "USER_DECISION")' .agent-work/decisions.jsonl >/dev/null && fail "1: 리뷰 결정이 원장에 사용자 결정으로 기록됨"
[ "$(esc .next_step)" = CONSUMED ] && [ "$(esc .consumed.attempt)" = 2 ] || fail "1: 대기 기록이 CONSUMED(attempt 2)가 아님: $(esc .next_step)"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] && jq -e '.outcome=="FIX" and .seq==1' .agent-work/review-resolutions.jsonl >/dev/null || fail "1: 원장 불일치"
jq -e '.fix_ids==["R-01","R-02"] and .dispute_ids==[] and .source_attempt==1' .agent-work/reviews/impl-attempt-02/review-resolution-link.json >/dev/null || fail "1: 연결 기록 불일치"
[ ! -e .agent-work/reviews/impl-attempt-02/reviewer-round-01.json ] || fail "1: 연결된 원본 리뷰를 리뷰어 출력 이름으로 만들었다"
jq -e '.next_step=="APPROVE" and .attempt==2 and .round==2 and (.contract_docs_sha256["review-resolution"]|type=="string")' .agent-work/review-impl.json >/dev/null || fail "1: 승인 체크포인트가 결정 식별 해시를 들지 않음"
cfg impl_approval_current || fail "1: 결정으로 얻은 승인이 현재 계약에 대해 유효하지 않음"
grep -q 'DISPUTE' "$MOCK_STATE/reviewer-prompt-3" && fail "1: DISPUTE 없는 결정인데 리뷰어 입력에 DISPUTE 블록"
grep -q 'FIX-confirmed issues: R-01, R-02' "$MOCK_STATE/reviewer-prompt-3" || fail "1: 리뷰어 입력에 결정 출처 블록이 없음"
[ -n "$(grep 'This is Round 2 (closing review)' "$MOCK_STATE/reviewer-prompt-3")" ] && [ -z "$(grep 'This is Round 2 (closing review)' "$MOCK_STATE/reviewer-prompt-3" | perl -CSD -ne 'print if /\p{Hangul}/')" ] \
  || fail "1: 리뷰어 PREV_CONTEXT(종결 검토·결정 출처 블록)가 없거나 한글이 남음"
# 수정자 판정은 attempt·라운드별 파일로 넘긴다 — 원장에는 attempt 1·2 의 round 1 DISPOSITION 이 같은 id 로 섞여 있다(attempt 필드로 구분)
FD=.agent-work/reviews/impl-attempt-02/fixer-dispositions-round-01.jsonl
[ "$(wc -l < "$FD" | tr -d ' ')" = 2 ] && [ "$(jq -s '[.[] | select(.type=="DISPOSITION" and .role=="FIXER" and .round==1)] | length' .agent-work/decisions.jsonl)" = 4 ] \
  && [ "$(jq -s -c '[.[] | select(.type=="DISPOSITION") | .attempt] | unique' .agent-work/decisions.jsonl)" = '["1","2"]' ] || fail "1: attempt 2 수정자 판정 분리·원장 append 불일치: $(cat "$FD" 2>/dev/null)"
grep -q 'impl-attempt-02/fixer-dispositions-round-01.jsonl (the Round 1 fixer dispositions of this attempt' "$MOCK_STATE/reviewer-prompt-3" || fail "1: 리뷰어 입력이 이 attempt 의 수정자 판정 파일을 가리키지 않음"
grep -q '^\[FEATURE CONTRACT\]$' "$MOCK_STATE/reviewer-prompt-3" || fail "1: 리뷰어 입력이 [FEATURE CONTRACT] 가 아님"
bash "$RUN" --contract-impact > "$TMP/impact1.log" 2>&1
grep -q 'design: 유효(검증자 PASS)' "$TMP/impact1.log" && grep -q 'impl: 유효(검증자 PASS)' "$TMP/impact1.log" && grep -q '#1 rev-esc-a01-r02-.*: FIX — R-01=FIX, R-02=FIX' "$TMP/impact1.log" \
  && grep -q '요약: 검증자 재합의 없음 / 워커 재실행 unit 없음 / 사용자 영향 확정 필요 unit 없음' "$TMP/impact1.log" || { cat "$TMP/impact1.log"; fail "1: contract-impact 가 순수 리뷰 결정을 재합의 0·영향 확정 0·stale 0 으로 보고하지 않음"; }
# (6) 원장에 판정 이력(DISPOSITION)만 늘면 승인 유지 — 러너의 append 함수로 붙인다(ledger 갱신)
jq -nc '{type:"DISPOSITION", role:"FIXER", stage:"review", attempt:"9", round:9, issue_id:"R-09", disposition:"DEFER", reason:"메모", recorded_at:"t"}' > "$TMP/memo.jsonl"
cfg contract_journal_append "$TMP/memo.jsonl" || fail "6: 판정 이력 append 실패"
cfg impl_approval_current || fail "6: 판정 이력 추가로 승인이 깨짐"
# 같은 결정 재전송 — DONE 이면 대기가 없으므로 거부(아무것도 바꾸지 않음)
rc="$(run_runner --review-resolution "$TMP/a1.json")"; [ "$rc" -eq 1 ] && [ "$(status)" = DONE ] || fail "1: DONE 뒤 재전송이 거부되지 않음 ($rc/$(status))"
no_models "1(재전송)"
pass "1: 결함 재현(옛 경로 = impl 지문·영향 확정) / 새 FIX 경로 = 계약·완료 기록 불변, 수정자 → 리뷰 → verify → DONE, 승인 유효"

# ===== 사례 3: 응답 검증 (모델 0회, 대기·체크포인트·원장 불변) =====
to_deadlock 3
S0="$(snap | shasum -a 256)"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] || fail "3: 답 없는 재실행 ($rc/$(reason))"; no_models "3(무응답)"
cp .agent-work/review-resolution.template.json "$TMP/t.json"
invalid placeholder "$TMP/t.json" 'action 은 FIX|DISPUTE|CONTRACT_CHANGE|STOP|ACCEPT_CURRENT 중 하나'
answer_file "$TMP/b.json" R-01=FIX R-02=FIX
jq '.resolutions |= .[:1]' "$TMP/b.json" > "$TMP/x.json"; invalid partial "$TMP/x.json" '답 없는 issue: R-02'
jq '.escalation_id="rev-esc-a01-r02-deadbeef"' "$TMP/b.json" > "$TMP/x.json"; invalid wrong-id "$TMP/x.json" '이전·다른 에스컬레이션의 답'
jq '.attempt=7' "$TMP/b.json" > "$TMP/x.json"; invalid wrong-attempt "$TMP/x.json" 'attempt/round 가 대기 기록'
jq '.review_sha256="0000"' "$TMP/b.json" > "$TMP/x.json"; invalid wrong-digest "$TMP/x.json" 'review_sha256'
jq '.feature_id="other-feature"' "$TMP/b.json" > "$TMP/x.json"; invalid other-feature "$TMP/x.json" '다른 피처의 답'
jq '.resolutions += [{issue_id:"R-01", action:"DISPUTE", evidence:"x"}]' "$TMP/b.json" > "$TMP/x.json"; invalid duplicate "$TMP/x.json" '같은 issue 에 답이 둘 이상'
jq '.resolutions[1] = {issue_id:"R-09", action:"FIX"}' "$TMP/b.json" > "$TMP/x.json"; invalid unknown-issue "$TMP/x.json" '대기 리뷰에 없는 issue'
jq '.resolutions[0] = {issue_id:"R-01", action:"DISPUTE"}' "$TMP/b.json" > "$TMP/x.json"; invalid dispute-no-evidence "$TMP/x.json" 'DISPUTE 는 evidence'
jq '.force_approve=true' "$TMP/b.json" > "$TMP/x.json"; invalid extra-field "$TMP/x.json" '정의되지 않은 필드: force_approve'
jq '.resolutions[0].evidence="x"' "$TMP/b.json" > "$TMP/x.json"; invalid evidence-on-fix "$TMP/x.json" 'evidence 는 DISPUTE 에만'
printf 'not json' > "$TMP/x.json"; invalid not-json "$TMP/x.json" 'JSON 객체가 아니다'
answer_file "$TMP/x.json" R-01=FIX R-02=STOP
rc="$(run_runner --review-resolution "$TMP/x.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] && jq -r .detail .agent-work/run-state.json | grep -q 'STOP(보류)' || fail "3(STOP): 대기 유지 기대 ($rc/$(reason))"
no_models "3(STOP)"; [ "$(snap | shasum -a 256)" = "$S0" ] || fail "3(STOP): 상태가 바뀜"
jq -e '.next_action.code=="USER_PAUSED" and .next_action.command==null' .agent-work/last-result.json >/dev/null || fail "3(STOP): 사용자 보류에 재실행 명령을 제시함"
rc="$(run_runner)"
[ "$rc" = 2 ] && jq -e '.next_action.code=="USER_PAUSED" and .next_action.command==null' .agent-work/last-result.json >/dev/null &&
  [ ! -s "$MOCK_LOG" ] || fail "3(STOP): 입력 변경 없이 보류를 해제함"
rc="$(run_runner --review-resolution "$TMP/none.json")"; [ "$rc" -eq 1 ] || fail "3(없는 파일): exit 1 기대 ($rc)"
# 대기 기록 손상 → 대기 없음으로 읽지 않는다(fail-closed): 러너·--new-review-attempt·리뷰 루프 직접 실행 모두 모델 0회로 멈추고 파일을 건드리지 않는다
cp .agent-work/review-escalation-resume.json "$TMP/esc.keep"
# 상태값만 맞고 필드가 빠진 기록·객체 두 개를 이은 파일·상태와 맞지 않는 결정 필드도 손상이다
BAD_CONSUMED_BARE='{"version":1,"next_step":"CONSUMED"}'
BAD_TWO_OBJECTS="$(cat "$TMP/esc.keep")$(cat "$TMP/esc.keep")"
BAD_RESOLVED_NO_RESOLUTION="$(jq -c '.next_step="RESOLVED"' "$TMP/esc.keep")"
BAD_CONSUMED_NO_ATTEMPT="$(jq -c '.next_step="CONSUMED" | .resolution={resolution_sha256:"x",outcome:"FIX",fix_ids:["R-01"],dispute_ids:[]}' "$TMP/esc.keep")"
BAD_NO_ISSUES="$(jq -c '.issues=[]' "$TMP/esc.keep")"
# 중첩 필드: 모든 상위 필드가 맞는 CONSUMED 기록(대조군은 통과)에서 snapshot·이슈 필드·결정 필드만 비운다
GOOD_CONSUMED="$(jq -c '.next_step="CONSUMED" | .resolution={seq:1,resolution_sha256:"x",outcome:"FIX",fix_ids:["R-01","R-02"],dispute_ids:[],contract_change_ids:[],accepted_at:"t"} | .consumed={attempt:2,at:"t"}' "$TMP/esc.keep")"
printf '%s' "$GOOD_CONSUMED" > .agent-work/review-escalation-resume.json
[ "$(cfg review_escalation_step)" = CONSUMED ] || fail "3(대조군): 형식이 맞는 CONSUMED 기록을 손상으로 판정"
BAD_SNAPSHOT_EMPTY="$(jq -c '.snapshot={}' <<< "$GOOD_CONSUMED")"
BAD_SNAPSHOT_NO_DOCS="$(jq -c '.snapshot.contract.review_docs={}' <<< "$GOOD_CONSUMED")"
BAD_ISSUE_NO_OUTCOME="$(jq -c 'del(.issues[0].required_outcome)' <<< "$GOOD_CONSUMED")"
BAD_RESOLUTION_OUTCOME="$(jq -c '.resolution.outcome="MAYBE"' <<< "$GOOD_CONSUMED")"
BAD_CONSUMED_NO_AT="$(jq -c 'del(.consumed.at)' <<< "$GOOD_CONSUMED")"
for bad in 'not json' '{"version":99,"next_step":"WAITING_USER"}' '{"version":1,"next_step":"WHATEVER"}' '[]' \
           "$BAD_CONSUMED_BARE" "$BAD_TWO_OBJECTS" "$BAD_RESOLVED_NO_RESOLUTION" "$BAD_CONSUMED_NO_ATTEMPT" "$BAD_NO_ISSUES" \
           "$BAD_SNAPSHOT_EMPTY" "$BAD_SNAPSHOT_NO_DOCS" "$BAD_ISSUE_NO_OUTCOME" "$BAD_RESOLUTION_OUTCOME" "$BAD_CONSUMED_NO_AT"; do
  printf '%s' "$bad" > .agent-work/review-escalation-resume.json
  for args in "" --new-review-attempt; do
    rc="$(run_runner $args)"
    [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION_CORRUPT ] || { tail -5 "$TMP/run.log"; fail "3(손상 '$bad' $args): REVIEW_ESCALATION_CORRUPT 기대, 실제 $rc/$(reason)"; }
    no_models "3(손상 '$bad' $args)"
  done
  : > "$MOCK_LOG"; bash .claude/skills/feature/scripts/impl-review-loop.sh > "$TMP/loop.log" 2>&1; rc=$?
  [ "$rc" -eq 2 ] && [ "$(jq -r .status .agent-work/state.json)" = REVIEW_ESCALATION_CORRUPT ] || { tail -5 "$TMP/loop.log"; fail "3(손상 '$bad' 리뷰 루프): REVIEW_ESCALATION_CORRUPT 기대 ($rc)"; }
  no_models "3(손상 '$bad' 리뷰 루프)"
  [ "$(cat .agent-work/review-escalation-resume.json)" = "$bad" ] || fail "3(손상 '$bad'): 손상된 대기 기록이 바뀜"
done
cp "$TMP/esc.keep" .agent-work/review-escalation-resume.json
[ "$(snap | shasum -a 256)" = "$S0" ] || fail "3(손상): 복구 뒤 대기·체크포인트·원장이 처음과 다름"
pass "3: 무응답·일부·잘못된 ID/attempt/digest/feature·중복·schema 위반·플레이스홀더·STOP — 모델 0회, 대기·체크포인트·원장 불변"

# ===== 사례 5: 경쟁·재개 =====
# 대기 중 source 변경 → FIX 거부(다른 소스에 자동 적용 금지), 되돌리면 수용
cp src/u01.txt "$TMP/u01.keep"; echo "사람이 고침" >> src/u01.txt
invalid source-changed "$TMP/b.json" '피처 범위 코드'
cp "$TMP/u01.keep" src/u01.txt
# 대기 중 범위 밖 파일 변경 → 거부(수용했다면 연결 attempt 의 수정자 write-set 검사가 그 변경을 수정자 탓 SCOPE_VIOLATION 으로 잡는다)
echo "다른 세션" > outside.txt
invalid out-of-scope "$TMP/b.json" '작업 트리(범위 밖 포함'
mv outside.txt "$TMP/outside.keep"
# 원본 리뷰 변조 → 거부
R="$(esc .review)"; cp "$R" "$TMP/review.keep"; jq '.issues[0].required_outcome="바뀜"' "$TMP/review.keep" > "$R"
invalid review-tampered "$TMP/b.json" '원본 리뷰'
cp "$TMP/review.keep" "$R"
# 수용 직후 중단(러너 밖에서 수용만) → source 변경 → STALE(0회) → 되돌리면 같은 결정이 한 번만 소비된다
cfg review_resolution_accept "$TMP/b.json" || fail "5: 수용 실패"
[ "$(esc .next_step)" = RESOLVED ] || fail "5: RESOLVED 아님"
echo "사람이 또 고침" >> src/u01.txt
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_STALE ] || fail "5: STALE 기대 ($rc/$(reason))"; no_models "5(STALE)"
cp "$TMP/u01.keep" src/u01.txt
# 수용 뒤(연결 전) 원본 리뷰 변조 → STALE — 수정자 입력·직전 리뷰가 바뀐 리뷰로 만들어지지 않는다
jq '.issues[0].required_outcome="수용 뒤 바뀜"' "$TMP/review.keep" > "$R"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_STALE ] && jq -r .detail .agent-work/run-state.json | grep -q '원본 리뷰' \
  || fail "5: 수용 뒤 원본 리뷰 변조가 STALE 로 막히지 않음 ($rc/$(reason))"
no_models "5(수용 뒤 리뷰 변조)"; [ "$(esc .next_step)" = RESOLVED ] || fail "5: 리뷰 변조로 결정이 소비됨"
cp "$TMP/review.keep" "$R"
# 같은 답 재제출은 멱등(DUPLICATE) — 원장 줄이 늘지 않는다. 수정자는 1회 실패 → 재실행은 같은 attempt·같은 결정(재소비 없음)
touch "$MOCK_STATE/fixer-fail"
rc="$(run_runner --review-resolution "$TMP/b.json")"
[ "$rc" -ne 0 ] && [ "$(calls)" = "fixer FAIL" ] || { tail -20 "$TMP/run.log"; fail "5: 수정자 실패로 멈춰야 함 ($rc, $(calls))"; }
grep -q '이미 수용한 같은 답' "$TMP/run.log" || fail "5: 같은 답 재제출이 DUPLICATE 로 처리되지 않음"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] && [ "$(esc .next_step)" = CONSUMED ] || fail "5: 원장 중복 또는 CONSUMED 아님"
[ "$(jq -r '.attempt, .next_step' .agent-work/review-impl.json | paste -sd/ -)" = "2/FIXER_PENDING" ] || fail "5: 수정자 실패 뒤 체크포인트가 attempt 2 FIXER_PENDING 이 아님"
# 연결 뒤 원본 리뷰 변조 → TAMPERED(모델 0회), 되돌리면 이어진다
jq '.issues[0].required_outcome="연결 뒤 바뀜"' "$TMP/review.keep" > "$R"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_TAMPERED ] && grep -q '원본 리뷰.*결정 수용 당시와 다르다' "$TMP/run.log" \
  || { tail -10 "$TMP/run.log"; fail "5: 연결 뒤 원본 리뷰 변조가 TAMPERED 로 막히지 않음 ($rc/$(reason))"; }
no_models "5(연결 뒤 리뷰 변조)"
cp "$TMP/review.keep" "$R"
reviews "ISSUES R-01 R-02"   # 변조 사례용: 수정자가 원장을 건드리면 결과를 받지 않는다
touch "$MOCK_STATE/fixer-tamper"
rc="$(run_runner)"
[ "$(calls)" = "fixer R-01,R-02" ] || fail "5: 재실행이 같은 attempt 의 수정자부터가 아님: $(calls)"
[ "$rc" -ne 0 ] && grep -q 'REVIEW_RESOLUTION_TAMPERED' "$TMP/run.log" || { tail -10 "$TMP/run.log"; fail "5: 수정자의 원장 변조가 막히지 않음 ($rc)"; }
[ ! -f .agent-work/.session-fixer-a02 ] || fail "5: 원장을 변조한 수정자 호출의 세션이 확정됨"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_TAMPERED ] || fail "5: 변조 뒤 재실행이 TAMPERED 로 멈추지 않음 ($rc/$(reason))"; no_models "5(TAMPERED)"
sed -i.bak '/forged/d' .agent-work/review-resolutions.jsonl && rm -f .agent-work/review-resolutions.jsonl.bak
reviews APPROVE
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "5: 원장 복구 뒤 DONE 기대 ($rc/$(status)/$(reason))"; }
[ "$(calls)" = "reviewer r2 ctx=1|full-test|full-lint" ] || fail "5: 복구 뒤 호출 불일치(수정 결과는 리뷰어가 본다): $(calls)"
pass "5: source·리뷰 변조 거부, 수용 직후 중단 뒤 STALE, 같은 답 멱등, 수정자 실패 뒤 같은 attempt(재소비 없음), 수정자의 원장 변조 → TAMPERED"
smoke_case_done fix; fi

if smoke_case decide; then
# ===== 사례 2: 복수 결정 =====
# DISPUTE 만 → 수정자 0회, 리뷰어가 근거를 받는다 → 독립 재판정이 이의를 기각(같은 이슈) → 새 에스컬레이션 ID → 이전 답 재전송 거부 → FIX+DISPUTE → 수정자는 FIX 만
to_deadlock 2
answer_file "$TMP/d.json" "R-01=DISPUTE:approach.md:L1 은 이 동작을 요구하지 않는다" "R-02=DISPUTE:코드가 이미 outcome 을 만족한다(src/u01.txt:L1)"
reviews "ISSUES R-01 R-02"
OLD_ID="$(esc .escalation_id)"
rc="$(run_runner --review-resolution "$TMP/d.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] || { tail -20 "$TMP/run.log"; fail "2: 이의가 기각돼 다시 교착해야 함 ($rc/$(reason))"; }
[ "$(calls)" = "reviewer r2 ctx=1" ] || fail "2: DISPUTE 만인데 호출 불일치(수정자 0회 기대): $(calls)"
P="$(ls -t "$MOCK_STATE"/reviewer-prompt-* | head -1)"
grep -q 'DISPUTE issues (user objections and evidence): R-01: approach.md:L1 은 이 동작을 요구하지 않는다' "$P" && grep -q 'Re-judge independently' "$P" || fail "2: 리뷰어 입력에 DISPUTE 근거가 없음"
grep -q 'the fixer ACCEPT/REJECT record = none (the fixer was not called in the previous round of this attempt' "$P" || fail "2: 수정자 없는 attempt 인데 리뷰어 입력이 이전 attempt 의 수정자 기록을 가리킴"
NEW_ID="$(esc .escalation_id)"
[ "$NEW_ID" != "$OLD_ID" ] && [ "$(esc .next_step)" = WAITING_USER ] && [ "$(esc .attempt)" = 2 ] || fail "2: 다시 막혔는데 새 에스컬레이션이 아님 ($OLD_ID → $NEW_ID)"
[ -f ".agent-work/reviews/review-escalations/$OLD_ID.json" ] || fail "2: 이전 에스컬레이션 기록이 보존되지 않음"
# R37: 결정 뒤에도 같은 지적이 다시 막으면 이력으로 이어 보인다(진단 — 자동 병합·기각 없음, issue 는 그대로)
jq -e --arg old "$OLD_ID" '.history.ordinal == 2 and ([.history.previous[].escalation_id] == [$old]) and .history.previous[0].outcome == "DISPUTE"
  and ([.history.repeated[] | "\(.id)<\(.previous_issue_id):\(.previous_action)"] == ["R-01<R-01:DISPUTE","R-02<R-02:DISPUTE"]) and (.history.since_first.model_calls | type == "number")
  and ([.issues[].id] == ["R-01","R-02"])' .agent-work/review-escalation-resume.json >/dev/null \
  || fail "2(R37): 반복 blocker 이력이 없거나 틀림: $(jq -c .history .agent-work/review-escalation-resume.json)"
jq -r .detail .agent-work/run-state.json | grep -q '\[이력\] 이 피처의 2번째 구현 리뷰 에스컬레이션' && jq -r .detail .agent-work/run-state.json | grep -q 'R-01 ← '"$OLD_ID"' 의 R-01(그때 DISPUTE)' \
  || fail "2(R37): detail 에 반복 이력이 없음: $(jq -r .detail .agent-work/run-state.json | grep -o '\[이력\].*' | head -c 300)"
[ "$(status)" != DONE ] || fail "2: 실제 APPROVE 없이 DONE"
rc="$(run_runner --review-resolution "$TMP/d.json")"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_INVALID ] || fail "2: 이전 결정 재전송이 거부되지 않음"; no_models "2(재전송)"
BEFORE="$(contract_state)"
answer_file "$TMP/m.json" R-01=FIX "R-02=DISPUTE:approach.md:L1 은 이 동작을 요구하지 않는다"
reviews APPROVE
rc="$(run_runner --review-resolution "$TMP/m.json")"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "2: FIX+DISPUTE → DONE 기대 ($rc/$(status)/$(reason))"; }
[ "$(calls)" = "fixer R-01|reviewer r2 ctx=1|full-test|full-lint" ] || fail "2: FIX+DISPUTE 호출 불일치(수정자는 FIX 이슈만): $(calls)"
[ "$(contract_state)" = "$BEFORE" ] || fail "2: 리뷰 결정이 계약·완료 기록을 바꿨다"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 2 ] || fail "2: 원장이 결정 2건이 아님"
pass "2: DISPUTE 만 → 수정자 0회·근거 전달·기각 시 새 에스컬레이션, 이전 답 재전송 거부, FIX+DISPUTE → 수정자는 FIX 만, 계약 불변"

# ===== 사례 4: 실제 계약 변경 =====
to_deadlock 4
user_decision 'R-01 지적에 맞게 구현 계약을 바꾼다' '바꾼다'
# feature_007: 원장 끝의 새 결정은 수용 전 게이트가 먼저 계획으로 멈추고 리뷰 결정 경로(--review-resolution)를 알린다(모델 0회) — 사용자 승인 뒤 적용하면 기존 리뷰 결정 게이트로 이어진다
rc="$(run_runner)"; case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) fail "4: 대기 중 새 결정이 수용 전 게이트에서 멈추지 않음 ($rc/$(reason))";; esac
jq -r .detail .agent-work/run-state.json | grep -q -- '--review-resolution' || fail "4: 게이트 안내에 리뷰 결정 경로가 없음"
no_models "4(수용 전 게이트)"
contract_fixture_approved_run "$RUN" --contract-change-apply "$(jq -r .plan_id "$(ls -t .agent-work/contract-change/plans/*.json | head -1)")" > "$TMP/apply.log" 2>&1 || { tail -20 "$TMP/apply.log"; fail "4: 승인 계획 적용 실패"; }
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] && jq -r .detail .agent-work/run-state.json | grep -q 'CONTRACT_CHANGE 로 답하고' || fail "4: 대기 중 계약 변경 안내가 없음 ($(reason))"
no_models "4(대기 중 계약 변경)"
answer_file "$TMP/c.json" R-01=FIX R-02=FIX
S0="$(snap | shasum -a 256)"
invalid contract-drift "$TMP/c.json" 'impl 합의 입력'
answer_file "$TMP/cc.json" R-01=CONTRACT_CHANGE R-02=FIX
rc="$(run_runner --review-resolution "$TMP/cc.json")"
[ "$(esc .next_step)" = SUPERSEDED ] && [ "$(esc .superseded_from)" = CONTRACT_CHANGE_PENDING ] || fail "4: CONTRACT_CHANGE + 바뀐 계약 → SUPERSEDED 기대 ($(esc .next_step))"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] || { tail -20 "$TMP/run.log"; fail "4: 계약 변경은 기존 영향 확정 경로로 가야 함 ($rc/$(reason))"; }
no_models "4(영향 확정)"
# CONTRACT_CHANGE 인데 계약이 그대로면 0회 대기
to_deadlock 4b
answer_file "$TMP/cc2.json" R-01=CONTRACT_CHANGE R-02=CONTRACT_CHANGE
rc="$(run_runner --review-resolution "$TMP/cc2.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_CONTRACT_CHANGE_PENDING ] && [ "$(esc .next_step)" = CONTRACT_CHANGE_PENDING ] || fail "4b: REVIEW_CONTRACT_CHANGE_PENDING 기대 ($rc/$(reason))"
no_models "4b"
rc="$(run_runner)"; [ "$(reason)" = REVIEW_CONTRACT_CHANGE_PENDING ] || fail "4b: 재실행이 같은 대기가 아님"; no_models "4b(재실행)"
# 명시적 새 리뷰(--new-review-attempt)는 대기를 닫고 새 attempt Round 1 로 간다(결정 없이)
reviews APPROVE
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(calls)" = "reviewer r1 ctx=0|full-test|full-lint" ] && [ "$(esc .next_step)" = SUPERSEDED ] || { tail -20 "$TMP/run.log"; fail "4b: --new-review-attempt 가 새 Round 1 리뷰로 가지 않음 ($rc, $(calls))"; }
pass "4: 대기 중 계약 결정 추가 → FIX 사전 차단·안내, CONTRACT_CHANGE → 기존 영향 확정 경로, 계약 그대로면 0회 대기, --new-review-attempt 로 명시적 새 리뷰"

A2=.agent-work/reviews/impl-attempt-02

# ===== 사례 7: 수정자 중단 복구·리뷰 입력 지문 =====
# 수정자가 판정 파일을 쓰고 코드를 고친 뒤 죽은 재개 — 같은 수정을 다시 시키지 않고 다음 리뷰어가 그 attempt·라운드의 판정 파일을 받는다. 그 파일은 리뷰 입력 지문에 들어간다
to_deadlock 7
answer_file "$TMP/r7.json" R-01=FIX R-02=FIX
touch "$MOCK_STATE/fixer-fail"
rc="$(run_runner --review-resolution "$TMP/r7.json")"
FD="$A2/fixer-dispositions-round-01.jsonl"
[ "$rc" -ne 0 ] && [ "$(calls)" = "fixer FAIL" ] && [ -f "$FD" ] && [ ! -s "$FD" ] || fail "7: 수정자 호출 전 빈 판정 파일이 준비되지 않음 ($rc, $(calls))"
echo "fixed R-01,R-02" >> src/u01.txt
printf '%s\n' '{"issue_id":"R-01","disposition":"ACCEPT","reason":"src/u01.txt:L1"}' '{"issue_id":"R-02","disposition":"REJECT","reason":"contract:IMP-001 — 계약에 없는 요구"}' >> "$FD"
reviews INVALID
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] && [ "$(calls)" = "reviewer r2 ctx=1" ] || { tail -10 "$TMP/run.log"; fail "7: 부분 수정 재개 → 리뷰어 1회 → 무효 출력 기대 ($rc/$(reason), $(calls))"; }
P="$(ls -t "$MOCK_STATE"/reviewer-prompt-* | head -1)"
grep -q 'fixer-dispositions-round-01.jsonl (the Round 1 fixer dispositions of this attempt' "$P" || fail "7: 리뷰어 입력이 수정자 판정 파일을 가리키지 않음"
grep -q 'the fixer was not called' "$P" && fail "7: 수정자를 부른 attempt 인데 미호출로 안내"
jq -e --arg s "$(cfg sha256_stdin < "$FD")" '.input.fixer_dispositions_sha256 == $s' .agent-work/reviews/invalid-review.json >/dev/null || fail "7: 리뷰 입력 지문에 수정자 판정 파일 해시가 없음"
echo '{"issue_id":"R-01","disposition":"DEFER","reason":"덧붙인 줄"}' >> "$FD"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] && jq -r .detail .agent-work/run-state.json | grep -q 'fixer_dispositions_sha256' || fail "7: 수정자 판정 파일이 바뀌었는데 무효 출력 재검증이 입력 변경을 잡지 않음 ($(reason))"
no_models "7(판정 파일 변경)"
pass "7: 수정자 중단 복구 — 이 attempt·라운드의 판정 파일을 다음 리뷰어가 받고, 그 파일의 해시가 리뷰 입력 지문에 들어가 변경을 잡음"

# ===== 사례 8: MAX_ROUNDS 에스컬레이션 =====
fresh; reviews "ISSUES R-01" "ISSUES R-01~v2"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] && [ "$(esc .reason)" = MAX_ROUNDS_EXCEEDED ] && [ "$(esc .attempt)/$(esc .round)" = 1/2 ] \
  || { tail -10 "$TMP/run.log"; fail "8: MAX_ROUNDS 에스컬레이션 기대 ($rc/$(reason)/$(esc .reason 2>/dev/null))"; }
case "$(calls)" in *"reviewer r1 ctx=0|fixer R-01|reviewer r2 ctx=0") ;; *) fail "8: 한도까지의 호출 불일치: $(calls)";; esac
answer_file "$TMP/m8.json" R-01=FIX
reviews APPROVE
rc="$(run_runner --review-resolution "$TMP/m8.json")"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls)" = "fixer R-01|reviewer r2 ctx=1|full-test|full-lint" ] || { tail -10 "$TMP/run.log"; fail "8: FIX 결정 → 수정자 → 리뷰 → DONE 기대 ($rc/$(status), $(calls))"; }
[ "$(jq -r '.issues[0].required_outcome' "$A2/review-resolution-fixer-input.json")" = "outcome R-01 v2" ] || fail "8: 수정자 입력이 한도에 닿은 마지막 리뷰가 아님"
pass "8: MAX_ROUNDS 에스컬레이션 → FIX → 마지막 리뷰 기준 수정자 → 새 attempt 리뷰 → DONE"

# ===== 사례 9: 연결 attempt 의 복수 라운드 =====
cfg_set MAX_IMPL_ROUNDS 2
to_deadlock 9
answer_file "$TMP/r9.json" R-01=FIX R-02=FIX
reviews "ISSUES R-01~v2" APPROVE
rc="$(run_runner --review-resolution "$TMP/r9.json")"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls)" = "fixer R-01,R-02|reviewer r2 ctx=1|fixer R-01|reviewer r2 ctx=1|full-test|full-lint" ] \
  || { tail -10 "$TMP/run.log"; fail "9: 두 라운드 기대 ($rc/$(status), $(calls))"; }
jq -e '.attempt==2 and .round==3 and .next_step=="APPROVE"' .agent-work/review-impl.json >/dev/null || fail "9: 체크포인트가 attempt 2 round 3 APPROVE 가 아님"
jq -e '.issue_id=="R-01"' "$A2/fixer-dispositions-round-02.jsonl" >/dev/null && [ "$(wc -l < "$A2/fixer-dispositions-round-02.jsonl" | tr -d ' ')" = 1 ] || fail "9: round 2 수정자 판정 분리 불일치"
P="$(ls -t "$MOCK_STATE"/reviewer-prompt-* | head -1)"
grep -q 'fixer-dispositions-round-02.jsonl (the Round 2 fixer dispositions of this attempt' "$P" || fail "9: round 3 리뷰어가 round 2 수정자 판정을 받지 않음"
grep -q 'USER REVIEW DECISION — source of this attempt' "$P" && ! grep -q 'FIX-confirmed issues' "$P" && ! grep -q 'That review is the previous review for this round' "$P" || fail "9: round 3 에도 결정 직후 전용 문구가 실림"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] || fail "9: 결정이 다시 소비됨"
cp "$TMP/cfg.orig" "$CFG"
pass "9: 연결 attempt 복수 라운드 — 라운드별 수정자 기록 분리, 결정 직후 문구는 round 2 에만, 결정 1회 소비"
smoke_case_done decide; fi

if smoke_case gates; then
# ===== 사례 10: FAST_CHECK·UNIT_CHECK 게이트 연계 =====
printf '%s\n' '#!/usr/bin/env bash' 'echo "fast-check" >> "$MOCK_LOG"' \
  'if [ -f "$MOCK_STATE/fast-fail" ]; then mv "$MOCK_STATE/fast-fail" "$MOCK_STATE/fast-fail.used"; echo "RULE-1 src/u01.txt:L1 위반"; exit 1; fi' 'exit 0' > "$TMP/bin/fast-check"
printf '%s\n' '#!/usr/bin/env bash' 'echo "unit-check $UNIT_CHECK_UNIT_ID" >> "$MOCK_LOG"' 'exit 0' > "$TMP/bin/unit-check"
chmod +x "$TMP/bin/fast-check" "$TMP/bin/unit-check"
cfg_set FAST_CHECK_CMD "$TMP/bin/fast-check"; cfg_set UNIT_CHECK_CMD "$TMP/bin/unit-check"
fresh; reviews "ISSUES R-01 R-02" "ISSUES R-01 R-02"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_ESCALATION ] || { tail -10 "$TMP/run.log"; fail "10: 검사 설정 상태의 교착 기대 ($rc/$(reason))"; }
answer_file "$TMP/r10.json" R-01=FIX "R-02=DISPUTE:approach.md:L1 은 이 동작을 요구하지 않는다"
touch "$MOCK_STATE/fast-fail"; reviews APPROVE
rc="$(run_runner --review-resolution "$TMP/r10.json")"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -10 "$TMP/run.log"; fail "10: 검사 연계 뒤 DONE 기대 ($rc/$(status)/$(reason), $(calls))"; }
# 수정자 → unit 검사 재실행 → 빠른 검사 위반(리뷰어 전) → 워커 수정 턴 → 빠른 검사 통과 → 리뷰어 — 수정자·리뷰어 각 1회.
# 워커 수정 턴이 코드를 바꿔 새 attempt Round 1 이 되지만, 결정 이력(FIX 출처·DISPUTE 근거)은 참고 이력으로 승계돼 리뷰어에 실린다
case "$(calls)" in "fixer R-01|"*"unit-check 01-intake|"*"fast-check|worker check-fix|"*"fast-check|reviewer r1 ctx=1|full-test|full-lint") ;;
  *) fail "10: 수정자 → unit 검사 → 빠른 검사 위반 → 워커 수정 → 빠른 검사 → 리뷰어(결정 이력) 순서가 아님: $(calls)";; esac
[ "$(grep -c '^fixer' "$MOCK_LOG")" = 1 ] && [ "$(grep -c '^reviewer' "$MOCK_LOG")" = 1 ] || fail "10: 수정자·리뷰어가 1회씩이 아님: $(calls)"
A3=.agent-work/reviews/impl-attempt-03
jq -e --arg id "$(esc .escalation_id)" '.escalation_id==$id' "$A3/review-resolution-carry.json" >/dev/null || fail "10: 새 attempt 에 결정 이력 승계 기록이 없음"
P="$(ls -t "$MOCK_STATE"/reviewer-prompt-* | head -1)"
grep -q '\[USER REVIEW DECISION HISTORY — reference\]' "$P" && grep -q 'DISPUTE history (user objections and evidence): R-02: approach.md:L1 은 이 동작을 요구하지 않는다' "$P" \
  && grep -q 'FIX history: R-01' "$P" && grep -q 'judge independently' "$P" || fail "10: 승계 attempt 리뷰어 입력에 FIX·DISPUTE 이력과 독립 판정 지시가 없음"
grep -q 'FIX-confirmed issues\|That review is the previous review for this round' "$P" && fail "10: 승계 attempt 에 연결 attempt 전용 문구가 실림"
jq -e '.attempt==3 and (.contract_docs_sha256["review-resolution-carry"]|type=="string") and (.contract_docs_sha256|has("review-resolution")|not)' .agent-work/review-impl.json >/dev/null \
  || fail "10: 승계 attempt 의 승인 지문에 승계 결정 해시가 없음"
cfg impl_approval_current || fail "10: 승계 attempt 의 승인이 현재 계약에 대해 유효하지 않음"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] && [ "$(esc .next_step)" = CONSUMED ] || fail "10: 결정이 다시 소비됐거나 CONSUMED 아님"
# 승계 기록의 어느 필드를 바꿔도 승인 지문이 달라진다(결정 해시만이 아니라 기록 전체)
cp "$A3/review-resolution-carry.json" "$TMP/carry.keep"
for mut in '.resolution_sha256="forged"' '.contract_changed="다른 내용"' '.carried_from=".agent-work/reviews/impl-attempt-01/review-resolution-link.json"' \
           '.version=2' '.carried_at="2000-01-01"' '. + {extra:true}'; do
  jq "$mut" "$TMP/carry.keep" > "$A3/review-resolution-carry.json"
  cfg impl_approval_current && fail "10: 승계 기록 변조($mut) 뒤에도 승인이 유효"
done
cp "$TMP/carry.keep" "$A3/review-resolution-carry.json"
cfg impl_approval_current || fail "10: 승계 기록을 되돌렸는데 승인이 무효"
# 디렉터리만 만들고 멈춘 빈 attempt 는 건너뛰고 결정 이력을 잇는다. 승계 기록을 쓰지 못하면 2(호출자가 멈춘다)
mkdir -p .agent-work/reviews/impl-attempt-04 .agent-work/reviews/impl-attempt-05
cfg review_resolution_carry_into .agent-work/reviews/impl-attempt-05 || fail "10: 빈 attempt 를 건너뛰고 승계하지 못함"
[ "$(jq -r .carried_from .agent-work/reviews/impl-attempt-05/review-resolution-carry.json)" = "$A3/review-resolution-carry.json" ] || fail "10: 빈 attempt 뒤 승계 출처가 직전 비어 있지 않은 attempt 가 아님"
cfg review_resolution_carry_identity .agent-work/reviews/impl-attempt-05 >/dev/null || fail "10: 빈 attempt 뒤 승계 기록이 무결성 검사를 통과하지 못함"
mkdir -p .agent-work/reviews/impl-attempt-06 && chmod 555 .agent-work/reviews/impl-attempt-06
cfg review_resolution_carry_into .agent-work/reviews/impl-attempt-06; rc=$?
chmod 755 .agent-work/reviews/impl-attempt-06
[ "$rc" -eq 2 ] || fail "10: 승계 기록 저장 실패가 2 로 보고되지 않음 ($rc)"
# 저장 도중 멈춰 임시 파일만 남은 attempt 도 빈 attempt 로 보고 건너뛴다
printf 'partial\n' > .agent-work/reviews/impl-attempt-06/review-resolution-carry.json.tmp
mkdir -p .agent-work/reviews/impl-attempt-07
cfg review_resolution_carry_into .agent-work/reviews/impl-attempt-07 || fail "10: 임시 파일만 남은 attempt 를 건너뛰고 승계하지 못함"
[ "$(jq -r .carried_from .agent-work/reviews/impl-attempt-07/review-resolution-carry.json)" = ".agent-work/reviews/impl-attempt-05/review-resolution-carry.json" ] \
  || fail "10: 임시 파일만 남은 attempt 뒤 승계 출처가 직전 완성 attempt 가 아님 ($(jq -r .carried_from .agent-work/reviews/impl-attempt-07/review-resolution-carry.json))"
cfg review_resolution_carry_identity .agent-work/reviews/impl-attempt-07 >/dev/null || fail "10: 임시 파일만 남은 attempt 뒤 승계 기록이 무결성 검사를 통과하지 못함"
cp "$TMP/cfg.orig" "$CFG"
pass "10: FIX 수정자 뒤 unit 검사 재실행 → 빠른 검사 위반은 리뷰어 전에 워커 수정 턴으로 → 새 attempt 에 결정 이력(FIX·DISPUTE) 참고 승계 → 리뷰 → DONE, 수정자·리뷰어 1회, 결정 1회 소비, 승계 변조는 승인 무효"

# ===== 사례 11: 연결 attempt 의 DOC_GAP =====
to_deadlock 11
answer_file "$TMP/r11.json" R-01=FIX R-02=FIX
reviews "DOCGAP R-01"
rc="$(run_runner --review-resolution "$TMP/r11.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] && [ "$(calls)" = "fixer R-01,R-02|reviewer r2 ctx=1" ] || { tail -10 "$TMP/run.log"; fail "11: 연결 attempt 리뷰어 DOC_GAP → REVIEW_DOC_GAP 기대 ($rc/$(reason), $(calls))"; }
[ "$(esc .next_step)" = CONSUMED ] || fail "11: DOC_GAP 중단이 리뷰 결정 상태를 바꿈 ($(esc .next_step))"
TAG="$(jq -r '.gaps[0].tag' .agent-work/doc-gap-resume.json)"
user_decision 'Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가' 'Map 사전 인덱스' "$TMP/repo" REVIEW_ISSUE "$TAG"
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 "$TAG"
reviews APPROVE
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -10 "$TMP/run.log"; fail "11: DOC_GAP 답 뒤 DONE 기대 ($rc/$(status)/$(reason), $(calls))"; }
case "$(calls)" in "review-gap-worker|"*"reviewer "*"full-test|full-lint") ;; *) fail "11: review-gap 워커 → 리뷰어 순서가 아님: $(calls)";; esac
grep -qE 'validator|designer|fixer' "$MOCK_LOG" && fail "11: DOC_GAP 답 뒤 검증자·디자이너·수정자가 불림: $(calls)"
[ "$(wc -l < .agent-work/review-resolutions.jsonl | tr -d ' ')" = 1 ] && [ "$(esc .next_step)" = CONSUMED ] || fail "11: 리뷰 결정이 다시 소비됨"
# DOC_GAP 답이 계약 입력(USER_DECISION·DEC)을 바꿨다 — 이력은 승계하되 바뀐 항목을 기록하고, 리뷰어에게 근거를 현재 계약으로 먼저 확인하라고 경고한다
C11="$(ls .agent-work/reviews/impl-attempt-*/review-resolution-carry.json 2>/dev/null | tail -1)"
[ -n "$C11" ] && jq -e '.contract_changed | test("impl 합의 입력")' "$C11" >/dev/null || fail "11: 계약이 바뀐 승계 기록에 바뀐 항목이 없음: $(cat "$C11" 2>/dev/null)"
grep -q '결정 이후 계약 입력이 바뀐 채 이력을 승계함' "$TMP/run.log" || fail "11: 계약 변경 뒤 승계 경고가 로그에 없음"
P="$(ls -t "$MOCK_STATE"/reviewer-prompt-* | head -1)"
grep -q '\[USER REVIEW DECISION HISTORY — reference\]' "$P" && grep -q '\[CAUTION\] Contract inputs changed after this decision' "$P" && grep -q 'FIX history: R-01, R-02' "$P" \
  || fail "11: 계약 변경 뒤 승계한 이력·경고가 리뷰어 입력에 없음"
pass "11: 연결 attempt 리뷰어 DOC_GAP → 사용자 답 → review-gap 워커 → 리뷰 → DONE, 검증자·디자이너·수정자 0회, 결정 1회 소비, 계약 변경 뒤에도 경고를 붙여 이력 승계"

# ===== 사례 12: G3 — 수정자가 계약 정본을 고치면 CONTRACT_TAMPERED =====
to_deadlock 12
answer_file "$TMP/r12.json" R-01=FIX R-02=FIX
touch "$MOCK_STATE/fixer-contract"
C12="$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)"
rc="$(run_runner --review-resolution "$TMP/r12.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_TAMPERED ] && [ "$(calls)" = "fixer R-01,R-02" ] || { tail -10 "$TMP/run.log"; fail "12: 수정자의 정본 변경이 CONTRACT_TAMPERED 가 아님 ($rc/$(reason), $(calls))"; }
[ "$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)" != "$C12" ] || fail "12: 전제 — 수정자가 정본을 바꾸지 않음"
jq -s -e '[.[] | select(.type=="DISPOSITION" and .attempt=="2")] | length == 0' .agent-work/decisions.jsonl >/dev/null || fail "12: 정본을 변조한 수정자 호출의 판정이 원장에 붙음"
pass "12: 수정자가 계약 정본을 고치면 G3 CONTRACT_TAMPERED(원복 없음, 판정 미반영)"
smoke_case_done gates; fi

if smoke_case accept; then
# ===== 사례 13(goal 71 R38·R39·R40): ACCEPT_CURRENT — 리뷰 승인 없이 지금 코드를 수용(DONE 아님), 모델 없는 최종 검사, 종료 뒤 재호출 0 =====
to_deadlock 13
S13="$(snap | shasum -a 256)"
fp_state() { [ -f .agent-work/approved.fingerprint ] && shasum -a 256 < .agent-work/approved.fingerprint || echo none; }
FP13="$(fp_state)"
# (a) 다른 행동과 섞인 ACCEPT_CURRENT 는 거부 — 일부 issue 만 위험을 받아들이는 수용은 없다
answer_file "$TMP/m13.json" R-01=ACCEPT_CURRENT R-02=FIX
rc="$(run_runner --review-resolution "$TMP/m13.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_RESOLUTION_INVALID ] && jq -r .detail .agent-work/run-state.json | grep -qF 'ACCEPT_CURRENT 는 모든 issue 에 함께' \
  || fail "13(a): 섞인 ACCEPT_CURRENT 가 거부되지 않음 ($rc/$(reason))"
no_models "13(a)"; [ "$(snap | shasum -a 256)" = "$S13" ] || fail "13(a): 거부했는데 대기 기록·원장이 바뀜"
# (b) 수용 뒤 검사 실패 → 수정 턴 없이 멈춤(워커·수정자·리뷰어 0회), 수용 기록 없음
cp "$CFG" "$TMP/cfg.13"
sed -i.bak "s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log; exit 1\"|" "$CFG" && rm -f "$CFG.bak"
answer_file "$TMP/a13.json" R-01=ACCEPT_CURRENT R-02=ACCEPT_CURRENT
rc="$(run_runner --review-resolution "$TMP/a13.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = USER_ACCEPTANCE_VERIFY_FAILED ] && [ "$(calls)" = full-test ] && [ "$(esc .next_step)" = ACCEPTED ] && [ ! -e .agent-work/user-acceptance.json ] \
  || { tail -5 "$TMP/run.log"; fail "13(b): 수용 뒤 검사 실패가 수정 턴 없는 중단이 아님 ($rc/$(reason), 호출 $(calls), 상태 $(esc .next_step))"; }
jq -e '.outcome == "ACCEPT_CURRENT"' <(tail -1 .agent-work/review-resolutions.jsonl) >/dev/null || fail "13(b): 원장에 ACCEPT_CURRENT 결정이 남지 않음"
# (b2) 검사 실패 뒤 같은 결정 파일 재제출 → DUPLICATE 로 받아 검사만 다시 돈다(원장 줄 추가 없음)
L13="$(wc -l < .agent-work/review-resolutions.jsonl)"
rc="$(run_runner --review-resolution "$TMP/a13.json")"
[ "$rc" -eq 2 ] && [ "$(reason)" = USER_ACCEPTANCE_VERIFY_FAILED ] && [ "$(calls)" = full-test ] && grep -q '이미 수용한 같은 답' "$TMP/run.log" && [ "$(wc -l < .agent-work/review-resolutions.jsonl)" = "$L13" ] \
  || { tail -5 "$TMP/run.log"; fail "13(b2): 검사 실패 뒤 같은 결정 재제출이 검사 재실행으로 이어지지 않음 ($rc/$(reason), 호출 $(calls))"; }
# (c) 검사 실패 상태에서 코드가 바뀌면 수용한 코드가 아니다 — 모델·검사 0회로 STALE
cp src/u02.txt "$TMP/u02.13"; echo "edited after acceptance" >> src/u02.txt
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = USER_ACCEPTANCE_STALE ] || fail "13(c): 수용 뒤 코드 변경이 STALE 로 멈추지 않음 ($rc/$(reason))"; no_models "13(c)"
cp "$TMP/u02.13" src/u02.txt
# (d) 환경을 고친 뒤 재실행 → 검사만(full-test·full-lint) 돌고 USER_ACCEPTED_UNAPPROVED, 승인 지문·리뷰 체크포인트는 만들지 않는다
cp "$TMP/cfg.13" "$CFG"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = USER_ACCEPTED_UNAPPROVED ] && [ "$(calls)" = "full-test|full-lint" ] || { tail -8 "$TMP/run.log"; fail "13(d): 검사만 돌고 USER_ACCEPTED_UNAPPROVED 가 아님 ($rc/$(status), 호출 $(calls))"; }
[ "$(fp_state)" = "$FP13" ] && [ "$(jq -r .next_step .agent-work/review-impl.json)" != APPROVE ] || fail "13(d): 수용이 승인 지문·리뷰 APPROVE 를 만들거나 바꿈"
jq -e --arg id "$(esc .escalation_id)" '.escalation_id == $id and .review_status == "NOT_APPROVED" and .user_acceptance == "ACCEPT_CURRENT" and .verification.status == "PASS"
  and .verification.unit_checks == "NOT_RERUN" and ([.unresolved_issues[].id] == ["R-01","R-02"]) and .apply_status == "NOT_APPLIED"' .agent-work/user-acceptance.json >/dev/null \
  || fail "13(d): 수용 기록 불일치: $(cat .agent-work/user-acceptance.json)"
jq -r .detail .agent-work/run-state.json | grep -q 'DONE 아님' || fail "13(d): 종료 detail 이 DONE 과 구분되지 않음"
grep -q 'SKILL REFERENCE\] USER_ACCEPTED_UNAPPROVED' "$TMP/run.log" || fail "13(d): 종료 참조 안내가 없음"
# §15.4: 사후 보고서가 리뷰·검증·수용·반영을 나눠 적는다(DONE·승인됨이라고 쓰지 않는다)
jq -e '.version == 4 and .status == "USER_ACCEPTED_UNAPPROVED" and .outcome.review_status == "NOT_APPROVED" and .outcome.verification_status == "PASS"
  and .outcome.user_acceptance == "ACCEPT_CURRENT" and .outcome.apply_status == "NOT_APPLIED" and ([.outcome.unresolved_issues[].id] == ["R-01","R-02"])
  and .outcome.summary == "검사 통과 / 리뷰 미승인 / 사용자 예외 수용 / 원본 미반영 / 제품 수동 인수 NOT_REQUIRED" and .outcome.product_acceptance.status == "NOT_REQUIRED" and .outcome.product_acceptance.accepted == false' .agent-work/post-run-report.json >/dev/null \
  || fail "13(d): 사후 보고서가 수용 종료를 구분하지 않음: $(jq -c '{version,status,outcome}' .agent-work/post-run-report.json 2>/dev/null)"
# (e) 종료 뒤: 옵션 없는 재실행·재승인·새 리뷰 시도·결정 재제출 모두 모델 0회, 상태 바이트 불변
done13() { cat .agent-work/run-state.json .agent-work/user-acceptance.json .agent-work/review-escalation-resume.json .agent-work/review-resolutions.jsonl .agent-work/review-impl.json | shasum -a 256; }
D13="$(done13)"
rc="$(run_runner)"; [ "$rc" -eq 0 ] && grep -q '사용자 수용으로 끝난 피처(DONE 아님)' "$TMP/run.log" || fail "13(e): 옵션 없는 재실행이 종료 상태를 보고하지 않음 ($rc)"; no_models "13(e) 재실행"
for opt in --new-review-attempt; do   # --reapprove 는 --feature 모드 전용 — 사례 14
  rc="$(run_runner $opt)"; [ "$rc" -eq 1 ] && grep -q 'USER_ACCEPTED_UNAPPROVED' "$TMP/run.log" || fail "13(e): $opt 가 거부되지 않음 ($rc)"; no_models "13(e) $opt"
done
rc="$(run_runner --review-resolution "$TMP/a13.json")"; [ "$rc" -eq 1 ] || fail "13(e): 수용 뒤 결정 재제출이 거부되지 않음 ($rc)"; no_models "13(e) 재제출"
[ "$(done13)" = "$D13" ] || fail "13(e): 종료 뒤 호출이 상태를 바꿈"
# (f) 종료 뒤 코드가 바뀌면 경고만(상태 불변, 모델 0회) — 반영은 거부된다(사례 14)
echo "edited after end" >> src/u02.txt
rc="$(run_runner)"; [ "$rc" -eq 0 ] && grep -q '\[WARN\] 사용자 수용 기록이 지금 상태와 맞지 않는다' "$TMP/run.log" && [ "$(done13)" = "$D13" ] || fail "13(f): 종료 뒤 변경 경고가 없거나 상태가 바뀜"
no_models "13(f)"; cp "$TMP/u02.13" src/u02.txt
pass "13: ACCEPT_CURRENT — 섞인 답 거부, 수용 뒤 검사 실패·코드 변경은 수정 턴 없이 멈춤, 통과하면 USER_ACCEPTED_UNAPPROVED(승인 지문·APPROVE 없음), 종료 뒤 재실행·새 리뷰 시도·재제출 모델 0회·상태 불변"

# ===== 사례 14(goal 71 R39·R41·R42·R44·R45): --apply-unapproved — 정상 finalize 엔진의 미승인 모드(계획·병합 결과 결정·반영·재실행) =====
N=$((N + 1)); [ ! -d .agent-work ] || mv .agent-work "$TMP/old-work-$N"; mkdir -p "$TMP/old-state-$N"; mv "$MOCK_STATE"/* "$TMP/old-state-$N/" 2>/dev/null
git checkout -q -- src
F14=f14; WT14="$TMP/repo-feature-$F14"
rc="$(run_runner --feature "$F14")"; [ "$rc" -eq 3 ] && [ -d "$WT14" ] || { tail -5 "$TMP/run.log"; fail "14: 피처 worktree 부트스트랩 실패 ($rc)"; }
CONTRACT_FEATURE_ID="$F14" contract_fixture_json "$F14" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-store:src/u02.txt:$TMP/bin/test-unit" \
  | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract14.json" \
  && contract_fixture_write "$WT14" "$TMP/contract14.json" \
  && ( cd "$WT14" && source "$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh" && contract_draft_accept "$F14" 1 ) >/dev/null 2>&1 || fail "14: 피처 계약 수용 실패"
reviews "ISSUES R-01 R-02" "ISSUES R-01 R-02"
rc="$(run_runner --feature "$F14")"
[ "$rc" -eq 2 ] && [ "$(jq -r .reason "$WT14/.agent-work/run-state.json")" = REVIEW_ESCALATION ] || { tail -8 "$TMP/run.log"; fail "14: 피처 worktree 리뷰 교착이 아님 ($rc)"; }
( cd "$WT14" && answer_file "$TMP/a14.json" R-01=ACCEPT_CURRENT R-02=ACCEPT_CURRENT )
rc="$(run_runner --feature "$F14" --review-resolution "$TMP/a14.json")"
[ "$rc" -eq 0 ] && [ "$(jq -r .status "$WT14/.agent-work/run-state.json")" = USER_ACCEPTED_UNAPPROVED ] && [ "$(calls)" = "full-test|full-lint" ] \
  || { tail -8 "$TMP/run.log"; fail "14: 피처 worktree 의 수용이 USER_ACCEPTED_UNAPPROVED 가 아님 ($rc, 호출 $(calls))"; }
# 원본에 다른 세션의 변경: 피처가 건드리지 않은 파일의 staged 수정 + untracked 파일
echo "other session staged" > src/other.txt && git add src/other.txt && echo "other session untracked" > notes.txt
raw14() { shasum -a 256 "$(git rev-parse --git-path index)" | awk '{print $1}'; }
src14() { ( source "$LOADER"; snapshot_worktree_tree ); }
archives14() { ls -1d .agent-work/archive/worktree/"$F14"/*/ 2>/dev/null | wc -l | tr -d ' '; }
IDX14="$(raw14)"; HEAD14="$(git rev-parse HEAD)"; O14="$(src14)"
# (a) 정상 finalize·재승인은 미승인 결과를 받지 않는다(원본 불변)
rc="$(run_runner --feature "$F14" --finalize)"; [ "$rc" -eq 1 ] && grep -q -- '--apply-unapproved --plan' "$TMP/run.log" || fail "14(a): 정상 finalize 가 미승인 결과를 거부하지 않음 ($rc)"
rc="$(run_runner --feature "$F14" --reapprove)"; [ "$rc" -eq 1 ] && grep -q 'USER_ACCEPTED_UNAPPROVED' "$TMP/run.log" || fail "14(a): --reapprove 가 거부되지 않음 ($rc)"
no_models "14(a)"; [ "$(src14)" = "$O14" ] && [ "$(raw14)" = "$IDX14" ] && [ "$(archives14)" = 0 ] || fail "14(a): 거부했는데 원본·index·archive 가 바뀜"
# (b) 수용 뒤 worktree 가 바뀌면 계획부터 거부
cp "$WT14/src/u02.txt" "$TMP/u02.14"; echo "late edit" >> "$WT14/src/u02.txt"
# 계획(--plan)은 어떤 종료(0·1)에서도 결과 블록을 출력만 하고 last-result.json 을 쓰지 않는다 — 피처 worktree 와 원본(pwd 대체 위치) 모두
lr14() { local f; for f in "$WT14/.agent-work/last-result.json" "$PWD/.agent-work/last-result.json"; do if [ -f "$f" ]; then shasum -a 256 "$f"; else echo "none $f"; fi; done; }
LR14="$(lr14)"
rc="$(run_runner --feature "$F14" --apply-unapproved --plan)"; [ "$rc" -eq 1 ] && grep -q '사용자 수용 기록이 지금 worktree 와 맞지 않음' "$TMP/run.log" || fail "14(b): 수용 뒤 바뀐 worktree 를 거부하지 않음 ($rc)"
cp "$TMP/u02.14" "$WT14/src/u02.txt"
# (b2) 처리 중인 native 요청이 남아 있으면 거부(R45)
mkdir -p "$WT14/.agent-work/native-agent/requests"; printf '{"state":"DISPATCHED"}\n' > "$WT14/.agent-work/native-agent/requests/r14.json"
printf '{"request_path":"%s"}\n' "$WT14/.agent-work/native-agent/requests/r14.json" > "$WT14/.agent-work/native-agent/pending.json"
rc="$(run_runner --feature "$F14" --apply-unapproved --plan)"; [ "$rc" -eq 1 ] && grep -q '처리 중인 native 요청이 있다' "$TMP/run.log" || fail "14(b2): 처리 중인 native 요청을 거부하지 않음 ($rc)"
mv "$WT14/.agent-work/native-agent" "$TMP/native-agent.14"
# (b3) 같은 lifecycle 의 정상 finalize 기록(APPLIED)이 있어도 미승인 계획은 그 정리(worktree·브랜치 삭제)를 하지 않는다
FAKE14=".agent-work/archive/worktree/$F14/99999999-fake"; mkdir -p "$FAKE14"
jq -n --arg c "$(jq -r .created_at "$WT14/.agent-work/feature.json")" --arg t "$(cd "$WT14" && source "$LOADER" && snapshot_worktree_tree)" --arg wt "$WT14" --arg src "$PWD" \
  '{status:"APPLIED", bootstrap_created_at:$c, feature_tree:$t, worktree:$wt, source_root:$src}' > "$FAKE14/finalize.json"
rc="$(run_runner --feature "$F14" --apply-unapproved --plan)"
[ "$rc" -eq 1 ] && grep -q '미승인 반영은 그 정리를 하지 않는다' "$TMP/run.log" && [ -d "$WT14" ] && git rev-parse --verify -q "refs/heads/feature/$F14" >/dev/null \
  || { cat "$TMP/run.log"; fail "14(b3): 미승인 계획이 정상 finalize 정리를 실행함 ($rc)"; }
mv "$FAKE14" "$TMP/fake-record.14"
# (b4) 수용 확인과 F 계산 사이에 worktree 가 바뀌면(확인 통과를 흉내 낸 단위 재현) F 를 수용 tree 와 직접 대조해 거부
echo "race edit" >> "$WT14/src/u02.txt"
out14="$( source "$LOADER"; source "$TMP/repo/.claude/skills/feature/scripts/feature-worktree.sh"; user_acceptance_current() { :; }
  FINALIZE_MODE=unapproved; FINALIZE_PLAN_ONLY=1; feature_worktree_finalize "$F14" 2>&1 )" && rc=0 || rc=$?
[ "$rc" -eq 1 ] && grep -q '수용·검사한 tree' <<< "$out14" || { printf '%s\n' "$out14"; fail "14(b4): 검사 뒤 바뀐 피처 tree 를 F 로 받음 ($rc)"; }
cp "$TMP/u02.14" "$WT14/src/u02.txt"
# (c) 계획: 읽기 전용 — 병합 결과가 검사한 F 와 다름을 보이고 아무것도 쓰지 않는다
rc="$(run_runner --feature "$F14" --apply-unapproved --plan)"
[ "$rc" -eq 0 ] && grep -q 'apply-unapproved PLAN' "$TMP/run.log" && grep -q 'F 와 다르다' "$TMP/run.log" && grep -q 'src/u01.txt' "$TMP/run.log" \
  || { cat "$TMP/run.log"; fail "14(c): 계획 출력이 없거나 병합 결과 차이를 보이지 않음 ($rc)"; }
MERGE14="$(sed -n 's/^  병합 결과 R \([0-9a-f]*\) .*/\1/p' "$TMP/run.log")"; [ -n "$MERGE14" ] || fail "14(c): 계획에 merge tree 가 없음"
[ "$(src14)" = "$O14" ] && [ "$(raw14)" = "$IDX14" ] && [ "$(archives14)" = 0 ] || fail "14(c): 계획이 원본·index·archive 를 바꿈"
grep -qF '[FEATURE-RESULT v1] exit=0 status=APPLY_UNAPPROVED reason=PLAN' "$TMP/run.log" && [ "$(lr14)" = "$LR14" ] \
  || fail "14(c): 계획이 결과 블록을 내지 않거나 last-result.json 을 썼음(읽기 전용 위반): $(lr14) / 전: $LR14"
# (d) 병합 결과에 대한 사용자 결정 없이 반영 → APPLY_MERGE_UNVERIFIED(2), 아무것도 쓰지 않음 / 다른 tree 를 지정해도 같음
rc="$(run_runner --feature "$F14" --apply-unapproved)"; [ "$rc" -eq 2 ] && grep -q 'APPLY_MERGE_UNVERIFIED' "$TMP/run.log" || fail "14(d): 검사 안 한 병합 결과를 결정 없이 반영하려 함 ($rc)"
rc="$(run_runner --feature "$F14" --apply-unapproved --accept-merge "$O14")"; [ "$rc" -eq 2 ] && grep -q '지금 병합 결과가 아니다' "$TMP/run.log" || fail "14(d): 다른 tree 를 지정한 결정이 거부되지 않음 ($rc)"
[ "$(src14)" = "$O14" ] && [ "$(raw14)" = "$IDX14" ] && [ "$(archives14)" = 0 ] || fail "14(d): 거부했는데 원본·index·archive 가 바뀜"
# (e) 그 merge tree 를 지정한 반영 → APPLIED_UNAPPROVED: 원본에 피처 변경 + 다른 세션 변경 보존, 실제 index·HEAD 불변, worktree·브랜치 보존, 커밋 없음
rc="$(run_runner --feature "$F14" --apply-unapproved --accept-merge "$MERGE14")"
[ "$rc" -eq 0 ] && grep -q 'APPLIED_UNAPPROVED' "$TMP/run.log" || { cat "$TMP/run.log"; fail "14(e): 미승인 반영 실패 ($rc)"; }
[ "$(src14)" = "$MERGE14" ] && grep -q 'fixed R-01,R-02' src/u01.txt && [ "$(cat src/other.txt)" = "other session staged" ] && [ -f notes.txt ] \
  || fail "14(e): 반영 결과가 merge tree 와 다르거나 다른 세션 변경이 사라짐"
[ "$(raw14)" = "$IDX14" ] && [ "$(git rev-parse HEAD)" = "$HEAD14" ] && git diff --cached --name-only | grep -qx src/other.txt || fail "14(e): 실제 index·HEAD 가 바뀌었거나 staged 변경이 사라짐"
[ -d "$WT14" ] && git rev-parse --verify -q "refs/heads/feature/$F14" >/dev/null || fail "14(e): worktree·브랜치를 정리함(기본은 보존)"
rec14="$(ls -1d .agent-work/archive/worktree/"$F14"/*/finalize.json | tail -1)"
jq -e --arg m "$MERGE14" '.status == "APPLIED_UNAPPROVED" and .approval == "USER_ACCEPTED_UNAPPROVED" and .acceptance.merge_verification == "NOT_RUN_USER_ACCEPTED_MERGE"
  and .acceptance.review_status == "NOT_APPROVED" and (.acceptance.unresolved_issue_ids == ["R-01","R-02"]) and .merge_tree == $m and .finalized_at == null' "$rec14" >/dev/null \
  || fail "14(e): 반영 기록이 미승인·사용자 수용·병합 결과 미검증을 구분하지 않음: $(jq -c '{status,approval,acceptance}' "$rec14")"
jq -e '.apply_status == "APPLIED_UNAPPROVED"' "$WT14/.agent-work/user-acceptance.json" >/dev/null || fail "14(e): 수용 기록에 반영 상태가 없음"
[ ! -e "$WT14/.agent-work/approved.fingerprint" ] || fail "14(e): 미승인 경로가 승인 지문을 만듦"
no_models "14(e)"
# (f) 재실행: 같은 delta 를 다시 적용하지 않는다 / 정상 finalize 는 여전히 거부
AFTER14="$(src14)"
rc="$(run_runner --feature "$F14" --apply-unapproved --accept-merge "$MERGE14")"; [ "$rc" -eq 0 ] && grep -q 'already applied' "$TMP/run.log" || fail "14(f): 재실행이 already applied 가 아님 ($rc)"
rc="$(run_runner --feature "$F14" --finalize)"; [ "$rc" -eq 1 ] || fail "14(f): 미승인 반영 뒤 정상 finalize 가 거부되지 않음 ($rc)"
rc="$(run_runner --feature "$F14")"; [ "$rc" -eq 0 ] && grep -q '사용자 수용으로 끝난 피처' "$TMP/run.log" || fail "14(f): 옵션 없는 재실행이 종료 상태가 아님 ($rc)"
jq -e '.outcome.apply_status == "APPLIED_UNAPPROVED" and .outcome.summary == "검사 통과 / 리뷰 미승인 / 사용자 예외 수용 / 원본 반영 완료 / 제품 수동 인수 NOT_REQUIRED" and .outcome.product_acceptance.status == "NOT_REQUIRED" and .outcome.product_acceptance.accepted == false and (.outcome.apply_record | type) == "string"' "$WT14/.agent-work/post-run-report.json" >/dev/null \
  || fail "14(f): 반영 뒤 재실행이 사후 보고서의 반영 상태를 갱신하지 않음: $(jq -c .outcome "$WT14/.agent-work/post-run-report.json" 2>/dev/null)"
[ "$(src14)" = "$AFTER14" ] && [ "$(raw14)" = "$IDX14" ] && [ "$(archives14)" = 1 ] || fail "14(f): 재실행이 원본·index 를 바꾸거나 archive 를 더 만듦"
no_models "14(f)"
pass "14: --apply-unapproved — 정상 finalize·재승인 거부, 바뀐 worktree 거부, 읽기 전용 계획, 검사 안 한 병합 결과는 그 tree 를 지정한 결정 뒤에만 반영(APPLIED_UNAPPROVED, 다른 세션 staged·untracked·실제 index·HEAD 보존, worktree 보존, 승인 지문 없음), 재실행 재적용 없음, 모델 0회"

# ===== 사례 15(goal 71 R43): 미승인 반영의 명시적 충돌 해결 — 충돌 경로 전부를 사용자가 고른 쪽으로, 결과 tree 결정 뒤에만 반영 =====
F15=f15; WT15="$TMP/repo-feature-$F15"
rc="$(run_runner --feature "$F15")"; [ "$rc" -eq 3 ] && [ -d "$WT15" ] || { tail -5 "$TMP/run.log"; fail "15: 피처 worktree 부트스트랩 실패 ($rc)"; }
CONTRACT_FEATURE_ID="$F15" contract_fixture_json "$F15" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-store:src/u02.txt:$TMP/bin/test-unit" \
  | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract15.json" \
  && contract_fixture_write "$WT15" "$TMP/contract15.json" \
  && ( cd "$WT15" && source "$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh" && contract_draft_accept "$F15" 1 ) >/dev/null 2>&1 || fail "15: 피처 계약 수용 실패"
reviews "ISSUES R-01" "ISSUES R-01"
rc="$(run_runner --feature "$F15")"; [ "$rc" -eq 2 ] && [ "$(jq -r .reason "$WT15/.agent-work/run-state.json")" = REVIEW_ESCALATION ] || fail "15: 교착이 아님 ($rc)"
( cd "$WT15" && answer_file "$TMP/a15.json" R-01=ACCEPT_CURRENT )
rc="$(run_runner --feature "$F15" --review-resolution "$TMP/a15.json")"; [ "$(jq -r .status "$WT15/.agent-work/run-state.json")" = USER_ACCEPTED_UNAPPROVED ] || fail "15: 수용 실패 ($rc)"
# 원본이 피처와 같은 자리(파일 끝)를 바꾼다 + 피처와 무관한 untracked 파일
echo "origin edit at end" >> src/u01.txt; echo "origin notes" > notes15.txt
IDX15="$(raw14)"; O15="$(src14)"; arch15() { ls -1d .agent-work/archive/worktree/"$F15"/*/ 2>/dev/null | wc -l | tr -d ' '; }
rc="$(run_runner --feature "$F15" --apply-unapproved --plan)"
[ "$rc" -eq 0 ] && grep -q '병합: 충돌' "$TMP/run.log" && grep -q '    src/u01.txt' "$TMP/run.log" || { cat "$TMP/run.log"; fail "15: 계획이 충돌 경로를 보이지 않음 ($rc)"; }
rc="$(run_runner --feature "$F15" --apply-unapproved)"; [ "$rc" -eq 2 ] && grep -q 'APPLY_CONFLICT' "$TMP/run.log" || fail "15: 충돌을 해결 지정 없이 반영하려 함 ($rc)"
rc="$(run_runner --feature "$F15" --apply-unapproved --plan --resolve-conflict src/u02.txt=feature)"; [ "$rc" -eq 1 ] && grep -q '충돌 경로가 아님' "$TMP/run.log" && grep -q '지정 안 한 충돌 src/u01.txt' "$TMP/run.log" \
  || fail "15: 충돌 아닌 경로·누락 지정이 거부되지 않음 ($rc)"
rc="$(run_runner --feature "$F15" --apply-unapproved --plan --resolve-conflict src/u01.txt=both)"; [ "$rc" -eq 1 ] || fail "15: 알 수 없는 쪽(both)이 거부되지 않음 ($rc)"
[ "$(src14)" = "$O15" ] && [ "$(raw14)" = "$IDX15" ] && [ "$(arch15)" = 0 ] || fail "15: 거부·계획이 원본·index·archive 를 바꿈"
rc="$(run_runner --feature "$F15" --apply-unapproved --plan --resolve-conflict src/u01.txt=feature)"
R15="$(sed -n 's/^  병합 결과 R \([0-9a-f]*\) .*/\1/p' "$TMP/run.log")"
[ "$rc" -eq 0 ] && [ -n "$R15" ] && grep -q '충돌 해결(사용자 지정): src/u01.txt=feature' "$TMP/run.log" && grep -q 'F 와 다르다' "$TMP/run.log" || { cat "$TMP/run.log"; fail "15: 해결 지정 계획이 결과 tree 를 보이지 않음 ($rc)"; }
rc="$(run_runner --feature "$F15" --apply-unapproved --resolve-conflict src/u01.txt=feature)"; [ "$rc" -eq 2 ] && grep -q 'APPLY_MERGE_UNVERIFIED' "$TMP/run.log" || fail "15: 해결 결과 tree 결정 없이 반영됨 ($rc)"
rc="$(run_runner --feature "$F15" --apply-unapproved --resolve-conflict src/u01.txt=feature --accept-merge "$R15")"
[ "$rc" -eq 0 ] && [ "$(src14)" = "$R15" ] && cmp -s src/u01.txt "$WT15/src/u01.txt" && [ "$(cat notes15.txt)" = "origin notes" ] && [ "$(raw14)" = "$IDX15" ] \
  || { cat "$TMP/run.log"; fail "15: 지정한 해결 결과가 반영되지 않았거나 원본의 다른 변경·index 가 바뀜 ($rc)"; }
rec15="$(ls -1d .agent-work/archive/worktree/"$F15"/*/finalize.json | tail -1)"
jq -e '.status == "APPLIED_UNAPPROVED" and (.acceptance.conflict_resolutions | map("\(.path)=\(.side)")) == ["src/u01.txt=feature"] and .acceptance.merge_verification == "NOT_RUN_USER_ACCEPTED_MERGE"' "$rec15" >/dev/null \
  || fail "15: 반영 기록에 충돌 해결 결정이 없음: $(jq -c .acceptance "$rec15")"
no_models "15"
pass "15: 미승인 반영 충돌 — 계획이 충돌 경로를 보이고, 지정 없는 반영·충돌 아닌 경로·누락·알 수 없는 쪽 거부, 지정한 쪽으로 만든 결과 tree 를 결정한 뒤에만 반영(원본 다른 변경·index 보존, 기록에 해결 결정), 모델 0회"

# ===== 사례 16: 확정 전 수용의 명시적 새 리뷰 / 원본이 그대로인 기본 반영 경로 =====
# (a) 수용 뒤 검사 실패로 멈춘 상태(확정 전)에서 --new-review-attempt 는 수용을 닫고(SUPERSEDED) 새 attempt 리뷰로 간다 — 조용히 무시되지 않는다
N=$((N + 1)); [ ! -d .agent-work ] || mv .agent-work "$TMP/old-work-$N"; mkdir -p "$TMP/old-state-$N"; mv "$MOCK_STATE"/* "$TMP/old-state-$N/" 2>/dev/null
to_deadlock 16
cp "$CFG" "$TMP/cfg.16"; sed -i.bak "s|^TEST_CMD=.*|TEST_CMD=\"echo full-test >> $TMP/calls.log; exit 1\"|" "$CFG" && rm -f "$CFG.bak"
answer_file "$TMP/a16.json" R-01=ACCEPT_CURRENT R-02=ACCEPT_CURRENT
rc="$(run_runner --review-resolution "$TMP/a16.json")"; [ "$rc" -eq 2 ] && [ "$(reason)" = USER_ACCEPTANCE_VERIFY_FAILED ] || fail "16(a): 전제 — 수용 뒤 검사 실패가 아님 ($rc/$(reason))"
cp "$TMP/cfg.16" "$CFG"; reviews APPROVE
rc="$(run_runner --new-review-attempt)"
[ "$(esc .next_step)" = SUPERSEDED ] && [ "$(esc .superseded_from)" = ACCEPTED ] && [ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ ! -e .agent-work/user-acceptance.json ] \
  && printf '%s' "$(calls)" | grep -q '^reviewer r1' || { tail -6 "$TMP/run.log"; fail "16(a): 확정 전 수용에서 새 리뷰 시도가 수용을 닫고 새 리뷰로 가지 않음 ($rc/$(status), $(esc .next_step), 호출 $(calls))"; }
# (b) 원본이 피처 시작 때 그대로면 병합 결과 = 검사한 tree — --accept-merge 없이 반영되고 기록은 SAME_AS_VERIFIED_TREE
N=$((N + 1)); mv .agent-work "$TMP/old-work-$N"; mkdir -p "$TMP/old-state-$N"; mv "$MOCK_STATE"/* "$TMP/old-state-$N/" 2>/dev/null
F16=f16; WT16="$TMP/repo-feature-$F16"
rc="$(run_runner --feature "$F16")"; [ "$rc" -eq 3 ] && [ -d "$WT16" ] || fail "16(b): 부트스트랩 실패 ($rc)"
CONTRACT_FEATURE_ID="$F16" contract_fixture_json "$F16" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-store:src/u02.txt:$TMP/bin/test-unit" \
  | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value]' > "$TMP/contract16.json" \
  && contract_fixture_write "$WT16" "$TMP/contract16.json" \
  && ( cd "$WT16" && source "$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh" && contract_draft_accept "$F16" 1 ) >/dev/null 2>&1 || fail "16(b): 계약 수용 실패"
reviews "ISSUES R-01" "ISSUES R-01"
rc="$(run_runner --feature "$F16")"; [ "$rc" -eq 2 ] || fail "16(b): 교착이 아님 ($rc)"
( cd "$WT16" && answer_file "$TMP/b16.json" R-01=ACCEPT_CURRENT )
rc="$(run_runner --feature "$F16" --review-resolution "$TMP/b16.json")"; [ "$(jq -r .status "$WT16/.agent-work/run-state.json")" = USER_ACCEPTED_UNAPPROVED ] || fail "16(b): 수용 실패 ($rc)"
IDX16="$(raw14)"
rc="$(run_runner --feature "$F16" --apply-unapproved --plan)"; [ "$rc" -eq 0 ] && grep -q 'F 와 같다(검사한 코드 그대로 반영)' "$TMP/run.log" || { cat "$TMP/run.log"; fail "16(b): 계획이 R = F 를 보이지 않음 ($rc)"; }
rc="$(FEATURE_FINALIZE_DEBUG_AT=applied FEATURE_FINALIZE_DEBUG_HOOK='kill -KILL $$' run_runner --feature "$F16" --apply-unapproved)"
rec16="$(ls -1d .agent-work/archive/worktree/"$F16"/*/finalize.json 2>/dev/null | tail -1)"
[ "$rc" -ne 0 ] && [ -n "$rec16" ] && [ "$(jq -r .status "$rec16")" = APPLYING ] || { cat "$TMP/run.log"; fail "16(b): 반영 뒤 기록 전 중단 준비 실패 ($rc)"; }
O16="$(src14)"; rec16_sum="$(shasum "$rec16")"
rc="$(run_runner --feature "$F16" --apply-unapproved --plan)"
[ "$rc" -eq 0 ] && grep -q '기록만 잇는다' "$TMP/run.log" && [ "$(shasum "$rec16")" = "$rec16_sum" ] && [ "$(src14)" = "$O16" ] && [ "$(raw14)" = "$IDX16" ] && [ -d "$WT16" ] \
  || { cat "$TMP/run.log"; fail "16(b): 반영 도중 끊긴 기록의 --plan 이 원본·기록을 바꿨거나 복구 계획을 보이지 않음 ($rc)"; }
rc="$(run_runner --feature "$F16" --apply-unapproved)"
[ "$rc" -eq 0 ] && [ -n "$rec16" ] && jq -e '.status == "APPLIED_UNAPPROVED" and .acceptance.merge_verification == "SAME_AS_VERIFIED_TREE"' "$rec16" >/dev/null \
  && [ "$(src14)" = "$(jq -r .feature_tree "$rec16")" ] && [ "$(raw14)" = "$IDX16" ] || { cat "$TMP/run.log"; fail "16(b): 원본이 그대로인 기본 반영이 SAME_AS_VERIFIED_TREE 로 끝나지 않음 ($rc)"; }
no_models "16(b)"
pass "16: 확정 전 수용에서 --new-review-attempt 는 수용을 닫고 새 리뷰로(SUPERSEDED←ACCEPTED, 승인 뒤 DONE) / 원본이 그대로면 --accept-merge 없이 반영(SAME_AS_VERIFIED_TREE, index 불변, 모델 0회)"
smoke_case_done accept; fi

echo "[SMOKE PASS] smoke-review-resolution 전부 통과"
