#!/usr/bin/env bash
# =============================================================
# PostToolUse 훅(matcher Bash): feature-run.sh 를 돌린 foreground Bash 호출의 "모델이 보는 출력"만 짧은 표현으로 바꾼다 (모델 호출 0회)
# 파일 경로: .claude/skills/feature/scripts/hooks/tool-output.sh (설정 템플릿이 스킬 경로로 등록한다)
# 바꾸는 조건(전부 만족할 때만): tool_name Bash · 명령이 feature-run.sh 실행 · foreground(run_in_background 아님, backgroundTaskId 없음) ·
#   tool_response 가 Bash 출력 모양(stdout·stderr 문자열, interrupted false, isImage false) · stdout 에 [FEATURE-RESULT v1] 블록이 정확히 하나 ·
#   실행 증거(블록이 last-result.json 과 같고, 러너가 적은 그 안의 finished_at 과 run-state.json 의 updated_at 이 모두 이 호출 시간 안 — 건너뛴 명령 구간·옛 로그·고쳐 쓴 옛 파일은 해당하지 않는다) ·
#   출력을 낼 수 있는 파이프라인이 모두 러너 파이프라인(cd·export 같은 출력 없는 명령과 러너 파이프라인 안의 | 필터만 허용 — 아니면 MIXED_COMMAND) ·
#   바꾼 표현이 원래 stdout+stderr 보다 작음(아니면 NOT_SMALLER) ·
#   stdout·stderr 전체를 <블록의 worktree>/<WORK_DIR>/tool-output/<tool_use_id>.txt 에 저장하고 다시 읽은 sha256 이 일치.
# 바꾼 stdout = 결과 블록 + 블록 밖의 [SKILL REFERENCE]·[CONVENTIONS]·[WARN]·[ERROR]·[FAIL]·[STOP]·dispatch·[주의]·권한 거부 줄(원문 그대로) + 원문 경로·크기·sha256.
#   stderr 는 FEATURE_TOOL_OUTPUT_MAX_BYTES(기본 4000) 이하면 그대로, 넘으면 같은 기준의 필수 줄(원문 그대로) + 저장 경로 한 줄로 바꾼다. 출력은 {hookSpecificOutput:{hookEventName, updatedToolOutput}}.
# 조건 하나라도 어긋나거나 오류가 나면 아무것도 출력하지 않는다(exit 0) — Claude 는 원래 출력을 받는다. 명령 결과·파일·종료 상태·원장은 바꾸지 않는다.
# 러너 호출의 판정마다 <WORK_DIR>/tool-output.jsonl 에 한 행(크기·동작·사유·원문 경로/sha — 출력 본문은 싣지 않는다). 줄어든 byte 는 표현 크기일 뿐 토큰·비용 절감이 아니다.
# FEATURE_TOOL_OUTPUT_COMPACT=0 이면 끈다(무출력·무기록). Agent·SendMessage·다른 명령은 건드리지 않는다.
# =============================================================
set -u
[ "${FEATURE_TOOL_OUTPUT_COMPACT:-1}" != 0 ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
WORK_DIR="${WORK_DIR:-.agent-work}"
MAX_BYTES="${FEATURE_TOOL_OUTPUT_MAX_BYTES:-4000}"
case "$MAX_BYTES" in ''|*[!0-9]*) MAX_BYTES=4000;; esac
payload="$(cat)" || exit 0
[ "$(jq -r '.tool_name // ""' <<< "$payload" 2>/dev/null)" = Bash ] || exit 0
# 명령이 실제로 feature-run.sh 를 '실행'할 때만 대상이다 — 따옴표·역슬래시·주석을 존중해 명령을 단순 명령(; & | ( ) 줄바꿈 경계)으로 나눈 뒤, 단순 명령마다
# 앞의 VAR=값·env·exec·command·time 과 bash|sh|zsh(와 그 옵션)를 건너뛴 첫 낱말이 feature-run.sh 인 경우. echo·printf·grep·cat 의 인자, 따옴표 안의 문구, 주석,
# bash -c "…" 의 본문 문구는 해당하지 않는다. 어휘 분석만으로 실행 여부를 가를 수 없는 구문 — heredoc(<<), 명령 치환($( )·역따옴표), 함수 정의(name() / { }),
# 제어문(if·then·else·elif·fi·for·while·until·do·done·case·esac·function·select) — 이 하나라도 있으면 어느 줄도 실행된 것으로 보지 않는다(원출력 유지가 안전한 쪽이다).
# 단순 명령마다 한 줄 "<파이프라인 번호>\036<낱말들>"(낱말은 \037 로 구분, 따옴표 제거). 단일 | 로 이어진 명령은 같은 파이프라인 번호다.
# 리다이렉션의 &(2>&1·>&2·&>)는 낱말의 일부이고 명령 구분자가 아니다. 판정할 수 없는 구문이 있으면 한 줄 @@UNSAFE@@
split_commands() { # command-string
  printf '%s\n' "$1" | awk -v sq="'" -v dq='"' '
    function end_word() { if (inw) { cmd = cmd (started ? SEP : "") w; started = 1 } w = ""; inw = 0 }
    function end_cmd(   a) { end_word(); if (started) { split(cmd, a, SEP); if (a[1] in KW) unsafe = 1; print pl PSEP cmd } cmd = ""; started = 0 }
    { s = s $0 "\n" }
    END {
      SEP = "\037"; PSEP = "\036"; n = length(s); q = ""; pl = 0
      split("if then else elif fi for while until do done case esac function select { } [[ ]]", kws, " "); for (k in kws) KW[kws[k]] = 1
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q == sq) { if (c == sq) q = ""; else w = w c; continue }
        if (q == dq) { if (c == "\\" && i < n) { i++; w = w substr(s, i, 1) } else if (c == dq) q = ""; else w = w c; continue }
        if (c == "\\") { if (i < n) { i++; w = w substr(s, i, 1); inw = 1 } continue }
        if (c == sq) { q = sq; inw = 1; continue }
        if (c == dq) { q = dq; inw = 1; continue }
        if (c == "#" && !inw) { while (i < n && substr(s, i + 1, 1) != "\n") i++; continue }
        if (c == "`") unsafe = 1
        if (c == "<" && substr(s, i + 1, 1) == "<") unsafe = 1
        if (c == "(" && (substr(s, i - 1, 1) == "$" || substr(s, i + 1, 1) == ")")) unsafe = 1
        if (c == "&" && (substr(s, i - 1, 1) == ">" || substr(s, i - 1, 1) == "<" || substr(s, i + 1, 1) == ">")) { w = w c; inw = 1; continue }
        if (c == "|" && substr(s, i + 1, 1) != "|" && substr(s, i - 1, 1) != "|") { end_cmd(); continue }
        if (c == ";" || c == "|" || c == "&" || c == "\n" || c == "(" || c == ")" || c == "`") { end_cmd(); pl++; continue }
        if (c == " " || c == "\t") { end_word(); continue }
        w = w c; inw = 1
      }
      end_cmd()
      if (unsafe) print "@@UNSAFE@@"
    }'
}
cmd_kind() { # 단순 명령의 낱말들 → runner(feature-run.sh 실행) | silent(출력 없는 cd·export·unset·true·:·set 옵션, VAR=값만) | other
  local w skip_opts=0 i=0 a=("$@")
  for w in "$@"; do
    case "$w" in
      [A-Za-z_]*=*) ;;
      env|exec|command|time|bash|sh|zsh|*/bash|*/sh|*/zsh) skip_opts=1 ;;
      -*) [ "$skip_opts" = 1 ] || break ;;
      *) [ "${w##*/}" = feature-run.sh ] && { echo runner; return 0; }; break ;;
    esac
  done
  while [ "$i" -lt "${#a[@]}" ]; do case "${a[$i]}" in [A-Za-z_]*=*) i=$((i + 1));; *) break;; esac; done
  [ "$i" -lt "${#a[@]}" ] || { echo silent; return 0; }
  case "${a[$i]}" in
    cd) [ "${a[$((i + 1))]:-}" != - ] && echo silent || echo other ;;
    export|unset|true|:) echo silent ;;
    set) [ -n "${a[$((i + 1))]:-}" ] && echo silent || echo other ;;
    *) echo other ;;
  esac
}
runs_feature_run() { # command-string
  local seg words parsed
  parsed="$(split_commands "$1")"
  case "$parsed" in *'@@UNSAFE@@'*) return 1;; esac
  while IFS= read -r seg; do
    IFS=$'\037' read -ra words <<< "${seg#*$'\036'}"; [ "${#words[@]}" -gt 0 ] || continue
    [ "$(cmd_kind "${words[@]}")" != runner ] || return 0
  done <<< "$parsed"
  return 1
}
# 출력을 낼 수 있는 파이프라인이 모두 러너 파이프라인인가 — 러너 파이프라인 안의 필터(| tail 등)는 러너 출력만 바꾸므로 허용하고,
# 러너가 없는 파이프라인(git status; 러너 · 러너 || echo …)이 하나라도 출력을 낼 수 있으면 그 출력이 축약으로 사라지므로 아니다.
only_runner_output() { # command-string
  local seg words parsed pl p runners=" " others=" "
  parsed="$(split_commands "$1")"
  case "$parsed" in *'@@UNSAFE@@'*) return 1;; esac
  while IFS= read -r seg; do
    pl="${seg%%$'\036'*}"
    IFS=$'\037' read -ra words <<< "${seg#*$'\036'}"; [ "${#words[@]}" -gt 0 ] || { others="$others$pl "; continue; }
    case "$(cmd_kind "${words[@]}")" in runner) runners="$runners$pl ";; other) others="$others$pl ";; esac
  done <<< "$parsed"
  [ "$runners" != " " ] || return 1
  for p in $others; do case "$runners" in *" $p "*) ;; *) return 1;; esac; done
  return 0
}
command_str="$(jq -r '.tool_input.command // ""' <<< "$payload" 2>/dev/null)"
runs_feature_run "$command_str" || exit 0

sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
tuid="$(jq -r '.tool_use_id // ""' <<< "$payload")"
sid="$(jq -r '.session_id // ""' <<< "$payload")"
original_bytes="$(jq -j '(.tool_response.stdout // "" | strings), (.tool_response.stderr // "" | strings)' <<< "$payload" 2>/dev/null | wc -c | tr -d ' ')"
ledger_dir="${CLAUDE_PROJECT_DIR:-$PWD}/$WORK_DIR"
raw=""; raw_sha=""

# 원장·원문은 이 훅이 만든 자기 파일에만 쓴다 — 이미 있던 심볼릭 링크(디렉터리·파일)나 남의 파일을 따라가 다른 데이터를 덮어쓰거나 덧붙이지 않는다.
ledger_ok() {
  [ -d "$ledger_dir" ] && [ ! -L "$ledger_dir" ] && [ ! -L "$ledger_dir/tool-output.jsonl" ] || return 1
  [ ! -e "$ledger_dir/tool-output.jsonl" ] && return 0
  # 이미 있는 원장은 일반 파일·내 소유·하드 링크 없음(링크 수 1)일 때만 덧붙인다 — 다른 파일과 같은 inode 이면 그 파일이 망가진다
  [ -f "$ledger_dir/tool-output.jsonl" ] && [ -O "$ledger_dir/tool-output.jsonl" ] && [ -z "$(find "$ledger_dir/tool-output.jsonl" -maxdepth 0 -links +1 2>/dev/null)" ]
}
decide() { # action reason [delivered_bytes]
  ledger_ok || return 0
  jq -nc --arg tu "$tuid" --arg sid "$sid" --argjson ob "${original_bytes:-0}" --argjson db "${3:-${original_bytes:-0}}" --arg a "$1" --arg r "$2" \
    --arg raw "$raw" --arg sha "$raw_sha" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    '{tool_use_id: $tu, session_id: (if $sid == "" then null else $sid end), command_class: "feature-run", original_bytes: $ob, delivered_bytes: $db,
      approx_tokens: {original: (($ob / 4) | floor), delivered: (($db / 4) | floor), approximate: true}, action: $a, reason: $r,
      raw_path: (if $raw == "" then null else $raw end), raw_sha256: (if $sha == "" then null else $sha end), recorded_at: $at}' \
    >> "$ledger_dir/tool-output.jsonl" 2>/dev/null
  return 0
}
pass_through() { decide passthrough "$1"; exit 0; }

if jq -e '.tool_input.run_in_background == true or ((.tool_response | type) == "object" and (.tool_response | has("backgroundTaskId")))' <<< "$payload" >/dev/null 2>&1; then pass_through BACKGROUND; fi
jq -e '(.tool_response | type) == "object"' <<< "$payload" >/dev/null 2>&1 || pass_through NOT_BASH_SHAPE
[ "$(jq -r '.tool_response.interrupted' <<< "$payload")" != true ] || pass_through INTERRUPTED
[ "$(jq -r '.tool_response.isImage' <<< "$payload")" != true ] || pass_through IMAGE
jq -e '.tool_response | (.stdout | type) == "string" and (.stderr | type) == "string" and .interrupted == false and .isImage == false' <<< "$payload" >/dev/null 2>&1 \
  || pass_through NOT_BASH_SHAPE
stdout="$(jq -r '.tool_response.stdout' <<< "$payload")"
blocks="$(grep -c '^\[FEATURE-RESULT v1\] ' <<< "$stdout")"
[ "$blocks" != 0 ] || pass_through NO_RESULT_BLOCK
[ "$blocks" = 1 ] || pass_through MULTIPLE_RESULT_BLOCKS
case "$tuid" in ''|*[!A-Za-z0-9_-]*) pass_through INVALID_TOOL_USE_ID;; esac
block="$(awk '/^\[FEATURE-RESULT v1\] /{on=1} on{print} /^\[\/FEATURE-RESULT v1\]$/{if (on) exit}' <<< "$stdout")"
[ "$(tail -1 <<< "$block")" = '[/FEATURE-RESULT v1]' ] || pass_through UNTERMINATED_RESULT_BLOCK
wt="$(sed -n 's/^  worktree: //p' <<< "$block" | head -1)"
[ -n "$wt" ] && [ -d "$wt/$WORK_DIR" ] || pass_through WORKTREE_MISSING
ledger_dir="$wt/$WORK_DIR"
ledger_ok || exit 0   # 원장에 안전하게 쓸 수 없으면 판정을 기록할 수 없다 — 원문을 쓰지 않고 원출력을 그대로 둔다

# 명령 문자열 분석은 실행 여부를 증명하지 못한다(false && bash feature-run.sh; cat 옛-로그 처럼 건너뛴 구간이 있다). 파일 mtime 도, last-result.json 한 파일의 필드도 증거가 아니다(같은 호출이 고쳐 쓸 수 있다).
# 실행 증거 = 러너가 이 호출 중에 서로 다른 두 곳에 적은 시각이 모두 호출 시간 안일 때만 대상이다 — ① last-result.json 의 finished_at(종료 때, 에포크 초) ② run-state.json 의 updated_at(write_state, 로컬 시각 초 단위).
#   또한 러너가 적은 session_id 가 이 훅 입력의 session_id 와 같고(다른 세션의 러너 결과 제외) 그 러너 실행이 다른 호출에 이미 묶이지 않았어야 한다.
#   그리고 last-result.json 을 native-envelope.sh result 로 그린 블록이 stdout 의 블록과 같아야 한다. 옛 last-result.json 의 필드만 고쳐 쓰면 러너가 쓰는 run-state.json 의 시각이 옛 값이라 걸러진다.
# 호출 시작의 상한 = 지금 − 훅 입력 duration_ms(훅 지연만큼 늦게 잡히므로 이전 호출의 결과가 들어올 여지가 없다 — 지연이 크면 원출력 유지가 안전한 쪽). run-state 는 초 단위로 내림돼 1초만 더 허용한다.
# 증거가 없거나(run-state 를 쓰지 않고 끝난 실행 포함) 어긋나면 원출력을 그대로 둔다.
duration_ms="$(jq -r '(.duration_ms // empty) | if type == "number" then . else empty end' <<< "$payload" 2>/dev/null)"
case "$duration_ms" in ''|*[!0-9.]*) pass_through EXECUTION_NOT_PROVEN;; esac
last_result="$wt/$WORK_DIR/last-result.json"; run_state="$wt/$WORK_DIR/run-state.json"
[ -f "$last_result" ] && [ ! -L "$last_result" ] && [ -f "$run_state" ] && [ ! -L "$run_state" ] || pass_through EXECUTION_NOT_PROVEN
# 다른 Claude Code 세션이 같은 worktree 에서 돌린 러너의 결과는 이 호출의 것이 아니다 — 러너가 적은 session_id(CLAUDE_CODE_SESSION_ID)가 이 훅 입력의 session_id 와 같아야 한다(없으면 증명하지 못한다).
jq -e --arg sid "$sid" --argjson d "$duration_ms" '$sid != "" and .session_id == $sid and (.finished_at | type) == "number" and .finished_at >= (now - ($d / 1000)) and .finished_at <= now' "$last_result" >/dev/null 2>&1 || pass_through EXECUTION_NOT_PROVEN
tz="$(date +%z)"; tz_sec=$(( ${tz:0:1}1 * (10#${tz:1:2} * 3600 + 10#${tz:3:2} * 60) )) 2>/dev/null || pass_through EXECUTION_NOT_PROVEN
jq -e --argjson d "$duration_ms" --argjson off "$tz_sec" \
  '(.updated_at | strings | strptime("%Y-%m-%d %H:%M:%S") | mktime - $off) as $t | $t >= (now - ($d / 1000) - 1) and $t <= now + 1' "$run_state" >/dev/null 2>&1 || pass_through EXECUTION_NOT_PROVEN
[ "$(bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../native-envelope.sh" result "$last_result" 2>/dev/null)" = "$block" ] || pass_through EXECUTION_NOT_PROVEN

# 다른 파이프라인의 출력이 섞인 명령(git status; 러너 · 러너 || echo …)은 축약하면 러너 아닌 출력이 사라진다 — 원출력 유지
only_runner_output "$command_str" || pass_through MIXED_COMMAND

# 모델이 보는 표현을 먼저 만들고 원문보다 작을 때만 원문을 저장·교체한다. 원문 경로·크기·sha256 은 저장할 바이트(write_raw)에서 미리 정하고, 저장 뒤 다시 읽은 sha256 과 대조한다.
raw_path="$ledger_dir/tool-output/$tuid.txt"
write_raw() { jq -j '.tool_response.stdout' <<< "$payload"; jq -j 'if .tool_response.stderr == "" then empty else "\n===== stderr =====\n" + .tool_response.stderr end' <<< "$payload"; }
expected="$(write_raw | sha_of)"
raw_size="$(write_raw | wc -c | tr -d ' ')"
# 결과 블록 밖에서 남기는 필수 줄 — stdout 과 stderr 에 같은 기준을 쓴다(비용 예산 경고·멈춤은 stderr 로 나온다)
export TOOL_OUTPUT_REQUIRED_RE='\[SKILL REFERENCE\]|\[CONVENTIONS\]|\[WARN\]|\[ERROR\]|\[FAIL\]|\[STOP\]|FEATURE-NATIVE-DISPATCH|\[NATIVE_AGENT_REQUIRED\]|\[주의\]|[Pp]ermission denied|권한 거부|차단:'
required="$(awk '/^\[FEATURE-RESULT v1\] /{inb=1} inb{ if ($0 == "[/FEATURE-RESULT v1]") inb=0; next } $0 ~ ENVIRON["TOOL_OUTPUT_REQUIRED_RE"] { print }' <<< "$stdout")"
new_stdout="$block"
[ -z "$required" ] || new_stdout="$new_stdout"$'\n'"[필수 줄 — 원문 그대로]"$'\n'"$required"
new_stdout="$new_stdout"$'\n'"[원문] $raw_path ($raw_size bytes, sha256 $expected) — 전체 stdout·stderr. 위에 없는 진단이 필요하면 이 파일을 읽는다"
stderr_bytes="$(jq -j '.tool_response.stderr' <<< "$payload" | wc -c | tr -d ' ')"
replace_err=false; new_stderr=""
if [ "$stderr_bytes" -gt "$MAX_BYTES" ]; then
  replace_err=true
  required_err="$(jq -r '.tool_response.stderr' <<< "$payload" | awk '$0 ~ ENVIRON["TOOL_OUTPUT_REQUIRED_RE"] { print }')"
  [ -z "$required_err" ] || new_stderr="[필수 줄 — 원문 그대로]"$'\n'"$required_err"$'\n'
  new_stderr="$new_stderr[stderr $stderr_bytes bytes — FEATURE_TOOL_OUTPUT_MAX_BYTES($MAX_BYTES) 초과, 원문: $raw_path]"
  delivered=$(( $(printf '%s' "$new_stdout" | wc -c) + $(printf '%s' "$new_stderr" | wc -c) ))
else
  delivered=$(( $(printf '%s' "$new_stdout" | wc -c) + stderr_bytes ))
fi
[ "$delivered" -lt "${original_bytes:-0}" ] || pass_through NOT_SMALLER

[ ! -L "$ledger_dir" ] && [ ! -L "$ledger_dir/tool-output" ] && [ ! -L "$raw_path" ] && [ ! -e "$raw_path" ] || pass_through RAW_PATH_UNSAFE
# 같은 세션의 병렬 호출이 한 러너 결과를 둘 다 자기 것으로 주장하지 못하게 — 이 러너 실행(finished_at)은 처음 판정한 호출 하나에만 묶인다(다른 호출은 원출력 유지).
mkdir -p "$ledger_dir/tool-output" 2>/dev/null && [ ! -L "$ledger_dir/tool-output" ] || pass_through RAW_WRITE_FAILED
claim="$ledger_dir/tool-output/run-$(jq -r '.finished_at | tostring | gsub("[^0-9]"; "_")' "$last_result").claim"
if ! ( set -C; printf '%s' "$tuid" > "$claim" ) 2>/dev/null; then
  [ -e "$claim" ] || pass_through RAW_WRITE_FAILED
  [ "$(cat "$claim" 2>/dev/null)" = "$tuid" ] || pass_through EXECUTION_NOT_PROVEN
fi
raw="$raw_path"
{ mkdir -p "$ledger_dir/tool-output" && [ ! -L "$ledger_dir/tool-output" ] && ( set -C; write_raw > "$raw" ); } 2>/dev/null || pass_through RAW_WRITE_FAILED
raw_sha="$(sha_of < "$raw" 2>/dev/null)"
[ -n "$raw_sha" ] && [ "$raw_sha" = "$expected" ] || pass_through RAW_SHA_MISMATCH

out="$(jq -c --arg o "$new_stdout" --argjson re "$replace_err" --arg e "$new_stderr" \
  '{hookSpecificOutput: {hookEventName: "PostToolUse", updatedToolOutput: (.tool_response + {stdout: $o} + (if $re then {stderr: $e} else {} end))}}' <<< "$payload" 2>/dev/null)" \
  || pass_through RENDER_FAILED
decide replaced ALL_CONDITIONS_MET "$delivered"
printf '%s\n' "$out"
exit 0
