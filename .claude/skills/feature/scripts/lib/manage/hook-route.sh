#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/hook-route.sh — 훅 이벤트가 가리키는 피처의 런타임 디렉터리를 고른다. 이벤트를 버전에 대응시키는 곳은 여기뿐이다
# scripts/feature-skill.sh 만 source 한다(lib/binding.sh·manage/select.sh 뒤에). 정의와 상수뿐이고, 읽기만 한다.
# 고르는 근거는 이벤트에 적힌 식별자다 — 최근 요청·유일한 pending 같은 시점으로 추측하지 않는다. 여기서는 식별자의 위치만 찾고, 결속·신원 검사는 고른 버전의 훅이 그대로 다시 한다.
#   Agent·SendMessage(호출 전후·깨우기)  입력 첫 줄의 요청 경로 → 그 요청의 worktree_root 의 결속
#   SubagentStop · SubagentHandback      그 Agent 전사에서 마지막으로 받은 인계 프롬프트의 요청 줄(Handback 은 줄이 없으면 기본 버전)
#     폐기된 실행의 늦은 SubagentStop만 결속 버전도 검증한 뒤 기본 버전의 종료 전용 판독으로 보낸다. 일반 이벤트·결속은 바꾸지 않는다.
#   이어가기 알림                        색인된 기록의 runtime_id 마다 하나
#   SessionStart(compact) · PreCompact   세션에 결속된 진행 중 피처의 버전마다 하나
#   Bash 출력                            유일한 [FEATURE-RESULT v1] 블록의 worktree 줄
# 식별자가 없는 이벤트는 아무것도 고르지 않는다. 요청 줄·요청 경로 모양·결과 블록의 worktree 줄·결속 형식은 진입점과 모든 버전이 공유하는 규약이라 호환되게만 늘린다.
# =============================================================
HOOK_ROUTE_ROLE_RE='^feature-(designer|validator|worker|reviewer|fixer)(-[0-9a-f]{12})?$'
HOOK_ROUTE_HANDBACK_RE='^feature-(validator|worker|reviewer)(-[0-9a-f]{12})?$'
HOOK_ROUTE_REQUEST_RE='^/.*/native-agent/requests/native-[A-Za-z0-9-]+\.json$'
HOOK_UNRESOLVED=""   # 피처를 가리키는데 버전을 정하지 못한 것: "<native 디렉터리>\t<요청>\t<사유>" 줄(모르는 칸은 -)
HOOK_ROUTE_CHOSEN=""
HOOK_ROUTE_NATIVE_TERMINAL_ONLY=0   # 선택한 native 훅을 결과 수용 없는 종료 판독으로만 실행한다
HOOK_ROUTE_OK=""      # 이 이벤트에서 이미 전체 검증을 통과한 버전 디렉터리
HOOK_ROUTE_BAD=""     # 통과하지 못한 버전 디렉터리: "<디렉터리>\t<사유>" 줄 — 같은 버전을 다시 검증하지 않는다

hook_file() { # runtime-dir hook-name → stdout: 그 버전의 훅 구현
  case "$2" in
    tool-output.sh|precompact.sh) printf '%s\n' "$1/scripts/hooks/$2" ;;
    *) printf '%s\n' "$1/hooks/$2" ;;
  esac
}

_hook_runtime_check() { # runtime-dir → 0 이면 훅 구현을 실행해도 된다(이벤트당 버전마다 전체 검증은 한 번). 1 이면 HOOK_RUNTIME_DETAIL
  case "$HOOK_ROUTE_OK" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  case "$HOOK_ROUTE_BAD" in *$'\n'"$1"$'\t'*)
    HOOK_RUNTIME_DETAIL="${HOOK_ROUTE_BAD#*$'\n'"$1"$'\t'}"; HOOK_RUNTIME_DETAIL="${HOOK_RUNTIME_DETAIL%%$'\n'*}"; return 1 ;;
  esac
  if release_verify "$1" && [ -f "$(hook_file "$1" "${2:-}")" ]; then HOOK_ROUTE_OK="$HOOK_ROUTE_OK$1"$'\n'; return 0; fi
  HOOK_RUNTIME_DETAIL="RUNTIME_VERSION_INVALID: ${RELEASE_DETAIL:-$(hook_file "$1" "${2:-}") 가 없다} ($1)"
  HOOK_ROUTE_BAD="$HOOK_ROUTE_BAD$1"$'\t'"$HOOK_RUNTIME_DETAIL"$'\n'
  return 1
}

_hook_unresolved() { # native-dir request reason
  local dir="$1"
  [ -n "$dir" ] && [ -d "$dir" ] || dir=-
  HOOK_UNRESOLVED="$HOOK_UNRESOLVED$dir"$'\t'"${2:--}"$'\t'"$(printf '%s' "$3" | tr '\t\n' '  ')"$'\n'
}

_hook_bound_runtime() { # worktree hook-name → stdout: 결속된 버전의 디렉터리 | 사유(반환 1). 선택 함수들은 실패하면 exit 하므로 서브셸에서 부른다
  (
    [ -d "$1" ] || { echo "피처 worktree 가 없다: $1"; exit 1; }
    binding_read "$1" || { binding_invalid_message; exit 1; }
    [ -n "$BINDING_JSON" ] || { binding_missing_message "$1"; exit 1; }
    _select_bound
    printf '%s\n' "$SELECT_DIR"
  ) 2>&1
}

_hook_route_worktree() { # hook-name worktree native-dir request [terminal-only] → 고른 디렉터리를 낸다(이미 낸 것은 다시 내지 않는다). 정하지 못하면 1
  local answer
  if ! answer="$(_hook_bound_runtime "$2" "$1")"; then _hook_unresolved "$3" "$4" "${answer#"[FAIL] "}"; return 1; fi
  _hook_runtime_check "$answer" "$1" || { _hook_unresolved "$3" "$4" "$HOOK_RUNTIME_DETAIL"; return 1; }   # 훅 구현을 실행하기 전에 버전 전체를 확인한다
  if [ "${5:-}" = terminal-only ]; then
    local current
    current="$(_hook_default_runtime)" || { _hook_unresolved "$3" "$4" "기본 버전이 없다: $STORE_HOME/current"; return 1; }
    if [ "$answer" != "$current" ]; then
      _hook_runtime_check "$current" "$1" || { _hook_unresolved "$3" "$4" "$HOOK_RUNTIME_DETAIL"; return 1; }
      # 구버전은 moved pending을 읽지 못할 수 있다. 신원·폐기 상태는 최신 훅이
      # 요청 잠금 안에서 다시 검사하며, 이 모드에서는 RESULT_READY로 전이하지 않는다.
      answer="$current"; HOOK_ROUTE_NATIVE_TERMINAL_ONLY=1
    fi
  fi
  case "$HOOK_ROUTE_CHOSEN" in *$'\n'"$answer"$'\n'*) return 0 ;; esac
  HOOK_ROUTE_CHOSEN="$HOOK_ROUTE_CHOSEN$answer"$'\n'
  printf '%s\n' "$answer"
}

_hook_route_request() { # hook-name request-path [SubagentStop]
  local root="" native=""
  if [[ "$2" =~ $HOOK_ROUTE_REQUEST_RE ]]; then
    native="$(dirname "$(dirname "$2")")"
    root="$(jq -r '.worktree_root // empty' "$2" 2>/dev/null)" || root=""
  fi
  if [ -z "$root" ]; then _hook_unresolved "$native" "$2" "요청 파일이 없거나 읽을 수 없다: $2"; return 1; fi
  local mode=""
  if [ "$1" = feature_native_agent.sh ] && [ "${3:-}" = SubagentStop ] &&
     jq -e '.state=="ABANDONED" and (.abandoned_from_state=="DISPATCHING" or .abandoned_from_state=="DISPATCHED")' "$2" >/dev/null 2>&1; then mode=terminal-only; fi
  _hook_route_worktree "$1" "$root" "$native" "$2" "$mode"
}

_hook_default_runtime() { # → 시작점이 이미 고른 기본 버전. 실행 중 current를 다시 읽지 않는다.
  if [ "$FEATURE_LAYOUT" = shared ]; then printf '%s\n' "$FEATURE_SKILL_DIR"; else store_current; fi
}

_hook_route_default() { # → 검증한 기본 버전
  local dir
  dir="$(_hook_default_runtime)" || { _hook_unresolved "" "" "기본 버전이 없다: $STORE_HOME/current"; return 0; }
  _hook_runtime_check "$dir" "$1" || { _hook_unresolved "" "" "$HOOK_RUNTIME_DETAIL"; return 0; }
  printf '%s\n' "$dir"
}

_hook_transcript_request() { # agent-transcript → stdout: 그 Agent 가 마지막으로 받은 인계 프롬프트의 요청 경로(없으면 빈 값)
  [ -f "$1" ] || return 0
  # 전사는 크고 마지막 줄은 쓰는 중일 수 있다 — 표식이 든 줄만 골라 줄마다 따로 읽는다
  grep -F 'FEATURE-NATIVE-REQUEST /' "$1" | jq -Rr 'fromjson? | select(.type == "user" and (.message.content | type) == "string") | .message.content
    | split("\n") | map(select(startswith("FEATURE-NATIVE-REQUEST /"))) | first // empty | ltrimstr("FEATURE-NATIVE-REQUEST ")' | tail -1
}

_hook_route_agent() { # hook-name payload-file — Agent·SendMessage 호출 전후, SubagentStop, SubagentHandback
  local event tool called line transcript agent_transcript agent_id agent_type request
  {
    IFS= read -r event; IFS= read -r tool; IFS= read -r called; IFS= read -r line
    IFS= read -r transcript; IFS= read -r agent_transcript; IFS= read -r agent_id; IFS= read -r agent_type
  } < <(jq -r '((.tool_input | objects) // {}) as $in
      | .hook_event_name, .tool_name, $in.subagent_type, ([$in.prompt, $in.message, $in.content] | map(strings) | first), .transcript_path, .agent_transcript_path, .agent_id, .agent_type
      | if type == "string" then split("\n")[0] // "" else "" end' "$2" 2>/dev/null)
  case "$event:$tool" in
    PreToolUse:Agent|PreToolUse:SendMessage)
      case "$line" in
        "FEATURE-NATIVE-DISPATCH "*) _hook_route_request "$1" "${line#FEATURE-NATIVE-DISPATCH }" ;;
        *) if [ "$tool" = Agent ] && [[ "$called" =~ $HOOK_ROUTE_ROLE_RE ]]; then _hook_route_default "$1"; fi ;;
      esac ;;
    PostToolUse:Agent|PostToolUse:SendMessage)
      case "$line" in
        "FEATURE-NATIVE-REQUEST "*) _hook_route_request "$1" "${line#FEATURE-NATIVE-REQUEST }" ;;
        "FEATURE-NATIVE-DISPATCH "*) _hook_route_request "$1" "${line#FEATURE-NATIVE-DISPATCH }" ;;
      esac ;;
    PreToolUse:SubagentHandback)
      [[ "$agent_type" =~ $HOOK_ROUTE_HANDBACK_RE ]] || return 0
      request="$(_hook_transcript_request "${agent_transcript:-${transcript%.jsonl}/subagents/agent-$agent_id.jsonl}")"
      if [ -n "$request" ]; then _hook_route_request "$1" "$request"; else _hook_route_default "$1"; fi ;;
    SubagentStop:*)
      [[ "$agent_type" =~ $HOOK_ROUTE_ROLE_RE ]] || return 0
      request="$(_hook_transcript_request "$agent_transcript")"
      if [ -n "$request" ]; then _hook_route_request "$1" "$request" SubagentStop
      else _hook_unresolved "" "" "끝난 $agent_type Agent 의 전사에서 요청을 찾지 못했다: ${agent_transcript:-전사 경로 없음}"; fi ;;
  esac
}

_hook_route_runtime() { # hook-name runtime-id native-dir request → 그 id 의 버전 디렉터리를 낸다(이미 낸 것은 다시 내지 않는다). 정하지 못하면 1
  local dir
  if [[ ! "$2" =~ ^([0-9a-f]{40}|[0-9a-f]{64})-[a-z0-9]+-[a-z0-9_]+$ ]]; then _hook_unresolved "$3" "$4" "기록의 런타임 id 가 버전 id 모양이 아니다: $2"; return 1; fi
  dir="$(cd "$STORE_HOME/versions/$2" 2>/dev/null && pwd -P)" || { _hook_unresolved "$3" "$4" "RUNTIME_VERSION_MISSING: 기록의 런타임 $2 가 설치돼 있지 않다($STORE_HOME)"; return 1; }
  _hook_runtime_check "$dir" "$1" || { _hook_unresolved "$3" "$4" "$HOOK_RUNTIME_DETAIL"; return 1; }
  case "$HOOK_ROUTE_CHOSEN" in *$'\n'"$dir"$'\n'*) return 0 ;; esac
  HOOK_ROUTE_CHOSEN="$HOOK_ROUTE_CHOSEN$dir"$'\n'
  printf '%s\n' "$dir"
}

_hook_route_notice() { # hook-name — 색인된 기록을 그 기록의 runtime_id 로 나눠 각 버전이 자기 기록만 처리하게 한다
  local file record runtime request native seen=$'\n'
  for file in "${CLAUDE_PROJECT_DIR:-.}"/.agent-work/native-continuations/*.path; do
    [ -f "$file" ] || continue
    record="$(head -1 "$file")"; [ -f "$record" ] || continue
    { IFS= read -r runtime; IFS= read -r request; } < <(jq -r '.runtime_id // "", .request_path // ""' "$record" 2>/dev/null)
    [ -n "$runtime" ] || continue
    case "$seen" in *$'\n'"$runtime"$'\n'*) continue ;; esac
    seen="$seen$runtime"$'\n'
    native=""; [[ "$request" =~ $HOOK_ROUTE_REQUEST_RE ]] && native="$(dirname "$(dirname "$request")")"
    _hook_route_runtime "$1" "$runtime" "$native" "$request" || true
  done
}

_hook_project_work_dir() { # project-dir → stdout: 프로젝트 설정의 WORK_DIR. 설정은 프로젝트·기록된 원본·main working tree 순서로 찾는다
  local origin common root
  origin="$(_feature_paths_recorded "$1/.agent-work/runtime.json" origin_root)" || origin=""
  common="$(_feature_paths_common_dir "$1")" || common=""
  for root in "$1" "$origin" "${common%/*}"; do
    [ -n "$root" ] && [ -f "$root/.claude/feature/config.sh" ] || continue
    _select_work_dir "$root/.claude/feature/config.sh" "$root"
    return
  done
  printf '%s\n' "${WORK_DIR:-.agent-work}"
}

_hook_route_compaction() { # hook-name payload-file
  local source_kind session project trees tree work_dir
  [ "${FEATURE_ROLE_CHILD:-}" != 1 ] || return 0
  { IFS= read -r source_kind; IFS= read -r session; } < <(jq -r '.source // "", .session_id // ""' "$2" 2>/dev/null)
  [ "$1" = precompact.sh ] || [ "$source_kind" = compact ] || return 0
  [ -n "$session" ] || return 0
  project="${CLAUDE_PROJECT_DIR:-$PWD}"
  source "$FEATURE_SKILL_DIR/scripts/lib/parent-usage.sh"
  trees="$(_parent_usage_feature_worktrees "$project" | sed 1d)"   # 첫 줄은 인자 자신이다
  [ -n "$trees" ] || return 0
  work_dir="$(_hook_project_work_dir "$project")" || { _hook_unresolved "" "" "프로젝트 설정에서 WORK_DIR 을 평가하지 못했다: $project"; return 0; }
  export WORK_DIR="$work_dir"   # 고른 버전의 복구 스크립트는 설정을 읽지 않고 환경의 이 값을 쓴다
  while IFS= read -r tree; do
    work_dir="$(_parent_usage_wd "$tree")"
    parent_usage_session_bound "$work_dir" "$session" || continue
    [ "$(jq -r '.status // ""' "$work_dir/run-state.json" 2>/dev/null)" != FINALIZED ] || continue
    _hook_route_worktree "$1" "$tree" "$work_dir/native-agent" "" || true
  done <<< "$trees"
}

_hook_route_output() { # hook-name payload-file
  local tree
  grep -qF '[FEATURE-RESULT v1]' "$2" || return 0
  tree="$(jq -r 'select(.tool_name == "Bash") | .tool_response | objects | .stdout | strings' "$2" 2>/dev/null | awk '
    /^\[FEATURE-RESULT v1\] / { blocks++; on = 1; next }
    on && sub(/^  worktree: /, "") { tree = $0; on = 0 }
    END { if (blocks == 1) print tree }')"
  # 로그를 출력한 명령에도 결과 블록이 있을 수 있다 — 결속된 worktree 를 가리킬 때만 피처의 이벤트다
  [ -n "$tree" ] && [ -e "$tree/.agent-work/runtime.json" ] || return 0
  _hook_route_worktree "$1" "$tree" "" "" || true
}

hook_route() { # hook-name payload-file → stdout: 그 훅을 실행할 런타임 디렉터리(한 줄에 하나, 없으면 출력 없음). 정하지 못한 것은 HOOK_UNRESOLVED
  HOOK_ROUTE_NATIVE_TERMINAL_ONLY=0
  HOOK_UNRESOLVED=""; HOOK_ROUTE_CHOSEN=$'\n'; HOOK_ROUTE_OK=$'\n'; HOOK_ROUTE_BAD=$'\n'
  case "$1" in
    feature_native_agent.sh|feature_native_wake.sh) _hook_route_agent "$1" "$2" ;;
    feature_continuation_notice.sh) _hook_route_notice "$1" ;;
    compact_recovery.sh|precompact.sh) _hook_route_compaction "$1" "$2" ;;
    tool-output.sh) _hook_route_output "$1" "$2" ;;
  esac
  return 0
}
