#!/usr/bin/env bash
# =============================================================
# 스모크: 계약 변경 영향 근거(contract-evidence.json) — 실제 러너(feature-run.sh)의 --contract-draft·--contract-impact·반환 줄과 검증자 요청으로 본다
# 모델 호출 0회 — native 종단 스모크의 픽스처(임시 저장소·가짜 CLI·가짜 Agent)를 그대로 쓴다. 검색 여부는 PATH 앞의 git 껍데기가 센다.
# 사용법: bash tests/smoke-contract-evidence.sh
#
#   E1. 계약에 이미 있는 이름 → --contract-draft 한 번에 그 이름을 적은 선언 검사 파일·테스트·변경 대상이 순서와 앞뒤 줄을 갖고 나온다
#   E2. 초안에서 뒤늦게 정한 이름·용어 파일의 문구·기본값 → 수용 전 --contract-impact 로 나온다(정본·state·초안·원장 불변)
#   E3. 같은 이름의 다른 뜻(문자열 비교·실행), 적중 없음, 잘린 목록 → 앞뒤 줄과 '증명이 아니다' 문구만, 종료 코드·범위 불변
#   E4. 같은 입력의 재조회는 다시 찾지 않는다(git grep 0회·unchanged) / 용어나 파일이 바뀌면 다시 찾는다
#   E4b. 변경 경로를 담은 디렉터리(scripts·짧은 bin·중첩 tools/gen) → 선언된 검사 경로의 파일 개수·금지 문구·디렉터리 순회 검사가 경로·줄·앞뒤 줄과 함께 나온다.
#        선언 밖 파일의 같은 디렉터리 이름은 싣지도 세지도 않고, 3자 미만은 사유와 함께 뺀다. 같은 낱말이 용어 파일에도 있으면 저장소 전체에서 찾는다
#   E5. 초안 거부 반환의 참조 줄은 [CONTRACT PLAN] 뒤에 [CONTRACT EVIDENCE] / 읽을 수 없는 초안이면 unavailable 이고 종료 코드·reason 은 그대로
#   E6. DESIGN_MISSING 은 용어 파일이 있을 때만 근거를 낸다(계약 작성 계획은 만들지 않는다)
#   E7a. 근거 블록이 생기기 전에 발행된 검증자 요청(호출 전 상태에 그 값이 없음)은 종전대로 수용된다
#   E7b. 남은 초안이 있어도 검증자용 갱신은 정본으로 한다 / 갱신이 실패하면 블록 없이 검증자 요청이 나가고 unavailable 한 줄만 남는다
#   E7. impl 검증자에게 경로만 알린다. 요청 발행 뒤 근거 파일이 바뀌거나 없어져도 판정·워커 요청·합의 PASS 가 그대로 쓰인다
#       워커 진입: 빈 근거 파일은 경고 한 줄 뒤 계속하고, impl 합의 때 결속한 근거는 워커 호출 때의 정본 sha·worktree 와 같다
#   E8. 참조 블록이 상한(8)을 넘을 때 실제 러너의 프롬프트 — 워커는 unit 변경 경로, 리뷰어 R1 은 diff 가 바꾼 파일, R2 는 직전 issue 가 가리킨 파일의 블록이 본문에 있고
#       밀려난 블록은 [OVER LIMIT …] 에 있으며 로그가 자리 수를 적는다
# =============================================================
NATIVE_PIPELINE_FIXTURE_ONLY=1
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/smoke-native-pipeline.sh"

REAL_GIT="$(command -v git)"; export REAL_GIT GREP_LOG="$TMP/grep.log"; : > "$GREP_LOG"
printf '%s\n' '#!/usr/bin/env bash' '[ "${1:-}" != grep ] || { echo grep >> "$GREP_LOG"; [ -z "${GREP_BROKEN:-}" ] || { echo "fatal: simulated search failure" >&2; exit 128; }; }' 'exec "$REAL_GIT" "$@"' > "$TMP/bin/git"; chmod +x "$TMP/bin/git"
export PATH="$TMP/bin:$PATH"
printf "\nTEST_POLICY_PATHS='guards/'\n" >> "$CFG"
mkdir -p checks guards fixtures "문서 모음"
printf 'first\nassert RetryPolicy is strict\nlast\n' > checks/retry-check.sh
printf 'rule one\nRetryPolicy stays in one module\n' > guards/rules.txt
printf 'title\nexpect "Welcome aboard"\n' > checks/banner-check.sh
printf '{\n  "retry_limit": 37\n}\n' > fixtures/limits.json
printf '# 안내\nGreetingBanner 를 보인다\n' > "문서 모음/안 내.md"
printf 'start\nnode server.js\nend\n' > checks/launch.sh
printf 'case\n[ "$kind" = "node" ] && echo label\nesac\n' > checks/kind.sh
for i in 1 2 3 4 5 6 7 8 9; do printf 'crowded name\ncrowded name\ncrowded name\ncrowded name\ncrowd-body-%s\n' "$i" > "fixtures/crowd-$i.txt"; done
printf 'line 1\nRetryPolicy lives here\n' > src/a.txt

AW="$TMP/repo/.agent-work"; AWP="$(pwd -P)/.agent-work"; EV="$AW/contract-evidence.json"; TERMS="$AW/contract-evidence.terms"
sha() { shasum -a 256 | cut -d' ' -f1; }
authority() { local f; for f in feature-contract.json contract-state.json decisions.jsonl contract-draft.toon contract-draft.base run-state.json; do [ ! -f "$AW/$f" ] || { echo "$f"; cat "$AW/$f"; }; done | sha; }
quiet() { [ ! -s "$CLI_LOG" ] && [ ! -s "$MOCK_LOG" ] || fail "$1: 모델 CLI 나 테스트 명령이 불림: $(cat "$CLI_LOG" "$MOCK_LOG")"; }
ask() { RC=0; bash "$RUN" "$@" > "$TMP/run.log" 2>&1 || RC=$?; }
line_ok() { # 이름 — [CONTRACT EVIDENCE] 줄이 하나, 절대 경로와 요약
  [ "$(grep -c "^\[CONTRACT EVIDENCE\] $AWP/contract-evidence.json — 기준 " "$TMP/run.log")" = 1 ] || fail "$1: [CONTRACT EVIDENCE] 줄이 하나가 아님"
}
ev() { jq -e "$2" "$EV" > /dev/null || fail "$1: $(jq -c '{binding, skipped_terms, truncated, terms: [.terms[] | {term, total_hits, hits: [.hits[] | {path, line, link}]}]}' "$EV")"; }
draft_edit() { # jq-식 — 지금 초안을 고친다(기준 sha 는 그대로)
  "$CONTRACT_FIXTURE_BIN" decode "$AW/contract-draft.toon" | jq "$1" > "$TMP/draft.json" && "$CONTRACT_FIXTURE_BIN" encode "$TMP/draft.json" > "$TMP/draft.toon" && cp "$TMP/draft.toon" "$AW/contract-draft.toon" || fail "초안 수정 실패"
}

# ===== E1 =====
contract_fixture_edit "$TMP/repo" '.implementation.points[0].symbols = [{path:"src/a.txt", name:"RetryPolicy", action:"MODIFY"}]
  | .approach.decisions[0].evidence = ([range(1; 10) | {kind:"FACT", path:"fixtures/crowd-\(.).txt", start_line:5, end_line:5, fact:"Crowd line."}] + [{kind:"FACT", path:"src/a.txt", start_line:1, end_line:2, fact:"The widget answer."}])' && contract_fixture_accept "$TMP/repo" "$FID" 1 || fail "E1: 계약 준비 실패"
ask --contract-draft
[ "$RC" = 0 ] || fail "E1: --contract-draft rc $RC"
line_ok E1
[ "$(grep -n '^\[CONTRACT PLAN\]' "$TMP/run.log" | cut -d: -f1)" -lt "$(grep -n '^\[CONTRACT EVIDENCE\]' "$TMP/run.log" | cut -d: -f1)" ] || fail "E1: 근거 줄이 계획 줄 앞에 있음"
ev "E1: 결속이 다름" '.kind == "contract-evidence" and .advisory == true and .version == 2 and .binding.contract_source == "draft"'
[ "$(jq -r .binding.contract_sha256 "$EV")" = "$(sha < "$AW/feature-contract.json")" ] || fail "E1: 초안으로 만든 근거의 계약 sha 가 같은 내용의 정본과 다름"
ev "E1: 이름의 적중·순서·앞뒤 줄이 다름" '.terms[] | select(.term == "RetryPolicy") | .origin == ["IMP-001.symbols.name"]
  and [.hits[] | [.path, .line, .link, .in_changes]] == [["guards/rules.txt",2,"declared-check-path",false],["checks/retry-check.sh",2,"text-match",false],["src/a.txt",2,"already-in-changes",true]]
  and .hits[1].context == {before:"first", match:"assert RetryPolicy is strict", after:"last"} and .hits[0].context.after == null'
ev "E1: 경로·파일 이름·디렉터리 검색어가 없음" '[.terms[] | select(.origin[] | startswith("IMP-001.changes.")) | [.term, .searched_in]] == [["a.txt","repository"],["src","declared-check-paths"],["src/a.txt","repository"]]'
ev "E1: 안내 문구·찾지 않은 곳이 없음" '(.note | test("not a verdict") and test("does not make a FAIL, a DOC_GAP, a scope extension or a test exception") and test("does not prove there is no impact")) and (.not_searched | index(".agent-work") != null and index("binary files") != null)'
quiet E1
pass "E1. 계약에 있는 이름 → 선언 검사 경로·changes 밖 테스트·변경 대상 순서로 앞뒤 줄과 함께, 모델·테스트 0회"

# ===== E2 =====
jq -e '[.terms[].term] | index("GreetingBanner") == null' "$EV" > /dev/null || fail "E2: 준비가 틀림"
draft_edit '.implementation.points[0].symbols += [{path:"src/a.txt", name:"GreetingBanner", action:"ADD"}]'
printf '# 바꾸는 문구와 기본값\n\nWelcome aboard\n"retry_limit": 37\n7\n' > "$TERMS"
before="$(authority)"; ask --contract-impact
[ "$RC" = 0 ] || fail "E2: --contract-impact rc $RC"
line_ok E2
[ "$(authority)" = "$before" ] || fail "E2: 미리 보기가 정본·state·원장·초안·run-state 를 바꿈"
ev "E2: 초안에서 더한 이름의 적중이 없음(한글·공백 경로)" '.binding.contract_source == "draft" and any(.terms[]; .term == "GreetingBanner" and .hits[0].path == "문서 모음/안 내.md" and .hits[0].context.before == "# 안내")'
ev "E2: 용어 파일의 문구·기본값 적중이 없음" 'any(.terms[]; .term == "Welcome aboard" and .origin == ["terms-file"] and [.hits[].path] == ["checks/banner-check.sh"]) and any(.terms[]; .term == "\"retry_limit\": 37" and [.hits[].path] == ["fixtures/limits.json"])'
ev "E2: 짧은 용어가 사유와 함께 남지 않음" '.skipped_terms == [{term:"7", origin:["terms-file"], reason:"shorter than 2 characters"}]'
quiet E2
pass "E2. 초안에서 뒤늦게 정한 이름과 용어 파일의 문구·기본값 → 수용 전 --contract-impact 로 조회, 저장물 불변"

# ===== E3 =====
printf 'see launch.sh there\n' > checks/ref.md
printf 'node\nphrase that exists nowhere\ncrowded name\nlaunch.s\nsee launch.sh\n' > "$TERMS"
before="$(authority)"; ask --contract-impact
[ "$RC" = 0 ] && [ "$(authority)" = "$before" ] || fail "E3: 적중이 종료 코드나 저장물을 바꿈(rc $RC)"
ev "E3: 뜻이 다른 같은 이름이 각각의 줄로 나오지 않음" '.terms[] | select(.term == "node") | [.hits[] | [.path, .context.match]] == [["checks/kind.sh","[ \"$kind\" = \"node\" ] && echo label"],["checks/launch.sh","node server.js"]]'
ev "E3: 긴 용어에 가려진 짧은 용어가 적중 없음으로 보임" '.terms[] | select(.term == "launch.s") | .total_hits == 1 and .listed_under_longer_term == 1 and .hits == [] and .truncated == 0'
grep -q '^\[CONTRACT EVIDENCE\] .* · 더 긴 용어에 적음 [1-9][0-9]* · .*적중 없는 용어 [1-9][0-9]*개' "$TMP/run.log" || fail "E3: 요약이 가려진 줄과 적중 없는 용어를 나눠 세지 않음"
ev "E3: 적중 없는 용어가 빠짐" 'any(.terms[]; .term == "phrase that exists nowhere" and .total_hits == 0 and .hits == [] and .truncated == 0)'
ev "E3: 잘린 수가 다름" '(.terms[] | select(.term == "crowded name") | .total_hits == 36 and .total_files == 9 and (.hits | length) == 20 and .truncated == 16 and ([.hits[].path] | group_by(.) | map(length) | max) == 3) and .truncated.hits == 16 and .truncated.terms == 1 and (.note | test("No hit, a truncated list or an unsearched path does not prove there is no impact"))'
grep -q '^\[CONTRACT EVIDENCE\] .*적중 없음·잘림은 영향 없음의 증명이 아니다' "$TMP/run.log" || fail "E3: 요약에 증명이 아니라는 문구가 없음"
quiet E3
pass "E3. 같은 이름의 다른 뜻·적중 없음·잘림 → 앞뒤 줄과 안내만, 종료 코드·계약·범위 불변"

# ===== E4 =====
: > "$GREP_LOG"; keep="$(sha < "$EV")"; ask --contract-impact
[ "$RC" = 0 ] && [ ! -s "$GREP_LOG" ] && [ "$(sha < "$EV")" = "$keep" ] && grep -q '^\[CONTRACT EVIDENCE\] .* · unchanged$' "$TMP/run.log" || fail "E4: 같은 입력인데 다시 찾거나 파일을 바꿈(git grep $(wc -l < "$GREP_LOG" | tr -d ' ')회)"
printf 'Welcome aboard\n' >> "$TERMS"; ask --contract-impact
[ "$(wc -l < "$GREP_LOG" | tr -d ' ')" = 1 ] && ! grep -q ' · unchanged$' "$TMP/run.log" || fail "E4: 용어를 더했는데 다시 찾지 않음"
ev "E4: 더한 용어의 적중이 없음" 'any(.terms[]; .term == "Welcome aboard" and .total_hits == 1)'
printf 'shown again: Welcome aboard\n' > checks/new-check.sh; ask --contract-impact
[ "$(wc -l < "$GREP_LOG" | tr -d ' ')" = 2 ] || fail "E4: 파일이 바뀌었는데 다시 찾지 않음"
ev "E4: 새 파일의 적중이 없음" 'any(.terms[]; .term == "Welcome aboard" and ([.hits[].path] | index("checks/new-check.sh")) != null)'
quiet E4
pass "E4. 같은 입력 재조회는 git grep 0회·unchanged·같은 바이트, 용어·파일 변경은 다시 찾음"

# ===== E4b =====
cp "$AW/contract-draft.toon" "$TMP/before-dir.toon"; cp "$TERMS" "$TMP/before-dir.terms"
cat > guards/scan-check.sh <<'EOS'
count
find scripts -name "*.sh" | wc -l
sep
grep -rF "forbidden phrase" scripts
ls bin | wc -l
for f in tools/gen/*.sh; do bash "$f"; done
EOS
printf 'other
find scripts -type f
ls bin
' > checks/scan-other.sh
draft_edit '.implementation.points[0].changes += [{kind:"EXACT_FILE", path:"scripts/new-file.sh", purpose:"New script."}, {kind:"EXACT_FILE", path:"bin/new-tool", purpose:"New tool."},
  {kind:"EXACT_FILE", path:"tools/gen/deep.sh", purpose:"Nested script."}, {kind:"EXACT_FILE", path:"ab/c.sh", purpose:"Short directory."}]'
before="$(authority)"; ask --contract-impact
[ "$RC" = 0 ] && [ "$(authority)" = "$before" ] || fail "E4b: --contract-impact rc $RC 또는 저장물 변경"
line_ok E4b
ev "E4b: 파일 개수·금지 문구 검사가 디렉터리 용어로 나오지 않음" '.terms[] | select(.term == "scripts") | .origin == ["IMP-001.changes.directory"] and .searched_in == "declared-check-paths"
  and [.hits[] | [.path, .line, .link]] == [["guards/scan-check.sh",2,"declared-check-path"],["guards/scan-check.sh",4,"declared-check-path"]]
  and .hits[0].context == {before:"count", match:"find scripts -name \"*.sh\" | wc -l", after:"sep"} and .hits[1].context.match == "grep -rF \"forbidden phrase\" scripts"
  and .total_hits == 2 and .total_files == 1 and .truncated == 0'
ev "E4b: 짧은 디렉터리 이름이 선언 경로에서 나오지 않거나 선언 밖 파일이 실림" '.terms[] | select(.term == "bin") | .searched_in == "declared-check-paths" and ([.hits[] | [.path, .line]] | index([["guards/scan-check.sh",5]]) != null)
  and all(.hits[]; .link == "declared-check-path") and .total_hits == (.hits | length)'
ev "E4b: 중첩 디렉터리가 긴 용어에 먼저 실리지 않음" '(.terms[] | select(.term == "tools/gen") | .searched_in == "declared-check-paths" and [.hits[] | [.path, .line]] == [["guards/scan-check.sh",6]])
  and (.terms[] | select(.term == "tools") | .searched_in == "declared-check-paths" and .hits == [] and .listed_under_longer_term == 1 and .total_hits == 1)'
ev "E4b: 3자 미만 디렉터리가 사유와 함께 빠지지 않음" 'any(.skipped_terms[]; . == {term:"ab", origin:["IMP-001.changes.directory"], reason:"shorter than 3 characters"})'
ev "E4b: 디렉터리 용어의 검색 범위가 출력에 없음" '(.note | test("searched in declared_check_paths only") and test("without writing its name")) and (.not_searched | index("files outside declared_check_paths, for terms with searched_in declared-check-paths") != null)'
printf 'scripts
' >> "$TERMS"; ask --contract-impact
ev "E4b: 용어 파일에도 있는 디렉터리 낱말이 저장소 전체에서 찾아지지 않음" '.terms[] | select(.term == "scripts") | .origin == ["IMP-001.changes.directory","terms-file"] and .searched_in == "repository"
  and ([.hits[] | [.path, .line, .link]] | index([["checks/scan-other.sh",2,"text-match"]]) != null) and .total_hits == 3'
cp "$TMP/before-dir.toon" "$AW/contract-draft.toon"; cp "$TMP/before-dir.terms" "$TERMS"
quiet E4b
pass "E4b. 디렉터리 용어 → 선언된 검사 경로의 개수·금지 문구·순회 검사만 경로·줄·앞뒤 줄과 함께, 선언 밖·3자 미만은 제외, 다른 출처가 있으면 저장소 전체"

# ===== E5 =====
cp "$AW/contract-draft.toon" "$TMP/good.toon"
draft_edit '.implementation.points[0].design_refs += ["DES-099"]'
run; [ "$RC" = 3 ] && [ "$(reason)" = CONTRACT_DRAFT_INVALID ] || fail "E5: 거부 반환이 아님(rc $RC, $(reason))"
jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -qF " || [CONTRACT EVIDENCE] $AWP/contract-evidence.json — 기준 초안 · " && jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -q ' || \[CONTRACT PLAN\] .* || \[CONTRACT EVIDENCE\] ' \
  || fail "E5: 참조 줄에 계획 다음의 근거가 없음: $(jq -c .skill_reference "$AW/last-result.json")"
printf 'broken: [\n\t- x' > "$AW/contract-draft.toon"; keep="$(sha < "$EV")"
run; [ "$RC" = 3 ] && [ "$(reason)" = CONTRACT_DRAFT_INVALID ] || fail "E5: 읽을 수 없는 초안의 반환이 달라짐(rc $RC, $(reason))"
jq -r '.skill_reference[0]' "$AW/last-result.json" | grep -q ' || \[CONTRACT EVIDENCE\] unavailable: 초안을 읽을 수 없다' && [ "$(sha < "$EV")" = "$keep" ] || fail "E5: 만들지 못한 사유가 없거나 있던 파일을 바꿈: $(jq -c .skill_reference "$AW/last-result.json")"
quiet E5
pass "E5. 초안 거부 반환의 줄 순서와 unavailable — 종료 코드·reason 그대로"

# ===== E6 =====
mv "$AW" "$TMP/aw.keep"; mkdir -p "$AW"; cp "$TMP/aw.keep/feature.json" "$AW/"
run; [ "$RC" = 3 ] && [ "$(reason)" = DESIGN_MISSING ] && ! grep -qF '[CONTRACT EVIDENCE]' "$TMP/run.log" && [ ! -e "$EV" ] || fail "E6: 용어 파일이 없는 DESIGN_MISSING 에 근거가 붙음(rc $RC, $(reason))"
printf 'Welcome aboard\n' > "$TERMS"
run; [ "$RC" = 3 ] && [ "$(reason)" = DESIGN_MISSING ] && grep -q '^\[SKILL REFERENCE\] .* || \[CONTRACT EVIDENCE\] .* — 기준 용어 파일 · ' "$TMP/run.log" && [ ! -e "$AW/contract-plan.json" ] || fail "E6: 용어 파일이 있는 DESIGN_MISSING 에 근거가 없거나 계획이 생김"
ev "E6: 계약 없는 근거의 결속·적중이 다름" '.binding.contract_source == "none" and .binding.contract_sha256 == null and .terms[0].total_hits == 2'
mv "$AW" "$TMP/aw.design"; mv "$TMP/aw.keep" "$AW"
quiet E6
pass "E6. DESIGN_MISSING — 용어 파일이 있을 때만 근거, 계약 작성 계획은 만들지 않음"

# ===== E7 =====
mv "$AW/contract-draft.toon" "$TMP/broken.toon"; mv "$AW/contract-draft.base" "$TMP/broken.base"
run; expect_req VALIDATOR "|design-validator-round-01" NEW "E7/design 검증자"
! grep -qF '[CONTRACT EVIDENCE' "$(req_get '.prompt_path')" || fail "E7: design 검증자에게 근거가 전달됨"
sim_agent "$PASS_JSON" || fail "E7: design 검증자 dispatch 실패"
jq 'del(.pre_state.evidence_block)' "$(req_file)" > "$TMP/old-request.json" && jq -e '.pre_state | has("contract_guard_before") and (has("evidence_block") | not)' "$TMP/old-request.json" > /dev/null && cp "$TMP/old-request.json" "$(req_file)" || fail "E7a: 이전 형식 요청 준비 실패"
# 러너는 남은 초안을 먼저 수용·거부하므로 합의 루프를 직접 부른다(초안이 루프 도중 생긴 상태)
LOOP=.claude/skills/feature/scripts/consensus-loop.sh
bash "$LOOP" design > "$TMP/run.log" 2>&1 || fail "E7a: 이전 형식의 design 요청이 종전대로 수용되지 않음"
pass "E7a. 호출 전 상태에 근거 블록이 없는 이전 요청 → 종전대로 수용"
"$CONTRACT_FIXTURE_BIN" decode "$TMP/good.toon" | jq '.implementation.points[0].symbols = [{path:"src/a.txt", name:"StaleDraftName", action:"ADD"}]' > "$TMP/stale.json" \
  && "$CONTRACT_FIXTURE_BIN" encode "$TMP/stale.json" > "$AW/contract-draft.toon" || fail "E7b: 남은 초안 준비 실패"
cp -R "$TMP/repo" "$TMP/repo-broken"
RC=0; (cd "$TMP/repo-broken" && GREP_BROKEN=1 bash "$LOOP" impl) > "$TMP/broken.log" 2>&1 || RC=$?
bp="$(jq -r .request_path "$TMP/repo-broken/.agent-work/native-agent/pending.json")"
[ "$RC" = 42 ] && [ "$(jq -r .slot "$bp")" = "VALIDATOR||impl-validator-round-01" ] && ! grep -qF '[CONTRACT EVIDENCE' "$(jq -r .prompt_path "$bp")" || { cat "$TMP/broken.log" >&2; fail "E7b: 갱신 실패가 검증자 요청을 막거나 블록을 남김(rc $RC)"; }
[ "$(grep -c '^\[CONTRACT EVIDENCE\] unavailable: 저장소 검색 실패.*simulated search failure' "$TMP/broken.log")" = 1 ] && [ "$(grep -c 'simulated search failure' "$TMP/broken.log")" = 1 ] && ! grep -q '^\[FAIL\]' "$TMP/broken.log" \
  || { cat "$TMP/broken.log" >&2; fail "E7b: 갱신 실패가 unavailable 한 줄이 아님"; }
RC=0; bash "$LOOP" impl > "$TMP/run.log" 2>&1 || RC=$?
expect_req VALIDATOR "|impl-validator-round-01" NEW "E7b/impl 검증자"
[ -f "$AW/contract-draft.toon" ] && ev "E7b: 남은 초안으로 갱신됨" '.binding.contract_source == "canonical" and ([.terms[].term] | index("RetryPolicy") != null and index("StaleDraftName") == null)' \
  && [ "$(jq -r .binding.contract_sha256 "$EV")" = "$(sha < "$AW/feature-contract.json")" ] || fail "E7b: 근거가 정본에 결속되지 않음"
mv "$AW/contract-draft.toon" "$TMP/stale.toon"
run; expect_req VALIDATOR "|impl-validator-round-01" NEW "E7/impl 검증자(같은 요청)"
pass "E7b. 남은 초안이 있어도 정본으로 갱신, 갱신 실패는 블록 없는 검증자 요청과 unavailable 한 줄"
pp="$(req_get '.prompt_path')"
[ "$(grep -c '^\[CONTRACT EVIDENCE — advisory search output, optional to read\]$' "$pp")" = 1 ] && grep -qF "$AWP/contract-evidence.json lists literal text hits" "$pp" && grep -qF 'A match alone is not a blocker' "$pp" && ! grep -qF 'expect "Welcome aboard"' "$pp" \
  || fail "E7: impl 검증자 프롬프트에 경로 안내가 없거나 근거 본문이 실림"
ev "E7: 검증자 호출 전에 현재 정본으로 갱신되지 않음" '.binding.contract_source == "canonical"'
sim_agent "$PASS_JSON" || fail "E7: impl 검증자 dispatch 실패"
mv "$EV" "$TMP/ev.keep"; : > "$EV"
run; expect_req WORKER "01-core|worker" NEW "E7/워커(빈 근거 파일 — 판정 수용)"
[ "$(grep -c '^\[WARN\] 계약 변경 영향 근거를 읽지 못해 참조 선택에 쓰지 않는다' "$TMP/run.log")" = 1 ] || fail "E7: 빈 근거 파일에 경고가 한 줄이 아님: $(grep -F '[WARN]' "$TMP/run.log")"
jq -e --arg sha "$(sha < "$AW/feature-contract.json")" --arg root "$(pwd -P)" '.binding.contract_source == "canonical" and .binding.contract_sha256 == $sha and .binding.worktree == $root' "$TMP/ev.keep" > /dev/null \
  || fail "E7: impl 합의 때 결속한 근거가 워커 호출 때의 정본·worktree 와 다름: $(jq -c .binding "$TMP/ev.keep")"
selected() { # 이름 역할 실릴-본문 [밀려날-번호…] — 지금 요청의 프롬프트와 로그
  local name="$1" role="$2" body="$3" n p over; shift 3; p="$(req_get '.prompt_path')"
  over="$(grep '^\[OVER LIMIT' "$p")" || fail "$name: 프롬프트에 상한 초과 줄이 없음"
  grep -qxF -- "$body" "$p" || fail "$name: 관련 블록 본문이 프롬프트에 없음: $over"
  for n in "$@"; do ! grep -qx "crowd-body-$n" "$p" && grep -qF "fixtures/crowd-$n.txt:L5-L5" <<< "$over" || fail "$name: 밀려난 블록 $n 이 상한 초과에 없음: $over"; done
  grep -q "$role 참조 선택.*상한 8 중 관련 블록 $SLOTS, 상한 초과 2개" "$TMP/run.log" || fail "$name: 자리 수 로그가 없음: $(grep '참조 선택' "$TMP/run.log")"
}
SLOTS='1개(인용 순서로는 상한 밖이던 것 1개)' selected "E8/워커" 워커 'RetryPolicy lives here' 8 9
mv "$EV" "$TMP/ev.empty"
idle_rerun "E7/워커 요청(근거 파일이 없어진 뒤)"
fp="$(jq -r .input_fingerprint "$AW/consensus-impl.json")"
printf 'node\nRetryPolicy\n' > "$TERMS"; ask --contract-impact; [ "$RC" = 0 ] && [ -f "$EV" ] || fail "E7: 근거 재생성 실패(rc $RC)"
idle_rerun "E7/워커 요청(근거 갱신 뒤)"
! grep -qF '[WARN] 계약 변경 영향 근거' "$TMP/run.log" || fail "E7: 정본으로 다시 만든 근거를 워커가 쓰지 않음: $(grep -F '[WARN]' "$TMP/run.log")"
[ "$(jq -r .input_fingerprint "$AW/consensus-impl.json")" = "$fp" ] || fail "E7: 근거 갱신이 합의 지문을 바꿈"
SIM_SIDE='echo "worker line" >> src/a.txt' sim_agent "$DONE_JSON" || fail "E7: 워커 dispatch 실패"
printf 'another term\n' >> "$TERMS"; ask --contract-impact
run; expect_req REVIEWER "|impl-review-a01-round-01" NEW "E7/리뷰어(근거 갱신 뒤 워커 결과 수용)"
SLOTS='1개(인용 순서로는 상한 밖이던 것 1개)' selected "E8/리뷰어 R1" 리뷰어 'RetryPolicy lives here' 8 9
[ -f "$AW/units/01-core/done.json" ] && [ "$(jq -sr '[.[] | select(.role == "VALIDATOR")] | length' "$AW/usage.jsonl")" = 2 ] || fail "E7: unit 이 완료되지 않았거나 검증자가 다시 불림"
printf 'yet another term\n' >> "$TERMS"; ask --contract-impact
sim_agent "$(issue FIX_CODE CONTRACT_VIOLATION "" "[]" | jq -c '.issues[0].code_refs = ["fixtures/crowd-9.txt:L5-L5"]')" || fail "E8: 리뷰어 R1 dispatch 실패"
run; expect_req FIXER "|impl-fix-a01-round-01" NEW "E8/수정자(근거 갱신 뒤 리뷰 수용)"
SIM_SIDE="echo 'fixed by fixer' >> src/a.txt; $FIX_ACCEPT" sim_agent "수정했다." || fail "E8: 수정자 dispatch 실패"
run; expect_req REVIEWER "|impl-review-a01-round-02" RESUME "E8/리뷰어 R2"
SLOTS='2개(인용 순서로는 상한 밖이던 것 2개)' selected "E8/리뷰어 R2" 리뷰어 'crowd-body-9' 7 8
sim_agent "$APPROVE_JSON" || fail "E7: 리뷰어 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "E7: 근거 갱신 뒤 리뷰 결과가 수용되지 않음(rc $RC, $(status) / $(reason))"
[ ! -s "$CLI_LOG" ] || fail "E7: CLI 가 불림: $(cat "$CLI_LOG")"
pass "E7. impl 검증자에게 경로만 안내, 근거의 갱신·소실이 검증자·워커·리뷰어 결과와 합의·unit 완료를 낡게 하지 않음"
pass "E8. 상한 초과 때 워커·리뷰어 프롬프트에 변경 파일과 직전 issue 파일의 블록이 실리고, 밀려난 블록은 상한 초과 줄, 로그에 자리 수"
echo "[SMOKE] 전부 통과"
