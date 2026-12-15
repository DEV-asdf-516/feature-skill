#!/usr/bin/env bash
# =============================================================
# 스모크: tests/delivery-compare.sh 의 요청별 집계(--rows) — 러너·모델 호출 0회, 저장된 가짜 payload·usage fixture
# 사용법: bash tests/smoke-delivery-compare.sh
#
# 사례:
#   R1. unit 워커 payload — [UNIT CONTRACT] 블록은 영어 템플릿 본문 시작("You are ") 뒤에 와도 자기 닫는 표식까지만 feature_contract 로 세고,
#       뒤따르는 [UNIT SCOPE]·본문 줄은 어느 블록에도 들지 않는다. 다른 블록은 다음 표식 또는 본문 시작 직전까지다.
#   R2. unit 없는 워커 payload — 본문 시작 앞의 [FEATURE CONTRACT] 블록, [RULES RECHECK] 블록
#   R3. 리뷰어 payload — usage 행에 delivery 가 없으면 mode 열·contract_bytes 가 빈 값
#   열: 블록 열(payload·core_rules·rules_recheck·implementation_context·reference_code·check_plan·output_contract·feature_contract),
#       test log bytes, delivery 의 context.mode·reason·reference.mode·reason·dedup·omitted·contract.bytes(같은 요청의 마지막 행)
# =============================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset CLAUDE_PID FEATURE_PROJECT_ROOT FEATURE_LIVE_TEE
for v in $(env | sed -n 's/^\(NTFY_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-delivery-compare.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[PASS] $*"; }

# 조각 하나를 파일로 쓰고(줄마다 개행) 그 bytes 를 돌려준다 — payload 는 조각을 이어 붙여 만든다
seg() { # name line...
  local name="$1"; shift
  printf '%s\n' "$@" > "$TMP/seg-$name"
  LC_ALL=C wc -c < "$TMP/seg-$name" | tr -d ' '
}
payload() { # out seg-name...
  local out="$1"; shift
  local n; : > "$out"
  for n in "$@"; do cat "$TMP/seg-$n" >> "$out"; done
  LC_ALL=C wc -c < "$out" | tr -d ' '
}

# ---- R1: unit 워커 ----
u_core="$(seg u-core '[CORE RULES]' 'core rule one' '')"
u_ref="$(seg u-ref '[REFERENCE CODE — cited code]' '--- src/a.txt:L1-L2 ---' 'line a' '')"
seg u-body1 'You are the implementation worker for this feature. Read the unit below.' '' 'Current implementation unit (TOON):' >/dev/null
u_contract="$(seg u-contract '[UNIT CONTRACT]' 'unit:' '  id: 01-a' '  title: 접수' '[/UNIT CONTRACT]')"
seg u-body2 '[UNIT SCOPE] {"files":["src/a.txt"],"new_file_roots":[]}' '[UNIT SCOPE] is this unit'"'"'s write scope.' '' >/dev/null
u_ctx="$(seg u-ctx '[IMPLEMENTATION CONTEXT]' '{"version":1,"completed_units":[],"facts":[]}' '[/IMPLEMENTATION CONTEXT]' 'The block above is a compressed index.' '')"
u_plan="$(seg u-plan '[CHECK PLAN]' 'no checks' '[/CHECK PLAN]')"
u_out="$(seg u-out '[OUTPUT CONTRACT]' '{"type":"object"}' '[/OUTPUT CONTRACT]')"
u_total="$(payload "$TMP/p1.txt" u-core u-ref u-body1 u-contract u-body2 u-ctx u-plan u-out)"

# ---- R2: unit 없는 워커(verify-fix) ----
f_core="$(seg f-core '[CORE RULES]' 'core rule one' '')"
f_recheck="$(seg f-recheck '[RULES RECHECK — rules resent: fresh session]' 'rules text' '')"
f_contract="$(seg f-contract '[FEATURE CONTRACT]' 'implementation:' '  - id: IMP-001' '[/FEATURE CONTRACT]')"
seg f-gap '' >/dev/null
seg f-body 'You are the implementation worker. The full test failed.' 'Read the log.' >/dev/null
f_out="$(seg f-out '[OUTPUT CONTRACT]' '{"type":"object"}' '[/OUTPUT CONTRACT]')"
f_total="$(payload "$TMP/p2.txt" f-core f-recheck f-contract f-gap f-body f-out)"

# ---- R3: 리뷰어(delivery 없음) ----
r_contract="$(seg r-contract '[FEATURE CONTRACT]' 'implementation: []' '[/FEATURE CONTRACT]')"
seg r-body 'You are not a code improver but the implementation merge gate.' >/dev/null
r_total="$(payload "$TMP/p3.txt" r-contract r-body)"

printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  small current 1 WORKER '01-a:worker' req-1 "$TMP/p1.txt" '' \
  small current 2 WORKER ':verify-fix' req-2 "$TMP/p2.txt" 4096 \
  small current 3 REVIEWER ':impl-review' req-3 "$TMP/p3.txt" '' > "$TMP/requests.tsv"
# usage: req-1 은 행이 둘(재실행 pass 가 다시 쓴 행이 마지막) — 마지막 행의 delivery 를 쓴다. 계약 bytes 는 러너처럼 블록의 끝 개행을 뺀 값
{
  jq -nc '{request_id:"req-1", role:"WORKER", delivery:{context:{mode:"same", reason:"stale"}, reference:{mode:"none"}}}'
  jq -nc --argjson cb "$((u_contract - 1))" '{request_id:"req-1", role:"WORKER", delivery:{context:{mode:"full", reason:"fresh 세션 최초 턴"},
    reference:{mode:"full", reason:"첫 전달", dedup_bytes:12, omitted_bytes:0}, contract:{format:"toon", block:"unit", bytes:$cb}}}'
  jq -nc --argjson cb "$((f_contract - 1))" '{request_id:"req-2", role:"WORKER", delivery:{context:{mode:"full", reason:"fresh 세션 최초 턴(후속 단계)"},
    reference:{mode:"none", reason:"", dedup_bytes:0, omitted_bytes:0}, contract:{format:"toon", block:"feature", bytes:$cb},
    blocks:[{kind:"CORE_RULES", key:"core_rules.md", mode:"omitted"}, {kind:"ROLE_RULES", key:"worker-fix.md", mode:"full"}]}}'
  jq -nc '{request_id:"req-3", role:"REVIEWER"}'
} > "$TMP/usage.jsonl"

rc=0; bash "$ROOT/tests/delivery-compare.sh" --rows "$TMP/requests.tsv" "$TMP/usage.jsonl" > "$TMP/rows.tsv" 2> "$TMP/rows.err" || rc=$?
[ "$rc" = 0 ] || fail "--rows 가 실패함 (rc $rc): $(cat "$TMP/rows.err")"
[ "$(wc -l < "$TMP/rows.tsv" | tr -d ' ')" = 3 ] || fail "요청 3개에 행 3개가 아님: $(cat "$TMP/rows.tsv")"
row() { sed -n "${1}p" "$TMP/rows.tsv"; }
tab() { local IFS=$'\t'; printf '%s' "$*"; }

expect1="$(tab small current 1 WORKER '01-a:worker' "$u_total" "$u_core" 0 "$u_ctx" "$u_ref" "$u_plan" "$u_out" "$u_contract" '' full 'fresh 세션 최초 턴' full '첫 전달' 12 0 "$((u_contract - 1))" '')"
[ "$(row 1)" = "$expect1" ] || fail "R1: unit 워커 행이 다름
  기대: $expect1
  실제: $(row 1)"
pass "R1. unit 워커 — [UNIT CONTRACT] 는 본문 시작 뒤에서도 닫는 표식까지만 feature_contract, 블록·mode 열·contract_bytes 는 같은 요청의 마지막 usage 행"

expect2="$(tab small current 2 WORKER ':verify-fix' "$f_total" "$f_core" "$f_recheck" 0 0 0 "$f_out" "$f_contract" 4096 full 'fresh 세션 최초 턴(후속 단계)' none '' 0 0 "$((f_contract - 1))" 'CORE_RULES:omitted,ROLE_RULES:full')"
[ "$(row 2)" = "$expect2" ] || fail "R2: unit 없는 워커 행이 다름
  기대: $expect2
  실제: $(row 2)"
pass "R2. unit 없는 워커 — 본문 시작 앞의 [FEATURE CONTRACT]·[RULES RECHECK] 블록, test log bytes 열"

expect3="$(tab small current 3 REVIEWER ':impl-review' "$r_total" 0 0 0 0 0 0 "$r_contract" '' '' '' '' '' '' '' '' '')"
[ "$(row 3)" = "$expect3" ] || fail "R3: 리뷰어 행이 다름
  기대: $expect3
  실제: $(row 3)"
pass "R3. 리뷰어 — delivery 없는 행은 mode 열·contract_bytes 가 빈 값, 계약 블록은 집계"

rc=0; bash "$ROOT/tests/delivery-compare.sh" --rows "$TMP/requests.tsv" > /dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "--rows 인자 부족이 사용법 오류(2)가 아님 (rc $rc)"
pass "R4. --rows 인자 부족 → 사용법 오류(exit 2)"

echo "[SMOKE OK] delivery-compare 요청별 집계(R1–R4)"
