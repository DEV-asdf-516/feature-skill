#!/usr/bin/env bash
# =============================================================
# 스모크: unit 유효 계약 스냅샷과 재개·완료 게이트(P1-1/P1-2), 사용자 결정 scope = 최초 영향 단계(P1) — 실제 LLM 호출 없음
# 파일 경로: tests/smoke-unit-contract.sh   (mock claude 하나로 모든 역할, 임시 저장소)
# 사용법: bash tests/smoke-unit-contract.sh
#
# 불변식:
#   - unit 완료는 unit JSON 해시만이 아니라 references 가 가리키는 문서 절 본문·그 unit 의 사용자 결정까지의 지문으로 판정한다.
#   - 계약이 바뀐 unit 은 과거 DONE 결과로 테스트만 다시 돌려 완료시키지 않는다 — [UNIT TURN]/[CHANGED CONTRACT](실제 diff)를 받은 워커 턴 뒤에만 새 done.json.
#   - 다른 unit 의 독립 절 변경은 앞 unit 의 완료를 깨지 않는다. 전역 입력 변경·해석 불가 references·스냅샷 없는 과거 산출물은 모델 0회로 멈춘다.
#   - scope=impl 결정은 design 검증자를 다시 부르지 않고, scope=design 결정(늦게 나온 제품 요구)은 design 검증자가 본다. 결정 파일과 지문은 같은 집합이다.
# 사례 (GOAL 회귀 ID):
#   R11/R7. unit 04 UNDECIDED → doc-gap-resume.json archive + 같은 절 본문만 변경(heading 유지) → kind=RESUME, 빈 [RESOLVED GAPS] 가 최초 턴으로 해석되지 않음,
#           [CHANGED CONTRACT] 에 실제 diff, 01~03 완료 재사용(R9)
#   R7b.    워커 DONE 뒤(테스트 재시도 소진) 계약 변경 → 과거 worker-result 의 테스트-only 재개 금지(변경 없으면 테스트부터 재개)
#   R8/R9.  이미 DONE 인 unit 04 의 절 변경 → stale, 워커 재대조 + targeted test 뒤 새 done.json(지문 변경), 01~03 은 건너뜀
#   R12.    stale 선행 unit(02) + 완료된 후행 unit → UNIT_CHECKPOINT_CHAIN_STALE, 워커 0회, source 불변
#   R10.    참조 절 삭제 / 모호한 heading / 전역 결정·request.md 변경 → UNIT_CONTRACT_IMPACT_REQUIRED, 모델 0회. unit-contract-impact.json 으로 명시 확정 후 진행
#   R10e.   확정 파일은 판단 당시의 계약 지문(target_fingerprint)을 든다 — 확정 뒤 계약이 또 바뀌면 대상 집합이 같아도 적용하지 않고 모델 0회로 재확정 요구. 지문 없는 version 1 거부
#   R17.    리뷰 DOC_GAP 사용자 해결 예외는 그 gap 과 연결된 unit(코드 위치가 scope 안)의 approach 절 가운데 gap tag 가 적힌 절의 변경에만 — 무관한 unit 의 절,
#           같은 unit 의 다른 절(B04), 표시 없는 절 변경은 stale(DOC_GAP_SCOPE_EXCEEDED, 모델 0회). new_file_roots 의 끝 슬래시는 정규화해 대조
#   R17g.   (feature 061) 리뷰 DOC_GAP 이 연달아 나와도 앞 gap 의 해결 기록(prior_gaps: 원본 리뷰·이슈 ID·사용자 결정)이 보존돼 앞 해결로 바뀐 절이 계속 인정된다.
#           같은 issue id 는 tag 가 @2 로 유일화된다. 원본 리뷰가 달라졌거나 prior 기록이 없으면 인정하지 않는다(stale)
#   R17p.   gap ↔ 경로: 새 기록은 구조화된 paths 만(자유 문자열 location 무시), paths 없는 옛 기록만 refs/location 을 제한적으로 해석(끝의 설명·" / "·",L범위"·경로 안 ":"),
#           basename 은 잠긴 scope·manifest 전체에서 유일할 때만 연결(0·2개 이상은 unresolved). worker_result_valid 와 스키마의 paths 계약, 지어낸 경로 거부
#   R19.    (feature 073) 리뷰 gap 2건 해결 → review-gap 워커가 새 미결정 2건 → 그 경로가 뒤 unit scope 안 → 답·tag 추가 → 앞·뒤 unit 전부 유효, review-gap 워커 1회.
#           stale unit 검사는 지문 고정 **전**이다 — 실패하면 WAITING_USER 인 채 모델 0회, 절 원복·tag 보완 뒤 같은 체크포인트로 재실행된다.
#           위치 미확정(DOC_GAP_LOCATION_UNRESOLVED)·밑바탕/원본 리뷰/기존 결정 변조·source 변경·무관한 절 변경은 모델 0회로 멈춘다. 후보 잔재·워커 중단 뒤 재개
#   R18.    (feature 061) conventions.md 가 피처 범위(files) 안이면 워커가 고쳐도 합의·unit 계약·세션·승인 지문이 워커 기준선 내용에 고정돼 끝까지 간다.
#           뒤 unit 워커(같은 세션 재개 턴)와 리뷰어는 현재 conventions.md 를 받는다. 범위 밖이거나 기준선 전이면 종전대로 무효
#   R16.    done.json v1(스냅샷 없음)·검증/리뷰 계약 버전 변경 → 이전 DONE·PASS·APPROVE 를 재사용하지 않음
#   RV.     러너: 리뷰어 출력 계약 위반 → NEED_USER/REVIEW_OUTPUT_INVALID(ENV_ERROR 아님), 재실행 리뷰어 0회, --new-review-attempt 로만 새 리뷰
#   R13.    design PASS 뒤 scope=impl 순수 구현 결정 추가 → design 검증자 0회, impl 만 재검증
#   R14/R15. 늦게 나온 제품 요구: request.md '요구 변경/추가' append + scope=design 결정 + design 절 수정 → design 검증자가 그 결정을 입력으로 받고,
#           두 검증자 프롬프트가 "명시한 범위 안에서만 대체" 규칙을 든다. pending gap 은 재합의를 건너뛰는 데 쓰이지 않고 SUPERSEDED.
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-unit-contract-$$"
mkdir -p "$TMP/bin" "$TMP/repo/.claude/hooks" "$TMP/side"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
RUNTIME_LIB="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex-must-not-run\"|; s|^TEST_CMD=\"CHANGE_ME\"|TEST_CMD=\"echo full-test >> $TMP/calls.log\"|; s|^LINT_CMD=\"CHANGE_ME\"|LINT_CMD=\"true\"|" "$CFG" && rm -f "$CFG.bak"
# 역할별 CLI 고정: 이 스모크는 CLI 규약이 아니라 상태 전이를 보므로 모든 역할을 mock claude 로 고정한다(쓰지 않는 codex 는 호출되면 실패하는 스텁)
sed -i.bak 's/^REVIEWER_CLI=.*/REVIEWER_CLI="claude"/; s/^VALIDATOR_CLI=.*/VALIDATOR_CLI="claude"/; s/^FIXER_CLI=.*/FIXER_CLI="claude"/; s/^DESIGNER_CLI=.*/DESIGNER_CLI="claude"/; s/^WORKER_CLI=.*/WORKER_CLI="claude"/' "$CFG" && rm -f "$CFG.bak"
printf '#!/usr/bin/env bash\necho "CODEX-CALLED $*" >> "%s/calls.log"; exit 9\n' "$TMP" > "$TMP/bin/codex-must-not-run"; chmod +x "$TMP/bin/codex-must-not-run"
cp "$CFG" "$TMP/side/config.good.sh"
cp "$RUNTIME_LIB" "$TMP/side/runtime.good.sh"   # 이 스모크가 바꾸는 런타임 모듈(버전 상수·런타임 계약 표식) — config.good.sh 원복 지점마다 같이 되돌린다
cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src && for u in 01 02 03 04; do echo "base $u" > "src/u$u.txt"; done
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
RUN=".claude/skills/feature/scripts/feature-run.sh"
VC="$(grep -E '^VALIDATOR_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
RC="$(grep -E '^REVIEWER_CONTRACT_VERSION=' "$RUNTIME_LIB" | cut -d= -f2 | cut -d' ' -f1)"
export MOCK_LOG="$TMP/calls.log" MOCK_STATE="$TMP/mock-state" FEATURE_LIVE_TEE=1 MOCK_VC="$VC" MOCK_RC="$RC"
mkdir -p "$MOCK_STATE"

# --- 문서 픽스처: unit NN 은 implementation.md#NN · approach.md#ANN · design.md#DNN 절에 의존한다 ---
write_docs() {
  mkdir -p .agent-work/reviews
  printf '# request\n원 요구: 접근 권한 요청만 Slack 사유 표시\n' > .agent-work/request.md
  { printf '# design\n'; for u in 01 02 03 04; do printf '\n## D%s\ndesign of unit %s\n' "$u" "$u"; done; } > .agent-work/design.md
  { printf '# implementation\n'; for u in 01 02 03 04; do printf '\n## %s\nwhat unit %s does\n' "$u" "$u"; done; } > .agent-work/implementation.md
  { printf '# approach\n'; for u in 01 02 03 04; do printf '\n## A%s\nhow unit %s is built\n' "$u" "$u"; done; printf '\n## B04\nsecond approach rule of the last unit\n'; } > .agent-work/approach.md   # unit 04 는 approach 절 둘(A04·B04)에 의존한다
  : > .agent-work/decisions.md
  printf '{"version":1,"files":["src/u01.txt","src/u02.txt","src/u03.txt","src/u04.txt"],"new_file_roots":[]}\n' > .agent-work/feature-scope.json
  {
    printf '{"version":1,"units":[\n'
    for u in 01 02 03 04; do
      extra=""; [ "$u" != 04 ] || extra=',"approach.md#B04"'
      printf ' {"id":"%s-unit","title":"u%s","goal":"unit %s","requirements":["REQ-%s"],"scope":{"files":["src/u%s.txt"],"new_file_roots":[]},"references":["implementation.md#%s","approach.md#A%s","design.md#D%s"%s],"targeted_test":"%s/bin/test-unit %s"}' \
        "$u" "$u" "$u" "$u" "$u" "$u" "$u" "$u" "$extra" "$TMP" "$u"
      [ "$u" = 04 ] || printf ','
      printf '\n'
    done
    printf ']}\n'
  } > .agent-work/implementation-units.json
}
printf '%s\n' '#!/usr/bin/env bash' 'echo "test-$1" >> "$MOCK_LOG"' '[ ! -f "$MOCK_STATE/fail-test-$1" ] || { echo "unit $1 test failed"; exit 1; }' > "$TMP/bin/test-unit"; chmod +x "$TMP/bin/test-unit"

# --- mock claude: 역할은 스키마 내용으로 판별(검증자 = blocking_issues, 리뷰어 = issues, 워커 = context_updates, 스키마 없는 편집 = 수정자) ---
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
schema=""; prompt=""; editing=0; sysprompt=""
while [ "$#" -gt 0 ]; do case "$1" in
  -p|--verbose) shift;;
  --json-schema) schema="$2"; shift 2;;
  --permission-mode) editing=1; shift 2;;
  --append-system-prompt) sysprompt="$2"; shift 2;;
  --session-id|--resume|--output-format|--model|--effort|--tools|--allowedTools|--disallowedTools) shift 2;;
  *) prompt="$1"; shift;;
esac; done
usage='"session_id":"fake","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
emit() { printf '{"structured_output":%s,%s}\n' "$1" "$usage"; }
case "$schema" in
  *'"blocking_issues"'*)
    target=impl; printf '%s' "$prompt" | grep -q '당신은 설계 검증자다' && target=design
    echo "validator $target" >> "$MOCK_LOG"; printf '%s' "$prompt" > "$MOCK_STATE/validator-prompt-$target.txt"
    emit "{\"schema_version\":$MOCK_VC,\"verdict\":\"PASS\",\"blocking_issues\":[]}"; exit 0;;
  *'"issues"'*)
    echo "reviewer" >> "$MOCK_LOG"; printf '%s' "$sysprompt" > "$MOCK_STATE/reviewer-system.txt"
    if [ -f "$MOCK_STATE/review-docgap" ]; then
      mv "$MOCK_STATE/review-docgap" "$MOCK_STATE/review-docgap.used"
      emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[{\"id\":\"R-01\",\"action\":\"DOC_GAP\",\"category\":\"UNDECIDED_APPROACH\",\"evidence_type\":\"DIRECT_MISMATCH\",\"basis_refs\":[\"approach.md:L1-L1\"],\"code_refs\":[\"src/u04.txt:L1-L1\"],\"reachable_scenario\":\"\",\"impact\":\"\",\"why_blocks_now\":\"x\",\"required_outcome\":\"y\",\"origin\":\"ROUND_1\",\"previous_issue_id\":\"\",\"fix_ref\":\"\",\"user_question\":\"어느 방식인가\",\"options\":[\"a\",\"b\"]}]}"; exit 0
    fi
    if [ -f "$MOCK_STATE/review-docgap2" ]; then   # 한 리뷰가 unit 02 의 코드에 DOC_GAP 둘(R-01·R-02)을 낸다 (feature 073 의 unit 04)
      mv "$MOCK_STATE/review-docgap2" "$MOCK_STATE/review-docgap2.used"
      issue() { printf '{"id":"%s","action":"DOC_GAP","category":"UNDECIDED_APPROACH","evidence_type":"DIRECT_MISMATCH","basis_refs":["approach.md:L1-L1"],"code_refs":["src/u02.txt:L1-L1"],"reachable_scenario":"","impact":"","why_blocks_now":"x","required_outcome":"y","origin":"ROUND_1","previous_issue_id":"","fix_ref":"","user_question":"%s","options":["a","b"]}' "$1" "$2"; }
      emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"REQUEST_CHANGES\",\"issues\":[$(issue R-01 '어느 방식인가'),$(issue R-02 '어느 순서인가')]}"; exit 0
    fi
    if [ -f "$MOCK_STATE/review-invalid" ]; then emit "{\"schema_version\":1,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0; fi
    emit "{\"schema_version\":$MOCK_RC,\"verdict\":\"APPROVE\",\"issues\":[]}"; exit 0;;
  *'"context_updates"'*) ;;
  *) echo "fixer" >> "$MOCK_LOG"; printf '{"result":"ok",%s}\n' "$usage"; exit 0;;
esac
unit="$(printf '%s' "$prompt" | grep -oE '"id": *"[0-9]+-[a-z0-9-]+"' | head -1 | sed -E 's/.*"([0-9]+-[a-z0-9-]+)"/\1/')"
n="${unit%%-*}"
if printf '%s' "$prompt" | grep -qE 'targeted-test-[0-9]+(\.diag)?\.log'; then
  echo "test-fix $unit" >> "$MOCK_LOG"; echo "test-fix $unit" >> "src/u$n.txt"
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
if printf '%s' "$prompt" | grep -q 'review-issue=R-01'; then   # review-gap 워커(리뷰 DOC_GAP 의 사용자 결정 구현) — unit 턴이 아니다
  echo "review-gap-worker" >> "$MOCK_LOG"
  if [ -f "$MOCK_STATE/gap-crash" ]; then mv "$MOCK_STATE/gap-crash" "$MOCK_STATE/gap-crash.used"; exit 1; fi   # 결과 없이 죽는다(트리 불변)
  if [ -f "$MOCK_STATE/gap-undecided" ]; then   # review-gap 워커가 새 미결정 둘을 낸다 — location 은 feature 073 형태의 자유 문자열, 연결은 paths
    mv "$MOCK_STATE/gap-undecided" "$MOCK_STATE/gap-undecided.used"
    emit '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"src/u03.txt:L1-L2,L4-L5 / u02.txt:L1-L1 (review-issue registration-link)","paths":["src/u03.txt","src/u02.txt"],"decision_needed":"등록 링크 계약","options":["a","b"]},{"kind":"DOC_GAP","location":"src/u04.txt:L1-L1 (review-issue notification-classification)","paths":["src/u04.txt"],"decision_needed":"알림 분류 기준","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
  fi
  echo "review-gap fix" >> src/u04.txt
  emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
echo "worker $unit" >> "$MOCK_LOG"
printf '%s' "$prompt" > "$MOCK_STATE/prompt-$n.txt"
echo "worker $unit" >> "src/u$n.txt"
[ ! -f "$MOCK_STATE/conv-edit-$n" ] || echo "- CONV-V2 unit $n 이 추가한 규칙" >> conventions.md   # 범위 안 conventions.md 를 워커가 고친다(R18)
if [ -f "$MOCK_STATE/undecided-ghost-$n" ]; then   # 실재하지 않고 범위 밖인 경로를 지어낸 미결정
  mv "$MOCK_STATE/undecided-ghost-$n" "$MOCK_STATE/undecided-ghost-$n.used"
  emit '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"어딘가","paths":["src/ghost/Invented.java"],"decision_needed":"policy","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'; exit 0
fi
if [ -f "$MOCK_STATE/undecided-$n" ]; then
  rm -f "$MOCK_STATE/undecided-$n"
  emit "$(printf '{"status":"UNDECIDED","undecided":[{"kind":"USER_DECISION","location":"src/u%s.txt","paths":["src/u%s.txt"],"decision_needed":"policy","options":["a","b"]}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}' "$n" "$n")"; exit 0
fi
emit '{"status":"DONE","undecided":[],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}'
EOF
chmod +x "$TMP/bin/claude"

run_runner() { : > "$MOCK_LOG"; bash "$RUN" "$@" > "$TMP/run.log" 2>&1; echo $?; }
reason() { jq -r '.reason' .agent-work/run-state.json; }
status() { jq -r '.status' .agent-work/run-state.json; }
calls() { grep -c "^$1" "$MOCK_LOG" || true; }
workers() { grep -E '^worker ' "$MOCK_LOG" | paste -sd' ' -; }
block() { sed -n "/^\[$2\]\$/,/^\[\/$2\]\$/p" "$MOCK_STATE/prompt-$1.txt"; }   # unit-번호 블록-이름
done_fp() { jq -r '.unit_contract_fingerprint' ".agent-work/units/$1-unit/done.json"; }
set_section() { # file heading new-body — heading 은 그대로 두고 그 절의 본문만 바꾼다
  awk -v h="## $2" -v body="$3" '$0==h{print; print body; skip=1; next} /^## /{skip=0} !skip{print}' ".agent-work/$1" > "$TMP/doc.tmp" && cp "$TMP/doc.tmp" ".agent-work/$1"
}
fresh() { # 테스트 환경 초기화(파이프라인 동작 아님)
  git checkout -q -- src; rm -rf .agent-work "$MOCK_STATE"/prompt-*.txt "$MOCK_STATE"/validator-prompt-*.txt "$MOCK_STATE"/undecided-* "$MOCK_STATE"/fail-test-* "$MOCK_STATE"/review-invalid "$MOCK_STATE"/review-docgap* "$MOCK_STATE"/gap-undecided* "$MOCK_STATE"/gap-crash*
  cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; write_docs
}
tree_now() { ( source "$LOADER"; snapshot_worktree_tree ); }
# 사용자 역할: 러너가 내준 현재 확정 대상 지문(unit-contract-impact.request.json)을 그대로 적어 영향을 확정한다
impact() { # affected-json unaffected-json
  jq -n --arg fp "$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)" --argjson a "$1" --argjson u "$2" \
    '{version:2, target_fingerprint:$fp, affected_units:$a, unaffected_units:$u}' > .agent-work/unit-contract-impact.json
}

# ===== 기준선: 4 unit 정상 완료 — 계약 스냅샷·FIRST 턴 =====
fresh
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "기준선: 정상 실행이 DONE 이 아님 (rc $rc)"; }
[ "$(workers)" = "worker 01-unit worker 02-unit worker 03-unit worker 04-unit" ] || fail "기준선: 워커 순서 불일치: $(workers)"
block 01 'UNIT TURN' | grep -qx 'kind=FIRST' && [ "$(block 01 'CHANGED CONTRACT' | sed -n 2p)" = none ] || fail "기준선: 최초 턴이 kind=FIRST / 변경 계약 none 이 아님: $(block 01 'UNIT TURN')"
for u in 01 02 03 04; do
  d=".agent-work/units/$u-unit"
  jq -e '.version==2 and (.unit_contract_fingerprint|length)==64' "$d/done.json" >/dev/null && [ "$(done_fp "$u")" = "$(jq -r .fingerprint "$d/contract/contract.json")" ] || fail "기준선: unit $u done.json 에 계약 지문이 없음"
  grep -q "what unit $u does" "$d/contract/baseline/contract.txt" && grep -q "how unit $u is built" "$d/contract/baseline/contract.txt" && grep -q "design of unit $u" "$d/contract/baseline/contract.txt" \
    || fail "기준선: unit $u 스냅샷에 references 절 본문이 없음"
  grep -q 'what unit 0[1-4] does' "$d/contract/baseline/contract.txt" && [ "$(grep -c 'what unit' "$d/contract/baseline/contract.txt")" -eq 1 ] || fail "기준선: unit $u 스냅샷에 다른 unit 의 절이 섞임"
  jq -e '.baseline_source=="unit-done" and (.source_tree|length)>=40 and .consensus_provenance.design=="PASS" and .consensus_provenance.impl=="PASS"' "$d/contract/contract.json" >/dev/null || fail "기준선: unit $u contract.json 메타데이터 불일치"
  [ -f "$d/contract/first/contract.txt" ] && [ -f "$d/contract/first/global.txt" ] || fail "기준선: unit $u 최초 스냅샷(first/)이 없음"
done
grep -q '원 요구' .agent-work/units/01-unit/contract/baseline/global.txt || fail "기준선: 전역 스냅샷에 request.md 가 없음"
pass "기준선: unit 마다 references 절 본문 스냅샷 + done.json 계약 지문, 최초 턴 kind=FIRST"

# ===== R11/R7/R9: UNDECIDED → gap 체크포인트 archive + 같은 절 본문 변경 → RESUME + 실제 diff =====
fresh; touch "$MOCK_STATE/undecided-04"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || { tail -20 "$TMP/run.log"; fail "R11: 전제(unit 04 UNDECIDED) 실패 (rc $rc/$(reason))"; }
fp03="$(done_fp 03)"
mkdir -p .agent-work/archive && mv .agent-work/doc-gap-resume.json .agent-work/archive/doc-gap-resume.archived.json   # scope 변경 등으로 체크포인트를 치운 상황
echo '- [USER-QUESTION][scope=impl][worker-gap=04-unit#1] policy → a 로 한다' >> .agent-work/decisions.md
set_section approach.md A04 'how unit 04 is built — 사용자 결정: policy a'
set_section implementation.md 04 'what unit 04 does (policy a 반영)'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R11: 재개 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R9: 독립 절만 바뀌었는데 다른 unit 워커가 다시 호출됨: $(workers)"
[ "$(done_fp 03)" = "$fp03" ] || fail "R9: unit 03 완료 체크포인트가 다시 쓰임"
[ "$(calls 'validator design')" -eq 0 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R11: 검증자 호출 불일치(design 0·impl 1 기대): $(paste -sd'|' "$MOCK_LOG")"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' || fail "R11: archive 뒤 재개 턴이 kind=RESUME 이 아님: $(block 04 'UNIT TURN')"
[ "$(block 04 'RESOLVED GAPS' | wc -l | tr -d ' ')" -le 3 ] && ! block 04 'RESOLVED GAPS' | grep -q 'policy' || fail "R11: 전제 — [RESOLVED GAPS] 가 비어 있지 않음"
grep -q '비어 있다는 것은' "$MOCK_STATE/prompt-04.txt" && ! grep -q '비어 있으면 이 unit 의 최초 턴이다' "$MOCK_STATE/prompt-04.txt" || fail "R11: 프롬프트가 빈 [RESOLVED GAPS] 를 최초 턴으로 설명함"
cc="$(block 04 'CHANGED CONTRACT')"
printf '%s' "$cc" | grep -q '^-how unit 04 is built$' && printf '%s' "$cc" | grep -q '^+how unit 04 is built — 사용자 결정: policy a$' || fail "R7: [CHANGED CONTRACT] 에 approach 절 본문의 실제 diff 가 없음: $cc"
printf '%s' "$cc" | grep -q '^+what unit 04 does (policy a 반영)$' && printf '%s' "$cc" | grep -q '^+- \[USER-QUESTION\]\[scope=impl\]\[worker-gap=04-unit#1\] policy → a 로 한다$' || fail "R7: [CHANGED CONTRACT] 에 implementation 절·사용자 결정 diff 가 없음"
printf '%s' "$cc" | grep -q 'unit 0[123]' && fail "R7: 변경 계약에 다른 unit 의 절이 섞임"
grep -q '^+how unit 04 is built — 사용자 결정: policy a$' .agent-work/units/04-unit/changed-contract.diff || fail "R7: changed-contract.diff 파일에 diff 가 남지 않음"
p="$(block 04 'UNIT TURN' | sed -n 's/^previous_contract_fingerprint=//p')"; c="$(block 04 'UNIT TURN' | sed -n 's/^current_contract_fingerprint=//p')"
[ -n "$p" ] && [ -n "$c" ] && [ "$p" != "$c" ] || fail "R11: [UNIT TURN] 의 이전·현재 계약 지문이 없거나 같음"
pass "R11/R7/R9: gap 체크포인트 archive 뒤에도 kind=RESUME + 실제 계약 diff(절 본문·사용자 결정), 다른 unit 완료는 그대로"

# ===== R7b: 워커 DONE 뒤 계약 변경 → 과거 worker-result 의 테스트-only 재개 금지 =====
fresh; touch "$MOCK_STATE/fail-test-04"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_TEST_RETRIES_EXHAUSTED ] || { tail -20 "$TMP/run.log"; fail "R7b: 전제(unit 04 테스트 재시도 소진) 실패 (rc $rc/$(reason))"; }
rm -f "$MOCK_STATE/fail-test-04"
cp -R .agent-work "$TMP/side/agent-work.r7b"; cp src/u04.txt "$TMP/side/u04.r7b"
rc="$(run_runner)"   # 계약 변경 없음 → 유효 결과 + tree 일치 + 계약 일치 → 테스트부터
[ "$rc" -eq 0 ] && [ -z "$(workers)" ] && [ "$(calls 'test-04')" -eq 1 ] || { tail -20 "$TMP/run.log"; fail "R7b: 계약이 그대로인데 테스트-only 재개가 아님 (rc $rc, workers: $(workers))"; }
rm -rf .agent-work; cp -R "$TMP/side/agent-work.r7b" .agent-work; cp "$TMP/side/u04.r7b" src/u04.txt   # 같은 중단 시점으로 되돌린 뒤 이번엔 문서를 바꾼다
set_section implementation.md 04 'what unit 04 does — 요구가 바뀜'
rc="$(run_runner)"
[ "$rc" -eq 0 ] || { tail -30 "$TMP/run.log"; fail "R7b: 계약 변경 뒤 재실행 실패 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R7b: 계약이 바뀌었는데 워커 없이 테스트만 재개됨: $(paste -sd'|' "$MOCK_LOG")"
grep -q '테스트-only 재개 금지' "$TMP/run.log" || fail "R7b: 테스트-only 재개 차단 사유가 로그에 없음"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' && block 04 'CHANGED CONTRACT' | grep -q '^+what unit 04 does — 요구가 바뀜$' || fail "R7b: 재개 턴에 RESUME·변경 diff 가 전달되지 않음"
grep -q '기존 구현 전체' "$MOCK_STATE/prompt-04.txt" || fail "R7b: 프롬프트가 기존 구현의 계약 대조를 요구하지 않음"
pass "R7b: 계약이 같으면 테스트부터, 바뀌었으면 과거 DONE 결과로 테스트만 돌리지 않고 워커 턴(RESUME + diff)"

# ===== RV: 러너 — 리뷰어 출력 계약 위반은 REVIEW_OUTPUT_INVALID (모든 unit 완료 뒤 review 에서 멈춘 상태를 R8 이 이어 쓴다) =====
fresh; touch "$MOCK_STATE/review-invalid"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(status)" = NEED_USER ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] || { tail -20 "$TMP/run.log"; fail "RV: 무효 리뷰 출력이 NEED_USER/REVIEW_OUTPUT_INVALID 가 아님 (rc $rc/$(status)/$(reason))"; }
jq -e '.active==true and .errors[0].rule_id=="SCHEMA_VERSION_MISMATCH"' .agent-work/reviews/invalid-review.json >/dev/null || fail "RV: invalid-review.json 진단 불일치"
jq -r '.detail' .agent-work/run-state.json | grep -q -- '--new-review-attempt' || fail "RV: 복구 안내(--new-review-attempt)가 detail 에 없음"
rm -f "$MOCK_STATE/review-invalid"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_OUTPUT_INVALID ] && [ ! -s "$MOCK_LOG" ] || fail "RV: 일반 재실행이 모델을 호출하거나 같은 진단을 돌려주지 않음 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
cp -R .agent-work "$TMP/side/agent-work.rv"; for u in 01 02 03 04; do cp "src/u$u.txt" "$TMP/side/u$u.rv"; done
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(calls reviewer)" -eq 1 ] && [ -z "$(workers)" ] && [ -f .agent-work/reviews/impl-attempt-02/reviewer-round-01.json ] || { tail -20 "$TMP/run.log"; fail "RV: --new-review-attempt 가 새 attempt 리뷰 1회 → DONE 이 아님 (rc $rc)"; }
pass "RV: 리뷰어 출력 계약 위반 → NEED_USER/REVIEW_OUTPUT_INVALID, 재실행 모델 0회, --new-review-attempt 로만 새 리뷰"
restore_rv() { rm -rf .agent-work; cp -R "$TMP/side/agent-work.rv" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.rv" "src/u$u.txt"; done; cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; }

# ===== R8/R9: 이미 DONE 인 unit 04 의 관련 절 변경 → stale, 워커 재대조 + 테스트 뒤 새 done.json =====
restore_rv
fp04="$(done_fp 04)"; fp01="$(done_fp 01)"
set_section design.md D04 'design of unit 04 — 환불 승인 요청에도 사유 표시'
set_section implementation.md 04 'what unit 04 does + 사유 표시'
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R8: 문서가 바뀌었는데 unit 04 완료 체크포인트가 유효로 판정됨(unit JSON 은 그대로)"
( source "$LOADER"; unit_done_valid 03-unit ) || fail "R9: unit 04 의 독립 절만 바뀌었는데 unit 03 완료가 무효가 됨"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R8: stale unit 재실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] && [ "$(calls 'test-04')" -eq 1 ] || fail "R8: stale unit 04 가 워커 재대조 + targeted test 를 거치지 않음: $(paste -sd'|' "$MOCK_LOG")"
[ "$(done_fp 04)" != "$fp04" ] && [ "$(done_fp 01)" = "$fp01" ] || fail "R8: unit 04 의 done 지문이 갱신되지 않았거나 unit 01 이 다시 쓰임"
[ -f .agent-work/units/04-unit/contract/history/01/contract.txt ] && grep -q 'design of unit 04$' .agent-work/units/04-unit/contract/history/01/contract.txt || fail "R8: 이전 기준 계약이 history 에 보존되지 않음"
block 04 'UNIT TURN' | grep -qx 'kind=RESUME' && block 04 'CHANGED CONTRACT' | grep -q '^+design of unit 04 — 환불 승인 요청에도 사유 표시$' || fail "R8: 재대조 턴에 design 절 diff 가 전달되지 않음"
[ "$(calls 'validator design')" -eq 1 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R8: design.md 변경 뒤 정상 재합의(design 1·impl 1)가 아님: $(paste -sd'|' "$MOCK_LOG")"
pass "R8/R9: DONE 이던 unit 04 만 stale → 워커 재대조·테스트 뒤 새 done.json, 01~03 은 건너뜀"

# ===== R12: stale 선행 unit + 완료된 후행 unit → UNIT_CHECKPOINT_CHAIN_STALE =====
restore_rv
set_section approach.md A02 'how unit 02 is built — 방식 변경'
tree_before="$(tree_now)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CHECKPOINT_CHAIN_STALE ] || { tail -20 "$TMP/run.log"; fail "R12: UNIT_CHECKPOINT_CHAIN_STALE 이 아님 (rc $rc/$(reason))"; }
[ -z "$(workers)" ] && [ "$(tree_now)" = "$tree_before" ] || fail "R12: 워커가 호출됐거나 source 가 자동 원복·변경됨"
[ -f .agent-work/units/03-unit/done.json ] && [ -f .agent-work/units/04-unit/done.json ] || fail "R12: 뒤 unit 체크포인트를 러너가 지움"
jq -e '.completed_units==["01-unit"]' .agent-work/implementation-context.json >/dev/null 2>&1 || true   # (context 는 유효한 완료 prefix 로만 재구성된다 — 아래 함수 검사)
( source "$LOADER"; impl_context_write && jq -e '.completed_units==["01-unit"]' "$IMPL_CONTEXT_FILE" >/dev/null ) || fail "R12: implementation-context 가 유효한 완료 prefix(01)로만 재구성되지 않음"
# R12b: 의도하지 않은 참조 절 수정은 원래 내용으로 되돌리면 풀린다 — 지문이 다시 맞아 완료 체크포인트가 그대로 쓰이고 워커는 0회
set_section approach.md A02 'how unit 02 is built'
[ "$( ( source "$LOADER"; unit_contract_status 02-unit ) )" = CURRENT ] && ( source "$LOADER"; unit_done_valid 02-unit && unit_done_valid 03-unit && unit_done_valid 04-unit ) \
  || fail "R12b: 참조 절을 원래 내용으로 되돌렸는데 완료 체크포인트가 다시 유효해지지 않음($( ( source "$LOADER"; unit_contract_status 02-unit ) ))"
rc="$(run_runner)"
[ "$(reason)" != UNIT_CHECKPOINT_CHAIN_STALE ] && [ "$(reason)" != UNIT_CONTRACT_STALE ] && [ -z "$(workers)" ] || fail "R12b: 절 원복 뒤에도 재실행을 요구하거나 워커를 다시 부름 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
pass "R12: 계약이 바뀐 선행 unit + 완료된 후행 unit → 기존 UNIT_CHECKPOINT_CHAIN_STALE, 자동 restore·재실행 없음 / 절을 원래 내용으로 되돌리면 체크포인트 그대로(워커 0회)"

# ===== R18: --contract-impact — 계약 문서 변경의 영향 미리 보기(읽기 전용: 모델 0회, run-state·체크포인트 불변) =====
state_sum() { find .agent-work -type f ! -name live.log ! -path '.agent-work/.unit-contract/*' | sort | xargs shasum | shasum | cut -d' ' -f1; }
preview() { : > "$MOCK_LOG"; bash "$RUN" --contract-impact "$@" > "$TMP/impact.log" 2>&1; echo $?; }
preview_has() { grep -q -- "$1" "$TMP/impact.log"; }
preview_once() { [ "$(grep -c '^■ 리뷰 승인$' "$TMP/impact.log")" = 1 ] && [ "$(grep -c '진행 메모는 합의 문서가 아닌 별도 파일' "$TMP/impact.log")" = 1 ]; }
restore_rv; sum0="$(state_sum)"
rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum0" ] || { cat "$TMP/impact.log"; fail "R18a: 미리 보기가 exit 0·모델 0회·상태 불변이 아님(rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
preview_has 'design: 유효' && preview_has 'impl: 유효' && preview_has '02-unit: 완료 유지' && preview_has '다시 드는 모델 호출은 없다' || { cat "$TMP/impact.log"; fail "R18a: 변경 없는 상태의 보고가 '재실행 비용 없음'이 아님"; }
preview_has 'approach.md#A02  ← 02-unit' && preview_has 'approach.md#B04  ← 04-unit' || fail "R18a: 진행된 unit 이 참조하는 절 목록이 없음"
preview_once && preview_has '  승인 없음 — ' && preview_has '리뷰 재호출 승인 전' || { cat "$TMP/impact.log"; fail "R18a: 승인 전 상태의 리뷰 승인 블록·메모 안내·요약이 맞지 않음"; }
# (b) 완료 unit 의 참조 절 수정 → 재합의 + 그 unit 재실행 + 뒤 unit 사슬을 재실행 전에 보여 준다
cp .agent-work/approach.md "$TMP/approach.orig"
set_section approach.md A02 'how unit 02 is built — 방식 변경'
sum1="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum1" ] || fail "R18b: 미리 보기가 모델을 호출했거나 상태를 바꿈(rc $rc): $(paste -sd'|' "$MOCK_LOG")"
preview_once && preview_has 'design: 유효' && preview_has 'impl: 무효' || { cat "$TMP/impact.log"; fail "R18b: approach.md 변경이 impl 재합의로 보고되지 않음"; }
preview_has '02-unit: 완료였지만 계약이 바뀌었다' && preview_has '바뀐 부분: reference: approach.md#A02' && preview_has 'units/02-unit/contract/baseline/contract.txt' \
  || { cat "$TMP/impact.log"; fail "R18b: stale unit·바뀐 절·되돌릴 원문이 보고되지 않음"; }
preview_has '01-unit: 완료 유지' && preview_has '\[사슬\] 02-unit 뒤에 완료된 unit(03-unit 04-unit)' && preview_has '워커 재실행 unit 02-unit' || { cat "$TMP/impact.log"; fail "R18b: 독립 unit 유지·뒤 unit 사슬·요약이 보고되지 않음"; }
# (c) 원문으로 되돌리면 다시 '비용 없음' (바이트 단위 원문 — 합의 지문은 문서 전체를 해시하므로 빈 줄 하나만 달라도 재합의 대상이다)
cp "$TMP/approach.orig" .agent-work/approach.md
rc="$(preview)"; [ "$rc" -eq 0 ] && preview_once && preview_has '다시 드는 모델 호출은 없다' && [ "$(state_sum)" = "$sum0" ] || fail "R18c: 절을 원문으로 되돌렸는데 미리 보기가 비용 없음으로 돌아오지 않음"
# (d) 어느 unit 도 참조하지 않는 절(메모)도 합의 문서 안이면 재합의를 부른다 — unit 은 유지. 실제 재실행이 미리 보기와 같은지도 본다
printf '\n## notes\nmeasured value 12ms\n' >> .agent-work/approach.md
rc="$(preview)"
[ "$rc" -eq 0 ] && preview_once && preview_has 'impl: 무효' && preview_has '검증자 재합의 impl' && preview_has '워커 재실행 unit 없음' && preview_has '02-unit: 완료 유지' || { cat "$TMP/impact.log"; fail "R18d: 참조되지 않는 절의 메모가 'impl 재합의 · unit 유지'로 보고되지 않음"; }
rc="$(run_runner)"
[ "$(calls 'validator impl')" -eq 1 ] && [ "$(calls 'validator design')" -eq 0 ] && [ -z "$(workers)" ] || fail "R18d: 실제 재실행이 미리 보기(impl 검증자 1회·워커 0회)와 다름: $(paste -sd'|' "$MOCK_LOG")"
# (e) 미리 보기는 아무것도 만들지 않는다: 산출물을 옮기는 인자와 함께 쓰지 못하고, 없는 worktree 를 만들지 않는다
restore_rv; sum0="$(state_sum)"
rc="$(preview --new)"; [ "$rc" -eq 1 ] && [ "$(state_sum)" = "$sum0" ] && [ ! -d .agent-work/archive ] || fail "R18e: --contract-impact --new 가 거부되지 않았거나 산출물을 옮김(rc $rc)"
rc="$(preview --worktree "$TMP/no-such-worktree" --branch smoke/none)"; [ "$rc" -eq 1 ] && [ ! -e "$TMP/no-such-worktree" ] || fail "R18e: 없는 worktree 를 미리 보기가 만들었거나 거부하지 않음(rc $rc)"
# (f) run-state 가 DONE 이면 일반 재실행은 아무것도 다시 돌리지 않는다 — 미리 보기는 같은 판정을 '잠재적 영향'으로 구분해 보고한다(러너 동작은 그대로)
restore_rv
jq '.status="DONE" | .stage="done" | .reason=null' .agent-work/run-state.json > "$TMP/state.done" && cp "$TMP/state.done" .agent-work/run-state.json
sum_done="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_done" ] || { cat "$TMP/impact.log"; fail "R18f: DONE 상태의 미리 보기가 exit 0·모델 0회·상태 불변이 아님(rc $rc)"; }
preview_once && preview_has '이미 DONE 이다' && preview_has '완료 당시 계약 그대로다' && ! preview_has '잠재적 영향이다 — run-state' || { cat "$TMP/impact.log"; fail "R18f: 변경 없는 DONE 이 'DONE·계약 그대로'로 보고되지 않음"; }
set_section approach.md A02 'how unit 02 is built — DONE 뒤 변경'
sum_done2="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_done2" ] || fail "R18f: DONE 뒤 문서 변경의 미리 보기가 상태를 바꿨거나 모델을 호출함(rc $rc)"
preview_once && preview_has 'impl: 무효' && preview_has '02-unit: 완료였지만 계약이 바뀌었다' && preview_has '잠재적 영향이다 — run-state 가 DONE' && preview_has '재실행으로 구현에 반영되지 않고' \
  || { cat "$TMP/impact.log"; fail "R18f: DONE 뒤 문서 변경이 '잠재적 영향 — 일반 재실행은 다시 돌리지 않음'으로 구분되지 않음"; }
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && grep -q '이미 DONE 상태' "$TMP/run.log" && jq -e '.status=="DONE"' .agent-work/run-state.json >/dev/null \
  || { tail -20 "$TMP/run.log"; fail "R18f: DONE 의 실제 재실행이 미리 보기의 안내(모델 0회 즉시 종료)와 다름 (rc $rc): $(paste -sd'|' "$MOCK_LOG")"; }
# (g) 미리 보기는 실패 경로에서도 run-state 를 쓰지 않는다 — preflight 오류가 DONE 을 ENV_ERROR 로 덮으면 다음 일반 재실행이 DONE 조기 종료를 지나친다
restore_rv; cp "$TMP/state.done" .agent-work/run-state.json; sum_done="$(state_sum)"
sed -i.bak "s/^FEATURE_RUNTIME_CONTRACT_VERSION=[0-9]*$/FEATURE_RUNTIME_CONTRACT_VERSION=999/" "$RUNTIME_LIB" && rm -f "$RUNTIME_LIB.bak"
rc="$(preview)"
[ "$rc" -eq 1 ] && [ "$(state_sum)" = "$sum_done" ] && jq -e '.status=="DONE"' .agent-work/run-state.json >/dev/null && [ ! -e .agent-work/.runner.lock ] \
  || { cat "$TMP/impact.log"; fail "R18g: 실패한 미리 보기가 run-state·산출물을 바꿨거나 락을 남김(rc $rc, status $(jq -r .status .agent-work/run-state.json))"; }
# (h) 리뷰 승인 블록 — 승인된 상태에서 유효 / 계약 문서 변경 / 코드(승인 지문) 변경을 구분하고 요약에 리뷰 재호출 여부를 적는다
restore_rv; rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && ( source "$LOADER"; impl_approval_current ) || { tail -20 "$TMP/run.log"; fail "R18h: 전제(새 attempt 리뷰 승인 → DONE) 실패 (rc $rc)"; }
sum_h="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_h" ] && preview_once && preview_has '  유효 — ' && preview_has '리뷰 재호출 없음' && preview_has '최종 테스트·린트는 성공 캐시가 없다' \
  || { cat "$TMP/impact.log"; fail "R18h: 유효한 승인이 '유효 — 리뷰어 재호출 없음'으로 보고되지 않음(rc $rc)"; }
cp .agent-work/approach.md "$TMP/approach.approved"
set_section approach.md A02 'how unit 02 is built — 승인 뒤 변경'
sum_h="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_h" ] && preview_once && preview_has '  무효 — ' && grep -q '계약 문서 변경: .*approach\.md' "$TMP/impact.log" && preview_has '리뷰 재호출 있음' \
  || { cat "$TMP/impact.log"; fail "R18h: approach.md 변경이 승인 무효(계약 문서 변경: approach.md)로 보고되지 않음(rc $rc)"; }
cp "$TMP/approach.approved" .agent-work/approach.md
echo "승인 뒤 코드 변경" >> src/u02.txt
sum_h="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_h" ] && preview_once && preview_has '  무효 — 코드(승인 지문) 변경' && ! preview_has '계약 문서 변경: ' && preview_has '리뷰 재호출 있음' \
  || { cat "$TMP/impact.log"; fail "R18h: 범위 안 소스 변경이 승인 무효(코드 변경)로 보고되지 않음(rc $rc)"; }
# (i) 워커 진입 전(lock 없음)에도 메모 위치 안내가 한 번 나온다
fresh; sum_i="$(state_sum)"; rc="$(preview)"
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ "$(state_sum)" = "$sum_i" ] && preview_once && preview_has '■ 구현 단위: ' && ! preview_has '■ 요약' \
  || { cat "$TMP/impact.log"; fail "R18i: 워커 진입 전 미리 보기에 리뷰 승인 블록·메모 위치 안내가 한 번씩 나오지 않음(rc $rc)"; }
restore_rv
pass "R18: --contract-impact — 모델 0회·상태 불변으로 재합의 대상·재실행 unit·바뀐 절·뒤 unit 사슬·참조 절 목록을 보고, 원문 복구 시 비용 없음, 참조되지 않는 절의 메모도 재합의 대상임을 보고(실제 재실행과 일치), DONE 은 잠재적 영향으로 구분(일반 재실행은 모델 0회 즉시 종료), 실패 경로에서도 run-state 불변"

# ===== R10: 해석 불가 references·전역 입력 변경 → 영향 없음으로 넘어가지 않고 모델 0회 =====
restore_rv   # (a) 참조 절 삭제
awk '$0=="## 03"{skip=1; next} /^## /{skip=0} !skip{print}' .agent-work/implementation.md > "$TMP/doc.tmp" && cp "$TMP/doc.tmp" .agent-work/implementation.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R10a: 참조 절 삭제가 0회 중단이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
jq -r '.detail' .agent-work/run-state.json | grep -q "implementation.md#03" || fail "R10a: 어느 reference 가 해석되지 않는지 detail 에 없음"
restore_rv   # (b) 모호한 heading(중복)
printf '\n## 02\n또 다른 02 절\n' >> .agent-work/implementation.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || fail "R10b: 모호한 heading 이 0회 중단이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
jq -r '.detail' .agent-work/run-state.json | grep -q '둘 이상' || fail "R10b: 모호(복수 매칭) 사유가 detail 에 없음"
restore_rv   # (c) unit 에 묶이지 않은 전역 결정 추가
echo '- [USER-QUESTION][scope=impl] 공통 오류 응답 형식 → 기존 형식 유지' >> .agent-work/decisions.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R10c: 전역 결정 변경이 0회 중단이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
grep -q '공통 오류 응답 형식' .agent-work/units/01-unit/global-impact.diff || fail "R10c: 전역 변경 diff(global-impact.diff)가 남지 않음"
fp_req="$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)"
[ "${#fp_req}" -eq 64 ] && jq -r '.detail' .agent-work/run-state.json | grep -q "$fp_req" && jq -e '.version==2 and ([.units[].id]==["01-unit","02-unit","03-unit","04-unit"]) and all(.units[]; .status=="IMPACT_REQUIRED" and (.local_fingerprint|length)==64 and (.global_fingerprint|length)==64)' .agent-work/unit-contract-impact.request.json >/dev/null \
  || fail "R10c: 확정 대상 지문이 request 파일·detail 에 없음: $(cat .agent-work/unit-contract-impact.request.json)"
# 일부만 적은 확정 파일은 적용되지 않는다(모델 0회)
impact '["04-unit"]' '["01-unit"]'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ -f .agent-work/unit-contract-impact.json ] && [ ! -s "$MOCK_LOG" ] || fail "R10c: 대상 unit 을 빠뜨린 확정 파일이 적용됐거나 모델이 호출됨 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
# R10e: 확정(판단) 뒤 계약이 한 번 더 바뀌면 — 대상 unit 집합은 같아도 — 같은 확정 파일을 적용하지 않는다(모델 0회, 파일 미소비, 완료 체크포인트 불변)
impact '["04-unit"]' '["01-unit","02-unit","03-unit"]'
fp01="$(done_fp 01)"
echo '- [USER-QUESTION][scope=impl] 공통 로그 형식 → JSON 한 줄' >> .agent-work/decisions.md   # 사용자가 판단한 뒤에 들어온 또 다른 전역 변경
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R10e: 확정 뒤 계약이 바뀌었는데 옛 확정이 적용됐거나 모델이 호출됨 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
[ -f .agent-work/unit-contract-impact.json ] && ! ls .agent-work/unit-contract-impact.used.*.json >/dev/null 2>&1 && [ "$(done_fp 01)" = "$fp01" ] || fail "R10e: 지문이 다른 확정 파일이 소비됐거나 완료 체크포인트가 갱신됨"
jq -r '.detail' .agent-work/run-state.json | grep -q '계약 지문' || fail "R10e: 지문 불일치 사유가 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
fp_req2="$(jq -r .target_fingerprint .agent-work/unit-contract-impact.request.json)"
[ "$fp_req2" != "$fp_req" ] && jq -r '.detail' .agent-work/run-state.json | grep -q "$fp_req2" || fail "R10e: 현재 확정 대상 지문이 갱신·안내되지 않음"
grep -q '공통 로그 형식' .agent-work/units/01-unit/global-impact.diff || fail "R10e: 다시 확인할 diff 에 새 변경이 없음"
# 지문 없는 옛 형식(version 1)은 대상 집합이 맞아도 적용하지 않는다
printf '{"version":1,"affected_units":["04-unit"],"unaffected_units":["01-unit","02-unit","03-unit"]}\n' > .agent-work/unit-contract-impact.json
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] && [ -f .agent-work/unit-contract-impact.json ] && jq -r '.detail' .agent-work/run-state.json | grep -q 'version 1' \
  || fail "R10e: 지문 없는 version 1 확정 파일이 적용됨 (rc $rc/$(reason))"
pass "R10e: 영향 확정은 판단 당시 계약 지문에 묶인다 — 확정 뒤 계약 변경·지문 없는 옛 형식은 모델 0회로 재확정 요구"
# 명시 확정(현재 지문으로 다시): 01~03 영향 없음, 04 영향 있음 → 04 만 변경 계약으로 다시 돈다
impact '["04-unit"]' '["01-unit","02-unit","03-unit"]'
fp01="$(done_fp 01)"
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R10c: 영향 확정 뒤 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(workers)" = "worker 04-unit" ] || fail "R10c: affected 로 확정한 unit 04 만 다시 돌지 않음: $(workers)"
[ ! -f .agent-work/unit-contract-impact.json ] && ls .agent-work/unit-contract-impact.used.*.json >/dev/null 2>&1 || fail "R10c: 확정 파일이 소비(.used)되지 않음"
jq -e --arg fp "$fp_req2" '.version==2 and .contract_determinations[0].decision=="unaffected" and .contract_determinations[0].target_fingerprint==$fp' .agent-work/units/01-unit/done.json >/dev/null && [ "$(done_fp 01)" != "$fp01" ] || fail "R10c: unaffected unit 의 완료 체크포인트에 확정 기록(대상 지문 포함)·전역 지문 갱신이 없음"
ls .agent-work/unit-contract-impact.request.used.*.json >/dev/null 2>&1 && [ ! -f .agent-work/unit-contract-impact.request.json ] || fail "R10c: 적용된 확정의 request 내역이 .used 로 보존되지 않음"
block 04 'CHANGED CONTRACT' | grep -q '^+- \[USER-QUESTION\]\[scope=impl\] 공통 오류 응답 형식' || fail "R10c: affected unit 의 변경 계약에 전역 결정 diff 가 없음"
[ "$(calls 'validator design')" -eq 0 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R10c: scope=impl 결정이 design 검증자를 다시 부름: $(paste -sd'|' "$MOCK_LOG")"
restore_rv   # (d) request.md 변경(전역) — 합의 검증자보다 먼저 멈춘다
printf '\n추가 문장\n' >> .agent-work/request.md
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || fail "R10d: request.md 변경이 0회 중단이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
pass "R10: 절 삭제·모호한 heading·전역 결정·request.md 변경 → UNIT_CONTRACT_IMPACT_REQUIRED(모델 0회), 명시 확정 뒤에만 진행"

# ===== R16: 포맷·계약 버전이 다른 과거 DONE / PASS / APPROVE 를 재사용하지 않는다 =====
restore_rv   # done.json v1 + 스냅샷 없음(이 기능 이전의 산출물)
for u in 01 02 03 04; do
  jq '.version=1 | del(.unit_contract_fingerprint, .contract_local_fingerprint, .contract_global_fingerprint)' ".agent-work/units/$u-unit/done.json" > "$TMP/d.tmp" && cp "$TMP/d.tmp" ".agent-work/units/$u-unit/done.json"
  rm -rf ".agent-work/units/$u-unit/contract" ".agent-work/units/$u-unit/worker-contract.json"
done
( source "$LOADER"; unit_done_valid 01-unit ) && fail "R16: 계약 지문 없는 done.json v1 이 유효로 판정됨"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ ! -s "$MOCK_LOG" ] || { tail -20 "$TMP/run.log"; fail "R16: 스냅샷 없는 과거 unit 이 0회 중단이 아님 (rc $rc/$(reason))"; }
# 포맷만 v2 로 고쳐 써도(스냅샷 없이) 유효해지지 않는다
jq '.version=2 | .unit_contract_fingerprint="forged"' .agent-work/units/01-unit/done.json > "$TMP/d.tmp" && cp "$TMP/d.tmp" .agent-work/units/01-unit/done.json
( source "$LOADER"; unit_done_valid 01-unit ) && fail "R16: done.json 포맷만 맞춘 위조가 유효로 판정됨"
impact '[]' '["01-unit","02-unit","03-unit","04-unit"]'
rc="$(run_runner --new-review-attempt)"
[ "$rc" -eq 0 ] && [ -z "$(workers)" ] || { tail -20 "$TMP/run.log"; fail "R16: 사용자가 baseline 을 확정했는데 진행되지 않거나 워커가 재호출됨 (rc $rc/$(reason))"; }
jq -e '.baseline_source=="user-confirmed-unaffected"' .agent-work/units/02-unit/contract/contract.json >/dev/null || fail "R16: 사용자 확정 baseline 의 출처가 기록되지 않음"
# 검증 계약·리뷰 계약 버전이 바뀌면 이전 PASS·APPROVE 는 현재 계약의 것이 아니다
( source "$LOADER"; consensus_pass_current design && consensus_pass_current impl && impl_approval_current && all_units_done ) || fail "R16: 전제(현재 계약에서 PASS·APPROVE·DONE 유효) 실패"
sed -i.bak "s/^VALIDATOR_CONTRACT_VERSION=.*/VALIDATOR_CONTRACT_VERSION=$((VC + 1))/" "$RUNTIME_LIB" && rm -f "$RUNTIME_LIB.bak"
( source "$LOADER"; consensus_pass_current design || consensus_pass_current impl || consensus_stage_accepted impl ) && fail "R16: 검증 계약 버전이 바뀌었는데 이전 PASS 가 유효로 판정됨"
cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"
sed -i.bak "s/^REVIEWER_CONTRACT_VERSION=.*/REVIEWER_CONTRACT_VERSION=$((RC + 1))/" "$RUNTIME_LIB" && rm -f "$RUNTIME_LIB.bak"
( source "$LOADER"; impl_approval_current ) && fail "R16: 리뷰어 계약 버전이 바뀌었는데 이전 APPROVE 가 유효로 판정됨"
cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"
pass "R16: done.json v1·포맷만 맞춘 위조·계약 버전이 다른 PASS/APPROVE 는 재사용되지 않고, 과거 unit 은 명시적 baseline 확정 뒤에만 이어진다"

# ===== R13: design PASS 뒤 scope=impl 순수 구현 결정 → design 검증자 0회 =====
restore_rv
bash .claude/skills/feature/scripts/consensus-loop.sh design > "$TMP/c.log" 2>&1 || fail "R13: 전제(design PASS 재사용) 실패"
echo '- [USER-QUESTION][scope=impl] unit 04 scope 에 테스트 파일을 추가하는가 → 추가한다' >> .agent-work/decisions.md
: > "$MOCK_LOG"
bash .claude/skills/feature/scripts/consensus-loop.sh design > "$TMP/c.log" 2>&1 || { tail -10 "$TMP/c.log"; fail "R13: design 루프 실패"; }
[ "$(calls validator)" -eq 0 ] && grep -q '기존 PASS 체크포인트 재사용' "$TMP/c.log" || fail "R13: scope=impl 결정이 design 검증자를 다시 부름"
bash .claude/skills/feature/scripts/consensus-loop.sh impl > "$TMP/c.log" 2>&1 || { tail -10 "$TMP/c.log"; fail "R13: impl 루프 실패"; }
[ "$(calls 'validator impl')" -eq 1 ] && [ "$(calls 'validator design')" -eq 0 ] || fail "R13: impl 만 재검증되지 않음: $(paste -sd'|' "$MOCK_LOG")"
grep -q 'unit 04 scope 에 테스트 파일' .agent-work/reviews/user-decisions-impl.md || fail "R13: impl 검증자 입력에 scope=impl 결정이 없음"
grep -q 'unit 04 scope 에 테스트 파일' .agent-work/reviews/user-decisions-design.md && fail "R13: design 검증자 입력에 scope=impl 결정이 들어감(단계 격리 위반)"
pass "R13: scope=impl 순수 구현 결정은 design 재검증 0회, impl 만 갱신"

# ===== R14/R15: 늦게 나온 제품 요구 — request.md append + scope=design + design 절 수정 =====
fresh; touch "$MOCK_STATE/undecided-04"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] || fail "R14: 전제(unit 04 UNDECIDED, pending gap) 실패 (rc $rc/$(reason))"
printf '\n## 요구 변경/추가\n- 2026-11-10 — 환불 승인·취소 승인 요청 Slack 에도 사유를 표시한다. 원 요구 "접근 권한 요청만 Slack 사유 표시"를 이 두 유형에 한해 대체한다. 리마인드 알림은 제외(원 요구 유지).\n' >> .agent-work/request.md
echo '- [USER-QUESTION][scope=design] 환불 승인·취소 승인 요청 Slack 에도 사유를 넣는가 → 넣는다(리마인드 제외)' >> .agent-work/decisions.md
set_section design.md D04 'design of unit 04 — 환불 승인·취소 승인 요청에도 사유 표시(리마인드 제외)'
set_section implementation.md 04 'what unit 04 does + 승인 요청 사유 표시'
# 전역 입력(request.md·묶이지 않은 결정)이 바뀌었으므로 완료된 unit 의 영향도 확정해야 한다 — 확정은 재합의로 문서가 확정된 뒤의 계약 지문에 묶이므로
# 먼저 재합의(design → impl)가 돌고 worker 진입에서 멈춘 다음, 러너가 내준 지문으로 확정한다(재실행은 PASS 재사용 — 검증자 0회).
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNIT_CONTRACT_IMPACT_REQUIRED ] && [ -z "$(workers)" ] || { tail -30 "$TMP/run.log"; fail "R14: 재합의 뒤 영향 확정 요구로 멈추지 않음 (rc $rc/$(reason))"; }
[ "$(calls 'validator design')" -eq 1 ] && [ "$(calls 'validator impl')" -eq 1 ] || fail "R14: 정상 design → impl 재합의(각 1회)가 아님: $(paste -sd'|' "$MOCK_LOG")"
impact '[]' '["01-unit","02-unit","03-unit"]'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R14: 제품 요구 추가 뒤 실행이 DONE 이 아님 (rc $rc/$(reason))"; }
[ "$(calls validator)" -eq 0 ] || fail "R14: 영향 확정 뒤 재실행이 검증자를 다시 부름: $(paste -sd'|' "$MOCK_LOG")"
grep -q '환불 승인·취소 승인 요청 Slack 에도 사유를 넣는가' .agent-work/reviews/user-decisions-design.md || fail "R14: design 검증자 입력(user-decisions-design.md)에 최신 scope=design 결정이 없음"
grep -q 'user-decisions-design.md' "$MOCK_STATE/validator-prompt-design.txt" || fail "R14: design 검증자 프롬프트가 결정 파일을 입력으로 주지 않음"
[ "$( ( source "$LOADER"; consensus_user_decision_lines design ) )" = "$(tail -n +2 .agent-work/reviews/user-decisions-design.md)" ] || fail "R14: 검증자에게 준 결정 집합과 지문에 들어가는 결정 집합이 다름"
for t in design impl; do
  grep -q '요구 변경/추가' "$MOCK_STATE/validator-prompt-$t.txt" && grep -q '명시한 대상·범위 안에서만' "$MOCK_STATE/validator-prompt-$t.txt" \
    && grep -q '원 요구가 그대로 기준' "$MOCK_STATE/validator-prompt-$t.txt" && grep -q '주장만으로는 옛 요구가 대체되지 않는다' "$MOCK_STATE/validator-prompt-$t.txt" \
    || fail "R15: $t 검증자 프롬프트에 '뒤 요구는 명시한 범위에서만 대체, 범위 밖은 원 요구 유지' 규칙이 없음"
done
[ "$(jq -r .next_step .agent-work/doc-gap-resume.json)" = SUPERSEDED ] || fail "R14: 재합의 뒤 옛 pending gap 이 SUPERSEDED 로 남지 않음($(jq -r .next_step .agent-work/doc-gap-resume.json))"
[ "$(workers)" = "worker 04-unit" ] && block 04 'UNIT TURN' | grep -qx 'kind=RESUME' && block 04 'CHANGED CONTRACT' | grep -q '^+design of unit 04 — 환불 승인·취소 승인 요청에도 사유 표시(리마인드 제외)$' \
  || fail "R14: unit 04 가 변경 계약(RESUME + design 절 diff)으로 다시 돌지 않음: $(workers)"
( source "$LOADER"; consensus_pass_current design && consensus_pass_current impl ) || fail "R14: 재합의 뒤 PASS 가 현재 입력에 대해 유효하지 않음"
pass "R14/R15: 늦게 나온 제품 요구는 request.md 변경 기록 + scope=design 으로 design 검증자 입력에 들어가고, 옛 gap 체크포인트로 재합의를 건너뛰지 않는다"

# ===== R17: 리뷰 DOC_GAP 사용자 해결 예외는 그 gap 과 연결된 unit 의 approach 절 변경에만 적용된다 =====
fresh; touch "$MOCK_STATE/review-docgap"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] || { tail -20 "$TMP/run.log"; fail "R17: 전제(리뷰 DOC_GAP — 코드 위치 src/u04.txt) 실패 (rc $rc/$(reason))"; }
echo '- [USER-QUESTION][scope=impl][review-issue=R-01] 어느 방식인가 → a' >> .agent-work/decisions.md
set_section approach.md A04 'how unit 04 is built — [review-issue=R-01] 결정: a'   # gap 의 코드 위치(src/u04.txt)가 속한 unit 04 의 절 — 어느 gap 의 해결인지 tag 로 표시
cp -R .agent-work "$TMP/side/agent-work.r17"; for u in 01 02 03 04; do cp "src/u$u.txt" "$TMP/side/u$u.r17"; done
restore_r17() { mv .agent-work "$TMP/side/agent-work.r17.spent.$RANDOM"; cp -R "$TMP/side/agent-work.r17" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.r17" "src/u$u.txt"; done; }
# (a) 연결된 unit 의 approach 절만 바뀜 → 예외 적용: unit 워커 재실행 없이 review-gap 워커 → 리뷰 → DONE
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R17a: gap 과 연결된 unit 의 approach 절만 바뀌었는데 DONE 이 아님 (rc $rc/$(reason))"; }
[ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] || fail "R17a: review-gap 워커 1회(검증자·unit 워커 0회)가 아님: $(paste -sd'|' "$MOCK_LOG")"
[ "$( ( source "$LOADER"; unit_contract_status 04-unit ) )" = STALE ] && ( source "$LOADER"; unit_done_valid 04-unit && unit_done_valid 02-unit ) || fail "R17a: 연결된 unit 04 의 계약 변경이 gap 해결로 인정되지 않음"
# (b) 같은 해결에서 gap 과 무관한 unit 02 의 approach 절까지 고침 → 02 는 정상 stale. review-gap 워커·리뷰어를 부르기 전에 모델 0회로 멈춘다
restore_r17
set_section approach.md A02 'how unit 02 is built — gap 과 무관한 변경'
tree_before="$(tree_now)"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] || { tail -30 "$TMP/run.log"; fail "R17b: 무관한 unit 의 계약 변경이 DOC_GAP 예외로 덮임 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit: 02-unit\.' || fail "R17b: stale unit(02-unit 만)이 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
jq -r '.detail' .agent-work/run-state.json | grep -q 'approach.md#A02 — 어느 gap 의 해결인지 표시(tag) 없는 변경' || fail "R17b: 바뀐 approach 절·사유가 detail 에 구분돼 있지 않음: $(jq -r .detail .agent-work/run-state.json)"
[ "$(tree_now)" = "$tree_before" ] || fail "R17b: source 가 변경·원복됨"
# 사전 검사 실패는 체크포인트를 고정하지 않는다 — WAITING_USER 그대로, 수리 지문 없음, 후보 파일 잔재 없음
gap_state() { jq -r '[.next_step, .resolved_impl_fingerprint, .recorded_at] | join("|")' .agent-work/doc-gap-resume.json; }
r17_recorded="$(jq -r .recorded_at .agent-work/doc-gap-resume.json)"
[ "$(gap_state)" = "WAITING_USER||$r17_recorded" ] && [ ! -e .agent-work/.doc-gap-resume.candidate.json ] || fail "R17b: 사전 검사 실패 뒤 체크포인트가 WAITING_USER 가 아니거나 지문이 고정됨: $(gap_state)"
( source "$LOADER"; doc_gap_resolved_current ) && fail "R17b: 사전 검사 실패인데 해결 provenance 가 유효로 판정됨(지문이 먼저 고정됨)"
( source "$LOADER"; doc_gap_repair_preflight; [ "$?" -eq 2 ] && [ "$DOC_GAP_PREFLIGHT_KIND" = DOC_GAP_SCOPE_EXCEEDED ] ) || fail "R17b: 후보 상태 사전 검사가 범위 위반으로 판정하지 않음"
[ "$(gap_state)" = "WAITING_USER||$r17_recorded" ] || fail "R17b: 사전 검사 함수가 실제 체크포인트를 바꿈: $(gap_state)"
# 복구 ①: 무관한 절을 gap 발생 시점으로 되돌리면 **같은 체크포인트**에서 다시 평가돼 진행된다(체크포인트 삭제·재합의 없음)
set_section approach.md A02 'how unit 02 is built'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R17b: 무관한 절을 되돌렸는데 같은 체크포인트로 진행되지 않음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] || fail "R17b: 복구 뒤 review-gap 워커 1회(검증자·unit 워커 0회)가 아님: $(paste -sd'|' "$MOCK_LOG")"
[ "$(jq -r .recorded_at .agent-work/doc-gap-resume.json)" = "$r17_recorded" ] && [ "$(jq -r '.resolved_impl_fingerprint|length' .agent-work/doc-gap-resume.json)" -eq 64 ] || fail "R17b: 복구가 같은 체크포인트에서 이뤄지지 않았거나 수리 지문이 없음"
# (c) 연결된 unit 이어도 전역 입력이 같이 바뀌면 gap 해결로 설명되지 않는다
restore_r17
echo '- [USER-QUESTION][scope=impl] 공통 오류 응답 형식 → 기존 형식 유지' >> .agent-work/decisions.md
( source "$LOADER"; doc_gap_accept ) || fail "R17c: 전제(gap 수리) 실패"
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R17c: 전역 입력이 바뀌었는데 unit 04 완료가 gap 예외로 유지됨"
# (d) 같은 unit 의 다른 approach 절(B04 — gap 과 무관)까지 고침 → A04 에 tag 가 있어도 B04 변경은 덮이지 않는다
restore_r17
set_section approach.md B04 'second approach rule of the last unit — gap 과 무관하게 바뀐 계약'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] || { tail -30 "$TMP/run.log"; fail "R17d: 같은 unit 의 무관한 approach 절 변경이 DOC_GAP 예외로 덮임 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit: 04-unit\.' && jq -r '.detail' .agent-work/run-state.json | grep -q '\[review-issue=R-01\]' || fail "R17d: stale unit·필요한 tag 가 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
jq -r '.detail' .agent-work/run-state.json | grep -q 'approach.md#A04 — 연결된 gap tag 있음 / approach.md#B04 — 어느 gap 의 해결인지 표시(tag) 없는 변경' || fail "R17d: 절별 판정(A04 인정·B04 표시 없음)이 detail 에 구분돼 있지 않음: $(jq -r .detail .agent-work/run-state.json)"
[ "$(jq -r '.next_step + "|" + .resolved_impl_fingerprint' .agent-work/doc-gap-resume.json)" = "WAITING_USER|" ] || fail "R17d: 사전 검사 실패 뒤 체크포인트가 WAITING_USER 가 아니거나 지문이 고정됨"
# 복구 ②: gap 해결로 고친 절인데 표시만 빠졌으면 tag 를 적고 같은 체크포인트로 재실행
set_section approach.md B04 'second approach rule of the last unit — [review-issue=R-01] 결정 a 에 따라 바뀐 계약'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] \
  || { tail -30 "$TMP/run.log"; fail "R17d: tag 를 보완했는데 같은 체크포인트로 진행되지 않음 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
( source "$LOADER"; unit_done_valid 04-unit ) || fail "R17d: tag 보완 뒤 unit 04 의 A04·B04 변경이 해결로 인정되지 않음"
# (e) 연결된 unit 의 절이어도 어느 gap 의 해결인지 표시가 없으면 확정할 수 없다 → 자동 승인하지 않는다
restore_r17
set_section approach.md A04 'how unit 04 is built — 결정: a (tag 없음)'
( source "$LOADER"; doc_gap_accept ) || fail "R17e: 전제(gap 수리) 실패"
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R17e: gap tag 표시가 없는 approach 절 변경이 gap 해결로 인정됨"
# (f) new_file_roots 는 끝 슬래시가 있어도(src/gen/) 그 아래 파일을 가리킨 gap 과 연결된다. 접두만 같은 다른 디렉터리(src/generic/)는 아니다
printf '{"gaps":[{"tag":"review-issue=R-07","refs":["approach.md:L1-L1","src/gen/New.java:L3-L4"],"location":"src/gen/New.java:L3-L4"},{"tag":"review-issue=R-08","refs":[],"location":"src/generic/Other.java:L1-L1"}]}\n' > "$TMP/gaps.json"
for root in 'src/gen/' 'src/gen'; do
  uj_f="$(jq -nc --arg r "$root" '{scope:{files:[], new_file_roots:[$r]}}')"
  linked_f="$( ( source "$LOADER"; DOC_GAP_RESUME="$TMP/gaps.json"; _unit_gap_linked_tags "$uj_f" ) )"
  [ "$linked_f" = '["review-issue=R-07"]' ] \
    || fail "R17f: new_file_roots '$root' 아래 파일의 gap 이 연결되지 않거나 다른 디렉터리의 gap 이 연결됨"
done
pass "R17: 리뷰 DOC_GAP 예외는 gap 의 코드 위치가 속한 unit 의, gap tag 가 적힌 approach 절 변경에만 — 무관한 unit·같은 unit 의 다른 절·표시 없는 절·전역 변경은 stale(모델 0회로 중단, WAITING_USER 유지 → 절 원복·tag 보완 뒤 같은 체크포인트로 재개)"

# ===== R17p: gap ↔ 경로 — 구조화된 paths 와 옛 기록의 제한된 위치 해석 (함수 단위, 모델 호출 없음) =====
Q="src/main/java/com/example/app/domain/order/repository"
jq -n --arg q "$Q" '{version:1, new_file_roots:["src/gen/"], files:["src/main/resources/db/migration/V81__notification_receiver_history_deleted.sql",
  ($q + "/OrderReadRepository.java"), ($q + "/OrderTrackingRepository.java"), "src/a/X.java", "src/b/Y.java", "src/dup/one/Same.java", "src/dup/two/Same.java", "src/a:b/Colon.java"]}' > "$TMP/p-scope.json"
jq -n --arg q "$Q" '{gaps:[
  {tag:"L1", location:"src/main/resources/db/migration/V81__notification_receiver_history_deleted.sql:L34-L41 (review-issue assignee-purpose-backfill)"},
  {tag:"L2", location:($q + "/OrderReadRepository.java:L79-L89,L168-L202,L635-L638 / OrderTrackingRepository.java:L127-L138 (review-issue order-tracking-repository-contract)")},
  {tag:"L3", location:"src/a/X.java:L1-L2, src/b/Y.java:L4-L8"},
  {tag:"L4", location:"src/a/X.java"},
  {tag:"L5", location:"src/a:b/Colon.java:L3-L4"},
  {tag:"L6", location:"Same.java:L1-L2"},
  {tag:"L7", location:"Nope.java:L1"},
  {tag:"L8", location:"Same.java 어딘가 (설명) / ../etc/passwd", paths:["src/gen/New.java"]},
  {tag:"L9", refs:["approach.md:L1-L1", "src/generic/Other.java:L1-L1"], location:"src/generic/Other.java:L1-L1"},
  {tag:"L10", location:"등록 흐름 전반 (설명)"}]}' > "$TMP/p-gaps.json"
plinks() { ( source "$LOADER"; DOC_GAP_RESUME="$TMP/p-gaps.json"; UNITS_MANIFEST_LOCK="$TMP/none.json"; UNITS_MANIFEST_FILE="$TMP/none.json"; SCOPE_MANIFEST_OVERRIDE="$TMP/p-scope.json" doc_gap_links ); }
plinked() { ( source "$LOADER"; DOC_GAP_RESUME="$TMP/p-gaps.json"; UNITS_MANIFEST_LOCK="$TMP/none.json"; UNITS_MANIFEST_FILE="$TMP/none.json"; SCOPE_MANIFEST_OVERRIDE="$TMP/p-scope.json" _unit_gap_linked_tags "$1" ); }
PL="$(plinks)" || fail "R17p: doc_gap_links 실행 실패"
pl() { jq -c --arg t "$1" '.[] | select(.tag==$t) | '"$2" <<< "$PL"; }
[ "$(pl L1 '.paths')" = '["src/main/resources/db/migration/V81__notification_receiver_history_deleted.sql"]' ] && [ "$(pl L1 '.unresolved')" = '[]' ] || fail "R17p: 끝의 ' (review-issue …)' 설명을 떼고 경로를 얻지 못함: $(pl L1 .)"
[ "$(pl L2 '.paths')" = "[\"$Q/OrderReadRepository.java\",\"$Q/OrderTrackingRepository.java\"]" ] && [ "$(pl L2 '.unresolved')" = '[]' ] \
  || fail "R17p: ' / ' 로 나뉜 파일·',L168-L202' 범위·유일한 basename 을 해석하지 못함(feature 073 원문): $(pl L2 .)"
[ "$(pl L3 '.paths')" = '["src/a/X.java","src/b/Y.java"]' ] && [ "$(pl L4 '.paths')" = '["src/a/X.java"]' ] || fail "R17p: ', ' 로 이어진 파일·줄 번호 없는 완전 경로 해석 실패: $(pl L3 .) $(pl L4 .)"
[ "$(pl L5 '.paths')" = '["src/a:b/Colon.java"]' ] || fail "R17p: 경로 안의 ':' 를 첫 위치에서 잘랐다: $(pl L5 .)"
[ "$(pl L6 '.paths')" = '[]' ] && [ "$(pl L6 '.unresolved[0].candidates')" = '["src/dup/one/Same.java","src/dup/two/Same.java"]' ] || fail "R17p: 둘 이상과 맞는 basename 이 unresolved(후보 2)로 남지 않음: $(pl L6 .)"
[ "$(pl L7 '.paths')" = '[]' ] && [ "$(pl L7 '.unresolved[0] | [.token, (.candidates|length)]')" = '["Nope.java",0]' ] || fail "R17p: 어디에도 없는 basename 이 unresolved(후보 0)로 남지 않음: $(pl L7 .)"
[ "$(pl L8 '[.structured, .paths, .unresolved]')" = '[true,["src/gen/New.java"],[]]' ] || fail "R17p: paths 가 있는 기록이 location 을 읽었다(구조화 경로만 써야 한다): $(pl L8 .)"
[ "$(pl L10 '.paths')" = '[]' ] && [ "$(pl L10 '.unresolved | length')" -eq 1 ] || fail "R17p: 경로가 없는 자유 문자열 위치가 unresolved 로 남지 않음: $(pl L10 .)"
uj() { jq -nc --argjson f "$1" --argjson r "$2" '{scope:{files:$f, new_file_roots:$r}}'; }
[ "$(plinked "$(uj "[\"$Q/OrderTrackingRepository.java\"]" '[]')")" = '["L2"]' ] || fail "R17p: 여러 파일 중 하나만 scope 안인 gap 이 연결되지 않음"
[ "$(plinked "$(uj '["src/dup/one/Same.java"]' '[]')")" = '[]' ] && [ "$(plinked "$(uj '["src/dup/two/Same.java"]' '[]')")" = '[]' ] || fail "R17p: 모호한 basename 이 unit 별로 따로 맞춰져 연결됨(잘못된 복수 연결)"
[ "$(plinked "$(uj '[]' '["src/gen/"]')")" = '["L8"]' ] && [ "$(plinked "$(uj '[]' '["src/gen"]')")" = '["L8"]' ] || fail "R17p: new_file_roots 경계 — src/gen 아래 gap 만 연결돼야 한다(src/generic 은 아님)"
[ "$(plinked "$(uj '["src/zzz/Unrelated.java"]' '[]')")" = '[]' ] || fail "R17p: 어느 경로도 scope 안이 아닌 unit 에 gap 이 연결됨(fail-open)"
# 리뷰 gap 기록: code_refs 가 같은 공용 규칙으로 paths 가 된다. 워커 gap 기록: location 원문 + paths 를 모두 남긴다
printf '{"issues":[{"id":"R-09","action":"DOC_GAP","user_question":"q","options":["a","b"],"basis_refs":["approach.md:L1-L1"],"code_refs":["src/a:b/Colon.java:L3-L4","./src/a/X.java:L1-L2,L9-L9","src/a/X.java:L20-L21"],"impact":"i"}]}\n' > "$TMP/p-review.json"
[ "$(jq -c "$( ( source "$LOADER"; printf '%s' "$JQ_PATH_DEFS" ) )"'[.issues[].code_refs[] | code_ref_path | select(plain_file_path)] | unique' "$TMP/p-review.json")" = '["src/a/X.java","src/a:b/Colon.java"]' ] || fail "R17p: code_refs → paths 정규화 불일치"
# worker_result_valid 와 스키마: paths 계약
wr() { printf '{"status":"UNDECIDED","undecided":[{"kind":"DOC_GAP","location":"자유 설명","decision_needed":"q","options":["a","b"]%s}],"delegated_choices":[],"tests":[],"context_updates":{"upsert":[],"remove":[]}}\n' "$1" > "$TMP/p-result.json"; }
wr_valid() { ( source "$LOADER"; worker_result_valid "$TMP/p-result.json" ); }
wr_schema() { [ "$( ( source "$LOADER"; json_schema_violations "$SKILL_SRC/schemas/worker-result.schema.json" "$TMP/p-result.json" ) )" = '[]' ]; }
wr ',"paths":["src/u01.txt","src/a:b/Colon.java"]'; wr_valid && wr_schema || fail "R17p: 정상 paths 가 거부됨(검사기·스키마)"
for bad in '' ',"paths":[]' ',"paths":[""]' ',"paths":[1]' ',"paths":"src/u01.txt"'; do
  wr "$bad"; wr_valid && fail "R17p: worker_result_valid 가 잘못된 paths 형태를 수용: ${bad:-(paths 없음)}"; wr_schema && fail "R17p: 스키마가 잘못된 paths 형태를 수용: ${bad:-(paths 없음)}"
done
for bad in '["/abs/X.java"]' '["../X.java"]' '["./src/u01.txt"]' '["src/*.java"]' '["src/u0?.txt"]' '["src/u01.txt","src/u01.txt"]' '["src/dir/"]' '["src//u01.txt"]'; do
  wr ",\"paths\":$bad"; wr_valid && fail "R17p: worker_result_valid 가 비정규 경로를 수용: $bad"
done
wr ',"paths":["src/u01.txt"]'; [ -z "$( ( source "$LOADER"; worker_undecided_path_violations "$TMP/p-result.json" ) )" ] || fail "R17p: 실재하는 파일 경로가 위반으로 판정됨"
wr ',"paths":["src"]'; ( source "$LOADER"; worker_undecided_path_violations "$TMP/p-result.json" ) | grep -q '^1:src:디렉터리' || fail "R17p: 디렉터리 경로가 거부되지 않음"
wr ',"paths":["src/ghost/Invented.java"]'; ( source "$LOADER"; worker_undecided_path_violations "$TMP/p-result.json" ) | grep -q '^1:src/ghost/Invented.java:' || fail "R17p: 실재하지 않고 범위 밖인(지어낸) 경로가 거부되지 않음"
wr ',"paths":["src/gen/New.java"]'; [ -z "$( ( source "$LOADER"; SCOPE_MANIFEST_OVERRIDE="$TMP/p-scope.json" worker_undecided_path_violations "$TMP/p-result.json" ) )" ] || fail "R17p: new_file_roots 아래의 신규 파일 경로가 거부됨"
# (리뷰 반영) 옛 리뷰 gap 의 refs 는 basis_refs + code_refs 다 — 계약 근거 파일(basis)이 gap 의 코드 위치로 섞여 무관한 unit 이 연결되면 안 된다
[ "$(pl L9 '.paths')" = '["src/generic/Other.java"]' ] || fail "R17p: refs 의 문서 참조가 경로로 섞임: $(pl L9 .)"
jq -n '{issues:[{id:"R-31",action:"DOC_GAP",basis_refs:["src/b/Y.java:L1-L9"],code_refs:["src/a/X.java:L8-L12","src/a:b/Colon.java:L1-L2,L5-L6"]},
                {id:"R-32",action:"DOC_GAP",basis_refs:["src/b/Y.java:L1-L9"],code_refs:["src/a/X.java:L8-L12"]}]}' > "$TMP/p-orig-review.json"
p_sha="$( ( source "$LOADER"; sha256_stdin < "$TMP/p-orig-review.json" ) )"
jq -n --arg r "$TMP/p-orig-review.json" --arg sha "$p_sha" '{origin:"review", review:$r, review_sha256:$sha, gaps:[
  {key:"R-31", tag:"B1", refs:["src/b/Y.java:L1-L9","src/a/X.java:L8-L12"], location:"코드 위치가 아닌 설명"},
  {key:"R-99", tag:"B2", refs:["src/b/Y.java:L1-L9","src/a/X.java:L8-L12"], location:"src/a/X.java:L8-L12"}]}' > "$TMP/p-gaps-review.json"
plinks_r() { ( source "$LOADER"; DOC_GAP_RESUME="$1"; UNITS_MANIFEST_LOCK="$TMP/none.json"; UNITS_MANIFEST_FILE="$TMP/none.json"; SCOPE_MANIFEST_OVERRIDE="$TMP/p-scope.json" doc_gap_links ); }
PLR="$(plinks_r "$TMP/p-gaps-review.json")" || fail "R17p: doc_gap_links(옛 리뷰 gap) 실행 실패"
[ "$(jq -c '.[] | select(.tag=="B1") | [.paths, .unresolved]' <<< "$PLR")" = '[["src/a/X.java","src/a:b/Colon.java"],[]]' ] \
  || fail "R17p: 내용이 확인된 원본 리뷰의 code_refs 를 쓰지 않았거나 basis_refs(src/b/Y.java)가 섞임: $(jq -c '.[] | select(.tag=="B1")' <<< "$PLR")"
[ "$(jq -c '.[] | select(.tag=="B2") | .paths' <<< "$PLR")" = '["src/a/X.java"]' ] || fail "R17p: 원본 리뷰에 그 id 가 없는 gap 이 location 해석으로 돌아가지 않았거나 basis_refs 가 섞임: $(jq -c '.[] | select(.tag=="B2")' <<< "$PLR")"
jq '.review_sha256="0000"' "$TMP/p-gaps-review.json" > "$TMP/p-gaps-review-bad.json"   # 원본 리뷰가 기록 당시 내용이 아님 → code_refs 를 믿지 않고 location 만
PLR="$(plinks_r "$TMP/p-gaps-review-bad.json")" || fail "R17p: doc_gap_links(해시 불일치) 실행 실패"
[ "$(jq -c '.[] | select(.tag=="B1") | [.paths, (.unresolved|length)]' <<< "$PLR")" = '[[],1]' ] && [ "$(jq -c '.[] | select(.tag=="B2") | .paths' <<< "$PLR")" = '["src/a/X.java"]' ] \
  || fail "R17p: 해시가 맞지 않는 리뷰의 code_refs 를 썼거나 location 해석이 틀림: $(jq -c . <<< "$PLR")"
( source "$LOADER"; DOC_GAP_RESUME="$TMP/p-gaps-review.json"; UNITS_MANIFEST_LOCK="$TMP/none.json"; UNITS_MANIFEST_FILE="$TMP/none.json"; SCOPE_MANIFEST_OVERRIDE="$TMP/p-scope.json"
  [ "$(_unit_gap_linked_tags "$(jq -nc '{scope:{files:["src/b/Y.java"],new_file_roots:[]}}')")" = '[]' ] ) || fail "R17p: 계약 근거(basis_refs) 파일만 가진 unit 에 리뷰 gap 이 연결됨"
# (리뷰 반영) 분류: 유효하지 않은 unit 이 없어도 수리(repair)에서는 **현재 gap** 의 위치 미확정이 중단 사유다. prior gap 의 미확정·repair 가 아닌 재검사는 통과
pdiag() { jq -nc --argjson prior "$1" '{stale:[], unresolved:[{tag:"worker-gap=review-gap#2", key:"review-gap#2", prior:$prior, location:"Missing.java:L1-L2", unresolved:[{token:"Missing.java", candidates:[]}]}]}'; }
( source "$LOADER"; doc_gap_diagnosis_classify "$(pdiag false)" repair; [ "$?" -eq 2 ] && [ "$DOC_GAP_PREFLIGHT_KIND" = DOC_GAP_LOCATION_UNRESOLVED ] && printf '%s' "$DOC_GAP_PREFLIGHT_DETAIL" | grep -q '"Missing.java" 후보 없음' ) \
  || fail "R17p: stale unit 이 없으면 현재 gap 의 위치 미확정이 수리를 통과함"
( source "$LOADER"; doc_gap_diagnosis_classify "$(pdiag true)" repair ) || fail "R17p: 앞서 해결된 gap(prior)의 위치 미확정만으로 수리가 막힘(정상 재개 호환 깨짐)"
( source "$LOADER"; doc_gap_diagnosis_classify "$(pdiag false)" ) || fail "R17p: 이미 고정된 체크포인트의 재검사(repair 아님)가 stale unit 없이 막힘"
pass "R17p: 새 기록은 paths 만, 옛 기록은 코드 위치(검증된 원본 리뷰의 code_refs → location)의 제한된 해석 — basis_refs 는 연결 근거가 아니다(설명·' / '·',L범위'·경로 안 ':'), basename 은 유일할 때만 — 모호·없음·자유 문자열은 unresolved. paths 계약은 검사기·스키마가 함께 본다"

# ===== R20: 지어낸 경로의 미결정은 gap 체크포인트를 만들지 않는다 =====
fresh; touch "$MOCK_STATE/undecided-ghost-04"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -f .agent-work/doc-gap-resume.json ] || { tail -20 "$TMP/run.log"; fail "R20: 실재하지 않는 경로의 미결정이 체크포인트로 기록됐거나 다른 사유로 끝남 (rc $rc/$(reason))"; }
jq -r '.detail' .agent-work/run-state.json | grep -q 'WORKER_UNDECIDED_PATHS_INVALID' && jq -r '.detail' .agent-work/run-state.json | grep -q 'src/ghost/Invented.java' || fail "R20: 거부 사유(경로)가 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
rc="$(run_runner)"; [ "$rc" -eq 2 ] && [ "$(reason)" = WORKER_OUTCOME_UNCERTAIN ] && [ ! -s "$MOCK_LOG" ] || fail "R20: 재실행이 워커를 자동 재호출함 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"
pass "R20: 지어낸 경로(실재하지 않고 범위 밖)의 미결정은 수용하지 않는다 — gap 체크포인트 없음, 자동 재호출 없음"

# ===== R19: feature 073 축약 재현 — 리뷰 gap 2건 해결 → review-gap 워커의 새 미결정 2건 → 뒤 unit scope =====
# (073 의 unit 04 / 05·06 ↔ 이 픽스처의 unit 02 / 03·04)
fresh; touch "$MOCK_STATE/review-docgap2"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] && [ "$(jq -c '[.gaps[] | [.tag, .paths]]' .agent-work/doc-gap-resume.json)" = '[["review-issue=R-01",["src/u02.txt"]],["review-issue=R-02",["src/u02.txt"]]]' ] \
  || { tail -20 "$TMP/run.log"; fail "R19: 전제(리뷰 DOC_GAP 2건 — 구조화 경로 src/u02.txt) 실패 (rc $rc/$(reason)): $(jq -c .gaps .agent-work/doc-gap-resume.json 2>/dev/null)"; }
echo '- [USER-QUESTION][scope=impl][review-issue=R-01] 어느 방식인가 → a' >> .agent-work/decisions.md
echo '- [USER-QUESTION][scope=impl][review-issue=R-02] 어느 순서인가 → b' >> .agent-work/decisions.md
set_section approach.md A02 'how unit 02 is built — [review-issue=R-01] 결정: a / [review-issue=R-02] 결정: b'
touch "$MOCK_STATE/gap-undecided"
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = UNDECIDED ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ -z "$(workers)" ] || { tail -30 "$TMP/run.log"; fail "R19: 전제(review-gap 워커가 새 미결정 2건) 실패 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
jq -e '.origin=="worker" and .unit_id=="" and .next_step=="WAITING_USER" and .resolved_impl_fingerprint==""
       and ([.gaps[].tag]==["worker-gap=review-gap#1","worker-gap=review-gap#2"])
       and .gaps[0].paths==["src/u03.txt","src/u02.txt"] and (.gaps[0].location|test("registration-link\\)$")) and .gaps[1].paths==["src/u04.txt"]
       and ([.prior_gaps[] | [.tag, .paths, (.review_sha256|length)]]==[["review-issue=R-01",["src/u02.txt"],64],["review-issue=R-02",["src/u02.txt"],64]])' .agent-work/doc-gap-resume.json >/dev/null \
  || fail "R19: 새 gap 체크포인트에 location 원문·paths 또는 앞 gap 2건(prior_gaps — paths 포함)이 없음: $(cat .agent-work/doc-gap-resume.json)"
cp -R .agent-work "$TMP/side/agent-work.r19"; for u in 01 02 03 04; do cp "src/u$u.txt" "$TMP/side/u$u.r19"; done
restore_r19() { mv .agent-work "$TMP/side/agent-work.r19.spent.$RANDOM"; cp -R "$TMP/side/agent-work.r19" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.r19" "src/u$u.txt"; done; cp "$TMP/side/config.good.sh" "$CFG"; cp "$TMP/side/runtime.good.sh" "$RUNTIME_LIB"; }
r19_answer() { # 사용자 역할: 두 gap 의 답 + 각 gap 의 코드가 속한 unit 의 approach 절에 tag
  echo '- [USER-QUESTION][scope=impl][worker-gap=review-gap#1] 등록 링크 계약 → a' >> .agent-work/decisions.md
  echo '- [USER-QUESTION][scope=impl][worker-gap=review-gap#2] 알림 분류 기준 → b' >> .agent-work/decisions.md
  set_section approach.md A03 'how unit 03 is built — [worker-gap=review-gap#1] 결정: a'
  set_section approach.md A04 'how unit 04 is built — [worker-gap=review-gap#2] 결정: b'
}
gap_step() { jq -r '.next_step + "|" + .resolved_impl_fingerprint' .agent-work/doc-gap-resume.json; }
r19_refused() { # 사례 기대-사유 — 모델 0회, 체크포인트 불변(WAITING_USER, 지문 없음)
  [ "$(reason)" = "$2" ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap_step)" = "WAITING_USER|" ] \
    || { tail -20 "$TMP/run.log"; fail "R19$1: 안전 정지가 아님 — 기대 $2/모델 0회/WAITING_USER, 실제 $(reason)/$(paste -sd'|' "$MOCK_LOG")/$(gap_step): $(jq -r .detail .agent-work/run-state.json)"; }
}
# (a) 답 + tag → 앞 unit(02 — prior gap)·뒤 unit(03·04 — 이번 gap) 전부 유효, review-gap 워커 1회, unit 워커·검증자·디자이너 0회
r19_answer
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R19a: 답·tag 를 적었는데 DONE 이 아님 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] && [ "$(calls fixer)" -eq 0 ] || fail "R19a: review-gap 워커 1회(unit 워커·검증자·디자이너 0회)가 아님: $(paste -sd'|' "$MOCK_LOG")"
for u in 01 02 03 04; do ( source "$LOADER"; unit_done_valid "$u-unit" ) || fail "R19a: unit $u 완료가 유효하지 않음"; done
( source "$LOADER"; [ "$(doc_gap_prior_valid_tags)" = '["review-issue=R-01","review-issue=R-02"]' ] ) || fail "R19a: 앞 리뷰 gap 2건(prior_gaps)이 계속 인정되지 않음"
jq -e '.worker_run.state=="DONE" and (.worker_run.result_sha256|length)==64' .agent-work/doc-gap-resume.json >/dev/null || fail "R19a: 이 gap 의 review-gap 워커 실행 기록(DONE)이 없음"
# (b) tag 누락 → 고정 전 사전 검사에서 멈춘다(WAITING_USER, 모델 0회). 후보 잔재가 있어도 검사를 건너뛰지 않는다. tag 보완 뒤 같은 체크포인트로 진행
restore_r19; r19_answer
set_section approach.md A03 'how unit 03 is built — 결정: a (tag 없음)'
recorded="$(jq -r .recorded_at .agent-work/doc-gap-resume.json)"
rc="$(run_runner)"; [ "$rc" -eq 2 ] || fail "R19b: tag 누락이 NEED_USER 가 아님 (rc $rc)"
r19_refused b DOC_GAP_SCOPE_EXCEEDED
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit: 03-unit\.' && jq -r '.detail' .agent-work/run-state.json | grep -q 'approach.md#A03 — 어느 gap 의 해결인지 표시(tag) 없는 변경' \
  || fail "R19b: 바뀐 unit·절이 detail 에 구분돼 있지 않음: $(jq -r .detail .agent-work/run-state.json)"
# 후보 검사 중 강제 종료를 흉내낸다: '통과한 것처럼 보이는' 후보 파일을 남겨도 다음 실행은 체크포인트(WAITING_USER)에서 다시 검사한다
jq --arg fp "$( ( source "$LOADER"; consensus_pass_fingerprint impl ) )" '.resolved_impl_fingerprint=$fp | .next_step="WORKER_PENDING"' .agent-work/doc-gap-resume.json > .agent-work/.doc-gap-resume.candidate.json
rc="$(run_runner)"; r19_refused b2 DOC_GAP_SCOPE_EXCEEDED
set_section approach.md A03 'how unit 03 is built — [worker-gap=review-gap#1] 결정: a'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] \
  || { tail -30 "$TMP/run.log"; fail "R19b: tag 를 보완했는데 같은 체크포인트로 진행되지 않음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ "$(jq -r .recorded_at .agent-work/doc-gap-resume.json)" = "$recorded" ] || fail "R19b: 복구가 같은 체크포인트(recorded_at)에서 이뤄지지 않음"
# (c) 복구 거부 — 전부 모델 0회, 체크포인트는 WAITING_USER 그대로
restore_r19; r19_answer   # c1 위치 모호함: paths 없는 옛 기록 + 어디에도 맞지 않는 위치 → 범위 위반과 다른 사유
jq 'del(.gaps[].paths) | .gaps[1].location="Nowhere.java:L1-L2 (설명)" | .gaps[1].refs=[.gaps[1].location]' .agent-work/doc-gap-resume.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/doc-gap-resume.json
rc="$(run_runner)"; r19_refused c1 DOC_GAP_LOCATION_UNRESOLVED
jq -r '.detail' .agent-work/run-state.json | grep -q '"Nowhere.java" 후보 없음' && jq -r '.detail' .agent-work/run-state.json | grep -q 'approach.md#A04 — tag \[worker-gap=review-gap#2\] 가 적혀 있지만 그 gap 의 위치를 확정할 수 없음' \
  || fail "R19c1: 위치 미확정의 원문·후보·해당 절이 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
restore_r19; r19_answer   # c1' 같은 옛 기록이라도 위치가 해석되면(073 형태 문자열) 그대로 진행된다
jq 'del(.gaps[].paths)' .agent-work/doc-gap-resume.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/doc-gap-resume.json
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ -z "$(workers)" ] || { tail -30 "$TMP/run.log"; fail "R19c1': paths 없는 옛 체크포인트(073 형태 위치)가 해석·진행되지 않음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
restore_r19; r19_answer   # c2 밑바탕(impl consensus PASS) 변조
jq '.input_fingerprint="tampered"' .agent-work/consensus-impl.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/consensus-impl.json
rc="$(run_runner)"; [ "$rc" -eq 1 ] && [ "$(status)" = ENV_ERROR ] && [ ! -s "$MOCK_LOG" ] && [ "$(gap_step)" = "WAITING_USER|" ] || fail "R19c2: 밑바탕 변조가 모델 0회 안전 정지가 아님 (rc $rc/$(status)/$(gap_step))"
restore_r19; r19_answer   # c3 앞 gap 의 원본 리뷰 내용 변조 → 그 해결로 unit 02 를 덮지 않는다
printf '\n' >> "$(jq -r '.prior_gaps[0].review' .agent-work/doc-gap-resume.json)"
rc="$(run_runner)"; r19_refused c3 DOC_GAP_SCOPE_EXCEEDED
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit: 02-unit\.' || fail "R19c3: 원본 리뷰가 달라진 앞 gap 의 unit(02)이 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
restore_r19; r19_answer   # c4 앞 gap 의 답(decisions.md 기존 줄) 수정
sed -i.bak 's/\[review-issue=R-01\] 어느 방식인가 → a/[review-issue=R-01] 어느 방식인가 → b/' .agent-work/decisions.md && rm -f .agent-work/decisions.md.bak
rc="$(run_runner)"; r19_refused c4 DOC_GAP_SCOPE_EXCEEDED
restore_r19; r19_answer   # c5 source tree 변경
echo 'outside edit' >> src/u01.txt
rc="$(run_runner)"; r19_refused c5 DOC_GAP_SOURCE_CHANGED
restore_r19; r19_answer   # c6 gap 과 무관한 unit 의 절 변경
set_section approach.md A01 'how unit 01 is built — gap 과 무관한 변경'
rc="$(run_runner)"; r19_refused c6 DOC_GAP_SCOPE_EXCEEDED
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit: 01-unit\.' || fail "R19c6: 무관한 unit(01 만)이 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
restore_r19   # c7 (리뷰 반영) 유효하지 않은 unit 이 없어도 현재 gap 의 위치가 미확정이면 수리를 승인하지 않는다 — gap#2 의 절(A04)은 건드리지 않아 stale unit 0
echo '- [USER-QUESTION][scope=impl][worker-gap=review-gap#1] 등록 링크 계약 → a' >> .agent-work/decisions.md
echo '- [USER-QUESTION][scope=impl][worker-gap=review-gap#2] 알림 분류 기준 → b' >> .agent-work/decisions.md
set_section approach.md A03 'how unit 03 is built — [worker-gap=review-gap#1] 결정: a'
jq 'del(.gaps[].paths) | .gaps[1].location="Nowhere.java:L1-L2 (설명)" | .gaps[1].refs=[.gaps[1].location]' .agent-work/doc-gap-resume.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/doc-gap-resume.json
rc="$(run_runner)"; r19_refused c7 DOC_GAP_LOCATION_UNRESOLVED
jq -r '.detail' .agent-work/run-state.json | grep -q '유효하지 않은 완료 unit 은 없다' && jq -r '.detail' .agent-work/run-state.json | grep -q '"Nowhere.java" 후보 없음' \
  || fail "R19c7: stale unit 없는 위치 미확정의 원문·후보가 detail 에 없음: $(jq -r .detail .agent-work/run-state.json)"
# (d) 이 수정 이전에 고정된 체크포인트(WORKER_PENDING + paths 없음 + 정상 지문)는 reset 없이 재검증·재개된다. 고정 뒤 문서를 고치면 새 지문을 발급하지 않는다
restore_r19; r19_answer
( source "$LOADER"; doc_gap_accept ) || fail "R19d: 전제(옛 흐름의 지문 고정) 실패"
jq 'del(.gaps[].paths) | del(.prior_gaps[].paths)' .agent-work/doc-gap-resume.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/doc-gap-resume.json
cp -R .agent-work "$TMP/side/agent-work.r19d"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ -z "$(workers)" ] && [ "$(calls validator)" -eq 0 ] \
  || { tail -30 "$TMP/run.log"; fail "R19d: 옛 WORKER_PENDING 체크포인트가 reset 없이 재개되지 않음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
mv .agent-work "$TMP/side/agent-work.r19d.spent"; cp -R "$TMP/side/agent-work.r19d" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.r19" "src/u$u.txt"; done
fp_pinned="$(jq -r .resolved_impl_fingerprint .agent-work/doc-gap-resume.json)"
set_section approach.md A04 'how unit 04 is built — [worker-gap=review-gap#2] 결정: b (고정 뒤 수정)'
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] && [ "$(jq -r .resolved_impl_fingerprint .agent-work/doc-gap-resume.json)" = "$fp_pinned" ] \
  || fail "R19d: 고정된 체크포인트에서 문서를 고쳤는데 멈추지 않았거나 새 지문이 발급됨 (rc $rc/$(reason))"
# 고정 뒤 unit 산출물이 바뀐 경우: 문서·지문은 그대로여도 완료 unit 이 유효하지 않으면 워커를 부르지 않는다(같은 진단, 모델 0회)
mv .agent-work "$TMP/side/agent-work.r19d.spent2"; cp -R "$TMP/side/agent-work.r19d" .agent-work; for u in 01 02 03 04; do cp "$TMP/side/u$u.r19" "src/u$u.txt"; done
jq '.targeted_test_status="FAIL"' .agent-work/units/01-unit/done.json > "$TMP/g.tmp" && cp "$TMP/g.tmp" .agent-work/units/01-unit/done.json
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = DOC_GAP_SCOPE_EXCEEDED ] && [ ! -s "$MOCK_LOG" ] && jq -r '.detail' .agent-work/run-state.json | grep -q '\[01-unit\] 계약은 기준과 같지만 완료 체크포인트(done.json)가 유효하지 않음' \
  || { tail -20 "$TMP/run.log"; fail "R19d: 고정 뒤 완료 체크포인트가 무효가 됐는데 모델 0회로 멈추지 않음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
# (e) review-gap 워커가 결과 없이 죽은 뒤 재실행 → 같은 gap 의 워커가 한 번 돈다(앞 gap 의 결과 파일을 이 gap 의 완료로 쓰지 않는다)
restore_r19; r19_answer; touch "$MOCK_STATE/gap-crash"
rc="$(run_runner)"
[ "$rc" -eq 1 ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(jq -r '.next_step + "|" + .worker_run.state' .agent-work/doc-gap-resume.json)" = "WORKER_PENDING|STARTED" ] \
  || { tail -20 "$TMP/run.log"; fail "R19e: 전제(워커 중단 — WORKER_PENDING/STARTED) 실패 (rc $rc): $(jq -c '{next_step, worker_run}' .agent-work/doc-gap-resume.json)"; }
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ -z "$(workers)" ] || { tail -30 "$TMP/run.log"; fail "R19e: 중단 뒤 재실행이 워커 1회 → DONE 이 아님 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] || fail "R19e: DONE 뒤 재실행에서 모델이 호출됨: $(paste -sd'|' "$MOCK_LOG")"
pass "R19: (feature 073) 연속 gap — 구조화 경로로 뒤 unit 연결, stale unit 검사는 지문 고정 전(실패 시 WAITING_USER·모델 0회 → 절 원복·tag 보완 뒤 같은 체크포인트), 위치 미확정·변조·source 변경·무관한 절은 안전 정지, 옛 체크포인트·중단 뒤 재개"


# ===== R17g: 연속 리뷰 DOC_GAP — 앞 gap 의 해결 기록이 다음 gap 체크포인트에 보존된다 (feature 061) =====
restore_r17; touch "$MOCK_STATE/review-docgap"   # Gap A(R-01, A04 절에 표시) 의 review-gap 워커 뒤 리뷰가 Gap B(다른 리뷰의 같은 id R-01, 같은 unit 04)를 낸다
rc="$(run_runner)"
[ "$rc" -eq 2 ] && [ "$(reason)" = REVIEW_DOC_GAP ] && [ "$(calls review-gap-worker)" -eq 1 ] || { tail -30 "$TMP/run.log"; fail "R17g: 전제(Gap A 워커 → Gap B) 실패 (rc $rc/$(reason)): $(paste -sd'|' "$MOCK_LOG")"; }
REVIEW_GA="$(jq -r '.prior_gaps[0].review' .agent-work/doc-gap-resume.json)"
jq -e '.gaps[0].key=="R-01" and .gaps[0].tag=="review-issue=R-01@2" and (.prior_gaps|length)==1 and .prior_gaps[0].tag=="review-issue=R-01" and .prior_gaps[0].key=="R-01"
       and .prior_gaps[0].origin=="review" and (.prior_gaps[0].review_sha256|length)==64 and (.prior_gaps[0].answer|endswith("→ a")) and .review != .prior_gaps[0].review' .agent-work/doc-gap-resume.json >/dev/null \
  && [ -f "$REVIEW_GA" ] || fail "R17g: Gap B 체크포인트에 Gap A 의 해결 기록이 없거나 tag 가 유일하지 않음: $(cat .agent-work/doc-gap-resume.json)"
echo '- [USER-QUESTION][scope=impl][review-issue=R-01@2] 어느 방식인가(두 번째) → b' >> .agent-work/decisions.md
set_section approach.md B04 'second approach rule of the last unit — [review-issue=R-01@2] 결정: b'
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R17g: 앞 gap(A04)·이번 gap(B04) 해결만 있는데 DONE 이 아님 — 앞 해결을 잊음 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ -z "$(workers)" ] && [ "$(calls review-gap-worker)" -eq 1 ] && [ "$(calls validator)" -eq 0 ] || fail "R17g: Gap B 의 review-gap 워커 1회(검증자·unit 워커 0회)가 아님: $(paste -sd'|' "$MOCK_LOG")"
( source "$LOADER"; unit_done_valid 04-unit && [ "$(doc_gap_prior_valid_tags)" = '["review-issue=R-01"]' ] ) || fail "R17g: 완료 뒤 unit 04 의 계약 변경(A04 = Gap A, B04 = Gap B)이 해결로 인정되지 않음"
# 원본 리뷰와의 연결이 깨지면(리뷰 내용이 기록 당시와 다름) 그 해결로는 덮지 않는다
cp "$REVIEW_GA" "$TMP/side/review-ga.json"; printf '\n' >> "$REVIEW_GA"
( source "$LOADER"; [ "$(doc_gap_prior_valid_tags)" = '[]' ] ) || fail "R17g: 원본 리뷰 내용이 달라졌는데 앞선 해결이 유효로 남음"
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R17g: 원본 리뷰와 연결이 깨진 앞선 해결로 unit 04 의 A04 변경이 덮임"
cp "$TMP/side/review-ga.json" "$REVIEW_GA"
cp .agent-work/doc-gap-resume.json "$TMP/side/gap-b.json"
# 검증 근거가 없는 기록(원본 리뷰 해시·답 줄 원문이 없는 옛 형식)은 인정하지 않는다 — 확인할 수 없는 이력이 계약 변경을 덮지 않는다
for strip in 'del(.prior_gaps[0].review_sha256)' '.prior_gaps[0].review_sha256=""' 'del(.prior_gaps[0].answer)' 'del(.prior_gaps[0].origin)'; do
  jq "$strip" "$TMP/side/gap-b.json" > .agent-work/doc-gap-resume.json
  ( source "$LOADER"; [ "$(doc_gap_prior_valid_tags)" = '[]' ] ) || fail "R17g: 검증 근거 없는 앞선 해결 기록($strip)이 유효로 인정됨"
  ( source "$LOADER"; unit_done_valid 04-unit ) && fail "R17g: 검증 근거 없는 앞선 해결 기록($strip)으로 unit 04 의 A04 변경이 덮임"
done
# 앞 해결 기록이 없으면(이 수정 이전의 동작) A04 변경은 설명되지 않는다 — 재현 대조군
jq 'del(.prior_gaps)' "$TMP/side/gap-b.json" > .agent-work/doc-gap-resume.json
( source "$LOADER"; unit_done_valid 04-unit ) && fail "R17g: prior_gaps 없이도 앞 gap 의 절 변경이 인정됨(대조군이 결함을 재현하지 못함)"
cp "$TMP/side/gap-b.json" .agent-work/doc-gap-resume.json
( source "$LOADER"; unit_done_valid 04-unit ) || fail "R17g: 체크포인트 복원 뒤 unit 04 가 유효하지 않음"
pass "R17g: 연속 리뷰 DOC_GAP — 앞 gap 의 원본 리뷰·이슈 ID·사용자 결정이 prior_gaps 로 보존돼 앞 해결의 절 변경이 계속 인정되고, 같은 id 는 @2 로 구분되며, 연결이 깨지면 인정하지 않는다"

# ===== R18: 피처 범위 안 conventions.md 의 자기 무효화 예외 (feature 061) =====
conv_fp() { ( source "$LOADER"; printf '%s %s' "$(consensus_pass_fingerprint design)" "$(consensus_pass_fingerprint impl)" ); }
conv_in_scope() { # conventions.md 를 전체 범위와 unit 01 의 scope 에 넣는다
  jq '.files += ["conventions.md"]' .agent-work/feature-scope.json > "$TMP/doc.tmp" && cp "$TMP/doc.tmp" .agent-work/feature-scope.json
  jq '.units[0].scope.files += ["conventions.md"]' .agent-work/implementation-units.json > "$TMP/doc.tmp" && cp "$TMP/doc.tmp" .agent-work/implementation-units.json
}
[ ! -e conventions.md ] || fail "R18: 전제 — 픽스처 저장소에 conventions.md 가 이미 있음"
# (a) 범위 안 + 워커가 수정 → 재합의·IMPACT·세션 불일치 없이 DONE, 뒤 워커·리뷰어는 최신 conventions 를 받는다
fresh; printf '# conventions\n- CONV-V1 기존 규칙\n' > conventions.md; conv_in_scope; touch "$MOCK_STATE/conv-edit-01"
fp_before="$(conv_fp)"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || { tail -30 "$TMP/run.log"; fail "R18a: 범위 안 conventions.md 를 워커가 고쳤는데 DONE 이 아님 (rc $rc/$(reason)): $(jq -r .detail .agent-work/run-state.json)"; }
[ "$(workers)" = "worker 01-unit worker 02-unit worker 03-unit worker 04-unit" ] && [ "$(calls validator)" -eq 2 ] && [ "$(calls reviewer)" -eq 1 ] \
  || fail "R18a: unit 워커 각 1회·검증자 2회(design·impl 최초 합의)·리뷰어 1회가 아님: $(paste -sd'|' "$MOCK_LOG")"
grep -q 'CONV-V2 unit 01' conventions.md || fail "R18a: 전제 — 워커가 conventions.md 를 고치지 않음"
[ "$(conv_fp)" = "$fp_before" ] && ( source "$LOADER"; consensus_pass_current design && consensus_pass_current impl ) || fail "R18a: 워커의 conventions 변경이 design·impl PASS 지문을 바꿈"
( source "$LOADER"; conventions_contract_content ) | grep -q 'CONV-V1' && ! ( source "$LOADER"; conventions_contract_content ) | grep -q 'CONV-V2' || fail "R18a: 계약 지문용 conventions 가 워커 기준선 내용이 아님"
grep -q 'CONV-V1' "$MOCK_STATE/prompt-01.txt" && ! grep -q 'CONV-V2' "$MOCK_STATE/prompt-01.txt" || fail "R18a: 최초 워커 턴의 conventions 가 기준 내용이 아님"
grep -q 'PROJECT CONVENTIONS — 현재 파일 전문' "$MOCK_STATE/prompt-02.txt" && grep -q 'CONV-V2 unit 01' "$MOCK_STATE/prompt-02.txt" || fail "R18a: 뒤 unit 워커(재개 턴)가 바뀐 conventions.md 를 받지 못함"
grep -q 'CONV-V2 unit 01' "$MOCK_STATE/reviewer-system.txt" || fail "R18a: 리뷰어가 바뀐 conventions.md 를 받지 못함"
for u in 01 02 03 04; do ( source "$LOADER"; unit_done_valid "$u-unit" ) || fail "R18a: unit $u 완료가 conventions 변경으로 무효가 됨"; done
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] || fail "R18a: DONE 뒤 재실행에서 모델이 호출됨(승인·합의가 conventions 변경으로 무효): $(paste -sd'|' "$MOCK_LOG")"
# (b) 범위 안이어도 워커 기준선이 생기기 전에는 예외가 없다 — 합의는 현재 파일을 본다
mv "$MOCK_STATE/conv-edit-01" "$MOCK_STATE/conv-edit-01.used"   # 이후 사례의 워커는 conventions.md 를 고치지 않는다
fresh;printf '# conventions\n- CONV-V1 기존 규칙\n' > conventions.md; conv_in_scope
fp_before="$(conv_fp)"; echo '- CONV-V3 합의 전 사용자 변경' >> conventions.md
[ "$(conv_fp)" != "$fp_before" ] || fail "R18b: 워커 기준선이 없는데 conventions 변경이 지문에 반영되지 않음"
# (c) 범위 밖 conventions.md 는 기준선이 있어도 예외가 없다 — 변경은 종전대로 합의·unit 계약을 무효로 만든다
fresh; printf '# conventions\n- CONV-V1 기존 규칙\n' > conventions.md
rc="$(run_runner)"; [ "$rc" -eq 0 ] && [ -f .agent-work/worker-baseline.tree ] || { tail -20 "$TMP/run.log"; fail "R18c: 전제(범위 밖 conventions 로 DONE) 실패 (rc $rc)"; }
echo '- CONV-V4 피처와 무관한 변경' >> conventions.md
( source "$LOADER"; consensus_pass_current design ) && fail "R18c: 범위 밖 conventions.md 변경인데 design PASS 가 유효로 남음(예외가 범위 밖까지 적용됨)"
( source "$LOADER"; conventions_contract_content ) | grep -q 'CONV-V4' || fail "R18c: 범위 밖인데 계약 지문용 conventions 가 현재 파일이 아님"
[ "$( ( source "$LOADER"; unit_contract_status 01-unit ) )" != CURRENT ] || fail "R18c: 범위 밖 conventions.md 변경인데 unit 계약이 CURRENT"
mv conventions.md "$TMP/side/conventions.r18.md"   # 테스트 환경 정리
pass "R18: 범위 안 conventions.md 는 워커가 고쳐도 지문이 기준선 내용에 고정돼 DONE 까지 가고 뒤 워커·리뷰어는 최신본을 받는다 — 기준선 전·범위 밖 변경은 종전대로 무효"

grep -q 'CODEX-CALLED' "$MOCK_LOG" && fail "역할 CLI 고정 위반: codex 가 호출됨"
echo "[SMOKE OK] unit 계약·결정 scope 스모크 전체 통과"
rm -rf "$TMP"
