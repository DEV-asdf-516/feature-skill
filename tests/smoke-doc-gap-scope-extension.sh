#!/usr/bin/env bash
# =============================================================
# 스모크: 구현 후 DOC_GAP 의 범위 확장(scope extension) — 실제 LLM 호출 없음(공용 mock CLI), 임시 저장소
# 파일 경로: tests/smoke-doc-gap-scope-extension.sh
# 사용법: bash tests/smoke-doc-gap-scope-extension.sh
#
# 불변식: unit 워커 gap 의 사용자 결정이 그 unit scope 밖 파일을 요구하면, 사용자가 확인한 파일 목록(답 USER_DECISION 의 scope_extension = 요청
#   doc-gap-scope-extension.json 의 unit_files)을 러너가 검증해 manifest(원본 + lock — 정본 + 적용된 확장의 projection)에 **경로 추가만** 적용하고
#   검증자·디자이너·impl 재합의 없이 그 unit 부터 이어 간다. 워커 진입의 projection 도 적용된 확장을 합집합으로 넣어 lock 과 어긋나지 않는다(design.md 4.9·4.11).
#   승인되지 않은 변경·허용 범위 밖 요청은 모델 0회로 멈춘다.
# 계약 fixture: unit 01-intake(IMP-001, src/u01.txt) · 02-drop(IMP-002, src/u02.txt) · 03-tail(IMP-003, src/u03.txt). 답은 decisions.jsonl 의 USER_DECISION(link WORKER_GAP <unit>#1),
#   정본 반영은 그 key 를 resolved_gap_refs 로 가진 DEC(대기 중 G1 제한으로 수용).
# 사례:
#   S1. 정상 확장(gap unit + 진행 흔적 없는 뒤 unit) → manifest 원본·lock 갱신(= projection + 확장)·요청 소비, validator/designer 0, gap unit 워커의 [UNIT SCOPE] 에 추가 파일,
#       consensus-impl.json·완료 unit 01 의 done.json·계약 스냅샷 불변
#   S6. 후속 gap(unit 03)이 앞 확장 기록을 prior_scope_extensions 로 승계 → 두 번째 확장(사슬: 앞 approved == 다음 base) → DONE, 완료 unit 영향 확정 요구 없음
#   S2. 미승인 추가(manifest 손편집) + 요청 → DOC_GAP_SCOPE_EXTENSION_INVALID / 요청 없이 손편집만 → 워커 진입 projection 대조가 SCOPE_MANIFEST_CHANGED(모델 0)
#   S3. 허용 범위 밖 요청(완료 unit·gap unit 누락·하네스 게이트·이미 scope·gitignore·요구 출처·디렉터리·비정규 경로·glob·없는 unit·지문 불일치·알 수 없는 필드·key 불일치)
#       → DOC_GAP_SCOPE_EXTENSION_INVALID, 모델 0, manifest·체크포인트 불변 / 검사 정책 입력·하네스 게이트 판정(함수)
#   S4. 중복·중단: journal 만 기록된 채 중단 → 이어 적용 / 네 파일 중 둘만 바뀐 채 중단 → 나머지만 적용(중복 없음) / 적용 도중 제3의 내용 → INVALID /
#       APPLIED 뒤 요청이 남은 채 중단 → 소비만 / APPLIED 뒤 다른 요청 → INVALID / APPLIED 뒤 새 답 → INVALID
#   S5. 추가 파일에 외부 변경(워커 기준선 → gap 시점) → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(모델 0, 미적용)
#   S7. 리뷰 DOC_GAP 체크포인트에 요청 → INVALID(unit 워커 gap 전용), 이미 수리된 체크포인트 위의 요청 → INVALID
#   S8. 원장 기존 줄 수정 + 유효한 요청 → manifest·lock 을 고치기 전에 DECISION_JOURNAL_TAMPERED(scope_extension 미기록)
#   S9. APPLYING 중 정본 변경 → INVALID(새 승인 지문 없음) / 예상 승인 지문 없는 기록 → INVALID / 답의 질문 불일치·scope_extension 없음·목록 불일치·같은 unit 중복 → INVALID(플레이스홀더 답 줄은 원장 진입에서 DECISION_JOURNAL_INVALID) /
#       journal 뒤 새 답 → INVALID / 따옴표·경로 표기가 다른 검사 스크립트 → 정책 입력 / mode 만 바뀐 외부 변경 → FOREIGN_CHANGE /
#       unit targeted_test argv 가 실행하는 스크립트 → 정책 입력 / 기록·적용 뒤 정책 선언·gitignore → 이어 적용·소비 없이 INVALID /
#       check-ignore 실패(심볼릭 링크 아래 경로) → ENV_ERROR
#   S10f. (feature_007 5차 P2-1) 재확정 기록 쓰기 중단(0바이트) → 고정한 지문으로 복구, 확정 불가면 워커 진입 전 멈춤
#   S10e. (feature_007 5차 P1-2) 확장이 걸린 unit 의 id 변경 → 수용 전 BLOCKED(SCOPE_EXTENSION_UNATTRIBUTED). impl 재합의 두 역할은 결속된 승인 경로를 기존 IMP 변경 없이 유지한다.
#   S10. (goal 71 R25 · feature_007 AC-05) 확장 적용 뒤 체크포인트 archive → 완료 작업의 범위가 된 확장의 근거가 사라졌으므로 워커 진입 전에 CHECKPOINT_MISSING 으로 멈추고 빠진 승인 경로를 이름으로 보인다
#   S11. --record-decision: 질문에 경로를 끼운 손 줄은 INVALID 그대로, 같은 승인을 명령으로 기록하면 질문 원문·scope_extension 이 결속돼 확장 적용 → DONE
#   S12. --record-decision 거부: 사유를 모두 내고 원장·정본·run-state·last-result·체크포인트 불변(모델 0), 원장 변조는 기존 사유
#   S13. --record-decision 재전송·동시 기록·원장 교체 전후 중단·replaces
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: apply | recovery | binding | restart | restart-late | record
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-scopeext-$$"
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
printf '.agent-work/\n.claude/\nignored/\n' > .gitignore
mkdir -p src cfg ignored && for u in 01 02 03; do echo "base $u" > "src/u$u.txt"; done
echo "base cfg" > cfg/build.conf; echo "ignored" > ignored/x.txt
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
CONTRACT="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
REVIEW_CONTRACT="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VALIDATOR_CONTRACT="$CONTRACT" MOCK_REVIEW_CONTRACT="$REVIEW_CONTRACT"
mkdir -p "$MOCK_STATE"
# targeted test(argv, 셸 해석 없음): 01 은 S5·S9e 에서만 범위 밖 파일을 바꾼다(다른 세션의 변경을 흉내 — 워커 기준선 뒤, gap 기록 전),
#   03 은 tools/unit-check.sh 가 있으면 실행한다(그 스크립트는 검사 정책 입력이다)
cat > "$TMP/bin/test-unit" <<EOF
#!/usr/bin/env bash
echo "test-\$1" >> "$TMP/calls.log"
if [ "\$1" = 01 ] && [ -f $TMP/mock-state/foreign-on-test-01 ]; then rm -f $TMP/mock-state/foreign-on-test-01; echo foreign >> cfg/build.conf; fi
if [ "\$1" = 01 ] && [ -f $TMP/mock-state/chmod-on-test-01 ]; then rm -f $TMP/mock-state/chmod-on-test-01; chmod +x cfg/build.conf; fi
[ -z "\${2:-}" ] || [ ! -f "\$2" ] || bash "\$2"
exit 0
EOF
chmod +x "$TMP/bin/test-unit"

# --- 계약 fixture ---
source "$PROJECT_SRC/tests/contract-fixture.sh"
source "$PROJECT_SRC/tests/case-select.sh"
export MOCK_FC="$CONTRACT_FIXTURE_BIN"
FID=smoke-scope-ext
export CONTRACT_FEATURE_ID="$FID"
mkdir -p .agent-work/reviews && printf '{"feature":"%s"}\n' "$FID" > .agent-work/feature.json
echo "spec" > cfg/spec.md   # 요구 출처(SRC-002) — S3 이 이 경로의 확장을 거부한다
contract_fixture_json "$FID" IMPL "01-intake:src/u01.txt:$TMP/bin/test-unit" "02-drop:src/u02.txt:$TMP/bin/test-unit" "03-tail:src/u03.txt:$TMP/bin/test-unit" \
  | jq '.units |= [to_entries[] | .value.targeted_test.argv += [(.key + 1 | tostring | "0" + .)] | .value] | .units[2].targeted_test.argv += ["tools/unit-check.sh"]
      | .request.sources += [{id:"SRC-002", kind:"SPEC_DOCUMENT", path:"cfg/spec.md"}] | .request.requirements[0].source_refs += ["SRC-002"]' > "$TMP/contract.json" \
  && contract_fixture_write "$TMP/repo" "$TMP/contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: 계약 수용 실패"

# --- 공용 mock CLI (역할은 스키마로 판별) ---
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
case "$role" in
  validator) echo "validator" >> "$MOCK_LOG"
    printf '%s' "$prompt" > "$MOCK_STATE/validator-prompt.txt"
    if [ -f "$MOCK_STATE/block" ]; then rm -f "$MOCK_STATE/block"
      emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"BLOCK\",\"blocking_issues\":[{\"id\":\"B-01\",\"action\":\"REVISE_DOC\",\"category\":\"REQUIREMENT_MISSING\",\"change_relation\":\"INTRODUCED_BY_FEATURE\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:REQ-001\"],\"conflict_refs\":[\"contract:DES-001\"],\"code_refs\":[],\"reachable_scenario\":\"\",\"impact\":\"x\",\"why_blocks_now\":\"y\",\"minimum_contract_needed\":\"z\",\"user_question\":\"\",\"options\":[],\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"revision_ref\":\"\"}]}"
    else emit "{\"schema_version\":$MOCK_VALIDATOR_CONTRACT,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; fi; exit 0;;
  editor) echo "editor" >> "$MOCK_LOG"
    printf '%s' "$prompt" > "$MOCK_STATE/editor-prompt.txt"
    # 디자이너: $MOCK_STATE/designer.jq 가 있으면 최신 candidate 에 적용하고 B-01 disposition 을 쓴다
    if [ -f "$MOCK_STATE/designer.jq" ]; then
      cand="$(ls -t .agent-work/reviews/designer-candidate-*.toon | head -1)"
      "$MOCK_FC" decode "$cand" | jq -f "$MOCK_STATE/designer.jq" > "$MOCK_STATE/cand.json" && "$MOCK_FC" encode "$MOCK_STATE/cand.json" > "$cand" || exit 9
      printf '{"issue_id":"B-01","disposition":"ACCEPT","reason":"fixed"}\n' > "$(dirname "$cand")/$(basename "$cand" .toon | sed 's/designer-candidate-/designer-dispositions-/').jsonl"
    fi
    if [ "$cli" = codex ]; then echo ok; else printf '{"result":"ok",%s}\n' "$usage"; fi; exit 0;;
  reviewer)
    mode="$(cat "$MOCK_STATE/review-next" 2>/dev/null || echo APPROVE)"; printf 'APPROVE' > "$MOCK_STATE/review-next"
    echo "reviewer $mode" >> "$MOCK_LOG"
    if [ "$mode" = DOCGAP ]; then
      emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"DOC_GAP\",\"category\":\"UNDECIDED_APPROACH\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"contract:IMP-001\"],\"code_refs\":[\"src/u01.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"i\",\"why_blocks_now\":\"w\",\"required_outcome\":\"r\",\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"fix_ref\":\"\",\"user_question\":\"q\",\"options\":[\"a\",\"b\"]}]}"
    else emit "{\"schema_version\":$MOCK_REVIEW_CONTRACT,\"verdict\":\"APPROVE\",\"issues\":[]}"; fi
    exit 0;;
esac
if printf '%s' "$prompt" | grep -q '^\[REVIEW GAP CONTEXT\]$'; then
  echo "review-gap-worker" >> "$MOCK_LOG"; emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
unit="$(printf '%s' "$prompt" | sed -n '/^\[UNIT CONTRACT\]$/,/^\[\/UNIT CONTRACT\]$/p' | grep -m1 -oE '^  id: [0-9]+-[a-z0-9-]+' | sed 's/^  id: //')"
n="${unit%%-*}"
echo "worker ${unit:-none}" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/prompt-$n.txt"
echo "worker $unit" >> "src/u$n.txt"
# 확장으로 scope 에 들어온 파일만 고친다(scope 밖이면 러너의 write-set 검사가 멈춘다 — 확장이 실제로 적용됐다는 증거). 범위는 [UNIT SCOPE] 에서 읽는다
scope_line="$(printf '%s' "$prompt" | grep -m1 '^\[UNIT SCOPE\] ')"
if [ "$n" = 02 ] && printf '%s' "$scope_line" | grep -q '"cfg/build.conf"'; then echo "worker $unit cfg" >> cfg/build.conf; fi
if [ "$n" = 03 ] && printf '%s' "$scope_line" | grep -q '"src/u03-extra.txt"'; then echo "extra" > src/u03-extra.txt; fi
if [ "$n" = 03 ] && printf '%s' "$scope_line" | grep -q '"src/u03-more.txt"'; then echo "more" > src/u03-more.txt; fi
if [ -f "$MOCK_STATE/undecided-$n" ]; then
  rm -f "$MOCK_STATE/undecided-$n"
  emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"설정 위치 %s","options":["범위 밖 설정 파일","코드 안"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n" "$n")"; exit 0
fi
emit "$(printf '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[{"name":"u%s","result":"PASS"}],"context_updates":{"upsert":[],"remove":[]}}' "$n")"
exit 0
EOF
chmod +x "$TMP/bin/mock-cli"; cp "$TMP/bin/mock-cli" "$TMP/bin/claude"; cp "$TMP/bin/mock-cli" "$TMP/bin/codex"

fake_pass() { bash .claude/skills/feature/scripts/consensus-loop.sh "$1" > "$TMP/consensus-$1.log" 2>&1 || { cat "$TMP/consensus-$1.log"; fail "픽스처: $1 합의 PASS 체크포인트 생성 실패"; }; }
fake_pass design; fake_pass impl
mkdir -p "$TMP/aw-base" && cp .agent-work/feature-contract.json .agent-work/contract-state.json .agent-work/consensus-design.json .agent-work/consensus-impl.json "$TMP/aw-base/" \
  && cp -R .agent-work/reviews "$TMP/aw-base/reviews" || fail "픽스처: 기준 상태 보관 실패"
run_runner() { : > "$MOCK_LOG"; bash "$RUN" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" 2>/dev/null || true; }
seq_calls() { paste -sd'|' "$MOCK_LOG"; }
gap() { jq -r "$1" .agent-work/doc-gap-resume.json; }
names_close() { # label — 정지 사유가 지금 체크포인트를 대상으로 한 공식 닫기 명령을 안내하고 파일을 옮기라고 하지 않는다
  local d; d="$(jq -r .detail .agent-work/run-state.json)"
  grep -qF -- "--supersede-doc-gap $FID:$(gap .event_id):$(shasum -a 256 .agent-work/doc-gap-resume.json | cut -c1-64) " <<< "$d" && ! grep -qE 'doc-gap-resume\.json 을 (옮기고|치우고)' <<< "$d" \
    || fail "$1: 안내가 대상이 붙은 --supersede-doc-gap 이 아님: $d"
}
sha() { if [ -f "$1" ]; then shasum -a 256 "$1" | cut -c1-64; else echo MISSING; fi; }
manifests_sha() { for f in feature-scope.json feature-scope.lock.json implementation-units.json implementation-units.lock.json; do sha ".agent-work/$f"; done | paste -sd, -; }
no_reconsensus() {
  [ "$(calls validator)" -eq 0 ] || fail "$1: 검증자가 호출됨 ($(seq_calls))"
  [ "$(calls editor)" -eq 0 ] || fail "$1: 디자이너/수정자(편집 역할)가 호출됨 ($(seq_calls))"
  grep -q 'consensus-loop impl\|impl 부터\|NEED_DOCS' "$TMP/run.log" && fail "$1: impl 재합의 경로로 빠짐: $(grep 'impl 부터\|NEED_DOCS' "$TMP/run.log")"
  return 0
}
reset_tree() { # 테스트 환경 정리(파이프라인 동작 아님)
  git checkout -q -- src cfg; chmod -x cfg/build.conf; rm -f src/u03-extra.txt src/u03-more.txt
  rm -rf .agent-work/units .agent-work/implementation-context.json .agent-work/implementation-units.lock.json .agent-work/feature-scope.lock.json .agent-work/worker-baseline.tree \
    .agent-work/worker-result.json .agent-work/review-gap-result.json .agent-work/review-gap-*.tree .agent-work/review-impl.json .agent-work/approved.fingerprint \
    .agent-work/reviews .agent-work/.session-* .agent-work/worker-session.json .agent-work/worker-session.migrate* .agent-work/worker-handoff.json \
    .agent-work/doc-gap-resume.json .agent-work/doc-gap-contract-base.json .agent-work/doc-gap-scope-extension*.json .agent-work/worker-outcome.guard.json .agent-work/unit-contract-impact*.json \
    .agent-work/feature-scope.json .agent-work/implementation-units.json .agent-work/decisions.jsonl .agent-work/contract-draft.toon .agent-work/contract-draft.base "$MOCK_STATE"/*
  cp "$TMP/aw-base/feature-contract.json" "$TMP/aw-base/contract-state.json" "$TMP/aw-base/consensus-design.json" "$TMP/aw-base/consensus-impl.json" .agent-work/
  cp -R "$TMP/aw-base/reviews" .agent-work/reviews
  printf '{"stage":"worker","test_retries":0,"stale_count":0,"history":[]}\n' > .agent-work/run-state.json
}
to_waiting_02() { # unit 01 완료 + unit 02 워커 gap(WAITING_USER)
  reset_tree; touch "$MOCK_STATE/undecided-02"
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 02-drop ] || { tail -20 "$TMP/run.log"; fail "$1: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
}
ext_of() { jq -c '[to_entries[] | {unit:.key, paths:.value}]' <<< "$1"; }   # unit_files-json → scope_extension 값
bind() { # unit-num [unit_files-json] [답] [질문] — 사용자 역할: gap 의 답 USER_DECISION(사용자가 확인한 파일 목록을 scope_extension 으로)
  CONTRACT_FIXTURE_QUESTION="${4:-설정 위치 $1}" CONTRACT_FIXTURE_ANSWER="${3:-범위 밖 설정 파일}" CONTRACT_FIXTURE_SCOPE_EXTENSION="${2:+$(ext_of "$2")}" \
    contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl WORKER_GAP "$(gap .unit_id)#1"
}
sync_dec() { # unit-num — 오케스트레이터 역할: 그 gap key 를 resolved_gap_refs 로 가진 DEC 를 정본에 반영(대기 중 G1 제한 — 러너 없이 같은 수용 함수)
  contract_fixture_gap_dec "$TMP/repo" "DEC-9$1" "IMP-0$1" "$(gap .unit_id)#1" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "픽스처: gap DEC 수용 실패"
}
answer() { bind "$1"; sync_dec "$1"; }                           # 범위 확장 없는 답
answer_ext() { bind "$1" "$2"; sync_dec "$1"; }                  # 범위 확장을 요구하는 답(파일 목록 결속)
req_bound() { bind 02 "$1"; write_request "$@"; }                # 그 목록을 답에 결속한 뒤 요청을 쓴다(S3: 거부 사유가 결속 불일치가 아니라 그 사례의 것이 되게)
write_request() { # unit_files-json [gap_tag] [fingerprint]
  jq -n --arg tag "${2:-$(gap '.gaps[0].tag')}" --arg fp "${3:-$(gap .gap_impl_fingerprint)}" --argjson uf "$1" \
    '{version:2, gap_tag:$tag, gap_impl_fingerprint:$fp, unit_files:$uf}' > .agent-work/doc-gap-scope-extension.json
}
lib() { ( source "$LOADER" >/dev/null 2>&1; "$@" ); }

if smoke_case apply; then
# ===== S1: 정상 확장 =====
to_waiting_02 S1
grep -q 'doc-gap-scope-extension.json' .agent-work/run-state.json && grep -qF "$(gap .gap_impl_fingerprint)" .agent-work/run-state.json && grep -q 'scope_extension' .agent-work/run-state.json \
  || fail "S1: UNDECIDED 안내에 범위 확장 요청 형식·gap_impl_fingerprint·답의 scope_extension 이 없음: $(jq -r .detail .agent-work/run-state.json)"
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
C_IMPL="$(sha .agent-work/consensus-impl.json)"; D01="$(sha .agent-work/units/01-intake/done.json)"; K01="$(sha .agent-work/units/01-intake/contract/contract.json)"
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"   # S6: 후속 gap
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -30 "$TMP/run.log"; fail "S1: 확장 뒤 unit 02 → unit 03 gap 기대, 실제 rc $rc/$(reason)"; }
[ "$(seq_calls)" = "worker 02-drop|test-02|worker 03-tail" ] || fail "S1: 호출 순서 불일치(01 재호출·검증자 금지): $(seq_calls)"
no_reconsensus S1
grep -q 'DOC_GAP 범위 확장 적용됨' "$TMP/run.log" || fail "S1: 적용 로그가 없음"
cmp -s .agent-work/feature-scope.json .agent-work/feature-scope.lock.json && cmp -s .agent-work/implementation-units.json .agent-work/implementation-units.lock.json || fail "S1: 원본과 lock 이 다름"
jq -e '.files == ["cfg/build.conf","src/u01.txt","src/u02.txt","src/u03-extra.txt","src/u03.txt"] and .new_file_roots == []' .agent-work/feature-scope.lock.json >/dev/null || fail "S1: feature-scope 확장 불일치: $(jq -c . .agent-work/feature-scope.lock.json)"
jq -e '[.units[] | {id, f:.scope.files}] == [{id:"01-intake",f:["src/u01.txt"]},{id:"02-drop",f:["cfg/build.conf","src/u02.txt"]},{id:"03-tail",f:["src/u03-extra.txt","src/u03.txt"]}]
  and ([.units[].targeted_test] | length) == 3' .agent-work/implementation-units.lock.json >/dev/null || fail "S1: unit scope 확장 불일치: $(jq -c '[.units[] | {id, f:.scope.files}]' .agent-work/implementation-units.lock.json)"
( source "$LOADER" >/dev/null 2>&1; doc_gap_scope_extensions_json > "$TMP/s1-ext.json" && contract_project "$TMP/s1-proj" "$TMP/s1-ext.json" >/dev/null ) \
  && cmp -s "$TMP/s1-proj/feature-scope.json" .agent-work/feature-scope.json && cmp -s "$TMP/s1-proj/implementation-units.json" .agent-work/implementation-units.json \
  || fail "S1: 확장 결과가 정본 + 적용된 확장의 projection 과 바이트가 다름(워커 진입 대조가 lock 과 어긋난다)"
[ ! -f .agent-work/doc-gap-scope-extension.json ] && ls .agent-work/doc-gap-scope-extension.used.*.json >/dev/null 2>&1 || fail "S1: 요청 파일이 소비되지 않음"
[ "$(tail -1 cfg/build.conf)" = "worker 02-drop cfg" ] || fail "S1: gap unit 워커가 추가된 파일을 고치지 못함(범위 미적용)"
grep -q '^\[UNIT SCOPE\] .*"cfg/build.conf"' "$MOCK_STATE/prompt-02.txt" || fail "S1: gap unit 워커의 [UNIT SCOPE] 에 추가 파일이 없음"
grep -q 'kind=RESUME' "$MOCK_STATE/prompt-02.txt" || fail "S1: gap unit 워커 턴이 RESUME 이 아님"
[ -f src/u03-extra.txt ] || fail "S1: 뒤 unit 03 이 확장된 scope 를 받지 못함"
[ "$(sha .agent-work/consensus-impl.json)" = "$C_IMPL" ] && [ "$(sha .agent-work/units/01-intake/done.json)" = "$D01" ] && [ "$(sha .agent-work/units/01-intake/contract/contract.json)" = "$K01" ] \
  || fail "S1: consensus-impl.json·완료 unit 01 의 done/계약 기록이 바뀜"
jq -e '(.prior_scope_extensions | length) == 1 and .prior_scope_extensions[0].state == "APPLIED"
  and .prior_scope_extensions[0].added_files == ["cfg/build.conf","src/u03-extra.txt"]
  and .prior_scope_extensions[0].gap_tags == ["02-drop#1"]
  and .prior_scope_extensions[0].approved_frozen_hash == .manifests_hash
  and any(.prior_gaps[]; .tag == "02-drop#1")' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "S1: 후속 gap 체크포인트가 확장 기록을 승계하지 않음: $(jq -c '{prior_scope_extensions, manifests_hash}' .agent-work/doc-gap-resume.json)"
pass "S1: 정상 확장 — manifest 원본·lock = 정본 + 적용된 확장의 projection(경로 추가만), 요청 소비, 검증자·디자이너 0, [UNIT SCOPE] 전달, 완료 unit·PASS 기록 불변, 후속 gap 이 확장 기록 승계"

# ===== S6: 후속 gap 의 두 번째 확장(사슬) — 완료 unit 영향 확정을 부르지 않는다 =====
answer_ext 03 '{"03-tail":["src/u03-more.txt"]}'
write_request '{"03-tail":["src/u03-more.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "S6: 두 번째 확장 뒤 DONE 기대, 실제 rc $rc/$(reason)"; }
[ "$(seq_calls)" = "worker 03-tail|test-03|reviewer APPROVE|full-test|full-lint" ] || fail "S6: 호출 순서 불일치: $(seq_calls)"
no_reconsensus S6
grep -q 'UNIT_CONTRACT_IMPACT_REQUIRED' "$TMP/run.log" && fail "S6: gap 결정이 완료 unit 의 영향 확정을 요구함"
jq -e '.next_step == "RESOLVED" and .scope_extension.state == "APPLIED" and .scope_extension.base_frozen_hash == .prior_scope_extensions[0].approved_frozen_hash' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "S6: 확장 사슬 불일치: $(jq -c '{next_step, scope_extension, prior:[.prior_scope_extensions[].approved_frozen_hash]}' .agent-work/doc-gap-resume.json)"
jq -e '(.files | index("src/u03-more.txt")) != null and (.files | length) == 6 and (.files | unique | length) == 6' .agent-work/feature-scope.lock.json >/dev/null || fail "S6: 두 번째 확장 결과 불일치"
[ -f src/u03-more.txt ] && [ "$(sha .agent-work/units/01-intake/done.json)" = "$D01" ] || fail "S6: 두 번째 확장 파일 미생성 또는 unit 01 완료 기록 변경"
for f in request design implementation approach decisions; do [ ! -e ".agent-work/$f.md" ] || fail "S6: .agent-work/$f.md 가 생김"; done
pass "S6: 후속 gap 의 두 번째 확장이 앞 확장과 사슬로 이어져 DONE, 완료 unit 01·02 영향 확정 없음"

# ===== S2: 미승인 추가(manifest 손편집) =====
to_waiting_02 S2; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'
cp .agent-work/feature-scope.json "$TMP/s2-scope.json"; cp .agent-work/implementation-units.json "$TMP/s2-units.json"
jq '.files += ["cfg/build.conf"]' "$TMP/s2-scope.json" > .agent-work/feature-scope.json
jq '.units[1].scope.files += ["cfg/build.conf"]' "$TMP/s2-units.json" > .agent-work/implementation-units.json
write_request '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  || fail "S2: 손편집 + 요청 → INVALID(모델 0, 미기록) 기대, 실제 rc $rc/$(reason)"
mv .agent-work/doc-gap-scope-extension.json "$TMP/s2-req.json"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = SCOPE_MANIFEST_CHANGED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "S2: 손편집 manifest → 워커 진입 projection 대조의 SCOPE_MANIFEST_CHANGED(모델 0) 기대, 실제 rc $rc/$(reason) calls $(seq_calls)"; }
pass "S2: 손편집 manifest 위의 요청은 받지 않고(INVALID), 요청 없이도 워커 진입의 projection 대조가 SCOPE_MANIFEST_CHANGED 로 멈춘다(모델 0)"

# ===== S3: 허용 범위 밖 요청 =====
to_waiting_02 S3; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
bad_case() { # label request-writer...
  local label="$1"; shift
  "$@"
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] || { tail -15 "$TMP/run.log"; fail "S3($label): INVALID 기대, 실제 rc $rc/$(reason)"; }
  names_close "S3($label)"
  [ ! -s "$MOCK_LOG" ] || fail "S3($label): 모델이 호출됨: $(seq_calls)"
  [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] && [ "$(gap .next_step)" = WAITING_USER ] || fail "S3($label): manifest·체크포인트가 바뀜"
  [ -f .agent-work/doc-gap-scope-extension.json ] || fail "S3($label): 거부한 요청을 소비함"
}
bad_case completed-unit req_bound '{"01-intake":["cfg/build.conf"],"02-drop":["cfg/build.conf"]}'
grep -q '앞의 unit' .agent-work/run-state.json || fail "S3: 완료 unit 사유가 없음"
bad_case no-gap-unit req_bound '{"03-tail":["src/u03-extra.txt"]}'
bad_case harness-claude req_bound '{"02-drop":[".claude/hooks/x.sh"]}'
bad_case harness-workdir req_bound '{"02-drop":[".agent-work/x.md"]}'
bad_case harness-settings req_bound '{"02-drop":[".claude/settings.json"]}'
bad_case running-skill req_bound '{"02-drop":[".claude/skills/feature/scripts/x.sh"]}'
grep -q '실행 중인 스킬' .agent-work/run-state.json || fail "S3: 실행 중인 스킬 디렉터리 사유가 없음"
( source "$LOADER" >/dev/null 2>&1
  for p in .claude/hooks/pre.sh .claude/settings.json .claude/settings.local.json .claude/agents/feature-worker.md .claude/ALLOW_DELETE .codex/hooks.json .git/config .agent-work/x .claude/skills/feature/SKILL.md; do
    _doc_gap_ext_harness_path "$p" || { echo "게이트로 판정되지 않음: $p"; exit 1; }
  done
  for p in .claude/skills/other/SKILL.md .claude/commands/x.md .claude/hooksx/a src/u01.txt; do
    ! _doc_gap_ext_harness_path "$p" || { echo "게이트로 오판: $p"; exit 1; }
  done
  FEATURE_SKILL_DIR=/nonexistent-runner-copy/.claude/skills/feature FEATURE_ORIGIN_ROOT="$PROJECT_ROOT"
  ! _doc_gap_ext_harness_path .claude/skills/feature/scripts/x.sh || { echo "러너 사본인데 worktree 의 스킬 소스를 게이트로 판정"; exit 1; }
  _doc_gap_ext_harness_path .claude/hooks/pre.sh || { echo "러너 사본에서도 hooks 는 게이트여야 함"; exit 1; } ) > "$TMP/harness.out" 2>&1 \
  || fail "S3: 하네스 게이트 판정 불일치 — $(cat "$TMP/harness.out")"
bad_case already-in-scope req_bound '{"02-drop":["src/u02.txt"]}'
bad_case gitignored req_bound '{"02-drop":["ignored/x.txt"]}'
bad_case request-source req_bound '{"02-drop":["cfg/spec.md"]}'
grep -q '요구 출처(SRC-002).*합의가 무효' .agent-work/run-state.json || fail "S3: 요구 출처 사유가 없음"
bad_case directory req_bound '{"02-drop":["cfg"]}'
bad_case dotdot req_bound '{"02-drop":["../x.txt"]}'
bad_case glob req_bound '{"02-drop":["src/*.txt"]}'
bad_case unknown-unit req_bound '{"02-drop":["cfg/build.conf"],"99-none":["cfg/build.conf"]}'
bad_case fingerprint req_bound '{"02-drop":["cfg/build.conf"]}' "" deadbeef
bad_case gap-tag req_bound '{"02-drop":["cfg/build.conf"]}' "02-drop#9"
bad_case tab-path req_bound '{"02-drop":["cfg/a\tb.conf"]}'
grep -q '제어 문자' .agent-work/run-state.json || fail "S3: 탭이 든 경로의 제어 문자 사유가 없음"
bad_case ctrl-path req_bound '{"02-drop":["cfg/a\u0001b.conf"]}'
roots_req() { req_bound '{"02-drop":["cfg/build.conf"]}'; jq '.new_file_roots = ["cfg/"]' .agent-work/doc-gap-scope-extension.json > "$TMP/r.json" && mv "$TMP/r.json" .agent-work/doc-gap-scope-extension.json; }
bad_case roots-field roots_req
grep -q '알 수 없는 필드' .agent-work/run-state.json || fail "S3: new_file_roots 필드 사유가 없음"
v1_req() { req_bound '{"02-drop":["cfg/build.conf"]}'; jq '.version = 1' .agent-work/doc-gap-scope-extension.json > "$TMP/r.json" && mv "$TMP/r.json" .agent-work/doc-gap-scope-extension.json; }
bad_case version-1 v1_req
( source "$LOADER" >/dev/null 2>&1; TEST_CMD="./tools/check.sh --all"; LINT_CMD="echo x"; FAST_CHECK_CMD="tools/fast.sh --files"; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS="rules/ cfg/lint.yml"
  _doc_gap_ext_policy_path tools/check.sh && _doc_gap_ext_policy_path tools/fast.sh && _doc_gap_ext_policy_path rules/a.yml && _doc_gap_ext_policy_path cfg/lint.yml \
  && ! _doc_gap_ext_policy_path cfg/build.conf && ! _doc_gap_ext_policy_path rulesx/a.yml ) || fail "S3: 검사 정책 입력 판정 불일치"
pass "S3: 허용 범위 밖 요청 19종(제어 문자 경로·옛 요청 version 포함) → DOC_GAP_SCOPE_EXTENSION_INVALID(모델 0, manifest·체크포인트·요청 불변), 검사 정책 입력·하네스 게이트 판정"
smoke_case_done apply; fi

if smoke_case recovery; then
# ===== S4: 중복·중단 =====
to_waiting_02 S4; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"; REQ_SHA="$(sha .agent-work/doc-gap-scope-extension.json)"
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$REQ_SHA" || fail "S4a: journal 기록 실패"
[ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] || fail "S4a: journal 이 manifest 를 바꿈"
lib _doc_gap_ext_transform .agent-work/feature-scope.json '{"02-drop":["cfg/build.conf"]}' > "$TMP/s.json" && mv "$TMP/s.json" .agent-work/feature-scope.json
lib _doc_gap_ext_transform .agent-work/implementation-units.lock.json '{"02-drop":["cfg/build.conf"]}' > "$TMP/u.json" && mv "$TMP/u.json" .agent-work/implementation-units.lock.json
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "S4ab: 중단된 적용 이어 받기 뒤 DONE 기대, 실제 rc $rc/$(reason)"; }
no_reconsensus S4ab
for f in feature-scope.json feature-scope.lock.json; do jq -e '[.files[] | select(. == "cfg/build.conf")] | length == 1' ".agent-work/$f" >/dev/null || fail "S4ab: $f 에 중복 적용"; done
for f in implementation-units.json implementation-units.lock.json; do jq -e '[.units[1].scope.files[] | select(. == "cfg/build.conf")] | length == 1' ".agent-work/$f" >/dev/null || fail "S4ab: $f 에 중복 적용"; done
[ "$(gap .scope_extension.state)" = APPLIED ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] || fail "S4ab: APPLIED·소비가 아님"
pass "S4ab: journal 만 남은 중단·네 파일 중 둘만 바뀐 중단 → 나머지만 적용(중복 없음), 이어서 DONE"
to_waiting_02 S4c; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S4c: journal 실패"
jq '.files += ["cfg/other.conf"]' .agent-work/feature-scope.json > "$TMP/s.json" && mv "$TMP/s.json" .agent-work/feature-scope.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] || fail "S4c: 제3의 내용 → INVALID(모델 0, APPLYING 유지) 기대, 실제 rc $rc/$(reason)"
names_close S4c
pass "S4c: 적용 도중 manifest 가 적용 전·후 어느 쪽도 아닌 내용 → 이어 쓰지 않고 INVALID"
s4_applied() { # label — APPLIED + 같은 요청이 남은 중단 상태
  to_waiting_02 "$1"; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
  lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" && lib _doc_gap_ext_roll_forward || fail "$1: 적용 실패"
  APPLIED_M="$(manifests_sha)"
  [ "$(gap .scope_extension.state)" = APPLIED ] && [ -f .agent-work/doc-gap-scope-extension.json ] || fail "$1: 전제 실패"
}
s4_applied S4e; write_request '{"02-drop":["cfg/build.conf","src/u03.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$APPLIED_M" ] || fail "S4e: APPLIED 뒤 다른 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
names_close S4e
s4_applied S4f; bind 02 '{"02-drop":["cfg/build.conf"]}' '코드 안'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q '마지막 답' .agent-work/run-state.json || fail "S4f: 승인 뒤 새 답 → INVALID 기대, 실제 rc $rc/$(reason)"
names_close S4f
s4_applied S4d
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(manifests_sha)" = "$APPLIED_M" ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] \
  || { tail -20 "$TMP/run.log"; fail "S4d: APPLIED + 남은 같은 요청 → 소비만 하고 DONE 기대(재적용 없음), 실제 rc $rc/$(reason)"; }
pass "S4def: APPLIED 뒤 다른 요청·새 답 → INVALID, 같은 요청이 남은 중단 → 재적용 없이 소비하고 DONE"

# ===== S5: 추가 파일의 외부 변경 =====
reset_tree; touch "$MOCK_STATE/undecided-02" "$MOCK_STATE/foreign-on-test-01"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "S5: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
[ "$(tail -1 cfg/build.conf)" = foreign ] || fail "S5: 전제(기준선 뒤 외부 변경) 실패"
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  || { tail -15 "$TMP/run.log"; fail "S5: 외부 변경 → FOREIGN_CHANGE(모델 0, 미적용) 기대, 실제 rc $rc/$(reason)"; }
grep -q 'cfg/build.conf' .agent-work/run-state.json || fail "S5: 사유에 파일이 없음"
pass "S5: 범위에 더할 파일에 워커 기준선 뒤 외부 변경 → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(모델 0, manifest 불변)"

# ===== S7: 리뷰 DOC_GAP 체크포인트·이미 수리된 체크포인트 위의 요청 =====
reset_tree; printf 'DOCGAP' > "$MOCK_STATE/review-next"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || fail "S7: 전제(리뷰 DOC_GAP) 실패 — rc $rc/$(reason)"
CONTRACT_FIXTURE_QUESTION=q CONTRACT_FIXTURE_ANSWER=a contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl REVIEW_ISSUE R-01
contract_fixture_gap_dec "$TMP/repo" DEC-981 IMP-001 R-01
write_request '{"01-intake":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && grep -q 'unit 워커 gap' .agent-work/run-state.json || fail "S7: 리뷰 gap 위 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
to_waiting_02 S7b; answer 02
( source "$LOADER" >/dev/null 2>&1; doc_gap_accept ) || fail "S7b: 수리 실패"
write_request '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] || fail "S7b: 수리된(WORKER_PENDING) 체크포인트 위 요청 → INVALID 기대, 실제 rc $rc/$(reason)"
names_close S7b
pass "S7: 리뷰 DOC_GAP·이미 수리된 체크포인트 위의 범위 확장 요청 → INVALID(모델 0)"

# ===== S8: 원장 기존 줄이 바뀌면(append-only 위반) manifest 를 고치기 전에 멈춘다 =====
reset_tree
CONTRACT_FIXTURE_QUESTION='기존 결정' CONTRACT_FIXTURE_ANSWER='X' contract_fixture_decision "$TMP/repo" UD-001 impl   # gap 기록 전부터 원장에 있던 줄(러너가 ledger 에 기록)
touch "$MOCK_STATE/undecided-02"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .journal_lines)" = 1 ] || { tail -15 "$TMP/run.log"; fail "S8: 전제(기존 결정 1줄 위의 unit 02 gap) 실패 — rc $rc/$(reason)"; }
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
sed -i.bak '1s/"answer":"X"/"answer":"Y"/' .agent-work/decisions.jsonl && rm -f .agent-work/decisions.jsonl.bak
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DECISION_JOURNAL_TAMPERED ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  || { tail -15 "$TMP/run.log"; fail "S8: 원장 기존 줄 수정 + 요청 → manifest 불변·미기록 DECISION_JOURNAL_TAMPERED 기대, 실제 rc $rc/$(reason)"; }
pass "S8: 원장 기존 줄이 바뀐 상태의 범위 확장 요청 → manifest·lock 을 고치기 전에 DECISION_JOURNAL_TAMPERED(모델 0, scope_extension 미기록)"
smoke_case_done recovery; fi

if smoke_case binding; then
# ===== S9: 승인 결속·복구 검증 =====
# S9a: journal(APPLYING) 뒤 중단 중 정본이 바뀌면(DEC 수정) 이어 적용하지 않는다(새 승인 지문 발급 금지), 되돌리면 이어 적용
to_waiting_02 S9a; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9a: journal 실패"
BASE_M="$(manifests_sha)"; cp .agent-work/feature-contract.json "$TMP/s9a-contract.json"
contract_fixture_edit "$TMP/repo" '(.approach.decisions[] | select(.id == "DEC-902") | .contract) = "Changed while applying."' && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "S9a: 정본 변경 수용 실패"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q '계약 정본' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9a: APPLYING 중 정본 변경 → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
contract_fixture_write "$TMP/repo" "$TMP/s9a-contract.json" && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "S9a: 정본 되돌림 수용 실패"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(gap .scope_extension.state)" = APPLIED ] || { tail -20 "$TMP/run.log"; fail "S9a: 정본을 journal 때 내용으로 되돌린 뒤 이어 적용 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9a: APPLYING 중 정본 변경 → 이어 적용·승인 지문 발급 없이 INVALID, 되돌리면 기록된 지문으로 이어 적용"
# S9a2: 예상 승인 지문이 빠진(온전하지 않은) APPLYING 기록에는 지금 상태로 지문을 새로 만들지 않는다
to_waiting_02 S9a2; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9a2: journal 실패"
jq '.scope_extension.approved_frozen_hash = ""' .agent-work/doc-gap-resume.json > "$TMP/dgr.json" && mv "$TMP/dgr.json" .agent-work/doc-gap-resume.json
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && [ -z "$(gap .scope_extension.approved_frozen_hash)" ] && grep -q '예상 승인 지문' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9a2: 예상 승인 지문 없는 APPLYING → INVALID(모델 0, 지문 미발급, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
pass "S9a2: 예상 승인 지문이 빠진 APPLYING 기록 → 지문을 새로 만들지 않고 INVALID(manifest 불변)"

# S9b: 범위 확장의 근거가 되는 답 — 플레이스홀더 답 줄은 원장 진입에서 거부되고, 질문 불일치·scope_extension 없음·목록 불일치·같은 unit 중복은 사용자 결정이 아니다
to_waiting_02 S9b
journal_n=0; [ ! -f .agent-work/decisions.jsonl ] || journal_n="$(awk 'END { print NR }' .agent-work/decisions.jsonl)"
bind 02 '{"02-drop":["cfg/build.conf"]}' '<선택한 option>'
write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 3 ] && [ "$(reason)" = DECISION_JOURNAL_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap '.scope_extension // "none"')" = none ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q 'JOURNAL_PLACEHOLDER' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9b(placeholder): 플레이스홀더 답 → 원장 진입 거부(DECISION_JOURNAL_INVALID, 모델 0, 미적용) 기대, 실제 rc $rc/$(reason)"; }
awk -v n="$journal_n" 'NR <= n' .agent-work/decisions.jsonl > "$TMP/journal.fixed" && mv "$TMP/journal.fixed" .agent-work/decisions.jsonl   # 오케스트레이터가 자기 새 줄을 고친다
s9_bad() { # label 사유-문구
  local rc; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] || { tail -15 "$TMP/run.log"; fail "S9b($1): INVALID 기대, 실제 rc $rc/$(reason) calls $(seq_calls)"; }
  [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] && [ "$(gap .next_step)" = WAITING_USER ] && [ -f .agent-work/doc-gap-scope-extension.json ] \
    || fail "S9b($1): manifest·체크포인트·요청이 바뀜"
  grep -qF -- "$2" .agent-work/run-state.json || fail "S9b($1): 사유에 '$2' 가 없음: $(jq -r .detail .agent-work/run-state.json)"
}
bind 02 '{"02-drop":["cfg/build.conf"]}' '범위 밖 설정 파일' 'unrelated question'; sync_dec 02   # DEC 의 gap key 는 원장에 그 key 의 답이 있어야 수용된다
BASE_M="$(manifests_sha)"; s9_bad question '질문'
bind 02 ''; s9_bad no-list 'scope_extension 이 없음'
bind 02 '{"02-drop":["cfg/other.conf"]}'; s9_bad other-path '다름'
bind 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'; s9_bad extra-unit '다름'
CONTRACT_FIXTURE_QUESTION='설정 위치 02' CONTRACT_FIXTURE_ANSWER='범위 밖 설정 파일' CONTRACT_FIXTURE_SCOPE_EXTENSION='[{"unit":"02-drop","paths":["cfg/build.conf"]},{"unit":"02-drop","paths":["cfg/build.conf"]}]' \
  contract_fixture_decision "$TMP/repo" "$(contract_fixture_next_ud "$TMP/repo")" impl WORKER_GAP '02-drop#1'; s9_bad dup-unit '같은 unit'
bind 02 '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(gap .scope_extension.state)" = APPLIED ] || { tail -20 "$TMP/run.log"; fail "S9b: 마지막 답이 질문·목록과 맞으면 적용 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9b: 플레이스홀더 답 줄은 원장 진입 거부(DECISION_JOURNAL_INVALID), 질문 불일치·scope_extension 없음·목록 불일치(다른 경로·다른 unit)·같은 unit 중복 → INVALID(모델 0, 미기록), 마지막 답이 맞으면 적용"

# S9c: journal(APPLYING) 뒤 새 답(다른 승인 목록)을 붙이면 이어 적용하지 않는다
to_waiting_02 S9c; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9c: journal 실패"
BASE_M="$(manifests_sha)"
bind 02 '{"02-drop":["cfg/build.conf","src/u03.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && grep -q '마지막 답' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9c: APPLYING 뒤 새 답 → INVALID(manifest 불변) 기대, 실제 rc $rc/$(reason)"; }
pass "S9c: journal 뒤 승인 목록이 다른 새 답이 붙으면 이어 적용하지 않음(INVALID, manifest 불변)"

# S9d: 검사 명령의 따옴표·경로 표기와 무관하게 검사 정책 파일은 확장 대상이 아니다
( source "$LOADER" >/dev/null 2>&1; LINT_CMD=""; FAST_CHECK_CMD=""; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS=""
  root_p="$(cd "$PROJECT_ROOT" && pwd -P)"
  for cmd in 'bash "tools/check.sh"' "bash 'tools/check.sh' --all" 'bash "./tools/check.sh"' 'tools/check.sh;echo x' 'run --config=tools/check.sh' 'x && tools/check.sh' \
             "bash \"$PROJECT_ROOT/tools/check.sh\"" "bash $root_p/tools/check.sh" 'bash "$ROOT/tools/check.sh"' 'bash "${ROOT}/tools/check.sh"' 'bash "$(git rev-parse --show-toplevel)/tools/check.sh"' \
             'bash tools//check.sh' 'bash tools/./check.sh' 'bash tools/x/../check.sh' 'bash tools/check\.sh' '(tools/check.sh)' 'sh <tools/check.sh' '`tools/check.sh`'; do
    TEST_CMD="$cmd"; _doc_gap_ext_policy_path tools/check.sh || { echo "정책으로 판정되지 않음: $cmd"; exit 1; }
  done
  for cmd in 'bash src/tools/check.sh' 'bash tools/check.sh.bak' 'bash tools/check.shx' 'bash /elsewhere/tools/check.sh' 'echo tools-check.sh'; do
    TEST_CMD="$cmd"; ! _doc_gap_ext_policy_path tools/check.sh || { echo "정책으로 오판: $cmd"; exit 1; }
  done ) > "$TMP/policy.out" 2>&1 || fail "S9d: 검사 정책 입력 판정 불일치 — $(cat "$TMP/policy.out")"
to_waiting_02 S9d; answer_ext 02 '{"02-drop":["tools/check.sh"]}'; write_request '{"02-drop":["tools/check.sh"]}'
cp "$CFG" "$TMP/cfg.saved"
awk -v line="TEST_CMD='bash \"tools/check.sh\" --all'" '/^TEST_CMD=/ { print line; next } { print }' "$TMP/cfg.saved" > "$CFG"
BASE_M="$(manifests_sha)"
rc="$(run_runner)"; cp "$TMP/cfg.saved" "$CFG"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && grep -q '검사 정책 입력' .agent-work/run-state.json \
  || { tail -15 "$TMP/run.log"; fail "S9d: TEST_CMD='bash \"tools/check.sh\"' 의 스크립트 확장 → INVALID(검사 정책 입력) 기대, 실제 rc $rc/$(reason)"; }
pass "S9d: 따옴표·./·저장소 절대경로·\$변수/·\$(…)/·중복 슬래시·..·역슬래시 표기의 검사 스크립트도 정책 입력 — 확장 거부, 접미·다른 디렉터리는 오판 없음"

# S9e: 내용은 같고 실행 권한만 바뀐 외부 변경도 외부 변경이다
reset_tree; touch "$MOCK_STATE/undecided-02" "$MOCK_STATE/chmod-on-test-01"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ -x cfg/build.conf ] || { tail -20 "$TMP/run.log"; fail "S9e: 전제(기준선 뒤 chmod + unit 02 gap) 실패 — rc $rc/$(reason)"; }
answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q '100755' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9e: chmod 만 바뀐 파일 → FOREIGN_CHANGE(모델 0, 미적용, 사유에 mode) 기대, 실제 rc $rc/$(reason)"; }
pass "S9e: 내용이 같고 mode 만 바뀐 범위 밖 파일 → DOC_GAP_SCOPE_EXTENSION_FOREIGN_CHANGE(tree entry 의 mode·type·blob 비교)"

# S9f: 어느 unit 의 targeted_test argv 가 실행하는 스크립트도 검사 정책 입력이다 — 다른 unit 의 범위로도 가져오지 않는다
to_waiting_02 S9f
( source "$LOADER" >/dev/null 2>&1; TEST_CMD=""; LINT_CMD=""; FAST_CHECK_CMD=""; UNIT_CHECK_CMD=""; RISK_VERIFY_CMD=""; UNIT_CHECK_POLICY_PATHS=""
  _doc_gap_ext_policy_path tools/unit-check.sh && ! _doc_gap_ext_policy_path tools/other.sh ) || fail "S9f: targeted_test argv 가 실행하는 스크립트가 검사 정책 입력으로 판정되지 않음(또는 무관한 경로를 오판)"
answer_ext 02 '{"02-drop":["tools/unit-check.sh"]}'; write_request '{"02-drop":["tools/unit-check.sh"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q '검사 정책 입력' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; fail "S9f: unit 03 targeted_test 의 스크립트를 unit 02 범위로 확장 → INVALID(검사 정책 입력) 기대, 실제 rc $rc/$(reason)"; }
pass "S9f: unit targeted_test argv 가 실행하는 스크립트는 검사 정책 입력 — 어느 unit 의 범위로도 확장 거부(모델 0, manifest 불변)"

# S9g: 기록(APPLYING)·적용(APPLIED) 뒤 보호 정책이 바뀌면(UNIT_CHECK_POLICY_PATHS 에 그 파일을 선언) 이어 적용·요청 소비·수리를 하지 않는다
cp "$CFG" "$TMP/cfg.orig"
cfg_policy() { awk -v line="UNIT_CHECK_POLICY_PATHS=\"$1\"" '/^UNIT_CHECK_POLICY_PATHS=/ { print line; next } { print }' "$TMP/cfg.orig" > "$CFG"; }
to_waiting_02 S9g; answer_ext 02 '{"02-drop":["cfg/build.conf"]}'; write_request '{"02-drop":["cfg/build.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9g: journal 실패"
BASE_M="$(manifests_sha)"; cfg_policy cfg/build.conf
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q '보호 판정' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; cp "$TMP/cfg.orig" "$CFG"; fail "S9g: APPLYING 뒤 정책 선언 → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
cp "$TMP/cfg.orig" "$CFG"
lib _doc_gap_ext_roll_forward || fail "S9g: 적용 실패"
APPLIED_M="$(manifests_sha)"; [ "$(gap .scope_extension.state)" = APPLIED ] && [ -f .agent-work/doc-gap-scope-extension.json ] || fail "S9g: 전제(APPLIED + 요청 남음) 실패"
cfg_policy cfg/build.conf
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] && [ "$(manifests_sha)" = "$APPLIED_M" ] \
  && [ -f .agent-work/doc-gap-scope-extension.json ] || { tail -15 "$TMP/run.log"; cp "$TMP/cfg.orig" "$CFG"; fail "S9g: APPLIED 뒤 정책 선언 → 요청 소비·수리 없이 INVALID 기대, 실제 rc $rc/$(reason) step $(gap .next_step)"; }
cp "$TMP/cfg.orig" "$CFG"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ ! -f .agent-work/doc-gap-scope-extension.json ] || { tail -20 "$TMP/run.log"; fail "S9g: 설정을 되돌린 뒤 이어 받기 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9g: 기록·적용 뒤 추가 경로가 검사 정책 입력이 되면 이어 적용·요청 소비·수리 없이 INVALID, 설정을 되돌리면 이어서 DONE"

# S9h: 기록(APPLYING)·적용(APPLIED) 뒤 추가 경로가 gitignore 되면(.git/info/exclude) 이어 적용·요청 소비·수리를 하지 않는다
EXCL="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$EXCL")"; touch "$EXCL"; cp "$EXCL" "$TMP/exclude.orig"
to_waiting_02 S9h; answer_ext 02 '{"02-drop":["cfg/generated.conf"]}'; write_request '{"02-drop":["cfg/generated.conf"]}'
lib _doc_gap_ext_validate .agent-work/doc-gap-scope-extension.json && lib _doc_gap_ext_journal "$(sha .agent-work/doc-gap-scope-extension.json)" || fail "S9h: journal 실패"
BASE_M="$(manifests_sha)"; printf 'cfg/generated.conf\n' >> "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .scope_extension.state)" = APPLYING ] && [ "$(manifests_sha)" = "$BASE_M" ] \
  && grep -q 'gitignore' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; cp "$TMP/exclude.orig" "$EXCL"; fail "S9h: APPLYING 뒤 gitignore → INVALID(모델 0, APPLYING 유지, manifest 불변) 기대, 실제 rc $rc/$(reason) state $(gap .scope_extension.state)"; }
cp "$TMP/exclude.orig" "$EXCL"
lib _doc_gap_ext_roll_forward || fail "S9h: 적용 실패"
APPLIED_M="$(manifests_sha)"; printf 'cfg/generated.conf\n' >> "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap .next_step)" = WAITING_USER ] && [ "$(manifests_sha)" = "$APPLIED_M" ] \
  && [ -f .agent-work/doc-gap-scope-extension.json ] || { tail -15 "$TMP/run.log"; cp "$TMP/exclude.orig" "$EXCL"; fail "S9h: APPLIED 뒤 gitignore → 요청 소비·수리 없이 INVALID 기대, 실제 rc $rc/$(reason) step $(gap .next_step)"; }
cp "$TMP/exclude.orig" "$EXCL"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -20 "$TMP/run.log"; fail "S9h: exclude 를 되돌린 뒤 이어 받기 → DONE 기대, 실제 rc $rc/$(reason)"; }
pass "S9h: 기록·적용 뒤 추가 경로가 gitignore 되면 이어 적용·요청 소비·수리 없이 INVALID, 되돌리면 이어서 DONE"

# S9i: git 경로 검사(check-ignore)가 실패하면(심볼릭 링크 아래 경로 — exit 128) 무시되지 않은 경로로 넘기지 않고 멈춘다
reset_tree; ln -s cfg lnk; touch "$MOCK_STATE/undecided-02"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -15 "$TMP/run.log"; rm -f lnk; fail "S9i: 전제(unit 02 gap) 실패 — rc $rc/$(reason)"; }
( source "$LOADER" >/dev/null 2>&1; ! _doc_gap_ext_protected_why lnk/build.conf >/dev/null 2>&1 ) || { rm -f lnk; fail "S9i: 심볼릭 링크 아래 경로의 check-ignore 실패가 판정 실패로 돌아오지 않음"; }
answer_ext 02 '{"02-drop":["lnk/build.conf"]}'; write_request '{"02-drop":["lnk/build.conf"]}'
BASE_M="$(manifests_sha)"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ ! -s "$MOCK_LOG" ] && [ "$(manifests_sha)" = "$BASE_M" ] && [ "$(gap '.scope_extension // "none"')" = none ] \
  && grep -q 'check-ignore' .agent-work/run-state.json || { tail -15 "$TMP/run.log"; rm -f lnk; fail "S9i: check-ignore 실패 → ENV_ERROR(모델 0, 미적용) 기대, 실제 rc $rc/$(status)/$(reason)"; }
rm -f lnk
pass "S9i: check-ignore 가 0/1 이 아닌 종료(심볼릭 링크 아래 경로)면 판정 실패로 멈춤(ENV_ERROR, 모델 0, manifest·체크포인트 불변)"
smoke_case_done binding; fi

if smoke_case restart; then
# ===== S10(goal 71 R25): 적용된 확장 뒤 명시 재시작(체크포인트 archive) — 확장 경로가 빠진 projection 은 lock 과 어긋나 멈추고, 사유가 빠진 승인 경로를 이름으로 보인다 =====
to_waiting_02 S10
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
S10_M="$(manifests_sha)"
mkdir -p .agent-work/archive/s10-restart && mv .agent-work/doc-gap-resume.json .agent-work/archive/s10-restart/   # 사용자 승인 뒤의 명시 재시작
rc="$(run_runner)"
[ "$(reason)" = CHECKPOINT_MISSING ] || { tail -20 "$TMP/run.log"; fail "S10: 적용된 확장의 근거가 사라진 체크포인트 이동을 CHECKPOINT_MISSING 으로 멈추지 않음 (rc $rc/$(reason))"; }
[ "$rc" -eq 2 ] && grep -q '02-drop:cfg/build.conf' "$TMP/run.log" && grep -q '03-tail:src/u03-extra.txt' "$TMP/run.log" \
  && [ "$(manifests_sha)" = "$S10_M" ] && [ "$(calls worker)" = 0 ] || { tail -20 "$TMP/run.log"; fail "S10: 멈춤 사유가 빠진 승인 확장 경로를 보이지 않거나 manifest·워커가 바뀜"; }
pass "S10(R25·AC-05): 확장 적용 뒤 체크포인트 archive → CHECKPOINT_MISSING(manifest 불변, 워커 0, 최초 실행으로 보지 않음), 사유가 빠진 승인 경로(unit:path)를 보임"

# ===== S10b(feature_007 3차 리뷰 P1-2): 같은 상태에서 파일을 옮기지 않고 공식 명령(--supersede-doc-gap <대상>)으로 닫는다 → 다음 질문 뒤에도 적용된 확장의 근거가 남는다 =====
to_waiting_02 S10b
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10b: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
S10B_M="$(manifests_sha)"; S10B_DONE="$(sha .agent-work/units/02-drop/done.json)"
bash "$RUN" --contract-impact > "$TMP/impact.log" 2>&1
target="$(sed -n 's/^.*--supersede-doc-gap \([^ ]*\)$/\1/p' "$TMP/impact.log" | tail -1)"
[ -n "$target" ] || { tail -20 "$TMP/impact.log"; fail "S10b: --contract-impact 가 닫을 체크포인트 대상을 보이지 않음"; }
contract_fixture_approved_run "$RUN" --supersede-doc-gap "$target" > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10b: 공식 명령으로 체크포인트를 닫지 못함"; }
touch "$MOCK_STATE/undecided-03"   # 재합의 뒤 unit 03 워커가 다시 gap 을 낸다(새 질문)
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] && [ "$(gap .next_step)" = WAITING_USER ] \
  || { tail -20 "$TMP/run.log"; fail "S10b: 닫은 뒤 다음 질문으로 가지 않음 (rc $rc/$(reason))"; }
gap '[(.prior_scope_extensions // [])[] | .unit_files["02-drop"][]?] | index("cfg/build.conf") != null' | grep -qx true \
  || fail "S10b: 새 질문 기록이 적용된 범위 확장(02-drop:cfg/build.conf)의 근거를 승계하지 않음: $(gap '.prior_scope_extensions // []' | tr -d '\n')"
[ "$(gap '.prior_gaps // [] | length')" = 0 ] || fail "S10b: 닫은 질문이 새 체크포인트에서 다시 살아남"
rc="$(run_runner)"; [ "$(reason)" != CHECKPOINT_MISSING ] || { tail -20 "$TMP/run.log"; fail "S10b: 러너 자신이 남긴 기록을 CHECKPOINT_MISSING 으로 멈춤"; }
answer 03
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(sha .agent-work/units/02-drop/done.json)" = "$S10B_DONE" ] && jq -e '.files | index("cfg/build.conf")' .agent-work/feature-scope.lock.json >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "S10b: 새 질문에 답한 뒤 DONE·U02 완료 기록·확장 경로가 유지되지 않음 (rc $rc/$(reason))"; }
pass "S10b(P1-2): 공식 --supersede-doc-gap 으로 닫은 뒤 새 질문 → 적용된 확장의 근거를 승계(옛 질문은 다시 살리지 않음), 답한 뒤 DONE·U02 완료 기록·확장 경로 유지"

# ===== S10c(feature_007 4차 P1-1): 공식 명령으로 닫은 직후 unit 03 전용 IMP 에 파일을 더하는 계약 변경을 승인(lock 재확정) → 새 질문의 답이 거부되지 않고 DONE =====
#   승인된 재확정의 manifest 지문 연결(applied/<id>/manifests-rebase.json)이 앞 확장의 승인 지문과 새 체크포인트의 지문을 잇는다. 연결 기록을 바꾸면(대조군) 계속 막힌다
to_waiting_02 S10c
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10c: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
S10C_DONE="$(sha .agent-work/units/02-drop/done.json)"
bash "$RUN" --contract-impact > "$TMP/impact.log" 2>&1
target="$(sed -n 's/^.*--supersede-doc-gap \([^ ]*\)$/\1/p' "$TMP/impact.log" | tail -1)"
contract_fixture_approved_run "$RUN" --supersede-doc-gap "$target" > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10c: 공식 명령으로 닫지 못함"; }
contract_fixture_edit "$TMP/repo" '(.implementation.points[] | select(.id == "IMP-003") | .changes) += [{kind:"EXACT_FILE", path:"src/u03-new.txt", purpose:"Add the tail helper."}]' || fail "S10c: 초안 쓰기 실패"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || { tail -20 "$TMP/run.log"; fail "S10c: unit 03 범위 변경이 승인 계획으로 멈추지 않음 ($rc/$(reason))"; }
s10c_plan="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
jq -e 'any(.actions[]; .action == "RELOCK_PROJECTION") and (.effects.units_kept | index("02-drop"))' "$s10c_plan" >/dev/null || fail "S10c 전제: 계획이 lock 재확정 + unit 02 유지가 아님: $(jq -c '{actions, kept:.effects.units_kept}' "$s10c_plan")"
s10c_id="$(jq -r .plan_id "$s10c_plan")"
contract_fixture_approved_run "$RUN" --contract-change-apply "$s10c_id" > "$TMP/apply.log" 2>&1 || { tail -10 "$TMP/apply.log"; fail "S10c: 승인 적용 실패"; }
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] && [ "$(gap .next_step)" = WAITING_USER ] \
  || { tail -20 "$TMP/run.log"; fail "S10c: 재확정 뒤 새 질문으로 가지 않음 ($rc/$(reason))"; }
rb=".agent-work/contract-change/applied/$s10c_id/manifests-rebase.json"
jq -e --arg m "$(gap .manifests_hash)" '.before != null and .after == $m' "$rb" >/dev/null || fail "S10c: 재확정 기록이 새 체크포인트의 manifest 지문으로 채워지지 않음: $(cat "$rb")"
# 두 번째 승인 재확정(연달아): 대기 중인 새 질문을 공식 명령으로 닫고(gap 밖 범위 변경은 대기 중 수용 검사가 거부한다) unit 03 범위를 한 번 더 바꾼다 → 적용 뒤 워커 진입·새 질문
bash "$RUN" --contract-impact > "$TMP/impact.log" 2>&1
target="$(sed -n 's/^.*--supersede-doc-gap \([^ ]*\)$/\1/p' "$TMP/impact.log" | tail -1)"
contract_fixture_approved_run "$RUN" --supersede-doc-gap "$target" > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10c: 두 번째 닫기 실패"; }
contract_fixture_edit "$TMP/repo" '(.implementation.points[] | select(.id == "IMP-003") | .changes) += [{kind:"EXACT_FILE", path:"src/u03-new2.txt", purpose:"Add the second tail helper."}]' || fail "S10c: 두 번째 초안 쓰기 실패"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || { tail -20 "$TMP/run.log"; fail "S10c: 두 번째 범위 변경이 승인 계획으로 멈추지 않음 ($rc/$(reason))"; }
s10c_plan2="$(ls -t .agent-work/contract-change/plans/*.json | head -1)"
jq -e 'any(.actions[]; .action == "RELOCK_PROJECTION")' "$s10c_plan2" >/dev/null || fail "S10c: 두 번째 계획이 lock 재확정이 아님: $(jq -c .actions "$s10c_plan2")"
s10c_id2="$(jq -r .plan_id "$s10c_plan2")"
contract_fixture_approved_run "$RUN" --contract-change-apply "$s10c_id2" > "$TMP/apply.log" 2>&1 || { tail -10 "$TMP/apply.log"; fail "S10c: 두 번째 승인 적용 실패"; }
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] && [ "$(gap .next_step)" = WAITING_USER ] \
  || { tail -20 "$TMP/run.log"; fail "S10c: 두 번째 재확정 뒤 새 질문으로 가지 않음 ($rc/$(reason))"; }
rb2=".agent-work/contract-change/applied/$s10c_id2/manifests-rebase.json"
jq -e --arg m "$(gap .manifests_hash)" --slurpfile r1 "$rb" '.before == $r1[0].after and .after == $m' "$rb2" >/dev/null || fail "S10c: 두 재확정 기록이 이어지지 않음: $(cat "$rb" "$rb2" | tr -d '\n')"
# 새 질문의 답이 또 범위 확장을 요구한다(재확정 두 번을 건너 앞 확장의 승인 지문과 이어져야 적용된다)
answer_ext 03 '{"03-tail":["src/u03-more.txt"]}'; write_request '{"03-tail":["src/u03-more.txt"]}'
s10c_ctl() { # 이름 — 대조군: 승인 증거가 없으면 확장도 답의 수리도 되지 않는다(manifest 불변)
  local m; m="$(manifests_sha)"; rc="$(run_runner)"
  [ "$rc" -eq 2 ] && [ "$(status)" != DONE ] && [ "$(manifests_sha)" = "$m" ] || { tail -20 "$TMP/run.log"; fail "S10c(대조군 $1): 승인 증거 없이 확장·수리가 진행됨 ($rc/$(reason))"; }
}
cp "$rb" "$TMP/rb.keep"; jq '.after = "0000"' "$TMP/rb.keep" > "$rb"; s10c_ctl "연결 기록 위조"; cp "$TMP/rb.keep" "$rb"
cp .agent-work/contract-change/applied.jsonl "$TMP/applied.keep"; grep -v "$s10c_id" "$TMP/applied.keep" > .agent-work/contract-change/applied.jsonl; s10c_ctl "적용 완료 기록 없음"; cp "$TMP/applied.keep" .agent-work/contract-change/applied.jsonl
mv "$rb" "$TMP/rb.moved"; s10c_ctl "연결 기록 파일 없음"; mv "$TMP/rb.moved" "$rb"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(sha .agent-work/units/02-drop/done.json)" = "$S10C_DONE" ] \
  && jq -e '(.files | index("cfg/build.conf")) and (.files | index("src/u03-extra.txt")) and (.files | index("src/u03-new.txt")) and (.files | index("src/u03-new2.txt")) and (.files | index("src/u03-more.txt"))' .agent-work/feature-scope.lock.json >/dev/null \
  && [ -f "$rb" ] && [ -f "$rb2" ] || { tail -20 "$TMP/run.log"; fail "S10c: 연달아 승인한 재확정 뒤 확장이 붙은 답이 DONE·U02 완료 기록·확장 파일·승인 증거를 유지하지 않음 ($rc/$(reason))"; }
rm -f src/u03-new.txt src/u03-new2.txt src/u03-more.txt
pass "S10c(4차 P1-1): 닫은 직후 unit 03 범위를 연달아 두 번 승인으로 재확정 → 새 질문의 확장 답이 두 재확정 기록을 건너 이어져 DONE(U02 완료 기록·확장 경로·재확정 기록 유지). 연결 기록 위조·적용 완료 기록 없음·기록 파일 없음은 거부"
smoke_case_done restart; fi

if smoke_case restart-late; then
# ===== S10d(feature_007 4차 P2-1): 적용된 확장이 있는 대기 중 source 변경 → DOC_GAP_SOURCE_CHANGED 안내의 '변경 유지' 명령을 그대로 따르면 CHECKPOINT_MISSING 없이 진행 =====
to_waiting_02 S10d
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10d: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
echo "kept user edit" >> src/u01.txt
answer 03
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SOURCE_CHANGED ] || { tail -20 "$TMP/run.log"; fail "S10d: 대기 중 source 변경이 DOC_GAP_SOURCE_CHANGED 가 아님 ($rc/$(reason))"; }
keep_cmd="$(jq -r .detail .agent-work/run-state.json | grep -o -- '--supersede-doc-gap [^ ]*' | head -1)"
[ -n "$keep_cmd" ] && ! jq -r .detail .agent-work/run-state.json | grep -q 'doc-gap-resume.json 을 치우' || fail "S10d: 변경 유지 안내가 대상이 붙은 공식 닫기 명령이 아니다: $(jq -r .detail .agent-work/run-state.json | cut -c1-300)"
rc=0; bash "$RUN" $keep_cmd > "$TMP/sup-unapproved.log" 2>&1 || rc=$?
[ "$rc" -eq 2 ] && grep -q 'CONTRACT_CHANGE_APPROVAL_REQUIRED' "$TMP/sup-unapproved.log" &&
  [ "$(gap .next_step)" = WAITING_USER ] || fail "S10d: 승인 없이 체크포인트를 닫았다"
contract_fixture_approved_run "$RUN" $keep_cmd > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10d: 안내된 닫기 명령이 실패함"; }
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(seq_calls)" = 'validator|worker 03-tail|test-03|reviewer APPROVE|full-test|full-lint' ] && [ "$(tail -1 src/u01.txt)" = "kept user edit" ] && jq -e '.files | index("cfg/build.conf")' .agent-work/feature-scope.lock.json >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "S10d: 안내대로 닫았는데 다음 실행이 impl 재합의 → unit 03 재실행 → 리뷰 → DONE 으로 가지 않거나 변경·확장 경로가 사라짐 ($rc/$(reason) / $(seq_calls))"; }
git checkout -q -- src/u01.txt
pass "S10d(4차 P2-1): 확장이 있는 대기 중 source 변경 — 안내된 공식 닫기 명령을 그대로 따르면 impl 재합의 → unit 03 → 리뷰 → DONE(변경·확장 경로 유지, CHECKPOINT_MISSING 없음)"

# ===== S10e(feature_007 5차 P1-2): 한 승인에 든 확장(완료 unit 02 + 아직 시작 전 unit 03)이 있는 상태에서 unit 03 의 id 를 바꾸는 변경 → 수용 전에 BLOCKED =====
#   id 가 바뀐 unit 의 확장은 다음 gap 기록에서 승계되지 않고, 같은 승인에 든 unit 02 확장까지 함께 탈락한다. 차단 시 정본·체크포인트·lock·U02 완료 기록 불변
to_waiting_02 S10e
# 완료 unit 이 외부 파일을 바꾸도록 요구한 REQUIRED DEC 는 최신 WORKER_GAP 답에 결속한다. IMP 의 changes 는 손대지 않는다.
bind 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
contract_fixture_edit "$TMP/repo" '.approach.decisions += [{id:"DEC-902",implementation_refs:["IMP-002"],mode:"REQUIRED",category:"USER_OR_CONVENTION",
  contract:"Write the agreed setting to cfg/build.conf.",basis_refs:[],evidence:[],resolved_gap_refs:["02-drop#1"],
  change_refs:[{implementation_ref:"IMP-002",path:"cfg/build.conf"}]}]' \
  && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "S10e: 승인 경로를 참조한 REQUIRED DEC 수용 실패"
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10e: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
bash "$RUN" --contract-impact > "$TMP/impact.log" 2>&1
target="$(sed -n 's/^.*--supersede-doc-gap \([^ ]*\)$/\1/p' "$TMP/impact.log" | tail -1)"
contract_fixture_approved_run "$RUN" --supersede-doc-gap "$target" > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10e: 공식 명령으로 닫지 못함"; }
s10e_state() { printf '%s|%s|%s|%s\n' "$(sha .agent-work/feature-contract.json)" "$(sha .agent-work/doc-gap-resume.json)" "$(manifests_sha)" "$(sha .agent-work/units/02-drop/done.json)"; }
S10E_BEFORE="$(s10e_state)"
S10E_DONE="$(sha .agent-work/units/02-drop/done.json)"
S10E_CONTRACT="$(sha .agent-work/units/02-drop/contract/contract.json)"
S10E_IMP="$(jq -ce '.implementation.points[] | select(.id == "IMP-002" and ([.changes[].path]|index("cfg/build.conf")|not))' .agent-work/feature-contract.json)" \
  || fail "S10e: IMP-002 전제(승인 경로가 IMP changes 에 없음) 실패"
s10e_try() { # 이름 jq-식
  contract_fixture_edit "$TMP/repo" "$2" || fail "S10e $1: 초안 쓰기 실패"
  rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_BLOCKED ] || { tail -20 "$TMP/run.log"; fail "S10e $1: 확장이 걸린 unit id 변경이 차단되지 않음 ($rc/$(reason))"; }
  jq -e 'any(.blocked[]; .code == "SCOPE_EXTENSION_UNATTRIBUTED" and (.detail | contains("03-tail:src/u03-extra.txt")))' "$(ls -t .agent-work/contract-change/plans/*.json | head -1)" >/dev/null \
    || fail "S10e $1: 차단 사유가 SCOPE_EXTENSION_UNATTRIBUTED(03-tail:src/u03-extra.txt)가 아님"
  [ "$(s10e_state)" = "$S10E_BEFORE" ] || fail "S10e $1: 차단인데 정본·체크포인트·lock·U02 완료 기록이 바뀌었다"
  bash "$RUN" --contract-change-hold > "$TMP/hold.log" 2>&1 || { tail -5 "$TMP/hold.log"; fail "S10e $1: 후보 보관 실패"; }
}
s10e_try "id 변경" '.units |= map(if .id == "03-tail" then .id = "03-final" else . end)'
s10e_try "id 변경 + 새 IMP 에 확장 경로 명시" '.units |= map(if .id == "03-tail" then .id = "03-final" else . end)
  | (.implementation.points[] | select(.id == "IMP-003") | .changes) += [{kind:"EXACT_FILE", path:"src/u03-extra.txt", purpose:"Keep the approved tail file."}]'
# 대조군: id 를 유지하고 파일만 더하면 차단 없이 승인 계획(lock 재확정)
contract_fixture_edit "$TMP/repo" '(.implementation.points[] | select(.id == "IMP-003") | .changes) += [{kind:"EXACT_FILE", path:"src/u03-new.txt", purpose:"Add the tail helper."}]' || fail "S10e: 대조군 초안 쓰기 실패"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || { tail -20 "$TMP/run.log"; fail "S10e 대조군: id 유지 변경이 승인 계획이 아님 ($rc/$(reason))"; }
# 같은 승인으로 lock 을 보관한 뒤, 워커가 새 lock 을 만들기 전에 다시 바꾸는 경우
s10e_id="$(jq -r .plan_id "$(ls -t .agent-work/contract-change/plans/*.json | head -1)")"
contract_fixture_approved_run "$RUN" --contract-change-apply "$s10e_id" > "$TMP/apply.log" 2>&1 || { tail -10 "$TMP/apply.log"; fail "S10e: 대조군 적용 실패"; }
[ ! -f .agent-work/implementation-units.lock.json ] && [ ! -f .agent-work/feature-scope.lock.json ] || fail "S10e: 두 lock 이 보관되지 않음"
S10E_BEFORE="$(s10e_state)"
s10e_try "lock 보관 직후 id 변경" '.units |= map(if .id == "03-tail" then .id = "03-final" else . end)'
[ ! -s "$MOCK_LOG" ] || fail "S10e: 수용 전 차단에서 모델 호출 발생"
# 디자이너 경로: 같은 lock 보관 창의 재합의 candidate 가 unit 03 id 를 바꾸면 수용 함수 전에 거부하고 초안으로 넘기지 않는다
: > "$MOCK_STATE/block"; printf '.units |= map(if .id == "03-tail" then .id = "03-final" else . end)\n' > "$MOCK_STATE/designer.jq"
rc="$(run_runner)"
rej="$(ls -t .agent-work/reviews/designer-candidate-*.rejection.json 2>/dev/null | head -1)"
[ "$rc" -eq 2 ] && grep -q 'DESIGNER_CANDIDATE_REJECTED' "$TMP/run.log" && [ "$(seq_calls)" = 'validator|editor' ] && [ -n "$rej" ] \
  && jq -e 'any(.diagnostics[]; .rule == "SCOPE_EXTENSION_UNATTRIBUTED" and (.message | contains("03-tail:src/u03-extra.txt")))' "$rej" >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "S10e 디자이너: 확장이 걸린 unit id 를 바꾼 candidate 가 SCOPE_EXTENSION_UNATTRIBUTED 로 거부되지 않음 ($rc/$(seq_calls))"; }
[ "$(s10e_state)" = "$S10E_BEFORE" ] && [ ! -e .agent-work/contract-draft.toon ] || fail "S10e 디자이너: 거부인데 정본·체크포인트·U02 완료 기록이 바뀌었거나 초안이 생겼다"
# 받은 프롬프트의 실제 확정 답 블록과 예외를 검사한다. 이미 승인된 change_ref만 빠진 IMP 경로로 오판하지 않는다.
for role in validator editor; do
  s10e_prompt="$MOCK_STATE/$role-prompt.txt"
  grep -Fq 'Approved WORKER_GAP scope extensions (schema_version 2)' "$s10e_prompt" \
    && grep -Fq '`resolved_gap_refs` key to the latest `USER_DECISION`' "$s10e_prompt" \
    || fail "S10e: $role 프롬프트에 최신·같은 gap 과 unit 의 change_refs 예외가 없다"
  jq -Res 'split("\n") | [ .[] | fromjson? | objects
    | select(.type=="USER_DECISION" and .link=={kind:"WORKER_GAP",key:"02-drop#1"}) ] | last
    | any(.scope_extension[]; .unit=="02-drop" and .paths==["cfg/build.conf"])' "$s10e_prompt" >/dev/null \
    || fail "S10e: $role 프롬프트에 실제 승인된 gap·unit·경로가 없다"
done
printf '.\n' > "$MOCK_STATE/designer.jq"
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] && \
  jq -e 'any(.prior_scope_extensions[]?; (.unit_files["02-drop"] | index("cfg/build.conf")) and (.unit_files["03-tail"] | index("src/u03-extra.txt")))' .agent-work/doc-gap-resume.json >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "S10e: 변경 보관 뒤 다음 질문에서 공동 승인 근거가 사라짐"; }
[ "$(sha .agent-work/units/02-drop/done.json)" = "$S10E_DONE" ] \
  && [ "$(sha .agent-work/units/02-drop/contract/contract.json)" = "$S10E_CONTRACT" ] \
  && [ "$(jq -c '.implementation.points[] | select(.id == "IMP-002")' .agent-work/feature-contract.json)" = "$S10E_IMP" ] \
  || fail "S10e: impl 재합의가 승인된 경로의 IMP·완료 체크포인트·closure 를 바꿨다"
rm -f "$MOCK_STATE/designer.jq"
pass "S10e: lock 보관 전후 모두 확장이 걸린 unit ID 변경을 초안·디자이너 경로에서 차단하고 다음 질문에 두 unit 의 공동 승인을 유지"

# ===== S10f(feature_007 5차 P2-1): 승인 적용이 COMMITTED 에 도달한 뒤 재확정 기록(manifests-rebase.json)을 쓰다 중단돼 0바이트가 남음 =====
#   다음 실행의 복구가 트랜잭션에 고정한 적용 전 지문으로 기록을 다시 쓰고, 새 질문의 확장 답이 DONE 까지 간다. 확정할 수 없는 깨진 기록은 워커 진입·답 수리 전에 멈춘다
to_waiting_02 S10f
answer_ext 02 '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
write_request '{"02-drop":["cfg/build.conf"],"03-tail":["src/u03-extra.txt"]}'
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(gap .unit_id)" = 03-tail ] || { tail -20 "$TMP/run.log"; fail "S10f: 전제(확장 적용 뒤 unit 03 gap) 실패 — rc $rc/$(reason)"; }
bash "$RUN" --contract-impact > "$TMP/impact.log" 2>&1
target="$(sed -n 's/^.*--supersede-doc-gap \([^ ]*\)$/\1/p' "$TMP/impact.log" | tail -1)"
contract_fixture_approved_run "$RUN" --supersede-doc-gap "$target" > "$TMP/sup.log" 2>&1 && [ "$(gap .next_step)" = SUPERSEDED ] || { tail -10 "$TMP/sup.log"; fail "S10f: 공식 명령으로 닫지 못함"; }
contract_fixture_edit "$TMP/repo" '(.implementation.points[] | select(.id == "IMP-003") | .changes) += [{kind:"EXACT_FILE", path:"src/u03-new.txt", purpose:"Add the tail helper."}]' || fail "S10f: 초안 쓰기 실패"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_APPROVAL_REQUIRED ] || { tail -20 "$TMP/run.log"; fail "S10f: 승인 계획으로 멈추지 않음 ($rc/$(reason))"; }
s10f_id="$(jq -r .plan_id "$(ls -t .agent-work/contract-change/plans/*.json | head -1)")"
FEATURE_CONTRACT_CHANGE_FAULT=after-commit contract_fixture_approved_run "$RUN" --contract-change-apply "$s10f_id" > "$TMP/apply.log" 2>&1; rc=$?
[ "$rc" -eq 97 ] && [ "$(jq -r .phase .agent-work/contract-change/txn.json)" = COMMITTED ] || { tail -10 "$TMP/apply.log"; fail "S10f: COMMITTED 직후 중단 전제 실패($rc)"; }
s10f_before="$(jq -r '.manifests_before // ""' .agent-work/contract-change/txn.json)"; [ -n "$s10f_before" ] || fail "S10f: 트랜잭션에 적용 전 manifest 지문이 고정되지 않음"
rb=".agent-work/contract-change/applied/$s10f_id/manifests-rebase.json"
# 완료 불변조건: 적용이 끝나기 전 재확정 기록의 근거는 트랜잭션뿐이다 — 형식만 맞는 기록(적용 전 지문 위조·after 채움)·다른 계획 ID·두 객체·뒤에 붙은 쓰레기·없음은
#   믿지 않고 고정한 값으로 맞춘 뒤 마친다. 같은 중단 지점 사본에서 각각 G0 만 돈다(보관 명령 — 후보가 없어 G0 뒤에는 아무것도 바꾸지 않는다)
cp -Rp .agent-work "$TMP/s10f.aw"
s10f_want="$(jq -ncS --arg id "$s10f_id" --arg b "$s10f_before" '{plan_id:$id, before:$b, after:null}')"
for s10f_case in before after plan two garbage missing; do
  rm -rf .agent-work && cp -Rp "$TMP/s10f.aw" .agent-work && mkdir -p "$(dirname "$rb")"
  case "$s10f_case" in
    before) jq -n --arg id "$s10f_id" --arg b "$(printf '%064d' 0)" '{plan_id:$id, before:$b, after:null}' > "$rb";;
    after) jq -n --arg id "$s10f_id" --arg b "$s10f_before" --arg a "$(printf '%064d' 1)" '{plan_id:$id, before:$b, after:$a}' > "$rb";;
    plan) jq -n --arg b "$s10f_before" '{plan_id:"other", before:$b, after:null}' > "$rb";;
    two) { printf '%s\n' "$s10f_want"; printf '%s\n' "$s10f_want"; } > "$rb";;
    garbage) { printf '%s\n' "$s10f_want"; printf 'not json\n'; } > "$rb";;   # 온전한 객체 뒤의 쓰레기 — jq 는 객체를 낸 뒤 실패한다
    missing) rm -f "$rb";;
  esac
  bash "$RUN" --contract-change-hold > "$TMP/g0.log" 2>&1
  [ ! -f .agent-work/contract-change/txn.json ] && [ "$(jq -cS . "$rb" 2>/dev/null)" = "$s10f_want" ] \
    || { tail -5 "$TMP/g0.log"; fail "S10f($s10f_case): 재확정 기록을 고정한 값으로 맞추지 않고 적용을 마쳤거나 멈췄다: $(cat "$rb" 2>/dev/null)"; }
done
rm -rf .agent-work && cp -Rp "$TMP/s10f.aw" .agent-work
mkdir -p "$(dirname "$rb")" && : > "$rb"   # 최초 기록 파일을 연 직후 신호로 죽은 상태
touch "$MOCK_STATE/undecided-03"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(gap .unit_id)" = 03-tail ] && [ "$(gap .next_step)" = WAITING_USER ] \
  || { tail -20 "$TMP/run.log"; fail "S10f: 복구 뒤 새 질문으로 가지 않음 ($rc/$(reason))"; }
jq -se --arg b "$s10f_before" --arg m "$(gap .manifests_hash)" --arg id "$s10f_id" 'length == 1 and .[0].plan_id == $id and .[0].before == $b and .[0].after == $m' "$rb" >/dev/null \
  || fail "S10f: 빈 재확정 기록이 고정한 지문으로 복구되지 않음: $(cat "$rb")"
# 대조군: 확정할 수 없는 깨진 기록(트랜잭션은 이미 보관됨) → 답 수리·워커 진입 전에 CONTRACT_CHANGE_INTERRUPTED, manifest·체크포인트 불변
cp "$rb" "$TMP/rb.keep"; : > "$rb"; m="$(manifests_sha)"; g="$(sha .agent-work/doc-gap-resume.json)"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = CONTRACT_CHANGE_INTERRUPTED ] && [ "$(manifests_sha)" = "$m" ] && [ "$(sha .agent-work/doc-gap-resume.json)" = "$g" ] && [ "$(calls worker)" -eq 0 ] \
  || { tail -20 "$TMP/run.log"; fail "S10f(대조군): 깨진 재확정 기록에서 멈추지 않음 ($rc/$(reason))"; }
cp "$TMP/rb.keep" "$rb"
answer_ext 03 '{"03-tail":["src/u03-more.txt"]}'; write_request '{"03-tail":["src/u03-more.txt"]}'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && jq -e '(.files | index("src/u03-extra.txt")) and (.files | index("src/u03-more.txt"))' .agent-work/feature-scope.lock.json >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "S10f: 복구한 재확정 기록으로 확장 답이 DONE 까지 가지 않음 ($rc/$(reason))"; }
rm -f src/u03-new.txt src/u03-more.txt
pass "S10f(5차 P2-1·9차 계열): COMMITTED 뒤 재확정 기록이 0바이트·없음·형식만 맞는 위조·다른 ID·두 객체 → 복구가 고정한 적용 전 지문으로 다시 써 확장 답이 DONE. 확정할 수 없는 깨진 기록은 워커 진입·답 수리 전에 CONTRACT_CHANGE_INTERRUPTED"
smoke_case_done restart-late; fi

if smoke_case record; then
# ===== S11~S13: --record-decision — 답을 체크포인트의 질문으로 기록한다 =====
record() { : > "$MOCK_LOG"; bash "$RUN" --record-decision "$1" > "$TMP/rec.log" 2>&1; echo $?; }
rec_result() { grep -q "^\[FEATURE-RESULT v1\] exit=$1 status=$2 reason=$3\$" "$TMP/rec.log"; }
frozen_state() { local f; for f in decisions.jsonl feature-contract.json contract-state.json run-state.json last-result.json doc-gap-resume.json doc-gap-scope-extension.json; do sha ".agent-work/$f"; done | paste -sd, -; }
filled() { # detail 의 입력 → <답> 을 채운 입력(+ jq 식)
  jq -r .detail .agent-work/run-state.json | sed -n 's/^.*입력: \({"version":1.*}]}\).*$/\1/p' | tail -n 1 | jq -c --arg a '범위 밖 설정 파일' "(.answers[].answer = \$a) | ${1:-.}" > "$TMP/in.json"
  [ -s "$TMP/in.json" ] || fail "detail 에 --record-decision 입력이 없음: $(jq -r .detail .agent-work/run-state.json)"
}
uds() { if [ -f .agent-work/decisions.jsonl ]; then grep -c '"USER_DECISION"' .agent-work/decisions.jsonl; else echo 0; fi; }
EXT02='.answers[0].scope_extension = [{"unit":"02-drop","paths":["cfg/build.conf"]}]'

# S11: 경로를 질문 가운데 끼워 넣은 손 줄은 종전대로 결속되지 않고, 같은 승인을 명령으로 기록하면 적용된다
to_waiting_02 S11
grep -q '"type":"USER_DECISION"' "$TMP/run.log" .agent-work/run-state.json && fail "S11: gap 안내가 손으로 채울 원장 줄을 출력함"
grep '입력: {"version":1' "$TMP/run.log" | grep -qF -- "--feature $FID --record-decision <입력 파일>" && jq -e '.detail | contains("doc-gap-scope-extension.json") and contains("--record-decision")' .agent-work/run-state.json >/dev/null \
  || fail "S11: gap 안내에 기록 명령·요청 파일이 없음"
bind 02 '{"02-drop":["cfg/build.conf"]}' '' '설정 (cfg/build.conf) 위치 02'; sync_dec 02; write_request '{"02-drop":["cfg/build.conf"]}'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXTENSION_INVALID ] && [ ! -s "$MOCK_LOG" ] || fail "S11: 질문에 경로가 끼어든 손 줄이 결속됨 — rc $rc/$(reason)"
filled "$EXT02"
jq -e '.answers == [{"key":"02-drop#1","answer":"범위 밖 설정 파일","replaces":"UD-001","scope_extension":[{"unit":"02-drop","paths":["cfg/build.conf"]}]}]' "$TMP/in.json" >/dev/null || fail "S11: 다시 기록할 입력에 지금 답의 id 가 없음: $(cat "$TMP/in.json")"
jq 'del(.answers[0].replaces)' "$TMP/in.json" > "$TMP/in-norep.json"; B="$(frozen_state)"
rc="$(record "$TMP/in-norep.json")"
[ "$rc" -eq 3 ] && rec_result 3 NEED_DOCS DECISION_INPUT_INVALID && grep -q '"replaces":"UD-001"' "$TMP/rec.log" && [ "$(frozen_state)" = "$B" ] || { cat "$TMP/rec.log"; fail "S11: 결속되지 않은 손 줄 위의 기록이 replaces 없이 통과하거나 상태를 바꿈 (rc $rc)"; }
grep '^ *\[SKILL REFERENCE\] NEED_DOCS(DECISION_INPUT_INVALID)' "$TMP/rec.log" | grep -q 'exit-states-resume.md:L[0-9]*-L[0-9]* (### `DECISION_INPUT_INVALID`' || fail "S11: DECISION_INPUT_INVALID 의 참조 절 안내가 없음"
head -n 1 .agent-work/decisions.jsonl > "$TMP/s11-first"; S11_STATE="$(sha .agent-work/run-state.json),$(sha .agent-work/last-result.json),$(sha .agent-work/doc-gap-resume.json),$(sha .agent-work/feature-contract.json)"
rc="$(record "$TMP/in.json")"
[ "$rc" -eq 0 ] && rec_result 0 DECISION_RECORDED - && [ ! -s "$MOCK_LOG" ] || { cat "$TMP/rec.log"; fail "S11: 기록 실패 (rc $rc)"; }
jq -se --slurpfile ck .agent-work/doc-gap-resume.json '$ck[0].gaps[0] as $g | length == 2 and (.[1] | .id == "UD-002" and .scope == "impl" and .question == $g.question and .options == $g.options and .answer == "범위 밖 설정 파일"
  and .link == {kind:"WORKER_GAP", key:"02-drop#1"} and .scope_extension == [{unit:"02-drop", paths:["cfg/build.conf"]}] and .source == {kind:"ASK_USER_QUESTION"})' .agent-work/decisions.jsonl >/dev/null \
  || fail "S11: 기록된 줄이 체크포인트의 질문·선택지·link 와 다름: $(tail -n 1 .agent-work/decisions.jsonl)"
head -n 1 .agent-work/decisions.jsonl | cmp -s - "$TMP/s11-first" || fail "S11: 기존 원장 줄이 바뀜"
[ "$(sha .agent-work/run-state.json),$(sha .agent-work/last-result.json),$(sha .agent-work/doc-gap-resume.json),$(sha .agent-work/feature-contract.json)" = "$S11_STATE" ] && [ -f .agent-work/doc-gap-scope-extension.json ] \
  || fail "S11: 기록이 run-state·last-result·체크포인트·정본·요청을 바꿈"
jq -e --arg s "$(sha .agent-work/decisions.jsonl)" '.journal == {lines:2, prefix_sha256:$s}' .agent-work/contract-state.json >/dev/null || fail "S11: 원장 ledger 가 갱신되지 않음"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(gap .scope_extension.state)" = APPLIED ] && [ "$(tail -1 cfg/build.conf)" = "worker 02-drop cfg" ] || { tail -20 "$TMP/run.log"; fail "S11: 기록 뒤 일반 실행이 확장을 적용하고 이어 가지 않음 — rc $rc/$(reason)"; }
no_reconsensus S11
B="$(frozen_state)"; rc="$(record "$TMP/in.json")"
[ "$rc" -eq 3 ] && grep -q '단계 RESOLVED' "$TMP/rec.log" && [ "$(frozen_state)" = "$B" ] || { cat "$TMP/rec.log"; fail "S11: 이미 처리된 이벤트의 기록이 거부되지 않음 (rc $rc)"; }
pass "S11: 질문에 경로를 끼운 손 줄은 INVALID, 같은 승인을 --record-decision(replaces)으로 기록하면 질문 원문·승인 목록이 결속돼 다음 실행이 확장 적용 → DONE, 처리된 이벤트는 거부"

# S12: 잘못된 입력은 사유를 모두 내고 아무것도 바꾸지 않는다
to_waiting_02 S12; filled "$EXT02"; cp "$TMP/in.json" "$TMP/base.json"; write_request '{"02-drop":["cfg/build.conf"]}'
refuse() { # label jq-식 기대-문구…
  local label="$1" rc before p; jq -c "$2" "$TMP/base.json" > "$TMP/bad.json"; shift 2
  before="$(frozen_state)"; rc="$(record "$TMP/bad.json")"
  [ "$rc" -eq 3 ] && rec_result 3 NEED_DOCS DECISION_INPUT_INVALID || { tail -15 "$TMP/rec.log"; fail "S12($label): DECISION_INPUT_INVALID 기대, 실제 rc $rc"; }
  [ ! -s "$MOCK_LOG" ] && [ "$(frozen_state)" = "$before" ] && [ ! -e .agent-work/decisions.jsonl.record.tmp ] || fail "S12($label): 거부가 상태를 바꾸거나 모델을 부름"
  for p in "$@"; do grep -qF -- "$p" "$TMP/rec.log" || { tail -8 "$TMP/rec.log"; fail "S12($label): 사유에 '$p' 가 없음"; }; done
}
refuse many '.version = 2 | .feature_id = "other" | .event.fingerprint = "old" | .extra = 1 | .answers = [(.answers[0] | .question = "q" | .answer = " "), {key:"02-drop#1", answer:"<답>"}, {key:"02-drop#9", answer:"a"}]' \
  'version 은 1' 'feature_id("other")' '알 수 없는 필드(extra)' '알 수 없는 필드(question)' 'answer 가 비었다' '플레이스홀더(<답>)' 'key 02-drop#1 가 둘 이상' 'event.fingerprint' 'key "02-drop#9" 는 이 대기의 질문이 아니다'
refuse no-approval 'del(.answers[0].scope_extension)' 'scope_extension 이 없음' '[{"unit":"02-drop","paths":["cfg/build.conf"]}]'
refuse other-list '.answers[0].scope_extension = [{"unit":"02-drop","paths":["cfg/build.conf","cfg/more.conf"]}]' '다름' 'cfg/more.conf'
refuse bad-path '.answers[0].scope_extension[0].paths = ["./cfg/build.conf"]' '"./cfg/build.conf"' '요청 {"02-drop":["cfg/build.conf"]}'
refuse dup-unit '.answers[0].scope_extension += .answers[0].scope_extension' '같은 unit(02-drop)'
refuse replaces-none '.answers[0].replaces = "UD-001"' '현재 답이 없다'
refuse replaces-empty '.answers[0].replaces = ""' '현재 답이 없다'
refuse empty-answers '.answers = []' 'answers 는 비어 있지 않은'
refuse review-escalation '.event.kind = "REVIEW_ESCALATION"' '--review-resolution' 'USER_DECISION 으로 직접 append'
refuse no-escalation '.event = {kind:"ESCALATION", target:"impl", fingerprint:"x"}' 'ESCALATION(impl) 이벤트가 없다'
write_request '{"02-drop":["cfg/build.conf"]}' "" deadbeef; refuse request-fingerprint . '이 대기의 것이 아니다'
mv .agent-work/doc-gap-scope-extension.json "$TMP/s12-req.json"; refuse no-request . '요청(.agent-work/doc-gap-scope-extension.json)이 없다' '요청 없음'
for raw in '{"version":1,' '{"version":1,"version":1}' '[]'; do
  printf '%s' "$raw" > "$TMP/bad.json"; B="$(frozen_state)"; rc="$(record "$TMP/bad.json")"
  [ "$rc" -eq 3 ] && rec_result 3 NEED_DOCS DECISION_INPUT_INVALID && [ "$(frozen_state)" = "$B" ] || fail "S12($raw): 잘못된 JSON 이 거부되지 않음 (rc $rc)"
done
fail1() { # label 인자… — exit 1, 상태 불변
  local label="$1" before rc; shift; before="$(frozen_state)"; : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/rec.log" 2>&1; rc=$?
  [ "$rc" -eq 1 ] && [ "$(frozen_state)" = "$before" ] && [ ! -s "$MOCK_LOG" ] || { cat "$TMP/rec.log"; fail "S12($label): exit 1·상태 불변 기대, 실제 rc $rc"; }
}
fail1 no-file --record-decision "$TMP/none.json"; fail1 combined --record-decision "$TMP/base.json" --contract-impact; fail1 no-worktree --feature smoke-none --record-decision "$TMP/base.json"
[ ! -e "$TMP/repo-feature-smoke-none" ] || fail "S12: 기록 명령이 worktree 를 만듦"
jq '.next_step = "SUPERSEDED"' .agent-work/doc-gap-resume.json > "$TMP/ck.json"; cp .agent-work/doc-gap-resume.json "$TMP/ck.keep"; cp "$TMP/ck.json" .agent-work/doc-gap-resume.json
refuse superseded 'del(.answers[0].scope_extension)' '단계 SUPERSEDED'
cp "$TMP/ck.keep" .agent-work/doc-gap-resume.json
jq 'del(.answers[0].scope_extension)' "$TMP/base.json" > "$TMP/plain.json"
rc="$(record "$TMP/plain.json")"; [ "$rc" -eq 0 ] || fail "S12: 전제(답 기록) 실패"
cp .agent-work/decisions.jsonl "$TMP/s12.journal"; sed 's/범위 밖 설정 파일","options/코드 안","options/' "$TMP/s12.journal" > .agent-work/decisions.jsonl
B="$(frozen_state)"; rc="$(record "$TMP/plain.json")"
[ "$rc" -eq 2 ] && rec_result 2 NEED_USER DECISION_JOURNAL_TAMPERED && [ "$(frozen_state)" = "$B" ] && [ ! -s "$MOCK_LOG" ] || { cat "$TMP/rec.log"; fail "S12: 기록된 원장 줄 변경이 DECISION_JOURNAL_TAMPERED 로 멈추지 않거나 상태를 바꿈 (rc $rc)"; }
pass "S12: 다른 피처·처리/대체된 이벤트·낡은 지문·모르는/중복 key·빈 답·플레이스홀더·목록 불일치·요청 없음·깨진 JSON·다른 모드·원장 변조 → 사유를 모두 내고 거부, 원장·정본·run-state·체크포인트 불변(모델 0)"

# S13: 재전송·동시 기록·중단·답 변경
to_waiting_02 S13; filled; cp "$TMP/in.json" "$TMP/base.json"
kill_at() { # before|after — 원장 교체(mv) 직전·직후에 러너를 SIGKILL 한다
  ( export KILL_AT="$1"
    mv() { case "$*" in *decisions.jsonl.record.tmp*) [ "$KILL_AT" != before ] || kill -9 $$; command mv "$@"; kill -9 $$;; *) command mv "$@";; esac; }
    export -f mv; : > "$MOCK_LOG"; bash "$RUN" --record-decision "$TMP/base.json" > "$TMP/rec.log" 2>&1; echo $? ) 2>/dev/null
}
rc="$(kill_at before)"
[ "$rc" -eq 137 ] && [ "$(uds)" -eq 0 ] || { cat "$TMP/rec.log"; fail "S13: 교체 전 중단 뒤 원장이 바뀜 (rc $rc, $(uds)줄)"; }
rc="$(kill_at after)"
[ "$rc" -eq 137 ] && [ "$(uds)" -eq 1 ] && [ "$(jq .journal.lines .agent-work/contract-state.json)" -eq 0 ] || { cat "$TMP/rec.log"; fail "S13: 교체 뒤 중단의 전제가 아님 (rc $rc, $(uds)줄)"; }
J="$(sha .agent-work/decisions.jsonl)"; rc="$(record "$TMP/base.json")"
[ "$rc" -eq 0 ] && rec_result 0 DECISION_UNCHANGED - && grep -q '02-drop#1 → UD-001' "$TMP/rec.log" && [ "$(sha .agent-work/decisions.jsonl)" = "$J" ] && [ "$(jq .journal.lines .agent-work/contract-state.json)" -eq 1 ] \
  || { cat "$TMP/rec.log"; fail "S13: 중단 뒤 재실행·재전송이 같은 id 를 보고하지 않거나 원장을 바꿈 (rc $rc)"; }
jq '.answers[0].answer = "코드 안"' "$TMP/base.json" > "$TMP/other.json"; rc="$(record "$TMP/other.json")"
[ "$rc" -eq 3 ] && grep -q '"replaces":"UD-001"' "$TMP/rec.log" && [ "$(sha .agent-work/decisions.jsonl)" = "$J" ] || fail "S13: replaces 없는 다른 답이 거부되지 않음 (rc $rc)"
jq '.answers[0].replaces = "UD-001"' "$TMP/other.json" > "$TMP/rep.json"; rc="$(record "$TMP/rep.json")"
[ "$rc" -eq 0 ] && [ "$(uds)" -eq 2 ] && [ "$(lib doc_gap_answer_line 02-drop#1 | jq -r '.id + .answer')" = "UD-002코드 안" ] || { cat "$TMP/rec.log"; fail "S13: replaces 로 바꾼 답이 현재 답이 아님 (rc $rc)"; }
rc="$(record "$TMP/rep.json")"; [ "$rc" -eq 0 ] && rec_result 0 DECISION_UNCHANGED - && [ "$(uds)" -eq 2 ] || fail "S13: replaces 입력의 재전송이 중복 기록됨 (rc $rc)"
rc="$(record "$TMP/base.json")"; [ "$rc" -eq 3 ] && [ "$(uds)" -eq 2 ] || fail "S13: 늦게 다시 보낸 옛 입력이 새 결정을 덮음 (rc $rc)"
to_waiting_02 S13b; filled
bash "$RUN" --record-decision "$TMP/in.json" > "$TMP/rec-a.log" 2>&1 & pa=$!
bash "$RUN" --record-decision "$TMP/in.json" > "$TMP/rec-b.log" 2>&1 & pb=$!
ra=0; wait "$pa" || ra=$?; rb=0; wait "$pb" || rb=$?
case "$ra$rb" in 00|01|10) ;; *) cat "$TMP/rec-a.log" "$TMP/rec-b.log"; fail "S13: 동시 기록의 종료 코드가 예상 밖($ra/$rb)";; esac
[ "$(uds)" -eq 1 ] && [ "$(awk 'END { print NR }' .agent-work/decisions.jsonl)" -eq 1 ] || fail "S13: 동시 기록이 중복·부분 줄을 남김"
mkdir .agent-work/.runner.lock && echo $$ > .agent-work/.runner.lock/pid; B="$(frozen_state)"
fail1 locked --record-decision "$TMP/in.json"; rm -rf .agent-work/.runner.lock
pass "S13: 교체 전 중단은 원장 불변·교체 뒤 중단은 다음 실행이 수용, 재전송은 같은 id(추가 없음), 다른 답은 지금 id 의 replaces 로만, 동시 기록은 한 줄, 락 보유 중이면 exit 1"
smoke_case_done record; fi

rm -rf "$TMP"
echo "[SMOKE OK] doc-gap scope extension"
