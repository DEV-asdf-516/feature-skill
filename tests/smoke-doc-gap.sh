#!/usr/bin/env bash
# =============================================================
# 스모크: 구현 후 DOC_GAP 상태머신 — 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별), 임시 저장소
# 파일 경로: tests/smoke-doc-gap.sh
# 사용법: bash tests/smoke-doc-gap.sh
#
# 불변식: 최초 impl consensus 뒤 워커·리뷰어가 발견한 DOC_GAP 은 impl 재합의(검증자·디자이너)로 돌아가지 않는다.
#   post-implementation DOC_GAP → 사용자 1회 판단(원장 USER_DECISION + 정본 DEC 의 resolved_gap_refs) → 워커 → 리뷰어.  그 사이 designer=0, validator=0, impl consensus=0.
# 계약 fixture: unit 01-intake(IMP-001, src/u01.txt) · 02-drop(IMP-002, src/u02.txt). 답은 decisions.jsonl 의 USER_DECISION(link kind·gap key),
#   정본 반영은 그 gap key 를 resolved_gap_refs 로 가진 DEC 의 추가·수정 초안이다(러너의 G1 이 DOC_GAP 대기 중 제한 — design.md 4.6-c — 으로 수용한다).
# 사례:
#   A. 리뷰어 DOC_GAP only → NEED_USER/REVIEW_DOC_GAP, validator/designer/fixer 0, 체크포인트 v2 WAITING_USER(gap key R-01, 정본 스냅샷·원장 prefix),
#      리뷰 JSON·코드·index 보존. 답 없이·다른 kind 의 답·DEC 미반영(gap key 미덮음)은 모델 0회로 대기, 플레이스홀더 답 줄은 원장 진입에서 DECISION_JOURNAL_INVALID
#   B. 답 + DEC 동기화 후 재실행 → impl consensus 0·validator 0·designer 0, review-gap 워커 정확히 1회 → 리뷰어 → DONE, 체크포인트 RESOLVED
#   C. mixed(DOC_GAP + FIX_CODE) → 1차 fixer 0·NEED_USER, 답 후 review-gap 워커가 DOC_GAP 결정 + 같은 리뷰의 FIX_CODE 를 함께 입력받음
#   D. 프로세스 재시작: WORKER_PENDING / REVIEW_PENDING / RESOLVED 에서 재실행해도 impl consensus 로 빠지지 않고 완료된 유료 역할을 재호출하지 않는다
#   E. 답을 기다리는 동안 source 변경 → DOC_GAP_SOURCE_CHANGED, 자동 restore 없음, 모델 0회
#   F. unit 워커 DOC_GAP(미완료 unit 02, key 02-drop#1) → NEED_USER/UNDECIDED, unit 01 완료 유지, 답 + DEC 후 unit 02 부터 워커 → targeted test → 리뷰 → DONE
#   G. review-gap 워커가 새 DOC_GAP(key review-gap#1) 을 내면 다시 NEED_USER(무한 자동 루프 없음), 같은 리뷰 경로·앞선 결정 보존
#   H. 좁은 우회문: RESOLVED 뒤 정본 변경 → impl 재합의 / 위조 체크포인트 무효 / 대기 중 DEC 밖 절 변경은 G1 거부(OWNERSHIP_DOC_GAP),
#      제한을 거치지 않고 정본에 들어간 DEC 밖 변경은 DOC_GAP_SCOPE_EXCEEDED(모델 0회) / 수리 뒤 원장 답 삭제 → DECISION_JOURNAL_TAMPERED
#   I. (feature 061) 코드 변경 없는 Gap A 직후 Gap B(같은 issue id R-01) → key R-01@2, Gap A 의 답·해결 기록은 prior_gaps, Gap B 워커가 **반드시 1회**
#   J. review-gap 워커 결과 재사용은 같은 실행 식별자 + DONE 기록 + tree + 결과 파일 내용이 모두 맞을 때만
#   K. REVIEW_PENDING 재개도 같은 증명을 요구한다
#   M. 리뷰 해시가 없는 옛 체크포인트를 다음 gap 으로 넘길 때 해시를 사후 생성하지 않는다
#   L. key 점유 판정은 원장 링크 key·정본 resolved_gap_refs·이전 gap 이다(gap-keys-taken)
#   N. (feature 073) 수리 순서: 답·동기화·source·범위 검증 → 완료 unit 사전 검사(체크포인트 불변) → 통과했을 때만 지문 고정 + WORKER_PENDING.
#      gap 과 연결되지 않은 unit 의 결정을 그 gap key 로 바꾸면 DOC_GAP_SCOPE_EXCEEDED(WAITING_USER·모델 0회, 재실행도 같은 사유),
#      gap 의 unit 결정으로 고치면 같은 체크포인트에서 review-gap 워커 1회 → DONE
#   O. --record-decision 으로 리뷰 gap 답 기록 → DONE, 리뷰 gap 의 scope_extension 은 거부
# 이 사례들에서 .agent-work 에 Markdown 계약 파일(request·design·implementation·approach·decisions .md)이 생기지 않는다.
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: review | worker | reuse
# =============================================================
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
echo "worker $unit" >> "src/u$n.txt"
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
no_md_contracts() { # 다섯 Markdown 계약 파일이 생기지 않는다(design.md 4.14)
  local f
  for f in request design implementation approach decisions; do [ ! -e ".agent-work/$f.md" ] || fail "$1: .agent-work/$f.md 가 생김"; done
}
reset_tree() { # 테스트 환경 정리(파이프라인 동작 아님)
  git checkout -q -- src
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-result.json .agent-work/review-gap-result.json .agent-work/review-gap-*.tree .agent-work/review-impl.json .agent-work/approved.fingerprint \
    .agent-work/reviews .agent-work/.session-* .agent-work/worker-session.json .agent-work/worker-session.migrate* .agent-work/worker-handoff.json \
    .agent-work/doc-gap-resume.json .agent-work/doc-gap-contract-base.json .agent-work/worker-outcome.guard.json .agent-work/decisions.jsonl \
    .agent-work/contract-draft.toon .agent-work/contract-draft.base .agent-work/contract-draft.rejection.json "$MOCK_STATE"/*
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

if smoke_case review; then
# ===== 사례 A: 리뷰어 DOC_GAP only =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "A: exit 2/REVIEW_DOC_GAP 기대, 실제 $rc/$(reason)"; }
[ "$(status)" = NEED_USER ] || fail "A: status 가 NEED_USER 가 아님"
plan_line A
guide_once A DOC_GAP R-01 x
grep '^\[STOP\] 리뷰어 DOC_GAP' "$TMP/run.log" | grep -q -- '--record-decision' || fail "A: 리뷰 루프의 안내가 기록 명령을 가리키지 않음"
[ "$(paste -sd'|' "$MOCK_LOG")" = "worker 01-intake|test-01|worker 02-drop|test-02|reviewer DOCGAP" ] || fail "A: 호출 순서 불일치: $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus A
grep -q '^\[FEATURE CONTRACT\]$' "$MOCK_STATE/reviewer-prompt.txt" && ! grep -q 'implementation\.md(무엇' "$MOCK_STATE/reviewer-prompt.txt" || fail "A: 리뷰어 프롬프트에 [FEATURE CONTRACT] 가 없거나 Markdown 경로 지시가 남음"
jq -e --arg sha "$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)" '.version==2 and .origin=="review" and .next_step=="WAITING_USER" and .gaps[0].key=="R-01" and .gaps[0].tag=="R-01" and .gaps[0].issue=="R-01"
  and .gaps[0].link_kind=="REVIEW_ISSUE" and (.gaps[0].options|length)==2 and .resolved_impl_fingerprint=="" and .base_consensus_review!=""
  and .contract_base_sha==$sha and .journal_lines==0 and (has("approach_hash")|not) and (has("decisions_lines")|not)' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "A: doc-gap-resume.json 불일치: $(cat .agent-work/doc-gap-resume.json)"
cmp -s "$(gap .contract_base)" .agent-work/feature-contract.json || fail "A: 정본 스냅샷(doc-gap-contract-base.json)이 기록 때 정본과 다름"
REVIEW_A="$(gap .review)"; [ -f "$REVIEW_A" ] && jq -e '.issues[0].action=="DOC_GAP"' "$REVIEW_A" >/dev/null || fail "A: 리뷰 JSON 이 보존되지 않음 ($REVIEW_A)"
[ "$(gap .source_tree)" = "$(bash -c "source $LOADER; snapshot_worktree_tree")" ] || fail "A: source_tree 가 현재 작업 트리와 다름"
grep -q 'R-01' .agent-work/run-state.json && grep -q 'Map 사전 인덱스' .agent-work/run-state.json && grep -q 'contract:IMP-001' .agent-work/run-state.json && grep -q 'decisions.jsonl' .agent-work/run-state.json \
  || fail "A: detail 에 issue id·질문·options·refs·원장 안내가 없음"
[ "$(tail -1 src/u01.txt)" = "worker 01-intake" ] && [ "$(tail -1 src/u02.txt)" = "worker 02-drop" ] || fail "A: 코드가 보존되지 않음"
INDEX_A="$(index_hash)"
[ -f .agent-work/units/01-intake/done.json ] && [ -f .agent-work/units/02-drop/done.json ] || fail "A: unit 완료 체크포인트가 사라짐"
# 답 없이 재실행 → 모델 0회, 같은 사유 (WAITING_USER 유지)
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "A(재실행): exit 2/REVIEW_DOC_GAP 기대, 실제 $rc/$(reason)"; }
[ ! -s "$MOCK_LOG" ] || fail "A(재실행): 답 없는데 모델/테스트가 호출됨: $(paste -sd'|' "$MOCK_LOG")"
[ "$(gap .next_step)" = WAITING_USER ] || fail "A(재실행): 체크포인트가 WAITING_USER 가 아님"
# 플레이스홀더 답 줄은 원장 진입(G0)에서 거부된다 / 다른 kind 의 답은 답이 아니다 / 정본 미반영(gap key 를 가진 DEC 없음)은 수리되지 않는다
journal_n=0; [ ! -f .agent-work/decisions.jsonl ] || journal_n="$(awk 'END { print NR }' .agent-work/decisions.jsonl)"
answer REVIEW_ISSUE R-01 '질문' '<선택한 option>'
rc="$(run_runner)"; [ "$rc" -eq 3 ] && [ "$(reason)" = DECISION_JOURNAL_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q 'JOURNAL_PLACEHOLDER' .agent-work/run-state.json && [ "$(gap .next_step)" = WAITING_USER ] \
  || fail "A(플레이스홀더): 플레이스홀더 답 줄이 원장 진입에서 거부되지 않음 ($rc/$(reason))"
awk -v n="$journal_n" 'NR <= n' .agent-work/decisions.jsonl > "$TMP/journal.fixed" && mv "$TMP/journal.fixed" .agent-work/decisions.jsonl   # 오케스트레이터가 자기 새 줄을 고친다
# 다른 kind·key 의 줄은 이 gap 의 답이 아니다 — 대기 중 gap 과 결속되지 않은 새 결정이므로 수용 전 계약 변경 게이트가 승인 계획으로 멈춘다(feature_007 AC-06)
answer WORKER_GAP review-gap#1 '다른 gap' '다른 답'
rc="$(run_runner)"
case "$rc/$(reason)" in 2/CONTRACT_CHANGE_APPROVAL_REQUIRED|2/CONTRACT_CHANGE_UNKNOWN) ;; *) tail -20 "$TMP/run.log"; fail "A(다른 kind): 답이 아닌 결정이 대기 중 gap 의 답으로 지나감 ($rc/$(reason))";; esac
[ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] || fail "A(다른 kind): 모델 호출 또는 체크포인트 변경"
awk -v n="$journal_n" 'NR <= n' .agent-work/decisions.jsonl > "$TMP/journal.fixed" && mv "$TMP/journal.fixed" .agent-work/decisions.jsonl   # 오케스트레이터가 결속되지 않은 줄을 거둔다
answer REVIEW_ISSUE R-01 'Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가' 'Map 사전 인덱스'
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] && [ ! -s "$MOCK_LOG" ] && grep -q '정본에 반영되지 않았다' .agent-work/run-state.json && grep -q 'R-01' .agent-work/run-state.json \
  || fail "A(미동기화): DEC 반영 없이 진행됨 ($rc/$(reason))"
[ "$(gap .next_step)" = WAITING_USER ] || fail "A: 미동기화인데 WAITING_USER 를 벗어남"
no_md_contracts A
pass "A: 리뷰어 DOC_GAP → NEED_USER/REVIEW_DOC_GAP, 검증자·디자이너·수정자 0, 체크포인트 v2 WAITING_USER, 리뷰·코드·index 보존, 답 없음/다른 kind/미동기화는 모델 0회로 대기, 플레이스홀더 답 줄은 DECISION_JOURNAL_INVALID"

# ===== 사례 B: 답 + DEC 반영 후 재실행 → impl consensus 0, review-gap 워커 1회 → 리뷰어 → DONE =====
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 R-01
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "B: exit 0/DONE 기대, 실제 $rc/$(status)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "B: 호출 순서 불일치(워커 1회 → 리뷰어 1회 기대): $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus B
jq -e '.approach.decisions[] | select(.id == "DEC-901") | .resolved_gap_refs == ["R-01"]' .agent-work/feature-contract.json >/dev/null || fail "B: DEC 초안이 정본에 수용되지 않음"
[ "$(gap .next_step)" = RESOLVED ] && [ -n "$(gap .resolved_impl_fingerprint)" ] || fail "B: 체크포인트가 RESOLVED 가 아님: $(cat .agent-work/doc-gap-resume.json)"
[ "$(jq -r .next_step .agent-work/consensus-impl.json)" = PASS ] && ( source "$LOADER"; consensus_pass_current impl ) && fail "B: impl consensus 체크포인트가 위조됨(PASS 지문이 새 정본으로 덮임)"
grep -q 'R-01' "$MOCK_STATE/review-gap-prompt.txt" && grep -q 'answer: Map 사전 인덱스' "$MOCK_STATE/review-gap-prompt.txt" && grep -q "$REVIEW_A" "$MOCK_STATE/review-gap-prompt.txt" \
  && grep -q '^\[FEATURE CONTRACT\]$' "$MOCK_STATE/review-gap-prompt.txt" || fail "B: review-gap 워커 프롬프트에 사용자 결정·리뷰 경로·[FEATURE CONTRACT] 가 없음"
[ "$(tail -1 src/u01.txt)" = "review-gap fix" ] || fail "B: review-gap 워커 변경이 없음"
[ -f .agent-work/review-gap-result.json ] && jq -e '.status=="DONE"' .agent-work/worker-result.json >/dev/null || fail "B: review-gap 결과가 unit 합산 worker-result.json 을 덮어씀"
[ "$(index_hash)" = "$INDEX_A" ] || fail "B: git index 가 바뀜"
# DONE 뒤 재실행: 이미 DONE (모델 0회)
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] || fail "B(재실행): DONE 뒤 모델이 호출됨"
no_md_contracts B
pass "B: 사용자 답 + DEC 동기화 → review-gap 워커 1회 → 리뷰어 → DONE, impl consensus/validator/designer 0, PASS 지문 위조 없음(사용자 해결 provenance 로 재개)"

# ===== 사례 C: mixed DOC_GAP + FIX_CODE =====
reset_tree; printf 'MIXED' > "$MOCK_STATE/review-next"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "C: exit 2/REVIEW_DOC_GAP 기대, 실제 $rc/$(reason)"; }
[ "$(calls editor)" -eq 0 ] || fail "C: DOC_GAP 이 있는데 수정자가 먼저 호출됨"
grep -q 'FIX_CODE R-02' .agent-work/run-state.json || fail "C: detail 에 같은 리뷰의 FIX_CODE 가 안내되지 않음"
REVIEW_C="$(gap .review)"; jq -e '[.issues[].action]==["DOC_GAP","FIX_CODE"]' "$REVIEW_C" >/dev/null || fail "C: mixed 리뷰가 보존되지 않음"
answer_review_gap
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "C: 답 후 exit 0/DONE 기대, 실제 $rc/$(status)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "C: 답 후 호출 순서 불일치(선행 fixer 없음, 워커 → 리뷰어 1회): $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus C
grep -q "$REVIEW_C" "$MOCK_STATE/review-gap-prompt.txt" && grep -q 'R-01' "$MOCK_STATE/review-gap-prompt.txt" || fail "C: review-gap 워커가 리뷰(FIX_CODE 포함)·결정을 입력받지 않음"
[ "$(tail -1 src/u02.txt)" = "review-gap fix" ] || fail "C: FIX_CODE 대상(u02) 변경이 없음"
pass "C: mixed → 1차 수정자 0·NEED_USER, 답 후 review-gap 워커가 DOC_GAP 결정 + FIX_CODE 를 함께 처리 → 리뷰어 1회 → DONE"

# ===== 사례 D: 프로세스 재시작 — WORKER_PENDING / REVIEW_PENDING =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "D: 전제 실패"
answer_review_gap; touch "$MOCK_STATE/crash-review-gap"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] || { tail -20 "$TMP/run.log"; fail "D-1: 워커 실패가 exit 1/ENV_ERROR 가 아님 ($rc/$(status))"; }
[ "$(gap .next_step)" = WORKER_PENDING ] && [ -n "$(gap .resolved_impl_fingerprint)" ] || fail "D-1: 체크포인트가 WORKER_PENDING 이 아님: $(cat .agent-work/doc-gap-resume.json)"
[ "$(calls reviewer)" -eq 0 ] || fail "D-1: 워커 실패인데 리뷰어가 호출됨"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "D-1: 재실행 exit 0/DONE 기대, 실제 $rc/$(status)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "D-1: 재실행이 워커부터 재개되지 않음: $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus D-1
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "D-2: 전제 실패"
answer_review_gap; printf 'CRASH' > "$MOCK_STATE/review-next"
rc="$(run_runner)"
[ "$rc" -eq 1 ] || { tail -20 "$TMP/run.log"; fail "D-2: 리뷰어 crash 가 exit 1 이 아님 ($rc)"; }
[ "$(calls review-gap-worker)" -eq 1 ] || fail "D-2: review-gap 워커 1회가 아님"
[ "$(gap .next_step)" = REVIEW_PENDING ] || fail "D-2: 체크포인트가 REVIEW_PENDING 이 아님: $(cat .agent-work/doc-gap-resume.json)"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "D-2: 재실행 exit 0/DONE 기대, 실제 $rc/$(status)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "reviewer APPROVE|full-test|full-lint" ] || fail "D-2: 재실행이 리뷰어부터 재개되지 않음(워커 재호출 금지): $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus D-2
[ "$(gap .next_step)" = RESOLVED ] || fail "D-2: 승인 뒤 RESOLVED 가 아님"
printf '{"stage":"doc-gap","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "D-3: exit 0/DONE 기대, 실제 $rc/$(status)"; }
grep -q '^worker \|^review-gap-worker\|^reviewer' "$MOCK_LOG" && fail "D-3: RESOLVED 뒤 재실행에서 워커/리뷰어가 재호출됨: $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus D-3
pass "D: WORKER_PENDING/REVIEW_PENDING/RESOLVED 어느 지점에서 죽어도 impl consensus 없이 체크포인트 단계부터 재개, 완료된 유료 역할 재호출 없음"

# ===== 사례 E: 답을 기다리는 동안 source 변경 → DOC_GAP_SOURCE_CHANGED, 자동 restore 없음 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "E: 전제 실패"
answer_review_gap
echo "external edit while waiting" >> src/u01.txt
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SOURCE_CHANGED ] || { tail -20 "$TMP/run.log"; fail "E: exit 2/DOC_GAP_SOURCE_CHANGED 기대, 실제 $rc/$(reason)"; }
[ ! -s "$MOCK_LOG" ] || fail "E: source 변경 감지인데 모델이 호출됨: $(paste -sd'|' "$MOCK_LOG")"
[ "$(tail -1 src/u01.txt)" = "external edit while waiting" ] || fail "E: 외부 변경이 자동 원복됨"
[ "$(gap .next_step)" = WAITING_USER ] || fail "E: 체크포인트가 수리됨(WAITING_USER 유지돼야 함)"
git checkout -q -- src/u01.txt; echo "worker 01-intake" >> src/u01.txt
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "E: tree 복구 후 재개 실패 ($rc/$(status))"; }
no_reconsensus E
pass "E: 대기 중 source 변경 → DOC_GAP_SOURCE_CHANGED(모델 0회, 원복 없음), 복구 후 재개"
smoke_case_done review; fi

if smoke_case worker; then
# ===== 사례 F: unit 워커 DOC_GAP =====
reset_tree; touch "$MOCK_STATE/undecided-02"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "F: exit 2/UNDECIDED 기대, 실제 $rc/$(reason)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "worker 01-intake|test-01|worker 02-drop" ] || fail "F: 호출 순서 불일치: $(paste -sd'|' "$MOCK_LOG")"
[ -f .agent-work/units/01-intake/done.json ] && [ ! -f .agent-work/units/02-drop/done.json ] || fail "F: unit 01 완료/02 미완료 상태가 아님"
jq -e '.origin=="worker" and .unit_id=="02-drop" and .next_step=="WAITING_USER" and .gaps[0].key=="02-drop#1" and .gaps[0].link_kind=="WORKER_GAP" and .gaps[0].question=="drop 시 상태 전이 위치"' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "F: 워커 체크포인트 불일치: $(cat .agent-work/doc-gap-resume.json)"
plan_line F
guide_once F DOC_GAP '02-drop#1' '도메인 객체'
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ ! -s "$MOCK_LOG" ] || fail "F(재실행): 답 없는데 모델이 호출됨"
guide_once 'F(재실행)' DOC_GAP '02-drop#1' '도메인 객체'
record_guide F
contract_fixture_gap_dec "$TMP/repo" DEC-902 IMP-002 '02-drop#1'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "F: 답 후 exit 0/DONE 기대, 실제 $rc/$(status)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "worker 02-drop|test-02|reviewer APPROVE|full-test|full-lint" ] || fail "F: 답 후 unit 02 부터 재개되지 않음(01 재호출·검증자 금지): $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus F
[ -f .agent-work/units/02-drop/done.json ] && [ "$(gap .next_step)" = RESOLVED ] || fail "F: unit 02 완료·RESOLVED 가 아님"
pass "F: unit 워커 DOC_GAP → NEED_USER/UNDECIDED, unit 01 유지, 답 + DEC 후 validator/designer 없이 unit 02 → targeted test → 리뷰 → DONE"

# ===== 사례 G: review-gap 워커가 새 DOC_GAP → 다시 NEED_USER(자동 루프 없음), 리뷰 경로 보존, 답 후 같은 워커 재개 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "G: 전제 실패"
answer_review_gap; touch "$MOCK_STATE/gap-again"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "G: exit 2/UNDECIDED 기대, 실제 $rc/$(reason)"; }
[ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls reviewer)" -eq 0 ] || fail "G: 워커 1회·리뷰어 0회가 아님: $(paste -sd'|' "$MOCK_LOG")"
jq -e '.origin=="worker" and .unit_id=="" and .next_step=="WAITING_USER" and .gaps[0].key=="review-gap#1" and (.review|endswith("reviewer-round-01.json"))' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "G: 새 gap 체크포인트 불일치: $(cat .agent-work/doc-gap-resume.json)"
guide_once G DOC_GAP 'review-gap#1' '날짜'; record_guide G
contract_fixture_gap_dec "$TMP/repo" DEC-903 IMP-002 'review-gap#1'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "G: 답 후 exit 0/DONE 기대, 실제 $rc/$(status)/$(reason)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "G: 답 후 같은 review-gap 워커 → 리뷰어가 아님: $(paste -sd'|' "$MOCK_LOG")"
grep -q 'review-gap#1' "$MOCK_STATE/review-gap-prompt.txt" && grep -q 'answer: 날짜' "$MOCK_STATE/review-gap-prompt.txt" || fail "G: 재개된 워커 프롬프트에 두 번째 결정이 없음"
grep -q 'Items decided earlier for the same review' "$MOCK_STATE/review-gap-prompt.txt" && grep -q 'answer: Map 사전 인덱스' "$MOCK_STATE/review-gap-prompt.txt" || fail "G: 재개된 워커 프롬프트에 같은 리뷰의 앞선 결정(R-01)이 없음"
jq -e '(.prior_gaps|length)==1 and .prior_gaps[0].tag=="R-01" and .prior_gaps[0].review==.review' .agent-work/doc-gap-resume.json >/dev/null || fail "G: 워커 미결정 체크포인트가 앞선 리뷰 gap 의 해결 기록을 보존하지 않음"
no_reconsensus G
pass "G: review-gap 워커의 새 DOC_GAP → 다시 NEED_USER(자동 루프 없음), 답 후 같은 워커 → 리뷰어 → DONE"

# ===== 사례 H: 좁은 우회문 =====
# H-1 RESOLVED 뒤(대기 아님) 정본 DEC 변경 → 정상적으로 impl 재합의(체크포인트 RESOLVED 가 있어도 지문이 다르면 무효)
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "H: 전제 실패"; answer_review_gap
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ "$(gap .next_step)" = RESOLVED ] || fail "H: 전제(RESOLVED) 실패"
contract_fixture_edit "$TMP/repo" '.approach.decisions[0].contract = "Another local naming rule."'
printf '{"stage":"review","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
# feature_007(AC-04): 워커 진입 뒤 정본 변경은 수용 전 게이트가 계획으로 멈춘다(모델 0회) — 승인 적용 뒤 기존대로 impl 재합의
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || fail "H-1: 정본 변경이 수용 전 게이트에서 멈추지 않음 ($rc/$(reason))"
h1_plan="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
contract_fixture_approved_run "$RUN" --contract-change-apply "$(jq -r .plan_id "$h1_plan")" > "$TMP/apply.log" 2>&1 || { tail -20 "$TMP/apply.log"; fail "H-1: 승인 계획 적용 실패"; }
rc="$(run_runner)"
[ "$(calls validator)" -eq 1 ] && grep -q 'impl 부터' "$TMP/run.log" || fail "H-1: RESOLVED 뒤 정본 변경이 impl 재합의를 거치지 않음: $(paste -sd'|' "$MOCK_LOG")"
( source "$LOADER"; doc_gap_resolved_current ) && fail "H-1: 지문이 다른데 doc_gap_resolved_current 가 true"
# H-3(feature_007 3차 P1-1): REVIEW_PENDING(수리로 지문 고정) 위에서 계약 변경을 승인 → 계획이 그 gap 을 닫는 조치를 보이고, 적용 뒤 옵션 없는 실행이 DOC_GAP_SCOPE_EXCEEDED 없이 impl 재합의
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "H-3: 전제 실패"
answer_review_gap; printf 'CRASH' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 1 ] && [ "$(gap .next_step)" = REVIEW_PENDING ] || { tail -20 "$TMP/run.log"; fail "H-3: 전제(REVIEW_PENDING) 실패 ($rc)"; }
contract_fixture_edit "$TMP/repo" '(.approach.decisions[] | select(.id == "DEC-901") | .contract) = "Map index, rebuilt per request (approved change)."'   # 고정된 gap 의 결정을 바꾼다(gap 밖 결정 변경은 대기 중 초안 수용이 OWNERSHIP_DOC_GAP 으로 거부한다)
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "H-3: REVIEW_PENDING 위 변경이 승인 계획으로 멈추지 않음 ($rc/$(reason))"; }
h3_plan="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
jq -e 'any(.actions[]; .action == "SUPERSEDE_DOC_GAP" and .step == "REVIEW_PENDING")' "$h3_plan" >/dev/null && grep -q 'SUPERSEDED 로 닫는다' .agent-work/run-state.json \
  || fail "H-3: 계획·안내가 적용과 함께 gap 을 닫는다는 사실을 보이지 않음: $(jq -c .actions "$h3_plan")"
contract_fixture_approved_run "$RUN" --contract-change-apply "$(jq -r .plan_id "$h3_plan")" > "$TMP/apply.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -20 "$TMP/apply.log"; fail "H-3: 적용이 gap 을 닫지 않음"; }
rc="$(run_runner)"
[ "$(reason)" != DOC_GAP_SCOPE_EXCEEDED ] && [ "$(calls validator)" -eq 1 ] && grep -q 'impl 부터' "$TMP/run.log" \
  || { tail -20 "$TMP/run.log"; fail "H-3: 적용 뒤 재개가 DOC_GAP_SCOPE_EXCEEDED 로 막히거나 impl 재합의로 가지 않음 ($rc/$(reason) / $(paste -sd'|' "$MOCK_LOG"))"; }
# H-2 위조: 체크포인트에 현재 지문을 손으로 써 넣어도(밑바탕 PASS 지문·review 불일치) 우회 불가
reset_tree
contract_fixture_edit "$TMP/repo" '.approach.decisions[0].contract = "Unreviewed change."' && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "H-2: 픽스처 정본 변경 실패"
jq -n --arg fp "$(bash -c "source $LOADER; consensus_pass_fingerprint impl")" --arg r "$(jq -r .review .agent-work/consensus-impl.json)" \
  '{version:2,origin:"review",next_step:"RESOLVED",review:"x",attempt:1,round:1,unit_id:"",result:"",gaps:[],source_tree:"",contract_base:"",contract_base_sha:"",
    base_consensus_review:$r,base_consensus_round:1,base_pass_fingerprint:"forged",gap_impl_fingerprint:"",manifests_hash:"",journal_lines:0,journal_prefix_sha256:"",resolved_impl_fingerprint:$fp}' > .agent-work/doc-gap-resume.json
( source "$LOADER"; doc_gap_resolved_current ) && fail "H-2: 위조 체크포인트(밑바탕 PASS 지문 불일치)가 유효로 판정됨"
printf '{"stage":"review","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
rc="$(run_runner)"; [ "$(calls validator)" -eq 1 ] && grep -q 'impl 부터' "$TMP/run.log" || fail "H-2: 위조 체크포인트로 impl 재합의를 우회함: $(paste -sd'|' "$MOCK_LOG")"
# H-3 대기 중 DEC 밖 절(implementation) 변경 초안 → G1 이 거부(OWNERSHIP_DOC_GAP, 정본 불변, 모델 0회).
#     제한을 거치지 않고 정본에 들어간 DEC 밖 변경(검사 우회 재현: 체크포인트를 잠시 치우고 수용)은 해결 범위 밖 → DOC_GAP_SCOPE_EXCEEDED(모델 0회), 되돌리면 재개
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "H-3: 전제 실패"; answer_review_gap
contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "H-3: 대기 중 gap key 를 가진 DEC 초안이 수용되지 않음"
H3_SHA="$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)"
contract_fixture_edit "$TMP/repo" '.implementation.points[0].behavior = "New requirement."'
# R26(goal 71): 오프라인 미리 검사 = --contract-impact 의 초안 기준 판정 — 실제 수용과 같은 함수·같은 입력(DOC_GAP base·gap key)이라 인자를 기억할 필요가 없다
h3_draft="$(shasum -a 256 .agent-work/contract-draft.toon | cut -c1-64)"; h3_rej="$(shasum -a 256 .agent-work/contract-draft.rejection.json 2>/dev/null | cut -c1-64)"
: > "$MOCK_LOG"; bash "$RUN" --contract-impact > "$TMP/h3-impact.log" 2>&1 || fail "H-3(R26): 미리 보기 실패"
grep -q '초안 수용 거부' "$TMP/h3-impact.log" && grep -q 'OWNERSHIP_DOC_GAP' "$TMP/h3-impact.log" && [ ! -s "$MOCK_LOG" ] \
  && [ "$(shasum -a 256 .agent-work/contract-draft.toon | cut -c1-64)" = "$h3_draft" ] && [ "$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)" = "$H3_SHA" ] \
  && [ "$(shasum -a 256 .agent-work/contract-draft.rejection.json 2>/dev/null | cut -c1-64)" = "$h3_rej" ] \
  || { cat "$TMP/h3-impact.log"; fail "H-3(R26): 미리 보기가 실제 수용과 같은 OWNERSHIP_DOC_GAP 거부를 보고하지 않거나 초안·정본·거부 진단·모델을 건드림"; }
rc="$(run_runner)"
[ "$rc" -eq 3 ] && [ "$(reason)" = CONTRACT_DRAFT_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q 'OWNERSHIP_DOC_GAP' .agent-work/contract-draft.rejection.json \
  && [ "$(shasum -a 256 .agent-work/feature-contract.json | cut -c1-64)" = "$H3_SHA" ] || { tail -5 "$TMP/run.log"; fail "H-3: 대기 중 DEC 밖 절 변경 초안이 거부되지 않음 ($rc/$(reason))"; }
mv .agent-work/doc-gap-resume.json "$TMP/h3.ck" && contract_fixture_accept "$TMP/repo" "$FID" 1 && mv "$TMP/h3.ck" .agent-work/doc-gap-resume.json || fail "H-3: 우회 재현 실패"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] && grep -q 'IMP-001' .agent-work/run-state.json \
  || { tail -5 "$TMP/run.log"; fail "H-3: DEC 밖 정본 변경이 사용자 해결 경로로 수리됨 ($rc/$(reason))"; }
( source "$LOADER"; doc_gap_resolved_current ) && fail "H-3: 범위 밖 변경인데 해결 provenance 가 유효"
contract_fixture_edit "$TMP/repo" '.implementation.points[0].behavior = "Answers within one second."'
mv .agent-work/doc-gap-resume.json "$TMP/h3.ck" && contract_fixture_accept "$TMP/repo" "$FID" 1 && mv "$TMP/h3.ck" .agent-work/doc-gap-resume.json || fail "H-3: 되돌림 재현 실패"
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ "$(calls validator)" -eq 0 ] || { tail -20 "$TMP/run.log"; fail "H-3: 되돌린 뒤 재개 실패 ($rc)"; }
# H-4 수리 뒤(WORKER_PENDING) 원장의 답 줄 삭제 → 원장 append-only 위반(DECISION_JOURNAL_TAMPERED), 모델 0회
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "H-4: 전제 실패"; answer_review_gap; touch "$MOCK_STATE/crash-review-gap"
rc="$(run_runner)"; [ "$(gap .next_step)" = WORKER_PENDING ] || fail "H-4: 전제(WORKER_PENDING) 실패"
cp .agent-work/decisions.jsonl "$TMP/h4.journal"; grep -v '"R-01"' "$TMP/h4.journal" > .agent-work/decisions.jsonl
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DECISION_JOURNAL_TAMPERED ] && [ ! -s "$MOCK_LOG" ] || { tail -5 "$TMP/run.log"; fail "H-4: 답 줄 삭제 뒤에도 진행됨 ($rc/$(reason))"; }
( source "$LOADER"; impl_docs_accepted ) && fail "H-4: 답이 없는데 impl_docs_accepted 가 true"
cp "$TMP/h4.journal" .agent-work/decisions.jsonl
pass "H: 해결 provenance 는 좁은 우회문 — RESOLVED 뒤 정본 변경·위조는 재합의, 대기 중 DEC 밖 변경은 G1 거부(OWNERSHIP_DOC_GAP)·우회 수용은 DOC_GAP_SCOPE_EXCEEDED, 원장 답 삭제는 DECISION_JOURNAL_TAMPERED"
smoke_case_done worker; fi

if smoke_case reuse; then
# ===== 사례 I: 코드 변경 없는 Gap A 직후 Gap B — Gap B 의 review-gap 워커를 건너뛰지 않는다 (feature 061 재현) =====
tree_now() { bash -c "source $LOADER; snapshot_worktree_tree"; }
sha_of() { shasum -a 256 "$1" | cut -c1-64; }
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "I: 전제(Gap A) 실패"
REVIEW_I1="$(gap .review)"; TREE_I="$(tree_now)"
answer_review_gap; touch "$MOCK_STATE/gap-nochange"; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "I: Gap B 가 exit 2/REVIEW_DOC_GAP 이 아님 ($rc/$(reason))"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer DOCGAP" ] || fail "I: Gap A 워커 → 리뷰어(Gap B) 순서가 아님: $(paste -sd'|' "$MOCK_LOG")"
[ "$(tree_now)" = "$TREE_I" ] || fail "I: 전제 — Gap A 워커가 코드를 바꿈(코드 변경 없는 사례가 아님)"
REVIEW_I2="$(gap .review)"; [ "$REVIEW_I2" != "$REVIEW_I1" ] && [ -f "$REVIEW_I2" ] || fail "I: Gap B 가 다른 리뷰 파일이 아님 ($REVIEW_I1 / $REVIEW_I2)"
jq -e --arg r1 "$REVIEW_I1" --arg s1 "$(sha_of "$REVIEW_I1")" --arg s2 "$(sha_of "$REVIEW_I2")" --arg t "$TREE_I" '
  .next_step=="WAITING_USER" and .origin=="review" and .source_tree==$t and (has("worker_run")|not) and .review_sha256==$s2
  and .gaps[0].key=="R-01@2" and .gaps[0].issue=="R-01"
  and (.prior_gaps|length)==1 and .prior_gaps[0].key=="R-01" and .prior_gaps[0].origin=="review"
  and .prior_gaps[0].review==$r1 and .prior_gaps[0].review_sha256==$s1 and ((.prior_gaps[0].answer|fromjson|.answer)=="Map 사전 인덱스")
  and (.prior_gaps[0].resolved_impl_fingerprint|length)==64 and .prior_gaps[0].location=="src/u01.txt:L1-L1"' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "I: Gap B 체크포인트(유일 key·prior_gaps 의 원본 리뷰/이슈 ID/사용자 결정) 불일치: $(cat .agent-work/doc-gap-resume.json)"
grep -q 'R-01@2' .agent-work/run-state.json || fail "I: detail 에 Gap B 의 gap key 가 없음"
( source "$LOADER"; [ "$(doc_gap_prior_valid_tags)" = '["R-01"]' ] ) || fail "I: 앞선 해결(Gap A)의 연결이 유효로 확인되지 않음"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] && [ ! -s "$MOCK_LOG" ] && grep -q '답 없는 gap: R-01@2' .agent-work/run-state.json \
  || { tail -5 "$TMP/run.log"; fail "I: 다른 리뷰의 같은 issue id 답이 Gap B 의 답으로 인정됨 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
answer REVIEW_ISSUE 'R-01@2' 'Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가(두 번째 위치)' '항목별 선형 탐색'
contract_fixture_gap_dec "$TMP/repo" DEC-904 IMP-001 'R-01@2'
[ "$(cat .agent-work/review-gap-before.tree)" = "$TREE_I" ] && [ "$(cat .agent-work/review-gap-after.tree)" = "$TREE_I" ] && jq -e '.status=="DONE"' .agent-work/review-gap-result.json >/dev/null \
  || fail "I: 전제 — Gap A 워커 산출물(before/after tree·DONE 결과)이 재사용 오판 조건을 만들지 않음"
mv "$MOCK_STATE/gap-nochange" "$MOCK_STATE/gap-nochange.used"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "I: Gap B 답 후 exit 0/DONE 기대, 실제 $rc/$(status)/$(reason)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "I: Gap B 의 review-gap 워커가 정확히 1회 돌지 않음(Gap A 결과 재사용 금지): $(paste -sd'|' "$MOCK_LOG")"
grep -q 'R-01@2' "$MOCK_STATE/review-gap-prompt.txt" && grep -q 'answer: 항목별 선형 탐색' "$MOCK_STATE/review-gap-prompt.txt" && grep -q "$REVIEW_I2" "$MOCK_STATE/review-gap-prompt.txt" \
  || fail "I: Gap B 워커 프롬프트에 Gap B 의 리뷰·결정이 없음"
no_reconsensus I
jq -e '.next_step=="RESOLVED" and .worker_run.state=="DONE" and (.worker_run.identity|length)==64 and (.worker_run.result_sha256|length)==64 and (.prior_gaps|length)==1' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "I: 완료 뒤 체크포인트(worker_run·prior_gaps) 불일치: $(cat .agent-work/doc-gap-resume.json)"
pass "I: 코드 변경 없는 Gap A 직후 Gap B — key 유일화(@2)로 Gap A 의 답을 재사용하지 않고, prior_gaps 가 Gap A 의 원본 리뷰·이슈 ID·결정을 보존하며, Gap B 워커가 정확히 1회 돈다"

# ===== 사례 J: review-gap 워커 결과 재사용 조건 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "J: 전제 실패"
answer_review_gap; touch "$MOCK_STATE/gap-nochange"; printf 'CRASH' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 1 ] && [ "$(gap .next_step)" = REVIEW_PENDING ] && [ "$(gap .worker_run.state)" = DONE ] && [ "$(gap .worker_run.before_tree)" = "$(gap .worker_run.after_tree)" ] \
  || { tail -20 "$TMP/run.log"; fail "J: 전제(코드 변경 없는 워커 DONE 기록 + REVIEW_PENDING) 실패: $(cat .agent-work/doc-gap-resume.json)"; }
jq '.next_step="WORKER_PENDING" | .source_tree=.worker_run.before_tree' .agent-work/doc-gap-resume.json > "$TMP/j.ck" && cp "$TMP/j.ck" .agent-work/doc-gap-resume.json
cp .agent-work/review-gap-result.json "$TMP/j.result"; REVIEW_J="$(gap .review)"; cp "$REVIEW_J" "$TMP/j.review"
printf '\n' >> .agent-work/review-gap-result.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WORKER_PENDING ] \
  || { tail -5 "$TMP/run.log"; fail "J-1: 결과 파일이 달라졌는데 WORKER_OUTCOME_UNCERTAIN(모델 0회)이 아님 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
names_close J-1
cp "$TMP/j.result" .agent-work/review-gap-result.json
printf '\n' >> "$REVIEW_J"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] && grep -q '식별자' .agent-work/run-state.json \
  || { tail -5 "$TMP/run.log"; fail "J-2: 리뷰 내용이 달라졌는데(경로 동일) 결과를 재사용하거나 워커를 다시 부름 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
cp "$TMP/j.review" "$REVIEW_J"
cp src/u01.txt "$TMP/j.u01"; echo "external edit" >> src/u01.txt
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SOURCE_CHANGED ] && [ ! -s "$MOCK_LOG" ] && [ "$(tail -1 src/u01.txt)" = "external edit" ] \
  || { tail -5 "$TMP/run.log"; fail "J-3: tree 가 달라졌는데 DOC_GAP_SOURCE_CHANGED(모델 0회·원복 없음)가 아님 ($rc/$(reason))"; }
cp "$TMP/j.u01" src/u01.txt
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "J-4: 재사용 조건이 모두 맞는데 DONE 이 아님 ($rc/$(status)/$(reason))"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "reviewer APPROVE|full-test|full-lint" ] && grep -q 'review-gap 워커 결과 재사용' "$TMP/run.log" || fail "J-4: 워커가 재호출됐거나 재사용 로그가 없음: $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus J-4
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "J-5: 전제 실패"
answer_review_gap; touch "$MOCK_STATE/crash-review-gap"
rc="$(run_runner)"; [ "$rc" -eq 1 ] && [ "$(gap .next_step)" = WORKER_PENDING ] && [ "$(gap .worker_run.state)" = STARTED ] || fail "J-5: 전제(STARTED 기록) 실패: $(cat .agent-work/doc-gap-resume.json)"
cp "$TMP/j.result" .agent-work/review-gap-result.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] \
  || { tail -5 "$TMP/run.log"; fail "J-5: 완료 기록 없는 결과를 재사용하거나 워커를 자동 재호출함 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
printf '{"status":"DONE","undecided":[' > .agent-work/review-gap-result.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .worker_run.state)" = STARTED ] \
  || { tail -5 "$TMP/run.log"; fail "J-5: 깨진 결과가 남은 STARTED 에서 워커를 자동 재호출함 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
mv .agent-work/review-gap-result.json "$TMP/j.result.spent"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || { tail -20 "$TMP/run.log"; fail "J-5: 결과 없는 STARTED 에서 워커부터 재개되지 않음 ($rc): $(paste -sd'|' "$MOCK_LOG")"; }
pass "J: 재사용은 같은 식별자·DONE 기록·tree·결과 파일 내용이 모두 맞을 때만(코드 변경 없는 실행 포함) — 결과/리뷰 내용 변경·완료 기록 없는 결과는 WORKER_OUTCOME_UNCERTAIN, tree 변경은 DOC_GAP_SOURCE_CHANGED"

# ===== 사례 K: REVIEW_PENDING 재개 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "K: 전제 실패"
answer_review_gap; printf 'CRASH' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 1 ] && [ "$(gap .next_step)" = REVIEW_PENDING ] && [ "$(gap .worker_run.state)" = DONE ] && [ "$(gap .worker_run.before_tree)" != "$(gap .worker_run.after_tree)" ] \
  || { tail -20 "$TMP/run.log"; fail "K: 전제(워커 DONE 기록 + 리뷰어 crash → REVIEW_PENDING) 실패: $(cat .agent-work/doc-gap-resume.json)"; }
cp .agent-work/doc-gap-resume.json "$TMP/k.ck"; cp .agent-work/review-gap-result.json "$TMP/k.result"; REVIEW_K="$(gap .review)"; cp "$REVIEW_K" "$TMP/k.review"
k_uncertain() { # label grep-pattern
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = REVIEW_PENDING ] && grep -q "$2" .agent-work/run-state.json \
    || { tail -5 "$TMP/run.log"; fail "$1: REVIEW_PENDING 에서 WORKER_OUTCOME_UNCERTAIN(모델 0회)이 아님 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
  names_close "$1"
}
printf '\n' >> .agent-work/review-gap-result.json; k_uncertain K-1 '완료 기록 당시와 다르'; cp "$TMP/k.result" .agent-work/review-gap-result.json
printf '\n' >> "$REVIEW_K"; k_uncertain K-2 '식별자'; cp "$TMP/k.review" "$REVIEW_K"
jq 'del(.worker_run)' "$TMP/k.ck" > .agent-work/doc-gap-resume.json; k_uncertain K-3 'worker_run'
jq '.worker_run.state="STARTED"' "$TMP/k.ck" > .agent-work/doc-gap-resume.json; k_uncertain K-4 'DONE'
jq '.source_tree=.worker_run.before_tree' "$TMP/k.ck" > .agent-work/doc-gap-resume.json; k_uncertain K-4b 'after tree'
cp "$TMP/k.ck" .agent-work/doc-gap-resume.json
cp src/u01.txt "$TMP/k.u01"; echo "external edit" >> src/u01.txt
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SOURCE_CHANGED ] && [ ! -s "$MOCK_LOG" ] && [ "$(tail -1 src/u01.txt)" = "external edit" ] \
  || { tail -5 "$TMP/run.log"; fail "K-5: 리뷰 전 tree 변경인데 DOC_GAP_SOURCE_CHANGED(모델 0회·원복 없음)가 아님 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
k_verdict() { ( source "$LOADER"; doc_gap_review_entry_verdict "$(doc_gap_worker_identity)" "$(snapshot_worktree_tree)" >/dev/null; echo $? ); }
[ "$(k_verdict)" -eq 11 ] || fail "K-6: 전제 — 리뷰 진행 전 tree 변경이 11 이 아님"
cp .agent-work/review-impl.json "$TMP/k.review-impl" 2>/dev/null || true
printf '{"next_step":"FIXER_PENDING"}\n' > .agent-work/review-impl.json
[ "$(k_verdict)" -eq 0 ] || fail "K-6: 리뷰 루프가 진행 중(FIXER_PENDING)인데 tree 차이로 막음"
printf '{"next_step":"NONE"}\n' > .agent-work/review-impl.json
[ "$(k_verdict)" -eq 11 ] || fail "K-6: 리뷰 체크포인트가 초기화 상태인데 tree 차이를 통과시킴"
( source "$LOADER"; doc_gap_mark_review_progressed ) && [ "$(k_verdict)" -eq 0 ] || fail "K-6: 러너의 진행 표시(review_progressed) 뒤에도 tree 차이로 막음"
printf '\n' >> .agent-work/review-gap-result.json
[ "$(k_verdict)" -eq 12 ] || fail "K-6: 리뷰가 진행됐어도 결과 파일 변경은 불확실(12)이어야 함"
cp "$TMP/k.result" .agent-work/review-gap-result.json; cp "$TMP/k.ck" .agent-work/doc-gap-resume.json; cp "$TMP/k.u01" src/u01.txt
if [ -f "$TMP/k.review-impl" ]; then cp "$TMP/k.review-impl" .agent-work/review-impl.json; else printf '{"next_step":"NONE"}\n' > .agent-work/review-impl.json; fi
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(paste -sd'|' "$MOCK_LOG")" = "reviewer APPROVE|full-test|full-lint" ] && [ "$(gap .next_step)" = RESOLVED ] \
  || { tail -30 "$TMP/run.log"; fail "K-7: 조건이 모두 맞는 REVIEW_PENDING 재개가 리뷰어 → DONE 이 아님 ($rc/$(status)/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
no_reconsensus K-7
pass "K: REVIEW_PENDING 재개도 완료 기록·식별자·결과 파일 해시를 확인한다 — 결과/리뷰 변경·실행 기록 없음은 WORKER_OUTCOME_UNCERTAIN, 리뷰 전 tree 변경은 DOC_GAP_SOURCE_CHANGED, 리뷰가 진행된 뒤의 tree 는 리뷰 체크포인트가 판정"

# ===== 사례 M: 리뷰 해시 없는 옛 활성 체크포인트를 다음 gap 으로 넘길 때 해시를 사후 생성하지 않는다 =====
cp .agent-work/doc-gap-resume.json "$TMP/m.ck"
( source "$LOADER"; doc_gap_resolved_current ) || fail "M: 전제 — K-7 뒤 체크포인트가 유효한 해결 상태가 아님"
[ -f "$(gap .review)" ] || fail "M: 전제 — 원본 리뷰 파일이 없음(사후 해시가 만들어질 조건이 아님)"
( source "$LOADER"; _doc_gap_carry_prior | jq -e '.[-1].review_sha256|length==64' >/dev/null ) || fail "M: 전제 — 해시가 있는 체크포인트의 carry 가 해시를 넘기지 않음"
for strip in 'del(.review_sha256)' '.review_sha256=""'; do
  jq "$strip" "$TMP/m.ck" > .agent-work/doc-gap-resume.json
  ( source "$LOADER"; _doc_gap_carry_prior | jq -e '.[-1].review_sha256=="" and .[-1].origin=="review" and (.[-1].answer|length)>0' >/dev/null ) \
    || fail "M: 해시 없는 체크포인트($strip)를 넘기면서 현재 리뷰 내용으로 해시를 만들어 넣음: $( ( source "$LOADER"; _doc_gap_carry_prior ) )"
  ( source "$LOADER"; jq --argjson p "$(_doc_gap_carry_prior)" '.prior_gaps=$p' "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.m" && cp "$DOC_GAP_RESUME.m" "$DOC_GAP_RESUME"; [ "$(doc_gap_prior_valid_tags)" = '[]' ] ) \
    || fail "M: 해시 없이 넘어간 앞선 해결 기록($strip)이 유효로 인정됨"
done
cp "$TMP/m.ck" .agent-work/doc-gap-resume.json
pass "M: 리뷰 해시 없는 옛 체크포인트는 다음 gap 으로 넘어가도 해시가 사후 생성되지 않고, 검증 근거 없는 기록으로 남아 인정되지 않는다"

# ===== 사례 L: key 점유 판정 — 원장 링크 key·정본 resolved_gap_refs·이전 gap (gap-keys-taken) =====
( source "$LOADER"; [ "$(_doc_gap_unique_tags '[{"key":"R-77","tag":"R-77"}]' '[]' | jq -r '.[0].tag')" = 'R-77' ] ) || fail "L: 쓰이지 않은 key 를 '쓰임'으로 판정"
answer REVIEW_ISSUE R-77 '다른 리뷰의 질문' '다른 답'
( source "$LOADER"; [ "$(_doc_gap_unique_tags '[{"key":"R-77","tag":"R-77"}]' '[]' | jq -c '[.[0].tag, .[0].key]')" = '["R-77@2","R-77@2"]' ] ) || fail "L: 원장 링크 key 로 이미 쓰인 key 가 @2 로 유일화되지 않음"
( source "$LOADER"; [ "$(_doc_gap_unique_tags '[{"key":"R-01","tag":"R-01"}]' '[]' | jq -r '.[0].tag')" = 'R-01@2' ] ) || fail "L: 정본 resolved_gap_refs 로 이미 쓰인 key 가 @2 로 유일화되지 않음"
( source "$LOADER"; [ "$(_doc_gap_unique_tags '[{"key":"Z-1","tag":"Z-1"},{"key":"Z-1","tag":"Z-1"}]' '[{"tag":"Z-9"}]' | jq -c '[.[].tag]')" = '["Z-1","Z-1@2"]' ] ) || fail "L: 같은 묶음의 앞 항목과 같은 key 가 유일화되지 않음"
pass "L: key 점유는 원장 링크 key·정본 resolved_gap_refs·이전 gap·같은 묶음으로 판정하고 @N 으로 유일화한다"

# ===== 사례 N: (feature 073) 수리 순서 — 완료 unit 사전 검사가 지문 고정보다 먼저다 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "N: 전제(리뷰 DOC_GAP) 실패 ($rc/$(reason))"; }
[ "$(gap '.gaps[0].paths | tojson')" = '["src/u01.txt"]' ] && [ "$(gap '.gaps[0].location')" = 'src/u01.txt:L1-L1' ] || fail "N: 체크포인트에 구조화 경로(paths)·location 원문이 없음: $(gap '.gaps[0] | tojson')"
RECORDED_N="$(gap .recorded_at)"
answer REVIEW_ISSUE R-01 'Map 사전 인덱스와 항목별 선형 탐색 중 무엇인가' 'Map 사전 인덱스'
contract_fixture_gap_dec "$TMP/repo" DEC-905 IMP-002 R-01   # gap(src/u01.txt — unit 01)과 연결되지 않은 unit 02 의 결정에 그 key 를 달았다
for attempt in 1 2; do   # 실패한 실행이 지문을 고정하지 않으므로 재실행도 같은 사유다
  rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "N($attempt): gap 과 연결되지 않은 unit 계약 변경이 모델 0회 DOC_GAP_SCOPE_EXCEEDED 가 아님 ($rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
  [ "$(gap .next_step)" = WAITING_USER ] && [ -z "$(gap .resolved_impl_fingerprint)" ] && [ "$(gap .recorded_at)" = "$RECORDED_N" ] && [ "$(gap '.worker_run // "none"')" = none ] \
    || fail "N($attempt): 사전 검사 실패인데 체크포인트가 바뀜(WAITING_USER·지문 없음이어야 한다): $(cat .agent-work/doc-gap-resume.json)"
  grep -q '유효하지 않은 완료 unit: 02-drop\.' .agent-work/run-state.json && grep -q 'DEC-905' .agent-work/run-state.json && grep -q '그 gap 의 경로가 이 unit scope 밖' .agent-work/run-state.json && grep -q 'WAITING_USER 그대로' .agent-work/run-state.json \
    || fail "N($attempt): 바뀐 unit·결정·복구 안내가 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
  names_close "N($attempt)"
  [ ! -e .agent-work/.doc-gap-resume.candidate.json ] || fail "N($attempt): 후보 파일 잔재가 남음"
done
( source "$LOADER"; impl_docs_accepted ) && fail "N: 사전 검사 실패 상태에서 impl 문서가 승인된 것으로 판정됨(후보 상태가 실제 승인으로 새어 나감)"
contract_fixture_gap_dec "$TMP/repo" DEC-905 IMP-001 R-01   # 같은 결정을 gap 의 unit(01) 결정으로 고친다 — 대기 중 G1 이 key 를 가진 DEC 수정으로 받는다
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "N: 결정을 gap 의 unit 으로 고쳤는데 같은 체크포인트로 진행되지 않음 ($rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ "$(paste -sd'|' "$MOCK_LOG")" = "review-gap-worker|reviewer APPROVE|full-test|full-lint" ] || fail "N: 호출 순서 불일치(review-gap 워커 1회 → 리뷰어 1회 기대): $(paste -sd'|' "$MOCK_LOG")"
no_reconsensus N
[ "$(gap .next_step)" = RESOLVED ] && [ "$(gap .recorded_at)" = "$RECORDED_N" ] && [ "$(gap '.resolved_impl_fingerprint | length')" -eq 64 ] || fail "N: 같은 체크포인트가 RESOLVED 로 끝나지 않음: $(cat .agent-work/doc-gap-resume.json)"
no_md_contracts N
pass "N: stale unit 사전 검사는 지문 고정 전 — 실패는 WAITING_USER·모델 0회(재실행도 같은 사유), 결정을 gap 의 unit 으로 고친 뒤 같은 체크포인트로 review-gap 워커 1회 → DONE"

# ===== 사례 O: 리뷰 gap 답을 --record-decision 으로 기록 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "O: 전제 실패"
grep -q '"type":"USER_DECISION"' "$TMP/run.log" .agent-work/run-state.json && fail "O: 안내가 손으로 채울 원장 줄을 출력함"
jq -r .detail .agent-work/run-state.json | sed -n 's/^.*입력: \({"version":1.*}\)$/\1/p' | jq -c '.answers[0].answer = "Map 사전 인덱스"' > "$TMP/o.json"
jq -e --arg fp "$(event_fp)" '.event == {kind:"DOC_GAP", fingerprint:$fp} and [.answers[].key] == ["R-01"]' "$TMP/o.json" >/dev/null || fail "O: detail 의 입력이 채워져 있지 않음: $(cat "$TMP/o.json")"
jq '.answers[0].scope_extension = [{unit:"01-intake", paths:["src/x.txt"]}]' "$TMP/o.json" > "$TMP/o-ext.json"
: > "$MOCK_LOG"; bash "$RUN" --record-decision "$TMP/o-ext.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" -eq 3 ] && grep -q 'unit 워커 gap 의 답에만' "$TMP/rec.log" && [ ! -f .agent-work/decisions.jsonl ] || fail "O: 리뷰 gap 의 scope_extension 이 거부되지 않음 ($rc)"
# 기록 시각·질문까지 같아도 따로 발급된 이벤트면 이전 입력을 받지 않는다
cp .agent-work/doc-gap-resume.json "$TMP/o-ev.json"; jq -e '.event_id | type == "string" and . != ""' "$TMP/o-ev.json" >/dev/null || fail "O: 체크포인트에 event_id 가 없음"
jq '.event_id = "another-event"' "$TMP/o-ev.json" > .agent-work/doc-gap-resume.json
bash "$RUN" --record-decision "$TMP/o.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" -eq 3 ] && grep -q 'event.fingerprint 가 이 대기의 것이 아니다' "$TMP/rec.log" && [ ! -f .agent-work/decisions.jsonl ] || { cat "$TMP/rec.log"; fail "O: event_id 만 다른 대기에 이전 입력이 기록됨 ($rc)"; }
cp "$TMP/o-ev.json" .agent-work/doc-gap-resume.json
# 대기 중 source 가 바뀌면 답을 받지 않고(원장 불변·자동 원복 없음), 되돌리면 같은 입력을 받는다
cp src/u01.txt "$TMP/o-u01.txt"; echo "대기 중 변경" >> src/u01.txt; cp .agent-work/doc-gap-resume.json "$TMP/o-ck.json"
bash "$RUN" --record-decision "$TMP/o.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" -eq 3 ] && grep -q 'gap 발생 시점 tree' "$TMP/rec.log" && [ ! -f .agent-work/decisions.jsonl ] && cmp -s .agent-work/doc-gap-resume.json "$TMP/o-ck.json" && [ "$(tail -1 src/u01.txt)" = "대기 중 변경" ] \
  || { cat "$TMP/rec.log"; fail "O: source 가 바뀐 대기에 답이 기록되거나 상태를 바꿈 ($rc)"; }
cp "$TMP/o-u01.txt" src/u01.txt
bash "$RUN" --record-decision "$TMP/o.json" > "$TMP/rec.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { cat "$TMP/rec.log"; fail "O: 기록 실패 또는 상태 변경 ($rc)"; }
jq -e --slurpfile ck .agent-work/doc-gap-resume.json '.link == {kind:"REVIEW_ISSUE", key:"R-01"} and .scope == "impl" and .question == $ck[0].gaps[0].question and .options == $ck[0].gaps[0].options' .agent-work/decisions.jsonl >/dev/null \
  || fail "O: 기록된 줄 불일치: $(cat .agent-work/decisions.jsonl)"
contract_fixture_gap_dec "$TMP/repo" DEC-901 IMP-001 R-01
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "O: 기록한 답 + DEC 반영 뒤 DONE 기대, 실제 $rc/$(reason)"; }
no_reconsensus O
pass "O: 리뷰 gap 답을 detail 의 입력으로 기록(link REVIEW_ISSUE·질문 원문), 대기 중 바뀐 source 위의 기록은 거부 → DEC 반영 → review-gap 워커 → DONE"
smoke_case_done reuse; fi

rm -rf "$TMP"
echo "smoke-doc-gap: 전부 통과"
