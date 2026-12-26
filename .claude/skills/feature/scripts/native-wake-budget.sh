#!/usr/bin/env bash
# =============================================================
# native 자동 재개의 깨우기 대기 예산 — 예산 계산, 감시 기록의 예산 판독, 깨우기 훅 등록(외부 timeout) 검사를 한 곳에서 정한다 (모델 호출 0회, 파일을 쓰지 않는다)
# 파일 경로: .claude/skills/feature/scripts/native-wake-budget.sh
# source 해서 쓴다: scripts/native-continuation.sh(시작·재사용), .claude/hooks/feature_native_wake.sh(대기 마감), scripts/lib/manage/project.sh(init 의 등록 검사가 필요 timeout 을 계산).
#
# 예산(초): wake_budget_sec = wait_max_sec(워커 대기) + lock_wait_sec(러너 락 대기) + resume_wait_sec(재개한 러너의 결과를 기다리는 시간) + wake_margin_sec(확인 주기·처리 여유)
#   마감 시각 wake_deadline_epoch = started_epoch + wake_budget_sec. 감시 기록의 limits 가 유일한 원천이다 — 훅은 러너의 환경 변수를 물려받지 않는다.
#   resume_wait_sec 는 '결과 전달을 기다리는 시간'이다. 재개한 러너·테스트·backend 호출의 실행 시간을 제한하지 않는다.
# 외부 timeout(Claude Code 가 asyncRewake 훅을 무출력으로 끝내는 시각) ≥ wake_budget_sec + WAKE_SAFETY_SEC 여야 시작한다.
# 기록 version 1(예산 필드 없음)은 그 기록을 만든 버전의 계약대로 훅 시작 뒤 WAKE_LEGACY_SEC 까지만 기다린다.
# =============================================================
WAKE_RECORD_VERSION=2
# Keep the heartbeat and full JSON checks on their original cadence. In the
# default interval only, wake early for a cheap completion hint. The caller
# must still verify the generation, state and outcome. No signal is sent.
wake_pause() { # interval capture|runner|supervisor path-or-pid
  local tick
  if [ "$1" != 2 ] || { [ "$2" = supervisor ] && [ ! -d "$3" ]; } ||
     { [ "$2" = capture ] && [ -f "$3" ]; }; then
    sleep "$1"; return
  fi
  for tick in 1 2 3 4 5 6 7 8; do
    case "$2" in
      capture) [ ! -f "$3" ] || return 0;;
      runner) kill -0 "$3" 2>/dev/null || return 0;;
      supervisor) [ -d "$3" ] || return 0;;
    esac
    sleep 0.25 || return 1
  done
}
WAKE_RESUME_WAIT_DEFAULT=7200
WAKE_MARGIN_SEC=120
WAKE_SAFETY_SEC=30
WAKE_LEGACY_SEC=4000
WAKE_TIMEOUT_MAX=2147483   # 지원 상한(초): ms 로 바꿔도 32비트 부호 정수 안에 드는 값. Claude Code 문서에는 최대값이 없다

wake_int_ok() { # 앞자리 0 없는 1..WAKE_TIMEOUT_MAX 정수
  [[ "${1:-}" =~ ^[1-9][0-9]{0,6}$ ]] && [ "$1" -le "$WAKE_TIMEOUT_MAX" ]
}
wake_budget_sum() { # wait lock resume → 예산. 지원 범위를 넘으면 1
  wake_int_ok "$1" && wake_int_ok "$2" && wake_int_ok "$3" || return 1
  local sum=$(( $1 + $2 + $3 + WAKE_MARGIN_SEC ))
  [ $(( sum + WAKE_SAFETY_SEC )) -le "$WAKE_TIMEOUT_MAX" ] || return 1
  printf '%s' "$sum"
}

# 감시 기록 한 번 읽기 → \x1f 로 나눈 한 줄: phase generation heartbeat_epoch supervisor_pid supervisor_lstart contract deadline budget wait lock resume hook_timeout
#   contract: v2 | legacy | invalid:<사유>. hook_timeout 은 감시를 시작할 때 검사한 그 도구의 외부 timeout(검사하지 않았으면 빈 값) — 그 뒤 설정이 바뀔 수 있어 훅은 마감의 근거로 쓰지 않는다. 감시자가 아직 뜨지 않은 기록(STARTING)의 heartbeat 는 시작 시각이다. JSON 을 읽지 못하면 1.
wake_record_read() { # rec [tool]
  jq -er --arg tool "${2:-}" --argjson max "$WAKE_TIMEOUT_MAX" --argjson safety "$WAKE_SAFETY_SEC" --argjson v "$WAKE_RECORD_VERSION" '
    def sec: type == "number" and . == floor and . > 0 and . <= $max;
    def epoch: type == "number" and . == floor and . > 0;
    if type != "object" then error("not an object") else . end
    | (.limits | if type == "object" then . else {} end) as $l
    | (if ((.generation | type) != "string") or .generation == "" then "invalid:generation 없음"
       elif ([$l.wait_max_sec, $l.lock_wait_sec] | all(.[]; sec) | not) then "invalid:limits.wait_max_sec·lock_wait_sec 가 유한한 양의 정수가 아님"
       elif .version == 1 and ($l | has("wake_budget_sec") | not) then "legacy"
       elif .version != $v then "invalid:지원하지 않는 기록 version \(.version)"
       elif ([$l.resume_wait_sec, $l.wake_margin_sec, $l.wake_budget_sec] | all(.[]; sec) | not) then "invalid:limits 의 재개 결과 대기·여유·예산이 유한한 양의 정수가 아님"
       elif $l.wake_budget_sec != ($l.wait_max_sec + $l.lock_wait_sec + $l.resume_wait_sec + $l.wake_margin_sec) then "invalid:wake_budget_sec 가 구성 값의 합과 다름"
       elif $l.wake_budget_sec + $safety > $max then "invalid:wake_budget_sec 가 지원 범위를 넘음"
       elif (.started_epoch | epoch | not) or $l.wake_deadline_epoch != .started_epoch + $l.wake_budget_sec then "invalid:wake_deadline_epoch 가 시작 시각 + 예산과 다름"
       else "v2" end) as $c
    | ($l.hook_timeout_sec | if type == "object" then .[$tool] else null end) as $h
    | [(.phase // ""), (.generation // ""), (.supervisor.heartbeat_epoch // .started_epoch // 0), (.supervisor.pid // ""), (.supervisor.lstart // ""), $c,
       ($l.wake_deadline_epoch // ""), ($l.wake_budget_sec // ""), ($l.wait_max_sec // ""), ($l.lock_wait_sec // ""), ($l.resume_wait_sec // ""),
       (if ($h | sec) then $h else "" end)]
    | map(tostring | gsub("[\\x00-\\x1f]"; " ")) | join("\u001f")' "$1" 2>/dev/null
}

# ---------- 깨우기 훅 등록 검사 ----------
wake_managed_files() { # 관리 설정 파일(있는 것만). FEATURE_CLAUDE_MANAGED_DIR 는 시험용 위치 재지정
  local d="${FEATURE_CLAUDE_MANAGED_DIR:-}" f
  if [ -z "$d" ]; then case "$(uname -s)" in Darwin) d="/Library/Application Support/ClaudeCode";; *) d=/etc/claude-code;; esac; fi
  for f in "$d/managed-settings.json" "$d"/managed-settings.d/*.json; do [ ! -f "$f" ] || printf '%s\n' "$f"; done
}
# 훅 command(셸 형식)가 실행할 파일 하나 → 절대 경로. 셸이 실제로 그 파일 하나로 해석하는 아래 형태만 받고 그 밖은 1 (존재·실행 권한은 호출부가 본다)
#   [bash ]경로 — 경로는 전체 큰따옴표, 전체 작은따옴표(변수 없이), 변수만 큰따옴표("$CLAUDE_PROJECT_DIR"/…), 따옴표 없음 중 하나.
#   맨 앞의 $CLAUDE_PROJECT_DIR·$HOME({} 포함)만 확장하고, 따옴표 없는 ~/ 는 HOME 이다. 따옴표 없는 변수의 값에 공백·glob 문자가 있으면 셸이 단어를 나누므로 받지 않는다.
wake_command_file() { # project-root command
  local w="${2#bash }" form=plain body var="" rest val="" sq="'" vars='\$(CLAUDE_PROJECT_DIR|HOME)|\$\{(CLAUDE_PROJECT_DIR|HOME)\}'
  local re_dq='^"([^"\`]*)"$' re_sq="^'([^']*)'\$" re_var="^\"($vars)\"(/.*)\$" re_head="^($vars)(/.*)\$" bad='[][:space:]["\$`;&|<>()*?{}~#!]'
  if [[ "$w" =~ $re_sq ]]; then
    body="${BASH_REMATCH[1]}"; [[ "$body" == /* ]] || return 1
    printf '%s' "$body"; return 0
  fi
  if [[ "$w" =~ $re_dq ]]; then form=quoted; body="${BASH_REMATCH[1]}"
  elif [[ "$w" =~ $re_var ]]; then form=var-quoted; body="${BASH_REMATCH[1]}${BASH_REMATCH[4]}"
  else body="$w"; fi
  if [[ "$body" =~ $re_head ]]; then var="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"; rest="${BASH_REMATCH[4]}"
  elif [ "$form" = plain ] && [[ "$body" == "~/"* ]]; then val="${HOME:-}"; rest="${body#\~}"
  else rest="$body"; fi
  [[ "$rest" == /* ]] || return 1
  if [ "$form" = quoted ]; then [[ "$rest" != *'$'* ]] || return 1
  else [[ ! "$rest" =~ $bad ]] && [[ "$rest" != *"$sq"* ]] || return 1; fi
  case "$var" in CLAUDE_PROJECT_DIR) val="$1";; HOME) val="${HOME:-}";; esac
  [ -z "$var" ] || [ "$form" != plain ] || [[ "$val" != *[[:space:]*?\\[]* ]] || return 1
  [[ "$val$rest" == /* ]] || return 1
  printf '%s' "$val$rest"
}
# 이 프로젝트의 세션이 실행할 feature_native_wake.sh 등록을 도구별로, 다음 입력 알림(UserPromptSubmit feature_continuation_notice.sh) 등록을 따로 모은다 →
#   {blocked, files, tools:{Agent|SendMessage:{timeout, rows:[{source, matcher, timeout, problem}]}}, notice:{ok, rows}}
#   알림 훅은 일반 텍스트를 stdout 으로 낸다. Claude Code 는 이것을 동기 훅일 때만 세션에 싣는다(async 면 JSON 필드만 전달) — async·asyncRewake 는 유효로 세지 않는다.
#   timeout = 유효한 등록의 최솟값(같은 명령이 여러 설정에 있으면 한 번만 실행되고 어느 쪽 timeout 이 쓰이는지는 문서에 없다). 유효한 등록이 없으면 null.
#   matcher 해석(Claude Code 문서): 빈 값·"*" = 전부, 영숫자 _ - 공백 , | 뿐이면 목록의 정확 일치, 그 밖은 정규식. 공통 문법 밖의 정규식·if·args·확정할 수 없는 command 는 유효로 세지 않는다.
#   볼 수 없는 것: --settings 로 준 설정, MDM·서버가 내려 준 관리 설정, 플러그인 훅.
wake_hooks_inspect() { # project-root [registrations] — registrations 면 훅 파일(유무·권한·내용)은 보지 않는다(init 은 위임 파일을 따로 검사한다)
  local root="$1" files="${2:-}" user_dir="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}" f src entries="" cmds="{}" cmd file problem
  while IFS=$'\t' read -r src f; do
    [ -f "$f" ] || continue
    if ! jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
      jq -cn --arg f "$f" '{blocked:("설정 파일을 읽을 수 없다: " + $f), files:[$f], tools:{Agent:{timeout:null, rows:[]}, SendMessage:{timeout:null, rows:[]}}, notice:{ok:false, rows:[]}}'; return 0
    fi
    entries="$entries$(jq -c --arg s "$src" --arg f "$f" '{src:$s, file:$f, data:{hooks, disableAllHooks, allowManagedHooksOnly}}' "$f")"$'\n'
  done < <(wake_managed_files | sed $'s/^/managed\t/'
    printf '%s\t%s\n' local "$root/.claude/settings.local.json" project "$root/.claude/settings.json" user "$user_dir/settings.json")
  while IFS= read -r cmd; do
    file="$(wake_command_file "$root" "$cmd")"; problem=""
    case "$file" in
      /*/feature_native_wake.sh)
        # 공용 런타임 프로젝트의 훅 파일은 위임 파일이다 — 실제 훅은 피처가 결속된 버전의 것이라 이 파일에는 계약 표시가 없다
        if [ "$files" = registrations ]; then :
        elif [ ! -x "$file" ]; then problem="훅 파일이 없거나 실행 권한이 없다: $file"
        elif sed -n 2p "$file" | grep -q '^# feature-skill 훅 위임'; then :
        elif ! grep -q '^WAKE_HOOK_CONTRACT=2$' "$file"; then problem="요청별 예산을 읽지 않는 구버전 훅이다: $file — 프로젝트 사본의 훅이다. feature-skill init 으로 공용 런타임으로 옮기면 위임 파일로 바뀐다"; fi;;
      /*/feature_continuation_notice.sh) [ -x "$file" ] || [ "$files" = registrations ] || problem="훅 파일이 없거나 실행 권한이 없다: $file";;
      *) problem="command 를 셸이 훅 파일 하나로 해석하는지 확정할 수 없다(따옴표·공백 확인) — \"\$CLAUDE_PROJECT_DIR\"/.claude/hooks/feature_native_wake.sh 처럼 적는다"
        case "$cmd" in *feature_continuation_notice.sh*) problem="${problem//feature_native_wake.sh/feature_continuation_notice.sh}";; esac;;
    esac
    cmds="$(jq -c --arg c "$cmd" --arg p "$problem" '.[$c] = $p' <<< "$cmds")"
  done < <(jq -r '(.data.hooks | (.PostToolUse[]?.hooks[]?.command? | strings | select(contains("feature_native_wake.sh"))), (.UserPromptSubmit[]?.hooks[]?.command? | strings | select(contains("feature_continuation_notice.sh")))) | select(contains("\n") | not)' <<< "$entries" | sort -u)
  jq -cs --argjson cmds "$cmds" --argjson max "$WAKE_TIMEOUT_MAX" '
    def matches($tool): (. // "") as $m
      | if ($m | type) != "string" then "unknown"
        elif $m == "" or $m == "*" then "yes"
        elif $m | test("^[A-Za-z0-9_, |-]+$") then (if [$m | splits("[|,]") | gsub("^ +| +$"; "")] | any(. == $tool) then "yes" else "no" end)
        elif $m | test("^[A-Za-z0-9_ ,|^$.*+?()-]+$") then (try (if $tool | test($m) then "yes" else "no" end) catch "unknown")
        else "unknown" end;
    def row_problem($mode_problem):
      if .type != "command" then "type 이 command 가 아니다"
      elif $mode_problem != null then $mode_problem
      elif (.if // null) != null or (.args // null) != null or ((.shell // "bash") != "bash") then "if·args·shell 조건이 있어 실행 여부를 확정할 수 없다"
      elif (.timeout | type) as $t | (has("timeout") and ($t != "number" or .timeout <= 0)) then "timeout 이 양수가 아니다"
      elif has("timeout") and .timeout > $max then "timeout 이 지원 범위(\($max))를 넘는다"
      elif ($cmds[.command] // "command 를 확정할 수 없다") != "" then ($cmds[.command] // "command 를 확정할 수 없다")
      else null end;
    . as $all
    | ([.[] | select(.src == "managed") | .data] ) as $managed
    | (any($managed[]; .allowManagedHooksOnly == true)) as $only
    | ([$managed[], (.[] | select(.src != "managed") | .data)] | [.[] | .disableAllHooks | booleans] | first) as $off
    | (if $only then map(select(.src == "managed")) else . end) as $use
    | {blocked: (if $off == true then "disableAllHooks 가 켜져 있어 훅이 실행되지 않는다"
                 elif $only then "관리 설정의 allowManagedHooksOnly 때문에 프로젝트 훅이 실행되지 않는다" else null end),
       files: [$all[].file],
       tools: ([("Agent", "SendMessage") as $tool
         | [$use[] | .file as $file | .data.hooks.PostToolUse[]? | .matcher as $m | ($m | matches($tool)) as $hit | select($hit != "no")
            | .hooks[]? | select(((.command? // "") | type) == "string" and ((.command? // "") | contains("feature_native_wake.sh")))
            | {source:$file, matcher:($m // ""), timeout:(if has("timeout") then .timeout else 600 end),
               problem:(if $hit == "unknown" then "matcher 가 \($tool) 에 맞는지 확정할 수 없다"
                 else row_problem(if .async != true or .asyncRewake != true then "async·asyncRewake 가 둘 다 true 가 아니다" else null end) end)}] as $rows
         | {key:$tool, value:{rows:$rows,
             timeout:(if any($rows[]; (.problem // "") | test("^async|^timeout")) then null else ([$rows[] | select(.problem == null) | .timeout] | min) end)}}] | from_entries),
       notice: ([$use[] | .file as $file | .data.hooks.UserPromptSubmit[]?.hooks[]?
            | select((.command? // "") | type == "string" and contains("feature_continuation_notice.sh"))
            | {source:$file, problem:row_problem(if any(.async, .asyncRewake; . != null and . != false) then "async 등록이라 일반 텍스트 출력이 세션에 전달되지 않는다 — async·asyncRewake 를 지운다" else null end)}]
         | {rows:., ok:(any(.[]; .problem == null) and all(.[]; (.problem // "") | test("^async|^timeout") | not))})}' <<< "$entries"
}
wake_hooks_problem() { # inspect-json 필요-timeout → 문제 한 줄(없으면 무출력)
  jq -r --argjson need "$2" '
    def rows: if (.rows | length) == 0 then "등록 없음" else (.rows | map("\(.source) matcher \"\(.matcher)\" timeout \(.timeout | tojson)\(if .problem then " [" + .problem + "]" else "" end)") | join(", ")) end;
    (if .blocked then .blocked else empty end),
    (.tools | to_entries[]
      | if .value.timeout == null then "PostToolUse(\(.key)) feature_native_wake.sh 등록(async·asyncRewake·timeout \($need) 이상)이 유효하지 않다 — 감지: \(.value | rows)"
        elif .value.timeout < $need then "PostToolUse(\(.key)) feature_native_wake.sh 등록의 timeout \(.value.timeout) 이 필요한 \($need) 보다 짧다 — 감지: \(.value | rows)"
        else empty end),
    (if .notice.ok then empty else "UserPromptSubmit feature_continuation_notice.sh 등록(동기, 조건 없음)이 유효하지 않다 — 감지: \(if (.notice.rows | length) == 0 then "등록 없음" else (.notice.rows | map("\(.source)\(if .problem then " [" + .problem + "]" else "" end)") | join(", ")) end)" end)' <<< "$1"
}
