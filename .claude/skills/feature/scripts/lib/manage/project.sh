#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/project.sh — 프로젝트를 공용 런타임용으로 준비하고(init) 그 상태를 본다(status 의 프로젝트 부분)
# scripts/feature-skill.sh 만 source 한다(lib/binding.sh·manage/store.sh·manage/select.sh 뒤에). 정의와 상수뿐이다. 관리 명령이 프로젝트에 쓰는 곳은 이 파일과, 종전 설치를 옮기는 manage/migrate.sh 뿐이다.
# 템플릿·기대하는 훅 등록·agent 정의는 이 파일이 든 런타임이 아니라 기본 버전(store_current)의 것이다 — install.sh 는 소스 체크아웃의 관리 명령을 실행한다.
# init 은 없는 파일만 만든다. settings.json·hooks.json 을 포함해 있는 파일은 고치지 않고(.gitignore 에 한 줄을 더하는 것만 예외) 사용자가 할 일로 알린다.
# 프로젝트 등록은 .claude/feature/config.sh 가 있다는 사실이다 — 목록을 따로 두지 않는다.
# =============================================================
PROJECT_DELEGATORS=".claude/hooks/feature_native_agent.sh .claude/hooks/feature_native_wake.sh .claude/hooks/feature_continuation_notice.sh .claude/hooks/compact_recovery.sh
  .claude/skills/feature/scripts/hooks/tool-output.sh .claude/skills/feature/scripts/hooks/precompact.sh"
PROJECT_DELEGATOR_MARKER='# feature-skill 훅 위임'   # templates/project/delegator.sh 의 둘째 줄
PROJECT_ENTRY_MARKER='# feature-skill 호환 진입점'   # templates/project/script-entry.sh 의 둘째 줄
PROJECT_CONFIG=".claude/feature/config.sh"
PROJECT_EVAL_FAILED='false # 설정을 읽지 못했다'   # 읽지 못한 설정의 평가 결과 — 설정으로 다시 읽으면 실패한다
PROJECT_IGNORE_RE='^\.agent-work(/|/\*)?$'

# ---------- 프로젝트 확정 ----------
_project_origin() { # working-tree(물리 경로) → stdout: 프로젝트 루트 — 피처 worktree 면 기록된 원본. 확정하지 못하면 exit 1(명령 치환 안이면 1)
  local recorded origin
  recorded="$(_feature_paths_recorded "$1/.agent-work/runtime.json" origin_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $1/.agent-work/runtime.json"
  [ -n "$recorded" ] || recorded="$(_feature_paths_recorded "$1/.agent-work/feature.json" source_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $1/.agent-work/feature.json"
  [ -n "$recorded" ] || { printf '%s\n' "$1"; return 0; }
  origin="$(_feature_paths_explicit_root "$1 에 기록된 원본" "$recorded" 2>&1)" || feature_paths_fail "$origin"
  [ "$(_feature_paths_common_dir "$origin")" = "$(_feature_paths_common_dir "$1")" ] || feature_paths_fail "작업 트리($1)에 기록된 원본($origin)이 같은 저장소가 아니다"
  printf '%s\n' "$origin"
}

_project_is_source() { [ -f "$1/install.sh" ] && [ -f "$1/rust/crates/feature-contract/Cargo.toml" ] && [ -d "$1/.claude/skills/feature/scripts" ]; }

_project_config() { # project → stdout: 이 프로젝트에 적용되는 설정 파일(lib/paths.sh 와 같은 순서: 자기 것, 없으면 main working tree 의 것). 없으면 빈 값
  local common main
  common="$(_feature_paths_common_dir "$1")" && main="$(_feature_paths_top "$common/..")" || main="$1"
  if [ -f "$1/$PROJECT_CONFIG" ]; then printf '%s\n' "$1/$PROJECT_CONFIG"
  elif [ -f "$main/$PROJECT_CONFIG" ]; then printf '%s\n' "$main/$PROJECT_CONFIG"; fi
}

_project_delegator_state() { # file template(빈 값이면 내용을 비교하지 않는다) → stdout: absent | foreign | differs | mode | ok
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then echo absent
  elif [ ! -f "$1" ] || ! grep -q "^$PROJECT_DELEGATOR_MARKER" "$1"; then echo foreign
  elif [ -n "$2" ] && ! cmp -s "$1" "$2"; then echo differs
  elif [ ! -x "$1" ]; then echo mode
  else echo ok; fi
}

_project_entry_is_copy() { [ -e "$1" ] && ! grep -q "^$PROJECT_ENTRY_MARKER" "$1"; } # 종전 스크립트 경로의 파일 → 0 이면 호환 진입점이 아니라 사본의 실행 파일이다

_project_copy_files() { # project → stdout: 프로젝트 사본(종전 설치)의 것인 경로 — 공용 /feature 를 가리는 스킬 문서, 사본의 러너·로더, 위임 파일이 아닌 관리 훅
  local path runner=.claude/skills/feature/scripts/feature-run.sh
  for path in .claude/skills/feature/SKILL.md .claude/skills/feature/scripts/lib/bootstrap.sh .claude/skills/feature-patch/SKILL.md; do
    if [ -e "$1/$path" ] || [ -L "$1/$path" ]; then printf '%s\n' "$path"; fi
  done
  ! _project_entry_is_copy "$1/$runner" || printf '%s\n' "$runner"
  for path in $PROJECT_DELEGATORS; do [ "$(_project_delegator_state "$1/$path" "")" != foreign ] || printf '%s\n' "$path"; done
}

# ---------- 검사 ----------
_project_settings() { # config-file project version-dir → stdout: {work_dir, missing, reviewed_guards}. 설정은 러너와 같은 환경의 별도 bash 에서만 평가한다
  (cd "$2" && env -u BASH_ENV -u ENV bash -c 'set -e; PROJECT_ROOT="$2"; FEATURE_SKILL_DIR="$3"; source "$1" >/dev/null; set +e
    source "$3/scripts/lib/config-defaults.sh" && feature_config_defaults_apply || exit 1
    missing=""
    for name in $FEATURE_CONFIG_REQUIRED; do case "${!name:-}" in ""|*CHANGE_ME*) missing="$missing $name" ;; esac; done
    jq -cn --arg w "${WORK_DIR:-}" --arg m "$missing" --arg g "${CODEX_APP_GUARD_REVIEWED_SHA256:-}" "{work_dir: \$w, missing: (\$m | split(\" \") | map(select(. != \"\"))), reviewed_guards: \$g}"' \
    _ "$1" "$2" "$3" </dev/null)
}

# 이벤트와 command 문자열이 기본 버전의 settings.json 과 정확히 같아야 등록이다(비활성 문자열이나 다른 이벤트는 등록이 아니다). 템플릿이 matcher 를 지정한 항목은
# 그 matcher 로 실행되는 항목이 matcher 마다 있어야 한다("a|b" 목록 허용) — command 만 보면 다른 matcher 로 등록돼 실행되지 않는 훅도 정상으로 보인다.
project_registrations() { # project → stdout: 빠지거나 다른 등록마다 JSON 한 줄 {file, message, entries}. entries 는 추가할 항목 그대로다(없으면 null)
  local template settings="$1/.claude/settings.json" codex="$1/.codex/hooks.json" file found version wake_need=null wake_problems=""
  version="$(store_current)" && template="$version/templates/project" || return 1
  # 깨우기·알림 훅은 러너가 dispatch 전에 하는 검사(scripts/native-wake-budget.sh)를 그대로 쓴다 — 기본 대기 예산으로, 이 세션이 읽는 설정 파일 전부를 본다.
  # 등록이 아예 없는 도구·알림은 위의 미등록 검사가 알린다. 예산 헬퍼가 없는 기본 버전의 훅은 시작 뒤 4000초까지만 기다린다
  if [ -f "$version/scripts/native-wake-budget.sh" ]; then
    wake_problems="$(exec 2>/dev/null; source "$version/scripts/native-wake-budget.sh" \
      && found="$(wake_hooks_inspect "$1" registrations)" \
      && wake_hooks_problem "$(jq -c '.tools |= with_entries(select(.value.rows | length > 0)) | if (.notice.rows | length) == 0 then .notice.ok = true else . end' <<< "$found")" \
        "$(( $(wake_budget_sum 3600 300 "$WAKE_RESUME_WAIT_DEFAULT") + WAKE_SAFETY_SEC ))")" \
      || { wake_problems=""; jq -e '(.hooks // {}) | type == "object"' "$settings" >/dev/null 2>&1 && wake_problems="깨우기 훅 등록을 검사하지 못했다 — 이 세션이 읽는 설정 파일(settings.local.json, 사용자·관리 설정 포함)의 hooks 모양을 확인한다"; }
  else wake_need=4001; fi
  for file in "$settings" "$codex"; do
    if [ ! -f "$file" ]; then jq -cn --arg f "$file" '{file: $f, message: "파일이 없습니다 — feature-skill init 이 만듭니다", entries: null}'; continue; fi
    if [ "$file" = "$settings" ]; then
      found="$(jq -cn --arg f "$file" --argjson need "$wake_need" --arg problems "$wake_problems" --slurpfile want "$template/settings.json" --slurpfile have "$file" '
        def commands: .hooks[]? | select(.type == "command") | .command // "";
        $want[0].hooks as $wanted | ($have[0].hooks // {}) as $registered
        | ([$registered.UserPromptSubmit[]? | commands | select(endswith("/.claude/hooks/inject_core_rules.sh"))] | select(length > 0)
            | {file: $f, message: "레거시 inject_core_rules.sh 가 등록돼 있습니다 — inject_conventions.sh로 교체해야 core_rules.md 가 워커에게만 주입됩니다", entries: null}),
          ($wanted | to_entries[] | .key as $event | .value as $entries
            | reduce ($entries[] | commands) as $c ([]; if index([$c]) != null then . else . + [$c] end) | .[] as $command
            | ($command | split("/") | last) as $script
            | [$entries[] | select(any(commands; . == $command))] as $expected
            | [$registered[$event][]? | select(any(commands; . == $command))] as $same
            | if $same == [] then {file: $f, message: "\($event) 에 \($script) 미등록", entries: {hooks: {($event): $expected}}}
              else $expected[] | (.matcher // "") as $matcher
                | select($matcher != "" and ($same | any((.matcher // "") | split("|") | index($matcher) != null) | not))
                | {file: $f, message: "\($event) 에 \($script) 가 있지만 matcher \"\($matcher)\" 로 실행되는 항목이 없습니다", entries: {hooks: {($event): [.]}}} end),
          ([$registered.PostToolUse[]?.hooks[]? | select(.type == "command" and (.command // "" | endswith("/feature_native_wake.sh")))] as $wake
            | select($need != null and $wake != [] and ($wake | all(.async == true and .asyncRewake == true and ((.timeout // 0) >= $need)) | not))
            | {file: $f, message: "feature_native_wake.sh 등록에 \"async\": true, \"asyncRewake\": true 와 \($need)초 이상의 \"timeout\" 이 없는 항목이 있습니다(dispatch 뒤 메인 세션이 막히거나, 러너가 NATIVE_CONTINUATION_UNAVAILABLE 로 멈춥니다). 고친 뒤 Claude Code 세션을 다시 시작합니다",
               entries: {hooks: {PostToolUse: [$wanted.PostToolUse[] | select(any(commands; endswith("/feature_native_wake.sh")))]}}}),
          ($problems | select(. != "") | split("\n") as $lines
            | {file: $f, message: "깨우기 훅 등록이 러너의 dispatch 전 검사를 통과하지 못합니다(dispatch 뒤 메인 세션이 막히거나, 러너가 NATIVE_CONTINUATION_UNAVAILABLE 로 멈춥니다): \($lines | join(" / ")). 고친 뒤 Claude Code 세션을 다시 시작합니다",
               entries: ({hooks: ({}
                 + (if any($lines[]; startswith("PostToolUse(")) then {PostToolUse: [$wanted.PostToolUse[] | select(any(commands; endswith("/feature_native_wake.sh")))]} else {} end)
                 + (if any($lines[]; startswith("UserPromptSubmit ")) then {UserPromptSubmit: [$wanted.UserPromptSubmit[] | select(any(commands; endswith("/feature_continuation_notice.sh")))]} else {} end))}
                 | if .hooks == {} then null else . end)})' 2>/dev/null)"
    else
      found="$(jq -cn --arg f "$file" --slurpfile want "$template/hooks.json" --slurpfile have "$file" '
        [$want[0].hooks.PreToolUse[].hooks[] | select(.type == "command") | .command] as $commands
        | ($have[0].hooks // {}) as $registered
        | select([$registered.PreToolUse[]?.hooks[]? | select(.type == "command" and (.command as $c | $commands | index([$c]) != null))] == [])
        | {file: $f, message: "PreToolUse 에 worker_guard.sh 미등록", entries: $want[0]}' 2>/dev/null)"
    fi || found="$(jq -cn --arg f "$file" '{file: $f, message: "훅 등록을 읽을 수 없습니다(JSON 문법이나 hooks 의 모양을 확인하세요)", entries: null}')"
    [ -z "$found" ] || printf '%s\n' "$found"
  done
  _project_hook_capabilities "$1" "$template"
}
# 프로젝트 소유 훅(.claude/hooks/*.sh)이 이 버전 배포본의 능력 표식(# feature-skill-capability: …)을 모두 갖는가. 등록(settings.json)이 맞아도 훅 파일이 이전 내용이면
# 그 기능(예: 계약 변경 승인 가드)이 작동하지 않는다 — 작동한다고 보고하지 않는다. 배포본 그대로였던 이전 버전이면 init 이 갱신하고, 고친 파일이면 병합을 안내한다
_project_hook_capabilities() { # project template-dir → stdout: 빠진 표식마다 JSON 한 줄 {file, message, entries:null}
  local name want have file line
  for name in $(cd "$2" && ls *.sh 2>/dev/null); do
    case "$(_project_templates "$2" | awk -v n="$name" '$1 == n { print $2 }')" in .claude/hooks/*) ;; *) continue ;; esac
    want="$(grep -E '^# feature-skill-capability: ' "$2/$name" || true)"; [ -n "$want" ] || continue
    file="$1/.claude/hooks/$name"
    # 설정은 이 경로를 그대로 실행한다 — 없거나 실행 권한이 없으면 등록이 맞아도 훅이 돌지 않는다(그 기능의 승인 경계가 없다)
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      if _project_inside "$1" ".claude/hooks/$name"; then
        jq -cn --arg f "$file" '{file: $f, message: "등록된 훅 파일이 없다 — 설정이 실행하지 못한다(승인 가드 없음). feature-skill init 이 이 버전의 배포본으로 만든다", entries: null}'
      else
        jq -cn --arg f "$file" --arg t "$2/$name" '{file: $f, message: "등록된 훅 파일이 없다 — 설정이 실행하지 못한다(승인 가드 없음). 이 경로는 링크를 지나 프로젝트 밖(다른 프로젝트와 함께 쓰는 폴더일 수 있다)이라 init 은 만들지 않는다 — 그 폴더를 쓰는 프로젝트를 확인한 뒤 배포본(\($t))을 직접 놓는다", entries: null}'
      fi
      continue
    fi
    if [ ! -x "$file" ]; then
      jq -cn --arg f "$file" '{file: $f, message: "훅 파일에 실행 권한이 없다 — 설정이 실행하지 못한다(승인 가드 없음). chmod +x \($f | @sh)", entries: null}'
    fi
    have="$(grep -E '^# feature-skill-capability: ' "$file" || true)"
    while IFS= read -r line; do
      printf '%s\n' "$have" | grep -qxF -- "$line" && continue
      jq -cn --arg f "$file" --arg cap "${line#\# feature-skill-capability: }" --arg t "$2/$name" --arg k "$(_project_hook_kind "$file" "$2" ".claude/hooks/$name")" \
        --arg in "$(_project_inside "$1" ".claude/hooks/$name" && echo 1)" --arg ln "$([ -L "$file" ] && echo 1)" '
        {file: $f, message: "훅 파일에 이 버전의 기능(\($cap))이 없다 — 등록이 맞아도 그 기능은 작동하지 않는다. \(if $in != "1" then "이 경로는 링크를 지나 프로젝트 밖(다른 프로젝트와 함께 쓰는 폴더일 수 있다)을 가리킨다 — init 은 바꾸지 않는다. 그 파일을 쓰는 프로젝트를 확인한 뒤 배포본(\($t))과 비교해 직접 병합한다" elif $ln == "1" then "이 파일은 링크다 — init 은 링크와 그 대상을 바꾸지 않는다. 대상 파일을 배포본(\($t))과 비교해 직접 병합한다" elif $k == "shipped" then "배포본 그대로였던 이전 버전이다 — feature-skill init 이 이 버전으로 갱신한다" else "고친 파일이다 — 배포본(\($t))과 비교해 병합한다(init 은 고친 파일을 바꾸지 않는다)" end)", entries: null}'
    done <<< "$want"
  done
}
# 프로젝트 파일이 이 버전이 아는 배포본(그 버전과 조상들이 그 경로에 둔 적 있는 내용 — templates/shipped-files.tsv)인가 → stdout: shipped | modified
_project_hook_kind() { # file template-dir 원본-경로
  local id
  id="$(cd / && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_DEFAULT_HASH git hash-object --no-filters "$1" 2>/dev/null)" || { echo modified; return 0; }
  if [ -f "$2/../shipped-files.tsv" ] && LC_ALL=C grep -qF "$(printf '%s\t%s' "$3" "$id")" "$2/../shipped-files.tsv"; then echo shipped; else echo modified; fi
}

_project_evaluate() { # config-file runtime-dir project 이름들 [env 인자...] → stdout: 그 설정이 정한 변수마다 declare 줄. 설정이 실패하면 그 사실 한 줄
  local config="$1" runtime="$2" project="$3" names="$4"; shift 4
  (cd "$project" && env ${@+"$@"} "$BASH" -c '
    set -e; _project_eval_config="$1"; _project_eval_names="$4"; PROJECT_ROOT="$2"; FEATURE_SKILL_DIR="$3"; _project_eval_before=" $(echo $(compgen -v)) "
    source "$_project_eval_config" >/dev/null; set +e
    for _project_eval_name in $(compgen -v); do
      case "$_project_eval_name" in _|_project_eval_*|BASH_*|PIPESTATUS|FUNCNAME|OPT*|REPLY) continue ;; esac
      case "$_project_eval_before" in *" $_project_eval_name "*) ;; *) _project_eval_names="$_project_eval_names $_project_eval_name" ;; esac
    done
    for _project_eval_name in $(printf "%s\n" $_project_eval_names | LC_ALL=C sort -u); do declare -p "$_project_eval_name" 2>/dev/null || echo "unset $_project_eval_name"; done' \
    _ "$config" "$project" "$runtime" "$names" </dev/null 2>/dev/null) || echo "$PROJECT_EVAL_FAILED"
}

_project_config_names() { # config-file → stdout: 그 파일에 대입 모양으로 나오는 이름(로더와 bash 자신의 것은 뺀다)
  grep -oE '[A-Za-z_][A-Za-z0-9_]*:?=' "$1" | sed 's/:*=$//' | grep -vxE 'PROJECT_ROOT|FEATURE_SKILL_DIR|_project_eval_.*|_|BASH.*|SHELLOPTS|PPID|E?UID' | LC_ALL=C sort -u | tr '\n' ' '
}

_project_trial() { # project version-dir config-file dir — 그 설정을 실제 프로젝트에서 평가한 값과 규칙 파일만 든 임시 프로젝트(설정이 프로젝트의 다른 파일을 읽어도 값이 같다)
  local rules="$1/.claude/hooks/core_rules.md"
  [ -f "$rules" ] || rules="$2/templates/project/core_rules.md"
  mkdir -p "$4/.claude/feature" "$4/.claude/hooks" && git init -q "$4" && _project_evaluate "$3" "$2" "$1" "$(_project_config_names "$3")" > "$4/$PROJECT_CONFIG" \
    && cat "$rules" > "$4/.claude/hooks/core_rules.md"
}

_project_unbound_state() { # project version-dir → 0 이면 원본에 런타임 결속 없는 실행 기록이 있다(종전 설치가 원본에서 바로 실행해 남긴 것)
  local WORK_DIR
  [ ! -e "$1/.agent-work/runtime.json" ] || return 1
  WORK_DIR="$(_project_settings "$(_project_config "$1")" "$1" "$2" 2>/dev/null | jq -r '.work_dir')"
  binding_started "$1"
}

_project_prepare_agents() { # project version-dir [정의 디렉터리] — 그 버전의 prepare-agents. 부른 쪽(다른 프로젝트의 Claude Code 세션 등)의 경로·세션 변수는 넘기지 않는다
  local root="$1" agents="${3:-}" trial="" directory=() rc=0
  # 정의는 설정만으로 정해지는데, 결속 없는 실행 기록이 있는 작업 트리에서는 런타임이 모든 명령을 거부한다 — 그 기록이 없는 임시 프로젝트에서 실행한다
  # 원본이 한 버전에 결속돼 있으면(원본에서 바로 돈 피처) 다른 버전의 prepare-agents 도 그 작업 트리를 거부한다 — 결속은 그대로 두고 임시 프로젝트에서 실행한다
  if [ -e "$1/.agent-work/runtime.json" ] || _project_unbound_state "$1" "$2"; then
    trial="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-agents-XXXXXX")" && _project_trial "$1" "$2" "$(_project_config "$1")" "$trial" || return 1
    root="$trial"; agents="${agents:-$1/.claude/agents}"
  fi
  [ -z "$agents" ] || directory=("FEATURE_NATIVE_AGENTS_DIR=$agents")
  (cd "$root" && env -u FEATURE_PROJECT_ROOT -u FEATURE_ORIGIN_ROOT -u FEATURE_NATIVE_AGENTS_DIR -u FEATURE_CONFIG_QUERY_ONLY_PID -u CLAUDE_PID -u CLAUDE_PROJECT_DIR -u BASH_ENV -u ENV \
    ${directory[@]+"${directory[@]}"} bash "$2/scripts/native-agent-bridge.sh" prepare-agents) 2>&1 </dev/null || rc=1
  [ -z "$trial" ] || rm -rf "$trial"
  return "$rc"
}

_project_expected_definitions() { # project version-dir out-dir → out-dir 에 지금 설정의 정의. 프로젝트에는 쓰지 않는다. 실패하면 1(사유는 stdout)
  local output
  output="$(_project_prepare_agents "$1" "$2" "$3")" && return 0
  printf '%s\n' "$output" | grep -F '[FAIL]' || printf '%s\n' "$output" | tail -1
  return 1
}

# ---------- init ----------
_project_templates() { # template-dir → stdout: init 이 만드는 파일마다 "<템플릿 이름> <프로젝트 경로> <권한>". 설정 파일이 마지막이다 — 그 파일이 생긴 때 등록이 끝난다
  local path
  for path in $PROJECT_DELEGATORS; do printf 'delegator.sh %s 755\n' "$path"; done
  if [ -f "$1/feature_watch_question.sh" ]; then
    printf '%s\n' 'feature_watch_question.sh .claude/hooks/feature_watch_question.sh 755'
  fi
  printf '%s\n' 'inject_conventions.sh .claude/hooks/inject_conventions.sh 755' 'pre_bash_guard.sh .claude/hooks/pre_bash_guard.sh 755' 'core_rules.md .claude/hooks/core_rules.md 644' \
    'settings.json .claude/settings.json 644' 'worker_guard.sh .codex/hooks/worker_guard.sh 755' 'hooks.json .codex/hooks.json 644' "config.sh $PROJECT_CONFIG 644"
}

_project_template_text() { # version-dir 템플릿-이름 → stdout: 프로젝트에 놓을 내용. 설정은 버전 기본값을 따르도록 역할 설정 줄을 주석으로 둔다
  [ "$2" = config.sh ] || { cat "$1/templates/project/$2"; return; }
  local names
  names="$(source "$1/scripts/lib/config-defaults.sh" && echo "$FEATURE_CONFIG_TEMPLATE_DEFAULTS" | tr ' ' '|')" || return 1
  sed -E "s/^($names)=/# \1=/" "$1/templates/project/config.sh"
}

_project_inside() { ( _project_check_inside "$1" "$2" ) >/dev/null 2>&1; } # project path — _project_check_inside 를 멈추지 않고 판정만(0 안 / 1 밖)
_project_check_inside() { # project path — 쓸 디렉터리가 링크를 지나 프로젝트 밖이면 exit 1
  local dir="$1/$2"
  while dir="${dir%/*}"; [ ! -d "$dir" ]; do :; done
  case "$(cd "$dir" && pwd -P)/" in "$1"/*) ;; *) feature_paths_fail "$dir 가 프로젝트($1) 밖을 가리킨다 — 다른 곳의 파일은 바꾸지 않는다" ;; esac
}

_project_plan_definitions() { # project version-dir config-file → stdout: 설정이 정하는 정의 파일 이름. 프로젝트에 설정·규칙 파일이 아직 없으면 임시 프로젝트에서 계산한다
  local scratch root="$1" rc=0
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-plan-XXXXXX")" || return 1
  if [ -z "$3" ] || [ ! -f "$1/.claude/hooks/core_rules.md" ]; then
    root="$scratch/project"
    mkdir -p "$root/.claude/feature" "$root/.claude/hooks" && git init -q "$root" && cat "${3:-$2/templates/project/config.sh}" > "$root/$PROJECT_CONFIG" \
      && cat "$2/templates/project/core_rules.md" > "$root/.claude/hooks/core_rules.md" || rc=1
  fi
  [ "$rc" != 0 ] || _project_expected_definitions "$root" "$2" "$scratch/agents" > "$scratch/why" || rc=1
  if [ "$rc" = 0 ]; then ls "$scratch/agents" 2>/dev/null; fi
  rm -rf "$scratch"
  return "$rc"
}

_project_user_steps() { # project version-dir config-file — 사용자가 할 일. 있는 파일은 고치지 않았으므로 다른 점마다 무엇과 비교할지 알린다
  local settings line path template="$2/templates/project" guard="$1/.codex/hooks/worker_guard.sh"
  echo; echo "[다음 단계] 사용자가 할 일:"
  if settings="$(_project_settings "$3" "$1" "$2")" && [ -n "$settings" ]; then
    line="$(jq -r '.missing | join(" ")' <<< "$settings")"
    [ -z "$line" ] || echo "  - $3 의 필수 설정을 채운다(CHANGE_ME 이거나 비어 있음): $line — 채우기 전에는 러너가 시작하지 않는다. 줄의 원본: $template/config.sh"
  else
    settings=""
    echo "  - [WARN] $3 를 평가하지 못했다(위 오류 참고) — 고친 뒤 feature-skill init 을 다시 실행한다"
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    jq -r '"  - [WARN] \(.file) 의 \(.message).\(if .entries == null then "" else " 이 파일은 고치지 않았다 — 아래 항목을 hooks 에 직접 추가하거나 같게 고치세요:" end)"' <<< "$line"
    jq 'select(.entries != null) | .entries' <<< "$line"
  done < <(project_registrations "$1")
  for path in $PROJECT_DELEGATORS; do
    case "$(_project_delegator_state "$1/$path" "$template/delegator.sh")" in
      differs) echo "  - [WARN] 위임 파일의 내용이 이 버전의 것과 다르다: $1/$path — 비교해 바꾼다: $template/delegator.sh" ;;
      mode) echo "  - [WARN] 위임 파일에 실행 권한이 없다: chmod +x '$1/$path'" ;;
    esac
  done
  if ! cmp -s "$guard" "$template/worker_guard.sh"; then
    case " $(jq -r '.reviewed_guards // ""' <<< "${settings:-null}") " in
      *" $(_runtime_artifact_sha256 "$guard") "*) ;;
      *) echo "  - [WARN] Codex 가드가 이 버전의 배포본과 다르고 검토한 지문으로 등록돼 있지 않다: $guard — 배포본($template/worker_guard.sh)과 비교해 병합하거나, 검토한 뒤 $3 의 CODEX_APP_GUARD_REVIEWED_SHA256 에 지문을 등록한다. 그 전에는 Codex 편집 역할이 실행되지 않는다" ;;
    esac
  fi
  ! _project_unbound_state "$1" "$2" \
    || echo "  - [WARN] 원본에 종전 설치의 실행 기록이 있다($1 의 작업 디렉터리) — 피처는 --feature <id> 로 시작한다. 원본에서 바로 실행하는 명령은 그 기록을 다른 곳으로 옮기기 전까지 RUNTIME_BINDING_MISSING 으로 멈춘다"
  echo "  - 이 프로젝트에서 열려 있는 Claude Code 세션을 다시 시작한다(같은 대화 재개) — 훅과 agent 정의는 세션을 시작할 때 읽힌다"
  echo "  - Codex 로 편집 역할을 실행하면, codex 에서 이 프로젝트를 신뢰하고 .codex/hooks.json 의 훅을 검토해 승인한다"
}

project_init() { # [--plan] [--replace-modified] [project] — 프로젝트를 공용 런타임용으로 준비한다. 다시 실행해도 이미 있는 것은 쓰지 않는다
  local plan="" replace="" given="" project top version config create=() update=() outside=() keep=() definitions name path mode gitignore="" output rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --plan) plan=1 ;;
      --replace-modified) replace=1 ;;
      -*) store_fail "알 수 없는 옵션: $1 (init [--plan] [--replace-modified] [project])" ;;
      *) [ -z "$given" ] && [ -n "$1" ] || store_fail "프로젝트는 하나만 받는다"; given="$1" ;;
    esac
    shift
  done
  given="${given:-.}"
  source "$FEATURE_SKILL_DIR/scripts/feature-worktree.sh"
  top="$(_feature_paths_top "$given")" || store_fail "git working tree 가 아니다: $given — 아무것도 바꾸지 않았다"
  project="$(_project_origin "$top")" || exit 1
  ! _project_is_source "$project" || store_fail "feature-skill 의 소스 저장소다: $project — 이 저장소의 훅과 스킬 디렉터리는 설치본이 아니라 소스다. 아무것도 바꾸지 않았다"
  if [ -n "$plan" ] && [ -e "$project/$MIGRATE_JOURNAL" ]; then
    echo "[init] 중단된 이관이 있다: $project/$MIGRATE_JOURNAL — init 은 먼저 종전 설치를 복원하거나 이관의 마지막 단계를 마친다. 그 뒤의 계획은 복구한 다음에 볼 수 있다. --plan 이라 아무것도 바꾸지 않았다"
    return 0
  fi
  # 복구·이관·파일 놓기를 다른 init 과 겹치지 않게 한다 — 이관 중에 놓은 기본 파일은 그 이관과 되돌리기를 모두 막는다. --plan 은 읽기만 한다
  # 잠금은 공용 저장소 안에 만든다 — 기본 버전이 없으면 저장소에도 아무것도 만들지 않고 멈춘다
  version="$(store_current)" || store_fail "기본 버전이 없다: $STORE_HOME/current — feature-skill update 를 먼저 실행한다"
  # --plan 은 복구하지 않는다 — 위의 저널 확인 뒤에 다른 init 이 이관을 열었다가 끊겨도 되돌리지 않는다
  [ -n "$plan" ] || { migrate_lock "$project"; migrate_recover "$project"; }
  release_verify "$version" || store_fail "RUNTIME_VERSION_INVALID: $RELEASE_DETAIL (런타임 $version) — 아무것도 바꾸지 않았다"

  if [ -n "$(_project_copy_files "$project")" ]; then
    migrate_run "$project" "$version" "$plan" "$replace"
    if [ -n "$plan" ]; then echo "[init] --plan 이라 아무것도 바꾸지 않았다"; return 0; fi
  fi

  config="$(_project_config "$project")"
  while read -r name path mode; do
    # main working tree 의 설정이 적용되는 linked worktree 에 빈 템플릿을 만들면 채워진 설정이 가려진다
    if [ "$path" = "$PROJECT_CONFIG" ] && [ -n "$config" ]; then keep+=("$config")
    elif [ ! -L "$project/$path" ] && [ -f "$project/$path" ] && [[ "$path" == .claude/hooks/*.sh ]] && ! cmp -s "$project/$path" "$version/templates/project/$name" \
      && _project_inside "$project" "$path" && [ "$(_project_hook_kind "$project/$path" "$version/templates/project" "$path")" = shipped ]; then
      update+=("$name $path $mode")   # 배포본 그대로였던 이전 버전의 훅 — 이 버전의 배포본으로 바꾼다(고친 파일은 아래처럼 그대로 둔다)
    elif [ -f "$project/$path" ] && [[ "$path" == .claude/hooks/*.sh ]] && ! cmp -s "$project/$path" "$version/templates/project/$name" && ! _project_inside "$project" "$path"; then
      outside+=("$project/$path")   # 링크를 지나 프로젝트 밖(다른 프로젝트와 함께 쓰는 폴더일 수 있다) — 바꾸지 않는다
    elif [ -e "$project/$path" ] || [ -L "$project/$path" ]; then keep+=("$project/$path")
    else _project_check_inside "$project" "$path"; create+=("$name $path $mode"); fi
  done < <(_project_templates "$version/templates/project")
  _project_check_inside "$project" .claude/agents/definition.md
  grep -qE "$PROJECT_IGNORE_RE" "$project/.gitignore" 2>/dev/null || gitignore=1

  echo "[init] 프로젝트: $project (런타임 $(_store_short "$(basename "$version")"))"
  for name in ${create[@]+"${create[@]}"}; do read -r _ path _ <<< "$name"; echo "  만든다: $project/$path"; done
  for name in ${update[@]+"${update[@]}"}; do read -r _ path _ <<< "$name"; echo "  갱신한다(배포본 그대로였던 이전 버전): $project/$path"; done
  if definitions="$(_project_plan_definitions "$project" "$version" "$config")"; then
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      path="$project/.claude/agents/$name"
      if [ -e "$path" ]; then keep+=("$path"); else echo "  만든다: $path"; fi
    done <<< "$definitions"
  else echo "  만든다: $project/.claude/agents/ 의 agent 정의(설정을 평가하지 못해 이름을 미리 알 수 없다)"; fi
  [ -z "$gitignore" ] || echo "  한 줄 더한다(.agent-work/): $project/.gitignore"
  for path in ${keep[@]+"${keep[@]}"}; do echo "  그대로 둔다: $path"; done
  for path in ${outside[@]+"${outside[@]}"}; do echo "  그대로 둔다(링크를 지나 프로젝트 밖을 가리킨다 — 이 버전의 배포본과 다르지만 init 은 바꾸지 않는다. 그 파일을 쓰는 프로젝트를 확인한 뒤 직접 병합한다): $path"; done
  if [ -n "$plan" ]; then echo "[init] --plan 이라 아무것도 바꾸지 않았다"; return 0; fi

  for name in ${create[@]+"${create[@]}"} ${update[@]+"${update[@]}"}; do
    read -r name path mode <<< "$name"
    mkdir -p "$project/${path%/*}" && _project_template_text "$version" "$name" | _store_write "$project/$path" "$mode" || store_fail "파일을 만들지 못했다: $project/$path — 고친 뒤 init 을 다시 실행하면 나머지를 만든다"
  done
  if [ -n "$gitignore" ]; then
    # WORK_DIR 과 무관하게 필요하다 — 피처의 런타임 결속은 늘 .agent-work/ 에 있다
    { [ ! -s "$project/.gitignore" ] || [ "$(tail -c 1 "$project/.gitignore" | wc -l | tr -d ' ')" != 0 ] || echo >> "$project/.gitignore"; } && printf '.agent-work/\n' >> "$project/.gitignore" \
      || store_fail ".gitignore 에 쓰지 못했다: $project/.gitignore"
  fi
  output="$(_project_prepare_agents "$project" "$version")" || rc=1
  printf '%s\n' "$output" | grep -v -e '^\[native\] ' -e '^\[native-agents\] effective ' | sed 's/^/  /'
  _project_user_steps "$project" "$version" "${config:-$project/$PROJECT_CONFIG}"
  [ "$rc" = 0 ] || store_fail "agent 정의를 준비하지 못했다(위 원인) — 나머지 파일은 준비됐다. 원인을 고친 뒤 feature-skill init 을 다시 실행한다"
  watch_register_init "$project"
  if [ "${#create[@]}" = 0 ] && [ "${#update[@]}" = 0 ] && [ -z "$gitignore" ]; then echo "[OK] 이미 준비된 프로젝트다: $project"; else echo "[OK] 프로젝트 준비: $project"; fi
}

# ---------- status ----------
_project_feature() { # kind feature path layout → stdout: 피처 JSON 한 줄. BINDING_JSON 을 읽은 뒤에 부른다
  local version="" installed=false problem=""
  if [ -n "$BINDING_JSON" ]; then
    version="$(jq -r .runtime_id <<< "$BINDING_JSON")"
    if [ ! -d "$STORE_HOME/versions/$version" ]; then problem="RUNTIME_VERSION_MISSING: $3 — 결속된 런타임 $version 이 설치돼 있지 않다"
    else
      installed=true
      [ "$(_runtime_artifact_sha256 "$STORE_HOME/versions/$version/release-manifest.json" 2>/dev/null)" = "$(jq -r .manifest_sha256 <<< "$BINDING_JSON")" ] \
        || problem="RUNTIME_VERSION_INVALID: $3 — 설치된 런타임 $version 의 manifest 가 결속한 것과 다르다"
    fi
  elif [ "$1" = worktree ] && [ "$4" = shared ] && binding_started "$3"; then problem="RUNTIME_BINDING_MISSING: $3 — 피처의 진행 상태가 있는데 런타임 결속이 없다"; fi
  jq -cn --arg k "$1" --arg f "$2" --arg p "$3" --arg v "$version" --argjson i "$installed" --arg m "$problem" '{kind: $k, feature: $f, path: $p, version: $v, installed: $i, problem: $m}'
}

_project_feature_unreadable() { # kind feature path — binding_read 가 실패한 뒤
  jq -cn --arg k "$1" --arg f "$2" --arg p "$3" --arg s "$BINDING_SOURCE" '{kind: $k, feature: $f, path: $p, version: "", installed: false, problem: "RUNTIME_BINDING_INVALID: \($s) 를 읽을 수 없거나 다른 기록과 다르다"}'
}

_project_features() { # project work-dir layout → stdout: 피처 worktree 와 finalize archive 마다 JSON 한 줄 {kind, feature, path, version, installed, problem}
  local WORK_DIR="$2" record tree id state
  while IFS= read -r -d '' record; do
    case "$record" in "worktree "*) tree="${record#worktree }" ;; *) continue ;; esac
    [ -d "$tree" ] || continue
    state="${2:-.agent-work}"; case "$state" in /*) ;; *) state="$tree/$state" ;; esac   # 피처 상태는 그 worktree 기준 WORK_DIR 아래에 있다. 결속만 고정 경로(.agent-work/runtime.json)다
    id="$(_feature_paths_recorded "$state/feature.json" feature)" || id=""
    id="${id:-$(basename "$tree")}"
    if ! binding_read "$tree"; then _project_feature_unreadable worktree "$id" "$tree"
    elif [ -n "$BINDING_JSON" ] || [ -f "$state/feature.json" ]; then _project_feature worktree "$id" "$tree" "$3"; fi
  done < <(git -C "$1" worktree list --porcelain -z)
  for tree in "$1/$2/archive/worktree"/*/*/; do   # scripts/feature-worktree.sh 의 feature_finalize_archive_dir 와 같은 위치 — status 는 손상됐을 수 있는 그 파일을 읽지 않는다
    tree="${tree%/}"; [ -f "$tree/finalize.json" ] || continue
    id="${tree%/*}"; id="${id##*/}"
    if binding_read "$tree"; then _project_feature archive "$id" "$tree" "$3"; else _project_feature_unreadable archive "$id" "$tree"; fi
  done
}

_project_definitions_state() { # project features(JSON 줄) 유효한-버전-id들(한 줄에 하나) → stdout: {missing, unused, problems}. 기본 버전과, 이 프로젝트의 피처 worktree 가 결속된 버전이 지금 설정으로 쓰는 정의를 본다
  local scratch version versions agents="$1/.claude/agents" file name missing="" unused="" problems="" why
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-status-XXXXXX")" || return 1
  versions="$(_store_linked current; jq -r 'select(.kind == "worktree" and .installed) | .version' <<< "$2")"   # 원본의 결속과 무관하게 기본 버전과 모든 결속 버전
  for version in $(printf '%s\n' "$versions" | awk 'NF && !seen[$0]++'); do
    grep -qxF "$version" <<< "$3" || { problems="${problems}agent 정의를 대조하지 못했다(런타임 $(_store_short "$version")): RUNTIME_VERSION_INVALID — 손상된 버전의 스크립트는 실행하지 않는다"$'\n'; continue; }
    why="$(_project_expected_definitions "$1" "$STORE_HOME/versions/$version" "$scratch")" || problems="${problems}agent 정의를 대조하지 못했다(런타임 $(_store_short "$version")): $(head -1 <<< "$why")"$'\n'
  done
  for file in "$scratch"/*.md; do
    [ -f "$file" ] || continue
    cmp -s "$file" "$agents/${file##*/}" || missing="$missing${file##*/}"$'\n'
  done
  if [ -z "$problems" ]; then
    for file in "$agents"/feature-*.md; do
      name="${file##*/}"
      if [[ "$name" =~ ^feature-[a-z]+-[0-9a-f]{12}\.md$ ]] && [ ! -e "$scratch/$name" ]; then unused="$unused$name"$'\n'; fi
    done
  fi
  rm -rf "$scratch"
  jq -cn --arg m "$missing" --arg u "$unused" --arg p "$problems" 'def lines: split("\n") | map(select(. != "")); {missing: ($m | lines), unused: ($u | lines), problems: ($p | lines)}'
}

project_status() { # working-tree(물리 경로) 유효한-버전-id들(한 줄에 하나) → stdout: {project: {...}, mismatches: [...]}. 프로젝트와 저장소에 쓰지 않고 잠그지 않는다. 유효하지 않은 버전의 파일은 읽어 들이거나 실행하지 않는다
  local project layout=uninitialized config version="" copies settings="" work_dir=.agent-work features registrations="" definitions='{"missing":[],"unused":[],"problems":[]}'
  local delegators="" path state mismatches=()
  project="$(_project_origin "$1")" || return 1
  version="$(store_current)" || version=""
  config="$(_project_config "$project")"; copies="$(_project_copy_files "$project")"
  if [ -e "$project/.agent-work/migration.json" ]; then
    layout=interrupted; mismatches+=("종전 설치의 이관이 중단됐다: $project/.agent-work/migration.json — feature-skill init 을 다시 실행한다")
  elif _project_entry_is_copy "$project/.claude/skills/feature/scripts/feature-run.sh" || { [ -z "$config" ] && [ -n "$copies" ]; }; then
    # 사본의 러너가 있는 동안은 새 설정 경로가 이미 있어도 종전 설치다 — select.sh 와 같은 판정
    layout=embedded
    [ ! -f "$project/.claude/skills/feature/config.sh" ] || config="$project/.claude/skills/feature/config.sh"
    [ -z "$config" ] || work_dir="$(_select_work_dir "$config" "$project" 2>/dev/null)" || work_dir=.agent-work
  elif [ -n "$config" ]; then layout=shared
  fi

  if [ "$layout" = shared ] && [ -n "$version" ] && ! grep -qxF "${version##*/}" <<< "$2"; then
    mismatches+=("기본 버전이 손상돼 이 프로젝트의 설정·위임 파일·훅 등록·agent 정의를 대조하지 않았다: $version")
    version=""; work_dir="$(_select_work_dir "$config" "$project" 2>/dev/null)" || work_dir=.agent-work
  fi
  if [ "$layout" = shared ] && [ -n "$version" ]; then
    if settings="$(_project_settings "$config" "$project" "$version" 2>/dev/null)" && [ -n "$settings" ]; then
      work_dir="$(jq -r '.work_dir' <<< "$settings")"
      [ "$(jq -r '.missing | length' <<< "$settings")" = 0 ] || mismatches+=("필수 설정이 없거나 비었거나 CHANGE_ME 다: $(jq -r '.missing | join(" ")' <<< "$settings") ($config)")
    else settings=""; mismatches+=("설정 파일을 평가하지 못했다: $config"); fi
    while IFS= read -r path; do [ -z "$path" ] || mismatches+=("공용 런타임 대신 쓰이는 프로젝트 사본의 파일이 있다: $project/$path"); done <<< "$copies"
    for path in $PROJECT_DELEGATORS; do
      state="$(_project_delegator_state "$project/$path" "$version/templates/project/delegator.sh")"
      delegators="$delegators$path $state"$'\n'
      case "$state" in
        absent) mismatches+=("위임 파일이 없다: $project/$path") ;;
        differs) mismatches+=("위임 파일의 내용이 기본 버전의 것과 다르다: $project/$path") ;;
        mode) mismatches+=("위임 파일에 실행 권한이 없다: $project/$path") ;;
      esac
    done
    registrations="$(project_registrations "$project")" || return 1
    while IFS= read -r state; do [ -z "$state" ] || mismatches+=("$(jq -r '"\(.file): \(.message)"' <<< "$state")"); done <<< "$registrations"
  fi
  features="$(_project_features "$project" "${work_dir:-.agent-work}" "$layout")"
  while IFS= read -r state; do [ -z "$state" ] || mismatches+=("$state"); done < <(jq -r '.problem | select(. != "")' <<< "$features")
  if [ -n "$settings" ]; then
    definitions="$(_project_definitions_state "$project" "$features" "$2")" || return 1
    while IFS= read -r state; do [ -z "$state" ] || mismatches+=("$state"); done < <(jq -r --arg d "$project/.claude/agents" '(.missing[] | "지금 설정의 agent 정의가 없거나 내용이 다르다: \($d)/\(.)"), .problems[]' <<< "$definitions")
  fi
  jq -n --arg path "$project" --arg layout "$layout" --arg config "$config" --argjson settings "${settings:-null}" --arg delegators "$delegators" --argjson definitions "$definitions" \
    --slurpfile registrations <(printf '%s' "$registrations") --slurpfile features <(printf '%s' "$features") \
    '{project: {path: $path, layout: $layout, config_file: $config, missing_settings: ($settings.missing // []),
        delegators: [$delegators | split("\n")[] | select(. != "") | split(" ") | {path: .[0], state: .[1]}], registrations: $registrations,
        missing_definitions: $definitions.missing, unused_definitions: $definitions.unused, features: $features},
      mismatches: $ARGS.positional}' --args ${mismatches[@]+"${mismatches[@]}"}
}
