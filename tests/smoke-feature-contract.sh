#!/usr/bin/env bash
# =============================================================
# 스모크: 피처 계약 codec·canonical·스키마·검사기·diff·journal(설치된 Rust 실행 파일 bin/feature-contract)과 bash 래퍼 — 모델 호출 0회, 임시 디렉터리만 쓴다
# 파일 경로: tests/smoke-feature-contract.sh
# 사용법: bash tests/smoke-feature-contract.sh
#
# 사례:
#   C1. conformance — tests/toon-conformance/ 의 공식 decode/encode fixture 전부는 cargo test(rust/crates/feature-contract/tests/toon_conformance.rs — run-smokes 가 스모크 전에 돌린다)가
#       Rust codec 으로 직접 돌린다. 여기서는 스테이징된 런타임이 검증을 통과하고, manifest·--runtime-info 의 codec 이 Cargo.lock 이 고정한 toon-format(판·checksum)이며 version 의 toon 이 4.4.0 인지 본다
#   C2. codec 거부 — 구조 결함(중복 key·길이·열 수·들여쓰기·탭·trailing·malformed)은 TOON_DECODE, 공식 구현이 통과시키는 입력
#       (BOM·CR·NUL·비 UTF-8·빈 문서·비객체 root·범위 밖 정수)은 사전·사후 검사의 지정 코드, strict JSON(중복 key·뒤따르는 값·범위)과 알 수 없는 필드도 거부
#   C3. 의미 보존 — 빈 문자열·빈 배열·빈 객체·null·생략 구별, "1"/"true" 와 수·boolean 구별, 특수 문자열 round-trip, 주석 제거, canonical 바이트·sha
#   C4. 스키마 — 버전 1 로 줄인 템플릿(IMPL)과 DESIGN 파생형 통과, 실제 feature id 는 ID_FEATURE_MISMATCH, 미지원 키워드가 든 스키마 사본은 로드 실패(exit 1)
#   C5. 검사기 반례 — 결함 하나씩 심은 사례가 지정 규칙 코드로 exit 2(빈 request·design 배열, 유효 REQ 없음 포함), 기준선 tree 가 있으면 그 blob 으로 근거 줄 수를 센다.
#       request 출처 경로는 기준선과 무관하게 작업 트리로 본다(gitignore 된 .agent-work/request.txt 통과, 같은 파일을 근거로 쓰면 여전히 EVIDENCE_MISSING_FILE)
#   C6. 정상 사례 — DELEGATED·NON_GOAL·MANUAL AC·reuse 생략·같은 path 순차 수정·앞 unit 이 만드는 argv[0] 경로·기존 경로가 통과
#   C7. diff — 레코드 추가·삭제·필드 수정·root 필드 수정이 정확한 {id, path, op}, 같은 계약은 []
#   C8. journal — prefix 변경·러너 밖 DISPOSITION·중복 key 줄·scope 누락·중복 id·링크 형식·gap 링크의 scope=design·꺾쇠 플레이스홀더 거부(N/A 답은 통과), --view 필터
#   C9. 래퍼 — 런타임 검증(정상 0 / 1바이트 바꾼 실행 파일·manifest 없음은 RUNTIME_ARTIFACT_INVALID 로 1), CODEX_APP_SERVER_NODE_BIN 이 없는 경로여도 무관, 명령 출력·종료 코드 전달
#   C10. unit closure·워커 payload — 다른 unit 이 소유한 IMP(TST·DEC 가 참조)는 closure 와 payload 의 dependencies 에, basis_refs 의 UD 는 결속 결정으로 들어가고
#        implementation·approach 에는 그 unit 이 소유한 IMP·DEC 만 남는다
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_LIVE_TEE CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SK="$PROJECT_SRC/.claude/skills/feature"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
FC_BIN="$SK/bin/feature-contract"
TMP="${TMPDIR:-/tmp}/feature-smoke-contract-$$"
mkdir -p "$TMP"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT
fc() { "$FC_BIN" "$@"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }

# 실행 결과: $TMP/out(stdout), $TMP/err(stderr), 종료 코드는 stdout 으로
run() { "$@" > "$TMP/out" 2> "$TMP/err"; echo $?; }
expect_rule() { # 이름 규칙 명령… — exit 2 이고 stdout 진단에 그 규칙이 있어야 한다
  local name="$1" rule="$2" rc; shift 2
  rc="$(run "$@")"
  [ "$rc" = 2 ] && grep -q "\"rule\":\"$rule\"" "$TMP/out" || { cat "$TMP/out" "$TMP/err" >&2; fail "$name: exit 2 + $rule 가 아님(rc $rc)"; }
}
expect_ok() { # 이름 명령…
  local name="$1" rc; shift
  rc="$(run "$@")"
  [ "$rc" = 0 ] || { cat "$TMP/out" "$TMP/err" >&2; fail "$name: 통과해야 하는데 rc $rc"; }
}

# ===== C1 =====
lock_codec="$(awk '/^\[\[package\]\]/ { name = "" } /^name = / { name = $3; gsub(/"/, "", name) } name == "toon-format" && /^(version|checksum) = / { v = $3; gsub(/"/, "", v); printf "%s ", v }' "$PROJECT_SRC/rust/Cargo.lock")"
manifest_codec="$(jq -r '"\(.codec.version) \(.codec.checksum) "' "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")"
[ -n "$lock_codec" ] && [ "$lock_codec" = "$manifest_codec" ] && [ "$(jq -r .codec.crate "$FEATURE_SMOKE_RUNTIME_DIR/runtime-manifest.json")" = toon-format ] \
  || fail "C1: manifest 의 codec($manifest_codec)이 Cargo.lock 이 고정한 toon-format($lock_codec)과 다름"
info="$("$FEATURE_SMOKE_RUNTIME_DIR/feature-contract" --runtime-info)" || fail "C1: --runtime-info 실패"
jq -e --arg v "${lock_codec%% *}" '.codec.crate == "toon-format" and .codec.version == $v and .toon == "4.4.0"' <<< "$info" >/dev/null || fail "C1: --runtime-info 의 codec 이 다름: $info"
grep -q 'toon-conformance/fixtures' "$PROJECT_SRC/rust/crates/feature-contract/tests/toon_conformance.rs" || fail "C1: Rust conformance 시험이 공식 fixture 를 읽지 않음"
[ "$(find "$PROJECT_SRC/tests/toon-conformance/fixtures" -name '*.json' | wc -l | tr -d ' ')" -gt 10 ] || fail "C1: conformance fixture 가 비었다"
pass "C1: 공식 conformance fixture 는 cargo test 가 Rust codec 으로 돌리고, 설치 산출물의 codec 은 Cargo.lock 의 toon-format ${lock_codec%% *}(checksum 일치)·toon 4.4.0"

# ===== C2 =====
t() { printf "$2" > "$TMP/c2-$1.toon"; echo "$TMP/c2-$1.toon"; }
for c in 'dupkey|a: 1\na: 2\n' 'length|x[2]: 1\n' 'columns|x[1]{a,b}:\n  1\n' 'depth-jump|a:\n      b: 1\n' 'tab-indent|a:\n\tb: 1\n' \
         'trailing|a: 1\n  b: 2\n' 'malformed|a: 1\nfoo bar\n'; do
  expect_rule "C2 ${c%%|*}" TOON_DECODE fc decode "$(t "${c%%|*}" "${c#*|}")"
done
expect_rule "C2 BOM" TOON_BOM fc decode "$(t bom '\357\273\277a: 1\n')"
expect_rule "C2 CR" TOON_CR fc decode "$(t cr 'a: 1\r\n')"
expect_rule "C2 NUL" TOON_NUL fc decode "$(t nul 'a: "x\000"\n')"
expect_rule "C2 비 UTF-8" TOON_ENCODING fc decode "$(t utf8 'a: \377\n')"
expect_rule "C2 빈 문서" TOON_EMPTY fc decode "$(t empty '')"
expect_rule "C2 개행뿐인 문서" TOON_EMPTY fc decode "$(t blank '\n')"
expect_rule "C2 원시값 root" TOON_ROOT_NOT_OBJECT fc decode "$(t prim '5\n')"
expect_rule "C2 배열 root" TOON_ROOT_NOT_OBJECT fc decode "$(t arr '[1]: 1\n')"
expect_rule "C2 콜론 없는 한 줄" TOON_ROOT_NOT_OBJECT fc decode "$(t nocolon 'a 1\n')"
expect_rule "C2 2^53 정수" SHAPE_NUMBER_RANGE fc decode "$(t big 'a: 9007199254740993\n')"
expect_rule "C2 -2^53 정수" SHAPE_NUMBER_RANGE fc decode "$(t small 'a:\n  b: -9007199254740992\n')"
expect_ok "C2 2^53-1 정수" fc decode "$(t edge 'a: 9007199254740991\n')"
[ "$(cat "$TMP/out")" = '{"a":9007199254740991}' ] || fail "C2: 경계 정수 값이 바뀜: $(cat "$TMP/out")"
expect_ok "C2 끝 개행 하나" fc decode "$(t nl 'a: 1\n')"
printf '{"a":1,"a":2}' > "$TMP/dup.json"; expect_rule "C2 JSON 중복 key" SHAPE_DUPLICATE_KEY fc canon "$TMP/dup.json"
printf '{"a":1} x' > "$TMP/trail.json"; expect_rule "C2 JSON 뒤 데이터" SHAPE_JSON_SYNTAX fc canon "$TMP/trail.json"
printf '{} {}' > "$TMP/two.json"; expect_rule "C2 JSON 두 값" SHAPE_JSON_SYNTAX fc canon "$TMP/two.json"
printf '{"a":[9007199254740992]}' > "$TMP/range.json"; expect_rule "C2 JSON 범위 밖 정수" SHAPE_NUMBER_RANGE fc canon "$TMP/range.json"
grep -q '"pointer":"/a/0"' "$TMP/out" || fail "C2: 범위 밖 정수의 pointer 가 /a/0 이 아님: $(cat "$TMP/out")"
pass "C2: codec 구조 결함은 TOON_DECODE, 공식 구현이 통과시키는 BOM·CR·NUL·비 UTF-8·빈 문서·비객체 root·범위 밖 정수는 사전·사후 검사 코드, strict JSON 거부"

# ===== C3 =====
dec() { printf "$1" > "$TMP/c3.toon"; fc decode "$TMP/c3.toon"; }
empties="$(for x in 'a: ""\n' 'a[0]:\n' 'a:\n' 'a: null\n' 'b: 1\n'; do dec "$x"; echo; done)"
[ "$empties" = "$(printf '%s\n' '{"a":""}' '{"a":[]}' '{"a":{}}' '{"a":null}' '{"b":1}')" ] || fail "C3: 빈 값 구별 실패: $empties"
scalars="$(for x in 'a: "1"\n' 'a: 1\n' 'a: "true"\n' 'a: true\n'; do dec "$x"; echo; done)"
[ "$scalars" = "$(printf '%s\n' '{"a":"1"}' '{"a":1}' '{"a":"true"}' '{"a":true}')" ] || fail "C3: 문자열과 수·boolean 구별 실패: $scalars"
cat > "$TMP/special.json" <<'EOF'
{"ko":"한국어 값","nl":"첫 줄\n둘째 줄","q":"say \"hi\"","comma":"a,b","pipe":"a|b","hash":"# 머리","lead":"  앞 공백",
 "list":["# x","a,b","c|d","  e"],"rows":[{"k":"# a","v":"x,y"},{"k":"z","v":"\"q\""}]}
EOF
fc encode "$TMP/special.json" > "$TMP/special.toon" || fail "C3: encode 실패"
[ "$(fc decode "$TMP/special.toon")" = "$(fc canon "$TMP/special.json")" ] || fail "C3: 특수 문자열 encode→decode 가 다름"
[ "$(dec '# 주석 줄\na: 1\n  # 들여쓴 주석\n')" = '{"a":1}' ] || fail "C3: 줄 전체 # 주석이 결과에 남음"
printf '{"b":{"y":1,"x":[2,1]},"a":"가"}' > "$TMP/k1.json"; printf '{"a":"가","b":{"x":[2,1],"y":1}}' > "$TMP/k2.json"; printf '{"a":"가","b":{"x":[1,2],"y":1}}' > "$TMP/k3.json"
[ "$(fc canon "$TMP/k1.json")" = '{"a":"가","b":{"x":[2,1],"y":1}}' ] || fail "C3: canonical 바이트가 다름: $(fc canon "$TMP/k1.json")"
[ "$(fc canon --sha "$TMP/k1.json")" = "$(fc canon --sha "$TMP/k2.json")" ] || fail "C3: key 순서만 다른 두 입력의 sha 가 다름"
[ "$(fc canon --sha "$TMP/k1.json")" = "$(printf '%s' '{"a":"가","b":{"x":[2,1],"y":1}}' | sha)" ] || fail "C3: sha 가 canonical UTF-8 바이트의 sha256 이 아님"
[ "$(fc canon --sha "$TMP/k1.json")" != "$(fc canon --sha "$TMP/k3.json")" ] || fail "C3: 배열 순서가 다른데 sha 가 같음"
pass "C3: 빈 값·null·생략·문자열/수/boolean 구별, 한국어·줄바꿈·따옴표·쉼표·파이프·# ·앞 공백 round-trip, 주석 제거, canonical 바이트·sha"

# ===== C4 =====
WT="$TMP/wt"; mkdir -p "$WT/docs" "$WT/src/orders" "$TMP/outside"
printf '# Order spec\nPayment capture is out of scope.\n' > "$WT/docs/order-spec.md"
for i in 1 2 3 4 5 6 7 8 9 10; do echo "service line $i"; done > "$WT/src/orders/service.js"
for i in 1 2 3 4 5 6; do echo "repository line $i"; done > "$WT/src/orders/repository.js"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "outside line $i"; done > "$TMP/outside/secret.js"
ln -s "$TMP/outside/secret.js" "$WT/src/orders/link.js"
printf '%s\n' 'Please make sure: Orders over the credit limit must be rejected.' > "$TMP/request.txt"
cat > "$TMP/journal.jsonl" <<'EOF'
{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"거절 주문을 기록할까요?","answer":"사유와 함께 기록한다","options":["기록한다","기록하지 않는다"],"source":{"kind":"ASK_USER_QUESTION"},"recorded_at":"2026-01-15T10:00:00+09:00"}
{"type":"USER_DECISION","id":"UD-002","scope":"impl","question":"Where does the check live?","answer":"credit.js","link":{"kind":"WORKER_GAP","key":"01-credit-check#1"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"2026-01-16T10:00:00+09:00"}
EOF
# 이 파일의 문서는 기준 JS(버전 1 만 안다)와 비교되므로 템플릿을 버전 1 로 줄여 쓴다. 템플릿 자체의 버전 2 유효성과 새 규칙은 smoke-contract-authoring.sh 가 본다
fc decode "$SK/templates/feature-contract.toon" > "$TMP/template.json" || { cat "$TMP/template.json"; fail "C4: 템플릿 decode 실패"; }
jq "$CONTRACT_FIXTURE_TO_V1" "$TMP/template.json" > "$TMP/impl.json" || fail "C4: 템플릿의 버전 1 축소 실패"
grep -q '^#' "$SK/templates/feature-contract.toon" && fail "C4: 템플릿에 주석 줄이 있음"
jq -e '.feature_id == "template-example" and .stage == "IMPL" and (.request.amendments | length) > 0
  and any(.approach.decisions[]; .reuse.choice == "NEW" and (.control_flow.forbidden | length) > 0)
  and any(.design.contracts[]; has("user_decision_refs")) and any(.units[]; has("dependency_refs")) and any(.units[]; .targeted_test | has("timeout_sec"))' \
  "$TMP/impl.json" >/dev/null || fail "C4: 템플릿이 필수 예시(amendment·reuse NEW·forbidden·user_decision_refs·dependency_refs·timeout_sec)를 다 쓰지 않음"
# Keep the required API and reuse target. The new internal check is identified by its owner, not by a method name.
jq -e '
  [.implementation.points[].symbols[]] as $symbols
  | any($symbols[]; .name == "placeOrder" and .action == "MODIFY" and has("signature"))
    and any($symbols[]; .name == "findCreditLimit" and .action == "USE")
    and all($symbols[]; .path != "src/orders/credit.js")
    and any(.approach.decisions[]; .mode == "REQUIRED" and any(.change_refs[]?; .path == "src/orders/credit.js"))
    and ([.implementation, .approach] | all(.. | strings; contains("checkCredit") | not))
' "$TMP/template.json" >/dev/null || fail "C4: 공개 API·재사용 대상·변경 책임을 유지하되 내부 메서드 이름은 위임해야 함"
jq 'del(.implementation, .approach, .units) | .stage = "DESIGN"' "$TMP/impl.json" > "$TMP/design.json"
chk() { # stage feature-id contract [추가 인자…]
  local stage="$1" id="$2" file="$3"; shift 3
  fc check --stage "$stage" --feature-id "$id" --worktree "$WT" --journal "$TMP/journal.jsonl" --request-txt "$TMP/request.txt" "$@" "$file"
}
expect_ok "C4 템플릿 IMPL" chk IMPL template-example "$TMP/impl.json"
expect_ok "C4 템플릿 DESIGN 파생형" chk DESIGN template-example "$TMP/design.json"
expect_rule "C4 실제 feature id" ID_FEATURE_MISMATCH chk IMPL feature_005 "$TMP/impl.json"
jq '.stage = "DESIGN"' "$TMP/impl.json" > "$TMP/design-with-impl.json"
expect_rule "C4 DESIGN 에 impl 절" SHAPE_STAGE_KEYS chk DESIGN template-example "$TMP/design-with-impl.json"
SC="$TMP/skill-copy"; mkdir -p "$SC"; cp -R "$SK/scripts" "$SK/schemas" "$SK/bin" "$SC/"
jq '."$defs".text.minLength = 1' "$SK/schemas/feature-contract.schema.json" > "$SC/schemas/feature-contract.schema.json"
rc="$(run "$SC/bin/feature-contract" check --stage IMPL --feature-id template-example --worktree "$WT" --journal "$TMP/journal.jsonl" --request-txt "$TMP/request.txt" "$TMP/impl.json")"
[ "$rc" = 1 ] && grep -q 'minLength' "$TMP/err" || { cat "$TMP/out" "$TMP/err" >&2; fail "C4: minLength 가 든 스키마 사본이 로드 실패(exit 1)하지 않음(rc $rc)"; }
jq '.properties.units.oneOf = []' "$SK/schemas/feature-contract.schema.json" > "$SC/schemas/feature-contract.schema.json"
rc="$(run "$SC/bin/feature-contract" journal --view all "$TMP/journal.jsonl")"
[ "$rc" = 1 ] && grep -q 'oneOf' "$TMP/err" || fail "C4: oneOf 가 든 스키마 사본이 로드 실패하지 않음(rc $rc)"
pass "C4: 템플릿(IMPL)·DESIGN 파생형 통과, 실제 feature id → ID_FEATURE_MISMATCH, 미지원 키워드(minLength·oneOf) 스키마는 exit 1"

# ===== C5 =====
mut() { # 이름 규칙 jq-필터 [stage]
  jq "$3" "$TMP/impl.json" > "$TMP/case.json" || fail "C5 $1: jq 필터 실패"
  expect_rule "C5 $1" "$2" chk "${4:-IMPL}" template-example "$TMP/case.json"
}
mut 'dangling ref' ID_DANGLING_REF '.design.contracts[0].requirement_refs += ["REQ-099"]'
mut '없는 사용자 결정' ID_DANGLING_REF '.implementation.points[0].user_decision_refs = ["UD-009"]'
mut '중복 ID' ID_DUPLICATE '.request.requirements[1].id = "REQ-001"'
mut '미실현 REQ' TRACE_REQ_UNREALIZED '.design.contracts[0].requirement_refs = ["REQ-004"]'
mut '근거 없는 REQ' TRACE_REQ_NO_SOURCE '.request.requirements[0].source_refs = []'
mut '미도달 DES' TRACE_DES_UNREACHED '.units[1].dependency_refs = ["DEC-001"]'
mut '미연결 AUTOMATED AC' TRACE_AC_UNTESTED '.design.acceptance[1].mode = "AUTOMATED"'
mut 'DEC 없는 IMP' TRACE_IMP_NO_DECISION '.approach.decisions[1].implementation_refs = ["IMP-001"]'
mut '미소유 IMP' TRACE_IMP_UNOWNED '.implementation.points += [.implementation.points[1] | .id = "IMP-003"] | .approach.decisions[1].implementation_refs += ["IMP-003"]'
mut '이중 소유 IMP' TRACE_IMP_MULTI_OWNED '.units[1].implementation_refs += ["IMP-001"]'
mut '앞으로의 TST 참조' TRACE_TST_FORWARD_REF '.units[0].test_refs = ["TST-002"] | .units[1].test_refs = ["TST-001"]'
mut 'unit 순번 역전' ID_UNIT_ORDER '.units[1].id = "01-repository-reuse"'
mut '비 canonical 경로(./)' SCOPE_PATH_NONCANONICAL '.implementation.points[0].changes[1].path = "./src/orders/credit.js"'
mut '비 canonical 경로(..)' SCOPE_PATH_NONCANONICAL '.implementation.points[0].changes[1].path = "src/../credit.js"'
mut '.agent-work 범위' SCOPE_AGENT_WORK '.implementation.points[0].changes[1].path = ".agent-work/x.json"'
mut 'worktree 밖 symlink 근거' EVIDENCE_OUTSIDE_WORKTREE '.design.contracts[0].evidence[0].path = "src/orders/link.js"'
mut '비 canonical 근거 경로' EVIDENCE_PATH_NONCANONICAL '.design.contracts[0].evidence[0].path = "/etc/hosts"'
mut '줄 범위 초과 근거' EVIDENCE_LINE_RANGE '.design.contracts[0].evidence[0].end_line = 11'
mut '역전된 줄 범위' EVIDENCE_LINE_RANGE '.implementation.points[0].evidence[0].start_line = 5 | .implementation.points[0].evidence[0].end_line = 4'
mut '생성 예정 파일 근거' EVIDENCE_PLANNED_FILE '.approach.decisions[0].evidence[0].path = "src/orders/credit.js"'
mut 'NEW_FILE_ROOT 아래 근거' EVIDENCE_PLANNED_FILE '.approach.decisions[0].evidence[0].path = "tests/orders-fixtures/a.json"'
mut '없는 근거 파일' EVIDENCE_MISSING_FILE '.design.contracts[1].evidence[0].path = "src/orders/none.js"'
mut 'request.txt 에 없는 verbatim' EVIDENCE_VERBATIM_MISMATCH '.request.sources[0].verbatim = "Orders must never be rejected."'
mut 'NEW 근거 누락' SHAPE_SCHEMA '.approach.decisions[0].reuse |= del(.closest_candidate)'
grep -q '"pointer":"/approach/decisions/0/reuse/closest_candidate"' "$TMP/out" || fail "C5 NEW 근거 누락: pointer 가 reuse/closest_candidate 가 아님"
mut 'NEW 후보 없음' SHAPE_SCHEMA '.approach.decisions[0].reuse.candidates_checked = []'
mut 'forbidden 불변식·허용 대안 누락' DECISION_FORBIDDEN_UNGUARDED '.approach.decisions[0].control_flow.forbidden[0] |= {alternative}'
mut 'scope 가 높은 결정 참조' DECISION_UD_SCOPE '.design.contracts[0].user_decision_refs = ["UD-002"]'
mut 'impl 결정의 amendment' DECISION_AMENDMENT_SCOPE '.request.amendments[0].user_decision_ref = "UD-002"'
mut 'mode·category 불일치' DECISION_CATEGORY_MODE '.approach.decisions[1].category = "REUSE"'
mut '없는 gap key' DECISION_GAP_REF '.approach.decisions[0].resolved_gap_refs = ["01-credit-check#9"]'
mut '절대 경로 argv' TEST_ARGV_ABSOLUTE '.units[0].targeted_test.argv = ["/bin/bash", "x.sh"]'
mut '빈 argv 원소' TEST_ARGV_EMPTY '.units[0].targeted_test.argv = ["bash", ""]'
mut '빈 argv' SHAPE_SCHEMA '.units[0].targeted_test.argv = []'
mut 'timeout_sec 0' TEST_TIMEOUT_RANGE '.units[0].targeted_test.timeout_sec = 0'
mut 'timeout_sec 86401' TEST_TIMEOUT_RANGE '.units[0].targeted_test.timeout_sec = 86401'
mut '자기 unit 이 만드는 argv[0]' TEST_ARGV_PATH '.units[0].targeted_test.argv = ["src/orders/credit.js"]'
mut '없는 argv[0] 경로' TEST_ARGV_PATH '.units[1].targeted_test.argv = ["tests/none.sh"]'
mut 'AC·TST 없는 IMPL' TRACE_DES_UNVERIFIED '.design.acceptance = [] | .implementation.tests = [] | .units[].test_refs = []'
mut 'placeholder 값' SHAPE_PLACEHOLDER '.design.contracts[0].statement = "TODO"'
mut 'placeholder <…>' SHAPE_PLACEHOLDER '.implementation.points[0].responsibility = "<fill in>"'
mut 'path·verbatim 동시' SHAPE_SOURCE_LOCATOR '.request.sources[0].path = "docs/order-spec.md"'
mut '참조 종류 불일치' SHAPE_SCHEMA '.design.acceptance[0].design_refs = ["REQ-001"]'
mut '유효 REQ 없음(전부 NON_GOAL)' TRACE_REQ_NONE_ACTIVE '.request.requirements |= map(.kind = "NON_GOAL")'
jq '.request.sources = [] | .request.requirements = [] | .request.amendments = [] | .design.contracts = [] | .design.acceptance = []' "$TMP/design.json" > "$TMP/case.json"
expect_rule "C5 빈 request·design 배열" SHAPE_SCHEMA chk DESIGN template-example "$TMP/case.json"
for p in /request/sources /request/requirements /design/contracts; do
  grep -q "\"pointer\":\"$p\",\"message\":\"expected at least 1 items" "$TMP/out" || fail "C5 빈 request·design 배열: $p 의 최소 개수 진단이 없음"
done
expect_rule "C5 IMPL 검사에 DESIGN 계약" SHAPE_STAGE_KEYS chk IMPL template-example "$TMP/design.json"
{ fc encode "$TMP/impl.json" | sed 's/^stage: IMPL$/stage: IMPL\nextra_field: 1/' > "$TMP/unknown.toon"; } || fail "C5: 알 수 없는 필드 사례 작성 실패"
fc decode "$TMP/unknown.toon" > "$TMP/unknown.json" || fail "C5: 알 수 없는 필드가 든 TOON 의 decode 실패"
expect_rule "C5 알 수 없는 필드" SHAPE_SCHEMA chk IMPL template-example "$TMP/unknown.json"
grep -q '"pointer":"/extra_field"' "$TMP/out" || fail "C5: 알 수 없는 필드의 pointer 가 /extra_field 가 아님"
expect_rule "C5 journal 없이 사용자 결정 참조" ID_DANGLING_REF fc check --stage IMPL --feature-id template-example --worktree "$WT" --request-txt "$TMP/request.txt" "$TMP/impl.json"
# 기준선 tree: 지금 파일은 줄이 줄었어도 기준선 blob 의 줄 수로 본다
mkdir -p "$WT/.agent-work" && cp "$TMP/request.txt" "$WT/.agent-work/request.txt" && printf '.agent-work/\n' > "$WT/.gitignore"
git -C "$WT" init -q && git -C "$WT" add -A && git -C "$WT" -c user.name=smoke -c user.email=smoke@example.invalid commit -qm base || fail "C5: 기준선 저장소 준비 실패"
BASE="$(git -C "$WT" rev-parse 'HEAD^{tree}')"
printf 'short\n' > "$WT/src/orders/service.js"
expect_rule "C5 줄이 준 작업 트리" EVIDENCE_LINE_RANGE chk IMPL template-example "$TMP/impl.json"
expect_ok "C5 기준선 blob 기준" chk IMPL template-example "$TMP/impl.json" --baseline-tree "$BASE"
jq '.request.sources += [{"id":"SRC-003","kind":"USER_REQUEST","path":".agent-work/request.txt"}] | .request.requirements[0].source_refs += ["SRC-003"]' "$TMP/impl.json" > "$TMP/case.json"
expect_ok "C5 기준선 + gitignore 된 request 출처 경로" chk IMPL template-example "$TMP/case.json" --baseline-tree "$BASE"
jq '.design.contracts[1].evidence[0].path = ".agent-work/request.txt" | .design.contracts[1].evidence[0].end_line = 1' "$TMP/impl.json" > "$TMP/case.json"
expect_rule "C5 기준선 + gitignore 된 근거 경로" EVIDENCE_MISSING_FILE chk IMPL template-example "$TMP/case.json" --baseline-tree "$BASE"
for i in 1 2 3 4 5 6 7 8 9 10; do echo "service line $i"; done > "$WT/src/orders/service.js"
pass "C5: dangling·중복·TRACE·SCOPE·EVIDENCE·DECISION·TEST·placeholder·빈 배열·유효 REQ 없음 반례가 지정 규칙 코드로 exit 2, 기준선 tree 의 blob 으로 근거 줄 수를 세고 request 출처 경로만 작업 트리로 본다"

# ===== C6 =====
jq -e '[.approach.decisions[] | select(.mode == "DELEGATED" and (has("reuse") | not))] | length > 0' "$TMP/impl.json" >/dev/null || fail "C6: 템플릿에 reuse 없는 DELEGATED 결정이 없음"
jq -e 'any(.request.requirements[]; .kind == "NON_GOAL") and any(.design.acceptance[]; .mode == "MANUAL")' "$TMP/impl.json" >/dev/null || fail "C6: 템플릿에 NON_GOAL·MANUAL AC 가 없음"
jq -e '[.implementation.points[].changes[] | select(.kind == "EXACT_FILE") | .path] | group_by(.) | any(length > 1)' "$TMP/impl.json" >/dev/null || fail "C6: 템플릿에 같은 path 순차 수정이 없음"
okmut() { # 이름 jq-필터
  jq "$2" "$TMP/impl.json" > "$TMP/case.json" || fail "C6 $1: jq 필터 실패"
  expect_ok "C6 $1" chk IMPL template-example "$TMP/case.json"
}
# 기존 검사에서 두 동작을 검증하는 계약은 새 테스트 파일이나 unit 별 신규 TST 를 요구하지 않는다.
okmut '기존 검증 재사용' '.implementation.points[1].changes |= map(select(.kind=="EXACT_FILE")) | .implementation.tests |= .[:1] | .units[1].test_refs = [] | .units[1].targeted_test = .units[0].targeted_test'
okmut 'feature-local 구조(reuse 생략)' '.approach.decisions[0] |= del(.reuse)'
okmut '앞 unit 이 만드는 argv[0]' '.units[1].targeted_test.argv = ["src/orders/credit.js"]'
okmut '앞 unit 의 NEW_FILE_ROOT 아래 argv[0]' '.implementation.points[1].changes[1].path = "tests/gen/" | .units[0].implementation_refs = ["IMP-001", "IMP-002"] | .units[1].implementation_refs = ["IMP-003"] | .implementation.points += [.implementation.points[0] | .id = "IMP-003" | .changes = [{"kind":"EXACT_FILE","path":"src/orders/other.js","purpose":"x"}]] | .approach.decisions[1].implementation_refs += ["IMP-003"] | .units[1].targeted_test.argv = ["tests/gen/run.sh"] | .units[0].test_refs = ["TST-001", "TST-002"] | .units[1].test_refs = []'
okmut '기존 argv[0] 경로' '.units[0].targeted_test.argv = ["src/orders/service.js"]'
okmut 'AC 없는 DES 를 실현하는 IMP 가 테스트됨' '.design.acceptance |= map(select(.id != "AC-002"))'
okmut '대체된 REQ 는 실현 불요' '.request.requirements += [{"id":"REQ-005","kind":"BEHAVIOR","statement":"Old rule.","source_refs":["SRC-002"]}] | .request.amendments[0].supersedes = ["REQ-005"]'
pass "C6: DELEGATED·NON_GOAL·MANUAL AC·reuse 생략·같은 path 순차 수정·앞 unit 생성 경로·기존 경로·대체된 REQ·AC 없이 테스트된 IMP 로 검증되는 DES 통과"

# ===== C7 =====
jq '.stage = "DESIGN" | .request.requirements += [{"id":"REQ-005","kind":"NON_GOAL","statement":"x","source_refs":["SRC-001"]}]
  | .design.contracts[0].statement = "changed" | .design.acceptance |= map(select(.id != "AC-002"))' "$TMP/impl.json" > "$TMP/b.json"
got="$(fc diff "$TMP/impl.json" "$TMP/b.json")" || fail "C7: diff 실패"
want='[{"op":"MODIFY","path":"/stage"},{"id":"REQ-005","op":"ADD","path":""},{"id":"DES-001","op":"MODIFY","path":"/statement"},{"id":"AC-002","op":"REMOVE","path":""}]'
[ "$got" = "$want" ] || fail "C7: diff 가 다름: $got"
[ "$(fc diff "$TMP/impl.json" "$TMP/impl.json")" = '[]' ] || fail "C7: 같은 계약의 diff 가 [] 가 아님"
got="$(fc diff "$TMP/design.json" "$TMP/impl.json" | jq -c '[.[] | select(.id == null)]')"
[ "$got" = '[{"op":"MODIFY","path":"/stage"},{"op":"ADD","path":"/implementation"},{"op":"ADD","path":"/approach"},{"op":"ADD","path":"/units"}]' ] || fail "C7: 절 추가 diff 가 다름: $got"
fc diff "$TMP/design.json" "$TMP/impl.json" | jq -e 'any(.[]; .id == "IMP-001" and .op == "ADD") and any(.[]; .id == "01-credit-check" and .op == "ADD")' >/dev/null || fail "C7: 추가된 절의 레코드가 ADD 로 나오지 않음"
jq '.approach.decisions[1].reason = "new optional field"' "$TMP/impl.json" > "$TMP/c.json"
[ "$(fc diff "$TMP/impl.json" "$TMP/c.json")" = '[{"id":"DEC-002","op":"MODIFY","path":"/reason"}]' ] || fail "C7: 선택 필드 추가가 MODIFY 로 나오지 않음"
pass "C7: diff — 레코드 ADD/REMOVE·필드 MODIFY·root 필드·절 추가가 정확한 {id, path, op}, 같은 계약은 []"

# ===== C8 =====
J="$TMP/journal.jsonl"
first_sha="$(head -n 1 "$J" | sha)"
expect_ok "C8 ledger 일치" fc journal --view all --ledger-lines 1 --ledger-sha "$first_sha" "$J"
[ "$(jq -c 'map(.id)' "$TMP/out")" = '["UD-001","UD-002"]' ] || fail "C8: ledger 일치 출력이 다름: $(cat "$TMP/out")"
sed '1s/사유와 함께 기록한다/기록하지 않는다/' "$J" > "$TMP/j-changed.jsonl"
expect_rule "C8 prefix 변경" JOURNAL_PREFIX_CHANGED fc journal --view all --ledger-lines 1 --ledger-sha "$first_sha" "$TMP/j-changed.jsonl"
head -n 1 "$J" > "$TMP/j-short.jsonl"
expect_rule "C8 prefix 줄 부족" JOURNAL_PREFIX_CHANGED fc journal --view all --ledger-lines 2 --ledger-sha "$first_sha" "$TMP/j-short.jsonl"
DISP='{"type":"DISPOSITION","role":"DESIGNER","stage":"design","round":1,"issue_id":"R1-001","disposition":"ACCEPT","reason":"fixed","recorded_at":"2026-01-17T10:00:00+09:00"}'
{ cat "$J"; printf '%s\n' "$DISP"; } > "$TMP/j-disp.jsonl"
two_sha="$(head -n 2 "$J" | sha)"
expect_rule "C8 러너 밖 DISPOSITION" JOURNAL_FOREIGN_DISPOSITION fc journal --view all --ledger-lines 2 --ledger-sha "$two_sha" "$TMP/j-disp.jsonl"
expect_ok "C8 ledger 안의 DISPOSITION" fc journal --view all --ledger-lines 3 --ledger-sha "$(sha < "$TMP/j-disp.jsonl")" "$TMP/j-disp.jsonl"
[ "$(jq -c 'map(.type)' "$TMP/out")" = '["USER_DECISION","USER_DECISION","DISPOSITION"]' ] || fail "C8: --view all 이 DISPOSITION 을 포함하지 않음"
{ cat "$J"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","id":"UD-004","scope":"impl","question":"q","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-dupkey.jsonl"
expect_rule "C8 중복 key 줄" JOURNAL_PARSE fc journal --view all "$TMP/j-dupkey.jsonl"
{ cat "$J"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","question":"q","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-noscope.jsonl"
expect_rule "C8 scope 누락" JOURNAL_SCHEMA fc journal --view all "$TMP/j-noscope.jsonl"
grep -q '"pointer":"/2/scope"' "$TMP/out" || fail "C8: scope 누락의 pointer 가 /2/scope 가 아님"
{ cat "$J"; head -n 1 "$J"; } > "$TMP/j-dupid.jsonl"
expect_rule "C8 중복 id" JOURNAL_DUPLICATE_ID fc journal --view all "$TMP/j-dupid.jsonl"
sed '2s/01-credit-check#1/credit-check/' "$J" > "$TMP/j-link.jsonl"
expect_rule "C8 링크 key 형식" JOURNAL_LINK fc journal --view all "$TMP/j-link.jsonl"
for kind in WORKER_GAP REVIEW_ISSUE; do
  { cat "$J"; printf '{"type":"USER_DECISION","id":"UD-003","scope":"design","question":"q","answer":"a","link":{"kind":"%s","key":"01-credit-check#2"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}\n' "$kind"; } > "$TMP/j-gapscope.jsonl"
  expect_rule "C8 scope=design 인 $kind 답" JOURNAL_LINK_SCOPE fc journal --view all "$TMP/j-gapscope.jsonl"
done
{ cat "$J"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","scope":"design","question":"q","answer":"a","link":{"kind":"ESCALATION","key":"V-001"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-esc.jsonl"
expect_ok "C8 scope=design 인 ESCALATION 답" fc journal --view all "$TMP/j-esc.jsonl"
{ cat "$J"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","scope":"impl","question":"q","answer":" <답> ","options":["A","<선택지>"],"source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-ph.jsonl"
expect_rule "C8 꺾쇠 플레이스홀더 답" JOURNAL_PLACEHOLDER fc journal --view all "$TMP/j-ph.jsonl"
grep -q '"pointer":"/2/answer"' "$TMP/out" && grep -q '"pointer":"/2/options/1"' "$TMP/out" || fail "C8: 플레이스홀더 진단의 pointer 가 /2/answer·/2/options/1 이 아님"
{ cat "$J"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","scope":"impl","question":"q","answer":"N/A","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-na.jsonl"
expect_ok "C8 원문 답 N/A" fc journal --view all "$TMP/j-na.jsonl"
{ cat "$J"; echo; } > "$TMP/j-blank.jsonl"
expect_rule "C8 빈 줄" JOURNAL_PARSE fc journal --view all "$TMP/j-blank.jsonl"
[ "$(fc journal --view design "$TMP/j-disp.jsonl" | jq -c 'map(.id)')" = '["UD-001"]' ] || fail "C8: --view design 이 scope=design 만 내지 않음"
[ "$(fc journal --view impl "$TMP/j-disp.jsonl" | jq -c 'map(.id)')" = '["UD-001","UD-002"]' ] || fail "C8: --view impl 이 design+impl 결정만 내지 않음"
pass "C8: journal — prefix 변경·러너 밖 DISPOSITION·중복 key 줄·scope 누락·중복 id·링크 형식·gap 링크 scope=design·꺾쇠 플레이스홀더·빈 줄 거부(ESCALATION design·N/A 답 통과), --view all/design/impl 필터"

# ===== C9 =====
wrap() { # 스킬 디렉터리 bash 코드 — runtime.sh(sha256_stdin)·runtime-artifact.sh 와 래퍼만 읽은 셸에서 실행. CODEX_APP_SERVER_NODE_BIN 은 없는 경로다(쓰이지 않아야 한다)
  env CODEX_APP_SERVER_NODE_BIN="$TMP/no-such-node" FEATURE_SKILL_DIR="$1" bash -c 'source "$1/scripts/lib/runtime.sh" && source "$1/scripts/lib/runtime-artifact.sh" && source "$1/scripts/lib/contract/feature-contract.sh" && eval "$2"' _ "$1" "$2"
}
rc="$(run wrap "$SK" 'feature_contract version')"
[ "$rc" = 0 ] && [ "$(cat "$TMP/out")" = '{"schema_version":1,"canon_version":1,"checker_version":1,"toon":"4.4.0"}' ] || { cat "$TMP/err" >&2; fail "C9: 래퍼의 version 출력이 다름(rc $rc): $(cat "$TMP/out")"; }
rc="$(run wrap "$SK" "feature_contract canon '$TMP/dup.json'")"
[ "$rc" = 2 ] && grep -q '"rule":"SHAPE_DUPLICATE_KEY"' "$TMP/out" || fail "C9: 래퍼가 입력 거부의 종료 코드 2·진단을 전달하지 않음(rc $rc)"
SC9="$TMP/skill-c9"; mkdir -p "$SC9"; cp -R "$SK/scripts" "$SK/schemas" "$SK/bin" "$SC9/"
printf 'X' | dd of="$SC9/bin/feature-contract" bs=1 seek=100 conv=notrunc 2>/dev/null
cmp -s "$SC9/bin/feature-contract" "$SK/bin/feature-contract" && fail "C9: 실행 파일 사본의 바이트를 바꾸지 못함"
rc="$(run wrap "$SC9" 'feature_contract version')"
[ "$rc" = 1 ] && [ ! -s "$TMP/out" ] && grep -q 'RUNTIME_ARTIFACT_INVALID: sha256:' "$TMP/err" || { cat "$TMP/err" >&2; fail "C9: 1바이트 바꾼 실행 파일에서 RUNTIME_ARTIFACT_INVALID(sha256) 로 1 이 아님(rc $rc)"; }
cp -p "$SK/bin/feature-contract" "$SC9/bin/feature-contract"; mv "$SC9/bin/runtime-manifest.json" "$SC9/bin/manifest.moved"
rc="$(run wrap "$SC9" 'feature_contract version')"
[ "$rc" = 1 ] && grep -q 'RUNTIME_ARTIFACT_INVALID: manifest:' "$TMP/err" || { cat "$TMP/err" >&2; fail "C9: manifest 없는 런타임에서 RUNTIME_ARTIFACT_INVALID(manifest) 로 1 이 아님(rc $rc)"; }
pass "C9: 래퍼 — 검증된 런타임의 명령 출력·종료 코드 전달(없는 CODEX_APP_SERVER_NODE_BIN 무관), 1바이트 바꾼 실행 파일·manifest 없음은 RUNTIME_ARTIFACT_INVALID 로 1"

# ===== C10 =====
{ cat "$TMP/journal.jsonl"; printf '%s\n' '{"type":"USER_DECISION","id":"UD-003","scope":"impl","question":"q3","answer":"a3","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"}'; } > "$TMP/j-closure.jsonl"
jq '.implementation.points[0].user_decision_refs = ["UD-003"] | .approach.decisions[1].basis_refs = ["UD-003"]' "$TMP/impl.json" > "$TMP/closure.json"
expect_ok "C10 계약 검사" fc check --stage IMPL --feature-id template-example --worktree "$WT" --journal "$TMP/j-closure.jsonl" --request-txt "$TMP/request.txt" "$TMP/closure.json"
got="$(fc closure --unit 02-repository-reuse --conventions - --journal "$TMP/j-closure.jsonl" "$TMP/closure.json" < /dev/null | jq -c '{r:[.local.records[].id], d:[.local.decisions[].id]}')" || fail "C10: closure 실패"
jq -e '(.r | index("IMP-001")) and (.d | index("UD-003"))' <<< "$got" >/dev/null || fail "C10: unit 02 closure 에 TST-002·DEC-001 이 참조하는 IMP-001 또는 DEC-002 basis_refs 의 UD-003 이 없음: $got"
fc payload --role worker-unit --unit 02-repository-reuse --journal "$TMP/j-closure.jsonl" "$TMP/closure.json" > "$TMP/unit02.toon" || fail "C10: payload 실패"
got="$(fc decode "$TMP/unit02.toon" | jq -c '{own:[.implementation.points[].id], dec:[.approach.decisions[].id], dp:[.dependencies.points[].id], dd:[.dependencies.decisions[].id], ud:[.user_decisions[].id]}')"
[ "$got" = '{"own":["IMP-002"],"dec":["DEC-002"],"dp":["IMP-001"],"dd":["DEC-001"],"ud":["UD-001","UD-002","UD-003"]}' ] || fail "C10: payload 의 소유·의존 분리 또는 결정이 다름: $got"
pass "C10: 다른 unit 소유 IMP 는 closure·payload dependencies 에, basis_refs 의 UD 는 결속 결정에, implementation·approach 에는 소유 IMP·DEC 만"

# C11. Optional coverage inventory; one tiny set covers missing/duplicate/proven/planned.
printf '%s\n' '["done","future","no-proof","excluded","missed","shared","shared"]' > "$TMP/required.json"
printf '%s\n' '[{"id":"done","unit":"01","status":"pass","evidence":"existing proof"},{"id":"future","unit":"02","status":"planned","evidence":"targeted test"},{"id":"no-proof","unit":"02","status":"blocked"},{"id":"excluded","status":"approved_exception","evidence":"substitute","decision":"UD-001"},{"id":"shared","unit":"01"},{"id":"shared","unit":"02"},{"id":"alias-only"}]' > "$TMP/coverage-rows.json"
bash "$PROJECT_SRC/.claude/skills/feature/scripts/compare-required-coverage.sh" "$TMP/required.json" "$TMP/coverage-rows.json" |
  jq -e '.duplicate_required==["shared"] and .outside_required==["alias-only"] and
    .counts=={approved_exception:1,evidence_missing:1,multiple_accountable_rows:1,pass:1,planned:1,unassigned:1}' >/dev/null ||
    fail "C11: optional coverage inventory did not distinguish missing ownership and evidence"
pass "C11: 기존 목록과 담당·근거의 누락, 예외, 중복을 한 번에 표시"

echo "[SMOKE OK] feature contract"
