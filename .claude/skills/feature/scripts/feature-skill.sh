#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/feature-skill.sh — 공용 런타임 관리 명령(설치된 저장소에서는 bin/feature-skill 이 기본 버전의 이 파일을 실행한다)
#   feature-skill update [--source <소스 저장소>] [--runtime-dir <dir>] [--replace-entry] [ref]   커밋을 버전으로 설치하고 기본으로 전환(ref 기본값 main)
#   feature-skill init [--plan] [--replace-modified] [project]                                     프로젝트를 공용 런타임용으로 준비한다(없는 파일만 만든다). --plan 은 할 일만 출력한다
#                                                                                                  종전 설치(프로젝트 사본)는 옮긴다(lib/manage/migrate.sh). --replace-modified 는 고친 관리 파일도 보관하고 옮긴다
#   feature-skill rollback [version]                                                               설치된 버전으로 기본 전환(기본값은 직전 기본 버전)
#   feature-skill status [--json]                                                                  읽기 전용 조회(저장소 안에서 실행하면 그 프로젝트의 상태도)
#   feature-skill watch [--json | --work-dir <dir> --project <path>]                               Feature Watch 앱 열기 · 관찰 스냅숏 JSON · 사용자 WORK_DIR 기록(lib/manage/watch.sh)
#   feature-skill rebind --feature <id> [--apply]                                                  멈춘 피처의 결속을 이 명령을 실행한 버전으로 옮긴다(lib/manage/rebind.sh). --apply 가 없으면 조회만 한다
#   진입점이 쓰는 명령(버전을 고르기만 하고 — lib/manage/select.sh — 고른 버전의 프로그램으로 이 프로세스를 바꾼다):
#   feature-skill entry [--skill feature|feature-patch] [--feature <id>]   skill_dir= · layout= · runtime= (feature-patch 면 document= 도) 줄을 낸다
#   feature-skill run <feature-run.sh 인자>                                러너 실행
#   feature-skill exec <스크립트> [인자]                                   그 버전의 단독 실행 스크립트 하나(MANAGE_EXEC_SCRIPTS)를 실행
#   feature-skill hook <훅 파일 이름>                                      프로젝트의 위임 훅이 부른다 — 입력(stdin)의 이벤트가 가리키는 버전의 훅을 실행한다(lib/manage/hook-route.sh)
#   feature-skill wait <감시 기록> <generation>                            후속 대기 — 기록의 요청이 결속된 버전을 검증한 뒤 그 버전의 깨우기 훅으로 기다린다(러너가 안내한다)
#   feature-skill.sh build-release --tree <dir> --source-repo <repo> --commit <sha> --bin <dir> --dest <dir>   내부용: 내보낸 트리가 자기 버전을 조립한다
#   feature-skill.sh source-default <소스 체크아웃>   내부용(install.sh): 소스 저장소 기록이 없을 때만 적는다
# 버전 저장소의 상태는 lib/manage/store.sh 가, 프로젝트에 쓰는 것과 프로젝트의 상태는 lib/manage/project.sh 가(종전 설치의 이관은 lib/manage/migrate.sh), 버전 디렉터리의 형식은 lib/release.sh 가 안다.
# 이 프로세스는 프로젝트 설정을 읽지 않는다(bootstrap.sh 를 source 하지 않는다) — 설정 값이 필요하면 자식 프로세스에서 평가한다.
# 시작할 때 자기 버전을 전수 검증하지 않는다 — 기본 버전이 손상된 상태를 status 로 알리고 rollback·update 로 벗어나는 명령이다.
# 종료 코드: 0 성공(status 는 불일치 없음), 1 실패, 2 status 가 불일치를 알림 · init 이 진행 중인 피처 때문에 이관을 미룸(MIGRATION_HELD) · rebind --apply 가 보류됨
# =============================================================
set -uo pipefail
_manage_scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for _manage_lib in paths runtime-artifact release binding watch-register manage/store manage/select manage/project manage/migrate manage/hook-route manage/watch manage/rebind; do
  # status 는 손상된 기본 버전을 알리는 길인데 시작점이 그 버전의 이 파일을 실행한다 — manifest 와 다른 모듈은 읽지 않고 그 사실을 알린다
  if [ "${1:-}" = status ] && { [ -e "${_manage_scripts%/*}/release-manifest.json" ] || [ -L "${_manage_scripts%/*}/release-manifest.json" ]; }; then
    jq -e --arg p "scripts/lib/$_manage_lib.sh" --arg sha "$({ sha256sum "$_manage_scripts/lib/$_manage_lib.sh" || shasum -a 256 "$_manage_scripts/lib/$_manage_lib.sh"; } 2>/dev/null | cut -c1-64)" \
      'any(.files[]; .path == $p and .sha256 == $sha)' "${_manage_scripts%/*}/release-manifest.json" >/dev/null 2>&1 \
      || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $_manage_scripts/lib/$_manage_lib.sh 이 없거나 release-manifest.json 의 해시와 다르다 — 기본 버전이 손상돼 그 파일을 실행하지 않았다. 소스 저장소의 관리 명령(scripts/feature-skill.sh)으로 status 와 다시 설치를 실행한다" >&2; exit 1; }
  fi
  source "$_manage_scripts/lib/$_manage_lib.sh" || { echo "[FAIL] 관리 모듈을 읽지 못했다: $_manage_scripts/lib/$_manage_lib.sh" >&2; exit 1; }
done
feature_paths_runtime "$(dirname "$_manage_scripts")"
unset _manage_scripts _manage_lib
STORE_HOME="$(store_home)"
MANAGE_EXEC_SCRIPTS="feature-run.sh feature-patch.sh feature-recovery.sh native-agent-bridge.sh native-continuation.sh native-envelope.sh codex-app-server.sh consensus-loop.sh impl-review-loop.sh compact-policy.sh parent-usage.sh cost-budget.sh runner-watch.sh feature-live"

manage_usage() {
  cat <<'USAGE'
사용법: feature-skill <명령>
  update [--source <소스 저장소>] [--runtime-dir <dir>] [--replace-entry] [ref]
  init [--plan] [--replace-modified] [project]
  rollback [version]
  status [--json]
  rebind --feature <id> [--apply]
  entry [--skill feature|feature-patch] [--feature <id>]
  run <feature-run.sh 인자>
  exec <스크립트> [인자]
  hook <훅 파일 이름>
  wait <감시 기록> <generation>
  watch [--json | --work-dir <dir> --project <path>]
USAGE
}

manage_build_release() { # --tree --source-repo --commit --bin --dest
  local tree="" source="" commit="" bin="" dest="" commit_time
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || { echo "[FAIL] build-release: $1 뒤에 값이 필요하다" >&2; return 1; }
    case "$1" in
      --tree) tree="$2" ;;
      --source-repo) source="$2" ;;
      --commit) commit="$2" ;;
      --bin) bin="$2" ;;
      --dest) dest="$2" ;;
      *) echo "[FAIL] build-release: 알 수 없는 인자: $1" >&2; return 1 ;;
    esac
    shift 2
  done
  [ -n "$tree" ] && [ -n "$source" ] && [ -n "$commit" ] && [ -n "$bin" ] && [ -n "$dest" ] \
    || { echo "[FAIL] build-release: --tree --source-repo --commit --bin --dest 가 모두 필요하다" >&2; return 1; }
  mkdir -p "$(dirname "$dest")" \
    && commit_time="$(git -C "$source" show -s --format=%cI "$commit")" && release_shipped_files "$source" "$commit" > "$dest.shipped-files.tsv" \
    || { echo "[FAIL] build-release: $source 에서 커밋 $commit 의 이력을 읽지 못했다" >&2; return 1; }
  release_assemble "$tree" "$bin" "$commit" "$commit_time" "$dest.shipped-files.tsv" "$dest" \
    || { echo "[FAIL] build-release: $RELEASE_DETAIL" >&2; return 1; }
}

manage_verify_selected() { # 이 명령이 문서를 읽게 하거나 스스로 검증하지 않는 스크립트를 실행하기 전에
  [ "$SELECT_LAYOUT" = shared ] || return 0
  release_verify "$SELECT_DIR" || store_fail "RUNTIME_VERSION_INVALID: $RELEASE_DETAIL (런타임 $SELECT_DIR) — 설치된 버전이 손상됐다. 다른 버전으로 대신하지 않는다"
}

manage_entry() { # [--skill feature|feature-patch] [--feature <id>]
  local skill=feature id="" document
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || store_fail "entry: $1 뒤에 값이 필요하다"
    case "$1" in
      --skill) skill="$2" ;;
      --feature) id="$2" ;;
      *) store_fail "entry: 알 수 없는 인자: $1" ;;
    esac
    shift 2
  done
  case "$skill" in feature|feature-patch) ;; *) store_fail "entry: --skill 은 feature 또는 feature-patch 다: $skill" ;; esac
  select_runtime --feature "$id" --action "$skill"
  manage_verify_selected
  if [ "$SELECT_LAYOUT" = shared ]; then document="$SELECT_DIR/templates/feature-patch/SKILL.md"; else document="$(dirname "$SELECT_DIR")/feature-patch/SKILL.md"; fi
  printf 'skill_dir=%s\nlayout=%s\nruntime=%s\n' "$SELECT_DIR" "$SELECT_LAYOUT" "$SELECT_VERSION"
  [ "$skill" != feature-patch ] || printf 'document=%s\n' "$document"
}

_manage_tree_of() { # 디렉터리 → 그것을 품은 working tree 루트(없으면 빈 값). native 디렉터리처럼 WORK_DIR 아래를 가리키는 인자에서 피처의 작업 트리를 찾는다
  local dir
  dir="$(cd "$1" 2>/dev/null && pwd -P)" || return 0
  while [ "$dir" != / ] && [ ! -e "$dir/.git" ]; do dir="$(dirname "$dir")"; done
  [ "$dir" = / ] || printf '%s' "$dir"
}

manage_select_for() { # script 그-인자... → 인자가 가리키는 피처의 런타임을 고른다. 가리키는 피처가 있으면 기본 버전으로 대신하지 않는다
  local picked=() script="$1" tree
  [ "$script" != feature-patch.sh ] || picked=(--action feature-patch)
  shift
  case "$script" in
    parent-usage.sh) [ "${1:-}" != collect ] || [ -z "${2:-}" ] || picked+=(--worktree "$2") ;;   # collect <worktree>
    runner-watch.sh) case "${1:--}" in -*) ;; *) picked+=(--worktree "$1") ;; esac ;;   # <피처 worktree 루트>
  esac
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --feature|--branch|--worktree|--archive-dir) [ "$#" -lt 2 ] || { picked+=("$1" "$2"); shift; } ;;
      --dir) [ "$#" -lt 2 ] || { tree="$(_manage_tree_of "$2")"; [ -z "$tree" ] || picked+=(--worktree "$tree"); shift; } ;;   # native-continuation: 피처 상태가 있는 native 디렉터리. --launch-root 는 러너를 띄운 위치일 뿐 피처가 아니라 고르는 데 쓰지 않는다
      --finalize|--apply-unapproved|--finalize-diagnose|--cost-report) picked+=(--action "${1#--}") ;;
      --archive-as|--accept-merge|--resolve-conflict|--review-resolution|--record-decision|--apply-decision|--summary) [ "$#" -lt 2 ] || shift ;;   # 값이 옵션처럼 보여도 값이다
    esac
    shift
  done
  select_runtime ${picked[@]+"${picked[@]}"}
}

manage_exec() { # script [args...]
  local name="${1:-}"
  case " $MANAGE_EXEC_SCRIPTS " in *" ${name:-/} "*) ;; *) store_fail "exec: 단독으로 실행하는 스크립트가 아니다: '$name' (가능: $MANAGE_EXEC_SCRIPTS)" ;; esac
  shift
  manage_select_for "$name" "$@"
  [ -f "$SELECT_DIR/scripts/$name" ] || store_fail "exec: 고른 런타임에 없는 스크립트다: $SELECT_DIR/scripts/$name"
  manage_verify_selected
  exec bash "$SELECT_DIR/scripts/$name" "$@"
}

_manage_hook_trace() { # hook-name payload-file native-dir request reason — 피처의 훅 흔적에 한 줄. 이어가기 알림은 이미 적은 문제면 1(입력마다 같은 기록을 다시 본다)
  local file="${FEATURE_NATIVE_HOOK_TRACE_DIR:-$3}/hook-trace.jsonl"
  [ "$file" != -/hook-trace.jsonl ] || return 0
  if [ "$1" = feature_continuation_notice.sh ] && [ -f "$file" ] && jq -Rne --arg hook "$1" --arg request "$4" --arg message "$5" \
      'any(inputs | fromjson? | objects; .reason == "RUNTIME_UNRESOLVED" and .request == $request and .detail == {hook: $hook, message: $message})' "$file" >/dev/null 2>&1; then return 1; fi
  jq -c --arg now "$(date '+%FT%T%z')" --arg hook "$1" --arg request "$4" --arg message "$5" \
    '{at: $now, event: .hook_event_name, reason: "RUNTIME_UNRESOLVED", request: $request, agent_id: (.agent_id // null), agent_type: (.agent_type // null), session_id: (.session_id // null),
      transcript: (.agent_transcript_path // null), detail: {hook: $hook, message: $message}}' "$2" 2>/dev/null >> "$file" || true
}

_manage_hook_report() { # hook-name payload-file — 버전을 정하지 못한 것(HOOK_UNRESOLVED)을 알린다: dispatch 는 거부, 그 밖에는 흔적 한 줄과 메시지 하나. 요청 상태는 바꾸지 않는다
  local event tool native request reason text=""
  { IFS= read -r event; IFS= read -r tool; } < <(jq -r '.hook_event_name // "", .tool_name // ""' "$2")
  while IFS=$'\t' read -r native request reason; do
    if [ "$event" = PreToolUse ] && [ "$tool" != SubagentHandback ]; then
      jq -n --arg r "feature-skill: 이 호출을 검증할 런타임 버전을 정하지 못했다 — $reason. dispatch 하지 않는다(요청은 PREPARED 그대로다)" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
      return 0
    fi
    _manage_hook_trace "$1" "$2" "$native" "$request" "$reason" || continue
    text="${text}[feature-skill] $event 이벤트를 처리하지 못했다 — $reason"$'\n'
  done <<< "${HOOK_UNRESOLVED%$'\n'}"
  [ -n "$text" ] || return 0
  case "$1" in
    feature_native_wake.sh) ;;   # 같은 이벤트를 받은 feature_native_agent.sh 가 알린다
    feature_continuation_notice.sh|compact_recovery.sh|precompact.sh) printf '%s' "$text" ;;
    *) jq -n --arg t "${text%$'\n'}" '{systemMessage: $t}' ;;
  esac
}

manage_hook() { # hook-name — 고른 버전이 하나면 그 훅으로 이 프로세스를 바꾼다(출력·종료 코드가 그대로 나간다). 여럿이면 차례로 실행해 출력을 잇는다
  local name="${1:-}" dir dirs=() hook_args=()
  case "$name" in
    feature_native_agent.sh|feature_native_wake.sh|feature_continuation_notice.sh|compact_recovery.sh|precompact.sh|tool-output.sh) ;;
    *) store_fail "hook: 모르는 훅이다: '$name'" ;;
  esac
  # 판정 없이 끝나는 길은 0 으로 나가지 않는다 — 위임 파일이 피처 dispatch 를 거부할 근거다
  command -v jq >/dev/null 2>&1 || { echo "[FAIL] hook: jq 가 없어 이벤트를 읽지 못한다($name)" >&2; exit 1; }
  MANAGE_HOOK_INPUT="$(mktemp "${TMPDIR:-/tmp}/feature-skill-hook-XXXXXX")" || { echo "[FAIL] hook: 임시 파일을 만들지 못했다($name)" >&2; exit 1; }
  trap 'rm -f "$MANAGE_HOOK_INPUT" "$MANAGE_HOOK_INPUT.dirs"' EXIT
  cat > "$MANAGE_HOOK_INPUT" || { echo "[FAIL] hook: 이벤트 입력을 저장하지 못했다($name)" >&2; exit 1; }
  hook_route "$name" "$MANAGE_HOOK_INPUT" > "$MANAGE_HOOK_INPUT.dirs"   # 명령 치환으로 받으면 HOOK_UNRESOLVED 를 잃는다
  while IFS= read -r dir; do dirs+=("$dir"); done < "$MANAGE_HOOK_INPUT.dirs"
  [ -z "$HOOK_UNRESOLVED" ] || _manage_hook_report "$name" "$MANAGE_HOOK_INPUT"
  [ "$HOOK_ROUTE_NATIVE_TERMINAL_ONLY" != 1 ] || hook_args=(--abandoned-terminal-only)
  if [ "${#dirs[@]}" = 1 ]; then
    exec < "$MANAGE_HOOK_INPUT"
    rm -f "$MANAGE_HOOK_INPUT" "$MANAGE_HOOK_INPUT.dirs"   # exec 뒤에는 EXIT trap 이 돌지 않는다
    exec bash "$(hook_file "${dirs[0]}" "$name")" ${hook_args[@]+"${hook_args[@]}"}
  fi
  for dir in ${dirs[@]+"${dirs[@]}"}; do bash "$(hook_file "$dir" "$name")" ${hook_args[@]+"${hook_args[@]}"} < "$MANAGE_HOOK_INPUT"; done
  exit 0
}

manage_wait() { # record generation — 훅 이벤트와 같은 고르기·검증(결속, manifest, 훅 파일)을 거친 버전만 기다린다. 기록이 그 버전의 것이 아니면 거부한다
  local rec="${1:-}" gen="${2:-}" request runtime dir
  [ -f "$rec" ] && [ -n "$gen" ] || store_fail "wait: 사용법: feature-skill wait <감시 기록> <generation> — 기록이 없다: ${rec:-?}"
  command -v jq >/dev/null 2>&1 || store_fail "wait: jq 가 없어 감시 기록을 읽지 못한다"
  { IFS= read -r request; IFS= read -r runtime; } < <(jq -r '.request_path // "", .runtime_id // ""' "$rec" 2>/dev/null)
  HOOK_UNRESOLVED=""; HOOK_ROUTE_CHOSEN=$'\n'; HOOK_ROUTE_OK=$'\n'; HOOK_ROUTE_BAD=$'\n'
  dir="$(_hook_route_request feature_native_wake.sh "$request" || { printf '%s' "$HOOK_UNRESOLVED" | cut -f3 | head -1; exit 1; })" \
    || store_fail "wait: 감시 기록 $rec 를 기다릴 런타임 버전을 정하지 못했다 — $dir"
  [ "$runtime" = "${dir##*/}" ] \
    || store_fail "RUNTIME_BINDING_MISMATCH: 감시 기록 $rec 는 런타임 '${runtime:-기록 없음}' 의 것이다 — 이 피처가 결속된 버전은 ${dir##*/} 이고, 다른 버전의 기록은 기다리지 않는다"
  export FEATURE_SKILL_WAIT_RUNTIME="$dir"
  exec bash "$(hook_file "$dir" feature_native_wake.sh)" --wait "$rec" "$gen"
}

manage_rebind() { # --feature <id> [--apply]
  local id="" mode=preview
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --feature) [ "$#" -ge 2 ] || store_fail "rebind: --feature 뒤에 값이 필요하다"; id="$2"; shift ;;
      --apply) mode=apply ;;
      *) store_fail "rebind: 알 수 없는 인자: $1" ;;
    esac
    shift
  done
  [ -n "$id" ] || store_fail "rebind: --feature <id> 가 필요하다"
  rebind_run "$id" "$mode"
}

[ "$#" -gt 0 ] || { manage_usage >&2; exit 1; }
command="$1"; shift
case "$command" in
  update) store_update "$@" ;;
  init) project_init "$@" ;;
  rollback) store_rollback "$@" ;;
  status) store_status "$@" ;;
  rebind) manage_rebind "$@" ;;
  entry) manage_entry "$@" ;;
  run) manage_select_for feature-run.sh "$@"; manage_verify_selected; exec bash "$SELECT_DIR/scripts/feature-run.sh" "$@" ;;
  exec) manage_exec "$@" ;;
  hook) manage_hook "$@" ;;
  wait) manage_wait "$@" ;;
  watch) manage_watch "$@" ;;
  build-release) manage_build_release "$@" ;;
  source-default) store_source_default "$@" ;;
  -h|--help|help) manage_usage ;;
  *) echo "[FAIL] 알 수 없는 명령: $command" >&2; manage_usage >&2; exit 1 ;;
esac
