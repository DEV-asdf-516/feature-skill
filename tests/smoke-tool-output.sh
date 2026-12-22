#!/usr/bin/env bash
# =============================================================
# 스모크: 러너 Bash 출력의 모델 표현(scripts/hooks/tool-output.sh, PostToolUse matcher Bash)
# 모델·Claude Code·네트워크 호출 없음 — PostToolUse 훅 입력 fixture 와 scripts/native-envelope.sh result 로 만든 실제 결과 블록.
# 파일 경로: tests/smoke-tool-output.sh
# 사용법: bash tests/run-smokes.sh smoke-tool-output
#
#   T1(C10). 유효한 foreground 러너 호출(stdout 한도 초과·실패한 verify·stderr 한도 초과) → 결과 블록·필수 줄 원문·sha 가 맞는 원문 경로로 교체, 원장 행(크기·동작·사유)
#   T2(C10). interrupted·background·이미지·블록 없음·블록 둘 → 무출력(원출력 유지)·passthrough 행
#   T3(C11). Agent·SendMessage·다른 Bash 명령(러너를 실행하지 않고 이름만 든 명령 포함) → 무출력·기록 없음, 원문 디렉터리 쓰기 불가·심볼릭 링크·기존 파일 → 무출력 + 진단 행(대상 파일 불변), FEATURE_TOOL_OUTPUT_COMPACT=0 → 무출력·무기록,
#       실행 증거 없음(false && 러너·true || 러너·옛 last-result.json·duration_ms 없음·블록 불일치) → 원출력 + EXECUTION_NOT_PROVEN 행
#   T4. git status; 러너·러너 || echo·러너; ls·cd - && 러너 → 원출력 + MIXED_COMMAND, cd·export·set 옵션·러너 | tail 은 교체, 한도 넘는 stderr 의 [WARN]·[STOP] 원문 보존, 블록뿐인 짧은 출력 → NOT_SMALLER
# 실제 Claude Code 의 updatedToolOutput 적용·도구 응답 모양은 이 fixture 로 증명하지 않는다(훅 입력·출력 계약까지만 본다).
# =============================================================
set -u
unset FEATURE_TOOL_OUTPUT_COMPACT FEATURE_TOOL_OUTPUT_MAX_BYTES WORK_DIR FEATURE_ROLE_CHILD
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$PROJECT_SRC/.claude/skills/feature/scripts/hooks/tool-output.sh"
ENVELOPE="$PROJECT_SRC/.claude/skills/feature/scripts/native-envelope.sh"
TMP="${TMPDIR:-/tmp}/feature-smoke-tool-output-$$"
mkdir -p "$TMP"; TMP="$(cd "$TMP" && pwd -P)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
[ -x "$HOOK" ] || fail "tool-output.sh 가 실행 파일이 아님(settings.json 이 command 로 직접 실행한다)"

ORIGIN="$TMP/origin"; WT="$TMP/wt"; WD="$WT/.agent-work"; LEDGER="$WD/tool-output.jsonl"; OLEDGER="$ORIGIN/.agent-work/tool-output.jsonl"
mkdir -p "$ORIGIN/.agent-work" "$WD"
sha_file() { shasum -a 256 < "$1" | cut -c1-64; }
result_block() { # exit status reason detail — RB_AGE(초, 기본 0)만큼 전에 끝난 러너의 last-result.json 을 쓴다(finished_at 은 러너가 내용에 적는 값)
  jq -n --argjson age "${RB_AGE:-0}" --arg sess "${RB_SESS:-}" --argjson rc "$1" --arg s "$2" --arg r "$3" --arg d "$4" --arg wt "$WT" --arg live "$WD/live.log" \
    --arg ref "[SKILL REFERENCE] $2($3) — 다음 행동 전에 반드시 읽는다: /x/references/exit-states-resume.md:L1-L9 || [CONVENTIONS] 설계·구현 문서를 쓰기 전에 읽는다: $WT/conventions.md" \
    '{version: 1, finished_at: (now - $age), session_id: (if $sess == "" then "sess-1" else $sess end), exit_code: $rc, status: $s, reason: $r, detail: $d, worktree: $wt, live_log: $live, skill_reference: [$ref], dispatch: null, dispatch_warning: false}' \
    > "$WD/last-result.json"
  jq -n --argjson age "${RB_STATE_AGE:-${RB_AGE:-0}}" '{version: 1, stage: "x", status: "DONE", updated_at: ((now - $age) | strflocaltime("%Y-%m-%d %H:%M:%S")), history: []}' > "$WD/run-state.json"   # 러너가 호출 중에 쓰는 last-result.json(실행 증거) — 가장 최근에 만든 블록과 같다
  bash "$ENVELOPE" result "$WD/last-result.json"
}
noise() { awk -v n="$1" 'BEGIN { for (i = 0; i < n; i++) printf "[2026-01-01 00:00:00] [feature-run] 진행 로그 줄 %d — SECRET-LOG-BODY\n", i }'; }
payload() { # tool_use_id stdout stderr [extra-jq]
  jq -n --arg tu "$1" --arg o "$2" --arg e "$3" '{session_id: "sess-1", hook_event_name: "PostToolUse", tool_name: "Bash", tool_use_id: $tu, duration_ms: 60000,
    tool_input: {command: "bash .claude/skills/feature/scripts/feature-run.sh --feature fx", description: "run"},
    tool_response: {stdout: $o, stderr: $e, interrupted: false, isImage: false}}' | jq "${4:-.}"
}
# 한 러너 실행(finished_at)은 처음 판정한 호출에만 묶인다 — 같은 VALID 로 여러 tool_use_id 를 시험하려고 hook 은 호출 전에 이전 묶음 파일 이름을 바꿔 둔다(hook_keep 은 그대로 둔다).
fresh_claims() { local f; for f in "$WD"/tool-output/run-*.claim; do [ -e "$f" ] && mv "$f" "$f.used.$RANDOM$RANDOM"; done; return 0; }
hook_keep() { CLAUDE_PROJECT_DIR="$ORIGIN" "$HOOK"; }
hook() { fresh_claims; hook_keep; }
row_of() { jq -c --arg t "$1" 'select(.tool_use_id == $t)' "$2" 2>/dev/null | tail -1; }

# ================= T1(C10). 유효한 foreground 러너 호출 → 교체 =================
STDOUT_OK="$(noise 200)
[2026-01-01 00:00:01] [feature-run] [WARN] 비용(usage_summary): 집계 경고 줄
[SKILL REFERENCE] NEED_USER(UNIT_UNDECIDED) — 다음 행동 전에 반드시 읽는다: /x/references/exit-states-resume.md:L1-L9
$(noise 20)
$(result_block 2 NEED_USER UNIT_UNDECIDED "질문: A 와 B 중 무엇? 선택지: A / B")"
[ "$(printf '%s' "$STDOUT_OK" | wc -c)" -gt 4000 ] || fail "T1: 픽스처 stdout 이 한도를 넘지 않음"
out="$(payload tu_ok "$STDOUT_OK" "" | hook)" || fail "T1: 훅이 실패함"
[ -n "$out" ] || fail "T1: 유효한 러너 출력이 교체되지 않음"
new="$(jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<< "$out")"
jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and .hookSpecificOutput.updatedToolOutput.stderr == "" and .hookSpecificOutput.updatedToolOutput.interrupted == false
  and .hookSpecificOutput.updatedToolOutput.isImage == false and (has("decision") | not)' <<< "$out" >/dev/null || fail "T1: updatedToolOutput 모양이 원래 Bash 응답 모양이 아님: $out"
block="$(result_block 2 NEED_USER UNIT_UNDECIDED "질문: A 와 B 중 무엇? 선택지: A / B")"
grep -qF -- "$block" <<< "$new" || fail "T1: 결과 블록이 원문 그대로 실리지 않음: $new"
grep -qxF "[2026-01-01 00:00:01] [feature-run] [WARN] 비용(usage_summary): 집계 경고 줄" <<< "$new" \
  && grep -qxF "[SKILL REFERENCE] NEED_USER(UNIT_UNDECIDED) — 다음 행동 전에 반드시 읽는다: /x/references/exit-states-resume.md:L1-L9" <<< "$new" \
  && grep -qF "선택지: A / B" <<< "$new" || fail "T1: 필수 줄([WARN]·[SKILL REFERENCE]·질문 선택지)이 원문 그대로 없음: $new"
! grep -q "SECRET-LOG-BODY" <<< "$new" || fail "T1: 진행 로그가 그대로 남음"
raw="$WD/tool-output/tu_ok.txt"
[ -f "$raw" ] && [ "$(cat "$raw")" = "$STDOUT_OK" ] || fail "T1: 원문 파일이 stdout 전체가 아님"
grep -qF "[원문] $raw ($(wc -c < "$raw" | tr -d ' ') bytes, sha256 $(sha_file "$raw"))" <<< "$new" || fail "T1: 원문 경로·크기·sha256 줄이 파일과 맞지 않음: $(tail -1 <<< "$new")"
row="$(row_of tu_ok "$LEDGER")"
jq -e --argjson ob "$(printf '%s' "$STDOUT_OK" | wc -c)" --arg sha "$(sha_file "$raw")" --arg raw "$raw" \
  '.action == "replaced" and .reason == "ALL_CONDITIONS_MET" and .original_bytes == $ob and .delivered_bytes < .original_bytes and .raw_sha256 == $sha and .raw_path == $raw
   and .approx_tokens.approximate == true and .command_class == "feature-run" and .session_id == "sess-1"' <<< "$row" >/dev/null || fail "T1: 원장 행이 맞지 않음: $row"
! grep -q "SECRET-LOG-BODY\|선택지" "$LEDGER" || fail "T1: 원장에 출력 본문이 실림"

# 실패한 verify(ENV_ERROR 블록 + [FAIL]·[ERROR] 진단) — 진단 줄을 잃지 않고 교체
STDOUT_FAIL="$(noise 50)
[FAIL] TEST_CMD 실패: 3 tests failed (tests/a_test.sh:12)
[ERROR] lint: src/x.sh:4 unused variable
$(result_block 1 ENV_ERROR ENV_ERROR "verify 실패 — 로그 .agent-work/verify.log")"
out="$(payload tu_fail "$STDOUT_FAIL" "" | hook)"
new="$(jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<< "$out" 2>/dev/null)"
grep -qxF "[FAIL] TEST_CMD 실패: 3 tests failed (tests/a_test.sh:12)" <<< "$new" && grep -qxF "[ERROR] lint: src/x.sh:4 unused variable" <<< "$new" \
  && grep -qF "[FEATURE-RESULT v1] exit=1 status=ENV_ERROR reason=ENV_ERROR" <<< "$new" && grep -qF "verify 실패 — 로그 .agent-work/verify.log" <<< "$new" \
  || fail "T1: 실패한 verify 의 종료 코드·진단 줄이 보존되지 않음: $new"

# stderr 한도 초과 → stderr 는 저장 경로 한 줄, 원문 파일에 stderr 도 있음
BIG_ERR="$(awk 'BEGIN { for (i = 0; i < 300; i++) print "stderr line " i }')"
out="$(payload tu_err "$(result_block 0 DONE "" "")" "$BIG_ERR" | FEATURE_TOOL_OUTPUT_MAX_BYTES=1000 hook)"
err="$(jq -r '.hookSpecificOutput.updatedToolOutput.stderr' <<< "$out" 2>/dev/null)"
grep -qF "FEATURE_TOOL_OUTPUT_MAX_BYTES(1000) 초과, 원문: $WD/tool-output/tu_err.txt" <<< "$err" && grep -qF "stderr line 299" "$WD/tool-output/tu_err.txt" \
  || fail "T1: 한도를 넘는 stderr 가 저장 경로로 바뀌지 않음: $err"
out="$(payload tu_err2 "$(noise 20)
$(result_block 0 DONE "" "")" "small warning" | hook)"
[ "$(jq -r '.hookSpecificOutput.updatedToolOutput.stderr' <<< "$out")" = "small warning" ] || fail "T1: 한도 안의 stderr 가 그대로 남지 않음"
pass "T1(C10). 유효한 foreground 러너 출력 → 결과 블록·필수 줄 원문·검증된 원문 경로로 교체, 실패 진단 보존, stderr 한도, 원장 크기·동작·사유(본문 없음)"

# ================= T2(C10). 안전하지 않은 모양 → 무출력 =================
# 결과 블록을 읽기 전에 거른 호출은 블록의 worktree 를 쓰지 않는다 — 행은 프로젝트(CLAUDE_PROJECT_DIR)의 WORK_DIR 에 남는다
VALID="$(result_block 0 DONE "" "")"
VALID_BIG="$(noise 40)
$VALID"   # 교체되려면 바꾼 표현(블록 + 원문 경로 줄)이 원문보다 작아야 한다 — 진행 로그가 붙은 실제 러너 출력 모양
expect_pass() { # name tool_use_id reason payload-json
  local o; o="$(printf '%s' "$4" | hook)"
  [ -z "$o" ] || fail "T2: $1 인데 출력을 바꿈: $o"
  jq -e --arg r "$3" '.action == "passthrough" and .reason == $r and .raw_path == null' <<< "$(row_of "$2" "$5")" >/dev/null \
    || fail "T2: $1 의 passthrough 행(사유 $3)이 없음: $(row_of "$2" "$5")"
  [ ! -e "$WD/tool-output/$2.txt" ] || fail "T2: $1 인데 원문 파일을 씀"
}
expect_pass interrupted tu_int INTERRUPTED "$(payload tu_int "$VALID" "" '.tool_response.interrupted = true')" "$OLEDGER"
expect_pass background tu_bg BACKGROUND "$(payload tu_bg "$VALID" "" '.tool_input.run_in_background = true')" "$OLEDGER"
expect_pass background-task tu_bg2 BACKGROUND "$(payload tu_bg2 "$VALID" "" '.tool_response = {backgroundTaskId: "b1", stdout: "", stderr: "", interrupted: false, isImage: false}')" "$OLEDGER"
expect_pass image tu_img IMAGE "$(payload tu_img "$VALID" "" '.tool_response.isImage = true')" "$OLEDGER"
expect_pass not-bash-shape tu_shape NOT_BASH_SHAPE "$(payload tu_shape "$VALID" "" '.tool_response = [{type: "text", text: "x"}]')" "$OLEDGER"
expect_pass no-block tu_none NO_RESULT_BLOCK "$(payload tu_none "$(noise 300)" "")" "$OLEDGER"
expect_pass two-blocks tu_two MULTIPLE_RESULT_BLOCKS "$(payload tu_two "$VALID
$VALID" "")" "$OLEDGER"
pass "T2(C10). interrupted·background·이미지·Bash 모양 아님·블록 없음·블록 둘 → 원출력 유지(무출력)·passthrough 사유 행"

# ================= T3(C11). 다른 도구·명령은 건드리지 않음, 저장·검증 실패는 원출력 + 진단 =================
snap() { find "$TMP" -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(sha_file "$f")" "$f"; done; }
s0="$(snap)"
for tool in Agent SendMessage; do
  o="$(jq -n --arg t "$tool" --arg v "$VALID" '{session_id: "sess-1", hook_event_name: "PostToolUse", tool_name: $t, tool_use_id: "tu_native",
    tool_input: {prompt: "FEATURE-NATIVE-DISPATCH /x/requests/native-1.json", command: "feature-run.sh"}, tool_response: {stdout: $v, stderr: "", interrupted: false, isImage: false}}' | hook)"
  [ -z "$o" ] || fail "T3: $tool 응답을 바꿈: $o"
done
o="$(jq -n --arg v "$VALID" '{session_id: "sess-1", tool_name: "Bash", tool_use_id: "tu_ls", tool_input: {command: "ls -la"}, tool_response: {stdout: $v, stderr: "", interrupted: false, isImage: false}}' | hook)"
[ -z "$o" ] || fail "T3: 러너가 아닌 Bash 명령의 출력을 바꿈"
o="$(payload tu_off "$VALID" "" | FEATURE_TOOL_OUTPUT_COMPACT=0 hook)"
[ -z "$o" ] || fail "T3: FEATURE_TOOL_OUTPUT_COMPACT=0 인데 출력을 바꿈"
[ "$s0" = "$(snap)" ] || fail "T3: Agent·SendMessage·다른 명령·끈 상태의 호출이 파일을 쓰거나 바꿈(native 캡처·dispatch 기록 포함)"

# 명령 문자열에 feature-run.sh 가 들어 있을 뿐 실행하지 않는 Bash(echo·grep·cat·주석)는 결과 블록이 있어도 건드리지 않는다 — 원문 파일·원장 행 없음
for cmd in 'echo feature-run.sh' 'grep -n feature-run.sh /var/log/x' '# feature-run.sh' 'cat .claude/skills/feature/scripts/feature-run.sh | head' \
  "printf '%s' 'x; bash feature-run.sh'" 'echo "a && bash .claude/skills/feature/scripts/feature-run.sh --feature fx"' 'echo hi # bash feature-run.sh' \
  $'cat <<EOF\n[FEATURE-RESULT v1]\nbash feature-run.sh --feature fx\nEOF' $'if false; then\n  bash feature-run.sh --feature fx\nfi' \
  $'f() {\n  bash feature-run.sh --feature fx\n}\nf' 'echo $(bash feature-run.sh --feature fx)'; do
  o="$(payload tu_text "$VALID" "" | jq --arg c "$cmd" '.tool_input.command = $c' | hook)"
  [ -z "$o" ] || fail "T3: 러너를 실행하지 않는 명령($cmd)의 출력을 바꿈: $o"
done
[ ! -e "$WD/tool-output/tu_text.txt" ] && [ -z "$(row_of tu_text "$LEDGER")" ] || fail "T3: 러너를 실행하지 않는 명령이 원문 파일·원장 행을 만듦"
o="$(payload tu_chain "$VALID_BIG" "" | jq '.tool_input.command = "cd /x && FOO=1 bash .claude/skills/feature/scripts/feature-run.sh --feature fx"' | hook)"
[ -n "$o" ] || fail "T3: 실제 러너 실행(cd && VAR=값 bash feature-run.sh)이 교체되지 않음"
o="$(payload tu_quoted "$VALID_BIG" "" | jq '.tool_input.command = "FOO=\"a b\" bash \"/p q/.claude/skills/feature/scripts/feature-run.sh\" --feature fx 2>&1 | tail -5"' | hook)"
[ -n "$o" ] || fail "T3: 따옴표가 있는 실제 러너 실행(VAR=\"a b\" bash \"경로 공백/feature-run.sh\")이 교체되지 않음"
o="$(payload tu_physical "$VALID_BIG" "" | jq '.tool_input.command = "cd /proj && bash /u/.local/share/feature-skill/versions/0123456789abcdef0123456789abcdef01234567-darwin-aarch64/scripts/feature-run.sh --feature fx"' | hook)"
[ -n "$o" ] || fail "T3: 공용 버전의 물리 경로로 실행한 러너가 교체되지 않음"

# 실행 증거 없음 — 건너뛴 명령 구간(false && …, true || …)·옛 로그의 블록·duration_ms 없음·last-result.json 불일치는 블록이 있어도 원출력 유지 + 진단 행
expect_unproven() { # name tool_use_id payload-json
  local o; o="$(printf '%s' "$3" | hook)"
  [ -z "$o" ] || fail "T3: $1 인데 출력을 바꿈: $o"
  jq -e '.action == "passthrough" and .reason == "EXECUTION_NOT_PROVEN" and .raw_path == null' <<< "$(row_of "$2" "$LEDGER")" >/dev/null \
    || fail "T3: $1 의 EXECUTION_NOT_PROVEN 행이 없음: $(row_of "$2" "$LEDGER")"
  [ ! -e "$WD/tool-output/$2.txt" ] || fail "T3: $1 인데 원문 파일을 씀"
}
RB_AGE=999999 result_block 0 DONE "" "" >/dev/null   # 이 호출 이전에 끝난 옛 러너 실행의 last-result.json
expect_unproven "false && 러너; cat 옛로그" tu_sc1 "$(payload tu_sc1 "$VALID" "" | jq '.tool_input.command = "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fx; cat prior-run.log"')"
expect_unproven "true || 러너" tu_sc2 "$(payload tu_sc2 "$VALID" "" | jq '.tool_input.command = "true || bash .claude/skills/feature/scripts/feature-run.sh --feature fx"')"
expect_unproven "옛 last-result.json 의 러너 실행" tu_old "$(payload tu_old "$VALID" "")"
# 호출 시작 직전에 끝난 러너의 결과(같은 블록)도 이 호출이 만든 것이 아니다 — 호출 시간(duration_ms)보다 이전에 쓰인 last-result.json 은 여유 없이 거른다
result_block 0 DONE "" "" >/dev/null; sleep 1
expect_unproven "호출 시작 이전에 쓰인 같은 블록의 last-result.json" tu_recent "$(payload tu_recent "$VALID" "" '.duration_ms = 100' | jq '.tool_input.command = "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fx; bash native-envelope.sh result .agent-work/last-result.json"')"
# 건너뛴 러너 + 옛 last-result.json 을 touch 로 새로 고치기 — mtime 은 새롭지만 러너가 내용에 적은 finished_at 은 옛 값이라 실행 증거가 아니다
RB_AGE=999999 result_block 0 DONE "" "" >/dev/null; touch "$WD/last-result.json"
expect_unproven "건너뛴 러너 + 새로 고친 옛 last-result.json" tu_touched "$(payload tu_touched "$VALID" "" | jq '.tool_input.command = "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fx; touch .agent-work/last-result.json; bash native-envelope.sh result .agent-work/last-result.json"')"
# 옛 last-result.json 의 finished_at 만 지금으로 고쳐 쓰기 — 러너가 쓴 run-state.json 의 시각은 옛 값이라 실행 증거가 아니다
RB_AGE=999999 result_block 0 DONE "" "" >/dev/null; jq '.finished_at = now' "$WD/last-result.json" > "$WD/last-result.json.x" && mv "$WD/last-result.json.x" "$WD/last-result.json"
expect_unproven "건너뛴 러너 + finished_at 을 고쳐 쓴 옛 last-result.json" tu_rewritten "$(payload tu_rewritten "$VALID" "" | jq '.tool_input.command = "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fx; jq \".finished_at = now\" .agent-work/last-result.json | bash native-envelope.sh result /dev/stdin"')"
# 다른 세션이 같은 worktree 에서 방금 끝낸 러너의 결과(session_id 가 다름) — 이 세션이 건너뛴 러너 + 그 결과를 그려 낸 호출은 원출력 유지
RB_SESS=sess-other result_block 0 DONE "" "" >/dev/null
expect_unproven "건너뛴 러너 + 다른 세션의 방금 끝난 러너 결과" tu_othersess "$(payload tu_othersess "$VALID" "" | jq '.tool_input.command = "false && bash .claude/skills/feature/scripts/feature-run.sh --feature fx; bash native-envelope.sh result .agent-work/last-result.json"')"
result_block 0 DONE "" "" >/dev/null
expect_unproven "duration_ms 없음" tu_nodur "$(payload tu_nodur "$VALID" "" 'del(.duration_ms)')"
jq '.status = "OTHER"' "$WD/last-result.json" > "$WD/last-result.json.x" && mv "$WD/last-result.json.x" "$WD/last-result.json"
expect_unproven "last-result.json 과 다른 블록" tu_diff "$(payload tu_diff "$VALID" "")"
result_block 0 DONE "" "" >/dev/null   # 이후 케이스를 위해 VALID 와 같은 last-result.json 으로 되돌린다
o="$(payload tu_fresh "$VALID_BIG" "" | hook)"
[ -n "$o" ] || fail "T3: 이 호출 중에 쓰인 last-result.json 과 같은 블록이 교체되지 않음"
# 같은 세션의 다른 병렬 호출이 같은 러너 결과를 또 주장하면 원출력 유지 — 이미 위 호출(tu_fresh)에 묶였다
o="$(payload tu_second "$VALID_BIG" "" | hook_keep)"
[ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "EXECUTION_NOT_PROVEN"' <<< "$(row_of tu_second "$LEDGER")" >/dev/null \
  || fail "T3: 이미 다른 호출에 묶인 러너 실행을 또 교체함: $o / $(row_of tu_second "$LEDGER")"

# 원문 sha256 검증 불일치 — 저장 직후 다시 읽은 해시가 저장 전 해시와 다르면(가짜 sha256sum: 첫 호출은 실제 해시, 이후는 다른 해시) 원출력 + RAW_SHA_MISMATCH 행
FAKEBIN="$TMP/fakebin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/sha256sum" <<'FAKE'
#!/usr/bin/env bash
n="$(cat "$SHA_COUNT" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$SHA_COUNT"
if [ "$n" = 0 ]; then shasum -a 256; else cat >/dev/null; printf '%064d  -\n' 0; fi
FAKE
chmod +x "$FAKEBIN/sha256sum"
echo 0 > "$TMP/sha.count"; result_block 0 DONE "" "" >/dev/null
o="$(payload tu_shamm "$VALID_BIG" "" | PATH="$FAKEBIN:$PATH" SHA_COUNT="$TMP/sha.count" hook)"
[ "$(cat "$TMP/sha.count")" = 2 ] || fail "T3: 가짜 sha256sum 이 저장 전·후 두 번 호출되지 않음: $(cat "$TMP/sha.count") / $(row_of tu_shamm "$LEDGER")"
[ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "RAW_SHA_MISMATCH" and .tool_use_id == "tu_shamm"' <<< "$(row_of tu_shamm "$LEDGER")" >/dev/null \
  || fail "T3: 원문 sha 가 어긋났는데 교체하거나 RAW_SHA_MISMATCH 행이 없음: $o / $(row_of tu_shamm "$LEDGER")"

# 이미 있던 심볼릭 링크를 따라가지 않는다 — 대상 파일은 그대로이고 원출력이 유지되며 진단 행이 남는다
echo "VICTIM-ORIGINAL" > "$TMP/victim.txt"
ln -s "$TMP/victim.txt" "$WD/tool-output/tu_sha.txt"
o="$(payload tu_sha "$VALID_BIG" "" | hook)"
[ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "RAW_PATH_UNSAFE"' <<< "$(row_of tu_sha "$LEDGER")" >/dev/null \
  || fail "T3: 원문 경로가 심볼릭 링크인데 교체하거나 진단 행이 없음: $o / $(row_of tu_sha "$LEDGER")"
[ "$(cat "$TMP/victim.txt")" = "VICTIM-ORIGINAL" ] || fail "T3: 원문 경로의 심볼릭 링크 대상 파일을 덮어씀"
echo "OTHER-ORIGINAL" > "$WD/tool-output/tu_exist.txt"
o="$(payload tu_exist "$VALID_BIG" "" | hook)"
[ -z "$o" ] && [ "$(cat "$WD/tool-output/tu_exist.txt")" = "OTHER-ORIGINAL" ] && jq -e '.reason == "RAW_PATH_UNSAFE"' <<< "$(row_of tu_exist "$LEDGER")" >/dev/null \
  || fail "T3: 이미 있던 원문 파일을 덮어쓰거나 교체함"
mkdir -p "$TMP/victim-dir" "$TMP/parked"
mv "$WD/tool-output" "$TMP/parked/tool-output.real"; ln -s "$TMP/victim-dir" "$WD/tool-output"
o="$(payload tu_dirlink "$VALID_BIG" "" | hook)"
mv "$WD/tool-output" "$TMP/parked/tool-output.link"; mv "$TMP/parked/tool-output.real" "$WD/tool-output"
[ -z "$o" ] && [ -z "$(ls -A "$TMP/victim-dir")" ] && jq -e '.reason == "RAW_PATH_UNSAFE"' <<< "$(row_of tu_dirlink "$LEDGER")" >/dev/null \
  || fail "T3: tool-output 디렉터리가 심볼릭 링크인데 따라가거나 교체함: $o"
mv "$LEDGER" "$TMP/parked/ledger.real"; echo "VICTIM-LEDGER" > "$TMP/victim-ledger.txt"; ln -s "$TMP/victim-ledger.txt" "$LEDGER"
o="$(payload tu_ledlink "$VALID_BIG" "" | hook)"
mv "$LEDGER" "$TMP/parked/ledger.link"; mv "$TMP/parked/ledger.real" "$LEDGER"
[ -z "$o" ] && [ "$(cat "$TMP/victim-ledger.txt")" = "VICTIM-LEDGER" ] && [ ! -e "$WD/tool-output/tu_ledlink.txt" ] \
  || fail "T3: 원장이 심볼릭 링크인데 따라가거나 원문을 씀: $o"
# 원장이 다른 파일의 하드 링크(같은 inode)여도 덧붙이지 않는다
echo "VICTIM-HARDLINK" > "$TMP/victim-hl.txt"; mv "$LEDGER" "$TMP/parked/ledger.real2"; ln "$TMP/victim-hl.txt" "$LEDGER"
o="$(payload tu_hlink "$VALID_BIG" "" | hook)"
mv "$LEDGER" "$TMP/parked/ledger.hl"; mv "$TMP/parked/ledger.real2" "$LEDGER"
[ -z "$o" ] && [ "$(cat "$TMP/victim-hl.txt")" = "VICTIM-HARDLINK" ] && [ ! -e "$WD/tool-output/tu_hlink.txt" ] \
  || fail "T3: 원장이 하드 링크인데 덧붙이거나 원문을 씀: $o"
chmod 500 "$WD/tool-output"
if [ ! -w "$WD/tool-output" ]; then
  o="$(payload tu_ro "$VALID_BIG" "" | hook)"
  [ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "RAW_WRITE_FAILED"' <<< "$(row_of tu_ro "$LEDGER")" >/dev/null \
    || fail "T3: 원문 디렉터리에 쓸 수 없는데 교체하거나 진단 행이 없음: $o / $(row_of tu_ro "$LEDGER")"
fi
chmod 700 "$WD/tool-output"
pass "T3(C11). Agent·SendMessage·다른 명령·끈 상태 → 무출력·무기록, 원문 쓰기 실패·sha 불일치 → 원출력 + 진단 행"

# ================= T4. 섞인 출력·stderr 필수 줄·크기 =================
# 러너가 없는 다른 파이프라인이 출력을 낼 수 있으면(git status; 러너 · 러너 || echo) 원출력 유지 + MIXED_COMMAND 행, 원문 파일 없음.
# 출력 없는 명령(cd·export)·러너 파이프라인 안의 필터(2>&1 | tail)는 섞인 출력이 아니다.
result_block 0 DONE "" "" >/dev/null
for c in "git status; bash .claude/skills/feature/scripts/feature-run.sh --feature fx" "bash .claude/skills/feature/scripts/feature-run.sh --feature fx || echo failed" \
  "bash .claude/skills/feature/scripts/feature-run.sh --feature fx; ls" "cd - && bash .claude/skills/feature/scripts/feature-run.sh --feature fx"; do
  o="$(payload tu_mixed "$VALID_BIG" "" | jq --arg c "$c" '.tool_input.command = $c' | hook)"
  [ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "MIXED_COMMAND" and .raw_path == null' <<< "$(row_of tu_mixed "$LEDGER")" >/dev/null && [ ! -e "$WD/tool-output/tu_mixed.txt" ] \
    || fail "T4: 다른 출력이 섞일 수 있는 명령($c)을 축약함: $o / $(row_of tu_mixed "$LEDGER")"
done
o="$(payload tu_cdexp "$VALID_BIG" "" | jq '.tool_input.command = "cd /x && export A=1 && set -o pipefail; bash .claude/skills/feature/scripts/feature-run.sh --feature fx 2>&1 | tail -80"' | hook)"
[ -n "$o" ] || fail "T4: 출력 없는 명령(cd·export·set 옵션)과 러너 파이프라인 필터만 있는 명령이 교체되지 않음: $(row_of tu_cdexp "$LEDGER")"
# stderr 가 한도를 넘어도 비용 예산 경고·멈춤 같은 필수 줄은 원문 그대로 남는다. stdout 의 [STOP] 줄도 필수 줄이다.
result_block 0 DONE "" "" >/dev/null
ERR_MIX="$(awk 'BEGIN { for (i = 0; i < 150; i++) print "stderr noise " i }')
[WARN] COST_BUDGET(VALIDATOR / design-validator-round-03): 비용을 모르는 부분이 있다(1건)
$(awk 'BEGIN { for (i = 150; i < 300; i++) print "stderr noise " i }')
[STOP] COST_BUDGET_EXCEEDED: 비용 예산 도달"
o="$(payload tu_errreq "$(noise 20)
[STOP] stdout stop line
$VALID" "$ERR_MIX" | FEATURE_TOOL_OUTPUT_MAX_BYTES=1000 hook)"
err="$(jq -r '.hookSpecificOutput.updatedToolOutput.stderr' <<< "$o" 2>/dev/null)"; new="$(jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<< "$o" 2>/dev/null)"
grep -qxF "[WARN] COST_BUDGET(VALIDATOR / design-validator-round-03): 비용을 모르는 부분이 있다(1건)" <<< "$err" && grep -qxF "[STOP] COST_BUDGET_EXCEEDED: 비용 예산 도달" <<< "$err" \
  && grep -qF "FEATURE_TOOL_OUTPUT_MAX_BYTES(1000) 초과, 원문: $WD/tool-output/tu_errreq.txt" <<< "$err" && ! grep -q "stderr noise" <<< "$err" \
  && grep -qxF "[STOP] stdout stop line" <<< "$new" || fail "T4: stderr·stdout 의 필수 줄([WARN]·[STOP])이 원문 그대로 남지 않음: $err / $new"
# 바꾼 표현이 원문보다 작지 않으면(블록뿐인 짧은 출력) 원출력 유지 + NOT_SMALLER 행, 원문 파일 없음
result_block 0 DONE "" "" >/dev/null
o="$(payload tu_small "$VALID" "" | hook)"
[ -z "$o" ] && jq -e '.action == "passthrough" and .reason == "NOT_SMALLER" and .raw_path == null' <<< "$(row_of tu_small "$LEDGER")" >/dev/null && [ ! -e "$WD/tool-output/tu_small.txt" ] \
  || fail "T4: 원문보다 작지 않은 표현으로 교체하거나 NOT_SMALLER 행이 없음: $o / $(row_of tu_small "$LEDGER")"
pass "T4. 다른 파이프라인 출력이 섞일 수 있는 명령은 원출력(MIXED_COMMAND), cd·export·러너 파이프라인 필터는 교체, stderr 한도 초과에도 [WARN]·[STOP] 필수 줄 보존, 원문보다 작지 않으면 원출력(NOT_SMALLER)"
