#!/usr/bin/env bash
# =============================================================
# 스모크: 피처 계약 처리기 차등 시험 — 고정된 기준 JS(tests/reference-js/e596faf, node 로 실행)와 Rust feature-contract 를 같은 입력으로 돌려 비교한다. 모델 호출 0회
# 파일 경로: tests/smoke-contract-parity.sh
# 사용법: bash tests/run-smokes.sh smoke-contract-parity   (Rust 런타임은 run-smokes 가 한 번 빌드·스테이징한다)
#
# 비교 규칙: 종료 코드가 같아야 한다. exit 0 은 stdout 바이트가 같아야 한다. exit 2 는 진단 줄 수·순서와 줄 바이트가 같아야 하고,
#   TOON_DECODE·TOON_ENCODE(codec 이 만든 문구) 줄만 message 를 빼고 비교한다. exit 1 은 두 쪽 모두 stdout 이 비고 stderr 가 "[feature-contract] " 한 줄이다(문구는 비교하지 않는다).
# 사례:
#   P0 기준 JS 사본의 SHA256SUMS 검증과 e596faf git blob 대조
#   P1 version·사용법 오류(명령 없음·알 수 없는 명령·인자 개수·알 수 없는 옵션·없는 파일·디렉터리)
#   P2 decode — 템플릿, tests/ 의 모든 contract.toon, TOON 경계 코퍼스(한글·일본어·이모지, 이스케이프, tabular·혼합 배열, 빈 값, 길이·들여쓰기 결함, 중복,
#      정수 모양·특수 key, 수 경계, 따옴표 없는 범위 밖 정수 토큰, BOM·NUL·CR·빈 문서·비객체 root)
#   P3 encode·canon·canon --sha — P2 가 받아들인 문서의 canonical JSON 과 strict JSON 경계 코퍼스(중복 key·이스케이프 중복, 뒤따르는 데이터, 비 UTF-8,
#      lone surrogate, BMP·보조 평면 key, 정수 모양·__proto__ key, -0, 1e-6, 1e-7, 1e21, ±(2^53-1), 2^53, underflow, overflow)
#   P4 check·ownership·diff·refs·journal 과 파생 명령 — tests/smoke-feature-contract.sh 사본의 모든 fc 호출(C2~C10 fixture·심은 반례)을 두 구현으로 돌려 비교
#   P5 직접 심은 반례 — ownership(역할·단계·request 동결·DOC_GAP), diff(id 없는 레코드·비객체 root·--closure), refs(contract/source/decision/code 참조·
#      revision diff·review), check --stale-base·옵션 경계, journal 경계, 미지원 키워드·잘못된 패턴 스키마 사본(둘 다 exit 1)
#   P6 tests/validator-cases 의 계약 — 사례 디렉터리를 worktree 로 보고 check
#   P7 파생 출력 — 다 unit fixture(unit 간 IMP·DEC 참조, UD 참조, gap 결속·미결속 결정, amendment, scope 확장, conventions)로 project(출력 파일)·
#      closure(stdout·--out·stdin)·evidence·payload(worker-unit·reviewer·fixer·worker-feature·validator-design·validator-impl)·fingerprint-input(모든 kind,
#      NUL 바이트, --with-versions = 기준 출력 + 기준 version 묶음)·gap-sync·gap-keys-taken 과 사용법·비객체 root·없는 참조 경계
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tests/runtime-fixture.sh"
source "$ROOT/tests/contract-fixture.sh"
REF_DIR="$ROOT/tests/reference-js/e596faf"
REF="$REF_DIR/scripts/feature-contract.mjs"
RUST="$FEATURE_SMOKE_RUNTIME_DIR/feature-contract"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke-contract-parity-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fails=0; cases=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
command -v node > /dev/null 2>&1 || { echo "node 가 없다 — 기준 JS 를 실행할 수 없다" >&2; exit 1; }

# ---- P0. 기준 JS 사본 무결성
reference_js_verify "$REF_DIR" || exit 1
echo "ok: P0 기준 JS SHA256SUMS·e596faf git blob"

# 진단 비교: 줄 수·순서가 같고, TOON_DECODE/TOON_ENCODE 줄은 message 를 뺀 필드, 그 밖의 줄은 바이트가 같아야 한다
DIAG_CMP="$WORK/diag_cmp.py"
cat > "$DIAG_CMP" <<'EOF'
import json, sys
a = open(sys.argv[1], 'rb').read().split(b'\n')
b = open(sys.argv[2], 'rb').read().split(b'\n')
if len(a) != len(b):
    sys.exit(1)
for x, y in zip(a, b):
    if x == y:
        continue
    try:
        jx, jy = json.loads(x), json.loads(y)
    except ValueError:
        sys.exit(1)
    if jx.get('rule') not in ('TOON_DECODE', 'TOON_ENCODE'):
        sys.exit(1)
    jx.pop('message', None); jy.pop('message', None)
    if jx != jy:
        sys.exit(1)
EOF

with_stdin() { if [ -n "${P_STDIN:-}" ]; then "$@" < "$P_STDIN"; else "$@"; fi; }
parity() { # label args... — 같은 인자로 두 구현을 돌려 비교한다
  # 인자 @OUT@ 은 구현마다 다른 출력 디렉터리로 바뀌고 exit 0 이면 그 안의 파일 바이트까지 비교한다. P_STDIN 은 두 구현이 각각 읽는 stdin 파일,
  # P_EXPECT 는 기준 JS 의 기대 종료 코드(정상 fixture 가 실제로 받아들여졌는지 확인)
  local label="$1" d rj rr; shift
  cases=$((cases + 1)); d="$WORK/run"; rm -rf "$d"; mkdir -p "$d"
  with_stdin node "${P_REF:-$REF}" "${@//@OUT@/$d/js-dir}" > "$d/js.out" 2> "$d/js.err"; rj=$?
  with_stdin "${P_RUST:-$RUST}" "${@//@OUT@/$d/rs-dir}" > "$d/rs.out" 2> "$d/rs.err"; rr=$?
  [ -z "${P_EXPECT:-}" ] || [ "$rj" = "$P_EXPECT" ] || fail "$label: 기준 JS exit $rj (기대 $P_EXPECT) — $(head -c 300 "$d/js.out" "$d/js.err")"
  if [ "$rj" != "$rr" ]; then fail "$label: exit JS $rj / Rust $rr — JS: $(head -c 300 "$d/js.out" "$d/js.err") Rust: $(head -c 300 "$d/rs.out" "$d/rs.err")"; return; fi
  case "$rj" in
    0) cmp -s "$d/js.out" "$d/rs.out" || fail "$label: stdout 바이트 다름 — JS: $(head -c 300 "$d/js.out") / Rust: $(head -c 300 "$d/rs.out")"
       if [ -e "$d/js-dir" ] || [ -e "$d/rs-dir" ]; then
         diff -r "$d/js-dir" "$d/rs-dir" > "$d/dir.diff" 2>&1 || fail "$label: 출력 파일 다름 — $(head -c 400 "$d/dir.diff")"
       fi;;
    2) python3 "$DIAG_CMP" "$d/js.out" "$d/rs.out" || fail "$label: 진단 다름 — JS: $(head -c 400 "$d/js.out") / Rust: $(head -c 400 "$d/rs.out")";;
    1) [ ! -s "$d/js.out" ] && [ ! -s "$d/rs.out" ] && [ "$(grep -c . "$d/rs.err")" = 1 ] && grep -q '^\[feature-contract\] ' "$d/rs.err" \
         || fail "$label: exit 1 형식 다름 — Rust stdout: $(head -c 200 "$d/rs.out") stderr: $(head -c 200 "$d/rs.err")";;
    *) fail "$label: 예상 밖 exit $rj";;
  esac
  [ "$rj" = 0 ] && [ -n "${KEEP_TO:-}" ] && cp "$d/js.out" "$KEEP_TO"
  return 0
}

# ---- P1. version·사용법 오류
EXIST="$WORK/exist.json"; printf '{}' > "$EXIST"
parity "P1 version" version
parity "P1 version 추가 인자" version extra --x
parity "P1 명령 없음"
parity "P1 알 수 없는 명령" nope
parity "P1 --runtime-info 밖의 옵션 명령" --sha
parity "P1 decode 인자 없음" decode
parity "P1 decode 인자 둘" decode "$EXIST" "$EXIST"
parity "P1 decode 알 수 없는 옵션" decode --x "$EXIST"
parity "P1 encode 인자 없음" encode
parity "P1 canon 경로 없음" canon --sha
parity "P1 canon 알 수 없는 옵션" canon --bogus "$EXIST"
parity "P1 canon -- 옵션" canon -- "$EXIST"
parity "P1 decode 없는 파일" decode "$WORK/missing.toon"
parity "P1 encode 없는 파일" encode "$WORK/missing.json"
parity "P1 canon 디렉터리" canon "$WORK"
echo "ok: P1 version·사용법 오류"

# ---- P2. decode — 받아들인 문서는 canonical JSON 을 P3 입력으로 남긴다
ACCEPTED="$WORK/accepted"; mkdir -p "$ACCEPTED"; n_acc=0
decode_case() { # label file
  KEEP_TO="$ACCEPTED/$n_acc.json" parity "P2 decode $1" decode "$2"
  [ ! -f "$ACCEPTED/$n_acc.json" ] || n_acc=$((n_acc + 1))
}
decode_case "템플릿" "$ROOT/.claude/skills/feature/templates/feature-contract.toon"
while IFS= read -r f; do decode_case "${f#"$ROOT"/}" "$f"; done < <(find "$ROOT/tests" -name contract.toon -not -path '*/reference-js/*' | LC_ALL=C sort)
T="$WORK/toon"; mkdir -p "$T"; nt=0
toon() { # label printf-format [args] — 코퍼스 문서를 만들어 decode 비교
  local label="$1" f; shift; nt=$((nt + 1)); f="$T/$nt.toon"
  # shellcheck disable=SC2059 # 코퍼스는 printf 형식으로 바이트를 만든다
  printf "$@" > "$f"; decode_case "$label" "$f"
}
toon "한글·일본어·이모지" 'name: 가나다\nja: 日本語テキスト\nemoji: "😀 ok"\n키: 값\n"😀": 1\n'
toon "이스케이프" 'a: "q\\"b\\\\c\\nd\\te"\nb: "\\u0001x"\nc: "a,b"\nd: "- x"\ne: "#x"\n'
toon "tabular" 'rows[2]{id,name}:\n  1,a\n  2,"b c"\n'
toon "tabular 파이프" 'rows[2|]{id|name}:\n  1|a\n  2|b\n'
toon "혼합 배열" 'items[3]:\n  - 1\n  - k: v\n    o: 2\n  - [2]: a,b\n'
toon "빈 값" 'obj:\nempty: ""\narr[0]:\nnested:\n  inner:\n'
toon "인라인 배열" 'tags[3]: a,"b,c",3\n'
toon "길이 결함" 'a[3]: 1,2\n'
toon "tabular 열 수 결함" 'rows[1]{a,b}:\n  1\n'
toon "들여쓰기 결함" 'a:\n   b: 1\n'
toon "탭 들여쓰기" 'a:\n\tb: 1\n'
toon "중복 key" 'a: 1\na: 2\n'
toon "뒤따르는 입력" 'a: 1\n  b: 2\n'
toon "닫히지 않은 따옴표" 'a: "x\n'
toon "정수 모양 key" '"10": a\n"2": b\nz: c\n"01": d\n'
toon "특수 key" '__proto__: 1\nconstructor: 2\nprototype: 3\n'
toon "수 경계" 'a: 9007199254740991\nb: -9007199254740991\nc: 1e-7\nd: 0.000001\ne: -0\nf: 05\ng: 1.50\nh: 1E3\ni: 0.1\n'
toon "2^53" 'a: 9007199254740992\n'
toon "-2^53-1" 'a: -9007199254740993\n'
toon "큰 소수" 'a: 1.5e300\n'
toon "1e400" 'a: 1e400\n'
toon "범위 밖 정수 토큰(값)" 'v: 123456789012345678901234567890\n'
toon "범위 밖 정수 토큰(음수)" 'v: -99999999999999999999999\n'
toon "범위 밖 정수 토큰(인라인)" 'a[2]: 1,123456789012345678901234567890\n'
toon "범위 밖 정수 토큰(파이프)" 'a[2|]: 1|123456789012345678901234567890\n'
toon "범위 밖 정수 토큰(tabular)" 'rows[2]{a,b}:\n  1,x\n  123456789012345678901234567890,y\n'
toon "범위 밖 정수 토큰(목록)" 'items[2]:\n  - 123456789012345678901234567890\n  - k: 99999999999999999999999\n'
toon "범위 밖 정수 토큰(따옴표)" 'v: "123456789012345678901234567890"\n'
toon "u64 경계 토큰" 'a: 18446744073709551615\nb: 18446744073709551616\nc: 18446744073709551617\n'
toon "400자리 정수 토큰" "v: $(printf '9%.0s' $(seq 1 400))\n"
toon "BOM" '\357\273\277a: 1\n'
toon "NUL" 'a: 1\000\n'
toon "CR" 'a: 1\r\n'
toon "비 UTF-8" 'a: \377\n'
toon "빈 문서" ''
toon "공백 문서" '  \n\n'
toon "NBSP 문서" '\302\240\n'
toon "배열 root" '[2]: 1,2\n'
toon "문자열 root" 'hello\n'
toon "수 root" '42\n'
toon "null root" 'null\n'
toon "true root" 'true\n'
toon "주석" '# c\na: 1\n'
toon "key 따옴표·콜론" '"a:b": 1\n"x y": "z"\n'
toon "중첩 목록 tabular" 'items[1]:\n  - users[2]{id}:\n      1\n      123456789012345678901234567890\n    other: x\n'
echo "ok: P2 decode $nt 코퍼스 + 템플릿·contract.toon (받아들인 문서 $n_acc)"

# ---- P3. encode·canon·canon --sha
J="$WORK/json"; mkdir -p "$J"; nj=0
json() { # label printf-format — strict JSON 코퍼스
  local label="$1" f; shift; nj=$((nj + 1)); f="$J/$nj.json"
  # shellcheck disable=SC2059
  printf "$@" > "$f"
  parity "P3 canon $label" canon "$f"; parity "P3 canon --sha $label" canon --sha "$f"; parity "P3 encode $label" encode "$f"
}
json "중복 key" '{"a":1,"a":2}'
json "이스케이프 중복 key" '{"a":1,"\\u0061":2}'
json "중첩 중복 key" '{"x":{"k":1,"k":2}}'
json "뒤따르는 데이터" '{} x'
json "두 값" '{}{}'
json "비 UTF-8" '{"a":"\377"}'
json "BOM" '\357\273\277{}'
json "lone surrogate 값" '{"s":"x\\ud800y"}'
json "lone surrogate key" '{"\\udc00":1}'
json "lone surrogate 배열" '{"a":["ok","\\udbff"]}'
json "BMP·보조 평면 key" '{"\\uffff":1,"가":2,"😀":3,"\\ud83d\\ude00x":4,"a":5}'
json "정수 모양 key" '{"10":1,"2":2,"a":3,"01":4,"4294967295":5,"4294967294":6,"-1":7}'
json "__proto__ key" '{"__proto__":1,"constructor":{"prototype":2}}'
json "수 경계" '{"z":-0,"a":1e-6,"b":1e-7,"c":9007199254740991,"d":-9007199254740991,"e":0.1,"f":1.5,"g":-2.5e-8,"h":123.456,"i":1E2}'
json "1e21" '{"a":1e21}'
json "2^53" '{"a":[1,9007199254740992]}'
json "underflow" '{"a":1e-400}'
json "overflow" '{"a":1e400}'
json "문법 결함" '{"a":01}'
json "문법 결함 2" '{"a":.5}'
json "문법 결함 3" '{"a":1.}'
json "문법 결함 4" '{"a":tru}'
json "문법 결함 5" '{"a":-}'
json "이스케이프 결함" '{"a":"\\x"}'
json "제어 문자" '{"a":"\001"}'
json "닫히지 않은 문자열" '{"a":"x'
json "빈 입력" ''
json "공백 입력" '  \n'
json "배열 root" '[1,2]'
json "문자열 root" '"x"'
json "null root" 'null'
json "빈 객체" '{}'
json "특수 문자열" '{"a":"","b":" x","c":"true","d":"1","e":"-x","f":"a:b","g":"\\u2028","h":"\\u001f","i":"#c","j":"[x]","k":"tab\\tx"}'
json "tabular·혼합" '{"rows":[{"a":1,"b":"x"},{"a":2,"b":"y"}],"mix":[1,{"k":"v"},[1,2],"s"],"deep":{"x":{"y":[]}}}'
json "작은 지수 수 배열" '{"a":[1e-7,2],"t":[{"v":1e-9,"w":"x"},{"v":2,"w":"y"}],"l":[{"k":1e-8},3]}'
for f in "$ACCEPTED"/*.json; do
  [ -f "$f" ] || continue
  parity "P3 canon $(basename "$f")" canon "$f"; parity "P3 canon --sha $(basename "$f")" canon --sha "$f"; parity "P3 encode $(basename "$f")" encode "$f"
done
echo "ok: P3 encode·canon·canon --sha $nj 코퍼스 + 받아들인 문서 $n_acc"

# ---- P4. check·ownership·diff·refs·journal — tests/smoke-feature-contract.sh 의 C2~C10 fixture·반례를 그대로 쓴다.
# 그 스모크의 사본을 기준 JS 로 돌리되, 모든 fc 호출을 두 구현으로 돌려 비교하는 dual 래퍼로 바꾼다(이 단계 밖 명령은 기준 JS 만 실행한다).
DUAL="$WORK/dual-fc.sh"; DUAL_LOG="$WORK/dual-mismatch.log"; : > "$DUAL_LOG"; mkdir -p "$WORK/dual"
cat > "$DUAL" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  check|ownership|diff|refs|journal|version|decode|encode|canon|project|closure|evidence|payload|fingerprint-input|gap-sync|gap-keys-taken) ;;
  *) exec node "$DUAL_REF" "$@";;
esac
d="$(mktemp -d "$DUAL_DIR/c-XXXXXX")"
# --conventions - 의 stdin 은 한 번 받아 두 구현에 같은 바이트로 준다. --out 은 기준 JS 가 원래 디렉터리에, Rust 는 따로 쓰고 파일을 비교한다
in=/dev/null; out=""; rs_args=(); prev=""
for a in "$@"; do
  if [ "$prev" = --conventions ] && [ "$a" = - ]; then cat > "$d/stdin"; in="$d/stdin"; fi
  if [ "$prev" = --out ]; then out="$a"; a="$d/rs-dir"; fi
  rs_args+=("$a"); prev="$a"
done
node "$DUAL_REF" "$@" < "$in" > "$d/js.out" 2> "$d/js.err"; rj=$?
"$DUAL_RUST" "${rs_args[@]}" < "$in" > "$d/rs.out" 2> "$d/rs.err"; rr=$?
ok=1
if [ "$rj" != "$rr" ]; then ok=0
else
  case "$rj" in
    0) cmp -s "$d/js.out" "$d/rs.out" || ok=0
       if [ -n "$out" ]; then for f in "$d/rs-dir"/*; do cmp -s "$f" "$out/$(basename "$f")" || ok=0; done; fi;;
    2) python3 "$DUAL_CMP" "$d/js.out" "$d/rs.out" || ok=0;;
    1) [ ! -s "$d/rs.out" ] && [ "$(grep -c . "$d/rs.err")" = 1 ] || ok=0;;
  esac
fi
[ "$ok" = 1 ] || printf 'MISMATCH %s — exit JS %s / Rust %s\n  JS: %s\n  Rust: %s\n' "$*" "$rj" "$rr" "$(head -c 400 "$d/js.out" "$d/js.err")" "$(head -c 400 "$d/rs.out" "$d/rs.err")" >> "$DUAL_LOG"
printf '%d\n' 1 >> "$DUAL_DIR/count"
cat "$d/js.out"; cat "$d/js.err" >&2
exit "$rj"
EOF
SMOKE_COPY="$WORK/dual/smoke-feature-contract.sh"
sed -e 's|^PROJECT_SRC=.*|PROJECT_SRC="$DUAL_ROOT"|' -e 's|^fc() { "\$FC_BIN" "\$@"; }$|fc() { bash "$DUAL" "$@"; }|' \
  "$ROOT/tests/smoke-feature-contract.sh" > "$SMOKE_COPY"
grep -q '^fc() { bash "\$DUAL" "\$@"; }$' "$SMOKE_COPY" || fail "P4: smoke-feature-contract.sh 의 fc 정의를 dual 래퍼로 바꾸지 못함"
: > "$WORK/dual/count"
DUAL_ROOT="$ROOT" DUAL="$DUAL" DUAL_REF="$REF" DUAL_RUST="$RUST" DUAL_CMP="$DIAG_CMP" DUAL_DIR="$WORK/dual" DUAL_LOG="$DUAL_LOG" \
  bash "$SMOKE_COPY" > "$WORK/dual/smoke.log" 2>&1 || fail "P4: 기준 JS 로 돌린 smoke-feature-contract 사본 실패 — $(tail -5 "$WORK/dual/smoke.log")"
n_dual="$(grep -c . "$WORK/dual/count")"; cases=$((cases + n_dual))
[ "$n_dual" -gt 50 ] || fail "P4: 비교한 fc 호출이 너무 적다($n_dual)"
[ ! -s "$DUAL_LOG" ] || { fail "P4: C2~C10 의 fc 호출 중 두 구현이 다름($(grep -c '^MISMATCH' "$DUAL_LOG")건)"; cat "$DUAL_LOG" >&2; }
echo "ok: P4 smoke-feature-contract C2~C10 fc 호출 $n_dual 건 비교"

# ---- P5. 직접 심은 반례 — ownership·refs·stale·journal·diff 경계, 미지원 키워드 스키마 사본
F="$WORK/fx"; WT5="$F/wt"; mkdir -p "$WT5/docs" "$WT5/src"
printf 'line one\nline two\n' > "$WT5/docs/order-spec.md"; printf 'a\nb\nc\n' > "$WT5/src/a.js"
# 기준 JS 는 버전 1 만 안다 — 템플릿에서 만드는 P5·P7 문서는 버전 1 로 줄여 비교한다
node "$REF" decode "$ROOT/.claude/skills/feature/templates/feature-contract.toon" > "$F/template.json" || fail "P5: 템플릿 decode 실패"
jq "$CONTRACT_FIXTURE_TO_V1" "$F/template.json" > "$F/impl.json" || fail "P5: 템플릿의 버전 1 축소 실패"
jq 'del(.implementation, .approach, .units) | .stage = "DESIGN"' "$F/impl.json" > "$F/design.json"
cat > "$F/journal.jsonl" <<'EOF'
{"type":"USER_DECISION","id":"UD-001","scope":"design","question":"q1","answer":"a1","source":{"kind":"ASK_USER_QUESTION"},"recorded_at":"2026-01-15T10:00:00+09:00"}
{"type":"USER_DECISION","id":"UD-002","scope":"impl","question":"q2","answer":"a2","link":{"kind":"WORKER_GAP","key":"01-credit-check#1"},"source":{"kind":"USER_MESSAGE"},"recorded_at":"2026-01-16T10:00:00+09:00"}
EOF
jqf() { jq "$2" "$F/impl.json" > "$F/$1.json" || fail "P5: jq 필터 실패 ($1)"; }
# ownership
jqf des-edit '.design.contracts[0].statement = "changed"'
jqf req-edit '.request.requirements[0].statement = "changed"'
jqf imp-edit '.implementation.points[0].responsibility = "changed" | .units[0].title = "changed"'
jqf scope-edit '.implementation.points[0].changes[0].path = "src/other.js"'
jqf unit-edit '.units[0].title = "changed"'
jqf req-add '.request.requirements += [{"id":"REQ-090","kind":"BEHAVIOR","statement":"x","source_refs":["SRC-001"]}]'
jqf req-add-amd '.request.requirements += [{"id":"REQ-090","kind":"BEHAVIOR","statement":"x","source_refs":[]}] | .request.amendments += [{"id":"AMD-090","user_decision_ref":"UD-001","supersedes":[],"adds":["REQ-090"],"statement":"x"}]'
jqf src-drop '.request.sources = .request.sources[1:]'
jqf dec-gap '.approach.decisions[0].reason = "gap fix" | .approach.decisions[0].resolved_gap_refs = ["01-credit-check#1"]'
jqf dec-nogap '.approach.decisions[0].reason = "gap fix"'
jqf dec-drop '.approach.decisions = .approach.decisions[1:]'
jqf dec-new-gap '.approach.decisions += [.approach.decisions[0] | .id = "DEC-090" | .resolved_gap_refs = ["01-credit-check#1"]]'
jq '.request' "$F/impl.json" > "$F/frozen.json"
own() { parity "P5 ownership $1" ownership "${@:2}"; }
own "designer design 정상" --role DESIGNER --target design "$F/impl.json" "$F/des-edit.json"
own "designer design 이 request 변경" --role DESIGNER --target design "$F/impl.json" "$F/req-edit.json"
own "designer design 이 구현 변경" --role DESIGNER --target design "$F/impl.json" "$F/imp-edit.json"
own "designer impl 이 design 변경" --role DESIGNER --target impl "$F/impl.json" "$F/des-edit.json"
own "designer impl 이 scope 변경" --role DESIGNER --target impl "$F/impl.json" "$F/scope-edit.json"
own "designer impl 정상" --role DESIGNER --target impl "$F/impl.json" "$F/unit-edit.json"
own "designer design 이 절 추가" --role DESIGNER --target design "$F/design.json" "$F/impl.json"
own "designer 에 -" --role DESIGNER --target design - "$F/impl.json"
own "orchestrator 새 IMPL 미승인" --role ORCHESTRATOR --target impl - "$F/impl.json"
own "orchestrator 새 IMPL 승인" --role ORCHESTRATOR --target impl --design-accepted 1 - "$F/impl.json"
own "orchestrator IMPL→DESIGN" --role ORCHESTRATOR --target design "$F/impl.json" "$F/design.json"
own "orchestrator design-accepted 2" --role ORCHESTRATOR --target impl --design-accepted 2 - "$F/impl.json"
own "request 동결 유지" --role ORCHESTRATOR --target design --request-frozen "$F/frozen.json" "$F/impl.json" "$F/des-edit.json"
own "request 동결 변경" --role ORCHESTRATOR --target design --request-frozen "$F/frozen.json" "$F/impl.json" "$F/req-edit.json"
own "request 동결 뒤 REQ 추가" --role ORCHESTRATOR --target design --request-frozen "$F/frozen.json" "$F/impl.json" "$F/req-add.json"
own "request 동결 뒤 새 amendment 로 REQ 추가" --role ORCHESTRATOR --target design --request-frozen "$F/frozen.json" "$F/impl.json" "$F/req-add-amd.json"
own "request 동결 뒤 출처 삭제" --role ORCHESTRATOR --target design --request-frozen "$F/frozen.json" "$F/impl.json" "$F/src-drop.json"
own "DOC_GAP gap key 결정" --role ORCHESTRATOR --target impl --design-accepted 1 --doc-gap-base "$F/impl.json" --gap-keys "01-credit-check#1" "$F/impl.json" "$F/dec-gap.json"
own "DOC_GAP gap key 없는 결정" --role ORCHESTRATOR --target impl --design-accepted 1 --doc-gap-base "$F/impl.json" --gap-keys "01-credit-check#1" "$F/impl.json" "$F/dec-nogap.json"
own "DOC_GAP unit 변경" --role ORCHESTRATOR --target impl --design-accepted 1 --doc-gap-base "$F/impl.json" --gap-keys "x#1,,01-credit-check#1" "$F/impl.json" "$F/unit-edit.json"
own "DOC_GAP 결정 삭제" --role ORCHESTRATOR --target impl --design-accepted 1 --doc-gap-base "$F/impl.json" --gap-keys "01-credit-check#1" "$F/impl.json" "$F/dec-drop.json"
own "DOC_GAP 새 결정" --role ORCHESTRATOR --target impl --design-accepted 1 --doc-gap-base "$F/impl.json" --gap-keys "01-credit-check#1" "$F/impl.json" "$F/dec-new-gap.json"
own "doc-gap-base 만" --role ORCHESTRATOR --target impl --doc-gap-base "$F/impl.json" - "$F/impl.json"
own "role 없음" --target impl - "$F/impl.json"
own "인자 하나" --role ORCHESTRATOR --target impl "$F/impl.json"
own "값 없는 옵션" --role
# diff 경계
printf '{"units":[{"id":"u1","a":1},{"x":2},{"id":"u1","a":3}]}' > "$F/d1.json"; printf '{"units":[{"x":2},{"id":"u2"}],"stage":"IMPL"}' > "$F/d2.json"
parity "P5 diff id 없는 레코드·중복 id" diff "$F/d1.json" "$F/d2.json"
printf '[1,2]' > "$F/arr.json"; printf '"s"' > "$F/str.json"; printf 'null' > "$F/null.json"
parity "P5 diff 배열 root" diff "$F/arr.json" "$F/impl.json"
parity "P5 diff 문자열 root" diff "$F/str.json" "$F/d1.json"
parity "P5 diff null root" diff "$F/null.json" "$F/d1.json"
printf '{"units":[null]}' > "$F/dnull.json"; parity "P5 diff null 레코드" diff "$F/dnull.json" "$F/d1.json"
parity "P5 diff 인자 하나" diff "$F/d1.json"
parity "P5 diff design→impl" diff "$F/design.json" "$F/impl.json"
mkdir -p "$F/ca" "$F/cb"
printf '{"unit":{"id":"01-a","title":"x"},"records":[{"id":"REQ-001","s":1}],"decisions":[{"id":"UD-001","a":1}]}' > "$F/ca/local.json"
printf '{"unit":{"id":"01-a","title":"y"},"records":[{"id":"REQ-002"}],"decisions":[{"id":"UD-001","a":1}]}' > "$F/cb/local.json"
printf '{"conventions":"a","schema":1}' > "$F/ca/global.json"; printf '{"conventions":"b","extra":null}' > "$F/cb/global.json"
parity "P5 diff --closure" diff --closure "$F/ca" "$F/cb"
parity "P5 diff --closure 같은 디렉터리" diff --closure "$F/ca" "$F/ca"
parity "P5 diff --closure 없는 디렉터리" diff --closure "$F/ca" "$F/none"
# refs
SPEC="$F/spec-review.json"
cat > "$SPEC" <<'EOF'
{"verdict":"BLOCK","blocking_issues":[
 {"id":"V-001","basis_refs":["contract:DES-001","contract:DES-001/statement","contract:DES-001/evidence/0/path","contract:DES-001/evidence/9","contract:DES-999","contract:IMP-001","contract:REQ-001/source_refs/0","source:docs/order-spec.md:L1-L2","source:docs/order-spec.md:L1-L3","source:docs/order-spec.md:L2-L1","source:../x.md:L1-L1","source:docs/none.md:L1-L1","decision:UD-001","decision:UD-002","decision:UD-009","bogus"],
  "conflict_refs":["contract:AC-001"],"code_refs":["src/a.js:L1-L3","src/a.js:L0-L1","src/a.js:L1-L4","nofile:L1-L1","no-range"],
  "origin":"REVISION_REGRESSION","revision_ref":"contract:DES-001/statement"},
 {"id":"V-002","basis_refs":[],"origin":"NEWLY_EXPOSED_BY_REVISION","revision_ref":"contract:DES-002"},
 {"id":"V-003","origin":"REVISION_REGRESSION","revision_ref":""},
 {"id":"V-004","origin":"PRE_EXISTING","revision_ref":"contract:DES-002"},
 {"id":"V-005","origin":"REVISION_REGRESSION"}]}
EOF
printf '{"issues":[{"id":"R-001","basis_refs":["contract:IMP-001","contract:01-credit-check/targeted_test/argv/0","decision:UD-002","source:src/a.js:L1-L1","contract:DES-001/nope"],"code_refs":["nofile:L1-L1"]}]}' > "$F/impl-review.json"
parity "P5 diff 라운드 diff 생성" diff "$F/impl.json" "$F/des-edit.json"
node "$REF" diff "$F/impl.json" "$F/des-edit.json" > "$F/round.diff"
parity "P5 refs design" refs --stage design --worktree "$WT5" --journal "$F/journal.jsonl" "$F/impl.json" "$SPEC"
parity "P5 refs design + diff" refs --stage design --worktree "$WT5" --journal "$F/journal.jsonl" --diff "$F/round.diff" "$F/impl.json" "$SPEC"
parity "P5 refs impl + diff" refs --stage impl --worktree "$WT5" --journal "$F/journal.jsonl" --diff "$F/round.diff" "$F/impl.json" "$SPEC"
parity "P5 refs review" refs --stage review --worktree "$WT5" --journal "$F/journal.jsonl" "$F/impl.json" "$F/impl-review.json"
parity "P5 refs journal 없음" refs --stage impl --worktree "$WT5" --journal "$F/none.jsonl" "$F/impl.json" "$SPEC"
printf '{"blocking_issues":[]}' > "$F/empty-review.json"
parity "P5 refs 이슈 없음" refs --stage design --worktree "$WT5" "$F/impl.json" "$F/empty-review.json"
parity "P5 refs 잘못된 stage" refs --stage nope --worktree "$WT5" "$F/impl.json" "$SPEC"
parity "P5 refs worktree 없음" refs --stage design --worktree "$F/no-wt" "$F/impl.json" "$SPEC"
# check --stale-base·journal 경계
jqf stale '.implementation.points[0].changes[0].path = "./src/x.js"'
jqf stale-up '.implementation.points[0].changes[0].path = "./src/x.js" | .design.contracts[0].requirement_refs += ["REQ-099"]'
chk5() { parity "P5 check $1" check --stage IMPL --feature-id template-example --worktree "$WT5" --journal "$F/journal.jsonl" "${@:2}"; }
chk5 "stale 만" --stale-base "$F/stale.json" "$F/stale.json"
chk5 "stale + 상류 결함" --stale-base "$F/stale.json" "$F/stale-up.json"
chk5 "stale-base 가 다름" --stale-base "$F/impl.json" "$F/stale.json"
chk5 "stage 없음" --stage "" "$F/impl.json"
parity "P5 check feature-id 빈 값" check --stage IMPL --feature-id "" --worktree "$WT5" "$F/impl.json"
printf 'bad \377\n' > "$F/req-bad.txt"
chk5 "비 UTF-8 request.txt" --request-txt "$F/req-bad.txt" "$F/impl.json"
chk5 "없는 journal" --journal "$F/none.jsonl" "$F/impl.json"
parity "P5 check 없는 worktree" check --stage IMPL --feature-id template-example --worktree "$F/no-wt" "$F/impl.json"
parity "P5 check 배열 root" check --stage DESIGN --feature-id x --worktree "$WT5" "$F/arr.json"
jn() { printf "$2" > "$F/j-$1.jsonl"; parity "P5 journal $1" journal --view all "$F/j-$1.jsonl"; }
jn "빈 파일" ''
jn "끝 개행 없음" '{"type":"DISPOSITION","role":"DESIGNER","stage":"design","round":1,"issue_id":"R1-001","disposition":"ACCEPT","reason":"x","recorded_at":"t"}'
jn "비 UTF-8" '\377\n'
jn "객체 아닌 줄" '[1]\n"x"\n'
jn "type 없음" '{"id":"UD-1"}\n'
parity "P5 journal ledger-lines 숫자 아님" journal --view all --ledger-lines x --ledger-sha y "$F/journal.jsonl"
parity "P5 journal ledger-sha 만" journal --view all --ledger-sha y "$F/journal.jsonl"
parity "P5 journal 큰 ledger-lines" journal --view all --ledger-lines 99999999999 --ledger-sha y "$F/journal.jsonl"
parity "P5 journal ledger 0줄" journal --view impl --ledger-lines 0 --ledger-sha "$(printf '' | shasum -a 256 | cut -d' ' -f1)" "$F/journal.jsonl"
parity "P5 journal view 없음" journal "$F/journal.jsonl"
# 미지원 키워드·잘못된 패턴 스키마 사본: JS 는 scripts/../schemas, Rust 는 bin/../schemas 를 읽는다 — 둘 다 exit 1
for bad in 'minLength|."$defs".text.minLength = 1' 'oneOf|.properties.units.oneOf = []' 'pattern|."$defs".text.pattern = "("' 'ref|.properties.stage["$ref"] = "#/$defs/none"' 'type|.properties.stage.type = "text"'; do
  name="${bad%%|*}"; SCJ="$F/sc-js-$name"; SCR="$F/sc-rs-$name"
  mkdir -p "$SCJ/schemas" "$SCR/schemas" "$SCR/bin"; cp -R "$REF_DIR/scripts" "$SCJ/"; cp "$RUST" "$SCR/bin/"
  jq "${bad#*|}" "$REF_DIR/schemas/feature-contract.schema.json" > "$SCJ/schemas/feature-contract.schema.json"
  cp "$SCJ/schemas/feature-contract.schema.json" "$SCR/schemas/"
  P_REF="$SCJ/scripts/feature-contract.mjs" P_RUST="$SCR/bin/feature-contract" parity "P5 스키마 사본 $name (check)" check --stage IMPL --feature-id template-example --worktree "$WT5" "$F/impl.json"
  P_REF="$SCJ/scripts/feature-contract.mjs" P_RUST="$SCR/bin/feature-contract" parity "P5 스키마 사본 $name (journal)" journal --view all "$F/journal.jsonl"
done
echo "ok: P5 ownership·diff·refs·stale·journal 경계·스키마 사본"

# ---- P6. validator-cases 계약 — 사례 디렉터리를 worktree 로 보고 request.txt·decisions.jsonl 과 함께 check(계약 단계와 DESIGN)
nv=0
for case in "$ROOT"/tests/validator-cases/*/; do
  case="${case%/}"; [ -f "$case/input/contract.toon" ] || continue
  vj="$F/vc-$(basename "$case").json"
  node "$REF" decode "$case/input/contract.toon" > "$vj" || { fail "P6: $(basename "$case") decode 실패"; continue; }
  for stage in "$(jq -r .stage "$vj")" DESIGN; do
    parity "P6 check $(basename "$case") $stage" check --stage "$stage" --feature-id validator-case --worktree "$case" \
      --request-txt "$case/input/request.txt" --journal "$case/input/decisions.jsonl" "$vj"
  done
  nv=$((nv + 1))
done
[ "$nv" -gt 0 ] || fail "P6: validator-cases 계약이 없다"
echo "ok: P6 validator-cases 계약 $nv 개 check"

# ---- P7. 파생 출력 — project·closure·evidence·payload(모든 역할)·fingerprint-input(모든 kind, --with-versions)·gap-sync·gap-keys-taken
# 다 unit 계약(P5 템플릿): unit 간 IMP·DEC 참조, UD 참조(user_decision_refs·basis_refs·amendment), gap 결속(WORKER_GAP·REVIEW_ISSUE)·미결속 결정,
# amendment 로 더한 REQ, scope 확장, conventions 문구. 정상 사례는 기준 JS 가 exit 0 인지도 본다(P_EXPECT)
jq '.implementation.points[0].user_decision_refs = ["UD-003"]
  | .approach.decisions[1].basis_refs = ["UD-004"]
  | .approach.decisions[1].resolved_gap_refs = ["R1-001"]
  | .approach.decisions[1].evidence = [{"kind":"FACT","path":"src/a.js","start_line":1,"end_line":2,"fact":"두 줄."}]
  | .request.requirements += [{"id":"REQ-090","kind":"BEHAVIOR","statement":"Late requirement — 늦은 요구.","source_refs":["SRC-001"]}]
  | .request.amendments += [{"id":"AMD-090","date":"2026-02-01","user_decision_ref":"UD-006","supersedes":[],"adds":["REQ-090"],"affected_subjects":["limit"],"excluded_subjects":["capture"]}]
  | .design.contracts[1].requirement_refs += ["REQ-090"]
  | .request.sources += [{"id":"SRC-090","kind":"SPEC_DOCUMENT","path":"docs/none.md"}]' "$F/impl.json" > "$F/multi.json" || fail "P7: 다 unit fixture 작성 실패"
ud() { printf '{"type":"USER_DECISION","id":"%s","scope":"%s","question":"%s","answer":"a","source":{"kind":"USER_MESSAGE"},"recorded_at":"t"%s}\n' "$@"; }
{ cat "$F/journal.jsonl"
  ud UD-003 impl "IMP 가 참조 😀" ''
  ud UD-004 impl "DEC basis" ''
  ud UD-005 impl "리뷰 gap" ',"link":{"kind":"REVIEW_ISSUE","key":"R1-001"}'
  ud UD-006 design "amendment 근거" ''
  ud UD-007 impl "미결속 impl" ''
  ud UD-008 design "미결속 design" ''
  ud UD-009 impl "다른 unit gap" ',"link":{"kind":"WORKER_GAP","key":"03-none#1"}'
  printf '%s\n' '{"type":"DISPOSITION","role":"DESIGNER","stage":"design","round":1,"issue_id":"R1-001","disposition":"ACCEPT","reason":"x","recorded_at":"t"}'
} > "$F/multi.jsonl"
printf '%s\n' '[{"unit":"02-repository-reuse","paths":["src/orders/extra.js","docs/order-spec.md"]},{"unit":"01-credit-check","paths":["src/orders/extra.js"]},{"unit":"09-none","paths":["z.md"]}]' > "$F/ext.json"
printf '%s\n' '{"unit":"01-credit-check","paths":["a"]}' > "$F/ext-obj.json"
printf '%s\n' '[{"unit":"01-credit-check","paths":["../a"]}]' > "$F/ext-dotdot.json"
printf '%s\n' '[{"unit":1,"paths":["a"]}]' > "$F/ext-unit.json"
printf '%s\n' '[{"unit":"01-credit-check","paths":["a/"]}]' > "$F/ext-slash.json"
printf '# 컨벤션\n- 들여쓰기 2칸 😀\n' > "$F/conventions.md"
printf '주문 한도를 넘으면 거절한다.\nsecond line\n\n' > "$F/request.txt"
jq '.units[0].implementation_refs += ["IMP-099"]' "$F/multi.json" > "$F/dangling-imp.json"
jq '.implementation.points[1].design_refs += ["DES-099"]' "$F/multi.json" > "$F/dangling-des.json"
ok7() { P_EXPECT=0 parity "P7 $1" "${@:2}"; }
UNITS="01-credit-check 02-repository-reuse"
# project
ok7 "project" project --out @OUT@ "$F/multi.json"
ok7 "project scope 확장" project --out @OUT@ --scope-extensions "$F/ext.json" "$F/multi.json"
ok7 "project 템플릿" project --out @OUT@ "$F/impl.json"
for e in obj dotdot unit slash; do parity "P7 project scope 확장 결함 $e" project --out @OUT@ --scope-extensions "$F/ext-$e.json" "$F/multi.json"; done
parity "P7 project --out 없음" project "$F/multi.json"
parity "P7 project DESIGN 계약" project --out @OUT@ "$F/design.json"
parity "P7 project 없는 IMP 참조" project --out @OUT@ "$F/dangling-imp.json"
parity "P7 project 없는 DES 참조" project --out @OUT@ "$F/dangling-des.json"
# closure
for u in $UNITS; do
  ok7 "closure $u" closure --unit "$u" --conventions "$F/conventions.md" --journal "$F/multi.jsonl" "$F/multi.json"
  ok7 "closure $u --out" closure --unit "$u" --conventions "$F/conventions.md" --journal "$F/multi.jsonl" --out @OUT@ "$F/multi.json"
  P_STDIN="$F/conventions.md" ok7 "closure $u stdin" closure --unit "$u" --conventions - --journal "$F/multi.jsonl" "$F/multi.json"
  ok7 "closure $u journal 없음" closure --unit "$u" --conventions "$F/conventions.md" "$F/impl.json"
done
parity "P7 closure 없는 unit" closure --unit 09-none --conventions "$F/conventions.md" "$F/multi.json"
parity "P7 closure conventions 없음" closure --unit 01-credit-check "$F/multi.json"
parity "P7 closure 비 UTF-8 conventions" closure --unit 01-credit-check --conventions "$F/req-bad.txt" "$F/multi.json"
parity "P7 closure DESIGN 계약" closure --unit 01-credit-check --conventions "$F/conventions.md" "$F/design.json"
# evidence
ok7 "evidence --all" evidence --all "$F/multi.json"
for u in $UNITS; do ok7 "evidence $u" evidence --unit "$u" "$F/multi.json"; done
parity "P7 evidence 없는 unit" evidence --unit 09-none "$F/multi.json"
parity "P7 evidence 둘 다" evidence --all --unit 01-credit-check "$F/multi.json"
parity "P7 evidence 둘 다 없음" evidence "$F/multi.json"
# payload — 모든 역할
for u in $UNITS; do
  ok7 "payload worker-unit $u" payload --role worker-unit --unit "$u" --journal "$F/multi.jsonl" "$F/multi.json"
  ok7 "payload worker-unit $u 템플릿" payload --role worker-unit --unit "$u" --journal "$F/journal.jsonl" "$F/impl.json"
done
parity "P7 payload worker-unit 없는 unit" payload --role worker-unit --unit 09-none "$F/multi.json"
parity "P7 payload worker-unit unit 없음" payload --role worker-unit "$F/multi.json"
for r in reviewer fixer worker-feature; do ok7 "payload $r" payload --role "$r" --journal "$F/multi.jsonl" "$F/multi.json"; done
parity "P7 payload reviewer DESIGN 계약" payload --role reviewer "$F/design.json"
for r in validator-design validator-impl; do
  ok7 "payload $r" payload --role "$r" --worktree "$WT5" --journal "$F/multi.jsonl" --request-txt "$F/request.txt" "$F/multi.json"
  ok7 "payload $r request.txt 없음" payload --role "$r" --worktree "$WT5" "$F/design.json"
  parity "P7 payload $r 비 UTF-8 request.txt" payload --role "$r" --worktree "$WT5" --request-txt "$F/req-bad.txt" "$F/multi.json"
  parity "P7 payload $r --with-versions" payload --role "$r" --worktree "$WT5" --with-versions "$F/multi.json"
done
parity "P7 payload validator-impl 배열 root" payload --role validator-impl --worktree "$WT5" "$F/arr.json"
parity "P7 payload validator-design null root" payload --role validator-design --worktree "$WT5" "$F/null.json"
parity "P7 payload role 없음" payload --worktree "$WT5" "$F/multi.json"
parity "P7 payload 알 수 없는 role" payload --role nope --worktree "$WT5" "$F/multi.json"
parity "P7 payload worker-unit --with-versions" payload --role worker-unit --unit 01-credit-check --with-versions "$F/multi.json"
# fingerprint-input — 모든 kind, 원시 NUL 바이트를 파일로 비교. --with-versions 는 기준 출력 + 기준 version 묶음(toon 제외)과 같아야 한다
KINDS="design-upstream design-editable design-pass impl-upstream impl-editable impl-pass escalation-frozen-design escalation-frozen-impl stage-docs-design stage-docs-impl"
VBUNDLE="$WORK/versions.bin"
{ printf 'feature-contract-v1:versions\0'; node "$REF" version | jq -c 'del(.toon)' | tr -d '\n'; printf '\0'; } > "$VBUNDLE"
with_versions() { # label args...(--with-versions 없이) — Rust 의 --with-versions 출력 = 기준 fingerprint-input + 기준 version 묶음
  local label="$1" d="$WORK/wv"; shift; cases=$((cases + 1)); mkdir -p "$d"
  node "$REF" fingerprint-input "$@" > "$d/ref.out" 2> "$d/ref.err" || { fail "$label: 기준 fingerprint-input 실패 — $(head -c 300 "$d/ref.err")"; return; }
  cat "$d/ref.out" "$VBUNDLE" > "$d/expected"
  "$RUST" fingerprint-input --with-versions "$@" > "$d/rs.out" 2> "$d/rs.err" || { fail "$label: Rust --with-versions 실패 — $(head -c 300 "$d/rs.err")"; return; }
  cmp -s "$d/expected" "$d/rs.out" || fail "$label: --with-versions 바이트 다름"
  return 0
}
for k in $KINDS; do
  ok7 "fingerprint-input $k" fingerprint-input --kind "$k" --worktree "$WT5" --journal "$F/multi.jsonl" --request-txt "$F/request.txt" "$F/multi.json"
  ok7 "fingerprint-input $k 최소 입력" fingerprint-input --kind "$k" --worktree "$WT5" "$F/design.json"
  with_versions "P7 fingerprint-input --with-versions $k" --kind "$k" --worktree "$WT5" --journal "$F/multi.jsonl" --request-txt "$F/request.txt" "$F/multi.json"
  with_versions "P7 fingerprint-input --with-versions $k 최소 입력" --kind "$k" --worktree "$WT5" "$F/design.json"
  parity "P7 fingerprint-input $k null root" fingerprint-input --kind "$k" --worktree "$WT5" "$F/null.json"
  parity "P7 fingerprint-input $k 배열 root" fingerprint-input --kind "$k" --worktree "$WT5" "$F/arr.json"
done
parity "P7 fingerprint-input 없는 kind" fingerprint-input --kind nope --worktree "$WT5" "$F/multi.json"
parity "P7 fingerprint-input worktree 없음" fingerprint-input --kind design-pass "$F/multi.json"
parity "P7 fingerprint-input 없는 worktree" fingerprint-input --kind design-pass --worktree "$F/no-wt" "$F/multi.json"
parity "P7 fingerprint-input request.txt 디렉터리" fingerprint-input --kind design-upstream --worktree "$WT5" --request-txt "$WT5" "$F/multi.json"
parity "P7 fingerprint-input 결함 journal" fingerprint-input --kind impl-editable --worktree "$WT5" --journal "$F/j-type 없음.jsonl" "$F/multi.json"
# gap-sync·gap-keys-taken
gs() { parity "P7 gap-sync $1" gap-sync --base "$F/impl.json" --gap-keys "$2" "$F/$3.json"; }
gs "결정 수정" "01-credit-check#1" dec-gap
gs "gap key 없는 결정" "01-credit-check#1" dec-nogap
gs "unit 변경" "01-credit-check#1" unit-edit
gs "결정 삭제" "01-credit-check#1" dec-drop
gs "새 결정" "01-credit-check#1" dec-new-gap
gs "덮이지 않은 key" "01-credit-check#1,x#1,,x#1" dec-gap
gs "변경 없음" "01-credit-check#1" impl
gs "id 없는 레코드" "k#1" d1
parity "P7 gap-sync base 없음" gap-sync --gap-keys "k#1" "$F/impl.json"
parity "P7 gap-sync 빈 gap-keys" gap-sync --base "$F/impl.json" --gap-keys "" "$F/impl.json"
parity "P7 gap-sync null root" gap-sync --base "$F/impl.json" --gap-keys "k#1" "$F/null.json"
ok7 "gap-keys-taken" gap-keys-taken --journal "$F/multi.jsonl" "$F/multi.json"
ok7 "gap-keys-taken journal 없음" gap-keys-taken "$F/impl.json"
printf '{"approach":{"decisions":[{"resolved_gap_refs":["b","a",1,"a",{"x":1},{"x":1},[2]]},{"resolved_gap_refs":"s"},{"resolved_gap_refs":null},{}]}}' > "$F/gk-mixed.json"
ok7 "gap-keys-taken 섞인 값" gap-keys-taken "$F/gk-mixed.json"
ok7 "gap-keys-taken 배열 root" gap-keys-taken "$F/arr.json"
parity "P7 gap-keys-taken null root" gap-keys-taken "$F/null.json"
parity "P7 gap-keys-taken 인자 없음" gap-keys-taken
echo "ok: P7 project·closure·evidence·payload·fingerprint-input·gap-sync·gap-keys-taken"

echo "----"
[ "$fails" = 0 ] || { echo "smoke-contract-parity: 실패 $fails / $cases"; exit 1; }
echo "smoke-contract-parity: $cases 사례 모두 같음"
