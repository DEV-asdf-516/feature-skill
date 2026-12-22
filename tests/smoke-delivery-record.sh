#!/usr/bin/env bash
# =============================================================
# 스모크: 전달 블록 기록 — scripts/lib/state/delivery-record.sh 의 delivery_record_plan / _issue / _accept / delivery_copy_put / delivery_blocks_notice
# 모델·러너 호출 0회 — 임시 git 저장소에 스킬 사본을 두고 로더를 source 한 서브셸에서 함수만 부른다. 세션 원장은 가짜 native 원장 파일이다.
# 사용법: bash tests/smoke-delivery-record.sh   (어디서든 실행 가능)
#
#   D1. 기록 없음 → 빈 계획 / 발행(issue) → calls·bases(null)·사본 / 수용(compaction false) → sessions 항목
#   D2. 같은 세션·마지막 수용 호출·압축 없음·같은 런타임 → 같은 블록 생략, 안내 문구(사본 경로), 계획에 그 항목의 extras
#   D3. sha 다른 블록 → changed, 사라진 key → withdrawn(안내 줄), 수용 뒤 항목은 새 sha·철회 반영
#   D4. 다른 버전(2)·손상·다른 세션 ID·마지막 수용 호출과 다른 call·다른 generation·다른 runtime_id·compaction true → 빈 계획
#   D5. 지운 사본·바뀐 사본 → 그 블록은 생략하지 않는다(전문), 전문으로 다시 실은 블록은 사본을 복원해 다음 호출에서 다시 생략된다
#   D6. 수용 시 compaction unknown → blocks [] / calls 에 없는 label 의 수용 → 기록 그대로
#   D7. 자료형이 틀리거나 필수 필드가 없는 기록(blocks [1], calls [], blocks 없음 등) → 빈 계획, 발행은 그 기록을 버리고 새로 쓴다(jq 오류로 멈추지 않음)
#       수용은 갱신이 실패해도 0 을 돌려준다(세션 수용·저널 동기화를 끊지 않는다)
#   D8. 누적 기록(calls·sessions.blocks)이 단일 명령행 인자 한도보다 커도 계획·발행·수용이 실행된다(기록은 인자로 넘기지 않는다)
# =============================================================
set -u
unset NTFY_TOPIC NTFY_TOKEN FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT CLAUDE_PID
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
TMP="${TMPDIR:-/tmp}/feature-smoke-delivery-record-$$"
mkdir -p "$TMP/repo/.claude/hooks"
TMP="$(cd "$TMP" && pwd -P)"
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out.log" ] || tail -20 "$TMP/out.log" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/repo/.claude/skills" && cp -R "$SKILL_SRC" "$TMP/repo/.claude/skills/feature" && config_fixture_reset "$TMP/repo/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
echo "core rules" > "$TMP/repo/.claude/hooks/core_rules.md"
CFG="$TMP/repo/.claude/skills/feature/config.sh"
LOADER="$TMP/repo/.claude/skills/feature/scripts/lib/bootstrap.sh"
sed -i.bak 's|^TEST_CMD=.*|TEST_CMD="true"|; s|^LINT_CMD=.*|LINT_CMD="true"|' "$CFG" && rm -f "$CFG.bak"
cd "$TMP/repo" || exit 1
git init -q && printf '.agent-work/\n.claude/\n' > .gitignore && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm baseline
mkdir -p .agent-work

K=feature-worker; REC=.agent-work/worker-delivered.json; LED=.agent-work/.session-$K.native.json
dr() { ( source "$LOADER" && "$@" ) 2> "$TMP/out.log"; }
ledger() { jq -nc --arg a "$1" --arg l "$2" '{agent_id:$a, last_accepted_label:$l}' > "$LED"; }
block() { jq -nc --arg k "$1" --arg key "$2" --arg t "$3" --arg s "$(printf '%s' "$3" | shasum -a 256 | cut -d' ' -f1)" '{kind:$k, key:$key, sha:$s, text:$t}'; }
blocks() { jq -sc . <<< "$*"; }
EMPTY='{"base":null,"omit":[],"changed":[],"withdrawn":[],"extras":null}'
plan_is_empty() { [ "$(jq -cS . <<< "$1")" = "$(jq -cS . <<< "$EMPTY")" ]; }

B_CORE="$(block CORE_RULES core_rules.md 'core rule one')"
B_CONV="$(block CONVENTIONS conventions.md $'conv line 1\nconv line 2')"
B_SKILL="$(block WORKER_SKILL skill-a 'skill a text')"
ALL="$(blocks "$B_CORE" "$B_CONV" "$B_SKILL")"

# ---- D1 기록 없음 → 빈 계획, 발행·수용 ----
ledger agent-1 ""
p="$(dr delivery_record_plan "$REC" "$K" 1 "$ALL")" || fail "D1: plan 실패"
plan_is_empty "$p" || fail "D1: 기록이 없는데 계획이 비어 있지 않음: $p"
dr delivery_record_issue "$REC" call-1 "$K" "$p" "$ALL" || fail "D1: issue 실패"
jq -e '.version == 3 and .bases["call-1"] == null and .calls["call-1"].session_key == "feature-worker"
  and (.calls["call-1"].blocks | map(.kind)) == ["CORE_RULES","CONVENTIONS","WORKER_SKILL"] and (.calls["call-1"].blocks[0] | has("text") | not)
  and .sessions == {}' "$REC" >/dev/null || fail "D1: 발행 기록이 다름: $(cat "$REC")"
for b in "$B_CORE" "$B_CONV" "$B_SKILL"; do
  s="$(jq -r .sha <<< "$b")"; c=".agent-work/delivered/${s:0:12}.txt"
  [ -f "$c" ] && [ "$(shasum -a 256 < "$c" | cut -d' ' -f1)" = "$s" ] || fail "D1: 사본이 없거나 sha 가 다름: $c"
done
ledger agent-1 call-1
dr delivery_record_accept "$REC" "$K" call-1 false 1 '{"context_sha":"abc"}' || fail "D1: accept 실패"
jq -e '.sessions["feature-worker"] | .session_id == "native:agent-1" and .call == "call-1" and .compaction == "false" and .runtime_id == ""
  and .generation == "1" and (.blocks | length) == 3 and .extras.context_sha == "abc"' "$REC" >/dev/null || fail "D1: 수용 기록이 다름: $(jq -c .sessions "$REC")"
pass "D1. 기록 없음 → 빈 계획 / 발행은 calls·bases·사본 / 수용은 세션 ID·호출·압축·런타임·generation·블록"

# ---- D2 같은 세션 → 생략 + 안내 ----
p="$(dr delivery_record_plan "$REC" "$K" 1 "$ALL")" || fail "D2: plan 실패"
jq -e '.base == "call-1" and (.omit | map(.kind)) == ["CORE_RULES","CONVENTIONS","WORKER_SKILL"] and .changed == [] and .withdrawn == [] and .extras.context_sha == "abc"' <<< "$p" >/dev/null \
  || fail "D2: 같은 세션인데 생략되지 않거나 extras 가 없음: $p"
n="$(dr delivery_blocks_notice "$p" "$ALL")" || fail "D2: notice 실패"
s="$(jq -r .sha <<< "$B_CONV")"
grep -qxF '[BLOCKS ALREADY DELIVERED IN THIS SESSION — same content fingerprint, so not resent. If you do not remember them or are unsure, read the copy before acting]' <<< "$n" \
  && grep -qxF -- "- CONVENTIONS conventions.md (sha ${s:0:12}): .agent-work/delivered/${s:0:12}.txt" <<< "$n" \
  || fail "D2: 생략 안내가 다름: $n"
pass "D2. 같은 세션·마지막 수용 호출·압축 없음 → 생략, 안내에 kind·key·sha·사본 경로"

# ---- D3 changed·withdrawn ----
B_CONV2="$(block CONVENTIONS conventions.md 'conv changed')"
NOW="$(blocks "$B_CORE" "$B_CONV2")"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")" || fail "D3: plan 실패"
jq -e '.base == "call-1" and (.omit | map(.kind)) == ["CORE_RULES"] and (.changed | map(.kind)) == ["CONVENTIONS"]
  and .withdrawn == [{"kind":"WORKER_SKILL","key":"skill-a"}]' <<< "$p" >/dev/null || fail "D3: changed·withdrawn 이 다름: $p"
n="$(dr delivery_blocks_notice "$p" "$NOW")"
grep -qxF '[WITHDRAWN — WORKER_SKILL skill-a delivered earlier in this session no longer applies]' <<< "$n" || fail "D3: 철회 안내가 없음: $n"
dr delivery_record_issue "$REC" call-2 "$K" "$p" "$NOW" || fail "D3: issue 실패"
jq -e '.bases["call-2"] == "call-1" and (.calls["call-2"].blocks | map(.kind)) == ["CONVENTIONS"] and .calls["call-2"].withdrawn == [{"kind":"WORKER_SKILL","key":"skill-a"}]' "$REC" >/dev/null \
  || fail "D3: 발행 기록이 다름: $(jq -c '.calls["call-2"]' "$REC")"
ledger agent-1 call-2
dr delivery_record_accept "$REC" "$K" call-2 false 1 || fail "D3: accept 실패"
jq -e --arg s "$(jq -r .sha <<< "$B_CONV2")" '.sessions["feature-worker"] | .call == "call-2" and (.blocks | map(.kind)) == ["CORE_RULES","CONVENTIONS"] and .blocks[1].sha == $s' "$REC" >/dev/null \
  || fail "D3: 수용 뒤 항목이 새 상태가 아님: $(jq -c .sessions "$REC")"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"
jq -e '(.omit | length) == 2 and .changed == [] and .withdrawn == []' <<< "$p" >/dev/null || fail "D3: 수용 뒤 같은 내용을 다시 보냄: $p"
pass "D3. sha 다름 → changed, 사라진 key → withdrawn / 수용 뒤 다음 호출은 생략"

# ---- D4 재사용 조건 불충족 → 빈 계획 ----
cp "$REC" "$TMP/good.json"
mut() { jq "$1" "$TMP/good.json" > "$REC"; }
expect_empty() { # 사례 [generation]
  local p; p="$(dr delivery_record_plan "$REC" "$K" "${2-1}" "$NOW")" || fail "D4/$1: plan 실패"
  plan_is_empty "$p" || fail "D4/$1: 빈 계획이 아님: $p"
}
mut '.version = 2'; expect_empty version-2
printf '{"version":3, broken' > "$REC"; expect_empty corrupt
mut '.sessions["feature-worker"].session_id = "native:agent-other"'; expect_empty other-session
mut '.sessions["feature-worker"].call = "call-1"'; expect_empty stale-call
mut '.sessions["feature-worker"].compaction = "true"'; expect_empty compaction-true
mut '.sessions["feature-worker"].compaction = "unknown"'; expect_empty compaction-unknown
mut '.sessions["feature-worker"].runtime_id = "v-other"'; expect_empty other-runtime
cp "$TMP/good.json" "$REC"; expect_empty other-generation 2
rm -f "$REC"; expect_empty missing
cp "$TMP/good.json" "$REC"; ledger agent-1 call-9; expect_empty ledger-ahead
ledger agent-1 call-2
p="$(dr delivery_record_plan "$REC" "$K" "" "$NOW")"; jq -e '(.omit | length) == 2' <<< "$p" >/dev/null || fail "D4: generation 인자 없음(리뷰어)이 생략하지 않음: $p"
pass "D4. 버전 2·손상·없음·다른 세션·다른 call·압축 true/unknown·다른 런타임·다른 generation → 빈 계획"

# ---- D5 지운 사본·바뀐 사본 ----
cp "$TMP/good.json" "$REC"
s="$(jq -r .sha <<< "$B_CORE")"; c=".agent-work/delivered/${s:0:12}.txt"
rm -f "$c"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"
jq -e '.base == "call-2" and (.omit | map(.kind)) == ["CONVENTIONS"] and .changed == []' <<< "$p" >/dev/null || fail "D5: 사본이 없는 블록을 생략함: $p"
dr delivery_record_issue "$REC" call-3 "$K" "$p" "$NOW" || fail "D5: issue 실패"
[ -f "$c" ] && [ "$(shasum -a 256 < "$c" | cut -d' ' -f1)" = "$s" ] || fail "D5: 전문으로 다시 실은 블록의 사본을 복원하지 않음"
jq -e '(.calls["call-3"].blocks | map(.kind)) == ["CORE_RULES"]' "$REC" >/dev/null || fail "D5: 전문으로 실은 블록이 calls 에 없음"
ledger agent-1 call-3
dr delivery_record_accept "$REC" "$K" call-3 false 1 || fail "D5: accept 실패"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"
jq -e '.base == "call-3" and (.omit | map(.kind)) == ["CORE_RULES","CONVENTIONS"]' <<< "$p" >/dev/null || fail "D5: 사본 복원 뒤 다음 호출이 다시 생략하지 않음: $p"
cp "$TMP/good.json" "$REC"; ledger agent-1 call-2
printf 'tampered' > "$c"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"
jq -e '(.omit | map(.kind)) == ["CONVENTIONS"]' <<< "$p" >/dev/null || fail "D5: 바뀐 사본의 블록을 생략함: $p"
pass "D5. 지운·바뀐 사본 → 전문, 전문으로 다시 실으면 사본 복원 → 다음 호출은 생략"

# ---- D6 수용 시 압축 불명·calls 에 없는 label ----
cp "$TMP/good.json" "$REC"; ledger agent-1 call-2
dr delivery_record_issue "$REC" call-4 "$K" "$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")" "$NOW" || fail "D6: issue 실패"
ledger agent-1 call-4
dr delivery_record_accept "$REC" "$K" call-4 unknown 1 || fail "D6: accept 실패"
jq -e '.sessions["feature-worker"] | .call == "call-4" and .compaction == "unknown" and .blocks == []' "$REC" >/dev/null || fail "D6: 압축 불명인데 블록이 남음: $(jq -c .sessions "$REC")"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"; plan_is_empty "$p" || fail "D6: 압축 불명 뒤 계획이 비어 있지 않음: $p"
before="$(cat "$REC")"
dr delivery_record_accept "$REC" "$K" call-none false 1 || fail "D6: 없는 label 의 accept 가 실패"
[ "$(cat "$REC")" = "$before" ] || fail "D6: calls 에 없는 label 의 수용이 기록을 바꿈"
pass "D6. 수용 시 압축 unknown → blocks [] / 발행되지 않은 호출의 수용 → 기록 그대로"

# ---- D7 자료형이 틀린 기록 → 빈 계획, 발행은 새 기록 ----
for bad in '.sessions["feature-worker"].blocks = [1]' '.calls = []' '.sessions = []' '.bases = []' '.calls["call-2"].blocks = "x"' '.calls["call-2"].withdrawn = [2]' '.sessions["feature-worker"] = 3' \
           'del(.calls["call-2"].blocks)' 'del(.calls["call-2"].withdrawn)' 'del(.sessions["feature-worker"].blocks)'; do
  mut "$bad"
  p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")" || fail "D7/$bad: plan 이 실패(전문 전달로 복구해야 함)"
  plan_is_empty "$p" || fail "D7/$bad: 빈 계획이 아님: $p"
  dr delivery_record_issue "$REC" call-7 "$K" "$p" "$NOW" || fail "D7/$bad: issue 가 실패"
  jq -e '.version == 3 and (.calls | keys) == ["call-7"] and .bases["call-7"] == null and .sessions == {}' "$REC" >/dev/null \
    || fail "D7/$bad: 틀린 기록을 버리고 새로 쓰지 않음: $(jq -c . "$REC")"
  dr delivery_record_accept "$REC" "$K" call-7 false 1 || fail "D7/$bad: accept 가 실패"
done
# 발행 뒤 기록이 손상돼도 수용은 0 — 손상 기록은 그대로 두고 다음 계획은 전문
cp "$TMP/good.json" "$REC"; ledger agent-1 call-2
dr delivery_record_issue "$REC" call-7 "$K" "$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")" "$NOW" || fail "D7: issue 실패"
jq 'del(.calls["call-7"].blocks)' "$REC" > "$REC.x" && mv "$REC.x" "$REC"
ledger agent-1 call-7
dr delivery_record_accept "$REC" "$K" call-7 false 1 || fail "D7: blocks 가 없는 발행 기록에서 accept 가 실패(세션 수용을 끊음)"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"; plan_is_empty "$p" || fail "D7: 손상 기록 수용 뒤 계획이 비어 있지 않음: $p"
pass "D7. 자료형이 틀리거나 필드가 없는 기록 → 빈 계획, 발행은 새 기록, 수용까지 오류 없음"

# ---- D9 unit·발행 횟수 ----
cp "$TMP/good.json" "$REC"; ledger agent-1 call-2; p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")"
for args in "call-8 05-five" "call-9 06-six" "call-8 05-five" "call-2 "; do
  dr delivery_record_issue "$REC" "${args%% *}" "$K" "$p" "$NOW" "${args#* }" || fail "D9: issue 실패($args)"
done
jq -e '(.calls | keys_unsorted | .[-3:]) == ["call-9","call-8","call-2"] and .calls["call-8"].issued == 2 and .calls["call-8"].unit == "05-five" and .calls["call-9"].issued == 1
  and (.calls["call-2"] | has("unit") | not) and .calls["call-2"].issued == (($g[0].calls["call-2"].issued // 1) + 1)' --slurpfile g "$TMP/good.json" "$REC" >/dev/null || fail "D9: unit·발행 횟수·발행 순서가 다름: $(jq -c '.calls | map_values(del(.blocks))' "$REC")"
pass "D9. 호출 기록은 unit 과 발행 횟수를 남기고 같은 label 을 다시 발행하면 마지막 순서로 옮긴다"

# ---- D8 큰 누적 기록 ----
dr delivery_copy_put "$(jq -r .text <<< "$B_CORE")" > /dev/null || fail "D8: 사본 준비 실패"   # D5 가 바꾼 사본을 되돌린다
Z64="$(printf '0%.0s' $(seq 1 64))"
jq --arg z "$Z64" '.calls += ([range(0; 12000)] | map({key: "old-\(.)", value: {session_key: "feature-worker", blocks: [{kind: "CORE_RULES", key: "core_rules.md", sha: $z}], withdrawn: []}}) | from_entries)' \
  "$TMP/good.json" > "$REC"
[ "$(wc -c < "$REC")" -gt 1100000 ] || fail "D8: 시험 기록이 인자 한도보다 작음: $(wc -c < "$REC") bytes"
ledger agent-1 call-2
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW")" || fail "D8: 큰 기록에서 plan 실패"
jq -e '.base == "call-2" and (.omit | length) == 2' <<< "$p" >/dev/null || fail "D8: 큰 기록에서 계획이 다름: $p"
dr delivery_record_issue "$REC" call-8 "$K" "$p" "$NOW" || fail "D8: 큰 기록에서 issue 실패: $(tail -3 "$TMP/out.log")"
jq -e '(.calls | length) == 12003 and .bases["call-8"] == "call-2"' "$REC" >/dev/null || fail "D8: 큰 기록의 발행 결과가 다름"
ledger agent-1 call-8
dr delivery_record_accept "$REC" "$K" call-8 false 1 || fail "D8: 큰 기록에서 accept 실패"
jq -e '.sessions["feature-worker"].call == "call-8"' "$REC" >/dev/null || fail "D8: 큰 기록의 수용 결과가 다름"
# 누적 sessions.blocks: 세션 항목의 블록이 인자 한도보다 커도 발행이 사본을 쓰고 실패를 숨기지 않는다
jq --arg z "$Z64" '.sessions["feature-worker"].blocks += ([range(0; 2000)] | map({kind: "REFERENCE", key: "src/f\(.).txt:L1-L80", sha: $z}))' \
  "$TMP/good.json" > "$REC"
[ "$(jq -c '.sessions["feature-worker"].blocks' "$REC" | wc -c)" -gt 140000 ] || fail "D8: 시험 세션 블록이 인자 한도보다 작음"
ledger agent-1 call-2
B_NEW="$(block WORKER_SKILL skill-b 'skill b text')"; NOW2="$(blocks "$B_CORE" "$B_CONV2" "$B_NEW")"
p="$(dr delivery_record_plan "$REC" "$K" 1 "$NOW2")" || fail "D8: 큰 세션 블록에서 plan 실패"
p="$(jq -c '.withdrawn |= map(select(.kind != "REFERENCE"))' <<< "$p")"   # 워커처럼 참조 블록은 철회하지 않는다 — 누적 항목이 수용 뒤에도 남는다
dr delivery_record_issue "$REC" call-9 "$K" "$p" "$NOW2" || fail "D8: 큰 세션 블록에서 issue 실패: $(tail -3 "$TMP/out.log")"
s="$(jq -r .sha <<< "$B_NEW")"; [ -f ".agent-work/delivered/${s:0:12}.txt" ] || fail "D8: 큰 세션 블록에서 새 블록의 사본이 없음"
ledger agent-1 call-9
dr delivery_record_accept "$REC" "$K" call-9 false 1 || fail "D8: 큰 세션 블록에서 accept 실패"
jq -e '.sessions["feature-worker"].call == "call-9" and (.sessions["feature-worker"].blocks | length) > 2000' "$REC" >/dev/null || fail "D8: 큰 세션 블록의 수용 결과가 다름: $(jq -c '.sessions["feature-worker"] | del(.blocks) + {n: (.blocks | length)}' "$REC")"
pass "D8. 단일 인자 한도보다 큰 누적 기록(calls·sessions.blocks)에서도 계획·발행·수용 실행"
