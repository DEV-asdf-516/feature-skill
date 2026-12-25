#!/usr/bin/env bash
# =============================================================
# 스모크: 참조 코드 렌더링 — scripts/lib/runtime.sh 의 reference_blocks_json / reference_code_render / load_reference_code
#         인용 후보는 계약 결정(DEC)의 evidence 다(feature-contract evidence — unit 이면 closure DEC, 없으면 모든 DEC)
# 모델·러너 호출 0회 — 임시 git 저장소에 스킬 사본을 두고 로더를 source 해 함수만 부른다.
# 사용법: bash tests/smoke-reference-code.sh   (어디서든 실행 가능)
#
#   R1. 같은 파일의 겹치는 범위·맞닿은 범위 → 블록 하나씩(cites 2개), 겹침은 dedup_bytes > 0
#   R2. 120줄 인용 → 100줄만 싣고 잘림 줄, truncated 1, 보관 파일에 120줄 전체
#   R3. 블록 9개 → 8개만 본문, 나머지는 [상한 초과 …] 의 key
#   R4. 없는 파일·범위 오류 → missing(사유) 과 [참조 없음: …] 줄
#   R5. 한글·공백 경로 백틱 인용 → 블록 생성
#   R6. 기준선(worker-baseline.tree) 뒤 바뀐 파일 → baseline-differs 표시·바뀐 sha / 기준선에 없는 새 파일 → not-in-baseline
#   R7. unit 의 후보는 그 unit closure 의 DEC evidence 뿐(scope unit) — 다른 unit 의 DEC·DEC 밖(IMP) evidence 는 실리지 않는다 / unit 없는 호출 → 모든 DEC(scope approach)
#   R8. omit-json: 같은 key·sha → 본문 생략(안내 목록), sha 다름 → 본문 유지
#   R9. 보관 파일 이름 = 내용 sha 앞 12자, 같은 입력의 재호출은 같은 파일
#   R10. 상위·절대 경로, 작업 트리 밖을 가리키는 심볼릭 링크, 디렉터리 링크 뒤 ".." → missing(작업 트리 밖), 본문·보관 파일·보관 지문 제외 / "./-x" 인용 → 블록
#   R11. 블록 JSON 이 1MiB 를 넘는 참조 8개×100줄 → 실패 없이 생성·렌더링(인자 크기 한도)
#   R12. render_prompt — 모든 템플릿에서 envsubst 와 같은 결과, 1MiB 넘는 값도 실패 없음(exec 환경 크기 한도)
#   R13. 리뷰어 참조 생략 근거 — readonly_role_compaction_state(backend 별 true/false/unknown)·session_identity(확정 원장의 실제 ID)
#   R14. 블록이 상한을 넘을 때의 선택 — 이 unit 의 변경 경로·근거 적중·실패 로그가 가리키는 블록이 먼저 실리고, 밀려난 블록은 [상한 초과]·보관 파일에 남는다. 표시 순서는 인용 순서
#   R15. 관련 집합이 바뀌면 새로 실린 블록은 전문, 밀려난 블록은 이미 전달한 것으로 적지 않는다
#   R16. 차례 — 호출자 경로·unit changes(confirmed)가 근거 글자 적중(evidence)보다 먼저 자리를 받는다(이름만 적은 문서 8개가 실패 테스트·변경 파일을 밀어내지 않는다)
#   R17. 근거 파일 결속 — 다른 정본 sha·draft·다른 worktree 에 결속된 근거는 경고 한 줄 뒤 적중 없이 선택, 지금 정본·worktree 면 쓴다
#        형식 — 빈 파일·JSON 아님·문서 둘·kind 다름·terms 가 배열 아님 → 경고 한 줄 뒤 적중 없이 계속
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID REF_MAX_REFS REF_MAX_LINES
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-reference-code-$$"
mkdir -p "$TMP/repo/.claude/hooks"
TMP="$(cd "$TMP" && pwd -P)"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out.log" ] || tail -20 "$TMP/out.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
cp "$PROJECT_SRC/.claude/hooks/core_rules.md" "$TMP/repo/.claude/hooks/" 2>/dev/null || echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
sed -i.bak 's|^TEST_CMD=.*|TEST_CMD="true"|; s|^LINT_CMD=.*|LINT_CMD="true"|' "$CFG" && rm -f "$CFG.bak"

cd "$TMP/repo" || exit 1
git init -q
printf '.agent-work/\n.claude/\n' > .gitignore
mkdir -p src "src/한글 경로"
for i in $(seq 1 200); do echo "a-line-$i"; done > src/a.txt
printf 'k-1\nk-2\nk-3\nk-4\n' > "src/한글 경로/파일.txt"
git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work

# 로더를 source 한 서브셸에서 함수만 부른다(모델·러너 0회)
blocks() { ( source "$LOADER" && reference_blocks_json "$@" ) 2> "$TMP/out.log"; }
render() { ( source "$LOADER" && reference_code_render "$@" ) 2> "$TMP/out.log"; }
# approach '<인용 문장>' — 문장의 백틱 인용 `경로:La-Lb` 를 순서대로 DEC-001 의 evidence 로 둔 1-unit 계약 정본을 쓴다(함수 단위 — 수용 게이트를 거치지 않는다)
source "$PROJECT_SRC/tests/contract-fixture.sh"
evidence_of() { printf '%s' "$1" | jq -Rs '[scan("`([^`\n]+):L([0-9]+)-L([0-9]+)`") | {kind:"FACT", path:.[0], start_line:(.[1] | tonumber), end_line:(.[2] | tonumber), fact:"Cited code."}]'; }
approach() { contract_fixture_json ref-smoke IMPL | jq --argjson ev "$(evidence_of "$1")" '.approach.decisions[0].evidence = $ev' > "$TMP/contract.json" \
  && contract_fixture_operations . "$TMP/contract.json" > .agent-work/feature-contract.json; }

# ---- R1 겹침·맞닿음 ----
approach '- 겹침 `src/a.txt:L10-L20` 과 `src/a.txt:L15-L25`, 맞닿음 `src/a.txt:L40-L45` 과 `src/a.txt:L46-L50`'
b="$(blocks)" || fail "R1: reference_blocks_json 실패"
jq -e '.version == 1 and .scope == "approach" and .unit_id == null and .candidates == 4 and (.blocks | length) == 2
  and .blocks[0].key == "src/a.txt:L10-L25" and .blocks[0].cites == ["src/a.txt:L10-L20", "src/a.txt:L15-L25"]
  and .blocks[1].key == "src/a.txt:L40-L50" and .blocks[1].cites == ["src/a.txt:L40-L45", "src/a.txt:L46-L50"]
  and .dedup_bytes > 0 and .truncated == 0 and .missing == [] and .overflow == [] and all(.blocks[]; .mark == "")' <<< "$b" >/dev/null \
  || fail "R1: 겹침·맞닿음 병합 결과가 다름: $(jq -c 'del(.blocks[].text)' <<< "$b")"
[ "$(jq -r '.blocks[0].sha' <<< "$b")" = "$(printf '%s' "$(sed -n '10,25p' src/a.txt)" | shasum -a 256 | awk '{print $1}')" ] || fail "R1: 블록 sha 가 본문(현재 파일 L10-L25)의 sha256 이 아님"
t="$(render "$b")" || fail "R1: 렌더링 실패"
[ "$(head -1 <<< "$t")" = "[REFERENCE CODE — existing code that the evidence of contract decisions (DEC) points at. For checking REQUIRED behavior · structure · reuse contracts]" ] || fail "R1: 첫 줄 접두가 바뀜: $(head -1 <<< "$t")"
grep -qF "(4 candidate citations → 2 blocks · truncated 0 · over limit 0 · missing 0. Full source: $(jq -r '.archive' <<< "$b"))" <<< "$t" || fail "R1: 요약 줄이 다름: $(sed -n 2p <<< "$t")"
grep -qF -- "--- src/a.txt:L10-L25 [cited: src/a.txt:L10-L20, src/a.txt:L15-L25] (sha $(jq -r '.blocks[0].sha[0:12]' <<< "$b")) ---" <<< "$t" || fail "R1: 블록 머리가 다름"
[ "$(grep -cE '^a-line-(1[5-9]|20)$' <<< "$t")" = 6 ] || fail "R1: 겹친 줄이 두 번 실림: $t"
pass "R1. 겹치는 범위·맞닿은 범위 → 한 블록(cites 2개), dedup_bytes > 0, 머리·요약 줄"

# ---- R2 120줄 인용 ----
approach '- 긴 인용 `src/a.txt:L1-L120`'
b="$(blocks)" || fail "R2: reference_blocks_json 실패"
jq -e '.truncated == 1 and (.blocks | length) == 1 and .blocks[0].key == "src/a.txt:L1-L100"' <<< "$b" >/dev/null || fail "R2: 잘림 결과가 다름: $(jq -c 'del(.blocks[].text)' <<< "$b")"
t="$(render "$b")"
grep -qF '[TRUNCATED: of cited L1-L120 only L1-L100 is included — the full text is in the source archive file]' <<< "$t" && ! grep -q '^a-line-101$' <<< "$t" || fail "R2: 잘림 줄이 없거나 100줄을 넘게 실음"
arch="$(jq -r '.archive' <<< "$b")"
[ -f "$arch" ] && grep -q '^a-line-120$' "$arch" && [ "$(grep -c '^a-line-' "$arch")" = 120 ] || fail "R2: 보관 파일에 120줄 전체가 없음: $arch"
pass "R2. 120줄 인용 → 100줄만 싣고 잘림 표시, truncated 1, 보관 파일에 전체"

# ---- R3 블록 9개 ----
cites=""; for i in 0 1 2 3 4 5 6 7 8; do cites="$cites \`src/a.txt:L$((i * 10 + 1))-L$((i * 10 + 2))\`"; done
approach "- 아홉 개:$cites"
b="$(blocks)" || fail "R3: reference_blocks_json 실패"
jq -e '(.blocks | length) == 8 and .overflow == [{key:"src/a.txt:L81-L82", cites:["src/a.txt:L81-L82"]}]' <<< "$b" >/dev/null || fail "R3: 상한 결과가 다름: $(jq -c '{blocks:[.blocks[].key], overflow}' <<< "$b")"
t="$(render "$b")"
grep -qF '[OVER LIMIT — body not included; it is in the full source file: src/a.txt:L81-L82]' <<< "$t" && ! grep -q '^a-line-81$' <<< "$t" && grep -q 'over limit 1' <<< "$t" || fail "R3: 상한 초과 표시가 다름"
grep -q '^a-line-81$' "$(jq -r '.archive' <<< "$b")" || fail "R3: 상한 초과 블록의 원문이 보관 파일에 없음"
pass "R3. 블록 9개 → 8개만 본문, 나머지 key 는 [상한 초과 …], 원문은 보관 파일"

# ---- R4 없는 파일·범위 오류 ----
approach '- 없음 `src/none.txt:L1-L3`, 범위 오류 `src/a.txt:L5-L3`, 정상 `src/a.txt:L1-L2`'
b="$(blocks)" || fail "R4: reference_blocks_json 실패"
jq -e '.candidates == 3 and (.blocks | length) == 1 and .missing == [{cite:"src/none.txt:L1-L3", reason:"file not found"}, {cite:"src/a.txt:L5-L3", reason:"invalid range"}]' <<< "$b" >/dev/null \
  || fail "R4: missing 이 다름: $(jq -c '.missing' <<< "$b")"
t="$(render "$b")"
grep -qxF '[REFERENCE MISSING: src/none.txt:L1-L3 — file not found]' <<< "$t" && grep -qxF '[REFERENCE MISSING: src/a.txt:L5-L3 — invalid range]' <<< "$t" || fail "R4: [참조 없음 …] 줄이 없음"
grep -qF '=== src/none.txt:L1-L3 — file not found ===' "$(jq -r '.archive' <<< "$b")" || fail "R4: 보관 파일에 없는 인용 줄이 없음"
pass "R4. 없는 파일·범위 오류 → missing(사유)와 [참조 없음 …] 줄, 말없이 건너뛰지 않음"

# ---- R5 한글·공백 경로 ----
approach '- 한글 경로 `src/한글 경로/파일.txt:L1-L3`'
b="$(blocks)" || fail "R5: reference_blocks_json 실패"
jq -e '(.blocks | length) == 1 and .blocks[0].path == "src/한글 경로/파일.txt" and .blocks[0].key == "src/한글 경로/파일.txt:L1-L3"' <<< "$b" >/dev/null || fail "R5: 한글·공백 경로 블록이 없음: $(jq -c 'del(.blocks[].text)' <<< "$b")"
t="$(render "$b")"
grep -q '^k-3$' <<< "$t" && ! grep -q '^k-4$' <<< "$t" || fail "R5: 한글 경로의 L1-L3 본문이 다름"
pass "R5. 한글·공백이 든 경로의 백틱 인용 → 블록 생성"

# ---- R6 기준선 비교 ----
approach '- 기존 `src/a.txt:L10-L12`, 새 파일 `src/new.txt:L1-L2`'
echo "new-1" > src/new.txt; echo "new-2" >> src/new.txt
b0="$(blocks)" || fail "R6: 기준선 전 reference_blocks_json 실패"
jq -e 'all(.blocks[]; .mark == "")' <<< "$b0" >/dev/null || fail "R6: 기준선 tree 가 없는데 표시가 붙음"
git rev-parse 'HEAD^{tree}' > .agent-work/worker-baseline.tree
b1="$(blocks)" || fail "R6: reference_blocks_json 실패"
jq -e '.blocks[0].mark == "" and .blocks[1].mark == "not-in-baseline"' <<< "$b1" >/dev/null || fail "R6: 표시가 다름: $(jq -c '[.blocks[] | {key, mark}]' <<< "$b1")"
sed -i.bak 's/^a-line-11$/a-line-11 changed/' src/a.txt && rm -f src/a.txt.bak
b2="$(blocks)" || fail "R6: 수정 뒤 reference_blocks_json 실패"
jq -e '.blocks[0].mark == "baseline-differs"' <<< "$b2" >/dev/null && [ "$(jq -r '.blocks[0].sha' <<< "$b1")" != "$(jq -r '.blocks[0].sha' <<< "$b2")" ] \
  || fail "R6: 바뀐 파일이 baseline-differs·바뀐 sha 가 아님: $(jq -c '[.blocks[] | {key, mark, sha}]' <<< "$b2")"
t="$(render "$b2")"
grep -qF ' · differs from baseline (a file this feature changed — it may differ from the code the cited range pointed at) (sha ' <<< "$t" && grep -q '^a-line-11 changed$' <<< "$t" && grep -qF ' · not in baseline (sha ' <<< "$t" \
  || fail "R6: 렌더링에 표시·현재 내용이 없음"
echo "not-a-tree" > .agent-work/worker-baseline.tree
blocks >/dev/null && fail "R6: 유효하지 않은 기준선 tree 인데 실패하지 않음"
git checkout -q -- src/a.txt; git rev-parse 'HEAD^{tree}' > .agent-work/worker-baseline.tree
pass "R6. 기준선 뒤 바뀐 파일 → baseline-differs·바뀐 sha·현재 내용 / 기준선에 없는 새 파일 → not-in-baseline / 기준선 없음 → 표시 없음 / 잘못된 tree → 실패"

# ---- R7 unit 범위 후보 ----
contract_fixture_json ref-smoke IMPL "01-a:src/a.txt:t.sh" "02-b:src/a.txt:t.sh" \
  | jq --argjson e1 "$(evidence_of '`src/a.txt:L1-L2`')" --argjson e2 "$(evidence_of '`src/a.txt:L50-L51`')" --argjson ei "$(evidence_of '`src/a.txt:L100-L101`')" \
    '.approach.decisions[0].evidence = $e1 | .approach.decisions[1].evidence = $e2 | .implementation.points[0].evidence = $ei' > "$TMP/contract.json" \
  && contract_fixture_operations . "$TMP/contract.json" > .agent-work/feature-contract.json
b="$(blocks 01-a)" || fail "R7: unit 범위 reference_blocks_json 실패"
jq -e '.scope == "unit" and .unit_id == "01-a" and .candidates == 1 and [.blocks[].key] == ["src/a.txt:L1-L2"]' <<< "$b" >/dev/null || fail "R7: unit 01 의 closure DEC 밖 evidence(다른 unit 의 DEC·IMP)가 후보에 들어감: $(jq -c 'del(.blocks[].text)' <<< "$b")"
b="$(blocks 02-b)" || fail "R7: unit 02 reference_blocks_json 실패"
jq -e '.scope == "unit" and .unit_id == "02-b" and .candidates == 1 and [.blocks[].key] == ["src/a.txt:L50-L51"]' <<< "$b" >/dev/null || fail "R7: unit 02 의 후보가 그 DEC evidence 뿐이 아님: $(jq -c 'del(.blocks[].text)' <<< "$b")"
b="$(blocks)" || fail "R7: unit 없는 호출 실패"
jq -e '.scope == "approach" and .unit_id == null and .candidates == 2 and [.blocks[].key] == ["src/a.txt:L1-L2", "src/a.txt:L50-L51"]' <<< "$b" >/dev/null || fail "R7: unit 없는 호출이 모든 DEC evidence(IMP 제외)가 아님: $(jq -c 'del(.blocks[].text)' <<< "$b")"
pass "R7. unit 후보 = 그 unit closure 의 DEC evidence(scope unit) — 다른 unit 의 DEC·IMP evidence 미포함 / unit 없는 호출 → 모든 DEC evidence(scope approach)"

# ---- R8 omit-json ----
approach '- 둘 `src/a.txt:L1-L2` 과 `src/a.txt:L60-L61`'
b="$(blocks)" || fail "R8: reference_blocks_json 실패"
omit="$(jq -c '[.blocks[0] | {key, sha}]' <<< "$b")"
t="$(render "$b" "$omit")"
! grep -q '^a-line-1$' <<< "$t" && grep -q '^a-line-60$' <<< "$t" && grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION — same content fingerprint, so not resent.' <<< "$t" \
  && grep -qxF -- "- src/a.txt:L1-L2 (sha $(jq -r '.blocks[0].sha[0:12]' <<< "$b"))" <<< "$t" || fail "R8: 같은 key·sha 블록이 생략되지 않음: $t"
t="$(render "$b" "$(jq -c '[.blocks[0] | {key, sha:"0000"}]' <<< "$b")")"
grep -q '^a-line-1$' <<< "$t" && ! grep -qF '[BLOCKS ALREADY DELIVERED IN THIS SESSION' <<< "$t" || fail "R8: sha 가 다른데 본문이 생략됨"
t="$(render "$b" "$(jq -c '[.blocks[0] | {key, sha, copy:"/w/delivered/abc.txt"}]' <<< "$b")")"
grep -qxF -- "- src/a.txt:L1-L2 (sha $(jq -r '.blocks[0].sha[0:12]' <<< "$b")): /w/delivered/abc.txt" <<< "$t" \
  && grep -qF 'read the copy listed next to each block]' <<< "$t" && ! grep -q '^a-line-1$' <<< "$t" || fail "R8: copy 가 있는 생략 블록의 안내에 사본 경로가 없음: $t"
[ "$(render "$b")" = "$( ( source "$LOADER" && load_reference_code ) 2>/dev/null)" ] || fail "R8: load_reference_code 가 생략 없는 렌더링과 다름"
pass "R8. omit-json 같은 key·sha → 본문 생략·안내 목록(copy 있으면 사본 경로) / sha 다름 → 본문 유지 / load_reference_code = 생략 없는 렌더링"

# ---- R9 보관 파일 ----
arch="$(jq -r '.archive' <<< "$b")"
[ "$(basename "$arch" .txt)" = "$(shasum -a 256 < "$arch" | awk '{print substr($1, 1, 12)}')" ] && [ "$(dirname "$arch")" = ".agent-work/reference-code" ] || fail "R9: 보관 파일 이름이 내용 sha 앞 12자가 아님: $arch"
before="$(ls .agent-work/reference-code | wc -l | tr -d ' ')"
[ "$(blocks | jq -r '.archive')" = "$arch" ] && [ "$(ls .agent-work/reference-code | wc -l | tr -d ' ')" = "$before" ] || fail "R9: 같은 입력의 재호출이 다른 보관 파일을 씀"
approach '인용 없음'
b="$(blocks)" || fail "R9: 후보 없는 reference_blocks_json 실패"
jq -e '.candidates == 0 and .archive == null and .blocks == []' <<< "$b" >/dev/null && [ -z "$(render "$b")" ] || fail "R9: 후보 0 인데 보관 파일·텍스트가 생김"
pass "R9. 보관 파일 이름 = 내용 sha 앞 12자, 같은 입력 재호출은 같은 파일, 후보 0 → archive null·빈 텍스트"

# ---- R10 작업 트리 밖 경로 ----
echo "OUTSIDE-SECRET-1" > "$TMP/outside.txt"; ln -s "$TMP/outside.txt" src/link.txt
mkdir -p "$TMP/outdir/sub"; ln -s "$TMP/outdir/sub" src/dirlink   # 디렉터리 링크 뒤 "..": 논리 경로로는 src/ 안, 물리 경로로는 $TMP/outdir/outside.txt
echo "OUTSIDE-SECRET-1" > "$TMP/outdir/outside.txt"
approach "- 상위 \`../outside.txt:L1-L1\`, 절대 \`$TMP/outside.txt:L1-L1\`, 링크 \`src/link.txt:L1-L1\`, 디렉터리 링크 뒤 상위 \`src/dirlink/../outside.txt:L1-L1\`, 안 \`src/a.txt:L1-L1\`"
b="$(blocks)" || fail "R10: reference_blocks_json 실패"
jq -e --arg abs "$TMP/outside.txt:L1-L1" '.candidates == 5 and [.blocks[].key] == ["src/a.txt:L1-L1"]
  and .missing == [{cite:"../outside.txt:L1-L1", reason:"outside the worktree"}, {cite:$abs, reason:"outside the worktree"}, {cite:"src/link.txt:L1-L1", reason:"outside the worktree"},
                   {cite:"src/dirlink/../outside.txt:L1-L1", reason:"outside the worktree"}]' <<< "$b" >/dev/null \
  || fail "R10: 작업 트리 밖 인용이 missing(작업 트리 밖)으로 빠지지 않음: $(jq -c 'del(.blocks[].text)' <<< "$b")"
arch="$(jq -r '.archive' <<< "$b")"; t="$(render "$b")"
! grep -q 'OUTSIDE-SECRET' "$arch" && ! grep -q 'OUTSIDE-SECRET' <<< "$t" && ! grep -q 'outside.txt' "$arch" || fail "R10: 작업 트리 밖 파일 내용·인용이 보관 파일이나 본문에 실림"
grep -qxF '[REFERENCE MISSING: src/link.txt:L1-L1 — outside the worktree]' <<< "$t" || fail "R10: [참조 없음 … 작업 트리 밖] 줄이 없음"
echo "OUTSIDE-SECRET-2" > "$TMP/outside.txt"; echo "OUTSIDE-SECRET-2" > "$TMP/outdir/outside.txt"
[ "$(blocks | jq -r '.archive')" = "$arch" ] || fail "R10: 작업 트리 밖 파일을 바꿨는데 보관 지문이 바뀜"
# 안쪽 디렉터리 링크는 물리 경로로 읽는다 — 검사한 경로와 같은 파일만 싣는다
mkdir -p src/inner && ln -s inner src/innerlink && echo "inner-1" > src/inner/x.txt
approach '- 안쪽 링크 `src/innerlink/x.txt:L1-L1`'
b="$(blocks)" || fail "R10: 안쪽 링크 reference_blocks_json 실패"
jq -e '[.blocks[].key] == ["src/inner/x.txt:L1-L1"] and .blocks[0].cites == ["src/innerlink/x.txt:L1-L1"] and .missing == []' <<< "$b" >/dev/null \
  || fail "R10: 작업 트리 안을 가리키는 링크가 실제 경로 블록이 아님: $(jq -c 'del(.blocks[].text)' <<< "$b")"
# 정규화가 "./" 를 떼어 "-" 로 시작하는 경로가 되어도 sed 옵션으로 읽히지 않는다
echo "dash-1" > ./-example.txt
approach '- 대시 `./-example.txt:L1-L1`'
b="$(blocks)" || fail "R10: \"-\" 로 시작하는 파일 reference_blocks_json 실패: $(cat "$TMP/out.log")"
jq -e '[.blocks[].key] == ["-example.txt:L1-L1"] and .missing == [] and (.blocks[0].text | test("\ndash-1$"))' <<< "$b" >/dev/null \
  || fail "R10: \"-\" 로 시작하는 파일의 블록이 다름: $(jq -c . <<< "$b")"
rm -rf src/link.txt src/dirlink src/innerlink src/inner ./-example.txt
pass "R10. 상위 경로·절대 경로·밖을 가리키는 심볼릭 링크·디렉터리 링크 뒤 \"..\" → missing(작업 트리 밖), 본문·보관 파일·보관 지문에 없음"

# ---- R11 인자 크기 한도를 넘는 참조 ----
cites=""; for i in 0 1 2 3 4 5 6 7; do
  awk -v i="$i" 'BEGIN { s = sprintf("%1400s", ""); gsub(/ /, "x", s); for (n = 1; n <= 100; n++) print "big-" i "-" n " ${WORK_DIR} " s }' > "src/big$i.txt"
  cites="$cites \`src/big$i.txt:L1-L100\`"
done
approach "- 큰 인용:$cites"
b="$(blocks)" || fail "R11: 블록 JSON 이 1MiB 를 넘으면 reference_blocks_json 이 실패(인자 크기 한도)"
[ "$(printf '%s' "$b" | LC_ALL=C wc -c | tr -d ' ')" -gt 1048576 ] || fail "R11: 픽스처가 1MiB 를 넘지 않아 한도를 검사하지 못함"
jq -e '(.blocks | length) == 8 and .truncated == 0' <<< "$b" >/dev/null || fail "R11: 블록 수가 다름: $(jq -c '{n:(.blocks|length), truncated}' <<< "$b")"
t="$(render "$b")" || fail "R11: 렌더링 실패"
[ "$(grep -c '^big-[0-7]-[0-9]* \${WORK_DIR} x' <<< "$t")" = 800 ] || fail "R11: 800줄이 그대로 실리지 않음"
rm -f src/big*.txt
pass "R11. 1MiB 넘는 참조 블록 JSON → 실패 없이 생성·렌더링(본문 JSON 은 인자가 아니라 stdin)"

# ---- R12 render_prompt: envsubst 와 같은 결과, 큰 값도 exec 환경 없이 ----
RT="$TMP/repo/.claude/skills/feature/scripts/lib/runtime.sh"   # 로더·runtime.sh 는 WORK_DIR·계약 버전 등을 대입하므로 source 를 먼저 하고 값을 넣는다
rp() { render_prompt "$@" 2> "$TMP/out.log"; }
command -v envsubst >/dev/null || fail "R12: envsubst 가 없어 종전 렌더링과 대조할 수 없음"
for tpl in .claude/skills/feature/prompts/*.md; do
  vars="$(grep -o '\${[A-Z_][A-Z0-9_]*}' "$tpl" | sort -u | paste -sd' ' -)"
  [ -n "$vars" ] || continue
  ( source "$RT" || exit 1
    for v in $(grep -o '\${[A-Z_][A-Z0-9_]*}' "$tpl" | sort -u | tr -d '${}'); do
      export "$v=값-$v & \\ \${WORK_DIR} \$HOME \$$v"$'\n둘째 줄 ${'"$v"'}'
    done
    [ "$(envsubst "$vars" < "$tpl")" = "$(rp "$tpl" "$vars")" ] ) || fail "R12: $tpl 렌더링이 envsubst 결과와 다름"
done
printf 'A ${X} B $X C ${Y} D ${X:-d} E $ F ${ G $XY H ${Z}\n\n' > "$TMP/tpl.md"
( source "$RT" || exit 1; export X='x&\1${Y}' Y='why' Z=''; [ "$(envsubst '${X} $Z' < "$TMP/tpl.md")" = "$(rp "$TMP/tpl.md" '${X} $Z')" ] ) || fail "R12: 목록 밖 변수·중괄호 없는 참조·불완전한 \${ 처리가 envsubst 와 다름"
big="$(awk 'BEGIN { s = sprintf("%2000s", ""); gsub(/ /, "y", s); for (n = 1; n <= 700; n++) print s }')"
out="$( source "$RT" && REFERENCE_CODE="$big" rp .claude/skills/feature/prompts/reviewer.md '${REFERENCE_CODE}')" || fail "R12: 1MiB 넘는 값의 렌더링 실패(exec 환경 크기 한도)"
[ "$(awk 'length($0) == 2000 && !/[^y]/' <<< "$out" | wc -l | tr -d " ")" = 700 ] || fail "R12: 큰 값이 그대로 실리지 않음"
pass "R12. render_prompt — 모든 프롬프트 템플릿에서 envsubst 와 같은 결과(값 재치환 없음), 1MiB 넘는 값도 실패 없음"

# ---- R13 리뷰어 참조 생략의 근거: 압축 관측(backend 별 true/false/unknown)과 실제 세션 ID ----
mkdir -p "$TMP/rv"; o="$TMP/rv/review.json"
st() { ( source "$LOADER" && REVIEWER_MODEL="$1" && CLAUDE_BACKEND="$2" && CODEX_BACKEND="$3" && readonly_role_compaction_state REVIEWER "$o" ) 2> "$TMP/out.log"; }
# App Server: 판정은 수용된 호출 기록(invocation·thread·turn)·확정 원장·preflight 의 압축 알림 지원에 결속한다
K=reviewer-ap; REC=.agent-work/.session-$K.codex-turn.json; LED=.agent-work/.session-$K.codex.json; PF=.agent-work/.codex-app-server-preflight.json
app() { ( source "$LOADER" && REVIEWER_MODEL=gpt-5.6-sol && CLAUDE_BACKEND=native && CODEX_BACKEND=app_server && readonly_role_compaction_state REVIEWER "$o" "$K" ) 2> "$TMP/out.log"; }
good_rec() { jq -nc --arg ev "$o.appserver.jsonl" '{state:"ACCEPTED", thread_id:"thr-1", turn_id:"turn-1", events_log:$ev}' > "$REC"; printf '{"thread_id":"thr-1"}' > "$LED"; printf '{"capabilities":{"compaction_notify":true}}' > "$PF"; }
done1='{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-1","status":"completed"}}}'
good_rec; : > "$o.appserver.jsonl"
[ "$(app)" = unknown ] || fail "R13: App Server 로그가 비었는데 unknown 이 아님: $(app)"
printf '{"method":"turn/started","params":{"threadId":"thr-1"}}\n%s\n' "$done1" > "$o.appserver.jsonl"; [ "$(app)" = false ] || fail "R13: 이 thread·turn 의 완결 로그(압축 알림 없음)가 false 가 아님: $(app)"
printf '{"method":"thread/compacted","params":{"threadId":"thr-1","turnId":"turn-1"}}\n%s\n' "$done1" > "$o.appserver.jsonl"; [ "$(app)" = true ] || fail "R13: thread/compacted 가 true 가 아님"
printf '{"method":"item/completed","params":{"threadId":"thr-1","item":{"type":"contextCompaction"}}}\n%s\n' "$done1" > "$o.appserver.jsonl"; [ "$(app)" = true ] || fail "R13: contextCompaction item 이 true 가 아님"
printf '{"method":"turn/completed","params":{"threadId":"thr-other","turn":{"id":"turn-1","status":"completed"}}}\n' > "$o.appserver.jsonl"; [ "$(app)" = unknown ] || fail "R13: 다른 thread 의 완료만 있는데 unknown 이 아님: $(app)"
printf '{"method":"turn/completed","params":{"threadId":"thr-1","turn":{"id":"turn-old","status":"completed"}}}\n' > "$o.appserver.jsonl"; [ "$(app)" = unknown ] || fail "R13: 다른 turn 의 완료만 있는데 unknown 이 아님"
printf '{"method":"item/completed","params":{broken\n%s\n' "$done1" > "$o.appserver.jsonl"; [ "$(app)" = unknown ] || fail "R13: 손상된 JSON 줄 + 완료가 unknown 이 아님: $(app)"
printf '{"feature_skill_note":"line over size limit dropped"}\n%s\n' "$done1" > "$o.appserver.jsonl"; [ "$(app)" = unknown ] || fail "R13: 버린 줄이 있는 로그가 unknown 이 아님"
printf '%s\n' "$done1" > "$o.appserver.jsonl"
printf '{"capabilities":{"compaction_notify":false}}' > "$PF"; [ "$(app)" = unknown ] || fail "R13: 서버가 압축 알림을 지원하지 않는데 unknown 이 아님"
printf '{"capabilities":{}}' > "$PF"; [ "$(app)" = unknown ] || fail "R13: preflight 에 압축 알림 지원 기록이 없는데(옛 캐시) unknown 이 아님"
good_rec; jq '.recovered = true' "$REC" > "$REC.t" && mv "$REC.t" "$REC"; [ "$(app)" = unknown ] || fail "R13: reconcile 로 복구한 호출이 unknown 이 아님"
good_rec; jq '.state = "CONSUMED"' "$REC" > "$REC.t" && mv "$REC.t" "$REC"; [ "$(app)" = unknown ] || fail "R13: 수용되지 않은 호출 기록이 unknown 이 아님"
good_rec; jq '.events_log = "/elsewhere.jsonl"' "$REC" > "$REC.t" && mv "$REC.t" "$REC"; [ "$(app)" = unknown ] || fail "R13: 호출 기록의 로그가 이 결과의 로그가 아닌데 unknown 이 아님"
good_rec; printf '{"thread_id":"thr-2"}' > "$LED"; [ "$(app)" = unknown ] || fail "R13: 확정 원장의 thread 가 호출 기록과 다른데 unknown 이 아님"
good_rec; [ "$(app)" = false ] || fail "R13: 결속이 모두 맞는 완결 로그가 false 가 아님"
rm -f "$REC" "$LED" "$PF" "$o.appserver.jsonl"
nat() { st claude-sonnet-5-5 native app_server; }
printf '{"compaction_observed":false}' > "$o.raw"; [ "$(nat)" = false ] || fail "R13: native 캡처 false 가 false 가 아님"
printf '{"compaction_observed":true}' > "$o.raw"; [ "$(nat)" = true ] || fail "R13: native 캡처 true 가 true 가 아님"
printf '{}' > "$o.raw"; [ "$(nat)" = unknown ] || fail "R13: compaction_observed 없는 캡처가 unknown 이 아님"
printf '{"structured_output":{},"usage":{}}' > "$o.raw"; [ "$(st claude-sonnet-5-5 legacy_cli app_server)" = unknown ] || fail "R13: claude CLI json 결과가 unknown 이 아님"
printf '{"type":"system","subtype":"compact_boundary"}\n' > "$o.raw"; [ "$(st claude-sonnet-5-5 legacy_cli app_server)" = true ] || fail "R13: claude CLI 압축 이벤트가 true 가 아님"
printf '{}' > "$o.raw"; printf '{"type":"turn.completed"}\n' > "$o.events.jsonl"; [ "$(st gpt-5.6-sol native legacy_exec)" = unknown ] || fail "R13: codex exec 이벤트가 unknown 이 아님"
sid() { ( source "$LOADER" && session_identity "$1" ) 2> "$TMP/out.log"; }
sid reviewer-x >/dev/null && fail "R13: 확정된 세션이 없는데 session_identity 가 성공함"
printf '{"thread_id":"thr-9"}' > .agent-work/.session-reviewer-x.codex.json; [ "$(sid reviewer-x)" = codex:thr-9 ] || fail "R13: codex 원장의 thread ID 가 아님: $(sid reviewer-x)"
printf '{"agent_id":"agent-7"}' > .agent-work/.session-reviewer-y.native.json; [ "$(sid reviewer-y)" = native:agent-7 ] || fail "R13: native 원장의 Agent ID 가 아님"
printf 'uuid-1' > .agent-work/.session-reviewer-z; [ "$(sid reviewer-z)" = claude:uuid-1 ] || fail "R13: claude 세션 ID 가 아님"
printf 'uuid-2' > .agent-work/.session-reviewer-w.new; sid reviewer-w >/dev/null && fail "R13: 확정되지 않은 .new 세션을 ID 로 씀"
rm -f .agent-work/.session-reviewer-*
pass "R13. 압축 관측 — App Server: 수용된 호출 기록·원장 thread·preflight 압축 알림 지원에 결속, 그 thread·turn 완결(알림 없음) false · 압축 알림/item true · 다른 thread/turn·손상 JSON·버린 줄·미지원·reconcile·미수용·로그/원장 불일치 unknown, native 캡처 boolean 그대로·없으면 unknown, claude CLI json·codex exec unknown / session_identity 는 확정 원장의 실제 ID"

# ---- R14 상한을 넘을 때의 선택 ----
rm -f .agent-work/worker-baseline.tree
for i in 1 2 3 4 5 6 7 8 9 10 11; do printf 'body-%s\n' "$i" > "src/f$i.ts"; done
printf 'body-9\nuses WidgetLimit\n' > src/f9.ts
cites=""; for i in 1 2 3 4 5 6 7 8 9 10 11; do cites="$cites \`src/f$i.ts:L1-L1\`"; done
contract_fixture_json ref-smoke IMPL "01-a:src/f10.ts:t.sh" | jq --argjson ev "$(evidence_of "$cites")" '.approach.decisions[0].evidence = $ev
  | .implementation.points[0].symbols = [{path:"src/f10.ts", name:"WidgetLimit", action:"MODIFY"}]' > "$TMP/contract.json" \
  && contract_fixture_operations . "$TMP/contract.json" > .agent-work/feature-contract.json || fail "R14: 계약 준비 실패"
relevance() { ( source "$LOADER" && reference_relevance_json "$@" ) 2> "$TMP/out.log"; }
keys() { jq -c '[.blocks[].path | ltrimstr("src/f") | rtrimstr(".ts") | tonumber]' <<< "$1"; }
b0="$(blocks 01-a)" && b="$(blocks 01-a '{"confirmed":[],"evidence":[]}')" || fail "R14: 관련 정보 없는 호출 실패"
[ "$b0" = "$b" ] && [ "$(keys "$b")" = '[1,2,3,4,5,6,7,8]' ] && jq -e 'has("relevance") | not' <<< "$b" >/dev/null || fail "R14: 관련 정보가 없는데 선택이나 출력이 달라짐: $(keys "$b")"
rel="$(relevance 01-a < /dev/null)" || fail "R14: 관련 경로 계산 실패"
[ "$rel" = '{"confirmed":["src/f10.ts"],"evidence":[]}' ] || fail "R14: unit 의 변경 경로가 관련 경로가 아님: $rel"
b1="$(blocks 01-a "$rel")" || fail "R14: reference_blocks_json 실패"
[ "$(keys "$b1")" = '[1,2,3,4,5,6,7,10]' ] && jq -e '.relevance == {slots:1, promoted:1} and [.overflow[].key] == ["src/f8.ts:L1-L1","src/f9.ts:L1-L1","src/f11.ts:L1-L1"]' <<< "$b1" >/dev/null || fail "R14: 변경 경로의 블록이 상한 안에 들어오지 않음: $(jq -c 'del(.blocks[].text)' <<< "$b1")"
t="$(render "$b1")"
grep -qx 'body-10' <<< "$t" && ! grep -qx 'body-8' <<< "$t" && grep -qF 'src/f8.ts:L1-L1, src/f9.ts:L1-L1, src/f11.ts:L1-L1]' <<< "$t" && grep -qF 'over limit 3 · missing 0 · slots given by relevance 1. Full source' <<< "$t" \
  && grep -qx 'body-8' "$(jq -r .archive <<< "$b1")" || fail "R14: 밀려난 블록의 표시·보관 또는 자리 수 요약이 다름: $t"
# 근거 파일: 이 unit 의 용어에 걸린 파일만 관련이다(다른 용어의 적중은 아니다)
bound() { jq -n --arg root "$PWD" --arg sha "$(shasum -a 256 < .agent-work/feature-contract.json | cut -d' ' -f1)" --argjson terms "$(jq -nc "$1")" \
  '{kind:"contract-evidence", binding:{worktree:$root, contract_source:"canonical", contract_sha256:$sha, snapshot_tree:"0000000000000000000000000000000000000000"}, terms:$terms}' > .agent-work/contract-evidence.json; }
bound '[{term:"WidgetLimit", hits:[{path:"src/f9.ts"}]}, {term:"OtherName", hits:[{path:"src/f11.ts"}]}]'
rel="$(relevance 01-a < /dev/null)"; [ "$rel" = '{"confirmed":["src/f10.ts"],"evidence":["src/f9.ts"]}' ] && [ ! -s "$TMP/out.log" ] || fail "R14: 근거 적중이 관련 경로에 없거나 다른 용어의 적중이 섞임: $rel"
[ "$(keys "$(blocks 01-a "$rel")")" = '[1,2,3,4,5,6,9,10]' ] || fail "R14: 근거 적중 파일의 블록이 실리지 않음"
printf 'not json' > .agent-work/contract-evidence.json
rel="$(relevance 01-a < /dev/null)" && [ "$rel" = '{"confirmed":["src/f10.ts"],"evidence":[]}' ] && grep -q '^\[WARN\] 계약 변경 영향 근거를 읽지 못해' "$TMP/out.log" || fail "R14: 손상된 참고 파일이 실행을 막거나 말없이 무시됨: $rel"
mv .agent-work/contract-evidence.json "$TMP/broken-evidence.json"
# 실패 로그: 이름이 나온 후보만, 더 긴 이름의 일부는 아니다. unit 밖 호출은 이 경로만 쓴다
printf 'FAIL %s/src/f11.ts:3:1 expected\nsee src/f1.tsx and lib/xsrc/f9.ts\n' "$PWD" > "$TMP/fail.log"
paths="$( ( source "$LOADER" && reference_log_paths "" "$TMP/fail.log" ) 2> "$TMP/out.log")" || fail "R14: reference_log_paths 실패"
[ "$paths" = src/f11.ts ] || fail "R14: 실패 로그의 경로가 다름: $paths"
[ "$(keys "$(blocks "" "$(relevance "" <<< "$paths")")")" = '[1,2,3,4,5,6,7,11]' ] || fail "R14: 실패가 가리킨 파일의 블록이 실리지 않음"
[ "$(keys "$(blocks "" '{"confirmed":["src/"],"evidence":[]}')")" = '[1,2,3,4,5,6,7,8]' ] || fail "R14: 모두 관련이면 인용 순서대로 상한까지여야 함"
pass "R14. 상한 초과 때 변경 경로·근거 적중·실패 로그의 블록 먼저, 표시는 인용 순서, 밀려난 블록은 상한 초과·보관 파일, 관련 정보 없으면 종전과 같음"

# ---- R15 선택이 바뀐 뒤의 전달 ----
R=.agent-work/worker-delivered.json; K=feature-worker
dr() { ( source "$LOADER" && "$@" ) 2> "$TMP/out.log"; }
delivery_of() { local i s='[]'; for i in $(jq -r '.blocks | keys[]' <<< "$1"); do s="$(jq -c --arg s "$(printf '%s' "$(jq -r --argjson i "$i" '.blocks[$i].text' <<< "$1")" | shasum -a 256 | cut -d' ' -f1)" '. + [$s]' <<< "$s")"; done
  jq -c --argjson s "$s" '[.blocks | to_entries[] | {kind:"REFERENCE", key:.value.key, sha:$s[.key], text:.value.text}]' <<< "$1"; }
jq -nc '{agent_id:"agent-1", last_accepted_label:"call-1"}' > ".agent-work/.session-$K.native.json"
d0="$(delivery_of "$b0")"
dr delivery_record_issue "$R" call-1 "$K" '{"base":null,"omit":[],"changed":[],"withdrawn":[]}' "$d0" && dr delivery_record_accept "$R" "$K" call-1 false 1 || fail "R15: 첫 전달 기록 실패"
plan="$(dr delivery_record_plan "$R" "$K" 1 "$(delivery_of "$b1")")" || fail "R15: 계획 실패"
jq -e '.base == "call-1" and ([.omit[].key] | length) == 7 and all(.omit[]; .key != "src/f10.ts:L1-L1" and .key != "src/f8.ts:L1-L1")' <<< "$plan" >/dev/null || fail "R15: 새로 고른 블록을 전달한 것으로 보거나 밀려난 블록을 생략 목록에 둠: $plan"
omit="$(jq -c --argjson p "$plan" '[.blocks[] | . as $b | select(any($p.omit[]; .key == $b.key)) | {key, sha}]' <<< "$b1")"
t="$(render "$b1" "$omit")"
grep -qx 'body-10' <<< "$t" && ! grep -qx 'body-1' <<< "$t" && ! grep -q '^- src/f8.ts' <<< "$t" && grep -q '^\[OVER LIMIT.*src/f8.ts:L1-L1' <<< "$t" || fail "R15: 새 블록이 전문이 아니거나 밀려난 블록을 전달했다고 적음: $t"
pass "R15. 선택이 바뀌면 새 블록은 전문, 그대로인 블록만 생략, 밀려난 블록은 상한 초과로만 적음"

# ---- R16 차례: confirmed 가 evidence 보다 먼저 ----
mkdir -p docs scripts tests
for i in 1 2 3 4 5 6 7 8; do printf 'see index.js %s\n' "$i" > "docs/d$i.md"; done
printf 'test body\n' > tests/index.test.js; printf 'script body of index.js\n' > scripts/index.js
cites=""; for i in 1 2 3 4 5 6 7 8; do cites="$cites \`docs/d$i.md:L1-L1\`"; done
contract_fixture_json ref-smoke IMPL "01-a:scripts/index.js:t.sh" | jq --argjson ev "$(evidence_of "$cites \`tests/index.test.js:L1-L1\` \`scripts/index.js:L1-L1\`")" '.approach.decisions[0].evidence = $ev' > "$TMP/contract.json" \
  && contract_fixture_operations . "$TMP/contract.json" > .agent-work/feature-contract.json || fail "R16: 계약 준비 실패"
bound '[{term:"index.js", hits:([range(1; 9) | {path:"docs/d\(.).md"}] + [{path:"scripts/index.js"}])}]'
rel="$(relevance 01-a <<< tests/index.test.js)" || fail "R16: 관련 경로 계산 실패"
[ "$rel" = '{"confirmed":["scripts/index.js","tests/index.test.js"],"evidence":["docs/d1.md","docs/d2.md","docs/d3.md","docs/d4.md","docs/d5.md","docs/d6.md","docs/d7.md","docs/d8.md","scripts/index.js"]}' ] || fail "R16: 차례가 다름: $rel"
b="$(blocks 01-a "$rel")" || fail "R16: reference_blocks_json 실패"
jq -e '[.blocks[].path] == ["docs/d1.md","docs/d2.md","docs/d3.md","docs/d4.md","docs/d5.md","docs/d6.md","tests/index.test.js","scripts/index.js"]
  and [.overflow[].key] == ["docs/d7.md:L1-L1","docs/d8.md:L1-L1"] and .relevance == {slots:8, promoted:2}' <<< "$b" >/dev/null \
  || fail "R16: 이름만 적은 문서가 실패 테스트·변경 파일을 밀어냄: $(jq -c '{p:[.blocks[].path], o:[.overflow[].key], relevance}' <<< "$b")"
[ "$(jq -c '[.blocks[].path]' <<< "$(blocks 01-a '{"confirmed":[],"evidence":["docs/d8.md"]}')")" = '["docs/d1.md","docs/d2.md","docs/d3.md","docs/d4.md","docs/d5.md","docs/d6.md","docs/d7.md","docs/d8.md"]' ] \
  && [ "$(jq -c '[.blocks[].path]' <<< "$(blocks 01-a '{"confirmed":["scripts/index.js"],"evidence":["tests/index.test.js"]}')")" = '["docs/d1.md","docs/d2.md","docs/d3.md","docs/d4.md","docs/d5.md","docs/d6.md","tests/index.test.js","scripts/index.js"]' ] \
  || fail "R16: evidence 차례가 나머지보다 먼저가 아니거나 confirmed 다음이 아님"
pass "R16. confirmed(호출자 경로·unit changes) → evidence(근거 적중) → 나머지 차례로 자리, 같은 차례 안과 표시는 인용 순서"

# ---- R17 근거 파일 결속·형식 ----
ev_terms='[{term:"index.js", hits:[{path:"docs/d8.md"}]}]'
unused() { # 이름 경고-정규식 — 지금 근거 파일은 경고 한 줄 뒤 적중 없이 선택된다
  local r; r="$(relevance 01-a < /dev/null)" || fail "$1: 근거 파일이 선택을 멈춤: $(cat "$TMP/out.log")"
  [ "$r" = '{"confirmed":["scripts/index.js"],"evidence":[]}' ] && [ "$(wc -l < "$TMP/out.log" | tr -d ' ')" = 1 ] && grep -q "$2" "$TMP/out.log" || fail "$1: 경고 한 줄과 적중 없는 선택이 아님: $r / $(cat "$TMP/out.log")"
}
bound "$ev_terms"; keep="$(cat .agent-work/contract-evidence.json)"
rel="$(relevance 01-a < /dev/null)"; [ "$rel" = '{"confirmed":["scripts/index.js"],"evidence":["docs/d8.md"]}' ] && [ ! -s "$TMP/out.log" ] || fail "R17: 지금 정본·worktree 에 결속된 근거를 쓰지 않음: $rel / $(cat "$TMP/out.log")"
jq '.binding.contract_sha256 = "0000"' <<< "$keep" > .agent-work/contract-evidence.json; unused "R17/다른 정본" '^\[WARN\] 계약 변경 영향 근거가 지금 계약에 결속되지 않아 .*contract_sha256 "0000"'
jq '.binding.contract_source = "draft"' <<< "$keep" > .agent-work/contract-evidence.json; unused "R17/초안" '^\[WARN\] .*결속되지 않아 .*contract_source "draft"'
jq '.binding.worktree = "/elsewhere"' <<< "$keep" > .agent-work/contract-evidence.json; unused "R17/다른 worktree" '^\[WARN\] .*결속되지 않아 .*worktree "/elsewhere"'
jq '.binding.snapshot_tree = "1111111111111111111111111111111111111111"' <<< "$keep" > .agent-work/contract-evidence.json
rel="$(relevance 01-a < /dev/null)"; [ "$rel" = '{"confirmed":["scripts/index.js"],"evidence":["docs/d8.md"]}' ] && [ ! -s "$TMP/out.log" ] || fail "R17: 작업 트리 스냅샷만 다른 근거를 버림(워커 편집마다 바뀐다): $rel"
: > .agent-work/contract-evidence.json; unused "R17/빈 파일" '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 .*형식이 아님'
printf '{"kind":' > .agent-work/contract-evidence.json; unused "R17/JSON 아님" '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 .*JSON 이 아님'
printf '%s\n%s\n' "$keep" "$keep" > .agent-work/contract-evidence.json; unused "R17/문서 둘" '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 .*형식이 아님'
jq '.kind = "contract-plan"' <<< "$keep" > .agent-work/contract-evidence.json; unused "R17/kind 다름" '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 .*형식이 아님'
jq '.terms = {}' <<< "$keep" > .agent-work/contract-evidence.json; unused "R17/terms 배열 아님" '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 .*형식이 아님'
mv .agent-work/contract-evidence.json "$TMP/r17-evidence.json"
pass "R17. 다른 정본 sha·draft·다른 worktree 결속과 빈·깨진·문서 둘·kind 다름·terms 비배열 근거 → 경고 한 줄 뒤 적중 없이 선택, 지금 결속이면 사용(snapshot_tree 는 대조하지 않음)"

# ---- R18 근거 적중은 지금 파일에 그 용어가 아직 있을 때만 ----
for i in 1 2 3 4 5 6 7 8; do printf 'doc %s\n' "$i" > "docs/d$i.md"; done
printf 'see index.js 9\n' > docs/d9.md
cites=""; for i in 1 2 3 4 5 6 7 8 9; do cites="$cites \`docs/d$i.md:L1-L1\`"; done
contract_fixture_json ref-smoke IMPL "01-a:scripts/index.js:t.sh" | jq --argjson ev "$(evidence_of "$cites \`scripts/index.js:L1-L1\`")" '.approach.decisions[0].evidence = $ev' > "$TMP/contract.json" \
  && contract_fixture_operations . "$TMP/contract.json" > .agent-work/feature-contract.json || fail "R18: 계약 준비 실패"
picked() { local r; r="$(relevance 01-a < /dev/null)" || fail "R18: 관련 경로 계산 실패"; [ ! -s "$TMP/out.log" ] || fail "R18: 낡은 적중에 경고가 남음: $(cat "$TMP/out.log")"
  jq -c '{e: .evidence, p: [.blocks[].path | ltrimstr("docs/")], o: [.overflow[].key | sub("\\.md:L1-L1$"; "") | ltrimstr("docs/")]}' <<< "$(blocks 01-a "$r" | jq --argjson r "$r" '. + {evidence: $r.evidence}')"; }
bound '[{term:"index.js", hits:[{path:"docs/d9.md"}]}]'
[ "$(picked)" = '{"e":["docs/d9.md"],"p":["d1.md","d2.md","d3.md","d4.md","d5.md","d6.md","d9.md","scripts/index.js"],"o":["d7","d8"]}' ] || fail "R18: 용어가 그대로인 적중이 evidence 가 아님: $(picked)"
printf 'doc 9\n' > docs/d9.md; printf 'see index.js 8\n' > docs/d8.md
[ "$(picked)" = '{"e":[],"p":["d1.md","d2.md","d3.md","d4.md","d5.md","d6.md","d7.md","scripts/index.js"],"o":["d8","d9"]}' ] || fail "R18: 용어가 빠진 d9 가 낡은 근거로 자리를 받거나 근거에 없는 d8 이 올라감: $(picked)"
bound '[{term:"index.js", hits:[{path:"docs/d8.md"}]}]'
[ "$(picked)" = '{"e":["docs/d8.md"],"p":["d1.md","d2.md","d3.md","d4.md","d5.md","d6.md","d8.md","scripts/index.js"],"o":["d7","d9"]}' ] || fail "R18: 다시 만든 근거의 d8 이 자리를 받지 않음: $(picked)"
mv docs/d8.md "$TMP/d8.md"
rel="$(relevance 01-a < /dev/null)"; [ "$rel" = '{"confirmed":["scripts/index.js"],"evidence":[]}' ] && [ ! -s "$TMP/out.log" ] || fail "R18: 없어진 적중 파일이 evidence 에 남음: $rel / $(cat "$TMP/out.log")"
mv "$TMP/d8.md" docs/d8.md; mv .agent-work/contract-evidence.json "$TMP/r18-evidence.json"
pass "R18. 근거에 적힌 적중 중 지금 파일에 그 용어가 아직 있는 것만 evidence(옮겨 간 언급·없어진 파일은 빠지고, 근거에 없던 새 언급은 올라가지 않음), 근거를 다시 만들면 새 적중이 자리를 받음"

echo "[SMOKE] 전부 통과"
