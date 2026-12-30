#!/usr/bin/env bash
# 스모크: selector 사전 확인 — 실제 --plan만 실행한다(빌드·스모크 본문·모델 호출 없음).
# 미래 파일의 strict 필수, NEW_FILE_ROOT 경로 판정, 선행 selector 변경의 선택적 진입 재확인.
set -eu -o pipefail
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-selector-preflight-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
source "$PROJECT_SRC/tests/runner-copy-fixture.sh"
copy_smoke_runner "$PROJECT_SRC/tests" "$TMP/repo/tests"
cp "$PROJECT_SRC/tests/contract-preflight.sh" "$TMP/repo/tests/"
cd "$TMP/repo"
printf '#!/usr/bin/env bash\n# smoke-shards: restore | safety\nexit 89\n' > tests/smoke-a.sh
contract="$TMP/contract.json"; result="$TMP/result.json"
base() {
  jq -n '{units:[
    {id:"01", implementation_refs:["IMP-1"], targeted_test:{argv:["true"]}},
    {id:"02", implementation_refs:["IMP-2"], targeted_test:{argv:["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-a.sh:safety"]}}],
    implementation:{points:[{id:"IMP-1",changes:[]},{id:"IMP-2",changes:[]}]}}' > "$contract"
}
change() { jq "$1" "$contract" > "$contract.tmp" && mv "$contract.tmp" "$contract"; }
run() {
  rc=0
  CONTRACT_PREFLIGHT_ROOT="$PWD" CONTRACT_PREFLIGHT_CONTRACT="$contract" CONTRACT_PREFLIGHT_RESULT="$result" CONTRACT_PREFLIGHT_UNIT="${1:-}" \
    bash tests/contract-preflight.sh > "$TMP/out" 2> "$TMP/err" || rc=$?
}
expect() {
  [ "$rc" = "$1" ] && jq -e "$2" "$result" > /dev/null || fail "$3: rc=$rc, $(cat "$TMP/out" "$TMP/err")"
}

base
change '.units[0].targeted_test.argv=["bash","tests/run-smokes.sh","tests/smoke-a.sh:safety","tests/smoke-new.sh"]
  | .implementation.points[0].changes=[{kind:"EXACT_FILE",path:"tests/smoke-new.sh",operation:"CREATE"}]'
run 01
expect 1 '.items | length == 1 and .[0].code == "SMOKE_STRICT_REQUIRED"' 'future selector must be strict'
# -- 뒤의 --strict-selectors 는 옵션이 아니라 선택자다. -j 의 값은 선택자가 아니다.
change '.units[0].targeted_test.argv=["bash","tests/run-smokes.sh","-j","2","--","tests/smoke-new.sh","--strict-selectors"]'
run 01; expect 1 '.items[0].code == "SMOKE_STRICT_REQUIRED"' 'option delimiter'
change '.units[0].targeted_test.argv=["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-a.sh:safety","tests/smoke-new.sh"]'
run 01; expect 0 '.items | length == 1 and .[0].status == "UNKNOWN" and .[0].code == "SMOKE_NO_MATCH"' 'strict future selector'
pass 'strict 누락은 미래 파일과 무관하게 거부, strict 미래 파일은 UNKNOWN 유지'

# 프로파일과 선택자 없는 전체 실행은 기존 비엄격 호환을 유지한다.
for argv in '["bash","tests/run-smokes.sh"]' '["bash","tests/run-smokes.sh","--full","-j","2"]'; do
  base; change ".units[0].targeted_test.argv=$argv"; run 01
  expect 0 '.items[0].status == "PASS"' 'profile without selectors'
done
base; change '.units[0].targeted_test.argv=["bash","tests/run-smokes.sh","--strict-selectors","--plan","tests/smoke-a.sh"]'
run 01; expect 1 '.items[0].code == "SMOKE_PLAN_ONLY"' 'plan-only test'
pass '선택자 없는 프로파일 호환, 계획만 실행하는 계약 거부'

base
change '.units[0].targeted_test.argv=["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-new.sh"]
  | .implementation.points[0].changes=[{kind:"NEW_FILE_ROOT",path:"src/gen/",operation:"CREATE"},{kind:"EXACT_FILE",path:"tests/smoke-new.sh",operation:"CREATE"}]'
run 01; expect 0 '.items[0].status == "UNKNOWN"' 'unrelated root before exact file'
[ ! -s "$TMP/err" ] || fail 'valid NEW_FILE_ROOT emitted jq error'
change '.implementation.points[0].changes=[{kind:"NEW_FILE_ROOT",path:"tests/",operation:"CREATE"}]'
run 01; expect 0 '.items[0].status == "UNKNOWN"' 'matching root'
change '.implementation.points[0].changes=[{kind:"NEW_FILE_ROOT",path:"src/gen/",operation:"CREATE"}]'
run 01; expect 1 '.items[0].code == "SMOKE_NO_MATCH"' 'unmatched root'
change '.implementation.points[0].changes[0].path=12'
run 01; [ "$rc" = 2 ] && grep -q '변경 예정 경로를 읽지 못했다' "$TMP/err" || fail 'jq error became a path mismatch'
pass 'NEW_FILE_ROOT 순서·일치·불일치 구분, jq 실행 오류는 환경 오류'

# generic 진입 함수의 기존 UNKNOWN 분기를 그대로 쓴다. 엔진만 얇게 연결해 실제 어댑터를 다시 실행한다.
source "$PROJECT_SRC/.claude/skills/feature/scripts/contract-preflight.sh"
CONTRACT_FILE="$contract"; CONTRACT_PREFLIGHT_DIR="$TMP/records"; CONTRACT_PREFLIGHT_CMD='bash tests/contract-preflight.sh'
contract_preflight_configured() { return 0; }
contract_file_sha() { printf 'fixture-contract'; }
_contract_preflight_profile() { mkdir -p "$2"; CHECK_RECORD="$2/last.json"; entry_unit="${3#CONTRACT_PREFLIGHT_UNIT=}"; }
project_check_run() {
  echo run >> "$TMP/entry-calls"
  run "$entry_unit"; cp "$result" "$CHECK_RECORD"
  case "$rc" in 0) return 0;; 1) return 20;; *) return 2;; esac
}
accepted() { mkdir -p "$CONTRACT_PREFLIGHT_DIR/accepted"; cp "$result" "$CONTRACT_PREFLIGHT_DIR/accepted/fixture-contract.json"; : > "$TMP/entry-calls"; }
entry() { entry_rc=0; contract_preflight_unit_recheck 02 > "$TMP/entry-log" 2>&1 || entry_rc=$?; }
base; run
expect 0 'all(.items[]; .status == "PASS")' 'unaffected admission'
accepted; entry
[ "$entry_rc" = 0 ] && [ ! -s "$TMP/entry-calls" ] || fail 'unaffected PASS was rechecked'
for path in tests/smoke-a.sh tests/run-smokes.sh tests/run-smokes/plan.sh; do
  base; change ".implementation.points[0].changes=[{kind:\"EXACT_FILE\",path:\"$path\",operation:\"MODIFY\"}]"; run
  expect 0 '.items[0].status == "UNKNOWN" and .items[0].code == "SMOKE_PLAN_MAY_CHANGE"' 'preceding selector change'
  accepted; entry
  [ "$entry_rc" = 0 ] && [ "$(wc -l < "$TMP/entry-calls" | tr -d ' ')" = 1 ] && jq -e '.items[0].status == "PASS"' "$CHECK_RECORD" >/dev/null \
    || fail 'valid changed selection did not pass one entry check'
done
base; change '.implementation.points[0].changes=[{kind:"EXACT_FILE",path:"tests/smoke-a.sh",operation:"MODIFY"}]'; run; accepted
printf '#!/usr/bin/env bash\n# smoke-shards: restore | other\nexit 89\n' > tests/smoke-a.sh
entry
[ "$entry_rc" = 1 ] && [ "$(wc -l < "$TMP/entry-calls" | tr -d ' ')" = 1 ] && jq -e '.items[0].status == "FAIL" and .items[0].code == "SMOKE_CASE_NOT_FOUND"' "$CHECK_RECORD" > /dev/null \
  || fail 'removed selector was not stopped at unit entry'
# 자기 unit 의 변경·무관한 선행 변경은 추가 재확인을 예약하지 않는다.
printf '#!/usr/bin/env bash\n# smoke-shards: restore | safety\nexit 89\n' > tests/smoke-a.sh
base; change '.implementation.points[0].changes=[{kind:"EXACT_FILE",path:"src/unrelated.txt",operation:"MODIFY"}]
  | .implementation.points[1].changes=[{kind:"EXACT_FILE",path:"tests/smoke-a.sh",operation:"MODIFY"}]'; run
expect 0 '.items[0].status == "PASS"' 'self/unrelated change must not add checks'
# 앞 unit 이 새 파일을 만들기로 했을 때도 같은 진입 분기: 미생성은 FAIL, 생성 뒤는 PASS.
base; change '.implementation.points[0].changes=[{kind:"EXACT_FILE",path:"tests/smoke-new.sh",operation:"CREATE"}]
  | .units[1].targeted_test.argv=["bash","tests/run-smokes.sh","--strict-selectors","tests/smoke-new.sh"]'; run
expect 0 '.items[0].status == "UNKNOWN" and .items[0].code == "SMOKE_NO_MATCH"' 'preceding future file'
accepted; entry
[ "$entry_rc" = 1 ] && jq -e '.items[0].status == "FAIL" and .items[0].code == "SMOKE_NO_MATCH"' "$CHECK_RECORD" > /dev/null || fail 'missing future file was not rejected at entry'
printf '#!/usr/bin/env bash\nexit 89\n' > tests/smoke-new.sh
: > "$TMP/entry-calls"; entry
[ "$entry_rc" = 0 ] && [ "$(wc -l < "$TMP/entry-calls" | tr -d ' ')" = 1 ] && jq -e '.items[0].status == "PASS"' "$CHECK_RECORD" > /dev/null || fail 'created future file was not accepted at entry'
pass '선행 선택 파일·실행기 변경만 재확인: 기존/미래 파일 모두 진입 판정, 무관한 PASS는 0회'
