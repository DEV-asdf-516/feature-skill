#!/usr/bin/env bash
# Actual shared management route, validated A/B installations, native hooks and
# discard CLI. No model/network/build. Optional historical A hook and R3 manager
# files permit before/after reproduction without depending on Git history.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/tests/runtime-fixture.sh"
source "$ROOT/tests/shared-layout-fixture.sh"
source "$ROOT/tests/contract-fixture.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/smoke-abandoned-route-XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)" || exit 1   # 훅이 남기는 경로는 해석된 형태다 — TMPDIR 의 심볼릭 링크·끝 슬래시와 비교가 어긋나지 않게 한다
trap 'shared_layout_remove "$T"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; for f in "$T/out" "$T/run.log"; do [ ! -f "$f" ] || tail -10 "$f" >&2; done; [ ! -f "${ROUTE_MARKS:-}" ] || cat "$ROUTE_MARKS" >&2; [ ! -f "${ND:-}/hook-trace.jsonl" ] || tail -2 "$ND/hook-trace.jsonl" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
shared_layout_home "$T/user"
export FEATURE_NATIVE_CONTINUATION=manual FEATURE_LIVE_TEE=1 CLAUDE_CODE_SESSION_ID=sess-main
unset CLAUDE_PID FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_NATIVE_HOOK_TRACE_DIR
export ROUTE_MARKS="$T/routes" CLI_LOG="$T/cli"
mkdir -p "$T/bin"; : > "$CLI_LOG"
for cli in claude codex; do printf '#!/bin/sh\necho called >> "$CLI_LOG"\nexit 99\n' > "$T/bin/$cli"; chmod +x "$T/bin/$cli"; done
export PATH="$T/bin:$PATH"
shared_layout_source "$T/source" || fail source
# Exact historical hook is supplied for the independent baseline reproduction.
[ -z "${OLD_NATIVE_HOOK:-}" ] || cp "$OLD_NATIVE_HOOK" "$T/source/.claude/hooks/feature_native_agent.sh" || fail old-hook
# Marker is inside each assembled manifest, so release_verify remains real.
mark() { sed '1a\
printf "%s|%s\\n" "$0" "$*" >> "$ROUTE_MARKS"' "$1" > "$T/marked" && cat "$T/marked" > "$1"; }
mark "$T/source/.claude/hooks/feature_native_agent.sh"
A="$(shared_layout_version "$FEATURE_SKILL_HOME" "$(printf '%040d' 1)" "$T/source")" || fail A
shared_layout_source "$T/source-b" || fail source-b
if [ -n "${ROUTE_BASELINE_DIR:-}" ]; then
  for p in .claude/hooks/feature_native_agent.sh .claude/skills/feature/scripts/feature-skill.sh .claude/skills/feature/scripts/lib/manage/hook-route.sh; do
    cp "$ROUTE_BASELINE_DIR/$p" "$T/source-b/$p" || fail baseline
  done
fi
mark "$T/source-b/.claude/hooks/feature_native_agent.sh"
B="$(shared_layout_version "$FEATURE_SKILL_HOME" "$(printf '%040d' 2)" "$T/source-b")" || fail B
ln -s "versions/${B##*/}" "$FEATURE_SKILL_HOME/current"
PROJ="$T/proj"; shared_layout_project "$PROJ" "$A" || fail project
config_fixture_set "$PROJ/.claude/feature/config.sh" CLAUDE_BACKEND native VALIDATOR_MODEL claude-opus-5-5 VALIDATOR_PROFILE none || fail config
TREE="$(shared_layout_feature "$PROJ" f1 "$A")" || fail feature
contract_fixture_design "$TREE" f1 || fail contract
RC=0; (cd "$PROJ" && bash "$A/scripts/feature-run.sh" --feature f1) > "$T/run.log" 2>&1 || RC=$?
[ "$RC" = 42 ] || fail "first request rc=$RC"
ND="$TREE/.agent-work/native-agent"; REQ="$(jq -r .request_path "$ND/pending.json")"; RID="$(jq -r .request_id "$REQ")"
CAP="$ND/results/$RID.capture.json"; TR="$T/agent-a.jsonl"; AGENT="$(jq -r .agent_definition "$REQ")"
OWNER="$(cat "$TREE/.agent-work/runtime.json")"
fire() {
  : > "$ROUTE_MARKS"
  (cd "$TREE" && shared_layout_manage "$B/scripts/feature-skill.sh" hook feature_native_agent.sh) > "$T/out" 2>&1 || fail hook
}
call_event() { jq -n --arg event "$1" --arg a "$AGENT" --arg p "$(jq -r .dispatch_line "$REQ")" --rawfile body "$(jq -r .prompt_path "$REQ")" \
  '{hook_event_name:$event,session_id:"sess-main",tool_name:"Agent",tool_use_id:"tool-one",tool_input:{subagent_type:$a,prompt:(if $event=="PreToolUse" then $p else $body end)}}
   + (if $event=="PostToolUse" then {tool_response:{isAsync:true,status:"async_launched",agentId:"agent-a"}} else {} end)'; }
stop_event() { jq -n --arg a "${2:-agent-a}" --arg s "${1:-sess-main}" --arg t "$AGENT" --arg tr "$TR" \
  '{hook_event_name:"SubagentStop",session_id:$s,agent_id:$a,agent_type:$t,agent_transcript_path:$tr,stop_hook_active:false}'; }
routed() { [ "$(cat "$ROUTE_MARKS")" = "$1/hooks/feature_native_agent.sh|${2:-}" ]; }
call_event PreToolUse | fire
routed "$A" && [ "$(jq -r '.hookSpecificOutput.permissionDecision' "$T/out")" = allow ] || fail 'ordinary PreToolUse not A'
call_event PostToolUse | fire
routed "$A" && [ "$(jq -r .state "$REQ")" = DISPATCHED ] || fail 'ordinary PostToolUse not A'
{
  jq -nc --rawfile p "$(jq -r .prompt_path "$REQ")" '{type:"user",agentId:"agent-a",sessionId:"sess-main",message:{role:"user",content:$p}}'
  jq -nc '{type:"assistant",agentId:"agent-a",sessionId:"sess-main",message:{model:"claude-opus-5-5",stop_reason:"end_turn",content:[{type:"text",text:"done"}]}}'
} > "$TR"
cp "$REQ" "$T/dispatched"; cp "$ND/pending.json" "$T/pending"
# Ordinary active SubagentStop still belongs to A and can produce RESULT_READY.
stop_event | fire
routed "$A" && [ "$(jq -r .state "$REQ")" = RESULT_READY ] || fail 'ordinary SubagentStop not A'
cp "$T/dispatched" "$REQ"; rm -f "$CAP" "$ND/results/$RID.message.txt"
(cd "$TREE" && bash "$A/scripts/native-agent-bridge.sh" discard "$RID") > "$T/discard.log" 2>&1 || fail discard
[ ! -e "$ND/pending.json" ] && [ -f "$ND/abandoned/$RID.pending.json" ] && [ "$(jq -r .state "$REQ")" = ABANDONED ] || fail 'actual discard did not move pending'
cp "$REQ" "$T/abandoned"; cp "$ND/abandoned/$RID.pending.json" "$T/archived"
printf 'manual-approval-not-consumed\n' > "$PROJ/.claude/ALLOW_RUNTIME_REBIND"
# Use actual default-version rebind hold reader, not a test terminal predicate.
source "$B/scripts/lib/manage/rebind.sh"
FEATURE_SKILL_DIR="$B"; REBIND_TREE="$TREE"; REBIND_WORK="$TREE/.agent-work"; REBIND_ORIGIN="$PROJ"; REBIND_FEATURE=f1; WORK_DIR="$REBIND_WORK"
held() { (cd "$TREE" && _rebind_work_holds); }
[ -n "$(held)" ] || { jq '{state,abandoned_from_state,abandoned_dispatch_evidence,feature_id,worktree_root,request_id}' "$REQ"; echo "tree=$TREE"; fail 'discard without terminal evidence not held'; }
unchanged() {
  cmp -s "$REQ" "$T/abandoned" && [ "$(cat "$TREE/.agent-work/runtime.json")" = "$OWNER" ] &&
    [ ! -e "$ND/pending.json" ] && [ ! -e "$ND/results/$RID.message.txt" ] && [ ! -e "$CAP" ] && [ -n "$(held)" ]
}
# No event, unrelated owner/Agent/payload, missing archived pointer, missing
# transcript and invalid/missing binding must not manufacture termination.
stop_event other | fire; unchanged || fail 'foreign owner accepted'
stop_event sess-main other | fire; unchanged || fail 'foreign Agent accepted'
cp "$TR" "$T/transcript"
jq -c 'if .type=="user" then .message.content += "changed" else . end' "$TR" > "$T/changed"; cp "$T/changed" "$TR"
stop_event | fire; unchanged || fail 'foreign payload accepted'; cp "$T/transcript" "$TR"
mv "$ND/abandoned/$RID.pending.json" "$T/no-pointer"; stop_event | fire; unchanged || fail 'missing pointer accepted'; mv "$T/no-pointer" "$ND/abandoned/$RID.pending.json"
mv "$TR" "$T/no-transcript"; stop_event | fire; unchanged || fail 'missing transcript accepted'; mv "$T/no-transcript" "$TR"
cp "$TREE/.agent-work/runtime.json" "$T/binding"
for invalid in missing mismatch; do
  if [ "$invalid" = missing ]; then rm "$TREE/.agent-work/runtime.json"; else jq '.manifest_sha256="wrong"' "$T/binding" > "$TREE/.agent-work/runtime.json"; fi
  stop_event | fire
  [ ! -s "$ROUTE_MARKS" ] && [ ! -e "$CAP" ] && [ -n "$(held)" ] || fail "$invalid binding reached hook"
  cp "$T/binding" "$TREE/.agent-work/runtime.json"
done
pass 'ordinary old-bound events remain A; absent/mismatched terminal proof or binding stays held'
stop_event | fire
# Baseline R3 reaches historical A, logs REQUEST_NOT_PENDING and fails here.
[ -f "$CAP" ] || fail 'old-bound delayed terminal capture missing'
routed "$B" --abandoned-terminal-only || fail 'old-bound terminal event did not use restricted default reader'
jq -e '.report_status=="ABANDONED" and .message_path==null and .captured_from_state=="ABANDONED"' "$CAP" >/dev/null || fail 'terminal capture became result'
[ -z "$(held)" ] && cmp -s "$REQ" "$T/abandoned" && [ "$(cat "$TREE/.agent-work/runtime.json")" = "$OWNER" ] && [ ! -e "$ND/pending.json" ] || fail 'capture changed binding/request or did not clear hold'
BEFORE="$(shasum -a 256 "$CAP")"; stop_event | fire; [ "$(shasum -a 256 "$CAP")" = "$BEFORE" ] || fail 'duplicate rewrote capture'
pass 'A binding + default B: valid late stop clears only terminal hold, request/binding untouched, duplicate immutable'
# A newly current-bound abandoned request follows the original unrestricted B
# route; still no accepted report. Also exercise the restriction after selection
# against a state change and against a non-stop event.
rm "$CAP"; cp "$T/dispatched" "$REQ"; cp "$T/pending" "$ND/pending.json"
stop_event | bash "$B/hooks/feature_native_agent.sh" --abandoned-terminal-only
[ ! -e "$CAP" ] && [ "$(jq -r .state "$REQ")" = DISPATCHED ] || fail 'terminal mode accepted normal result'
call_event PreToolUse | bash "$B/hooks/feature_native_agent.sh" --abandoned-terminal-only
[ "$(jq -r .state "$REQ")" = DISPATCHED ] || fail 'terminal mode dispatched'
cp "$T/abandoned" "$REQ"; rm "$ND/pending.json"
jq --arg id "${B##*/}" --arg c "$(jq -r .commit "$B/release-manifest.json")" --arg s "$(shasum -a 256 "$B/release-manifest.json" | cut -d' ' -f1)" \
  '.runtime_id=$id|.commit=$c|.manifest_sha256=$s' "$T/binding" > "$TREE/.agent-work/runtime.json"
stop_event | fire
routed "$B" && [ -f "$CAP" ] && [ -z "$(held)" ] && [ "$(jq -r .state "$REQ")" = ABANDONED ] || fail 'current-bound terminal route changed'
[ "$(cat "$PROJ/.claude/ALLOW_RUNTIME_REBIND")" = manual-approval-not-consumed ] || fail 'approval consumed'
cmp -s "$ND/abandoned/$RID.pending.json" "$T/archived" || fail 'archived pointer rewritten'
[ ! -s "$CLI_LOG" ] || fail 'model CLI called'
pass 'current-bound route unchanged; terminal-only mode cannot accept active result or dispatch; model calls 0'
