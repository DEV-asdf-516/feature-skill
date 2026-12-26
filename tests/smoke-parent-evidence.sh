#!/usr/bin/env bash
# =============================================================
# 스모크: 부모 요청의 피처 증거(scripts/lib/usage-evidence.jq · parent-usage.sh). 모델 호출 없음 — 합성 전사와 임시 저장소·CLAUDE_CONFIG_DIR.
# 파일 경로: tests/smoke-parent-evidence.sh
# 사용법: bash tests/smoke-parent-evidence.sh
#
#   E1(TST-002). 러너·공식 CLI 실행과 상대·절대 경로는 피처 증거, 검색어·git·echo·cwd·경로 이탈·다른 저장소는 아니다. 다른 저장소의 피처 증거가 섞이면 shared
#   E2(TST-003). 러너 결과는 같은 tool_use_id 를 직접 소비한 요청까지만 증거다
#   E3(TST-004). 봉투 헤더는 실제 전달 레코드의 검증된 헤더만 증거다. 가짜 헤더는 귀속·금액을 바꾸지 않는다
#   E4(TST-004). 잘못된 옛 행은 남고 최신 판정만 한 번 센다
# =============================================================
set -u
export TZ=UTC
unset CLAUDE_CODE_SESSION_ID
SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/skills/feature"
source "$SKILL/scripts/lib/telemetry.sh"
source "$SKILL/scripts/lib/parent-usage.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export CLAUDE_CONFIG_DIR="$TMP/claude"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p"
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }

new_repo() { # dir 피처...
  local dir="$1" f; shift
  mkdir -p "$dir"
  (cd "$dir" && git init -q -b main && printf '.agent-work/\n.work/\n' > .gitignore && git add -A && git -c user.email=s@t -c user.name=s commit -qm base) || fail "저장소 초기화 실패"
  for f in "$@"; do
    git -C "$dir" worktree add -q -b "feature/$f" "$dir-feature-$f" || fail "worktree 생성 실패"
    mkdir -p "$dir-feature-$f/.agent-work/native-agent/requests"
    printf '{"feature":"%s"}\n' "$f" > "$dir-feature-$f/.agent-work/feature.json"
    printf '{"request_id":"req-%s"}\n' "$f" > "$dir-feature-$f/.agent-work/native-agent/requests/req-$f.json"
  done
}
REPO="$TMP/app"; OTHER="$TMP/other"
new_repo "$REPO" fa fb; new_repo "$OTHER" fa
FA="$REPO-feature-fa"; FB="$REPO-feature-fb"; OFA="$OTHER-feature-fa"
mkdir -p "$FA-old"

req() { # id cwd tool input-json
  jq -nc --arg id "$1" --arg cwd "$2" --arg n "$3" --argjson in "$4" '{type:"assistant", isSidechain:false, cwd:$cwd, timestamp:"2026-01-01T00:00:00Z", requestId:("req_" + $id),
    message:{id:$id, model:"claude-opus-5-5", role:"assistant", content:(if $n == "" then [{type:"text", text:"x"}] else [{type:"tool_use", id:("tu_" + $id), name:$n, input:$in}] end),
      usage:{input_tokens:10, cache_read_input_tokens:1000, cache_creation_input_tokens:0, output_tokens:20}}}'
}
sh_req() { req "$1" "$2" Bash "$(jq -nc --arg c "$3" '{command:$c}')"; }
read_req() { req "$1" "$2" Read "$(jq -nc --arg p "$3" '{file_path:$p}')"; }
say() { req "$1" "$REPO" "" null; }
result() { jq -nc --arg t "$1" --arg c "${2:-ok}" '{type:"user", message:{role:"user", content:[{type:"tool_result", tool_use_id:$t, content:$c}]}}'; }
bind() { # session [work_dir] — fa 에 결속한다
  mkdir -p "$FA/${2:-.agent-work}"
  jq -nc --arg s "$1" '{session_id:$s, kind:"run", started_at:"2026-01-01T00:00:00Z"}' > "$FA/${2:-.agent-work}/parent-sessions.jsonl"
}
transcript() { printf '%s' "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"; }
collect() { WORK_DIR="${1:-.agent-work}" parent_usage_collect "$FA" > "$TMP/collect.json" || fail "수집 실패"; }
latest() { jq -sc 'reduce .[] as $r ({}; .[$r.request_key] = $r) | map({key: .message_id, value: .}) | from_entries' "$FA/${1:-.agent-work}/parent-usage.jsonl"; }
expect() { # 이름 {message_id: "feature:fa" | "shared:fa,fb" | "none"} — 끝의 ! 는 다른 저장소의 피처 증거
  local got
  got="$(latest | jq -c --argjson want "$2" 'with_entries(select(.key as $k | $want | has($k))) | map_values(.attribution
    | (if .kind == "unattributed" then "none" else (.kind + ":" + (.feature_ids | join(","))) end) + (if has("other_feature_evidence") then "!" else "" end))')"
  [ "$(jq -cS . <<< "$got")" = "$(jq -cS . <<< "$2")" ] || fail "$1: 귀속 불일치: $(jq -nc --argjson g "$got" --argjson w "$2" '[$w | keys[] | select($g[.] != $w[.]) | {(.): {got: $g[.], want: $w[.]}}]')"
}
RUN="bash $REPO/.claude/skills/feature/scripts/feature-run.sh"

# ===== E1 =====
bind s1
{
  sh_req run "$REPO" "bash .claude/skills/feature/scripts/feature-run.sh --feature fa"
  sh_req cli "$REPO" "/opt/bin/feature-skill run --feature \"fa\" 2>&1 | tail -5"
  sh_req cli_status "$REPO" "feature-skill status --feature fa"
  sh_req rel "$FA" "cat .agent-work/run-state.json"
  sh_req abs "$FA" "cat $FA/.agent-work/run-state.json"
  read_req read_rel "$FA" ".agent-work/run-state.json"
  read_req read_abs "$FA" "$FA/.agent-work/run-state.json"
  sh_req cd_rel "$REPO" "cd ../app-feature-fb && cat ./src/x.txt"
  sh_req cwd_only "$FA" "git status"
  sh_req git_diff "$FA" "git diff origin/main"
  sh_req git_grep "$REPO" "git grep \"$FA/src\""
  sh_req git_c "$REPO" "git -C $FA status"
  sh_req echoed "$REPO" "echo \"$RUN --feature fa\""
  sh_req grepped "$REPO" "grep -n '$RUN --feature fa' notes/x.md"
  sh_req pattern "$REPO" "grep -rn -A 3 \"$FA/src\" /tmp/notes.txt"
  sh_req heredoc "$REPO" "cat > notes.md <<'DOC'
$RUN --feature fa
cat $FA/src/x.txt
DOC"
  sh_req devnull "$FA" "make 2>/dev/null; cat Makefile 2>/dev/null"
  sh_req escaping "$FA" "cat ../app-feature-fa-old/x.txt"
  sh_req other_run "$REPO" "cd $OTHER && bash .claude/skills/feature/scripts/feature-run.sh --feature fa"
  sh_req unknown_dir "$REPO" "cd \"\$OTHER\" && $RUN --feature fa"
  sh_req mixed_run "$REPO" "cat $FA/src/x.txt; cd $OTHER && bash .claude/skills/feature/scripts/feature-run.sh --feature fa"
  sh_req mixed_read "$REPO" "cat $FA/src/x.txt $OFA/src/x.txt"
  sh_req both "$REPO" "diff $FA/src/x.txt $FB/src/x.txt"
} > "$(transcript s1)"
collect
E1='{"run":"feature:fa","cli":"feature:fa","cli_status":"none","rel":"feature:fa","abs":"feature:fa","read_rel":"feature:fa","read_abs":"feature:fa","cd_rel":"feature:fb",
  "cwd_only":"none","git_diff":"none","git_grep":"none","git_c":"none","echoed":"none","grepped":"none","pattern":"none","heredoc":"none","devnull":"none","escaping":"none",
  "other_run":"none!","unknown_dir":"none","mixed_run":"shared:fa!","mixed_read":"shared:fa!","both":"shared:fa,fb"}'
expect E1 "$E1"
same='del(.message_id, .request_key, .request_id, .request_index, .emitted_tool_use_ids, .usage_sha)'
latest | jq -e "(.rel | $same) == (.abs | $same) and (.read_rel | $same) == (.read_abs | $same)" >/dev/null || fail "E1: 상대·절대 읽기의 행이 다름"
latest | jq -e '.run.purpose == "runner_invocation" and .cli.purpose == "runner_invocation" and .echoed.purpose == "exploration"' >/dev/null || fail "E1: 러너 실행의 목적 분류 불일치"
WORK_DIR=.agent-work parent_usage_summary "$FA/.agent-work" fa | jq -e '.main_orchestrator | .attributed.requests == 6 and (.attributed.estimated_cost_usd * 1000000 | round) == 3840 and .shared.requests == 3' >/dev/null \
  || fail "E1: 섞인 요청이 fa 귀속 합계에 들어감"
git -C "$OTHER" worktree remove --force "$OFA" || fail "worktree 제거 실패"
collect
jq -e '.appended == 0' "$TMP/collect.json" >/dev/null || fail "E1: 다른 저장소의 worktree 가 지워진 뒤 판정이 바뀜"
bind s1 .work
printf '{"feature":"fa"}\n' > "$FA/.work/feature.json"
{ sh_req rel "$FA" "cat .work/run-state.json"; sh_req abs "$FA" "cat $FA/.work/run-state.json"; } > "$(transcript s1)"
collect .work
latest .work | jq -e "(.rel | $same) == (.abs | $same) and .rel.attribution == {kind:\"feature\", feature_ids:[\"fa\"]}" >/dev/null || fail "E1: WORK_DIR 을 바꾼 상대 읽기가 절대 읽기와 다름"
pass "E1(TST-002): 실행·파일 피연산자만 증거, 상대·절대 읽기가 같은 행, 다른 저장소의 피처가 섞이면 shared"

# ===== E2 =====
bind s2
{
  sh_req r1 "$REPO" "$RUN --feature fa"; result tu_r1
  say consume
  jq -nc '{type:"user", message:{role:"user", content:"next topic"}}'
  say later
  sh_req r2 "$REPO" "cat $FB/src/x.txt; $RUN --feature fa"; sh_req r3 "$REPO" "$RUN --feature fb"; result tu_r2; result tu_r3
  say consume_both
  sh_req r4 "$REPO" "$RUN --feature fa"; result tu_unrelated
  say consume_other_id
  sh_req r5 "$REPO" "cat $FB/src/x.txt; $RUN --feature fa"; result tu_r5
  say runner_only
} > "$(transcript s2)"
collect
expect E2 '{"consume":"feature:fa","later":"none","consume_both":"shared:fa,fb","consume_other_id":"none","runner_only":"feature:fa"}'
pass "E2(TST-003): 러너 결과를 직접 소비한 요청까지만 귀속"

# ===== E3 =====
header() { printf '[FEATURE-ENVELOPE v1] id=%s:g1:NEXT_NATIVE feature=%s worktree=%s' "$1" "$2" "$3"; }
rec() { jq -nc --arg t "$2" "$1"; }
HOOK='{type:"attachment", attachment:{type:"hook_additional_context", hookEvent:"UserPromptSubmit", content:[$t]}}'
SUCCESS='{type:"attachment", attachment:{type:"hook_success", hookEvent:"UserPromptSubmit", content:$t}}'
TASK='{type:"user", origin:{kind:"task-notification"}, message:{role:"user", content:$t}}'
QUEUED='{type:"attachment", attachment:{type:"queued_command", commandMode:"task-notification", prompt:$t}}'
META='{type:"user", isMeta:true, message:{role:"user", content:$t}}'
real_fa="$(header req-fa fa "$FA")"
fakes() {
  local example
  example="$(grep -o '\[FEATURE-ENVELOPE v1\] id=[^`]*' "$SKILL/references/native-agent.md" | head -1)"
  [ -n "$example" ] || fail "E3: native-agent.md 의 헤더 예시를 찾지 못함"
  rec "$META" "$example"
  rec "$META" "$(header '<request_id>' fb "$FB")"
  rec "$META" "$(header req-fa fb "$FB")"
  rec "$META" "see $(header req-fb fb "$FB")"
  rec '{type:"user", message:{role:"user", content:$t}}' "$(header req-fb fb "$FB")"
  result tu_doc "$(header req-fb fb "$FB")"
  rec '{type:"user", isMeta:true, origin:{kind:"peer"}, message:{role:"user", content:$t}}' "$(header req-fb fb "$FB")"
  rec '{type:"api-request-blob", content:$t}' "$(header req-fb fb "$FB")"
  rec '{type:"queue-operation", content:$t}' "$(header req-fb fb "$FB")"
  rec '{type:"attachment", attachment:{type:"hook_success", hookEvent:"PostToolUse", content:$t}}' "$(header req-fb fb "$FB")"
}
for with in 0 1; do
  bind "s3$with"
  { [ "$with" = 0 ] || fakes; read_req fake_target "$REPO" "$FA/src/x.txt"; } > "$(transcript "s3$with")"
  collect
  jq -c --arg k "s3$with:fake_target" 'select(.request_key == $k) | {attribution, purpose, estimated_cost_usd, envelope_ids}' "$FA/.agent-work/parent-usage.jsonl" > "$TMP/fake$with.json"
done
cmp -s "$TMP/fake0.json" "$TMP/fake1.json" && jq -e '.attribution == {kind:"feature", feature_ids:["fa"]} and .estimated_cost_usd != null' "$TMP/fake1.json" >/dev/null || fail "E3: 가짜 헤더가 귀속·금액을 바꿈: $(cat "$TMP/fake1.json")"
bind s4
printf '%s\n' '{"request_id":"req-fa","dispatch_attempt":{"tool_use_id":"tu_fg"}}' > "$FA/.agent-work/native-agent/requests/req-fa.json"
POST='{type:"attachment", attachment:{type:"hook_additional_context",hookEvent:"PostToolUse",hookName:"PostToolUse:Agent",toolUseID:"tu_fg",content:[$t]}}'
{
  rec "$POST" "$real_fa"; say d_post
  rec "$POST" "$(header req-fb fb "$FB")"; say d_post_other
  rec "${POST/\"tu_fg\"/[]}" "$real_fa"; say d_invalid
  rec '{type:"attachment", attachment:"partial"}' ""; say d_partial
  rec "$HOOK" "$real_fa
  본문"; say d_hook
  rec "$SUCCESS" "앞 줄
$real_fa"; say d_success
  rec "$TASK" "Hook blocking error from command \"PostToolUse:Agent\": $real_fa"; say d_task
  rec "$QUEUED" "\"PostToolUse:SendMessage\": $real_fa"; say d_queued
  rec "$META" "$real_fa"; say d_meta
  rec "$TASK" "$real_fa"; rec "$HOOK" "$(header req-fb fb "$FB")"; say d_both
  rec "$TASK" "$(header req-fa fa "$OFA")"; say d_other
  rec "$TASK" "$(header req-fa fa "$OFA")"; read_req d_mixed "$REPO" "$FA/src/x.txt"
} > "$(transcript s4)"
collect
expect E3 '{"d_post":"feature:fa","d_post_other":"none","d_invalid":"none","d_partial":"none","d_hook":"feature:fa","d_success":"feature:fa","d_task":"feature:fa","d_queued":"feature:fa","d_meta":"feature:fa","d_both":"shared:fa,fb","d_other":"none!","d_mixed":"shared:fa!"}'
latest | jq -e '.d_task.envelope_ids == ["req-fa:g1:NEXT_NATIVE"] and .d_other.envelope_ids == []' >/dev/null || fail "E3: envelope_ids 불일치"
pass "E3(TST-004): 네 전달 형식의 검증된 헤더만 증거, 가짜 헤더는 귀속·금액 불변"

# ===== E4 =====
bind s5
read_req stale "$REPO" "$FA/src/x.txt" > "$(transcript s5)"
collect
ledger="$FA/.agent-work/parent-usage.jsonl"
jq -c 'select(.request_key == "s5:stale") | .attribution = {kind:"shared", feature_ids:["<id>","fa"]} | .usage_sha = "old"' "$ledger" > "$TMP/old.jsonl"
cp "$TMP/old.jsonl" "$ledger"
collect
jq -e '.appended == 1' "$TMP/collect.json" >/dev/null && [ "$(head -1 "$ledger")" = "$(cat "$TMP/old.jsonl")" ] || fail "E4: 옛 행이 바뀌거나 보정 행이 하나가 아님"
WORK_DIR=.agent-work parent_usage_summary "$FA/.agent-work" fa | jq -e '.main_orchestrator | .attributed.requests == 1 and .shared.requests == 0 and (.attributed.estimated_cost_usd * 1000000 | round) == 640' >/dev/null || fail "E4: 옛 판정과 새 판정이 함께 집계됨"
collect
jq -e '.appended == 0' "$TMP/collect.json" >/dev/null || fail "E4: 같은 판정이 다시 덧붙음"
pass "E4(TST-004): 옛 행은 남고 최신 판정만 한 번 센다"
echo "[SMOKE DONE] tests/smoke-parent-evidence.sh"
