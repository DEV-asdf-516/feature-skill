#!/usr/bin/env bash
# 범위 확장 회귀 검사용 세 unit 프로젝트를 준비한다. source 전용.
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
    .agent-work/feature-scope.json .agent-work/implementation-units.json .agent-work/decisions.jsonl .agent-work/contract-draft.toon .agent-work/contract-draft.base "${MOCK_STATE:?}"/*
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
